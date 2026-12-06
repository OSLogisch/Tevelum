import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:sodium/sodium.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:tvl_core/tvl_core.dart';
import 'package:unorm_dart/unorm_dart.dart' as unicode;

import 'native_sqlite.dart';

import '../../services/backup_service.dart';
import '../../services/backup_snapshot.dart';
import '../../services/storage_transport.dart';

enum CatalogError {
  conflict,
  missingFolder,
  invalidTree,
  limit,
  corrupt,
  unsupportedSchema,
}

final class CatalogException implements Exception {
  const CatalogException(this.code);
  final CatalogError code;

  @override
  String toString() => 'CatalogException(${code.name})';
}

enum CatalogItemKind { folder, file }

final class CatalogItem {
  const CatalogItem({
    required this.id,
    required this.kind,
    required this.name,
    required this.parent,
    required this.order,
    this.mime,
    this.size,
    this.uploaded,
    this.modified,
  });

  final String id;
  final CatalogItemKind kind;
  final String name;
  final String? parent;
  final int order;
  final String? mime;
  final int? size;
  final DateTime? uploaded;
  final DateTime? modified;
}

typedef CatalogCursor = ({int order, String id});
typedef CatalogSearchCursor = ({CatalogItemKind kind, String id});
typedef TopicPlacement = ({String? parent, int order});

/// The caller supplies a private database path and runs this synchronous
/// repository on its catalog worker. Each instance owns one workspace's
/// database connection and derived native key handles.
final class CatalogRepository {
  CatalogRepository._(
    this._db,
    this._sodium,
    this._rowKey,
    this._searchKey,
    this.workspace,
  );

  static const _schemaVersion = 5;
  static const _thumbnailBytes = 512 * 1024;
  static const _thumbnailBudget = 32 * 1024 * 1024;
  static const _thumbnailEntries = 512;
  static const _thumbnailAge = Duration(days: 30);
  // The AEAD row layout stays at v1 across additive SQLite migrations.
  static const _rowSchemaVersion = 1;
  static const _keyCheckText = 'TVL1 catalog workspace';
  static final _idPattern = RegExp(r'^[0-9a-f]{32}$');
  static final _word = RegExp(r'[\p{L}\p{N}]+', unicode: true);
  static const _pageSize = 50;
  static const _maxTopicBatch = 500;
  static const _maxDepth = 256;
  static const _maxFolders = 100000;

  final Database _db;
  final Sodium _sodium;
  final SecureKey _rowKey;
  final SecureKey _searchKey;
  final String workspace;
  bool _closed = false;

  static CatalogRepository open({
    required String path,
    required Sodium sodium,
    required SecureKey masterKey,
    required Uint8List installationId,
    required String workspace,
  }) {
    _validateId(workspace);
    if (masterKey.length != 32) {
      throw ArgumentError('Invalid catalog master key');
    }
    final rowKey = _derive(sodium, masterKey, installationId, TvlLocalKey.row);
    SecureKey? searchKey;
    Database? db;
    try {
      searchKey = _derive(
        sodium,
        masterKey,
        installationId,
        TvlLocalKey.search,
      );
      Database connect(
        String location, {
        bool readOnly = false,
        bool migrateBackups = false,
      }) => openVaultDatabase(
        location,
        sodium: sodium,
        masterKey: masterKey,
        installationId: installationId,
        readOnly: readOnly,
        legacyBackupPrefix: migrateBackups ? '.catalog-v1-' : null,
        verifyLegacy: (source) {
          if (source.userVersion < 1 || source.userVersion > _schemaVersion) {
            throw const CatalogException(CatalogError.unsupportedSchema);
          }
          CatalogRepository._(
            source,
            sodium,
            rowKey,
            searchKey!,
            workspace,
          )._verifyWorkspaceKey(allowCreate: false);
        },
      );
      db = connect(path, migrateBackups: true);
      _initialize(db, () => _backupBeforeMigration(path, connect));
      final repository = CatalogRepository._(
        db,
        sodium,
        rowKey,
        searchKey,
        workspace,
      );
      repository._verifyWorkspaceKey();
      return repository;
    } on VaultDatabaseException {
      db?.dispose();
      searchKey?.dispose();
      rowKey.dispose();
      throw const CatalogException(CatalogError.corrupt);
    } catch (_) {
      db?.dispose();
      searchKey?.dispose();
      rowKey.dispose();
      rethrow;
    }
  }

  Uint8List? readThumbnail(String id) {
    _validateId(id);
    return _write(() {
      final now = DateTime.now().millisecondsSinceEpoch;
      final rows = _db.select(
        'SELECT bytes FROM thumbnails WHERE workspace = ? AND id = ? AND seen >= ?',
        [workspace, id, now - _thumbnailAge.inMilliseconds],
      );
      if (rows.isEmpty) return null;
      _db.execute(
        'UPDATE thumbnails SET seen = ? WHERE workspace = ? AND id = ?',
        [now, workspace, id],
      );
      return rows.single['bytes'] as Uint8List;
    });
  }

  void writeThumbnail(String id, Uint8List bytes) {
    _validateId(id);
    if (bytes.isEmpty || bytes.length > _thumbnailBytes) return;
    _write(() {
      final now = DateTime.now().millisecondsSinceEpoch;
      _db.execute('DELETE FROM thumbnails WHERE seen < ?', [
        now - _thumbnailAge.inMilliseconds,
      ]);
      _db.execute(
        'INSERT OR REPLACE INTO thumbnails (workspace, id, seen, bytes) VALUES (?, ?, ?, ?)',
        [workspace, id, now, bytes],
      );
      final oldest = _db.select('''
        SELECT workspace, id, length(bytes) AS size FROM thumbnails
        ORDER BY seen DESC, workspace, id
      ''');
      var total = 0;
      var kept = 0;
      final remove = _db.prepare(
        'DELETE FROM thumbnails WHERE workspace = ? AND id = ?',
      );
      try {
        for (final row in oldest) {
          total += row['size'] as int;
          if (++kept > _thumbnailEntries || total > _thumbnailBudget) {
            remove.execute([row['workspace'], row['id']]);
          }
        }
      } finally {
        remove.dispose();
      }
    });
  }

  static const _maxForumBytes = TvlHeader.maxMetadataBytes;

  String? readForumState(
    StorageScope scope, {
    bool pending = false,
    bool transfer = false,
  }) {
    final table = transfer
        ? 'forum_transfer_checkpoint'
        : pending
        ? 'forum_pending'
        : 'forum_cache';
    final id = '${scope.accountId}:${scope.chatId}';
    final rows = _db.select(
      'SELECT payload FROM $table WHERE workspace = ? AND scope = ?',
      [workspace, id],
    );
    if (rows.isEmpty) return null;
    final value = rows.single['payload'];
    if (value is! Uint8List) throw const CatalogException(CatalogError.corrupt);
    return _decrypt(table, 'payload', id, value, maxBytes: _maxForumBytes + 40);
  }

  void writeForumState(
    StorageScope scope,
    String state, {
    bool pending = false,
    bool transfer = false,
  }) {
    final table = transfer
        ? 'forum_transfer_checkpoint'
        : pending
        ? 'forum_pending'
        : 'forum_cache';
    final id = '${scope.accountId}:${scope.chatId}';
    _write(
      () => _db.execute(
        'INSERT INTO $table VALUES (?, ?, ?) '
        'ON CONFLICT(workspace, scope) DO UPDATE SET payload = excluded.payload',
        [
          workspace,
          id,
          _encrypt(table, 'payload', id, state, maxBytes: _maxForumBytes),
        ],
      ),
    );
  }

  DateTime? lastSync(StorageScope scope) {
    final id = '${scope.accountId}:${scope.chatId}';
    final rows = _db.select(
      'SELECT completed FROM vault_sync WHERE workspace = ? AND scope = ?',
      [workspace, id],
    );
    if (rows.isEmpty) return null;
    final value = rows.single['completed'];
    if (value is! Uint8List) {
      throw const CatalogException(CatalogError.corrupt);
    }
    final time = DateTime.tryParse(
      _decrypt('vault_sync', 'completed', id, value),
    );
    if (time == null) throw const CatalogException(CatalogError.corrupt);
    return time;
  }

  void recordSync(StorageScope scope, DateTime completedAt) {
    final id = '${scope.accountId}:${scope.chatId}';
    _write(() {
      _db.execute(
        'INSERT INTO vault_sync VALUES (?, ?, ?) '
        'ON CONFLICT(workspace, scope) DO UPDATE SET completed = excluded.completed',
        [
          workspace,
          id,
          _encrypt(
            'vault_sync',
            'completed',
            id,
            completedAt.toUtc().toIso8601String(),
          ),
        ],
      );
    });
  }

  int get revision {
    final rows = _db.select(
      'SELECT tree_revision FROM workspaces WHERE id = ?',
      [workspace],
    );
    return rows.isEmpty ? 0 : rows.single['tree_revision'] as int;
  }

  /// Reads all organization needed for a snapshot from one SQLite read view.
  BackupTreeRevision readBackupTree({
    required int accountId,
    required String chat,
  }) {
    _validateScope(accountId, chat);
    return _transaction(_db, () {
      final state = _db
          .select(
            '''
        SELECT tree_revision, saved_revision, remote_id
        FROM workspaces
        LEFT JOIN backup_state ON backup_state.workspace = workspaces.id
          AND account_id = ? AND chat = ?
        WHERE workspaces.id = ?
        ''',
            [accountId, chat, workspace],
          )
          .single;
      final folders = _db.select(
        'SELECT id, parent, sort_order, name FROM folders '
        'WHERE workspace = ? ORDER BY sort_order, id',
        [workspace],
      );
      final topics = _db.select(
        'SELECT id, parent, sort_order FROM topics '
        'WHERE workspace = ? AND account_id = ? AND chat = ? '
        'ORDER BY sort_order, id',
        [workspace, accountId, chat],
      );
      return BackupTreeRevision(
        revision: state['tree_revision'] as int,
        savedRevision: state['saved_revision'] as int?,
        remoteBaselineId: state['remote_id'] as String?,
        folders: folders.map((row) {
          final folder = _decode(CatalogItemKind.folder, row);
          return BackupFolder(
            id: folder.id,
            parent: folder.parent,
            name: folder.name,
            order: folder.order,
          );
        }).toList(),
        topics: topics
            .map(
              (row) => BackupTopic(
                topic: row['id'] as String,
                parent: row['parent'] as String?,
                order: row['sort_order'] as int,
              ),
            )
            .toList(),
      );
    }, write: false);
  }

  bool markBackupSavedIfCurrent(
    int expectedRevision,
    String snapshotId, {
    required int accountId,
    required String chat,
  }) {
    _validateScope(accountId, chat);
    _validateId(snapshotId);
    return _write(() {
      if (revision != expectedRevision) return false;
      _setBackupBaseline(accountId, chat, expectedRevision, snapshotId);
      return true;
    });
  }

  bool restoreBackupIfCurrent(
    int expectedRevision,
    BackupSnapshot snapshot, {
    required int accountId,
    required String chat,
  }) {
    _validateScope(accountId, chat);
    if (snapshot.vault != workspace || snapshot.chat != chat) {
      throw const CatalogException(CatalogError.conflict);
    }
    return _write(() {
      if (revision != expectedRevision) return false;
      // Intermediate folder rows need not be in parent order. Recheck all
      // foreign keys at commit after retaining or reparenting local references.
      _db.execute('PRAGMA defer_foreign_keys = ON');
      _db.execute('DELETE FROM folders WHERE workspace = ?', [workspace]);
      _db.execute('DELETE FROM search_terms WHERE workspace = ? AND kind = ?', [
        workspace,
        CatalogItemKind.folder.index,
      ]);
      for (final folder in snapshot.folders) {
        _insertFolder(folder.id, folder.name, folder.parent, folder.order);
      }
      _db.execute(
        'DELETE FROM topics WHERE workspace = ? AND account_id = ? AND chat = ?',
        [workspace, accountId, chat],
      );
      final insert = _db.prepare(
        'INSERT INTO topics (workspace, account_id, chat, id, parent, sort_order) '
        'VALUES (?, ?, ?, ?, ?, ?)',
      );
      try {
        for (final topic in snapshot.topics) {
          insert.execute([
            workspace,
            accountId,
            chat,
            topic.topic,
            topic.parent,
            topic.order,
          ]);
        }
      } finally {
        insert.dispose();
      }
      // Preserve local files and unrelated topic references. Reparent any
      // reference to the root when its folder was removed.
      for (final table in const ['files', 'topics']) {
        _db.execute(
          'UPDATE $table SET parent = NULL WHERE workspace = ? '
          'AND parent IS NOT NULL AND parent NOT IN '
          '(SELECT id FROM folders WHERE workspace = ?)',
          [workspace, workspace],
        );
      }
      _bumpRevision();
      _setBackupBaseline(accountId, chat, revision, snapshot.id);
      return true;
    });
  }

  void _setBackupBaseline(int accountId, String chat, int saved, String id) {
    _db.execute(
      '''
      INSERT INTO backup_state (workspace, account_id, chat, saved_revision, remote_id)
      VALUES (?, ?, ?, ?, ?)
      ON CONFLICT(workspace, account_id, chat) DO UPDATE SET
        saved_revision = excluded.saved_revision, remote_id = excluded.remote_id
      ''',
      [workspace, accountId, chat, saved, id],
    );
  }

  static void _validateScope(int accountId, String chat) {
    final id = int.tryParse(chat, radix: 10);
    if (accountId <= 0 || id == null || id == 0 || id.toString() != chat) {
      throw ArgumentError('Invalid catalog scope');
    }
  }

  /// Finds persisted placements for up to 500 refs in one account and chat.
  /// A ref absent from the result is implicitly at the root.
  Map<String, TopicPlacement> topicPlacements({
    required int accountId,
    required String chat,
    required List<String> topicIds,
  }) {
    _validateScope(accountId, chat);
    return Map.unmodifiable(
      _readTopicPlacements(accountId, chat, _validateTopicIds(topicIds)),
    );
  }

  Map<String, TopicPlacement> _readTopicPlacements(
    int accountId,
    String chat,
    Set<String> ids,
  ) {
    if (ids.isEmpty) return const {};
    final placeholders = List.filled(ids.length, '?').join(', ');
    final rows = _db.select(
      '''
      SELECT id, parent, sort_order FROM topics
      WHERE workspace = ? AND account_id = ? AND chat = ?
        AND id IN ($placeholders)
      ''',
      [workspace, accountId, chat, ...ids],
    );
    return {
      for (final row in rows)
        row['id'] as String: (
          parent: row['parent'] as String?,
          order: row['sort_order'] as int,
        ),
    };
  }

  /// Lists a page of persisted refs under [parent] in one account and chat.
  List<CatalogCursor> topicsInFolder({
    required int accountId,
    required String chat,
    String? parent,
    CatalogCursor? after,
  }) {
    _validateScope(accountId, chat);
    if (parent != null) _validateId(parent);
    if (after != null) _validateTopicId(after.id);
    final rows = _db.select(
      '''
      SELECT id, sort_order FROM topics
      WHERE workspace = ? AND account_id = ? AND chat = ? AND parent IS ?
        ${after == null ? '' : 'AND (sort_order, id) > (?, ?)'}
      ORDER BY sort_order, id
      LIMIT $_pageSize
      ''',
      [
        workspace,
        accountId,
        chat,
        parent,
        if (after != null) ...[after.order, after.id],
      ],
    );
    return List.unmodifiable(
      rows.map(
        (row) => (id: row['id'] as String, order: row['sort_order'] as int),
      ),
    );
  }

  List<String> topicIds(int accountId, String chat) {
    _validateScope(accountId, chat);
    return _db
        .select(
          'SELECT id FROM topics WHERE workspace = ? AND account_id = ? AND chat = ?',
          [workspace, accountId, chat],
        )
        .map((row) => row['id'] as String)
        .toList();
  }

  /// Drops stale placements after a complete forum listing. Local files and
  /// folders are independent of these references.
  void removeMissingTopics({
    required int accountId,
    required String chat,
    required Set<String> present,
  }) {
    _validateScope(accountId, chat);
    _write(() {
      final rows = _db.select(
        'SELECT id FROM topics WHERE workspace = ? AND account_id = ? AND chat = ?',
        [workspace, accountId, chat],
      );
      final removed = rows
          .map((row) => row['id'] as String)
          .where((id) => id != '0' && id != '1' && !present.contains(id));
      if (removed.isEmpty) return;
      final delete = _db.prepare(
        'DELETE FROM topics WHERE workspace = ? AND account_id = ? AND chat = ? AND id = ?',
      );
      try {
        for (final id in removed) {
          delete.execute([workspace, accountId, chat, id]);
        }
      } finally {
        delete.dispose();
      }
      _bumpRevision();
    });
  }

  /// Appends up to 500 changed refs to [parent] in one transaction, in input order.
  void moveTopics({
    required int accountId,
    required String chat,
    required List<String> topicIds,
    String? parent,
  }) {
    _validateScope(accountId, chat);
    if (parent != null) _validateId(parent);
    final ids = _validateTopicIds(topicIds);
    if (ids.isEmpty) return;

    _write(() {
      if (_parentDepth(parent) >= _maxDepth) {
        throw const CatalogException(CatalogError.limit);
      }
      final existing = _readTopicPlacements(accountId, chat, ids);
      final moved = ids.where((id) => existing[id]?.parent != parent).toList();
      if (moved.isEmpty) return;
      var order =
          _db
                  .select(
                    '''
                SELECT COALESCE(MAX(sort_order), -1) AS last_order FROM topics
                WHERE workspace = ? AND account_id = ? AND chat = ? AND parent IS ?
                ''',
                    [workspace, accountId, chat, parent],
                  )
                  .single['last_order']
              as int;
      if (order > 0x7fffffffffffffff - moved.length) {
        throw const CatalogException(CatalogError.limit);
      }
      final upsert = _db.prepare('''
        INSERT INTO topics (workspace, account_id, chat, id, parent, sort_order)
        VALUES (?, ?, ?, ?, ?, ?)
        ON CONFLICT(workspace, account_id, chat, id) DO UPDATE SET
          parent = excluded.parent, sort_order = excluded.sort_order
        ''');
      try {
        for (final id in moved) {
          upsert.execute([workspace, accountId, chat, id, parent, ++order]);
        }
      } finally {
        upsert.dispose();
      }
      _bumpRevision();
    });
  }

  static Set<String> _validateTopicIds(List<String> topicIds) {
    if (topicIds.length > _maxTopicBatch) {
      throw const CatalogException(CatalogError.limit);
    }
    final ids = <String>{...topicIds};
    for (final id in ids) {
      _validateTopicId(id);
    }
    return ids;
  }

  static void _validateTopicId(String id) {
    final value = int.tryParse(id, radix: 10);
    if (value == null || value < 0 || value.toString() != id) {
      throw ArgumentError('Invalid catalog topic ID');
    }
  }

  /// Creates a child of [parent], or a root folder when [parent] is null.
  void createFolder({
    required String id,
    required String name,
    String? parent,
    int order = 0,
  }) {
    _validateItem(id, name, parent, order);
    _write(() {
      if (_folder(id) != null) {
        throw const CatalogException(CatalogError.conflict);
      }
      final count =
          _db.select(
                'SELECT COUNT(*) AS total FROM folders WHERE workspace = ?',
                [workspace],
              ).single['total']
              as int;
      if (count >= _maxFolders || _parentDepth(parent) >= _maxDepth) {
        throw const CatalogException(CatalogError.limit);
      }
      _insertFolder(id, name, parent, order);
      _bumpRevision();
    });
  }

  void _insertFolder(String id, String name, String? parent, int order) {
    _db.execute(
      'INSERT INTO folders (workspace, id, parent, sort_order, name) '
      'VALUES (?, ?, ?, ?, ?)',
      [workspace, id, parent, order, _encrypt('folders', 'name', id, name)],
    );
    _replaceTerms(CatalogItemKind.folder, id, name);
  }

  void renameFolder(String id, String name) {
    _validateId(id);
    _validateName(name);
    _write(() {
      _requireFolder(id);
      _db.execute(
        'UPDATE folders SET name = ? WHERE workspace = ? AND id = ?',
        [_encrypt('folders', 'name', id, name), workspace, id],
      );
      _replaceTerms(CatalogItemKind.folder, id, name);
      _bumpRevision();
    });
  }

  void moveFolder(String id, {String? parent, required int order}) {
    _validateId(id);
    _validatePlacement(parent, order);
    _write(() {
      _requireFolder(id);
      final depth = _parentDepth(parent, moving: id);
      final height =
          _db
                  .select(
                    '''
        WITH RECURSIVE subtree (id, depth) AS (
          SELECT ?, 1
          UNION ALL
          SELECT folders.id, subtree.depth + 1
          FROM folders JOIN subtree ON folders.parent = subtree.id
          WHERE folders.workspace = ? AND subtree.depth <= ?
        )
        SELECT MAX(depth + EXISTS (
          SELECT 1 FROM topics
          WHERE topics.workspace = ? AND topics.parent = subtree.id
        )) AS height FROM subtree
        ''',
                    [id, workspace, _maxDepth, workspace],
                  )
                  .single['height']
              as int;
      if (depth + height > _maxDepth) {
        throw const CatalogException(CatalogError.limit);
      }
      _db.execute(
        'UPDATE folders SET parent = ?, sort_order = ? '
        'WHERE workspace = ? AND id = ?',
        [parent, order, workspace, id],
      );
      _bumpRevision();
    });
  }

  /// Deletes an empty folder. Child folders, files, and topics are protected
  /// by restrictive foreign keys.
  void deleteFolder(String id) {
    _validateId(id);
    _write(() {
      _requireFolder(id);
      final children = _db.select(
        'SELECT 1 FROM folders WHERE workspace = ? AND parent = ? '
        'UNION ALL SELECT 1 FROM files WHERE workspace = ? AND parent = ? '
        'UNION ALL SELECT 1 FROM topics WHERE workspace = ? AND parent = ? '
        'LIMIT 1',
        [workspace, id, workspace, id, workspace, id],
      );
      if (children.isNotEmpty) {
        throw const CatalogException(CatalogError.conflict);
      }
      _db.execute('DELETE FROM folders WHERE workspace = ? AND id = ?', [
        workspace,
        id,
      ]);
      _deleteTerms(CatalogItemKind.folder, id);
      _bumpRevision();
    });
  }

  /// Records local file metadata after the caller has authenticated its TVL
  /// manifest. The namespace is independent of Telegram's account and chat.
  void putFile({
    required String id,
    required String name,
    String? mime,
    int? size,
    DateTime? uploaded,
    DateTime? modified,
    String? parent,
    int order = 0,
  }) {
    _validateItem(id, name, parent, order);
    if (mime != null && mime.runes.length > 255) {
      throw const CatalogException(CatalogError.limit);
    }
    if (size != null && size < 0) {
      throw ArgumentError.value(size, 'size', 'Expected a nonnegative size');
    }
    final metadata = jsonEncode([
      name,
      mime,
      if (size != null || uploaded != null || modified != null) ...[
        size,
        uploaded?.toUtc().toIso8601String(),
        modified?.toUtc().toIso8601String(),
      ],
    ]);
    _write(() {
      if (parent != null) _requireFolder(parent);
      _db.execute(
        '''
        INSERT INTO files (workspace, id, parent, sort_order, metadata)
        VALUES (?, ?, ?, ?, ?)
        ON CONFLICT(workspace, id) DO UPDATE SET
          parent = excluded.parent, sort_order = excluded.sort_order,
          metadata = excluded.metadata
        ''',
        [
          workspace,
          id,
          parent,
          order,
          _encrypt('files', 'metadata', id, metadata),
        ],
      );
      _replaceTerms(CatalogItemKind.file, id, name);
    });
  }

  void deleteFile(String id) {
    _validateId(id);
    _write(() {
      _db.execute('DELETE FROM files WHERE workspace = ? AND id = ?', [
        workspace,
        id,
      ]);
      _deleteTerms(CatalogItemKind.file, id);
    });
  }

  List<CatalogItem> listChildren(
    CatalogItemKind kind, {
    String? parent,
    CatalogCursor? after,
  }) {
    if (parent != null) _validateId(parent);
    if (after != null) _validateId(after.id);
    final table = _table(kind);
    final column = _column(kind);
    final rows = _db.select(
      '''
      SELECT id, parent, sort_order, $column
      FROM $table
      WHERE workspace = ? AND parent IS ?
        ${after == null ? '' : 'AND (sort_order, id) > (?, ?)'}
      ORDER BY sort_order, id
      LIMIT $_pageSize
      ''',
      [
        workspace,
        parent,
        if (after != null) ...[after.order, after.id],
      ],
    );
    return List.unmodifiable(rows.map((row) => _decode(kind, row)));
  }

  /// Intersects keyed token prefixes, then authenticates and checks candidate
  /// names to resolve long prefixes against their complete normalized words.
  List<CatalogItem> search(String query, {CatalogSearchCursor? after}) {
    if (query.length > 1024) throw const CatalogException(CatalogError.limit);
    if (after != null) _validateId(after.id);
    final words = _words(query);
    if (words.isEmpty) return const [];
    if (words.length > 16) throw const CatalogException(CatalogError.limit);
    final tokens = words
        .map((word) => _token(String.fromCharCodes(word.runes.take(16))))
        .toList();
    final matches = <CatalogItem>[];
    var cursor = after;
    while (matches.length < _pageSize) {
      final candidates = _db.select(
        '''
        WITH candidates AS (
          SELECT outer.kind, outer.object_id
          FROM search_terms AS outer
          WHERE outer.workspace = ? AND outer.token = ?
          ${cursor == null ? '' : 'AND (outer.kind, outer.object_id) > (?, ?)'}
          ${List.filled(tokens.length - 1, 'AND EXISTS (SELECT 1 FROM search_terms AS other '
        'WHERE other.workspace = outer.workspace AND other.token = ? '
        'AND other.kind = outer.kind AND other.object_id = outer.object_id)').join(' ')}
          ORDER BY outer.kind, outer.object_id
          LIMIT $_pageSize
        )
        SELECT candidates.kind, candidates.object_id AS id,
               CASE WHEN candidates.kind = ${CatalogItemKind.folder.index}
                    THEN folders.parent ELSE files.parent END AS parent,
               COALESCE(folders.sort_order, files.sort_order) AS sort_order,
               folders.name, files.metadata
        FROM candidates
        LEFT JOIN folders ON candidates.kind = ${CatalogItemKind.folder.index}
          AND folders.workspace = ? AND folders.id = candidates.object_id
        LEFT JOIN files ON candidates.kind = ${CatalogItemKind.file.index}
          AND files.workspace = ? AND files.id = candidates.object_id
        ORDER BY candidates.kind, candidates.object_id
        ''',
        [
          workspace,
          tokens.first,
          if (cursor != null) ...[cursor.kind.index, cursor.id],
          ...tokens.skip(1),
          workspace,
          workspace,
        ],
      );
      for (final candidate in candidates) {
        final kind = CatalogItemKind.values[candidate['kind'] as int];
        cursor = (kind: kind, id: candidate['id'] as String);
        if (candidate['sort_order'] == null) continue;
        final item = _decode(kind, candidate);
        final nameWords = _words(item.name);
        if (words.every(
          (word) => nameWords.any((name) => name.startsWith(word)),
        )) {
          matches.add(item);
          if (matches.length == _pageSize) break;
        }
      }
      if (candidates.length < _pageSize) break;
    }
    return List.unmodifiable(matches);
  }

  void close() {
    if (_closed) return;
    _closed = true;
    try {
      _db.dispose();
    } finally {
      _rowKey.dispose();
      _searchKey.dispose();
    }
  }

  static String _table(CatalogItemKind kind) => switch (kind) {
    CatalogItemKind.folder => 'folders',
    CatalogItemKind.file => 'files',
  };

  static String _column(CatalogItemKind kind) => switch (kind) {
    CatalogItemKind.folder => 'name',
    CatalogItemKind.file => 'metadata',
  };

  CatalogItem _decode(CatalogItemKind kind, Row row) {
    final id = row['id'] as String;
    final value = _decrypt(
      _table(kind),
      _column(kind),
      id,
      row[_column(kind)] as Uint8List,
    );
    String name = value;
    String? mime;
    int? size;
    DateTime? uploaded;
    DateTime? modified;
    if (kind == CatalogItemKind.file) {
      try {
        final metadata = jsonDecode(value);
        if (metadata is! List ||
            (metadata.length != 2 && metadata.length != 5) ||
            metadata[0] is! String ||
            (metadata[1] != null && metadata[1] is! String)) {
          throw const CatalogException(CatalogError.corrupt);
        }
        name = metadata[0] as String;
        mime = metadata[1] as String?;
        // Older file rows store only the name and MIME type.
        if (metadata.length == 5) {
          final bytes = metadata[2];
          if (bytes != null && (bytes is! int || bytes < 0)) {
            throw const CatalogException(CatalogError.corrupt);
          }
          size = bytes as int?;
          uploaded = _metadataDate(metadata[3]);
          modified = _metadataDate(metadata[4]);
        }
      } on FormatException {
        throw const CatalogException(CatalogError.corrupt);
      }
    }
    return CatalogItem(
      id: id,
      kind: kind,
      name: name,
      mime: mime,
      size: size,
      uploaded: uploaded,
      modified: modified,
      parent: row['parent'] as String?,
      order: row['sort_order'] as int,
    );
  }

  static DateTime? _metadataDate(Object? value) {
    if (value == null) return null;
    final date = value is String ? DateTime.tryParse(value) : null;
    if (date == null || !date.isUtc || date.toIso8601String() != value) {
      throw const CatalogException(CatalogError.corrupt);
    }
    return date;
  }

  Uint8List _encrypt(
    String table,
    String column,
    String? id,
    String value, {
    int maxBytes = 4056,
  }) {
    final nonce = _sodium.randombytes.buf(24);
    final message = utf8.encode(value);
    try {
      if (message.length > maxBytes)
        throw const CatalogException(CatalogError.limit);
      final cipher = _sodium.crypto.aeadXChaCha20Poly1305IETF.encrypt(
        message: message,
        nonce: nonce,
        key: _rowKey,
        additionalData: _associatedData(table, column, id),
      );
      return Uint8List.fromList([...nonce, ...cipher]);
    } finally {
      message.fillRange(0, message.length, 0);
    }
  }

  String _decrypt(
    String table,
    String column,
    String? id,
    Uint8List blob, {
    int maxBytes = 4096,
  }) {
    if (blob.length < 40 || blob.length > maxBytes) {
      throw const CatalogException(CatalogError.corrupt);
    }
    Uint8List? clear;
    try {
      clear = _sodium.crypto.aeadXChaCha20Poly1305IETF.decrypt(
        cipherText: Uint8List.sublistView(blob, 24),
        nonce: Uint8List.sublistView(blob, 0, 24),
        key: _rowKey,
        additionalData: _associatedData(table, column, id),
      );
      return utf8.decode(clear);
    } on SodiumException {
      throw const CatalogException(CatalogError.corrupt);
    } on FormatException {
      throw const CatalogException(CatalogError.corrupt);
    } finally {
      clear?.fillRange(0, clear.length, 0);
    }
  }

  Uint8List _associatedData(String table, String column, String? id) =>
      utf8.encode(
        jsonEncode([
          _rowSchemaVersion,
          table,
          column,
          [workspace, if (id != null) id],
        ]),
      );

  Uint8List _token(String prefix) => _sodium.crypto.genericHash(
    message: utf8.encode(prefix),
    key: _searchKey,
    outLen: 32,
  );

  static Set<String> _words(String value) => _word
      .allMatches(unicode.nfc(value).toLowerCase())
      .map((match) => match.group(0)!)
      .toSet();

  void _replaceTerms(CatalogItemKind kind, String id, String name) {
    _deleteTerms(kind, id);
    final insert = _db.prepare(
      'INSERT OR IGNORE INTO search_terms (workspace, token, kind, object_id) '
      'VALUES (?, ?, ?, ?)',
    );
    try {
      for (final word in _words(name)) {
        final prefix = StringBuffer();
        for (final point in word.runes.take(16)) {
          prefix.writeCharCode(point);
          insert.execute([
            workspace,
            _token(prefix.toString()),
            kind.index,
            id,
          ]);
        }
      }
    } finally {
      insert.dispose();
    }
  }

  void _deleteTerms(CatalogItemKind kind, String id) {
    _db.execute(
      'DELETE FROM search_terms WHERE workspace = ? AND kind = ? AND object_id = ?',
      [workspace, kind.index, id],
    );
  }

  Row? _folder(String id) {
    final rows = _db.select(
      'SELECT parent FROM folders WHERE workspace = ? AND id = ?',
      [workspace, id],
    );
    return rows.isEmpty ? null : rows.single;
  }

  Row _requireFolder(String id) =>
      _folder(id) ?? (throw const CatalogException(CatalogError.missingFolder));

  int _parentDepth(String? parent, {String? moving}) {
    var depth = 0;
    var ancestor = parent;
    while (ancestor != null) {
      if (ancestor == moving || ++depth > _maxDepth) {
        throw const CatalogException(CatalogError.invalidTree);
      }
      ancestor = _requireFolder(ancestor)['parent'] as String?;
    }
    return depth;
  }

  void _verifyWorkspaceKey({bool allowCreate = true}) {
    void verify() {
      final rows = _db.select('SELECT key_check FROM workspaces WHERE id = ?', [
        workspace,
      ]);
      if (rows.isEmpty) {
        if (!allowCreate) {
          if (_db.select('SELECT 1 FROM workspaces LIMIT 1').isNotEmpty) {
            throw const CatalogException(CatalogError.corrupt);
          }
          return;
        }
        final check = _encrypt('workspaces', 'key_check', null, _keyCheckText);
        _db.execute('INSERT INTO workspaces (id, key_check) VALUES (?, ?)', [
          workspace,
          check,
        ]);
      } else {
        final check = rows.single['key_check'];
        if (check is! Uint8List ||
            _decrypt('workspaces', 'key_check', null, check) != _keyCheckText) {
          throw const CatalogException(CatalogError.corrupt);
        }
      }
    }

    if (allowCreate) {
      _write(verify);
    } else {
      verify();
    }
  }

  void _bumpRevision() {
    _db.execute(
      'UPDATE workspaces SET tree_revision = tree_revision + 1 WHERE id = ?',
      [workspace],
    );
  }

  T _write<T>(T Function() work) => _transaction(_db, work);

  static T _transaction<T>(
    Database db,
    T Function() work, {
    bool write = true,
  }) {
    db.execute(write ? 'BEGIN IMMEDIATE' : 'BEGIN');
    try {
      final result = work();
      db.execute('COMMIT');
      return result;
    } catch (_) {
      db.execute('ROLLBACK');
      rethrow;
    }
  }

  static SecureKey _derive(
    Sodium sodium,
    SecureKey master,
    Uint8List installationId,
    TvlLocalKey purpose,
  ) {
    final key = sodium.crypto.genericHash(
      message: TvlKeyDomains.local(installationId, purpose),
      key: master,
      outLen: 32,
    );
    try {
      return sodium.secureCopy(key);
    } finally {
      key.fillRange(0, key.length, 0);
    }
  }

  static void _validateId(String id) {
    if (id.length != 32 || !_idPattern.hasMatch(id)) {
      throw ArgumentError('Invalid catalog object ID');
    }
  }

  static void _validateName(String name) {
    if (name.isEmpty ||
        name.runes.length > 255 ||
        name.runes.any(
          (point) => point == 0 || (point >= 0xd800 && point <= 0xdfff),
        )) {
      throw ArgumentError('Invalid catalog name');
    }
  }

  static void _validateItem(String id, String name, String? parent, int order) {
    _validateId(id);
    _validateName(name);
    _validatePlacement(parent, order);
  }

  static void _validatePlacement(String? parent, int order) {
    if (parent != null) _validateId(parent);
    if (order < 0 || order > 0x7fffffff) {
      throw ArgumentError('Invalid catalog sort order');
    }
  }

  static void _initialize(Database db, void Function() backupVersionOne) {
    db.execute('PRAGMA foreign_keys = ON');
    db.execute('PRAGMA busy_timeout = 1500');
    db.execute('PRAGMA trusted_schema = OFF');
    _transaction(db, () {
      final version = db.userVersion;
      if (version == _schemaVersion) return;
      if (version >= 1 && version < _schemaVersion) {
        if (version == 1) {
          backupVersionOne();
          db.execute(_backupSchema);
        }
        if (version <= 2) db.execute(_syncSchema);
        if (version <= 3) db.execute(_pendingSchema);
        db.execute(_thumbnailSchema);
        db.userVersion = _schemaVersion;
        return;
      }
      if (version != 0 ||
          db
              .select(
                "SELECT 1 FROM sqlite_master WHERE name NOT LIKE 'sqlite_%' LIMIT 1",
              )
              .isNotEmpty) {
        throw const CatalogException(CatalogError.unsupportedSchema);
      }
      db.execute(_schema);
      db.execute(_backupSchema);
      db.execute(_syncSchema);
      db.execute(_pendingSchema);
      db.execute(_thumbnailSchema);
      db.userVersion = _schemaVersion;
    });
    db.execute('PRAGMA journal_mode = WAL');
    db.execute('PRAGMA synchronous = FULL');
    db.execute('PRAGMA wal_autocheckpoint = 256');
  }

  static const _thumbnailSchema =
      '''
    CREATE TABLE thumbnails (
      workspace TEXT NOT NULL REFERENCES workspaces(id) ON DELETE CASCADE,
      id TEXT NOT NULL,
      seen INTEGER NOT NULL,
      bytes BLOB NOT NULL CHECK(length(bytes) BETWEEN 1 AND $_thumbnailBytes),
      PRIMARY KEY (workspace, id)
    ) WITHOUT ROWID;
    CREATE INDEX thumbnails_seen ON thumbnails(seen DESC, workspace, id);
  ''';

  static const _pendingSchema = '''
    CREATE TABLE forum_pending (
      workspace TEXT NOT NULL REFERENCES workspaces(id),
      scope TEXT NOT NULL,
      payload BLOB NOT NULL,
      PRIMARY KEY (workspace, scope)
    ) WITHOUT ROWID;
    CREATE TABLE forum_transfer_checkpoint (
      workspace TEXT NOT NULL REFERENCES workspaces(id),
      scope TEXT NOT NULL,
      payload BLOB NOT NULL,
      PRIMARY KEY (workspace, scope)
    ) WITHOUT ROWID;
  ''';

  static const _syncSchema = '''
    CREATE TABLE forum_cache (
      workspace TEXT NOT NULL REFERENCES workspaces(id),
      scope TEXT NOT NULL,
      payload BLOB NOT NULL,
      PRIMARY KEY (workspace, scope)
    ) WITHOUT ROWID;
    CREATE TABLE vault_sync (
      workspace TEXT NOT NULL REFERENCES workspaces(id),
      scope TEXT NOT NULL,
      completed BLOB NOT NULL,
      PRIMARY KEY (workspace, scope)
    ) WITHOUT ROWID;
  ''';

  static void _backupBeforeMigration(
    String path,
    Database Function(String, {bool readOnly}) connect,
  ) {
    // The caller holds a RESERVED lock, preventing another writer from
    // changing the v1 source while the independent read connection copies it.
    final location = File(path).absolute;
    final folder = location.parent.createTempSync('.catalog-v1-');
    final target = '${folder.path}${Platform.pathSeparator}catalog.sqlite3';
    try {
      final source = connect(location.path, readOnly: true);
      try {
        source.execute('VACUUM INTO ?', [target]);
      } finally {
        source.dispose();
      }
      final backup = File(target).openSync(mode: FileMode.append);
      try {
        backup.flushSync();
      } finally {
        backup.closeSync();
      }
      final verified = connect(target, readOnly: true);
      try {
        final check = verified.select('PRAGMA quick_check');
        if (verified.userVersion != 1 ||
            check.length != 1 ||
            check.single.values.single != 'ok') {
          throw const CatalogException(CatalogError.corrupt);
        }
      } finally {
        verified.dispose();
      }
    } catch (_) {
      folder.deleteSync(recursive: true);
      rethrow;
    }
  }

  static const _backupSchema = '''
    CREATE TABLE backup_state (
      workspace TEXT NOT NULL REFERENCES workspaces(id) ON DELETE CASCADE,
      account_id INTEGER NOT NULL CHECK (account_id > 0),
      chat TEXT NOT NULL,
      saved_revision INTEGER NOT NULL CHECK (saved_revision >= 0),
      remote_id TEXT NOT NULL,
      PRIMARY KEY (workspace, account_id, chat)
    ) WITHOUT ROWID;
    CREATE TABLE topics (
      workspace TEXT NOT NULL REFERENCES workspaces(id) ON DELETE CASCADE,
      account_id INTEGER NOT NULL CHECK (account_id > 0),
      chat TEXT NOT NULL,
      id TEXT NOT NULL,
      parent TEXT,
      sort_order INTEGER NOT NULL CHECK (sort_order >= 0),
      PRIMARY KEY (workspace, account_id, chat, id),
      FOREIGN KEY (workspace, parent) REFERENCES folders(workspace, id)
    ) WITHOUT ROWID;
    CREATE INDEX topics_parent ON topics(workspace, parent);
  ''';

  static const _schema = '''
    CREATE TABLE workspaces (
      id TEXT PRIMARY KEY,
      tree_revision INTEGER NOT NULL DEFAULT 0,
      key_check BLOB NOT NULL
    ) WITHOUT ROWID;
    CREATE TABLE folders (
      workspace TEXT NOT NULL REFERENCES workspaces(id) ON DELETE CASCADE,
      id TEXT NOT NULL,
      parent TEXT,
      sort_order INTEGER NOT NULL CHECK (sort_order >= 0),
      name BLOB NOT NULL,
      PRIMARY KEY (workspace, id),
      FOREIGN KEY (workspace, parent) REFERENCES folders(workspace, id)
    ) WITHOUT ROWID;
    CREATE INDEX folder_children ON folders(workspace, parent, sort_order, id);
    CREATE TABLE files (
      workspace TEXT NOT NULL REFERENCES workspaces(id) ON DELETE CASCADE,
      id TEXT NOT NULL,
      parent TEXT,
      sort_order INTEGER NOT NULL CHECK (sort_order >= 0),
      metadata BLOB NOT NULL,
      PRIMARY KEY (workspace, id),
      FOREIGN KEY (workspace, parent) REFERENCES folders(workspace, id)
    ) WITHOUT ROWID;
    CREATE INDEX file_children ON files(workspace, parent, sort_order, id);
    CREATE TABLE search_terms (
      workspace TEXT NOT NULL REFERENCES workspaces(id) ON DELETE CASCADE,
      token BLOB NOT NULL CHECK (length(token) = 32),
      kind INTEGER NOT NULL CHECK (kind IN (0, 1)),
      object_id TEXT NOT NULL,
      PRIMARY KEY (workspace, token, kind, object_id)
    ) WITHOUT ROWID;
    CREATE INDEX terms_object ON search_terms(workspace, kind, object_id);
  ''';
}
