import 'dart:io';

import 'package:tvl_core/tvl_core.dart';

import 'cloud_metadata.dart';
import 'cloud_thumbnail.dart';
import 'cloud_tree.dart';
import 'storage_transport.dart';

/// Adopts Telegram documents by reference. Discovery never retrieves contents
/// and tracks progress independently for each native folder.
final class CloudDirectFiles {
  const CloudDirectFiles(this.storage, this.catalog, this.scope);

  final StorageTransport storage;
  final CloudCatalog catalog;
  final StorageScope scope;

  Future<void> scan(
    CloudEntry root, {
    required String Function(int topicId, int messageId) idFor,
    required Future<void> Function(List<CloudEdit>) publish,
    required Future<bool> Function(StorageDocument) canAuthenticateManifest,
  }) async {
    final topicId = root.topicId!;
    final topic = (scope: scope, topicId: topicId);
    final database = catalog.database;
    database.execute(
      'CREATE TABLE IF NOT EXISTS cloud_direct_cursors ('
      'topic INTEGER PRIMARY KEY, last_message INTEGER NOT NULL)',
    );
    final previous =
        database.select(
              'SELECT last_message FROM cloud_direct_cursors WHERE topic=?',
              [topicId],
            ).firstOrNull?['last_message']
            as int? ??
        0;
    var latest = previous;
    final cursors = <int>{};
    final edits = <CloudEdit>[];
    int? cursor;
    var reachedCheckpoint = false;
    do {
      final page = await storage.listDocuments(
        topic,
        cursor: cursor,
        includeNonstandardNames: true,
      );
      for (final candidate in page.items) {
        if (candidate.ref.topic != topic || candidate.ref.messageId <= 0) {
          throw const StorageTransportException(
            StorageTransportProblem.malformedResponse,
          );
        }
        final messageId = candidate.ref.messageId;
        if (messageId <= previous) {
          reachedCheckpoint = true;
          continue;
        }
        if (messageId > latest) latest = messageId;
        final id = idFor(topicId, messageId);
        if (!catalog.tree.hasEntryHistory(id) &&
            !edits.any((edit) => edit.id == id)) {
          final manifest = _manifest.hasMatch(candidate.name);
          final entry = manifest && !await canAuthenticateManifest(candidate)
              ? describe(root.id, id, candidate, unreadableManifest: true)
              : describe(root.id, id, candidate);
          if (entry != null) edits.add(CloudEdit.put(entry));
        }
        if (edits.length == 48) {
          await publish(List.of(edits));
          edits.clear();
        }
      }
      cursor = page.next;
      if (cursor != null && (cursor <= 0 || !cursors.add(cursor))) {
        throw const StorageTransportException(
          StorageTransportProblem.malformedResponse,
        );
      }
    } while (cursor != null && !reachedCheckpoint);
    if (edits.isNotEmpty) await publish(edits);
    if (latest > previous) {
      database.execute(
        'INSERT INTO cloud_direct_cursors VALUES (?, ?) '
        'ON CONFLICT(topic) DO UPDATE SET last_message=excluded.last_message',
        [topicId, latest],
      );
    }
  }

  Future<void> recheck(
    int messageId,
    Future<void> Function(List<CloudEdit>) publish,
  ) async {
    final database = catalog.database;
    final topics = database.select(
      'SELECT DISTINCT file_topic_id FROM cloud_entries '
      'WHERE manifest_id = ? AND direct_kind IS NOT NULL',
      [messageId],
    );
    for (final row in topics) {
      final topic = (scope: scope, topicId: row['file_topic_id'] as int);
      final ref = (topic: topic, messageId: messageId);
      StorageDocument? current;
      try {
        current = await storage.inspectDocument(
          ref,
          includeNonstandardName: true,
        );
        if (current.ref != ref) {
          throw const StorageTransportException(
            StorageTransportProblem.malformedResponse,
          );
        }
      } on StorageTransportException catch (error) {
        if (error.problem != StorageTransportProblem.notFound &&
            error.problem != StorageTransportProblem.invalidDocument)
          rethrow;
      }
      var after = '';
      while (true) {
        final rows = database.select(
          'SELECT id FROM cloud_entries '
          'WHERE file_topic_id = ? AND manifest_id = ? '
          'AND direct_kind IS NOT NULL AND id > ? ORDER BY id LIMIT 48',
          [topic.topicId, messageId, after],
        );
        if (rows.isEmpty) break;
        final edits = <CloudEdit>[];
        for (final row in rows) {
          after = row['id'] as String;
          final entry = catalog.tree.entries[after]!;
          final described = current == null
              ? null
              : describe(entry.parentId!, entry.id, current);
          final kind = described?.directKind ?? CloudDirectKind.unreadable;
          final file = described?.file ?? entry.file!;
          if (kind == entry.directKind && file == entry.file) continue;
          edits.add(
            CloudEdit.put(
              CloudEntry(
                id: entry.id,
                name: entry.name,
                parentId: entry.parentId,
                file: file,
                directKind: kind,
                trashed: entry.trashed,
              ),
              expected: catalog.tree.revisionOf(entry.id),
            ),
          );
        }
        if (edits.isNotEmpty) await publish(edits);
      }
    }
  }

  static CloudEntry? describe(
    String parentId,
    String id,
    StorageDocument candidate, {
    bool unreadableManifest = false,
  }) {
    final name = candidate.name;
    if (_internal.hasMatch(name) && !unreadableManifest) return null;
    final fileName = CloudEntry.validName(name) ? name : 'Telegram-Datei';
    final encrypted = _encryptedExtension.hasMatch(name.toLowerCase());
    return CloudEntry(
      id: id,
      parentId: parentId,
      name: fileName,
      directKind:
          unreadableManifest || candidate.size == null || fileName != name
          ? CloudDirectKind.unreadable
          : encrypted
          ? CloudDirectKind.foreignEncrypted
          : CloudDirectKind.plain,
      file: (
        topicId: candidate.ref.topic.topicId,
        manifestMessageId: candidate.ref.messageId,
        thumbnailMessageId: null,
        size: candidate.size ?? 0,
        mimeType: cloudMimeType(fileName),
        addedAt: candidate.sentAt,
      ),
    );
  }

  static StorageDocumentRef reference(StorageScope scope, CloudEntry entry) {
    final file = entry.file;
    if (file == null || entry.directKind == null) {
      throw ArgumentError.value(entry.id, 'entry');
    }
    return (
      topic: (scope: scope, topicId: file.topicId),
      messageId: file.manifestMessageId,
    );
  }

  /// Verify the size and check for mislabeled TVL data before providing a
  /// plaintext preview or performing a conversion.
  Future<File> openPlain(CloudEntry entry) async {
    if (entry.directKind != CloudDirectKind.plain) throw _unreadable;
    final ref = reference(scope, entry);
    final size = entry.file!.size;
    final file = await downloadStorageDocument(
      storage,
      ref,
      maxBytes: size > 0 ? size : 1,
      includeNonstandardName: true,
    );
    try {
      if (await file.length() != size) throw _unreadable;
      final reader = await file.open();
      try {
        final header = await reader.read(TvlHeader.length);
        if (CloudMetadataCodec.hasMagic(header) ||
            CloudThumbnail.hasMagic(header) ||
            _isTvl(header)) {
          throw _unreadable;
        }
      } finally {
        await reader.close();
      }
      return file;
    } catch (_) {
      await storage.releaseDownloadedDocument(ref);
      rethrow;
    }
  }

  static bool _isTvl(List<int> bytes) =>
      bytes.length >= 4 &&
      bytes[0] == 0x54 &&
      bytes[1] == 0x56 &&
      bytes[2] == 0x4c;

  static final _manifest = RegExp(r'^[a-f0-9]{32}\.tvlm$');

  static final _internal = RegExp(
    r'^[a-f0-9]{32}(?:[._-][a-zA-Z0-9]+)*\.(?:tvlm|tvlf|tvli|tvlt|tvlo|tvls|tvlc|tvlb)$',
  );

  static final _encryptedExtension = RegExp(
    r'\.(?:tvl[a-z]?|gpg|pgp|age|enc|aes|kdbx|veracrypt)$',
  );

  static const _unreadable = TvlException(
    TvlErrorCode.authenticationFailed,
    'Cannot use this Telegram document as plaintext',
  );
}
