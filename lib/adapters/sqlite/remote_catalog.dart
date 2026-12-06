import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:sodium/sodium.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:tvl_core/tvl_core.dart';

import 'native_sqlite.dart';

import '../../services/remote_manifest_index.dart';
import '../../services/storage_transport.dart';
import '../../services/telegram_direct_files.dart';
import 'catalog_repository.dart';

typedef RemoteCatalogCursor = ({String objectId, int messageId});

/// The next document page for an in-progress rebuild. A null cursor starts
/// at the beginning. A completed rebuild has no remaining cursor.
typedef RemoteCatalogSyncMarker = ({int manifest, int? direct});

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
  static const _directSchemaVersion = 4;
  static const _schemaVersion = 5;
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
      Database connect(String location, {required bool readOnly}) => _connect(
        location,
        sodium,
        masterKey,
        installationId,
        readOnly: readOnly,
      );
      db = connect(path, readOnly: readOnly);
      final catalog = SqliteRemoteCatalog._(db, sodium, key, workspace, topic);
      if (!readOnly) {
        catalog._initialize(() => _backupBeforeMigration(path, connect));
      }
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
    required Sodium sodium,
    required SecureKey masterKey,
    required Uint8List installationId,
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
    final db = _connect(
      path,
      sodium,
      masterKey,
      installationId,
      readOnly: true,
    );
    try {
      const filter =
          'WHERE workspace = ? AND account_id = ? AND chat_id = ? AND topic_id > ?';
      final scopeKey = [workspace, scope.accountId, scope.chatId, after ?? 0];
      final direct = db.userVersion >= _directSchemaVersion;
      final directFilter = db.userVersion >= _schemaVersion
          ? ' AND deleted = 0'
          : '';
      final rows = db.select(
        'SELECT DISTINCT topic_id FROM remote_manifests $filter AND deleted = 0 '
        '${direct ? "UNION SELECT topic_id FROM remote_direct_files $filter$directFilter " : ""}'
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

  static Database _connect(
    String path,
    Sodium sodium,
    SecureKey masterKey,
    Uint8List installationId, {
    required bool readOnly,
  }) {
    final Database db;
    try {
      db = openVaultDatabase(
        path,
        sodium: sodium,
        masterKey: masterKey,
        installationId: installationId,
        readOnly: readOnly,
        legacyBackupPrefix: readOnly ? null : '.remote-catalog-v1-',
        verifyLegacy: (source) {
          if (_readApplicationId(source) != _applicationId ||
              source.userVersion < _legacySchemaVersion ||
              source.userVersion > _schemaVersion) {
            throw const CatalogException(CatalogError.unsupportedSchema);
          }
        },
      );
    } on VaultDatabaseException {
      throw _corrupt;
    }
    try {
      db.execute('PRAGMA busy_timeout = 1500');
      db.execute('PRAGMA trusted_schema = OFF');
      if (readOnly &&
          (_readApplicationId(db) != _applicationId ||
              (db.userVersion != _legacySchemaVersion &&
                  db.userVersion != _checkpointSchemaVersion &&
                  db.userVersion != _previousSchemaVersion &&
                  db.userVersion != _directSchemaVersion &&
                  db.userVersion != _schemaVersion))) {
        throw const CatalogException(CatalogError.unsupportedSchema);
      }
      return db;
    } catch (_) {
      db.dispose();
      rethrow;
    }
  }

  RemoteCatalogSyncMarker? readSyncMarker() {
    if (_db.userVersion < _schemaVersion) return null;
    final rows = _db.select(
      'SELECT $_payloadProjection FROM remote_sync_markers WHERE $_where',
      _scope,
    );
    if (rows.isEmpty) return null;
    final marker = _unseal(rows.single['payload'], _syncMarkerAd);
    if (marker case [
      int manifest,
      int? direct,
    ] when manifest >= 0 && (direct == null || direct >= 0)) {
      return (manifest: manifest, direct: direct);
    }
    throw _corrupt;
  }

  Uint8List get _syncMarkerAd =>
      _ad(1, 'remote_sync_markers', 'payload', _scope);

  void writeSyncMarker(RemoteCatalogSyncMarker marker) =>
      _write(() => _writeSyncMarker(marker));

  void _writeSyncMarker(RemoteCatalogSyncMarker marker) {
    final prior = readSyncMarker();
    final manifest = marker.manifest;
    final direct = marker.direct;
    _db.execute(
      'INSERT INTO remote_sync_markers VALUES (?, ?, ?, ?, ?) '
      'ON CONFLICT DO UPDATE SET payload = excluded.payload',
      [
        ..._scope,
        _seal(_syncMarkerAd, [
          prior != null && prior.manifest > manifest
              ? prior.manifest
              : manifest,
          direct == null || (prior?.direct ?? -1) > direct
              ? prior?.direct
              : direct,
        ]),
      ],
    );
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
          'INSERT OR REPLACE INTO remote_direct_files '
          '(workspace, account_id, chat_id, topic_id, message_id, payload, deleted) '
          'VALUES (?, ?, ?, ?, ?, ?, 1)',
          [..._scope, id, _seal(_directAd(id, deleted: true), const [])],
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
          'INSERT INTO remote_direct_files '
          '(workspace, account_id, chat_id, topic_id, message_id, payload, deleted) '
          'VALUES (?, ?, ?, ?, ?, ?, 0) '
          'ON CONFLICT DO UPDATE SET payload = excluded.payload '
          'WHERE remote_direct_files.deleted = 0',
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
    if (_db.userVersion < _directSchemaVersion)
      return const StoragePage([], null);
    final rows = _db.select(
      'SELECT message_id, $_payloadProjection FROM remote_direct_files '
      'WHERE $_where AND message_id > ? $_liveDirect ORDER BY message_id LIMIT ?',
      [..._scope, after ?? 0, _pageSize + 1],
    );
    final files = rows.take(_pageSize).map(_decodeDirect).toList();
    return StoragePage(
      files,
      rows.length > _pageSize ? files.last.document.ref.messageId : null,
    );
  }

  CachedDirectFile? readDirectFile(int id) {
    if (_db.userVersion < _directSchemaVersion) return null;
    final rows = _db.select(
      'SELECT message_id, $_payloadProjection FROM remote_direct_files WHERE $_where AND message_id = ? $_liveDirect',
      [..._scope, id],
    );
    return rows.isEmpty ? null : _decodeDirect(rows.single);
  }

  String get _liveDirect =>
      _db.userVersion >= _schemaVersion ? 'AND deleted = 0' : '';

  Uint8List _directAd(int id, {bool deleted = false}) => _ad(
    1,
    'remote_direct_files',
    deleted ? 'tombstone' : 'payload',
    [..._scope, id],
  );

  CachedDirectFile _decodeDirect(Row row) {
    final id = row['message_id'] as int;
    final data = _unseal(row['payload'], _directAd(id));
    return _decodeDirectFields(id, data);
  }

  CachedDirectFile _decodeDirectFields(int id, Object? data) {
    if (data case [
      String name,
      int? size,
      int sent,
      String kind,
      String? mime,
      String? revision,
      String status,
    ] when name.length <= 1024 && (size == null || size >= 0)) {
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

  SqliteRemoteCatalog _forTopic(int id) => SqliteRemoteCatalog._(
    _db,
    _sodium,
    _key,
    workspace,
    (scope: topic.scope, topicId: id),
  );

  /// Reads one consistent view across all topics, including tombstone-only
  /// topics. Device-local pagination checkpoints are deliberately excluded.
  List<Object?> exportSnapshot({
    required bool Function(int) includeTopic,
    required int limit,
  }) {
    _db.execute('BEGIN');
    try {
      final entries = <Object?>[];
      var remaining = limit;
      final scope = _scope.take(3).toList();
      const filter = 'WHERE workspace = ? AND account_id = ? AND chat_id = ?';
      final hasDirect = _db.userVersion >= _directSchemaVersion;
      final hasMarker = _db.userVersion >= _schemaVersion;
      final topics = _db.select(
        'SELECT DISTINCT topic_id FROM remote_manifests $filter '
        '${hasDirect ? 'UNION SELECT topic_id FROM remote_direct_files $filter ' : ''}'
        '${hasMarker ? 'UNION SELECT topic_id FROM remote_sync_markers $filter ' : ''}'
        'ORDER BY topic_id',
        [...scope, if (hasDirect) ...scope, if (hasMarker) ...scope],
      );
      for (final row in topics) {
        final id = row['topic_id'] as int;
        if (id <= 0) throw _corrupt;
        if (!includeTopic(id)) continue;
        final selected = _forTopic(id);
        final manifests = selected._snapshotManifests(remaining);
        remaining -= manifests.length;
        final direct = selected._snapshotDirect(remaining);
        remaining -= direct.length;
        final marker = selected.readSyncMarker();
        if (manifests.isNotEmpty || direct.isNotEmpty || marker != null) {
          entries.add([
            id,
            manifests,
            direct,
            if (marker != null) [marker.manifest, marker.direct],
          ]);
        }
      }
      _db.execute('COMMIT');
      return entries;
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
  }

  List<Object?> _snapshotManifests(int limit) {
    final rows = _db.select(
      'SELECT $_rowProjection FROM remote_manifests '
      'WHERE $_where ORDER BY message_id LIMIT ?',
      [..._scope, limit + 1],
    );
    if (rows.length > limit) throw const CatalogException(CatalogError.limit);
    return rows.map((row) {
      _decode(row);
      final id = row['message_id'] as int;
      final object = row['object_id'] as String;
      return [
        id,
        object,
        _unseal(row['payload'], _manifestAd(object, id, row['deleted'] == 1)),
      ];
    }).toList();
  }

  List<Object?> _snapshotDirect(int limit) {
    final version = _db.userVersion;
    if (version < _directSchemaVersion) return const [];
    final rows = _db.select(
      'SELECT message_id, ${version >= _schemaVersion ? 'deleted' : '0 AS deleted'}, '
      '$_payloadProjection FROM remote_direct_files '
      'WHERE $_where ORDER BY message_id LIMIT ?',
      [..._scope, limit + 1],
    );
    if (rows.length > limit) throw const CatalogException(CatalogError.limit);
    return rows.map((row) {
      final id = row['message_id'] as int;
      final deleted = row['deleted'] == 1;
      final fields = _unseal(row['payload'], _directAd(id, deleted: deleted));
      if (deleted) {
        if (fields is! List || fields.isNotEmpty) throw _corrupt;
      } else {
        _decodeDirectFields(id, fields);
      }
      return [id, fields];
    }).toList();
  }

  /// The authenticated snapshot can supply missing evidence. Only confirmed
  /// tombstones may replace live evidence, since message IDs are never reused.
  void importSnapshot(
    Map<int, (List<Object?>, List<Object?>, RemoteCatalogSyncMarker?)> topics,
  ) {
    _write(() {
      for (final entry in topics.entries) {
        final selected = _forTopic(entry.key);
        final (manifests, direct, marker) = entry.value;
        for (final row in manifests) {
          final (id, object, fields) = validateSnapshotRow(row);
          final deleted = fields.length == 1;
          _db.execute(
            'INSERT OR ${deleted ? 'REPLACE' : 'IGNORE'} INTO remote_manifests '
            '(workspace, account_id, chat_id, topic_id, message_id, object_id, deleted, payload) '
            'VALUES (?, ?, ?, ?, ?, ?, ?, ?)',
            [
              ...selected._scope,
              id,
              object,
              deleted ? 1 : 0,
              selected._seal(selected._manifestAd(object, id, deleted), fields),
            ],
          );
        }
        for (final row in direct) {
          final (id, fields) = validateDirectSnapshotRow(row);
          final deleted = fields.isEmpty;
          _db.execute(
            'INSERT OR ${deleted ? 'REPLACE' : 'IGNORE'} INTO remote_direct_files '
            '(workspace, account_id, chat_id, topic_id, message_id, payload, deleted) '
            'VALUES (?, ?, ?, ?, ?, ?, ?)',
            [
              ...selected._scope,
              id,
              selected._seal(selected._directAd(id, deleted: deleted), fields),
              deleted ? 1 : 0,
            ],
          );
        }
        if (marker != null) selected._writeSyncMarker(marker);
      }
    });
  }

  static (int, List<Object?>) validateDirectSnapshotRow(Object? row) {
    if (row case [int id, List<Object?> fields] when id > 0) {
      if (fields.isEmpty) return (id, fields);
      if (fields
          case [
            String name,
            int? size,
            int sent,
            String kind,
            String? mime,
            String? revision,
            String status,
          ]
          when name.isNotEmpty &&
              name.length <= 1024 &&
              (size == null || size >= 0) &&
              StorageMediaKind.values.any((value) => value.name == kind) &&
              DirectFileStatus.values.any((value) => value.name == status) &&
              utf8.encode(jsonEncode(fields)).length <= _maximumPayload) {
        try {
          final document = StorageDocument(
            ref: (
              topic: (scope: (accountId: 1, chatId: -1), topicId: 1),
              messageId: id,
            ),
            name: name,
            size: size,
            sentAt: DateTime.fromMillisecondsSinceEpoch(sent, isUtc: true),
            mediaKind: StorageMediaKind.values.byName(kind),
            mimeType: mime,
            revision: revision,
          );
          if (TelegramDirectFiles.visible(document)) return (id, fields);
        } on RangeError {
          throw const FormatException('Invalid snapshot direct file date');
        }
      }
    }
    throw const FormatException('Invalid snapshot direct file');
  }

  static (int, String, List<Object?>) validateSnapshotRow(Object? row) {
    if (row case [
      int id,
      String objectId,
      List<Object?> fields,
    ] when id > 0 && _matches(_objectId, objectId)) {
      if (fields case [String digest] when _matches(_fingerprint, digest)) {
        return (id, objectId, fields);
      }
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

  void _initialize(void Function() backupVersionOne) {
    _write(() {
      final version = _db.userVersion;
      final applicationId = _readApplicationId(_db);
      if (applicationId == _applicationId) {
        if (version == _schemaVersion) return;
        if (version == _directSchemaVersion) {
          _createSyncSchema();
          _db.userVersion = _schemaVersion;
          return;
        }
        if (version == _previousSchemaVersion ||
            version == _checkpointSchemaVersion) {
          _db.execute(_directSchema);
          _createSyncSchema();
          _db.userVersion = _schemaVersion;
          return;
        }
        if (version == _legacySchemaVersion) {
          backupVersionOne();
          _db.execute(_checkpointSchema);
          _db.execute(_directSchema);
          _createSyncSchema();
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
      _createSyncSchema();
      _db.execute('PRAGMA application_id = $_applicationId');
      _db.userVersion = _schemaVersion;
    });
    _db.execute('PRAGMA journal_mode = WAL');
    _db.execute('PRAGMA synchronous = FULL');
    _db.execute('PRAGMA wal_autocheckpoint = 256');
  }

  void _createSyncSchema() => _db.execute('''
    ALTER TABLE remote_direct_files ADD COLUMN deleted INTEGER
    NOT NULL DEFAULT 0 CHECK (deleted IN (0, 1));
    CREATE TABLE remote_sync_markers (
      workspace TEXT NOT NULL,
      account_id INTEGER NOT NULL,
      chat_id INTEGER NOT NULL,
      topic_id INTEGER NOT NULL,
      payload BLOB NOT NULL CHECK (length(payload) BETWEEN 40 AND ${_maximumPayload + 40}),
      PRIMARY KEY (workspace, account_id, chat_id, topic_id)
    ) WITHOUT ROWID;
  ''');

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

  static void _backupBeforeMigration(
    String path,
    Database Function(String, {required bool readOnly}) connect,
  ) {
    // The migration transaction holds the write lock while a separate
    // connection takes a consistent copy, including committed WAL pages.
    final location = File(path).absolute;
    final folder = location.parent.createTempSync('.remote-catalog-v1-');
    final target =
        '${folder.path}${Platform.pathSeparator}remote-catalog.sqlite3';
    try {
      final source = connect(location.path, readOnly: true);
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
      final backup = connect(target, readOnly: true);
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
