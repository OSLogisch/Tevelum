import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:sodium/sodium.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:tvl_core/tvl_core.dart';
import 'package:unorm_dart/unorm_dart.dart' as unicode;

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

enum CatalogFolderIcon { work, travel, photos, music, archive }

typedef CatalogTelegramFile = ({
  String id,
  String name,
  String? mime,
  int size,
  DateTime uploaded,
  DateTime? modified,
  StorageDocumentRef source,
});

typedef _TelegramFileSource = ({StorageDocumentRef ref, bool remoteOnly});

typedef CatalogTrashItem = ({String id, String name, DateTime deletedAt});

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
    this.favorite = false,
    this.folderIcon,
    this.gallery = false,
    this.telegramSource,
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
  final bool favorite;
  final CatalogFolderIcon? folderIcon;
  final bool gallery;
  final StorageDocumentRef? telegramSource;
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

  static const _schemaVersion = 7;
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
      db = sqlite3.open(path);
      _initialize(db, path);
      final repository = CatalogRepository._(
        db,
        sodium,
        rowKey,
        searchKey,
        workspace,
      );
      repository._verifyWorkspaceKey();
      return repository;
    } catch (_) {
      db?.dispose();
      searchKey?.dispose();
      rowKey.dispose();
      rethrow;
    }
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
        'SELECT id, parent, sort_order, name, '
        '${_preferencesProjection(CatalogItemKind.folder)} FROM folders '
        'WHERE workspace = ? ORDER BY sort_order, id',
        [workspace],
      );
      final topics = _db.select(
        'SELECT id, parent, sort_order FROM topics '
        'WHERE workspace = ? AND account_id = ? AND chat = ? '
        'ORDER BY sort_order, id',
        [workspace, accountId, chat],
      );
      final files = _db.select(
        'SELECT files.id, parent, sort_order, metadata, source.topic, source.message, '
        '${_preferencesProjection(CatalogItemKind.file)} FROM files '
        'JOIN telegram_file_sources source ON source.workspace = files.workspace '
        'AND source.id = files.id '
        'WHERE files.workspace = ? AND source.account = ? AND source.chat = ? '
        'ORDER BY files.id',
        [workspace, accountId, int.parse(chat)],
      );
      return BackupTreeRevision(
        revision: state['tree_revision'] as int,
        savedRevision: state['saved_revision'] as int?,
        remoteBaselineId: state['remote_id'] as String?,
        trash: _readTrash(accountId, chat),
        files: files.map((row) {
          final file = _decode(CatalogItemKind.file, row);
          return BackupFile(
            id: file.id,
            topic: row['topic'] as int,
            message: row['message'] as int,
            name: file.name,
            parent: file.parent,
            order: file.order,
            favorite: file.favorite,
            mime: file.mime,
            size: file.size,
            uploaded: file.uploaded,
            modified: file.modified,
          );
        }).toList(),
        folders: folders.map((row) {
          final folder = _decode(CatalogItemKind.folder, row);
          return BackupFolder(
            id: folder.id,
            parent: folder.parent,
            name: folder.name,
            order: folder.order,
            preferences: (
              favorite: folder.favorite,
              icon: folder.folderIcon?.name,
              gallery: folder.gallery,
            ),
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

  List<BackupTrashEntry> readTrash({
    required int accountId,
    required String chat,
  }) {
    _validateScope(accountId, chat);
    return _readTrash(accountId, chat);
  }

  List<BackupTrashEntry> _readTrash(int accountId, String chat) => _db
      .select(
        'SELECT id, data FROM file_trash '
        'WHERE workspace = ? AND account_id = ? AND chat = ? ORDER BY id',
        [workspace, accountId, chat],
      )
      .map((row) => _decodeTrash(accountId, chat, row))
      .toList();

  BackupTrashEntry _decodeTrash(int accountId, String chat, Row row) {
    final id = row['id'] as String;
    final clear = _decrypt(
      'file_trash',
      '$accountId:$chat',
      id,
      row['data'] as Uint8List,
    );
    final entry = BackupTrashEntry.fromJson(jsonDecode(clear));
    if (entry.fileId != id) throw const CatalogException(CatalogError.corrupt);
    return entry;
  }

  BackupTrashEntry? _trashEntry(StorageScope scope, String id) {
    final chat = scope.chatId.toString();
    final rows = _db.select(
      'SELECT id, data FROM file_trash '
      'WHERE workspace = ? AND account_id = ? AND chat = ? AND id = ?',
      [workspace, scope.accountId, chat, id],
    );
    return rows.isEmpty
        ? null
        : _decodeTrash(scope.accountId, chat, rows.single);
  }

  List<CatalogTrashItem> listTrashedFiles(StorageScope scope, {String? after}) {
    final chat = scope.chatId.toString();
    _validateScope(scope.accountId, chat);
    if (after != null) _validateId(after);
    final result = <CatalogTrashItem>[];
    var cursor = after;
    while (result.length < _pageSize) {
      final rows = _db.select(
        'SELECT id, data FROM file_trash '
        'WHERE workspace = ? AND account_id = ? AND chat = ? '
        '${cursor == null ? '' : 'AND id > ?'} ORDER BY id LIMIT $_pageSize',
        [workspace, scope.accountId, chat, if (cursor != null) cursor],
      );
      for (final row in rows) {
        final entry = _decodeTrash(scope.accountId, chat, row);
        cursor = entry.fileId;
        if (!entry.trashed) continue;
        final files = _db.select(
          'SELECT id, parent, sort_order, metadata, '
          '${_preferencesProjection(CatalogItemKind.file)} FROM files '
          'WHERE workspace = ? AND id = ?',
          [workspace, entry.fileId],
        );
        result.add((
          id: entry.fileId,
          name: files.isEmpty
              ? entry.fileId
              : _decode(CatalogItemKind.file, files.single).name,
          deletedAt: entry.deletedAt,
        ));
        if (result.length == _pageSize) break;
      }
      if (rows.length < _pageSize) break;
    }
    return result;
  }

  void setFilesTrashed(StorageScope scope, List<String> ids, bool trashed) {
    final chat = scope.chatId.toString();
    _validateScope(scope.accountId, chat);
    final now = DateTime.fromMillisecondsSinceEpoch(
      DateTime.now().millisecondsSinceEpoch,
      isUtc: true,
    );
    _write(() {
      final changed = <BackupTrashEntry>[];
      for (final id in ids.toSet()) {
        _validateId(id);
        final previous = _trashEntry(scope, id);
        if ((previous?.trashed ?? false) == trashed) continue;
        final files = _db.select(
          'SELECT parent FROM files WHERE workspace = ? AND id = ?',
          [workspace, id],
        );
        if (trashed && files.isEmpty) {
          throw const CatalogException(CatalogError.conflict);
        }
        if (previous?.revision == 0x7fffffffffffffff) {
          throw const CatalogException(CatalogError.limit);
        }
        changed.add(
          BackupTrashEntry(
            fileId: id,
            originalFolder: trashed
                ? files.single['parent'] as String?
                : previous!.originalFolder,
            deletedAt: trashed ? now : previous!.deletedAt,
            revision: (previous?.revision ?? 0) + 1,
            operationId: _sodium.randombytes
                .buf(16)
                .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
                .join(),
            trashed: trashed,
          ),
        );
      }
      if (changed.isEmpty) return;
      _storeTrash(scope.accountId, chat, changed);
      _bumpRevision();
    });
  }

  bool mergeTrash({
    required int accountId,
    required String chat,
    required List<BackupTrashEntry> entries,
  }) => _write(() {
    _validateScope(accountId, chat);
    if (entries.isEmpty) return false;
    final merged = _storeTrash(accountId, chat, entries);
    if (merged.changed) _bumpRevision();
    return merged.changed;
  });

  ({bool matchesRemote, bool changed}) _storeTrash(
    int accountId,
    String chat,
    List<BackupTrashEntry> entries,
  ) {
    final existing = {
      for (final entry in _readTrash(accountId, chat)) entry.fileId: entry,
    };
    final merged = BackupTrashEntry.merge([...entries, ...existing.values]);
    final matchesRemote = merged.every(
      (entry) => !identical(existing[entry.fileId], entry),
    );
    if (entries.isEmpty) return (matchesRemote: matchesRemote, changed: false);
    var changed = false;
    final insert = _db.prepare(
      'INSERT INTO file_trash (workspace, account_id, chat, id, data) '
      'VALUES (?, ?, ?, ?, ?) ON CONFLICT(workspace, account_id, chat, id) '
      'DO UPDATE SET data = excluded.data',
    );
    try {
      for (final entry in merged) {
        final previous = existing[entry.fileId];
        if (previous != null && previous.sameState(entry)) continue;
        changed = true;
        if (!entry.trashed) {
          _db.execute(
            'UPDATE files SET parent = '
            '(SELECT id FROM folders WHERE workspace = ? AND id = ?) '
            'WHERE workspace = ? AND id = ?',
            [workspace, entry.originalFolder, workspace, entry.fileId],
          );
        }
        insert.execute([
          workspace,
          accountId,
          chat,
          entry.fileId,
          _encrypt(
            'file_trash',
            '$accountId:$chat',
            entry.fileId,
            jsonEncode(entry.toJson()),
          ),
        ]);
      }
    } finally {
      insert.dispose();
    }
    return (matchesRemote: matchesRemote, changed: changed);
  }

  bool markBackupSavedIfCurrent(
    int expectedRevision,
    String snapshotId, {
    List<BackupTrashEntry> trash = const [],
    required int accountId,
    required String chat,
  }) {
    _validateScope(accountId, chat);
    _validateId(snapshotId);
    return _write(() {
      if (revision != expectedRevision) return false;
      _storeTrash(accountId, chat, trash);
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
    if (snapshot.trashOnly ||
        snapshot.vault != workspace ||
        snapshot.chat != chat) {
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
        final settings = folder.preferences;
        if (settings == null) continue;
        _writePreference(
          CatalogItemKind.folder,
          folder.id,
          'favorite',
          settings.favorite ? 'true' : null,
        );
        _writePreference(
          CatalogItemKind.folder,
          folder.id,
          'icon',
          settings.icon,
        );
        _writeFolderGallery(folder.id, settings.gallery);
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
      for (final file in snapshot.files) {
        _putFile(
          id: file.id,
          name: file.name,
          mime: file.mime,
          size: file.size,
          uploaded: file.uploaded,
          modified: file.modified,
          parent: file.parent,
          order: file.order,
          telegramSource: (
            topic: (
              scope: (accountId: accountId, chatId: int.parse(chat)),
              topicId: file.topic,
            ),
            messageId: file.message,
          ),
          restorePlacement: true,
        );
        _writePreference(
          CatalogItemKind.file,
          file.id,
          'favorite',
          file.favorite ? 'true' : null,
        );
      }
      _db.execute(
        'DELETE FROM item_preferences WHERE workspace = ? AND kind = ? '
        'AND id NOT IN (SELECT id FROM folders WHERE workspace = ?)',
        [workspace, CatalogItemKind.folder.index, workspace],
      );
      _db.execute(
        'DELETE FROM folder_gallery WHERE workspace = ? '
        'AND id NOT IN (SELECT id FROM folders WHERE workspace = ?)',
        [workspace, workspace],
      );
      _bumpRevision();
      final merged = _storeTrash(accountId, chat, snapshot.trash);
      _setBackupBaseline(
        accountId,
        chat,
        merged.matchesRemote ? revision : expectedRevision,
        snapshot.id,
      );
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
      _deletePreferences(CatalogItemKind.folder, id);
      _db.execute('DELETE FROM folder_gallery WHERE workspace = ? AND id = ?', [
        workspace,
        id,
      ]);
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
    Uint8List? thumbnail,
    StorageDocumentRef? telegramSource,
  }) => _write(
    () => _putFile(
      id: id,
      name: name,
      mime: mime,
      size: size,
      uploaded: uploaded,
      modified: modified,
      parent: parent,
      order: order,
      thumbnail: thumbnail,
      telegramSource: telegramSource,
    ),
  );

  /// Imports authenticated manifest metadata without changing an existing placement.
  int recordTelegramFiles(
    StorageTopicRef topic,
    List<CatalogTelegramFile> files,
  ) {
    final scope = topic.scope;
    final chat = scope.chatId.toString();
    _validateScope(scope.accountId, chat);
    return _write(() {
      final placement = topicPlacements(
        accountId: scope.accountId,
        chat: chat,
        topicIds: [topic.topicId.toString()],
      );
      final parent = placement[topic.topicId.toString()]?.parent;
      var registered = 0;
      for (final file in files) {
        if (file.source.topic != topic || file.source.messageId <= 0) {
          throw const CatalogException(CatalogError.conflict);
        }
        final source = _telegramFileSource(file.id);
        if (source != null && source.ref != file.source) continue;
        final occupied = _db.select(
          'SELECT 1 FROM telegram_file_sources WHERE workspace = ? AND account = ? '
          'AND chat = ? AND topic = ? AND message = ? AND id != ?',
          [
            workspace,
            scope.accountId,
            scope.chatId,
            topic.topicId,
            file.source.messageId,
            file.id,
          ],
        );
        if (occupied.isNotEmpty) continue;
        _putFile(
          id: file.id,
          name: file.name,
          mime: file.mime,
          size: file.size,
          uploaded: file.uploaded,
          modified: file.modified,
          parent: parent,
          telegramSource: file.source,
        );
        registered++;
      }
      return registered;
    });
  }

  void _putFile({
    required String id,
    required String name,
    String? mime,
    int? size,
    DateTime? uploaded,
    DateTime? modified,
    String? parent,
    int order = 0,
    Uint8List? thumbnail,
    StorageDocumentRef? telegramSource,
    bool restorePlacement = false,
  }) {
    if (thumbnail != null &&
        (thumbnail.isEmpty || thumbnail.length > maxThumbnailBytes)) {
      throw const CatalogException(CatalogError.limit);
    }
    _validateItem(id, name, parent, order);
    final scope = telegramSource?.topic.scope;
    if (scope != null) {
      _validateScope(scope.accountId, scope.chatId.toString());
      if (scope.chatId >= 0 ||
          telegramSource!.topic.topicId <= 0 ||
          telegramSource.messageId <= 0) {
        throw const CatalogException(CatalogError.conflict);
      }
    }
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
    if (parent != null) _requireFolder(parent);
    final current = _telegramFileSource(id);
    if (telegramSource != null &&
        current != null &&
        current.ref != telegramSource) {
      throw const CatalogException(CatalogError.conflict);
    }
    final exists = _db.select(
      'SELECT 1 FROM files WHERE workspace = ? AND id = ?',
      [workspace, id],
    ).isNotEmpty;
    final preserveLocal =
        telegramSource != null && exists && current?.remoteOnly != true;
    final updatePlacement = telegramSource == null || restorePlacement
        ? 'parent = excluded.parent, sort_order = excluded.sort_order,'
        : '';
    _db.execute(
      '''
      INSERT INTO files (workspace, id, parent, sort_order, metadata)
      VALUES (?, ?, ?, ?, ?)
      ON CONFLICT(workspace, id) DO UPDATE SET
        $updatePlacement metadata = ${preserveLocal ? 'files.metadata' : 'excluded.metadata'}
      ''',
      [
        workspace,
        id,
        parent,
        order,
        _encrypt('files', 'metadata', id, metadata),
      ],
    );
    if (telegramSource != null && current == null) {
      _db.execute(
        'INSERT INTO telegram_file_sources '
        '(workspace, id, account, chat, topic, message, remote_only) '
        'VALUES (?, ?, ?, ?, ?, ?, ?)',
        [
          workspace,
          id,
          scope!.accountId,
          scope.chatId,
          telegramSource.topic.topicId,
          telegramSource.messageId,
          exists ? 0 : 1,
        ],
      );
      if (!restorePlacement) _bumpRevision();
    } else if (telegramSource == null && current?.remoteOnly == true) {
      _db.execute(
        'UPDATE telegram_file_sources SET remote_only = 0 '
        'WHERE workspace = ? AND id = ?',
        [workspace, id],
      );
    }
    if (!preserveLocal) _replaceTerms(CatalogItemKind.file, id, name);
    if (thumbnail != null) {
      _db.execute(
        'INSERT INTO gallery_thumbnails (workspace, id, data) VALUES (?, ?, ?) '
        'ON CONFLICT(workspace, id) ${preserveLocal ? 'DO NOTHING' : 'DO UPDATE SET data = excluded.data'}',
        [
          workspace,
          id,
          _encryptBytes('gallery_thumbnails', 'data', id, thumbnail),
        ],
      );
    }
  }

  void setFilesHidden(List<String> ids, bool hidden) {
    _write(() {
      for (final id in ids.toSet()) {
        _validateId(id);
        if (hidden) {
          _db.execute(
            'INSERT OR IGNORE INTO hidden_files (workspace, id) '
            'SELECT workspace, id FROM files WHERE workspace = ? AND id = ?',
            [workspace, id],
          );
        } else {
          _db.execute(
            'DELETE FROM hidden_files WHERE workspace = ? AND id = ?',
            [workspace, id],
          );
        }
      }
    });
  }

  List<CatalogItem> listHiddenFiles({String? after, StorageScope? scope}) {
    if (after != null) _validateId(after);
    const kind = CatalogItemKind.file;
    final visible = <CatalogItem>[];
    var cursor = after;
    while (visible.length < _pageSize) {
      final rows = _db.select(
        'SELECT id, parent, sort_order, metadata, ${_preferencesProjection(kind)} '
        'FROM files WHERE workspace = ? AND EXISTS ($_hiddenFile) '
        '${cursor == null ? '' : 'AND id > ?'} ORDER BY id LIMIT $_pageSize',
        [workspace, if (cursor != null) cursor],
      );
      for (final row in rows) {
        final id = row['id'] as String;
        cursor = id;
        if (!_fileVisible(id, scope)) continue;
        visible.add(_decode(kind, row));
        if (visible.length == _pageSize) break;
      }
      if (rows.length < _pageSize) break;
    }
    return visible;
  }

  static const _hiddenFile =
      'SELECT 1 FROM hidden_files WHERE hidden_files.workspace = files.workspace '
      'AND hidden_files.id = files.id';

  void moveFiles(List<String> ids, {String? parent}) {
    _write(() {
      if (parent != null) _requireFolder(parent);
      var includesRemote = false;
      for (final id in ids.toSet()) {
        _validateId(id);
        _db.execute(
          'UPDATE files SET parent = ? WHERE workspace = ? AND id = ?',
          [parent, workspace, id],
        );
        if (_db.updatedRows == 0) {
          throw const CatalogException(CatalogError.conflict);
        }
        includesRemote = includesRemote || _telegramFileSource(id) != null;
      }
      if (includesRemote) _bumpRevision();
    });
  }

  void deleteFile(String id) {
    _validateId(id);
    _write(() => _deleteFile(id));
  }

  void _deleteFile(String id) {
    final remote = _telegramFileSource(id) != null;
    _db.execute('DELETE FROM files WHERE workspace = ? AND id = ?', [
      workspace,
      id,
    ]);
    _deleteTerms(CatalogItemKind.file, id);
    _deletePreferences(CatalogItemKind.file, id);
    if (remote) _bumpRevision();
  }

  _TelegramFileSource? _telegramFileSource(String id) {
    final rows = _db.select(
      'SELECT account, chat, topic, message, remote_only FROM telegram_file_sources '
      'WHERE workspace = ? AND id = ?',
      [workspace, id],
    );
    if (rows.isEmpty) return null;
    final row = rows.single;
    return (
      ref: (
        topic: (
          scope: (accountId: row['account'] as int, chatId: row['chat'] as int),
          topicId: row['topic'] as int,
        ),
        messageId: row['message'] as int,
      ),
      remoteOnly: row['remote_only'] == 1,
    );
  }

  bool _fileVisible(String id, StorageScope? scope) {
    final source = _telegramFileSource(id);
    return source == null ||
        !source.remoteOnly ||
        source.ref.topic.scope == scope;
  }

  void removeTelegramFile(StorageDocumentRef ref) => _write(() {
    final scope = ref.topic.scope;
    final rows = _db.select(
      'SELECT id, remote_only FROM telegram_file_sources WHERE workspace = ? '
      'AND account = ? AND chat = ? AND topic = ? AND message = ?',
      [
        workspace,
        scope.accountId,
        scope.chatId,
        ref.topic.topicId,
        ref.messageId,
      ],
    );
    if (rows.isEmpty) return;
    final row = rows.single;
    final id = row['id'] as String;
    if (row['remote_only'] == 1) {
      _deleteFile(id);
    } else {
      _db.execute(
        'DELETE FROM telegram_file_sources WHERE workspace = ? AND id = ?',
        [workspace, id],
      );
      _bumpRevision();
    }
  });

  static const maxThumbnailBytes = 192 * 1024;

  Uint8List? galleryThumbnail(String id, {StorageScope? scope}) {
    _validateId(id);
    if (!_fileVisible(id, scope)) return null;
    final rows = _db.select(
      'SELECT data FROM gallery_thumbnails WHERE workspace = ? AND id = ?',
      [workspace, id],
    );
    if (rows.isEmpty) return null;
    return _decryptBytes(
      'gallery_thumbnails',
      'data',
      id,
      rows.single['data'] as Uint8List,
      maxBytes: maxThumbnailBytes,
    );
  }

  void setFolderGallery(String id, bool enabled) {
    _validateId(id);
    _write(() {
      _requireFolder(id);
      _writeFolderGallery(id, enabled);
      if (_db.updatedRows != 0) _bumpRevision();
    });
  }

  void _writeFolderGallery(String id, bool enabled) {
    _db.execute(
      enabled
          ? 'INSERT OR IGNORE INTO folder_gallery (workspace, id) VALUES (?, ?)'
          : 'DELETE FROM folder_gallery WHERE workspace = ? AND id = ?',
      [workspace, id],
    );
  }

  void setFavorite(CatalogItemKind kind, String id, bool favorite) =>
      _setPreference(kind, id, 'favorite', favorite ? 'true' : null);

  void setFolderIcon(String id, CatalogFolderIcon? icon) =>
      _setPreference(CatalogItemKind.folder, id, 'icon', icon?.name);

  void _setPreference(
    CatalogItemKind kind,
    String id,
    String field,
    String? value,
  ) {
    _validateId(id);
    _write(() {
      final rows = _db.select(
        'SELECT 1 FROM ${_table(kind)} WHERE workspace = ? AND id = ?',
        [workspace, id],
      );
      if (rows.isEmpty) throw const CatalogException(CatalogError.conflict);
      _writePreference(kind, id, field, value);
      if (_db.updatedRows != 0 &&
          (kind == CatalogItemKind.folder || _telegramFileSource(id) != null)) {
        _bumpRevision();
      }
    });
  }

  void _writePreference(
    CatalogItemKind kind,
    String id,
    String field,
    String? value,
  ) {
    if (value == null) {
      _db.execute(
        'DELETE FROM item_preferences WHERE workspace = ? '
        'AND kind = ? AND id = ? AND field = ?',
        [workspace, kind.index, id, field],
      );
      return;
    }
    final data = _encrypt('item_preferences', '${kind.name}:$field', id, value);
    _db.execute(
      'INSERT INTO item_preferences (workspace, kind, id, field, data) '
      'VALUES (?, ?, ?, ?, ?) '
      'ON CONFLICT(workspace, kind, id, field) DO UPDATE SET data = excluded.data',
      [workspace, kind.index, id, field, data],
    );
  }

  void _deletePreferences(CatalogItemKind kind, String id) {
    _db.execute(
      'DELETE FROM item_preferences WHERE workspace = ? AND kind = ? AND id = ?',
      [workspace, kind.index, id],
    );
  }

  static String _preferencesProjection(CatalogItemKind kind) {
    final table = _table(kind);
    final preferences = ['favorite', 'icon']
        .map(
          (field) =>
              "(SELECT data FROM item_preferences WHERE workspace = $table.workspace "
              "AND kind = ${kind.index} AND id = $table.id AND field = '$field') AS $field",
        )
        .join(', ');
    if (kind != CatalogItemKind.folder) return '$preferences, 0 AS gallery';
    return '$preferences, EXISTS (SELECT 1 FROM folder_gallery '
        'WHERE workspace = folders.workspace AND id = folders.id) AS gallery';
  }

  String? _readPreference(
    CatalogItemKind kind,
    String id,
    Row row,
    String field,
  ) {
    final value = row[field];
    if (value == null) return null;
    if (value is! Uint8List) throw const CatalogException(CatalogError.corrupt);
    return _decrypt('item_preferences', '${kind.name}:$field', id, value);
  }

  List<CatalogItem> listChildren(
    CatalogItemKind kind, {
    String? parent,
    CatalogCursor? after,
    StorageScope? trashScope,
  }) {
    if (parent != null) _validateId(parent);
    if (after != null) _validateId(after.id);
    final table = _table(kind);
    final column = _column(kind);
    final visible = <CatalogItem>[];
    var cursor = after;
    while (visible.length < _pageSize) {
      final rows = _db.select(
        '''
      SELECT id, parent, sort_order, $column, ${_preferencesProjection(kind)}
      FROM $table
      WHERE workspace = ? AND parent IS ?
        ${kind == CatalogItemKind.file ? 'AND NOT EXISTS ($_hiddenFile)' : ''}
        ${cursor == null ? '' : 'AND (sort_order, id) > (?, ?)'}
      ORDER BY sort_order, id
      LIMIT $_pageSize
      ''',
        [
          workspace,
          parent,
          if (cursor != null) ...[cursor.order, cursor.id],
        ],
      );
      for (final row in rows) {
        final id = row['id'] as String;
        cursor = (order: row['sort_order'] as int, id: id);
        final source = kind == CatalogItemKind.file
            ? _telegramFileSource(id)
            : null;
        if (kind == CatalogItemKind.file &&
            ((source?.remoteOnly == true &&
                    source?.ref.topic.scope != trashScope) ||
                (trashScope != null &&
                    _trashEntry(trashScope, id)?.trashed == true)))
          continue;
        final telegram = source?.ref.topic.scope == trashScope
            ? source?.ref
            : null;
        visible.add(_decode(kind, row, telegramSource: telegram));
        if (visible.length == _pageSize) break;
      }
      if (rows.length < _pageSize) break;
    }
    return List.unmodifiable(visible);
  }

  /// Intersects keyed token prefixes, then authenticates and checks candidate
  /// names to resolve long prefixes against their complete normalized words.
  List<CatalogItem> search(
    String query, {
    CatalogSearchCursor? after,
    StorageScope? trashScope,
  }) {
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
        SELECT outer.kind, outer.object_id FROM search_terms AS outer
        WHERE outer.workspace = ? AND outer.token = ?
          ${cursor == null ? '' : 'AND (outer.kind, outer.object_id) > (?, ?)'}
          ${List.filled(tokens.length - 1, 'AND EXISTS (SELECT 1 FROM search_terms AS other '
        'WHERE other.workspace = outer.workspace AND other.token = ? '
        'AND other.kind = outer.kind AND other.object_id = outer.object_id)').join(' ')}
        ORDER BY outer.kind, outer.object_id
        LIMIT $_pageSize
        ''',
        [
          workspace,
          tokens.first,
          if (cursor != null) ...[cursor.kind.index, cursor.id],
          ...tokens.skip(1),
        ],
      );
      for (final candidate in candidates) {
        final kind = CatalogItemKind.values[candidate['kind'] as int];
        final id = candidate['object_id'] as String;
        cursor = (kind: kind, id: id);
        final source = kind == CatalogItemKind.file
            ? _telegramFileSource(id)
            : null;
        if (kind == CatalogItemKind.file &&
            ((source?.remoteOnly == true &&
                    source?.ref.topic.scope != trashScope) ||
                (trashScope != null &&
                    _trashEntry(trashScope, id)?.trashed == true)))
          continue;
        final telegram = source?.ref.topic.scope == trashScope
            ? source?.ref
            : null;
        final table = _table(kind);
        final rows = _db.select(
          'SELECT id, parent, sort_order, ${_column(kind)}, '
          '${_preferencesProjection(kind)} FROM $table '
          'WHERE workspace = ? AND id = ? '
          "${kind == CatalogItemKind.file ? 'AND NOT EXISTS ($_hiddenFile)' : ''}",
          [workspace, id],
        );
        if (rows.isEmpty) continue;
        final item = _decode(kind, rows.single, telegramSource: telegram);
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

  List<CatalogItem> folderPath(String? id) {
    final path = <CatalogItem>[];
    while (id != null) {
      if (path.length >= _maxDepth) {
        throw const CatalogException(CatalogError.invalidTree);
      }
      final rows = _db.select(
        'SELECT id, parent, sort_order, name, '
        '${_preferencesProjection(CatalogItemKind.folder)} FROM folders '
        'WHERE workspace = ? AND id = ?',
        [workspace, id],
      );
      if (rows.isEmpty) {
        throw const CatalogException(CatalogError.missingFolder);
      }
      final folder = _decode(CatalogItemKind.folder, rows.single);
      path.add(folder);
      id = folder.parent;
    }
    return path.reversed.toList(growable: false);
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

  CatalogItem _decode(
    CatalogItemKind kind,
    Row row, {
    StorageDocumentRef? telegramSource,
  }) {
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
    final icon = _readPreference(kind, id, row, 'icon');
    return CatalogItem(
      id: id,
      kind: kind,
      name: name,
      mime: mime,
      size: size,
      uploaded: uploaded,
      modified: modified,
      favorite: _readPreference(kind, id, row, 'favorite') == 'true',
      folderIcon: CatalogFolderIcon.values
          .where((option) => option.name == icon)
          .firstOrNull,
      parent: row['parent'] as String?,
      gallery: row['gallery'] == 1,
      telegramSource: telegramSource,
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

  Uint8List _encrypt(String table, String column, String? id, String value) {
    final message = utf8.encode(value);
    try {
      return _encryptBytes(table, column, id, message);
    } finally {
      message.fillRange(0, message.length, 0);
    }
  }

  Uint8List _encryptBytes(
    String table,
    String column,
    String? id,
    Uint8List message,
  ) {
    final nonce = _sodium.randombytes.buf(24);
    final cipher = _sodium.crypto.aeadXChaCha20Poly1305IETF.encrypt(
      message: message,
      nonce: nonce,
      key: _rowKey,
      additionalData: _associatedData(table, column, id),
    );
    return Uint8List.fromList([...nonce, ...cipher]);
  }

  String _decrypt(String table, String column, String? id, Uint8List blob) {
    final clear = _decryptBytes(table, column, id, blob, maxBytes: 4096 - 40);
    try {
      return utf8.decode(clear);
    } on FormatException {
      throw const CatalogException(CatalogError.corrupt);
    } finally {
      clear.fillRange(0, clear.length, 0);
    }
  }

  Uint8List _decryptBytes(
    String table,
    String column,
    String? id,
    Uint8List blob, {
    required int maxBytes,
  }) {
    if (blob.length < 40 || blob.length > maxBytes + 40) {
      throw const CatalogException(CatalogError.corrupt);
    }
    try {
      return _sodium.crypto.aeadXChaCha20Poly1305IETF.decrypt(
        cipherText: Uint8List.sublistView(blob, 24),
        nonce: Uint8List.sublistView(blob, 0, 24),
        key: _rowKey,
        additionalData: _associatedData(table, column, id),
      );
    } on SodiumException {
      throw const CatalogException(CatalogError.corrupt);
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

  void _verifyWorkspaceKey() {
    _write(() {
      final rows = _db.select('SELECT key_check FROM workspaces WHERE id = ?', [
        workspace,
      ]);
      if (rows.isEmpty) {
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
    });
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

  static void _initialize(Database db, String path) {
    db.execute('PRAGMA foreign_keys = ON');
    db.execute('PRAGMA busy_timeout = 1500');
    db.execute('PRAGMA trusted_schema = OFF');
    _transaction(db, () {
      final version = db.userVersion;
      if (version == _schemaVersion) return;
      if (version == 1) {
        _backupBeforeMigration(path);
        db.execute(_backupSchema);
      }
      if (version == 1 || version == 2) {
        db.execute(_preferencesSchema);
      }
      if (version >= 1 && version <= 3) {
        db.execute(_trashSchema);
      }
      if (version >= 1 && version <= 4) {
        db.execute(_hiddenSchema);
      }
      if (version >= 1 && version <= 5) {
        db.execute(_gallerySchema);
      }
      if (version >= 1 && version <= 6) {
        db.execute(_telegramFilesSchema);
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
      db.execute(_preferencesSchema);
      db.execute(_trashSchema);
      db.execute(_hiddenSchema);
      db.execute(_gallerySchema);
      db.execute(_telegramFilesSchema);
      db.userVersion = _schemaVersion;
    });
    db.execute('PRAGMA journal_mode = WAL');
    db.execute('PRAGMA synchronous = FULL');
    db.execute('PRAGMA wal_autocheckpoint = 256');
  }

  static void _backupBeforeMigration(String path) {
    // The caller holds a RESERVED lock, preventing another writer from
    // changing the v1 source while the independent read connection copies it.
    final location = File(path).absolute;
    final folder = location.parent.createTempSync('.catalog-v1-');
    final target = '${folder.path}${Platform.pathSeparator}catalog.sqlite3';
    try {
      final source = sqlite3.open(location.path, mode: OpenMode.readOnly);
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
      final verified = sqlite3.open(target, mode: OpenMode.readOnly);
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

  static const _telegramFilesSchema = '''
    CREATE TABLE telegram_file_sources (
      workspace TEXT NOT NULL,
      id TEXT NOT NULL,
      account INTEGER NOT NULL,
      chat INTEGER NOT NULL,
      topic INTEGER NOT NULL,
      message INTEGER NOT NULL,
      remote_only INTEGER NOT NULL CHECK (remote_only IN (0, 1)),
      PRIMARY KEY (workspace, id),
      UNIQUE (workspace, account, chat, topic, message),
      FOREIGN KEY (workspace, id) REFERENCES files(workspace, id) ON DELETE CASCADE
    ) WITHOUT ROWID;
  ''';

  static const _gallerySchema = '''
    CREATE TABLE folder_gallery (
      workspace TEXT NOT NULL REFERENCES workspaces(id) ON DELETE CASCADE,
      id TEXT NOT NULL,
      PRIMARY KEY (workspace, id)
    ) WITHOUT ROWID;
    CREATE TABLE gallery_thumbnails (
      workspace TEXT NOT NULL,
      id TEXT NOT NULL,
      data BLOB NOT NULL,
      PRIMARY KEY (workspace, id),
      FOREIGN KEY (workspace, id) REFERENCES files(workspace, id) ON DELETE CASCADE
    ) WITHOUT ROWID;
  ''';

  static const _hiddenSchema = '''
    CREATE TABLE hidden_files (
      workspace TEXT NOT NULL,
      id TEXT NOT NULL,
      PRIMARY KEY (workspace, id),
      FOREIGN KEY (workspace, id) REFERENCES files(workspace, id) ON DELETE CASCADE
    ) WITHOUT ROWID;
  ''';

  static const _trashSchema = '''
    CREATE TABLE file_trash (
      workspace TEXT NOT NULL REFERENCES workspaces(id) ON DELETE CASCADE,
      account_id INTEGER NOT NULL CHECK (account_id > 0),
      chat TEXT NOT NULL,
      id TEXT NOT NULL,
      data BLOB NOT NULL,
      PRIMARY KEY (workspace, account_id, chat, id)
    ) WITHOUT ROWID;
  ''';

  static const _preferencesSchema = '''
    CREATE TABLE item_preferences (
      workspace TEXT NOT NULL REFERENCES workspaces(id) ON DELETE CASCADE,
      kind INTEGER NOT NULL CHECK (kind IN (0, 1)),
      id TEXT NOT NULL,
      field TEXT NOT NULL CHECK (field IN ('favorite', 'icon')),
      data BLOB NOT NULL,
      PRIMARY KEY (workspace, kind, id, field)
    ) WITHOUT ROWID;
  ''';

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
