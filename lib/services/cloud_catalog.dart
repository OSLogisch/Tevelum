part of 'cloud_tree.dart';

/// SQLCipher storage for the authenticated CloudWorkspace projection.
/// Keys, sessions and wrappers stay under the existing vault store.
final class CloudCatalog {
  CloudCatalog._(this.database, this._path, this._installationId);

  final Database database;
  final String _path;
  final Uint8List _installationId;
  late final tree = CloudTree._(this);

  static const snapshotTables = {
    'cloud_entries': 'id',
    'cloud_revisions': 'id',
    'cloud_claimed_topics': 'topic_id',
    'cloud_unavailable_topics': 'topic_id',
    'cloud_operations': 'id',
    'cloud_state': 'slot',
    'cloud_messages': 'message_id',
    'cloud_dependencies': 'message_id',
    'cloud_direct_cursors': 'topic',
    'cloud_retired_payloads': 'payload_key',
    'cloud_transfer_journal': 'message_id',
  };

  static CloudCatalog open(
    String path, {
    required Sodium sodium,
    required SecureKey masterKey,
    required Uint8List installationId,
  }) {
    final database = openVaultDatabase(
      path,
      sodium: sodium,
      masterKey: masterKey,
      installationId: installationId,
    );
    final catalog = CloudCatalog._(
      database,
      path,
      Uint8List.fromList(installationId),
    );
    try {
      database.execute('PRAGMA journal_mode = WAL');
      database.execute('PRAGMA synchronous = FULL');
      catalog.transaction(() {
        database.execute(_schema);
        final columns = database.select('PRAGMA table_info(cloud_messages)');
        if (!columns.any((column) => column['name'] == 'topic_id')) {
          database.execute(
            'ALTER TABLE cloud_messages ADD COLUMN topic_id INTEGER NOT NULL DEFAULT 0',
          );
        }
      });
      return catalog;
    } on Object {
      catalog.close();
      rethrow;
    }
  }

  Database openSnapshotReader({
    required Sodium sodium,
    required SecureKey masterKey,
  }) {
    return openVaultDatabase(
      _path,
      sodium: sodium,
      masterKey: masterKey,
      installationId: _installationId,
      readOnly: true,
    );
  }

  void close() => database.dispose();

  T transaction<T>(T Function() action) {
    // SAVEPOINT also preserves atomicity within a caller's larger transaction.
    database.execute('SAVEPOINT cloud_catalog_write');
    try {
      final result = action();
      database.execute('RELEASE cloud_catalog_write');
      return result;
    } on Object {
      database.execute('ROLLBACK TO cloud_catalog_write');
      database.execute('RELEASE cloud_catalog_write');
      rethrow;
    }
  }

  Iterable<int> get metadataMessageIds => metadataIdsBetween(1, null);

  Iterable<int> metadataIdsBetween(
    int lowerInclusive,
    int? upperExclusive, {
    int? topicId,
  }) sync* {
    var after = lowerInclusive - 1;
    while (true) {
      final rows = database.select(
        '''
        SELECT message_id FROM cloud_messages
        WHERE message_id > ?
          ${upperExclusive == null ? '' : 'AND message_id < ?'}
          ${topicId == null ? '' : 'AND topic_id IN (0, ?)'}
        ORDER BY message_id LIMIT 128
      ''',
        [
          after,
          if (upperExclusive != null) upperExclusive,
          if (topicId != null) topicId,
        ],
      );
      if (rows.isEmpty) return;
      for (final row in rows) {
        after = row['message_id'] as int;
        yield after;
      }
    }
  }

  bool containsMetadataMessage(int id, {int? topicId}) => database.select(
    'SELECT 1 FROM cloud_messages WHERE message_id = ? '
    '${topicId == null ? '' : 'AND topic_id IN (0, ?)'}',
    [id, if (topicId != null) topicId],
  ).isNotEmpty;

  /// Replace the authenticated projection while keeping local pending work.
  void resetMetadata() => transaction(() {
    for (final table in snapshotTables.keys) {
      if (table == 'cloud_transfer_journal') continue;
      database.execute('DELETE FROM $table');
    }
    database.execute('INSERT INTO cloud_state(slot) VALUES(1)');
  });

  /// Run inside the transaction that imports an authenticated snapshot.
  void validateSnapshot() {
    final state = database.select('SELECT * FROM cloud_state');
    if (state.length != 1 || state.single['slot'] != 1) throw _invalidSnapshot;
    final checkpoint = state.single['last_message_id'] as int;
    final profileRevision = state.single['profile_revision'] as int?;
    if (checkpoint <= 0 ||
        profileRevision == null ||
        profileRevision <= 0 ||
        profileRevision > checkpoint ||
        _profile == null ||
        lastAuthenticatedProfile == null ||
        _invalidSnapshotState(checkpoint))
      throw _invalidSnapshot;
    final unreachable = database.select('''
      WITH RECURSIVE reached(id) AS (
        SELECT id FROM cloud_entries WHERE parent_id IS NULL
        UNION
        SELECT child.id FROM cloud_entries child JOIN reached
          ON child.parent_id = reached.id
      )
      SELECT 1 FROM cloud_entries e
      WHERE NOT EXISTS(SELECT 1 FROM reached WHERE id = e.id) LIMIT 1
    ''');
    if (unreachable.isNotEmpty) throw _invalidSnapshot;
  }

  bool _invalidSnapshotState(int checkpoint) => database
      .select(
        '''
    SELECT 1 FROM cloud_entries e
      LEFT JOIN cloud_entries parent ON e.parent_id = parent.id
      LEFT JOIN cloud_revisions r ON e.id = r.id
    WHERE r.id IS NULL
      OR (e.parent_id IS NULL AND (e.folder_rank != 0 OR e.topic_id IS NULL OR e.topic_id <= 0))
      OR (e.topic_id IS NOT NULL AND NOT EXISTS (
        SELECT 1 FROM cloud_claimed_topics t WHERE t.topic_id = e.topic_id
      ))
      OR (e.parent_id IS NOT NULL AND (parent.id IS NULL OR parent.folder_rank != 0 OR e.topic_id IS NOT NULL))
      OR (e.folder_rank = 0 AND (e.manifest_id IS NOT NULL OR e.direct_kind IS NOT NULL))
      OR (e.folder_rank = 1 AND (
        e.manifest_id IS NULL OR e.manifest_id <= 0 OR e.file_topic_id IS NULL OR e.file_topic_id <= 0
        OR e.size < 0 OR e.mime IS NULL OR abs(e.added_at) > 8640000000000000
        OR (e.direct_kind IS NOT NULL AND e.direct_kind NOT IN ('plain', 'foreignEncrypted', 'unreadable'))
      ))
    UNION ALL
    SELECT 1 FROM cloud_revisions WHERE revision <= 0 OR revision > ?
    UNION ALL
    SELECT 1 FROM cloud_operations WHERE message_id <= 0 OR message_id > ? OR conflict NOT IN (0, 1)
    UNION ALL
    SELECT 1 FROM cloud_messages WHERE message_id <= 0 OR message_id > ? OR topic_id < 0
    UNION ALL
    SELECT 1 FROM cloud_dependencies WHERE message_id <= 0 OR message_id > ?
    UNION ALL
    SELECT 1 FROM cloud_direct_cursors WHERE topic <= 0 OR last_message < 0
    UNION ALL
    SELECT 1 FROM cloud_retired_payloads p
      WHERE topic_id <= 0 OR manifest_id <= 0 OR direct NOT IN (0, 1)
        OR payload_key != (topic_id || ':' || manifest_id)
        OR message_id <= 0 OR message_id > ?
        OR EXISTS (
          SELECT 1 FROM cloud_entries e
            WHERE e.file_topic_id = p.topic_id AND e.manifest_id = p.manifest_id
        )
    UNION ALL
    SELECT 1 FROM cloud_transfer_journal WHERE message_id <= 0 OR topic_id <= 0 OR size <= 0 OR length(bytes) != size
    LIMIT 1
  ''',
        [checkpoint, checkpoint, checkpoint, checkpoint, checkpoint],
      )
      .isNotEmpty;

  static const _invalidSnapshot = FormatException(
    'Invalid cloud snapshot state',
  );

  Iterable<int> get missingMetadataDependencies sync* {
    var after = 0;
    while (true) {
      final rows = database.select(
        '''
        SELECT d.message_id FROM cloud_dependencies d
        WHERE d.message_id > ? AND NOT EXISTS (
          SELECT 1 FROM cloud_messages m WHERE m.message_id = d.message_id
        ) ORDER BY d.message_id LIMIT 128
      ''',
        [after],
      );
      if (rows.isEmpty) return;
      for (final row in rows) {
        after = row['message_id'] as int;
        yield after;
      }
    }
  }

  CloudVaultProfile? get lastAuthenticatedProfile {
    final data = _state['authenticated_profile'] as String?;
    return data == null ? null : _decodeProfile(data);
  }

  /// Persist history in the same transaction as the corresponding tree apply.
  void rememberMetadataMessage(
    CloudChange change, {
    Uint8List? ciphertextDigest,
    int topicId = 0,
  }) {
    database.execute(
      '''
      INSERT INTO cloud_messages(message_id, operation_id, ciphertext_digest, topic_id)
      VALUES(?, ?, ?, ?)
    ''',
      [change.messageId, change.operationId, ciphertextDigest, topicId],
    );
    final profile = change.profile;
    if (profile != null) {
      database.execute(
        'UPDATE cloud_state SET authenticated_profile = ? WHERE slot = 1',
        [_encodeProfile(profile.value)],
      );
    }
    if (change.recovered && _profileRevision == change.messageId) {
      database.execute('DELETE FROM cloud_dependencies');
    } else {
      final dependencies = {
        if (profile?.expected case final revision?) revision,
        for (final edit in change.edits)
          if (edit.expected case final revision?) revision,
      };
      for (final dependency in dependencies) {
        database.execute(
          'INSERT OR IGNORE INTO cloud_dependencies(message_id) VALUES(?)',
          [dependency],
        );
      }
    }
  }

  Row get _state =>
      database.select('SELECT * FROM cloud_state WHERE slot = 1').single;

  int get _lastMessageId => _state['last_message_id'] as int;

  int? get _profileRevision => _state['profile_revision'] as int?;

  CloudVaultProfile? get _profile {
    final data = _state['profile'] as String?;
    return data == null ? null : _decodeProfile(data);
  }

  void _advance(int messageId) => database.execute(
    'UPDATE cloud_state SET last_message_id = ? WHERE slot = 1',
    [messageId],
  );

  void _apply(CloudChange change, bool conflict) {
    database.execute(
      '''
      INSERT INTO cloud_operations(id, message_id, conflict) VALUES(?, ?, ?)
    ''',
      [change.operationId, change.messageId, conflict ? 1 : 0],
    );
    if (conflict) return;

    if (change.profile case final profile?) {
      database.execute(
        '''
        UPDATE cloud_state SET profile = ?, profile_revision = ? WHERE slot = 1
      ''',
        [_encodeProfile(profile.value), change.messageId],
      );
    }
    for (final edit in change.edits) {
      database.execute('DELETE FROM cloud_entries WHERE id = ?', [edit.id]);
    }
    for (final edit in change.edits) {
      database.execute(
        '''
        INSERT INTO cloud_revisions(id, revision) VALUES(?, ?)
        ON CONFLICT(id) DO UPDATE SET revision = excluded.revision
      ''',
        [edit.id, change.messageId],
      );
      final entry = edit.entry;
      if (entry == null) continue;
      final file = entry.file;
      database.execute(
        '''
        INSERT INTO cloud_entries
          (id, name, name_fold, parent_id, topic_id, trashed, folder_rank,
           file_topic_id, manifest_id, thumbnail_id, size, mime, added_at,
           media, direct_kind)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
      ''',
        [
          entry.id,
          entry.name,
          entry.name.toLowerCase(),
          entry.parentId,
          entry.topicId,
          entry.trashed ? 1 : 0,
          entry.isFolder ? 0 : 1,
          file?.topicId,
          file?.manifestMessageId,
          file?.thumbnailMessageId,
          file?.size ?? 0,
          file?.mimeType,
          file?.addedAt.millisecondsSinceEpoch ?? 0,
          CloudTree._isMedia(entry) ? 1 : 0,
          entry.directKind?.name,
        ],
      );
      if (entry.topicId case final topic?) {
        database.execute(
          'INSERT OR IGNORE INTO cloud_claimed_topics(topic_id) VALUES(?)',
          [topic],
        );
      }
    }
    for (final payload in change.retiredPayloads) {
      database.execute(
        '''
        INSERT INTO cloud_retired_payloads
          (payload_key, topic_id, manifest_id, direct, message_id)
        VALUES(?, ?, ?, ?, ?)
        ''',
        [
          '${payload.topicId}:${payload.manifestMessageId}',
          payload.topicId,
          payload.manifestMessageId,
          payload.direct ? 1 : 0,
          change.messageId,
        ],
      );
    }
  }

  bool _hasOperation(String id) => database.select(
    'SELECT 1 FROM cloud_operations WHERE id = ?',
    [id],
  ).isNotEmpty;

  bool _hasConflict(String id) => database.select(
    'SELECT 1 FROM cloud_operations WHERE conflict = 1 AND id = ?',
    [id],
  ).isNotEmpty;

  List<String> _conflicts() => [
    for (final row in database.select(
      'SELECT id FROM cloud_operations WHERE conflict = 1 ORDER BY message_id',
    ))
      row['id'] as String,
  ];

  int? _revision(String id) =>
      database.select('SELECT revision FROM cloud_revisions WHERE id = ?', [
            id,
          ]).firstOrNull?['revision']
          as int?;

  bool _hasTopicHistory(int topicId) => database.select(
    'SELECT 1 FROM cloud_claimed_topics WHERE topic_id = ?',
    [topicId],
  ).isNotEmpty;

  String? _topicOwner(int topicId) =>
      database.select('SELECT id FROM cloud_entries WHERE topic_id = ?', [
            topicId,
          ]).firstOrNull?['id']
          as String?;

  bool _isTopicUnavailable(int topicId) => database.select(
    'SELECT 1 FROM cloud_unavailable_topics WHERE topic_id = ?',
    [topicId],
  ).isNotEmpty;

  bool _setTopicAvailable(int topicId, bool available) {
    if (available) {
      database.execute(
        'DELETE FROM cloud_unavailable_topics WHERE topic_id = ?',
        [topicId],
      );
    } else {
      database.execute(
        'INSERT OR IGNORE INTO cloud_unavailable_topics(topic_id) VALUES(?)',
        [topicId],
      );
    }
    return database.updatedRows > 0;
  }

  CloudEntry? _entry(String id) {
    final row = database.select('SELECT * FROM cloud_entries WHERE id = ?', [
      id,
    ]).firstOrNull;
    return row == null ? null : _decodeEntry(row);
  }

  Iterable<CloudEntry> _childrenOf(String? parentId) =>
      _byId(['parent_id IS ?'], [parentId]);

  Iterable<CloudEntry> _referencingPayload(CloudPayloadRef file) => _byId(
    ['file_topic_id = ?', 'manifest_id = ?'],
    [file.topicId, file.manifestMessageId],
  );

  bool _isPayloadRetired(CloudPayloadRef ref) => database.select(
    'SELECT 1 FROM cloud_retired_payloads WHERE payload_key = ?',
    ['${ref.topicId}:${ref.manifestMessageId}'],
  ).isNotEmpty;

  Iterable<CloudEntry> _visibleEntries() => _excludedEntries()
      ? _byId(['id NOT IN (SELECT id FROM excluded)'], [], cte: _excluded)
      : _byId([], []);

  Iterable<CloudEntry> _trashedRoots() =>
      _byId(['trashed = 1', _isTrashRoot], [], cte: _trashDescendants);

  bool _excludedEntries() => database.select('''
    SELECT 1 FROM cloud_entries WHERE trashed = 1
    UNION ALL
    SELECT 1 FROM cloud_unavailable_topics
    LIMIT 1
  ''').isNotEmpty;

  Iterable<CloudEntry> _byId(
    List<String> predicates,
    List<Object?> values, {
    String cte = '',
  }) sync* {
    String? after;
    while (true) {
      final where = [...predicates, if (after != null) 'id > ?'];
      final rows = database.select(
        '''
        $cte
        SELECT * FROM cloud_entries
        ${where.isEmpty ? '' : 'WHERE ${where.join(' AND ')}'}
        ORDER BY id LIMIT 128
      ''',
        [...values, if (after != null) after],
      );
      if (rows.isEmpty) return;
      for (final row in rows) {
        after = row['id'] as String;
        yield _decodeEntry(row);
      }
      if (rows.length < 128) return;
    }
  }

  CloudEntryPage _page(
    String? parentId,
    String query,
    CloudEntryOrder order,
    CloudEntryCursor? after,
    int limit,
    bool foldersOnly,
    bool mediaOnly,
    bool trashOnly,
    bool allFolders,
  ) {
    final ctes = <String>[];
    final filters = <String>[];
    final values = <Object?>[];

    if (trashOnly) {
      ctes.add(_trashDescendantsBody);
      filters.addAll(['trashed = 1', _isTrashRoot]);
    } else {
      if (_excludedEntries()) {
        ctes.add(_excludedBody);
        filters.add('id NOT IN (SELECT id FROM excluded)');
      }
      if (query.isEmpty && !allFolders) {
        filters.add('parent_id IS ?');
        values.add(parentId);
      } else if (parentId != null) {
        ctes.add(_descendantsBody);
        values.add(parentId);
        filters.add('id IN (SELECT id FROM descendants)');
      }
    }
    if (foldersOnly || allFolders) filters.add('folder_rank = 0');
    if (mediaOnly) filters.add('media = 1');
    if (query.isNotEmpty) {
      filters.add('instr(name_fold, ?) > 0');
      values.add(query);
    }

    final keys = <String>[];
    final cursor = <Object?>[];
    if (!mediaOnly && !foldersOnly && !allFolders) {
      keys.add('folder_rank');
      if (after != null) cursor.add(after.folderRank);
    }
    final orderColumn = switch (order) {
      CloudEntryOrder.name => null,
      CloudEntryOrder.newest => '(-added_at)',
      CloudEntryOrder.oldest => 'added_at',
      CloudEntryOrder.size => '(-size)',
    };
    if (orderColumn != null) {
      keys.add(orderColumn);
      if (after != null) cursor.add(after.sortValue);
    }
    if (!mediaOnly || order == CloudEntryOrder.name) {
      keys.add('name_fold');
      if (after != null) cursor.add(after.name);
    }
    keys.add('id');
    if (after != null) {
      cursor.add(after.id);
      final parameters = List.filled(keys.length, '?').join(', ');
      filters.add('(${keys.join(', ')}) > ($parameters)');
      values.addAll(cursor);
    }
    final rows = database.select(
      '''
      ${ctes.isEmpty ? '' : 'WITH RECURSIVE ${ctes.join(', ')}'}
      SELECT * FROM cloud_entries
      ${filters.isEmpty ? '' : 'WHERE ${filters.join(' AND ')}'}
      ORDER BY ${keys.join(', ')} LIMIT ?
    ''',
      [...values, limit + 1],
    );
    final items = rows.take(limit).map(_decodeEntry).toList(growable: false);
    return (
      items: items,
      next: rows.length > limit
          ? CloudTree._pageKey(items.last, order, mediaOnly)
          : null,
    );
  }

  ({int files, int bytes}) _folderTotals(String id) {
    final totals = database
        .select(
          '''
      WITH RECURSIVE tree(id, folder_rank, size) AS (
        SELECT id, folder_rank, size FROM cloud_entries
          WHERE parent_id = ? AND trashed = 0
        UNION ALL
        SELECT children.id, children.folder_rank, children.size
        FROM tree
        JOIN cloud_entries children INDEXED BY cloud_entries_parent_id
          ON children.parent_id = tree.id
        WHERE tree.folder_rank = 0 AND children.trashed = 0
      )
      SELECT count(*) AS files, coalesce(sum(size), 0) AS bytes
      FROM tree WHERE folder_rank = 1
    ''',
          [id],
        )
        .single;
    return (files: totals['files'] as int, bytes: totals['bytes'] as int);
  }

  static CloudEntry _decodeEntry(Row row) {
    final manifest = row['manifest_id'] as int?;
    final directKind = row['direct_kind'] as String?;
    return CloudEntry(
      id: row['id'] as String,
      name: row['name'] as String,
      parentId: row['parent_id'] as String?,
      topicId: row['topic_id'] as int?,
      trashed: row['trashed'] == 1,
      directKind: directKind == null
          ? null
          : CloudDirectKind.values.byName(directKind),
      file: manifest == null
          ? null
          : (
              topicId: row['file_topic_id'] as int,
              manifestMessageId: manifest,
              thumbnailMessageId: row['thumbnail_id'] as int?,
              size: row['size'] as int,
              mimeType: row['mime'] as String,
              addedAt: DateTime.fromMillisecondsSinceEpoch(
                row['added_at'] as int,
                isUtc: true,
              ),
            ),
    );
  }

  static String _encodeProfile(CloudVaultProfile profile) => jsonEncode({
    'name': profile.name,
    'icon': profile.icon,
    'color': profile.color,
    'galleries': [
      for (final gallery in profile.galleries)
        {
          'id': gallery.id,
          'name': gallery.name,
          'icon': gallery.icon,
          'color': gallery.color,
          'folder': gallery.folderId,
        },
    ],
  });

  static CloudVaultProfile _decodeProfile(String encoded) {
    final data = jsonDecode(encoded) as Map<String, dynamic>;
    return CloudVaultProfile(
      name: data['name'] as String,
      icon: data['icon'] as int,
      color: data['color'] as int,
      galleries: [
        for (final gallery in data['galleries'] as List<dynamic>)
          (
            id: gallery['id'] as String,
            name: gallery['name'] as String,
            icon: gallery['icon'] as int,
            color: gallery['color'] as int,
            folderId: gallery['folder'] as String,
          ),
      ],
    );
  }

  static const _descendantsBody = '''
    descendants(id) AS (
      SELECT id FROM cloud_entries WHERE parent_id = ?
      UNION ALL
      SELECT child.id FROM cloud_entries child
      JOIN descendants ON child.parent_id = descendants.id
    )
  ''';
  static const _excludedBody = '''
    excluded(id) AS (
      SELECT id FROM cloud_entries WHERE trashed = 1
      UNION
      SELECT id FROM cloud_entries WHERE topic_id IN (
        SELECT topic_id FROM cloud_unavailable_topics
      )
      UNION
      SELECT child.id FROM cloud_entries child JOIN excluded
        ON child.parent_id = excluded.id
    )
  ''';
  static const _excluded = 'WITH RECURSIVE $_excludedBody';
  static const _trashDescendantsBody = '''
    trash_descendants(id) AS (
      SELECT child.id FROM cloud_entries child JOIN cloud_entries parent
        ON child.parent_id = parent.id AND parent.trashed = 1
      UNION
      SELECT child.id FROM cloud_entries child JOIN trash_descendants
        ON child.parent_id = trash_descendants.id
    )
  ''';
  static const _trashDescendants = 'WITH RECURSIVE $_trashDescendantsBody';
  static const _isTrashRoot = 'id NOT IN (SELECT id FROM trash_descendants)';

  static const _schema = '''
    CREATE TABLE IF NOT EXISTS cloud_entries (
      id TEXT PRIMARY KEY NOT NULL,
      name TEXT NOT NULL,
      name_fold TEXT NOT NULL,
      parent_id TEXT,
      topic_id INTEGER UNIQUE,
      trashed INTEGER NOT NULL CHECK(trashed IN (0, 1)),
      folder_rank INTEGER NOT NULL CHECK(folder_rank IN (0, 1)),
      file_topic_id INTEGER,
      manifest_id INTEGER,
      thumbnail_id INTEGER,
      size INTEGER NOT NULL,
      mime TEXT,
      added_at INTEGER NOT NULL,
      media INTEGER NOT NULL CHECK(media IN (0, 1)),
      direct_kind TEXT
    );
    CREATE INDEX IF NOT EXISTS cloud_entries_parent_id
      ON cloud_entries(parent_id, id);
    CREATE INDEX IF NOT EXISTS cloud_entries_name
      ON cloud_entries(parent_id, folder_rank, name_fold, id);
    CREATE INDEX IF NOT EXISTS cloud_entries_global_name
      ON cloud_entries(folder_rank, name_fold, id);
    CREATE INDEX IF NOT EXISTS cloud_entries_newest
      ON cloud_entries(parent_id, folder_rank, (-added_at), name_fold, id);
    CREATE INDEX IF NOT EXISTS cloud_entries_size
      ON cloud_entries(parent_id, folder_rank, (-size), name_fold, id);
    CREATE INDEX IF NOT EXISTS cloud_entries_media
      ON cloud_entries(parent_id, media, added_at, id);
    CREATE INDEX IF NOT EXISTS cloud_entries_media_newest
      ON cloud_entries(parent_id, media, (-added_at), id);
    CREATE INDEX IF NOT EXISTS cloud_entries_payload
      ON cloud_entries(file_topic_id, manifest_id, id);
    CREATE INDEX IF NOT EXISTS cloud_entries_direct_message
      ON cloud_entries(manifest_id, file_topic_id, id) WHERE direct_kind IS NOT NULL;
    CREATE INDEX IF NOT EXISTS cloud_entries_trash
      ON cloud_entries(trashed, id);
    CREATE TABLE IF NOT EXISTS cloud_revisions (
      id TEXT PRIMARY KEY NOT NULL,
      revision INTEGER NOT NULL
    );
    CREATE TABLE IF NOT EXISTS cloud_claimed_topics (
      topic_id INTEGER PRIMARY KEY
    );
    CREATE TABLE IF NOT EXISTS cloud_unavailable_topics (
      topic_id INTEGER PRIMARY KEY
    );
    CREATE TABLE IF NOT EXISTS cloud_operations (
      id TEXT PRIMARY KEY NOT NULL,
      message_id INTEGER NOT NULL,
      conflict INTEGER NOT NULL
    );
    CREATE TABLE IF NOT EXISTS cloud_state (
      slot INTEGER PRIMARY KEY CHECK(slot = 1),
      last_message_id INTEGER NOT NULL DEFAULT 0,
      profile TEXT,
      profile_revision INTEGER,
      authenticated_profile TEXT
    );
    INSERT OR IGNORE INTO cloud_state(slot) VALUES(1);
    CREATE TABLE IF NOT EXISTS cloud_messages (
      message_id INTEGER PRIMARY KEY,
      operation_id TEXT NOT NULL,
      ciphertext_digest BLOB CHECK(ciphertext_digest IS NULL OR length(ciphertext_digest) = 32),
      topic_id INTEGER NOT NULL DEFAULT 0 CHECK(topic_id >= 0)
    );
    CREATE TABLE IF NOT EXISTS cloud_dependencies (
      message_id INTEGER PRIMARY KEY
    );
    CREATE TABLE IF NOT EXISTS cloud_direct_cursors (
      topic INTEGER PRIMARY KEY,
      last_message INTEGER NOT NULL
    );
    CREATE TABLE IF NOT EXISTS cloud_retired_payloads (
      payload_key TEXT PRIMARY KEY NOT NULL,
      topic_id INTEGER NOT NULL,
      manifest_id INTEGER NOT NULL,
      direct INTEGER NOT NULL CHECK(direct IN (0, 1)),
      message_id INTEGER NOT NULL
    );
    CREATE TABLE IF NOT EXISTS cloud_transfer_journal (
      message_id INTEGER PRIMARY KEY,
      topic_id INTEGER NOT NULL,
      name TEXT NOT NULL,
      size INTEGER NOT NULL,
      sent_at INTEGER NOT NULL,
      bytes BLOB NOT NULL
    );
  ''';
}

final class _CatalogEntries with MapMixin<String, CloudEntry> {
  _CatalogEntries(this._catalog);

  final CloudCatalog _catalog;

  @override
  CloudEntry? operator [](Object? key) =>
      key is String ? _catalog._entry(key) : null;

  @override
  Iterable<CloudEntry> get values => _catalog._byId([], []);

  @override
  Iterable<String> get keys => values.map((entry) => entry.id);

  @override
  int get length =>
      _catalog.database
              .select('SELECT count(*) AS length FROM cloud_entries')
              .single['length']
          as int;

  @override
  bool get isEmpty =>
      _catalog.database.select('SELECT 1 FROM cloud_entries LIMIT 1').isEmpty;

  @override
  bool containsKey(Object? key) => this[key] != null;

  @override
  void operator []=(String key, CloudEntry value) =>
      throw UnsupportedError('Read-only');

  @override
  void clear() => throw UnsupportedError('Read-only');

  @override
  CloudEntry? remove(Object? key) => throw UnsupportedError('Read-only');
}
