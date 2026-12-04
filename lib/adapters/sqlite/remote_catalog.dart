import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:sodium/sodium.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:tvl_core/tvl_core.dart';

import '../../services/remote_manifest_index.dart';
import '../../services/storage_transport.dart';
import '../../services/telegram_direct_files.dart';
import 'catalog_repository.dart';

typedef RemoteCatalogCursor = ({String objectId, int messageId});

/// The next document page for an in-progress rebuild. A null cursor starts
/// at the beginning. A completed rebuild has no remaining cursor.
typedef RemoteCatalogRebuildCheckpoint = ({int? cursor, bool completed});

/// Cached evidence about a previously authenticated manifest. A caller must
/// recheck the remote revision before a restore or destructive operation.
typedef CachedRemoteManifest = ({
  String objectId,
  StorageDocumentRef ref,
  RemoteManifestMetadata metadata,
  String fingerprint,
});

/// One topic's connection to a rebuildable cache, kept separate from the
/// catalog that owns virtual folders and unsynced organizational data.
final class SqliteRemoteCatalog {
  SqliteRemoteCatalog._(
    this._db,
    this._sodium,
    this._key,
    this.workspace,
    this.topic,
  );

  static const _legacySchemaVersion = 1;
  static const _directSchema =
      """
    CREATE TABLE remote_direct_files (
      workspace TEXT NOT NULL,
      account_id INTEGER NOT NULL,
      chat_id INTEGER NOT NULL,
      topic_id INTEGER NOT NULL,
      message_id INTEGER NOT NULL,
      payload BLOB NOT NULL CHECK (length(payload) BETWEEN 40 AND ${_maximumPayload + 40}),
      PRIMARY KEY (workspace, account_id, chat_id, topic_id, message_id)
    ) WITHOUT ROWID;
  """;

  static const _checkpointSchemaVersion = 2;
  static const _previousSchemaVersion = 3;
  static const _schemaVersion = 4;
  // A new SQLite schema must preserve the AEAD domains of existing rows.
  static const _manifestRowVersion = 1;
  static const _checkpointRowVersion = 2;
  static const _applicationId = 0x54564c52;
  static const _pageSize = 50;
  static const _maximumPayload = 16 * 1024;
  static final _objectId = RegExp(r'^[0-9a-f]{32}$');
  static final _fingerprint = RegExp(r'^[0-9a-f]{64}$');

  final Database _db;
  final Sodium _sodium;
  final SecureKey _key;
  final String workspace;
  final StorageTopicRef topic;
  bool _closed = false;

  static SqliteRemoteCatalog open({
    required String path,
    required Sodium sodium,
    required SecureKey masterKey,
    required Uint8List installationId,
    required String workspace,
    required StorageTopicRef topic,
    bool readOnly = false,
  }) {
    if (!_matches(_objectId, workspace) ||
        masterKey.length != 32 ||
        topic.scope.accountId <= 0 ||
        topic.scope.chatId >= 0 ||
        topic.topicId <= 0) {
      throw ArgumentError('Invalid remote catalog scope');
    }
    final derived = sodium.crypto.genericHash(
      message: TvlKeyDomains.local(installationId, TvlLocalKey.row),
      key: masterKey,
      outLen: 32,
    );
    SecureKey? key;
    Database? db;
    try {
      key = sodium.secureCopy(derived);
      db = _connect(path, readOnly: readOnly);
      final catalog = SqliteRemoteCatalog._(db, sodium, key, workspace, topic);
      if (!readOnly) catalog._initialize(path);
      return catalog;
    } catch (_) {
      db?.dispose();
      key?.dispose();
      rethrow;
    } finally {
      derived.fillRange(0, derived.length, 0);
    }
  }

  /// Enumerate stable topic IDs with cached manifests in one selected group.
  /// IDs are routing information. File names are authenticated on readPage.
  static StoragePage<int, int> readTopics({
    required String path,
    required String workspace,
    required StorageScope scope,
    int? after,
    int limit = _pageSize,
  }) {
    if (!_matches(_objectId, workspace) ||
        scope.accountId <= 0 ||
        scope.chatId >= 0 ||
        (after != null && after <= 0) ||
        limit < 1 ||
        limit > _pageSize) {
      throw ArgumentError('Invalid remote catalog topic page');
    }
    final db = _connect(path, readOnly: true);
    try {
      const filter =
          'WHERE workspace = ? AND account_id = ? AND chat_id = ? AND topic_id > ?';
      final scopeKey = [workspace, scope.accountId, scope.chatId, after ?? 0];
      final direct = db.userVersion >= _schemaVersion;
      final rows = db.select(
        'SELECT DISTINCT topic_id FROM remote_manifests $filter AND deleted = 0 '
        '${direct ? "UNION SELECT topic_id FROM remote_direct_files $filter " : ""}'
        'ORDER BY topic_id LIMIT ?',
        [...scopeKey, if (direct) ...scopeKey, limit + 1],
      );
      final items = List<int>.unmodifiable(
        rows.take(limit).map((row) => row['topic_id'] as int),
      );
      return StoragePage(items, rows.length > limit ? items.last : null);
    } finally {
      db.dispose();
    }
  }

  static Database _connect(String path, {required bool readOnly}) {
    final db = sqlite3.open(
      path,
      mode: readOnly ? OpenMode.readOnly : OpenMode.readWriteCreate,
    );
    try {
      db.execute('PRAGMA busy_timeout = 1500');
      db.execute('PRAGMA trusted_schema = OFF');
      if (readOnly &&
          (_readApplicationId(db) != _applicationId ||
              (db.userVersion != _legacySchemaVersion &&
                  db.userVersion != _checkpointSchemaVersion &&
                  db.userVersion != _previousSchemaVersion &&
                  db.userVersion != _schemaVersion))) {
        throw const CatalogException(CatalogError.unsupportedSchema);
      }
      return db;
    } catch (_) {
      db.dispose();
      rethrow;
    }
  }

  /// Returns null if a rebuild has never been recorded for this exact topic.
  RemoteCatalogRebuildCheckpoint? readRebuildCheckpoint() {
    if (_db.userVersion == _legacySchemaVersion) return null;
    final rows = _db.select(
      'SELECT $_payloadProjection FROM remote_rebuild_checkpoints '
      'WHERE $_where',
      _scope,
    );
    if (rows.isEmpty) return null;
    final data = _unseal(rows.single['payload'], _checkpointAd());
    if (data case [
      final int? cursor,
      final bool completed,
    ] when _validCheckpoint(cursor, completed)) {
      return (cursor: cursor, completed: completed);
    }
    throw _corrupt;
  }

  /// Advance only after the corresponding manifest page has been committed.
  void writeRebuildCheckpoint(RemoteCatalogRebuildCheckpoint checkpoint) {
    final (:cursor, :completed) = checkpoint;
    if (!_validCheckpoint(cursor, completed)) {
      throw ArgumentError('Invalid remote catalog rebuild checkpoint');
    }
    final payload = _seal(_checkpointAd(), [cursor, completed]);
    _write(() {
      _db.execute(
        'INSERT INTO remote_rebuild_checkpoints '
        '(workspace, account_id, chat_id, topic_id, payload) '
        'VALUES (?, ?, ?, ?, ?) '
        'ON CONFLICT(workspace, account_id, chat_id, topic_id) '
        'DO UPDATE SET payload = excluded.payload',
        [..._scope, payload],
      );
    });
  }

  static bool _validCheckpoint(int? cursor, bool completed) =>
      cursor == null || (!completed && cursor > 0);

  Uint8List _checkpointAd() => _ad(
    _checkpointRowVersion,
    'remote_rebuild_checkpoints',
    'payload',
    _scope,
  );

  /// Index at most one transport page. The caller should apply overlapping
  /// scans in order. Hints and failed authentication never create evidence.
  void putPage(Iterable<RemoteManifestFile> page) {
    final pageRows = page.take(_pageSize + 1).toList(growable: false);
    if (pageRows.length > _pageSize)
      throw ArgumentError('Too many cached rows');
    final revisions = <(CachedRemoteManifest, String?)>[];
    for (final item in pageRows) {
      if (item.topic != topic || !_matches(_objectId, item.objectId)) {
        throw ArgumentError('Remote catalog scope mismatch');
      }
      for (final revision in item.revisions) {
        final ref = revision.document.ref;
        _checkRef(ref);
        if (revisions.length == _pageSize) {
          throw ArgumentError('Too many cached revisions');
        }
        revisions.add((
          (
            objectId: item.objectId,
            ref: ref,
            metadata: revision.manifest,
            fingerprint: revision.fingerprint,
          ),
          revision.document.revision,
        ));
      }
    }
    _write(() {
      for (final (evidence, revision) in revisions) {
        final ref = evidence.ref;
        final existing = _lookup(ref);
        if (existing != null) {
          final current = _decode(existing);
          if (current == null ||
              (current.fingerprint == evidence.fingerprint &&
                  revision == null)) {
            continue;
          }
        }
        _db.execute(
          'INSERT INTO remote_manifests '
          '(workspace, account_id, chat_id, topic_id, message_id, object_id, deleted, payload) '
          'VALUES (?, ?, ?, ?, ?, ?, 0, ?) '
          'ON CONFLICT(workspace, account_id, chat_id, topic_id, message_id) '
          'DO UPDATE SET object_id = excluded.object_id, payload = excluded.payload',
          [
            ..._scope,
            ref.messageId,
            evidence.objectId,
            _seal(_manifestAd(evidence.objectId, ref.messageId, false), [
              evidence.fingerprint,
              evidence.metadata.name,
              evidence.metadata.size,
              evidence.metadata.mime,
              evidence.metadata.uploaded.millisecondsSinceEpoch,
              evidence.metadata.modified?.millisecondsSinceEpoch,
              evidence.metadata.partCount,
              if (revision != null) revision,
            ]),
          ],
        );
      }
    });
  }

  void putDirectFiles(
    List<CachedDirectFile> files, {
    List<int> removed = const [],
  }) {
    if (files.length > 100 || removed.length > 100)
      throw ArgumentError('Too many direct file updates');
    _write(() {
      for (final id in removed) {
        _db.execute(
          'DELETE FROM remote_direct_files WHERE $_where AND message_id = ?',
          [..._scope, id],
        );
      }
      for (final (:document, :status) in files) {
        _checkRef(document.ref);
        if (!TelegramDirectFiles.visible(document) ||
            document.name.length > 1024)
          continue;
        final id = document.ref.messageId;
        final prior = readDirectFile(id);
        final state =
            status == DirectFileStatus.unknown &&
                document.revision != null &&
                document.revision == prior?.document.revision &&
                TelegramDirectFiles.id(document) ==
                    TelegramDirectFiles.id(prior!.document)
            ? prior.status
            : status;
        _db.execute(
          'INSERT OR REPLACE INTO remote_direct_files VALUES (?, ?, ?, ?, ?, ?)',
          [
            ..._scope,
            id,
            _seal(_directAd(id), [
              document.name,
              document.size,
              document.sentAt.millisecondsSinceEpoch,
              document.mediaKind.name,
              document.mimeType,
              document.revision,
              state.name,
            ]),
          ],
        );
      }
    });
  }

  StoragePage<CachedDirectFile, int> readDirectFiles({int? after}) {
    if (_db.userVersion < _schemaVersion) return const StoragePage([], null);
    final rows = _db.select(
      'SELECT message_id, $_payloadProjection FROM remote_direct_files '
      'WHERE $_where AND message_id > ? ORDER BY message_id LIMIT ?',
      [..._scope, after ?? 0, _pageSize + 1],
    );
    final files = rows.take(_pageSize).map(_decodeDirect).toList();
    return StoragePage(
      files,
      rows.length > _pageSize ? files.last.document.ref.messageId : null,
    );
  }

  CachedDirectFile? readDirectFile(int id) {
    if (_db.userVersion < _schemaVersion) return null;
    final rows = _db.select(
      'SELECT message_id, $_payloadProjection FROM remote_direct_files WHERE $_where AND message_id = ?',
      [..._scope, id],
    );
    return rows.isEmpty ? null : _decodeDirect(rows.single);
  }

  Uint8List _directAd(int id) =>
      _ad(1, 'remote_direct_files', 'payload', [..._scope, id]);

  CachedDirectFile _decodeDirect(Row row) {
    final id = row['message_id'] as int;
    final data = _unseal(row['payload'], _directAd(id));
    if (data case [
      String name,
      int? size,
      int sent,
      String kind,
      String? mime,
      String? revision,
      String status,
    ]) {
      return (
        document: StorageDocument(
          ref: (topic: topic, messageId: id),
          name: name,
          size: size,
          sentAt: DateTime.fromMillisecondsSinceEpoch(sent, isUtc: true),
          revision: revision,
          mediaKind: StorageMediaKind.values.byName(kind),
          mimeType: mime,
        ),
        status: DirectFileStatus.values.byName(status),
      );
    }
    throw _corrupt;
  }

  /// Only an authenticated row with a matching transport revision can skip
  /// a metadata download. A confirmed tombstone also suppresses stale pages.
  bool alreadyIndexed(StorageDocument document) {
    _checkRef(document.ref);
    final row = _lookup(document.ref);
    if (row == null) return false;
    final current = _decode(row);
    if (current == null) return true;
    if (document.revision == null ||
        document.name != '${current.objectId}.tvlm') {
      return false;
    }
    final payload = _unseal(
      row['payload'],
      _manifestAd(current.objectId, document.ref.messageId, false),
    );
    if (payload case [_, _, _, _, _, _, _, final String revision]) {
      return revision == document.revision;
    }
    return false;
  }

  List<List<Object?>> snapshotRows({required int limit}) {
    final rows = _db.select(
      'SELECT $_rowProjection FROM remote_manifests '
      'WHERE $_where AND deleted = 0 ORDER BY message_id LIMIT ?',
      [..._scope, limit + 1],
    );
    if (rows.length > limit) throw const CatalogException(CatalogError.limit);
    return rows.map((row) {
      final manifest = _decode(row)!;
      return <Object?>[
        manifest.ref.messageId,
        manifest.objectId,
        _unseal(
          row['payload'],
          _manifestAd(manifest.objectId, manifest.ref.messageId, false),
        ),
      ];
    }).toList();
  }

  /// Import only missing cache evidence. Live writes and tombstones win.
  void importSnapshotRows(List<Object?> rows) {
    _write(() {
      for (final row in rows) {
        final (id, objectId, metadata) = validateSnapshotRow(row);
        _db.execute(
          'INSERT OR IGNORE INTO remote_manifests '
          '(workspace, account_id, chat_id, topic_id, message_id, object_id, deleted, payload) '
          'VALUES (?, ?, ?, ?, ?, ?, 0, ?)',
          [
            ..._scope,
            id,
            objectId,
            _seal(_manifestAd(objectId, id, false), metadata),
          ],
        );
      }
    });
  }

  static (int, String, List<Object?>) validateSnapshotRow(Object? row) {
    if (row case [
      int id,
      String objectId,
      List<Object?> fields,
    ] when id > 0 && _matches(_objectId, objectId)) {
      final values = fields.length == 8 && fields.last is String
          ? fields.sublist(0, 7)
          : fields;
      if (values
          case [
            String digest,
            String name,
            int size,
            String? mime,
            int uploaded,
            int? modified,
            int count,
          ]
          when _matches(_fingerprint, digest) &&
              size >= 0 &&
              count > 0 &&
              name.length <= _maximumPayload &&
              (mime?.length ?? 0) <= _maximumPayload) {
        try {
          DateTime.fromMillisecondsSinceEpoch(uploaded);
          if (modified != null) DateTime.fromMillisecondsSinceEpoch(modified);
          if (utf8.encode(jsonEncode(fields)).length <= _maximumPayload) {
            return (id, objectId, fields);
          }
        } on RangeError {
          throw const FormatException('Invalid snapshot manifest date');
        }
      }
    }
    throw const FormatException('Invalid snapshot manifest');
  }

  StoragePage<CachedRemoteManifest, RemoteCatalogCursor> readPage({
    RemoteCatalogCursor? after,
    int limit = _pageSize,
  }) {
    if (limit < 1 ||
        limit > _pageSize ||
        (after != null &&
            (!_matches(_objectId, after.objectId) || after.messageId <= 0))) {
      throw ArgumentError('Invalid remote catalog page');
    }
    final rows = _db.select(
      'SELECT $_rowProjection FROM remote_manifests '
      'WHERE $_where AND deleted = 0 '
      '${after == null ? "" : "AND (object_id, message_id) > (?, ?) "}'
      'ORDER BY object_id, message_id LIMIT ?',
      [
        ..._scope,
        if (after != null) ...[after.objectId, after.messageId],
        limit + 1,
      ],
    );
    final items = List<CachedRemoteManifest>.unmodifiable(
      rows.take(limit).map((row) => _decode(row) ?? (throw _corrupt)),
    );
    final last = rows.length > limit ? items.last : null;
    return StoragePage(
      items,
      last == null
          ? null
          : (objectId: last.objectId, messageId: last.ref.messageId),
    );
  }

  ({String? name, bool deleted}) lookupTrashFile(String objectId) {
    if (!_matches(_objectId, objectId)) {
      throw ArgumentError('Invalid remote object ID');
    }
    final rows = _db.select(
      'SELECT $_rowProjection FROM remote_manifests '
      'WHERE $_where AND object_id = ? ORDER BY deleted, message_id LIMIT 1',
      [..._scope, objectId],
    );
    if (rows.isEmpty) return (name: null, deleted: false);
    final live = _decode(rows.single);
    return (name: live?.metadata.name, deleted: live == null);
  }

  /// Call only after the remote deletion of this exact revision was confirmed.
  /// An older scan cannot resurrect the deleted message.
  bool recordVerifiedDeletion(
    StorageDocumentRef ref, {
    required String expectedFingerprint,
  }) {
    _checkRef(ref);
    if (!_matches(_fingerprint, expectedFingerprint)) {
      throw ArgumentError('Invalid manifest fingerprint');
    }
    return _write(() {
      final row = _lookup(ref);
      if (row == null) return false;
      final prior = _decode(row);
      if (prior == null || prior.fingerprint != expectedFingerprint)
        return false;
      _db.execute(
        'UPDATE remote_manifests SET deleted = 1, payload = ? '
        'WHERE $_where AND message_id = ?',
        [
          _seal(_manifestAd(prior.objectId, ref.messageId, true), [
            expectedFingerprint,
          ]),
          ..._scope,
          ref.messageId,
        ],
      );
      return true;
    });
  }

  void close() {
    if (_closed) return;
    _closed = true;
    try {
      _db.dispose();
    } finally {
      _key.dispose();
    }
  }

  List<Object> get _scope => [
    workspace,
    topic.scope.accountId,
    topic.scope.chatId,
    topic.topicId,
  ];

  static const _where =
      'workspace = ? AND account_id = ? AND chat_id = ? AND topic_id = ?';
  static const _corrupt = CatalogException(CatalogError.corrupt);
  static const _rowProjection =
      'object_id, message_id, deleted, $_payloadProjection';
  static const _payloadProjection =
      'CASE WHEN length(payload) BETWEEN 40 AND ${_maximumPayload + 40} '
      'THEN payload END AS payload';

  void _checkRef(StorageDocumentRef ref) {
    if (ref.topic != topic || ref.messageId <= 0) {
      throw ArgumentError('Remote catalog reference out of scope');
    }
  }

  Row? _lookup(StorageDocumentRef ref) {
    final rows = _db.select(
      'SELECT $_rowProjection FROM remote_manifests '
      'WHERE $_where AND message_id = ?',
      [..._scope, ref.messageId],
    );
    return rows.isEmpty ? null : rows.single;
  }

  CachedRemoteManifest? _decode(Map<String, Object?> row) {
    final objectId = row['object_id'];
    final id = row['message_id'];
    final deleted = row['deleted'];
    if (objectId is! String ||
        !_matches(_objectId, objectId) ||
        id is! int ||
        id <= 0 ||
        (deleted != 0 && deleted != 1)) {
      throw _corrupt;
    }
    final metadata = _unseal(
      row['payload'],
      _manifestAd(objectId, id, deleted == 1),
    );
    try {
      if (deleted == 1) {
        if (metadata case [
          final String digest,
        ] when _matches(_fingerprint, digest)) {
          return null;
        }
        throw _corrupt;
      }
      final fields =
          metadata is List && metadata.length == 8 && metadata.last is String
          ? metadata.sublist(0, 7)
          : metadata;
      if (fields case [
        final String digest,
        final String name,
        final int size,
        final String? mime,
        final int uploaded,
        final int? modified,
        final int count,
      ] when _matches(_fingerprint, digest) && size >= 0 && count > 0) {
        return (
          objectId: objectId,
          ref: (topic: topic, messageId: id),
          fingerprint: digest,
          metadata: (
            name: name,
            size: size,
            mime: mime,
            uploaded: DateTime.fromMillisecondsSinceEpoch(
              uploaded,
              isUtc: true,
            ),
            modified: modified == null
                ? null
                : DateTime.fromMillisecondsSinceEpoch(modified, isUtc: true),
            partCount: count,
          ),
        );
      }
      throw _corrupt;
    } on RangeError {
      throw _corrupt;
    }
  }

  Object? _unseal(Object? blob, Uint8List additionalData) {
    if (blob is! Uint8List ||
        blob.length < 40 ||
        blob.length > _maximumPayload + 40) {
      throw _corrupt;
    }
    Uint8List? plaintext;
    try {
      plaintext = _sodium.crypto.aeadXChaCha20Poly1305IETF.decrypt(
        cipherText: Uint8List.sublistView(blob, 24),
        nonce: Uint8List.sublistView(blob, 0, 24),
        key: _key,
        additionalData: additionalData,
      );
      return jsonDecode(utf8.decode(plaintext));
    } on SodiumException {
      throw _corrupt;
    } on FormatException {
      throw _corrupt;
    } finally {
      plaintext?.fillRange(0, plaintext.length, 0);
    }
  }

  Uint8List _seal(Uint8List additionalData, List<Object?> data) {
    if (data.whereType<String>().any((text) => text.length > _maximumPayload)) {
      throw const CatalogException(CatalogError.limit);
    }
    final plaintext = utf8.encode(jsonEncode(data));
    try {
      if (plaintext.length > _maximumPayload) {
        throw const CatalogException(CatalogError.limit);
      }
      final nonce = _sodium.randombytes.buf(24);
      final ciphertext = _sodium.crypto.aeadXChaCha20Poly1305IETF.encrypt(
        message: plaintext,
        nonce: nonce,
        key: _key,
        additionalData: additionalData,
      );
      return Uint8List.fromList([...nonce, ...ciphertext]);
    } finally {
      plaintext.fillRange(0, plaintext.length, 0);
    }
  }

  Uint8List _manifestAd(String objectId, int id, bool deleted) => _ad(
    _manifestRowVersion,
    'remote_manifests',
    deleted ? 'tombstone' : 'payload',
    [..._scope, id, objectId],
  );

  static Uint8List _ad(
    int version,
    String table,
    String column,
    List<Object> primaryKey,
  ) => utf8.encode(
    jsonEncode([
      version,
      table,
      column,
      primaryKey.map((value) => '$value').toList(),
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

  static Object? _readApplicationId(Database db) =>
      db.select('PRAGMA application_id').single.values.single;

  void _initialize(String path) {
    _write(() {
      final version = _db.userVersion;
      final applicationId = _readApplicationId(_db);
      if (applicationId == _applicationId) {
        if (version == _schemaVersion) return;
        if (version == _previousSchemaVersion ||
            version == _checkpointSchemaVersion) {
          _db.execute(_directSchema);
          _db.userVersion = _schemaVersion;
          return;
        }
        if (version == _legacySchemaVersion) {
          _backupBeforeMigration(path);
          _db.execute(_checkpointSchema);
          _db.execute(_directSchema);
          _db.userVersion = _schemaVersion;
          return;
        }
      }
      if (version != 0 ||
          applicationId != 0 ||
          _db.select('SELECT name FROM sqlite_master LIMIT 1').isNotEmpty) {
        throw const CatalogException(CatalogError.unsupportedSchema);
      }
      _db.execute('''
        CREATE TABLE remote_manifests (
          workspace TEXT NOT NULL,
          account_id INTEGER NOT NULL,
          chat_id INTEGER NOT NULL,
          topic_id INTEGER NOT NULL,
          message_id INTEGER NOT NULL,
          object_id TEXT NOT NULL,
          deleted INTEGER NOT NULL CHECK (deleted IN (0, 1)),
          payload BLOB NOT NULL CHECK (length(payload) BETWEEN 40 AND ${_maximumPayload + 40}),
          PRIMARY KEY (workspace, account_id, chat_id, topic_id, message_id)
        ) WITHOUT ROWID;
        CREATE INDEX remote_manifest_pages ON remote_manifests (
          workspace, account_id, chat_id, topic_id, object_id, message_id
        ) WHERE deleted = 0;
      ''');
      _db.execute(_checkpointSchema);
      _db.execute(_directSchema);
      _db.execute('PRAGMA application_id = $_applicationId');
      _db.userVersion = _schemaVersion;
    });
    _db.execute('PRAGMA journal_mode = WAL');
    _db.execute('PRAGMA synchronous = FULL');
    _db.execute('PRAGMA wal_autocheckpoint = 256');
  }

  static const _checkpointSchema =
      '''
    CREATE TABLE remote_rebuild_checkpoints (
      workspace TEXT NOT NULL,
      account_id INTEGER NOT NULL,
      chat_id INTEGER NOT NULL,
      topic_id INTEGER NOT NULL,
      payload BLOB NOT NULL CHECK (length(payload) BETWEEN 40 AND ${_maximumPayload + 40}),
      PRIMARY KEY (workspace, account_id, chat_id, topic_id)
    ) WITHOUT ROWID;
  ''';

  static void _backupBeforeMigration(String path) {
    // The migration transaction holds the write lock while a separate
    // connection takes a consistent copy, including committed WAL pages.
    final location = File(path).absolute;
    final folder = location.parent.createTempSync('.remote-catalog-v1-');
    final target =
        '${folder.path}${Platform.pathSeparator}remote-catalog.sqlite3';
    try {
      final source = _connect(location.path, readOnly: true);
      try {
        source.execute('VACUUM INTO ?', [target]);
      } finally {
        source.dispose();
      }
      final backupFile = File(target).openSync(mode: FileMode.append);
      try {
        backupFile.flushSync();
      } finally {
        backupFile.closeSync();
      }
      final backup = _connect(target, readOnly: true);
      try {
        final check = backup.select('PRAGMA quick_check');
        if (backup.userVersion != _legacySchemaVersion ||
            check.length != 1 ||
            check.single.values.single != 'ok') {
          throw _corrupt;
        }
      } finally {
        backup.dispose();
      }
    } catch (_) {
      folder.deleteSync(recursive: true);
      rethrow;
    }
  }

  static bool _matches(RegExp pattern, String value) =>
      pattern.stringMatch(value) == value;
}
