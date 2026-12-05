import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:tvl_core/tvl_core.dart';

import '../adapters/platform/document_sources.dart';
import 'local_archive_inputs.dart';
import 'local_catalog.dart';
import 'local_vault.dart';
import 'remote_transfer_journal.dart';
import 'storage_transport.dart';
import 'telegram_archive_evidence.dart';
import 'telegram_restore_jobs.dart';
import 'telegram_upload_jobs.dart';
import 'upload_coordinator.dart';

enum DirectFileStatus {
  unknown('Dateistatus ungeprüft'),
  plaintext('Unverschlüsselt'),
  locked('Verschlüsselt · Entschlüsselung fehlgeschlagen'),
  damaged('Beschädigt oder unvollständig');

  const DirectFileStatus(this.label);
  final String label;
}

typedef CachedDirectFile = ({
  StorageDocument document,
  DirectFileStatus status,
});

/// Direct uploads have no trusted TVL manifest. A nonstandard filename never
/// establishes plaintext. Read the signature only when a user requests use.
final class TelegramDirectFiles {
  const TelegramDirectFiles(this.storage, {this.availableBytes});

  final StorageTransport storage;
  final Future<int> Function()? availableBytes;
  static final _reserved = RegExp(
    r'\.(?:tvl[mfob]?|tvk)$',
    caseSensitive: false,
  );
  static final _idHint = RegExp(
    r'^[0-9a-f]{32}(?:_[0-9]{6})?$',
    caseSensitive: false,
  );

  static bool visible(StorageDocument document) =>
      document.name.isNotEmpty &&
      !_reserved.hasMatch(document.name) &&
      !_idHint.hasMatch(document.name) &&
      !RemoteTransferJournal.namePattern.hasMatch(document.name);

  static final _directId = RegExp(r'^d17e[0-9a-f]{28}$');

  // Bind folder metadata to a specific immutable Telegram media revision.
  // A replacement/edit must never inherit authorization to delete it.
  static String id(StorageDocument document) {
    final message = document.ref.messageId.toRadixString(16).padLeft(14, '0');
    final fingerprint = sha256
        .convert(
          utf8.encode(
            jsonEncode([
              document.name,
              document.size,
              document.mediaKind.name,
              document.revision,
            ]),
          ),
        )
        .toString();
    return 'd17e$message${fingerprint.substring(0, 14)}';
  }

  static int? messageId(String id) => _directId.hasMatch(id)
      ? int.tryParse(id.substring(4, 18), radix: 16)
      : null;

  static bool isMedia(StorageDocument document) =>
      document.mediaKind != StorageMediaKind.document ||
      document.mimeType?.startsWith('image/') == true ||
      document.mimeType?.startsWith('video/') == true;

  Future<T> use<T>(
    StorageDocument document,
    Future<T> Function(File) run, {
    int? maximum,
  }) async {
    final access = storage;
    final size = document.size;
    if (access is! StorageDirectFiles ||
        !visible(document) ||
        size == null ||
        size <= 0) {
      throw const StorageTransportException(
        StorageTransportProblem.invalidDocument,
      );
    }
    final free = await availableBytes?.call();
    if (maximum != null && size > maximum || free != null && size > free) {
      throw const TvlException(
        TvlErrorCode.limitExceeded,
        'Direct file exceeds cache budget',
      );
    }
    await (access as StorageDirectFiles).requireDirectFileAccess(document);
    final file = await downloadStorageDocument(
      storage,
      document.ref,
      maxBytes: size,
      includeNonstandardName: true,
    );
    try {
      final input = await file.open();
      try {
        final bytes = await input.read(4);
        if (bytes.length == 4 &&
            bytes[0] == 0x54 &&
            bytes[1] == 0x56 &&
            bytes[2] == 0x4c &&
            bytes[3] == 0) {
          throw const TvlException(
            TvlErrorCode.authenticationFailed,
            'TVL container without a canonical name',
          );
        }
        if (await input.length() != size) {
          throw const TvlException(
            TvlErrorCode.invalidFormat,
            'Direct file has inconsistent size',
          );
        }
      } finally {
        await input.close();
      }
      await (access as StorageDirectFiles).requireDirectFileAccess(document);
      return await run(file);
    } finally {
      await storage.releaseDownloadedDocument(document.ref);
    }
  }

  Future<StorageDocument?> encrypt({
    required StorageDocument original,
    required LocalVault vault,
    required LocalCatalog catalog,
    required String password,
    required int fragmentBytes,
  }) => use(original, (file) async {
    final topic = original.ref.topic;
    final id = await catalog.deriveTransferId(
      'direct-telegram',
      '${topic.scope.chatId}/${topic.topicId}/${original.ref.messageId}/${original.revision}',
    );
    final result = await TelegramUploadJobs(vault, storage, catalog: catalog)
        .copyArchive(
          password: password,
          topic: topic,
          fileId: id,
          sourceRef: original.ref,
          fragmentBytes: fragmentBytes,
          create: true,
          direct: true,
          sourceRevision: original.revision,
          source: ArchiveUploadSource(
            file,
            original.name,
            original.size!,
            mime: original.mimeType,
            created: original.sentAt,
          ),
        );
    if (result.status != UploadResult.done) return null;
    final archive = await _verify(vault, password, topic, id);
    final content = await _hash(file.path);
    if (archive.contentHash != content ||
        archive.size != original.size ||
        archive.name != original.name) {
      throw archiveChanged;
    }
    return archive.manifest;
  });

  Future<void> removeOriginals({
    required List<(StorageDocument, StorageDocument)> verified,
    required LocalVault vault,
    required String password,
    required bool confirmed,
  }) async {
    final access = storage;
    if (!confirmed || access is! StorageDirectFiles || verified.isEmpty)
      throw archiveChanged;
    for (final (original, encrypted) in verified) {
      if (original.ref.topic != encrypted.ref.topic ||
          tvlManifestDocument.stringMatch(encrypted.name) != encrypted.name)
        throw archiveChanged;
      await use(original, (file) async {
        final proof = await _verify(
          vault,
          password,
          original.ref.topic,
          encrypted.name.substring(0, 32),
        );
        if (proof.manifest.ref != encrypted.ref ||
            proof.size != original.size ||
            proof.name != original.name ||
            proof.contentHash != await _hash(file.path))
          throw archiveChanged;
      });
    }
    await (access as StorageDirectFiles).deleteDirectFiles([
      for (final (original, _) in verified) original,
    ], confirmed: true);
  }

  Future<TelegramArchiveEvidence> _verify(
    LocalVault vault,
    String password,
    StorageTopicRef topic,
    String id,
  ) async {
    final history = await topicHistory(storage, topic);
    final matching = history
        .where((doc) => doc.name == '$id.tvlm')
        .singleOrNull;
    if (matching == null) throw archiveChanged;
    return TelegramRestoreJobs(
      vault,
      storage,
      availableBytes: availableBytes,
    ).archiveEvidence(password: password, manifest: matching, history: history);
  }

  static Future<String> _hash(String path) => Isolate.run(() async {
    final sodium = await LocalVault.openSodium();
    final consumer = sodium.crypto.genericHash.createConsumer(outLen: 32);
    late Uint8List bytes;
    try {
      await for (final chunk in File(path).openRead()) {
        consumer.add(chunk is Uint8List ? chunk : Uint8List.fromList(chunk));
      }
    } finally {
      bytes = await consumer.close();
    }
    return LocalArchiveInputs.hex(bytes);
  });
}
