import 'dart:io';

import 'package:sodium/sodium.dart';
import 'package:tvl_core/tvl_core.dart';

import 'local_archive_inputs.dart';
import 'storage_transport.dart';
import 'telegram_manifest_mutations.dart';

typedef TelegramArchiveEvidence = ({
  StorageDocument manifest,
  String objectId,
  String name,
  int size,
  String contentHash,
  List<StorageDocument> fragments,
  bool missingFragments,
});

final tvlManifestDocument = RegExp(r'^[0-9a-f]{32}\.tvlm$');

/// Uses the unfiltered history for absence and ownership decisions.
Future<List<StorageDocument>> topicHistory(
  StorageTransport storage,
  StorageTopicRef topic,
) async {
  if (storage is! StorageTopicHistory) {
    throw const StorageTransportException(StorageTransportProblem.unavailable);
  }
  final result = <StorageDocument>[];
  final seen = <int>{};
  int? cursor;
  do {
    final page = await (storage as StorageTopicHistory).listTopicHistory(
      topic,
      cursor: cursor,
    );
    for (final item in page.items) {
      if (item.ref.topic != topic || item.ref.messageId <= 0)
        throw archiveChanged;
      if (seen.add(item.ref.messageId)) result.add(item);
    }
    final next = page.next;
    if (next != null && (next <= 0 || cursor != null && next >= cursor)) {
      throw archiveChanged;
    }
    cursor = next;
  } while (cursor != null);
  return result;
}

const archiveChanged = TvlException(
  TvlErrorCode.conflict,
  'Telegram archive changed or shares ambiguous documents',
);

/// The manifest authenticates a stored hash for each part. The TVL header
/// binds every fragment to that manifest's object ID and fragment number.
Future<TelegramArchiveEvidence> verifyArchiveDocuments(
  StorageTransport storage,
  TelegramManifestMutations manifests,
  Sodium sodium,
  SecureKey key,
  StorageDocument document,
  List<StorageDocument> history, {
  bool allowMissing = false,
  Future<int> Function()? availableBytes,
}) async {
  final revision = await manifests.inspect(document.ref, masterKey: key);
  final manifest = revision.manifest;
  if (!_unchanged(document, revision.document) ||
      history.where((item) => item.name == document.name).length != 1) {
    throw archiveChanged;
  }
  final names = <String, List<StorageDocument>>{};
  final ids = <int, StorageDocument>{};
  for (final item in history) {
    if (item.ref.topic != document.ref.topic) throw archiveChanged;
    ids[item.ref.messageId] = item;
    (names[item.name] ??= []).add(item);
  }
  final fragments = <StorageDocument>[];
  var missing = false;
  for (final part in manifest.parts) {
    final name =
        '${manifest.objectId}_${part.number.toString().padLeft(6, '0')}.tvlf';
    final hint = ids[int.tryParse(part.messageId ?? '')];
    final candidates = {...?names[name], if (hint != null) hint};
    var verified = false;
    for (final candidate in candidates) {
      if (candidate.size != part.storedBytes) {
        if (candidate.name == name) throw archiveChanged;
        continue;
      }
      final space = await availableBytes?.call();
      if (space != null && space < part.storedBytes) {
        throw const TvlException(
          TvlErrorCode.ioFailure,
          'Insufficient private cache',
        );
      }
      final file = await downloadStorageDocument(
        storage,
        candidate.ref,
        maxBytes: part.storedBytes,
        includeNonstandardName: candidate.name != name,
      );
      try {
        if (await _matchesPart(file, sodium, name, part)) {
          // A renamed but authenticated fragment needs explicit reconciliation.
          if (candidate.name != name) throw archiveChanged;
          final current = await storage.inspectDocument(candidate.ref);
          if (!_unchanged(candidate, current)) throw archiveChanged;
          fragments.add(current);
          verified = true;
        } else if (candidate.name == name) {
          throw archiveChanged;
        }
      } finally {
        await storage.releaseDownloadedDocument(candidate.ref);
      }
    }
    if (!verified) {
      if (candidates.isNotEmpty || !allowMissing) throw archiveChanged;
      missing = true;
    }
  }
  return (
    manifest: revision.document,
    objectId: manifest.objectId,
    name: manifest.name,
    size: manifest.size,
    contentHash: manifest.contentHash,
    fragments: fragments,
    missingFragments: missing,
  );
}

bool sameRemoteDocument(StorageDocument source, StorageDocument target) =>
    source.name == target.name &&
    source.size == target.size &&
    source.revision != null &&
    target.revision != null &&
    source.revision!.split(':').last == target.revision!.split(':').last;

bool _unchanged(StorageDocument first, StorageDocument next) =>
    first.ref == next.ref &&
    first.name == next.name &&
    first.size == next.size &&
    first.revision == next.revision;

// Verify encoded size and hash before using the document's remote identity.
Future<bool> _matchesPart(
  File file,
  Sodium sodium,
  String name,
  TvlManifestPart part,
) async {
  if (await file.length() != part.storedBytes) return false;
  final input = await file.open();
  try {
    final header = await input.read(TvlHeader.length);
    try {
      if (TvlHeader.decode(header).fileName != name) return false;
    } on TvlException {
      return false;
    }
    final digest = sodium.crypto.genericHash.createConsumer(outLen: 32);
    var remaining = part.storedBytes - header.length;
    digest.add(header);
    late String hash;
    try {
      while (remaining > 0) {
        final chunk = await input.read(
          remaining < 128 * 1024 ? remaining : 128 * 1024,
        );
        if (chunk.isEmpty) return false;
        remaining -= chunk.length;
        digest.add(chunk);
      }
    } finally {
      hash = LocalArchiveInputs.hex(await digest.close());
    }
    return (await input.read(1)).isEmpty && hash == part.hash;
  } finally {
    await input.close();
  }
}
