import 'dart:convert';
import 'dart:typed_data';

import 'package:sodium/sodium.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:tvl_core/tvl_core.dart';
import 'package:unorm_dart/unorm_dart.dart' as unicode;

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
  });

  final String id;
  final CatalogItemKind kind;
  final String name;
  final String? parent;
  final int order;
  final String? mime;
}

typedef CatalogCursor = ({int order, String id});
typedef CatalogSearchCursor = ({CatalogItemKind kind, String id});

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

  static const _schemaVersion = 1;
  static const _keyCheckText = 'TVL1 catalog workspace';
  static final _idPattern = RegExp(r'^[0-9a-f]{32}$');
  static final _word = RegExp(r'[\p{L}\p{N}]+', unicode: true);
  static const _pageSize = 50;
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
      _initialize(db);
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
      _db.execute(
        'INSERT INTO folders (workspace, id, parent, sort_order, name) '
        'VALUES (?, ?, ?, ?, ?)',
        [workspace, id, parent, order, _encrypt('folders', 'name', id, name)],
      );
      _replaceTerms(CatalogItemKind.folder, id, name);
      _bumpRevision();
    });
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
        SELECT MAX(depth) AS height FROM subtree
        ''',
                    [id, workspace, _maxDepth],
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

  /// Deletes an empty folder. Children and locally organized files are
  /// protected by restrictive foreign keys.
  void deleteFolder(String id) {
    _validateId(id);
    _write(() {
      _requireFolder(id);
      final children = _db.select(
        'SELECT 1 FROM folders WHERE workspace = ? AND parent = ? '
        'UNION ALL SELECT 1 FROM files WHERE workspace = ? AND parent = ? '
        'LIMIT 1',
        [workspace, id, workspace, id],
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
    String? parent,
    int order = 0,
  }) {
    _validateItem(id, name, parent, order);
    if (mime != null && mime.runes.length > 255) {
      throw const CatalogException(CatalogError.limit);
    }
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
          _encrypt('files', 'metadata', id, jsonEncode([name, mime])),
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
        final table = _table(kind);
        final rows = _db.select(
          'SELECT id, parent, sort_order, ${_column(kind)} FROM $table '
          'WHERE workspace = ? AND id = ?',
          [workspace, id],
        );
        if (rows.isEmpty) continue;
        final item = _decode(kind, rows.single);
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
    if (kind == CatalogItemKind.file) {
      try {
        final metadata = jsonDecode(value);
        if (metadata is! List ||
            metadata.length != 2 ||
            metadata[0] is! String ||
            (metadata[1] != null && metadata[1] is! String)) {
          throw const CatalogException(CatalogError.corrupt);
        }
        name = metadata[0] as String;
        mime = metadata[1] as String?;
      } on FormatException {
        throw const CatalogException(CatalogError.corrupt);
      }
    }
    return CatalogItem(
      id: id,
      kind: kind,
      name: name,
      mime: mime,
      parent: row['parent'] as String?,
      order: row['sort_order'] as int,
    );
  }

  Uint8List _encrypt(String table, String column, String? id, String value) {
    final nonce = _sodium.randombytes.buf(24);
    final message = utf8.encode(value);
    try {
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

  String _decrypt(String table, String column, String? id, Uint8List blob) {
    if (blob.length < 40 || blob.length > 4096) {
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
          _schemaVersion,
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

  void _write(void Function() work) => _transaction(_db, work);

  static void _transaction(Database db, void Function() work) {
    db.execute('BEGIN IMMEDIATE');
    try {
      work();
      db.execute('COMMIT');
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

  static void _initialize(Database db) {
    db.execute('PRAGMA foreign_keys = ON');
    db.execute('PRAGMA busy_timeout = 1500');
    db.execute('PRAGMA trusted_schema = OFF');
    _transaction(db, () {
      final version = db.userVersion;
      if (version == _schemaVersion) return;
      if (version != 0 ||
          db
              .select(
                "SELECT 1 FROM sqlite_master WHERE name NOT LIKE 'sqlite_%' LIMIT 1",
              )
              .isNotEmpty) {
        throw const CatalogException(CatalogError.unsupportedSchema);
      }
      db.execute(_schema);
      db.userVersion = _schemaVersion;
    });
    db.execute('PRAGMA journal_mode = WAL');
    db.execute('PRAGMA synchronous = FULL');
    db.execute('PRAGMA wal_autocheckpoint = 256');
  }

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
