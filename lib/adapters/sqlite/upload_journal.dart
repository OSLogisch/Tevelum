import 'dart:convert';
import 'dart:typed_data';

import 'package:sodium/sodium.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:tvl_core/tvl_core.dart';

import 'native_sqlite.dart';

import '../../services/remote_transfer_journal.dart';
import '../../services/storage_transport.dart';
import '../../services/upload_coordinator.dart';

enum UploadJournalError { conflict, corrupt, missingJob, unsupportedSchema }

final class UploadJournalException implements Exception {
  const UploadJournalException(this.code);
  final UploadJournalError code;

  @override
  String toString() => 'UploadJournalException(${code.name})';
}

/// Durable per-workspace ledger. Open a private SQLite path on the active
/// workspace worker. The adapter owns its connection and derived native key.
final class SqliteUploadJournal implements UploadJournal {
  SqliteUploadJournal._(this._db, this._sodium, this._rowKey, this._workspace);

  static const _schemaVersion = 1;
  static const _applicationId = 0x54564c55; // TVLU
  static const _maxPayload = 32 * 1024;
  static final _hex = RegExp(r'^[a-f0-9]+$');

  final Database _db;
  final Sodium _sodium;
  final SecureKey _rowKey;
  final String _workspace;
  bool _closed = false;

  static SqliteUploadJournal open({
    required String path,
    required Sodium sodium,
    required SecureKey masterKey,
    required Uint8List installationId,
    required String workspace,
  }) {
    _id(workspace);
    if (masterKey.length != 32) throw ArgumentError('Invalid master key');
    final bytes = sodium.crypto.genericHash(
      message: TvlKeyDomains.local(installationId, TvlLocalKey.row),
      key: masterKey,
      outLen: 32,
    );
    try {
      final key = sodium.secureCopy(bytes);
      Database? db;
      try {
        db = openVaultDatabase(
          path,
          sodium: sodium,
          masterKey: masterKey,
          installationId: installationId,
          verifyLegacy: (source) {
            if (source.userVersion != _schemaVersion ||
                source.select('PRAGMA application_id').single.values.single !=
                    _applicationId) {
              throw const UploadJournalException(
                UploadJournalError.unsupportedSchema,
              );
            }
            final existing = SqliteUploadJournal._(
              source,
              sodium,
              key,
              workspace,
            );
            final rows = source.select(
              'SELECT payload FROM upload_workspaces WHERE id = ?',
              [workspace],
            );
            if (rows.length != 1 ||
                existing._unseal(
                      'upload_workspaces',
                      [],
                      rows.single['payload'],
                    ) !=
                    'TVL1 upload journal') {
              _corrupt();
            }
          },
        );
        final journal = SqliteUploadJournal._(db, sodium, key, workspace);
        journal._initialize();
        return journal;
      } on VaultDatabaseException {
        db?.dispose();
        key.dispose();
        throw const UploadJournalException(UploadJournalError.corrupt);
      } catch (_) {
        db?.dispose();
        key.dispose();
        rethrow;
      }
    } finally {
      bytes.fillRange(0, bytes.length, 0);
    }
  }

  void close() {
    if (_closed) return;
    _closed = true;
    try {
      _db.dispose();
    } finally {
      _rowKey.dispose();
    }
  }

  @override
  void create(UploadPlan plan) {
    _id(plan.fileId);
    if (!_validPlan(plan)) throw ArgumentError('Invalid upload plan');
    _write(() {
      if (_jobRow(plan.fileId) != null) _conflict();
      _db.execute(
        'INSERT INTO jobs (workspace, id, payload) VALUES (?, ?, ?)',
        [_workspace, plan.fileId, _sealJob(plan, 1)],
      );
    });
  }

  bool hasJob(String fileId) => _jobRow(fileId) != null;

  /// Mirrors authenticated Telegram state into the existing local ledger. A
  /// matching local stage may still be needed by TDLib, so retain its path.
  void syncRemote(RemoteTransferJob remote, {UploadPlan? verifiedLocalPlan}) {
    final id = remote.plan.fileId;
    if (_jobRow(id) == null) create(verifiedLocalPlan ?? remote.plan);
    _write(() {
      final current = checkpoint(id);
      final plan = current.plan;
      if (plan.target != remote.plan.target ||
          plan.sourceFingerprint != remote.plan.sourceFingerprint ||
          plan.sourceBytes != remote.plan.sourceBytes ||
          plan.fragmentBytes != remote.plan.fragmentBytes ||
          plan.compressionMode != remote.plan.compressionMode ||
          current.nextOrdinal > remote.nextOrdinal)
        _conflict();
      final active = remote.active?.part;
      for (final incoming in [
        ...remote.confirmed.skip(current.nextOrdinal - 1),
        ?active,
      ]) {
        final ordinal = incoming.ordinal;
        final local = readPart(id, ordinal);
        if (local?.confirmedMessageId != null &&
            local?.confirmedMessageId != incoming.confirmedMessageId)
          _conflict();
        final matches =
            local?.artifact.containerHash == incoming.artifact.containerHash;
        final part = UploadPart(
          ordinal,
          matches ? local!.artifact : incoming.artifact,
          temporaryMessageId: matches ? local?.temporaryMessageId : null,
          confirmedMessageId: incoming.confirmedMessageId,
        );
        _db.execute(
          'INSERT OR REPLACE INTO job_parts (workspace, job, ordinal, payload) VALUES (?, ?, ?, ?)',
          [_workspace, id, ordinal, _sealPart(id, part)],
        );
      }
      // No active remote claim means the local reservation never dispatched,
      // or Telegram definitively rejected the dispatch.
      if (active == null && !remote.done) {
        _db.execute(
          'DELETE FROM job_parts WHERE workspace = ? AND job = ? AND ordinal = ?',
          [_workspace, id, remote.nextOrdinal],
        );
      }
      _db.execute(
        'UPDATE jobs SET payload = ? WHERE workspace = ? AND id = ?',
        [
          _sealJob(plan, remote.nextOrdinal, remoteJournal: true),
          _workspace,
          id,
        ],
      );
    });
  }

  Iterable<UploadCheckpoint> pendingForTopic(
    StorageTopicRef topic, {
    bool legacyOnly = false,
  }) sync* {
    String? cursor;
    while (true) {
      final rows = _db.select(
        'SELECT id FROM jobs WHERE workspace = ? '
        '${cursor == null ? "" : "AND id > ? "}ORDER BY id LIMIT 50',
        [_workspace, if (cursor != null) cursor],
      );
      for (final row in rows) {
        final id = row['id'] as String;
        final job = checkpoint(id);
        if (job.plan.target == topic &&
            (!legacyOnly || !job.plan.remoteJournal) &&
            !job.plan.sourceRef.startsWith('document:archive:') &&
            job.nextOrdinal <= job.plan.manifestOrdinal) {
          yield job;
        }
        cursor = id;
      }
      if (rows.length < 50) return;
    }
  }

  @override
  UploadCheckpoint checkpoint(String fileId) {
    _id(fileId);
    final row = _jobRow(fileId);
    if (row == null) {
      throw const UploadJournalException(UploadJournalError.missingJob);
    }
    final value = _unseal('jobs', [fileId], row['payload']);
    final fields = value is List && value.length == 11
        ? [...value, false]
        : value;
    if (fields
        case [
          final String sourceRef,
          final String sourceFingerprint,
          final int accountId,
          final int chatId,
          final int topicId,
          final int fragmentCount,
          final int sourceBytes,
          final int modifiedEpochMs,
          final int fragmentBytes,
          final int compressionMode,
          final int nextOrdinal,
          final bool remoteJournal,
        ]
        when compressionMode >= 0 &&
            compressionMode < TvlCompressionMode.values.length) {
      final plan = UploadPlan(
        fileId: fileId,
        sourceRef: sourceRef,
        sourceFingerprint: sourceFingerprint,
        target: (
          scope: (accountId: accountId, chatId: chatId),
          topicId: topicId,
        ),
        fragmentCount: fragmentCount,
        sourceBytes: sourceBytes,
        modifiedEpochMs: modifiedEpochMs,
        fragmentBytes: fragmentBytes,
        compressionMode: TvlCompressionMode.values[compressionMode],
        remoteJournal: remoteJournal,
      );
      if (_validPlan(plan) &&
          nextOrdinal >= 1 &&
          nextOrdinal <= plan.manifestOrdinal + 1) {
        return (plan: plan, nextOrdinal: nextOrdinal);
      }
    }
    return _corrupt();
  }

  @override
  UploadPart? readPart(String fileId, int ordinal) {
    _id(fileId);
    _ordinal(ordinal);
    final rows = _db.select(
      '''SELECT CASE WHEN length(payload) <= $_maxPayload THEN payload END AS payload
           FROM job_parts WHERE workspace = ? AND job = ? AND ordinal = ?''',
      [_workspace, fileId, ordinal],
    );
    if (rows.isEmpty) return null;
    final value = _unseal('job_parts', [
      fileId,
      '$ordinal',
    ], rows.single['payload']);
    // Existing journal rows have no explicit retry deadline.
    final fields = value is List && value.length == 8
        ? [...value, null]
        : value;
    if (fields case [
      final String path,
      final int storedBytes,
      final String containerHash,
      final int plaintextBytes,
      final String plaintextHash,
      final int compression,
      final int? temporary,
      final int? confirmed,
      final int? retryAtMs,
    ] when compression >= 0 && compression < TvlCompression.values.length) {
      final artifact = (
        path: path,
        storedBytes: storedBytes,
        containerHash: containerHash,
        plaintextBytes: plaintextBytes,
        plaintextHash: plaintextHash,
        compression: TvlCompression.values[compression],
      );
      if (_validArtifact(artifact) &&
          temporary != 0 &&
          (confirmed == null || confirmed > 0) &&
          (retryAtMs == null ||
              (retryAtMs > 0 &&
                  retryAtMs <= 8640000000000000 &&
                  temporary == null &&
                  confirmed == null))) {
        return UploadPart(
          ordinal,
          artifact,
          temporaryMessageId: temporary,
          confirmedMessageId: confirmed,
          retryAt: retryAtMs == null
              ? null
              : DateTime.fromMillisecondsSinceEpoch(retryAtMs, isUtc: true),
        );
      }
    }
    return _corrupt();
  }

  @override
  bool writeIntent(String fileId, int ordinal, UploadArtifact artifact) {
    _ordinal(ordinal);
    if (!_validArtifact(artifact))
      throw ArgumentError('Invalid upload artifact');
    return _write(() {
      final current = checkpoint(fileId);
      if (current.nextOrdinal != ordinal ||
          ordinal > current.plan.manifestOrdinal ||
          readPart(fileId, ordinal) != null) {
        return false;
      }
      _db.execute(
        'INSERT INTO job_parts (workspace, job, ordinal, payload) '
        'VALUES (?, ?, ?, ?)',
        [
          _workspace,
          fileId,
          ordinal,
          _sealPart(fileId, UploadPart(ordinal, artifact)),
        ],
      );
      return true;
    });
  }

  @override
  void deferRejectedDispatch(String fileId, int ordinal, DateTime retryAt) {
    if (retryAt.millisecondsSinceEpoch <= 0) {
      throw ArgumentError('Invalid upload retry deadline');
    }
    _write(() {
      final part = readPart(fileId, ordinal) ?? _conflict();
      if (checkpoint(fileId).nextOrdinal != ordinal ||
          part.temporaryMessageId != null ||
          part.confirmedMessageId != null ||
          part.retryAt != null) {
        _conflict();
      }
      _replacePart(
        fileId,
        UploadPart(ordinal, part.artifact, retryAt: retryAt),
      );
    });
  }

  @override
  bool claimRetry(String fileId, int ordinal, DateTime retryAt, DateTime now) =>
      _write(() {
        final part = readPart(fileId, ordinal);
        if (checkpoint(fileId).nextOrdinal != ordinal ||
            part == null ||
            part.retryAt != retryAt ||
            now.isBefore(retryAt)) {
          return false;
        }
        _replacePart(fileId, UploadPart(ordinal, part.artifact));
        return true;
      });

  @override
  void recordTemporary(String fileId, int ordinal, int messageId) {
    if (messageId == 0) throw ArgumentError('Invalid temporary message ID');
    _write(() {
      final part = readPart(fileId, ordinal) ?? _conflict();
      if (part.temporaryMessageId == messageId) return;
      if (part.temporaryMessageId != null || part.retryAt != null) _conflict();
      _replacePart(
        fileId,
        UploadPart(
          ordinal,
          part.artifact,
          temporaryMessageId: messageId,
          confirmedMessageId: part.confirmedMessageId,
        ),
      );
    });
  }

  @override
  void confirm(String fileId, int ordinal, int messageId) {
    if (messageId <= 0) throw ArgumentError('Invalid confirmed message ID');
    _write(() {
      final part = readPart(fileId, ordinal) ?? _conflict();
      if (part.confirmedMessageId == messageId) return;
      if (part.confirmedMessageId != null || part.retryAt != null) _conflict();
      _replacePart(
        fileId,
        UploadPart(
          ordinal,
          part.artifact,
          temporaryMessageId: part.temporaryMessageId,
          confirmedMessageId: messageId,
        ),
      );
    });
  }

  @override
  void advance(String fileId, int ordinal) {
    _ordinal(ordinal);
    _write(() {
      final current = checkpoint(fileId);
      if (ordinal < current.nextOrdinal) return;
      if (ordinal != current.nextOrdinal ||
          ordinal > current.plan.manifestOrdinal ||
          readPart(fileId, ordinal)?.confirmedMessageId == null) {
        _conflict();
      }
      _db.execute(
        'UPDATE jobs SET payload = ? WHERE workspace = ? AND id = ?',
        [_sealJob(current.plan, ordinal + 1), _workspace, fileId],
      );
    });
  }

  @override
  Iterable<UploadPart> confirmedFragments(UploadCheckpoint checkpoint) sync* {
    final plan = checkpoint.plan;
    for (
      var ordinal = 1;
      ordinal <= plan.fragmentCount && ordinal < checkpoint.nextOrdinal;
      ordinal++
    ) {
      final part = readPart(plan.fileId, ordinal);
      if (part == null || part.confirmedMessageId == null) _corrupt();
      yield part;
    }
  }

  Row? _jobRow(String fileId) {
    final rows = _db.select(
      '''SELECT CASE WHEN length(payload) <= $_maxPayload THEN payload END AS payload
           FROM jobs WHERE workspace = ? AND id = ?''',
      [_workspace, fileId],
    );
    return rows.isEmpty ? null : rows.single;
  }

  void _replacePart(String fileId, UploadPart part) {
    _db.execute(
      'UPDATE job_parts SET payload = ? WHERE workspace = ? AND job = ? AND ordinal = ?',
      [_sealPart(fileId, part), _workspace, fileId, part.ordinal],
    );
  }

  Uint8List _sealJob(UploadPlan plan, int nextOrdinal, {bool? remoteJournal}) =>
      _seal(
        'jobs',
        [plan.fileId],
        [
          plan.sourceRef,
          plan.sourceFingerprint,
          plan.target.scope.accountId,
          plan.target.scope.chatId,
          plan.target.topicId,
          plan.fragmentCount,
          plan.sourceBytes,
          plan.modifiedEpochMs,
          plan.fragmentBytes,
          plan.compressionMode.index,
          nextOrdinal,
          if (remoteJournal ?? plan.remoteJournal) true,
        ],
      );

  Uint8List _sealPart(String fileId, UploadPart part) => _seal(
    'job_parts',
    [fileId, '${part.ordinal}'],
    [
      part.artifact.path,
      part.artifact.storedBytes,
      part.artifact.containerHash,
      part.artifact.plaintextBytes,
      part.artifact.plaintextHash,
      part.artifact.compression.index,
      part.temporaryMessageId,
      part.confirmedMessageId,
      part.retryAt?.millisecondsSinceEpoch,
    ],
  );

  Uint8List _seal(String table, List<String> ids, Object value) {
    final nonce = _sodium.randombytes.buf(24);
    final message = utf8.encode(jsonEncode(value));
    try {
      if (message.length > _maxPayload - 40) {
        throw ArgumentError('Upload journal payload is too long');
      }
      final cipher = _sodium.crypto.aeadXChaCha20Poly1305IETF.encrypt(
        message: message,
        nonce: nonce,
        key: _rowKey,
        additionalData: _ad(table, ids),
      );
      return Uint8List.fromList([...nonce, ...cipher]);
    } finally {
      message.fillRange(0, message.length, 0);
    }
  }

  Object? _unseal(String table, List<String> ids, Object? blob) {
    if (blob is! Uint8List || blob.length < 40 || blob.length > _maxPayload) {
      return _corrupt();
    }
    Uint8List? clear;
    try {
      clear = _sodium.crypto.aeadXChaCha20Poly1305IETF.decrypt(
        cipherText: Uint8List.sublistView(blob, 24),
        nonce: Uint8List.sublistView(blob, 0, 24),
        key: _rowKey,
        additionalData: _ad(table, ids),
      );
      return jsonDecode(utf8.decode(clear));
    } on SodiumException {
      return _corrupt();
    } on FormatException {
      return _corrupt();
    } finally {
      clear?.fillRange(0, clear.length, 0);
    }
  }

  Uint8List _ad(String table, List<String> ids) => utf8.encode(
    jsonEncode([
      _schemaVersion,
      table,
      'payload',
      [_workspace, ...ids],
    ]),
  );

  T _write<T>(T Function() action) {
    _db.execute('BEGIN IMMEDIATE');
    try {
      final result = action();
      _db.execute('COMMIT');
      return result;
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
  }

  void _initialize() {
    _db.execute('PRAGMA foreign_keys = ON');
    _db.execute('PRAGMA trusted_schema = OFF');
    _db.execute('PRAGMA busy_timeout = 1500');
    _db.execute('PRAGMA synchronous = FULL');
    _db.execute('PRAGMA wal_autocheckpoint = 256');
    _write(() {
      final version = _db.userVersion;
      final applicationId = _db
          .select('PRAGMA application_id')
          .single
          .values
          .single;
      if (version == 0 &&
          applicationId == 0 &&
          _db
              .select(
                "SELECT 1 FROM sqlite_master WHERE name NOT LIKE 'sqlite_%' LIMIT 1",
              )
              .isEmpty) {
        _db.execute(_schema);
        _db.userVersion = _schemaVersion;
        _db.execute('PRAGMA application_id = $_applicationId');
      } else if (version != _schemaVersion || applicationId != _applicationId) {
        throw const UploadJournalException(
          UploadJournalError.unsupportedSchema,
        );
      }
      const text = 'TVL1 upload journal';
      final rows = _db.select(
        '''SELECT CASE WHEN length(payload) <= $_maxPayload THEN payload END AS payload
             FROM upload_workspaces WHERE id = ?''',
        [_workspace],
      );
      if (rows.isEmpty) {
        _db.execute(
          'INSERT INTO upload_workspaces (id, payload) VALUES (?, ?)',
          [_workspace, _seal('upload_workspaces', [], text)],
        );
      } else if (_unseal('upload_workspaces', [], rows.single['payload']) !=
          text) {
        _corrupt();
      }
    });
    _db.execute('PRAGMA journal_mode = WAL');
  }

  static bool _validPlan(UploadPlan plan) =>
      _privateRef(plan.sourceRef) &&
      _isHex(plan.sourceFingerprint, 64) &&
      plan.target.scope.accountId > 0 &&
      plan.target.scope.chatId < 0 &&
      plan.target.topicId > 0 &&
      plan.target.topicId <= 0x7fffffff &&
      plan.fragmentCount > 0 &&
      plan.fragmentCount <= TvlHeader.maxFragments &&
      plan.sourceBytes >= 0 &&
      plan.modifiedEpochMs.abs() <= 8640000000000000 &&
      plan.fragmentBytes > TvlHeader.length + 26 &&
      plan.fragmentBytes <= TvlHeader.maxFragmentBytes &&
      plan.fragmentCount ==
          (plan.sourceBytes == 0
              ? 1
              : (plan.sourceBytes - 1) ~/
                        TvlArchive.fragmentCapacity(plan.fragmentBytes) +
                    1);

  static bool _validArtifact(UploadArtifact artifact) =>
      _privateRef(artifact.path) &&
      artifact.storedBytes >=
          TvlHeader.length + 4 + TvlRecords.minCiphertextBytes &&
      artifact.storedBytes <= TvlHeader.maxFragmentBytes &&
      artifact.plaintextBytes >= 0 &&
      _isHex(artifact.containerHash, 64) &&
      _isHex(artifact.plaintextHash, 64);

  static bool _privateRef(String value) =>
      value.isNotEmpty && value.length <= 4096 && !value.contains('\u0000');

  static bool _isHex(String value, int length) =>
      value.length == length && _hex.hasMatch(value);

  static void _id(String id) {
    if (!_isHex(id, 32)) throw ArgumentError('Invalid upload ID');
  }

  static void _ordinal(int ordinal) {
    if (ordinal < 1 || ordinal > TvlHeader.maxFragments + 1) {
      throw ArgumentError('Invalid upload ordinal');
    }
  }

  static Never _corrupt() =>
      throw const UploadJournalException(UploadJournalError.corrupt);
  static Never _conflict() =>
      throw const UploadJournalException(UploadJournalError.conflict);

  static const _schema = '''
    CREATE TABLE upload_workspaces (
      id TEXT PRIMARY KEY NOT NULL,
      payload BLOB NOT NULL
    ) WITHOUT ROWID;
    CREATE TABLE jobs (
      workspace TEXT NOT NULL REFERENCES upload_workspaces(id),
      id TEXT NOT NULL,
      payload BLOB NOT NULL,
      PRIMARY KEY (workspace, id)
    ) WITHOUT ROWID;
    CREATE TABLE job_parts (
      workspace TEXT NOT NULL,
      job TEXT NOT NULL,
      ordinal INTEGER NOT NULL CHECK (ordinal BETWEEN 1 AND 1000000),
      payload BLOB NOT NULL,
      PRIMARY KEY (workspace, job, ordinal),
      FOREIGN KEY (workspace, job) REFERENCES jobs(workspace, id)
    ) WITHOUT ROWID;
  ''';
}
