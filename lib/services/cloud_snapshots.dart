import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:sodium/sodium_sumo.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:tvl_core/tvl_core.dart';

import 'cloud_metadata.dart';
import 'cloud_tree.dart';
import 'local_vault.dart';
import 'storage_transport.dart';

const cloudSnapshotTopicName = 'Tevelum Vault Snapshots';

/// An authenticated catalog image and the Telegram log prefix it covers.
final class CloudSnapshot {
  const CloudSnapshot._(this.ref, this.metadataTopicId, this.throughMessageId);

  final StorageDocumentRef ref;
  final int metadataTopicId;
  final int throughMessageId;
}

/// Stores independent recovery roots in a separate forum topic. Parts are
/// verified together before any update to the active catalog. Each root
/// requires only its own parts and metadata newer than its watermark.
final class CloudSnapshots {
  CloudSnapshots(
    this._storage,
    this.scope,
    this._sodium, {
    required Future<Directory> Function() directory,
  }) : _directory = directory,
       _codec = TvlCodec(_sodium, LocalVault.sodiumLibrary());

  final StorageTransport _storage;
  final StorageScope scope;
  final Sodium _sodium;
  final Future<Directory> Function() _directory;
  final TvlCodec _codec;

  static const _partBytes = 4 * 1024 * 1024;
  static const _archiveBytes = _partBytes + 1024;
  static const _readRows = 64;
  static const _maxParts = 16384;
  static const _journalTable = 'cloud_transfer_journal';
  static const _retirementTable = 'cloud_verified_retirements';
  static const _invalid = TvlException(
    TvlErrorCode.invalidFormat,
    'Invalid cloud snapshot',
  );
  static const _retry = StorageTransportException(
    StorageTransportProblem.outcomeUnknown,
  );
  static final _snapshotName = RegExp(r'^[0-9a-f]{32}\.tvls$');
  static final _partName = RegExp(r'^[0-9a-f]{32}\.tvlc$');

  /// The caller serializes this with catalog refresh. Encrypted staged files
  /// and their acknowledgements survive an interruption. An uncertain send
  /// is reconciled before another dispatch can take place.
  Future<CloudSnapshot?> publish(
    CloudCatalog catalog,
    SecureKey master, {
    required int metadataTopicId,
  }) async {
    if (catalog.tree.profile == null || catalog.tree.lastMessageId <= 0) {
      return null;
    }
    final root = await _directory();
    await root.create(recursive: true);
    final db = catalog.database;
    _ensureDraftSchema(db);
    var draft = db.select('SELECT * FROM cloud_snapshot_draft');
    if (draft.isEmpty) {
      final topic = await _writableTopic();
      final id = _hex(_sodium.randombytes.buf(16));
      final staging = _staging(root, id);
      await staging.create();
      try {
        final (through, count) = await _writeParts(
          catalog,
          master,
          staging,
          id,
        );
        db.execute(
          'INSERT INTO cloud_snapshot_draft VALUES(1, ?, ?, ?, ?, ?)',
          [id, topic.topicId, metadataTopicId, through, count],
        );
      } on Object {
        await staging.delete(recursive: true);
        rethrow;
      }
      draft = db.select('SELECT * FROM cloud_snapshot_draft');
    }

    final row = draft.single;
    final id = row['id'] as String;
    final topic = (scope: scope, topicId: row['topic'] as int);
    final source = row['source'] as int;
    final through = row['watermark'] as int;
    final count = row['parts'] as int;
    final staging = _staging(root, id);
    final key = _snapshotKey(master, id);
    try {
      final parts = <_Part>[];
      for (var index = 0; index < count; index++) {
        final name = _partFileName(key, index);
        final staged = File.fromUri(staging.uri.resolve(name));
        final sent = await _send(db, topic, staged);
        parts.add((name: name, id: sent.ref.messageId, size: sent.size!));
      }
      final descriptor = File.fromUri(staging.uri.resolve('$id.tvls'));
      if (!await descriptor.exists()) {
        await _stageObject(
          descriptor,
          key,
          utf8.encode(
            jsonEncode({
              'version': 1,
              'source': source,
              'through': through,
              'parts': [
                for (final part in parts) [part.name, part.id, part.size],
              ],
            }),
          ),
        );
      }
      final sent = await _send(db, topic, descriptor);
      late CloudSnapshot verified;
      await _withVerified(sent, master, (snapshot, _) {
        if (snapshot.metadataTopicId != source ||
            snapshot.throughMessageId != through) {
          throw _invalid;
        }
        verified = snapshot;
      });
      catalog.transaction(() {
        db.execute('DELETE FROM cloud_snapshot_sends');
        db.execute('DELETE FROM cloud_snapshot_draft');
      });
      await staging.delete(recursive: true);
      return verified;
    } finally {
      key.dispose();
    }
  }

  /// Restores a snapshot transactionally, keeping local journals and queues.
  /// A caller must prove that the source topic was deleted before accepting a
  /// snapshot from a different metadata topic.
  Future<CloudSnapshot?> restoreLatest(
    CloudCatalog catalog,
    SecureKey master, {
    required int metadataTopicId,
    int minimumMessageId = 0,
    bool allowOtherMetadataTopic = false,
  }) async {
    final candidates = await _orderedCandidates(
      master,
      metadataTopicId: allowOtherMetadataTopic ? null : metadataTopicId,
      minimumMessageId: minimumMessageId > catalog.tree.lastMessageId
          ? minimumMessageId
          : catalog.tree.lastMessageId,
    );
    for (final document in candidates) {
      CloudSnapshot? installed;
      final accepted = await _tryCandidate(document, master, (image, scratch) {
        final current = catalog.tree.lastMessageId;
        if (image.throughMessageId < minimumMessageId ||
            image.throughMessageId < current ||
            image.metadataTopicId != metadataTopicId &&
                !allowOtherMetadataTopic) {
          return;
        }
        catalog.transaction(() {
          for (final table
              in CloudCatalog.snapshotTables.keys.toList().reversed) {
            if (table == _journalTable) continue;
            catalog.database.execute('DELETE FROM $table');
          }
          for (final table in CloudCatalog.snapshotTables.entries) {
            _copyRows(
              scratch.database,
              catalog.database,
              table,
              merge: table.key == _journalTable,
            );
          }
          catalog.validateSnapshot();
        });
        installed = image;
      });
      if (accepted && installed != null) return installed;
    }
    return null;
  }

  /// Reads and validates every part of up to two independently recoverable
  /// roots. These roots can be replayed with the suffix of their metadata log.
  Future<List<CloudSnapshot>> verifiedRecoveryChains(
    SecureKey master, {
    required int metadataTopicId,
    int minimumMessageId = 0,
  }) async {
    final chains = <CloudSnapshot>[];
    final seenRoots = <String>{};
    final candidates = await _orderedCandidates(
      master,
      metadataTopicId: metadataTopicId,
      minimumMessageId: minimumMessageId,
    );
    for (final document in candidates) {
      if (seenRoots.contains(document.name)) continue;
      await _tryCandidate(document, master, (image, _) {
        if (image.metadataTopicId != metadataTopicId ||
            image.throughMessageId < minimumMessageId) {
          return;
        }
        seenRoots.add(document.name);
        chains.add(image);
      });
      if (chains.length == 2) break;
    }
    return List.unmodifiable(chains);
  }

  Future<void> ensureRecoveryChains(
    CloudCatalog catalog,
    SecureKey master, {
    required int metadataTopicId,
  }) async {
    final watermark = catalog.tree.lastMessageId;
    final previous = await verifiedRecoveryChains(
      master,
      metadataTopicId: metadataTopicId,
      minimumMessageId: watermark,
    );
    final refs = {for (final root in previous) root.ref};
    for (var attempt = 0; refs.length < 2 && attempt < 3; attempt++) {
      final root = await publish(
        catalog,
        master,
        metadataTopicId: metadataTopicId,
      );
      if (root != null &&
          root.metadataTopicId == metadataTopicId &&
          root.throughMessageId >= watermark) {
        refs.add(root.ref);
      }
    }
    if (refs.length < 2) throw _retry;
  }

  /// Tests exact archived revisions against two independently readable roots.
  /// A mere remote listing or a snapshot watermark is insufficient evidence.
  Future<Set<int>> verifiedCoverage(
    SecureKey master, {
    required int metadataTopicId,
    required Set<int> messageIds,
    CloudCatalog? catalog,
  }) {
    if (catalog == null) {
      return _verifiedCoverage(master, metadataTopicId, messageIds);
    }
    final digests = <int, Uint8List>{};
    final expected = <int>{};
    for (final id in messageIds) {
      final row = catalog.database.select(
        'SELECT ciphertext_digest FROM cloud_messages WHERE message_id = ?',
        [id],
      ).firstOrNull;
      if (row?['ciphertext_digest'] case final Uint8List digest) {
        digests[id] = digest;
        expected.add(id);
      }
    }
    return _verifiedCoverage(
      master,
      metadataTopicId,
      expected,
      digests: digests,
    );
  }

  /// Records direct deletion proof paired with independently verified roots.
  /// A general history omission must never be remembered here.
  static void rememberVerifiedRetirements(
    CloudCatalog catalog,
    Iterable<int> ids, {
    required int metadataTopicId,
  }) {
    _ensureRetirementSchema(catalog.database);
    catalog.transaction(() {
      final insert = catalog.database.prepare('''
        INSERT OR REPLACE INTO $_retirementTable
        SELECT ?, message_id, ciphertext_digest FROM cloud_messages
        WHERE message_id = ? AND ciphertext_digest IS NOT NULL
        ''');
      try {
        for (final id in ids) {
          insert.execute([metadataTopicId, id]);
        }
      } finally {
        insert.dispose();
      }
    });
  }

  /// Locally proven absence of the same authenticated ciphertext. Markers
  /// are device-local so a cold client still establishes its own proof.
  static bool isConfirmedRetired(
    CloudCatalog catalog,
    int id, {
    required int metadataTopicId,
  }) {
    final db = catalog.database;
    if (db.select(
      "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?",
      [_retirementTable],
    ).isEmpty) {
      return false;
    }
    return db
        .select(
          '''
      SELECT 1 FROM $_retirementTable r JOIN cloud_messages m
        ON m.message_id = r.message_id AND m.ciphertext_digest = r.digest
      WHERE r.topic_id = ? AND r.message_id = ?
      ''',
          [metadataTopicId, id],
        )
        .isNotEmpty;
  }

  /// Removes a bounded batch of journal operations after two roots have
  /// independently verified the exact ciphertext digests. Keeps the newest
  /// history available as a suffix and records confirmed retirements locally.
  Future<int> compact(
    CloudCatalog catalog,
    SecureKey master, {
    required int metadataTopicId,
    int limit = 32,
    int keepLatest = 128,
  }) async {
    RangeError.checkValueInInterval(limit, 1, 128, 'limit');
    RangeError.checkValueInInterval(keepLatest, 1, 4096, 'keepLatest');
    final topic = (scope: scope, topicId: metadataTopicId);
    final db = catalog.database;
    _ensureRetirementSchema(db);
    final candidates = db.select(
      '''
      SELECT m.message_id, m.operation_id, m.ciphertext_digest
      FROM cloud_messages m
      WHERE m.ciphertext_digest IS NOT NULL
        AND m.topic_id IN (0, ?)
        AND m.message_id <= (
          SELECT latest.message_id FROM cloud_messages latest
          WHERE latest.topic_id IN (0, ?)
          ORDER BY latest.message_id DESC LIMIT 1 OFFSET ?
        )
        AND NOT EXISTS (
          SELECT 1 FROM $_retirementTable r
          WHERE r.topic_id = ? AND r.message_id = m.message_id
            AND r.digest = m.ciphertext_digest
        )
      ORDER BY m.message_id LIMIT ?
    ''',
      [metadataTopicId, metadataTopicId, keepLatest, metadataTopicId, limit],
    );
    final expected = {
      for (final row in candidates)
        row['message_id'] as int: row['ciphertext_digest'] as Uint8List,
    };
    final covered = await _verifiedCoverage(
      master,
      metadataTopicId,
      expected.keys.toSet(),
      digests: expected,
    );
    if (covered.isEmpty) return 0;

    var retired = 0;
    for (final row in candidates) {
      final id = row['message_id'] as int;
      if (!covered.contains(id)) continue;
      final ref = (topic: topic, messageId: id);
      try {
        final document = await _storage.inspectDocument(ref);
        if (document.ref != ref ||
            CloudMetadataCodec.operationFromFilename(document.name) !=
                row['operation_id']) {
          continue;
        }
        final file = await downloadStorageDocument(
          _storage,
          ref,
          maxBytes: CloudMetadataCodec.maxBytes,
        );
        try {
          final input = await file.open();
          try {
            final bytes = await input.read(CloudMetadataCodec.maxBytes + 1);
            if (bytes.length > CloudMetadataCodec.maxBytes ||
                !_equalBytes(
                  expected[id]!,
                  _sodium.crypto.genericHash(message: bytes, outLen: 32),
                )) {
              continue;
            }
          } finally {
            await input.close();
          }
        } finally {
          await _storage.releaseDownloadedDocument(ref);
        }
        await _storage.deleteDocument(ref, confirmed: true);
      } on StorageTransportException catch (error) {
        if (error.problem != StorageTransportProblem.notFound) rethrow;
      }
      db.execute('INSERT OR REPLACE INTO $_retirementTable VALUES(?, ?, ?)', [
        metadataTopicId,
        id,
        expected[id]!,
      ]);
      retired++;
    }
    return retired;
  }

  Future<Set<int>> _verifiedCoverage(
    SecureKey master,
    int metadataTopicId,
    Set<int> messageIds, {
    Map<int, Uint8List>? digests,
  }) async {
    if (messageIds.isEmpty) return const {};
    final candidates = await _orderedCandidates(
      master,
      metadataTopicId: metadataTopicId,
    );
    final firstRoot = <int>{};
    final seenRoots = <String>{};
    var roots = 0;
    for (final document in candidates) {
      if (seenRoots.contains(document.name)) continue;
      Set<int>? covered;
      await _tryCandidate(document, master, (image, scratch) {
        if (image.metadataTopicId != metadataTopicId) return;
        covered = messageIds.where((id) {
          if (digests == null) return scratch.containsMetadataMessage(id);
          final row = scratch.database.select(
            'SELECT ciphertext_digest FROM cloud_messages WHERE message_id = ?',
            [id],
          ).firstOrNull;
          final archived = row?['ciphertext_digest'];
          return archived is Uint8List && _equalBytes(archived, digests[id]!);
        }).toSet();
      });
      if (covered == null) continue;
      seenRoots.add(document.name);
      if (++roots == 1) {
        firstRoot.addAll(covered!);
        continue;
      }
      return firstRoot.intersection(covered!);
    }
    return const {};
  }

  Future<List<StorageTopic>> _topics() async {
    StorageTopicCursor? cursor;
    final visited = <StorageTopicCursor>{};
    final topics = <StorageTopicRef, StorageTopic>{};
    do {
      final page = await _storage.listTopics(scope, cursor: cursor);
      for (final topic in page.items) {
        if (topic.ref.scope != scope || topic.ref.topicId <= 0) throw _invalid;
        if (topic.name != cloudSnapshotTopicName) continue;
        if (topic.isGeneral || topic.isHidden) {
          throw _invalid;
        }
        topics[topic.ref] = topic;
      }
      cursor = page.next;
      if (cursor != null && !visited.add(cursor)) throw _invalid;
    } while (cursor != null);
    return topics.values.toList()
      ..sort((a, b) => a.ref.topicId.compareTo(b.ref.topicId));
  }

  Future<StorageTopicRef> _writableTopic() async {
    final topics = await _topics();
    if (topics.isNotEmpty) {
      return (topics.where((topic) => !topic.isClosed).firstOrNull ??
              (throw const StorageTransportException(
                StorageTransportProblem.forbidden,
              )))
          .ref;
    }
    final group = await _storage.inspectGroup(scope);
    if (group.scope != scope ||
        group.autoDelete != Duration.zero ||
        !group.canSendDocuments ||
        !group.canCreateTopics) {
      throw const StorageTransportException(StorageTransportProblem.forbidden);
    }
    final topic = await _storage.createTopic(scope, cloudSnapshotTopicName);
    if (topic.ref.scope != scope ||
        topic.ref.topicId <= 0 ||
        topic.name != cloudSnapshotTopicName ||
        topic.isGeneral ||
        topic.isClosed ||
        topic.isHidden) {
      throw _invalid;
    }
    return topic.ref;
  }

  Future<List<StorageDocument>> _orderedCandidates(
    SecureKey master, {
    int? metadataTopicId,
    int minimumMessageId = 0,
  }) async {
    final candidates = <({StorageDocument document, int through})>[];
    for (final topic in await _topics()) {
      await for (final document in _topicCandidates(topic.ref)) {
        final key = _snapshotKey(master, document.name.substring(0, 32));
        try {
          final snapshot = (await _descriptor(document, key)).snapshot;
          if ((metadataTopicId == null ||
                  metadataTopicId == snapshot.metadataTopicId) &&
              snapshot.throughMessageId >= minimumMessageId) {
            candidates.add((
              document: document,
              through: snapshot.throughMessageId,
            ));
          }
        } on TvlException catch (error) {
          if (!_invalidCandidate(error)) rethrow;
        } on StorageTransportException catch (error) {
          if (!_missingCandidate(error)) rethrow;
        } on FormatException {
          // A malformed snapshot cannot become a recovery root.
        } finally {
          key.dispose();
        }
      }
    }
    candidates.sort((a, b) {
      final through = b.through.compareTo(a.through);
      return through != 0
          ? through
          : b.document.ref.messageId.compareTo(a.document.ref.messageId);
    });
    return candidates
        .map((candidate) => candidate.document)
        .toList(growable: false);
  }

  Stream<StorageDocument> _topicCandidates(StorageTopicRef topic) async* {
    final storage = _storage;
    int? cursor;
    final cursors = <int>{};
    final yielded = <int>{};
    do {
      final page = storage is CloudSnapshotHistory
          ? await (storage as CloudSnapshotHistory).listCloudSnapshots(
              topic,
              before: cursor,
            )
          : await storage.listDocuments(topic, cursor: cursor);
      for (final document in page.items) {
        if (document.ref.topic != topic || document.ref.messageId <= 0) {
          throw _invalid;
        }
        if (_snapshotName.hasMatch(document.name) &&
            yielded.add(document.ref.messageId)) {
          yield document;
        }
      }
      cursor = page.next;
      if (cursor != null && (cursor <= 0 || !cursors.add(cursor))) {
        throw _invalid;
      }
    } while (cursor != null);
  }

  Future<(int, int)> _writeParts(
    CloudCatalog catalog,
    SecureKey master,
    Directory staging,
    String id,
  ) async {
    final key = _snapshotKey(master, id);
    final reader = catalog.openSnapshotReader(
      sodium: _sodium,
      masterKey: master,
    );
    try {
      reader.execute('BEGIN');
      final through =
          reader
                  .select(
                    'SELECT last_message_id FROM cloud_state WHERE slot = 1',
                  )
                  .single['last_message_id']
              as int;
      final data = BytesBuilder();
      var index = 0;
      Future<void> flush() async {
        if (index >= _maxParts) {
          throw const TvlException(
            TvlErrorCode.limitExceeded,
            'Cloud snapshot exceeds its part limit',
          );
        }
        final name = _partFileName(key, index++);
        final bytes = data.takeBytes();
        try {
          await _stageObject(
            File.fromUri(staging.uri.resolve(name)),
            key,
            bytes,
          );
        } finally {
          bytes.fillRange(0, bytes.length, 0);
        }
      }

      for (final table in CloudCatalog.snapshotTables.entries) {
        for (final row in _rows(reader, table)) {
          final line = utf8.encode(
            '${jsonEncode([table.key, row.values.map(_encodeColumn).toList(growable: false)])}\n',
          );
          if (line.length > _partBytes) throw _invalid;
          if (data.length + line.length > _partBytes) await flush();
          data.add(line);
        }
      }
      if (data.isNotEmpty) await flush();
      if (index == 0) throw _invalid;
      reader.execute('COMMIT');
      return (through, index);
    } finally {
      reader.dispose();
      key.dispose();
    }
  }

  Future<void> _stageObject(File file, SecureKey key, List<int> bytes) async {
    final temp = File('${file.path}.staging');
    final sink = temp.openWrite();
    try {
      await sink.addStream(
        _codec.encode(
          Stream.value(bytes),
          masterKey: key,
          kind: TvlKind.backup,
          objectId: _objectId(file.uri.pathSegments.last),
          plaintextLimit: _partBytes,
        ),
      );
      await sink.flush();
    } finally {
      await sink.close();
    }
    await temp.rename(file.path);
  }

  Future<StorageDocument> _send(
    Database db,
    StorageTopicRef topic,
    File staged,
  ) async {
    final name = staged.uri.pathSegments.last;
    final size = await staged.length();
    if (size <= 0 || size > _archiveBytes) throw _invalid;
    final states = db.select(
      'SELECT pending, confirmed FROM cloud_snapshot_sends WHERE name = ?',
      [name],
    );
    StorageDocument verify(StorageDocument document) {
      if (document.ref.topic != topic ||
          document.ref.messageId <= 0 ||
          document.name != name ||
          document.size != size) {
        throw _retry;
      }
      db.execute(
        'UPDATE cloud_snapshot_sends SET confirmed = ? WHERE name = ?',
        [document.ref.messageId, name],
      );
      return document;
    }

    if (states.isNotEmpty) {
      final state = states.single;
      if (state['confirmed'] case final int id) {
        return verify(
          await _storage.inspectDocument((topic: topic, messageId: id)),
        );
      }
      if (state['pending'] case final int id) {
        try {
          return verify(
            await _storage.confirmSend((
              topic: topic,
              temporaryMessageId: id,
              fileName: name,
              size: size,
            )),
          );
        } on StorageTransportException catch (error) {
          if (error.problem != StorageTransportProblem.notFound &&
              error.problem != StorageTransportProblem.outcomeUnknown) {
            rethrow;
          }
        }
      }
      // A filename search can identify a previously dispatched object but
      // cannot prove it is absent. Never create a duplicate on an empty result.
      int? cursor;
      final cursors = <int>{};
      do {
        final page = await _storage.listDocuments(
          topic,
          cursor: cursor,
          fileName: name,
        );
        for (final candidate in page.items) {
          if (candidate.ref.topic != topic ||
              candidate.name != name ||
              candidate.size != size) {
            continue;
          }
          if (await _matches(staged, candidate)) return verify(candidate);
        }
        cursor = page.next;
        if (cursor != null && (cursor <= 0 || !cursors.add(cursor))) {
          throw _invalid;
        }
      } while (cursor != null);
      throw _retry;
    }

    db.execute('INSERT INTO cloud_snapshot_sends(name) VALUES(?)', [name]);
    try {
      final receipt = await _storage.sendDocument(topic, staged);
      if (receipt.pending case final pending?) {
        if (pending.topic != topic ||
            pending.fileName != name ||
            pending.size != size) {
          throw _retry;
        }
        db.execute(
          'UPDATE cloud_snapshot_sends SET pending = ? WHERE name = ?',
          [pending.temporaryMessageId, name],
        );
      }
      return verify(await receipt.confirmed);
    } on StorageTransportException catch (error) {
      if (error.rejectedBeforeAcceptance) {
        db.execute('DELETE FROM cloud_snapshot_sends WHERE name = ?', [name]);
      }
      rethrow;
    }
  }

  Future<bool> _matches(File staged, StorageDocument candidate) async {
    final remote = await downloadStorageDocument(
      _storage,
      candidate.ref,
      maxBytes: _archiveBytes,
    );
    try {
      final local = await staged.open();
      try {
        final copy = await remote.open();
        try {
          while (true) {
            final left = await local.read(65536);
            final right = await copy.read(65536);
            if (left.length != right.length) return false;
            if (left.isEmpty) return true;
            for (var i = 0; i < left.length; i++) {
              if (left[i] != right[i]) return false;
            }
          }
        } finally {
          await copy.close();
        }
      } finally {
        await local.close();
      }
    } finally {
      await _storage.releaseDownloadedDocument(candidate.ref);
    }
  }

  Future<bool> _tryCandidate(
    StorageDocument document,
    SecureKey master,
    void Function(CloudSnapshot, CloudCatalog) accept,
  ) async {
    try {
      await _withVerified(document, master, accept);
      return true;
    } on TvlException catch (error) {
      if (!_invalidCandidate(error)) rethrow;
      return false;
    } on StorageTransportException catch (error) {
      if (!_missingCandidate(error)) rethrow;
      return false;
    }
  }

  static bool _invalidCandidate(TvlException error) =>
      error.code == TvlErrorCode.authenticationFailed ||
      error.code == TvlErrorCode.invalidFormat ||
      error.code == TvlErrorCode.limitExceeded;

  static bool _missingCandidate(StorageTransportException error) =>
      error.problem == StorageTransportProblem.notFound ||
      error.problem == StorageTransportProblem.invalidDocument;

  Future<void> _withVerified(
    StorageDocument document,
    SecureKey master,
    void Function(CloudSnapshot, CloudCatalog) accept,
  ) async {
    final name = document.name;
    if (!_snapshotName.hasMatch(name)) throw _invalid;
    final id = name.substring(0, 32);
    final key = _snapshotKey(master, id);
    Directory? staging;
    CloudCatalog? scratch;
    try {
      final descriptor = await _descriptor(document, key);
      final root = await _directory();
      await root.create(recursive: true);
      staging = await root.createTemp('tevelum-snapshot-verify-');
      final catalog = scratch = CloudCatalog.open(
        File.fromUri(staging.uri.resolve('catalog.db')).path,
        sodium: _sodium,
        masterKey: key,
        installationId: _sodium.randombytes.buf(16),
      );
      final inserters = {
        for (final table in CloudCatalog.snapshotTables.keys)
          table: _insertStatement(catalog.database, table),
      };
      try {
        catalog.database.execute('BEGIN');
        for (final table
            in CloudCatalog.snapshotTables.keys.toList().reversed) {
          catalog.database.execute('DELETE FROM $table');
        }
        for (final part in descriptor.parts) {
          final ref = (topic: document.ref.topic, messageId: part.id);
          final info = await _storage.inspectDocument(ref);
          if (info.ref != ref ||
              info.name != part.name ||
              info.size != part.size) {
            throw _invalid;
          }
          await _readPart(info, key, inserters);
        }
        catalog.validateSnapshot();
        catalog.database.execute('COMMIT');
      } on SqliteException {
        throw _invalid;
      } finally {
        for (final statement in inserters.values) {
          statement.dispose();
        }
      }
      final check = catalog.database.select('PRAGMA quick_check(1)');
      if (check.length != 1 ||
          check.single.values.single != 'ok' ||
          catalog.tree.profile == null ||
          catalog.tree.lastMessageId != descriptor.snapshot.throughMessageId ||
          !catalog.containsMetadataMessage(
            descriptor.snapshot.throughMessageId,
          )) {
        throw _invalid;
      }
      accept(descriptor.snapshot, catalog);
    } on FormatException {
      throw _invalid;
    } finally {
      scratch?.close();
      await staging?.delete(recursive: true);
      key.dispose();
    }
  }

  Future<_Descriptor> _descriptor(
    StorageDocument document,
    SecureKey key,
  ) async {
    final output = BytesBuilder();
    await _decode(document, key, output.add);
    final bytes = output.takeBytes();
    try {
      final value = jsonDecode(utf8.decode(bytes));
      if (value
          case {
            'version': 1,
            'source': int source,
            'through': int through,
            'parts': List raw,
          }
          when source > 0 &&
              through > 0 &&
              raw.isNotEmpty &&
              raw.length <= _maxParts) {
        final parts = <_Part>[];
        final refs = <int>{};
        for (final part in raw) {
          if (part case [String name, int id, int size]
              when _partName.hasMatch(name) &&
                  name == _partFileName(key, parts.length) &&
                  id > 0 &&
                  id < document.ref.messageId &&
                  size > 0 &&
                  size <= _archiveBytes &&
                  refs.add(id)) {
            parts.add((name: name, id: id, size: size));
          } else {
            throw _invalid;
          }
        }
        return (
          snapshot: CloudSnapshot._(document.ref, source, through),
          parts: parts,
        );
      }
      throw _invalid;
    } finally {
      bytes.fillRange(0, bytes.length, 0);
    }
  }

  Future<void> _readPart(
    StorageDocument document,
    SecureKey key,
    Map<String, PreparedStatement> inserters,
  ) async {
    final lines = const Utf8Decoder()
        .bind(_decoded(document, key))
        .transform(const LineSplitter());
    await for (final line in lines) {
      if (jsonDecode(line) case [
        String name,
        List<dynamic> values,
      ] when inserters.containsKey(name) && values.isNotEmpty) {
        inserters[name]!.execute(values.map(_decodeColumn).toList());
      } else {
        throw _invalid;
      }
    }
  }

  Future<void> _decode(
    StorageDocument document,
    SecureKey key,
    void Function(Uint8List) consume,
  ) => _decoded(document, key).forEach(consume);

  Stream<Uint8List> _decoded(StorageDocument document, SecureKey key) async* {
    if (document.size == null ||
        document.size! <= 0 ||
        document.size! > _archiveBytes) {
      throw _invalid;
    }
    final file = await downloadStorageDocument(
      _storage,
      document.ref,
      maxBytes: _archiveBytes,
    );
    try {
      if (await file.length() != document.size) throw _invalid;
      final id = document.name.substring(0, 32);
      yield* _codec.decode(
        file.openRead(),
        masterKey: key,
        expectedKind: TvlKind.backup,
        plaintextLimit: _partBytes,
        onAuthenticatedHeader: (header) {
          if (_hex(header.objectId) != id) throw _invalid;
        },
      );
    } finally {
      await _storage.releaseDownloadedDocument(document.ref);
    }
  }

  static Iterable<Row> _rows(
    Database db,
    MapEntry<String, String> table,
  ) sync* {
    final key = table.value;
    final name = table.key;
    Object? after;
    while (true) {
      final rows = after == null
          ? db.select('SELECT * FROM $name ORDER BY $key LIMIT $_readRows')
          : db.select(
              'SELECT * FROM $name WHERE $key > ? ORDER BY $key LIMIT $_readRows',
              [after],
            );
      if (rows.isEmpty) return;
      for (final row in rows) {
        yield row;
      }
      after = rows.last[key];
    }
  }

  static PreparedStatement _insertStatement(
    Database db,
    String table, {
    bool merge = false,
  }) {
    final columns = db
        .select('PRAGMA table_info($table)')
        .map((column) => column['name'] as String)
        .toList(growable: false);
    if (columns.isEmpty) throw _invalid;
    final placeholders = List.filled(columns.length, '?');
    return db.prepare(
      'INSERT ${merge ? 'OR IGNORE ' : ''}INTO $table(${columns.join(',')})'
      ' VALUES(${placeholders.join(',')})',
    );
  }

  static void _copyRows(
    Database source,
    Database target,
    MapEntry<String, String> table, {
    required bool merge,
  }) {
    final insert = _insertStatement(target, table.key, merge: merge);
    try {
      for (final row in _rows(source, table)) {
        insert.execute(row.values.toList(growable: false));
      }
    } finally {
      insert.dispose();
    }
  }

  static Object? _encodeColumn(Object? value) =>
      value is Uint8List ? [base64Encode(value)] : value;

  static Object? _decodeColumn(Object? value) => switch (value) {
    null || String() || int() || double() => value,
    [String blob] => base64Decode(blob),
    _ => throw _invalid,
  };

  SecureKey _snapshotKey(SecureKey master, String id) {
    final bytes = _sodium.crypto.genericHash(
      message: ascii.encode('Tevelum cloud snapshot v1:${scope.chatId}:$id'),
      outLen: 32,
      key: master,
    );
    try {
      return _sodium.secureCopy(bytes);
    } finally {
      bytes.fillRange(0, bytes.length, 0);
    }
  }

  String _partFileName(SecureKey key, int index) {
    final bytes = _sodium.crypto.genericHash(
      message: ascii.encode('Tevelum snapshot part v1:$index'),
      outLen: 16,
      key: key,
    );
    return '${_hex(bytes)}.tvlc';
  }

  static Directory _staging(Directory parent, String id) {
    if (!_snapshotName.hasMatch('$id.tvls')) throw _invalid;
    return Directory.fromUri(parent.uri.resolve('tevelum-snapshot-draft-$id/'));
  }

  static Uint8List _objectId(String fileName) => Uint8List.fromList([
    for (var i = 0; i < 32; i += 2)
      int.parse(fileName.substring(i, i + 2), radix: 16),
  ]);

  static String _hex(List<int> bytes) =>
      bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();

  static bool _equalBytes(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    for (var index = 0; index < a.length; index++) {
      if (a[index] != b[index]) return false;
    }
    return true;
  }

  static void _ensureDraftSchema(Database db) {
    db.execute('''
      CREATE TABLE IF NOT EXISTS cloud_snapshot_draft(
        slot INTEGER PRIMARY KEY CHECK(slot = 1),
        id TEXT NOT NULL,
        topic INTEGER NOT NULL,
        source INTEGER NOT NULL,
        watermark INTEGER NOT NULL,
        parts INTEGER NOT NULL
      );
      CREATE TABLE IF NOT EXISTS cloud_snapshot_sends(
        name TEXT PRIMARY KEY,
        pending INTEGER,
        confirmed INTEGER
      );
    ''');
  }

  static void _ensureRetirementSchema(Database db) => db.execute('''
    CREATE TABLE IF NOT EXISTS $_retirementTable (
      topic_id INTEGER NOT NULL,
      message_id INTEGER NOT NULL,
      digest BLOB NOT NULL CHECK(length(digest) = 32),
      PRIMARY KEY(topic_id, message_id)
    )
  ''');
}

typedef _Part = ({String name, int id, int size});
typedef _Descriptor = ({CloudSnapshot snapshot, List<_Part> parts});
