import 'dart:convert';

import 'package:sqlite3/sqlite3.dart';
import 'package:tvl_core/tvl_core.dart';

import 'cloud_metadata.dart';
import 'cloud_tree.dart';

enum CloudOfflineKind {
  copy,
  move,
  trash,
  restore,
  rename,
  createFolder,
  upload,
  encryptDirect,
  encryptDirectAndRemove,
}

enum CloudOfflineState { pending, running, conflict }

/// A durable intent and the exact catalog revisions the user acted on.
final class CloudOfflineAction {
  CloudOfflineAction({
    required this.id,
    required this.kind,
    required Iterable<String> entries,
    required Map<String, int?> revisions,
    this.destinationId,
    this.name,
    this.preparedId,
    this.preparedSize,
    this.fragmentBytes,
    this.state = CloudOfflineState.pending,
  }) : entries = List.unmodifiable(entries),
       revisions = Map.unmodifiable(revisions) {
    if (!CloudMetadataCodec.isId(id) ||
        this.entries.length > 4096 ||
        this.entries.toSet().length != this.entries.length ||
        this.revisions.length > 8192 ||
        this.entries.any((id) => !this.revisions.containsKey(id)) ||
        this.revisions.entries.any(
          (entry) =>
              !CloudMetadataCodec.isId(entry.key) ||
              (entry.value != null && entry.value! <= 0),
        ) ||
        (destinationId != null && !this.revisions.containsKey(destinationId)) ||
        (name != null && !CloudEntry.validName(name!))) {
      throw const FormatException('Invalid offline action');
    }

    final valid = switch (kind) {
      CloudOfflineKind.copy || CloudOfflineKind.move =>
        this.entries.isNotEmpty && (name == null || this.entries.length == 1),
      CloudOfflineKind.trash || CloudOfflineKind.restore =>
        this.entries.isNotEmpty && destinationId == null && name == null,
      CloudOfflineKind.rename =>
        this.entries.length == 1 && destinationId == null && name != null,
      CloudOfflineKind.encryptDirect ||
      CloudOfflineKind.encryptDirectAndRemove =>
        this.entries.length == 1 && destinationId == null && name == null,
      CloudOfflineKind.createFolder => this.entries.isEmpty && name != null,
      CloudOfflineKind.upload =>
        this.entries.isEmpty &&
            destinationId != null &&
            name != null &&
            preparedId != null &&
            CloudMetadataCodec.isId(preparedId!) &&
            preparedSize != null &&
            preparedSize! >= 0 &&
            fragmentBytes != null &&
            fragmentBytes! > 0,
    };
    if (!valid ||
        kind != CloudOfflineKind.upload &&
            (preparedId != null ||
                preparedSize != null ||
                fragmentBytes != null)) {
      throw const FormatException('Invalid offline action fields');
    }
  }

  final String id;
  final CloudOfflineKind kind;
  final List<String> entries;
  final Map<String, int?> revisions;
  final String? destinationId;
  final String? name;
  final String? preparedId;
  final int? preparedSize;
  final int? fragmentBytes;
  final CloudOfflineState state;

  bool matches(CloudTree tree) => revisions.entries.every(
    (item) => tree.revisionOf(item.key) == item.value,
  );

  String _encode() => jsonEncode({
    'entries': entries,
    'revisions': {
      for (final key in revisions.keys.toList()..sort()) key: revisions[key],
    },
    'destination': destinationId,
    'name': name,
    'prepared': preparedId,
    'size': preparedSize,
    'fragment': fragmentBytes,
  });

  factory CloudOfflineAction._read(Row row) {
    final fields = jsonDecode(row['action'] as String) as Map<String, dynamic>;
    return CloudOfflineAction(
      id: row['id'] as String,
      kind: CloudOfflineKind.values.byName(row['kind'] as String),
      entries: (fields['entries'] as List).cast<String>(),
      revisions: (fields['revisions'] as Map).cast<String, int?>(),
      destinationId: fields['destination'] as String?,
      name: fields['name'] as String?,
      preparedId: fields['prepared'] as String?,
      preparedSize: fields['size'] as int?,
      fragmentBytes: fields['fragment'] as int?,
      state: CloudOfflineState.values.byName(row['state'] as String),
    );
  }
}

/// Device-local work stored in the vault's SQLCipher catalog. A running item
/// survives interruption and must be replayed using its original operation ID.
final class CloudOfflineQueue {
  CloudOfflineQueue(this._catalog) {
    _database.execute('''
      CREATE TABLE IF NOT EXISTS cloud_offline_queue (
        sequence INTEGER PRIMARY KEY,
        id TEXT NOT NULL UNIQUE,
        kind TEXT NOT NULL,
        state TEXT NOT NULL CHECK(state IN ('pending', 'running', 'conflict')),
        action TEXT NOT NULL
      );
      CREATE INDEX IF NOT EXISTS cloud_offline_queue_state
        ON cloud_offline_queue(state, sequence);
    ''');
  }

  final CloudCatalog _catalog;
  Database get _database => _catalog.database;

  void enqueue(CloudOfflineAction action) =>
      _catalog.transaction(() => _insert(action, CloudOfflineState.pending));

  CloudOfflineAction? find(String id) {
    final rows = _database.select(
      'SELECT id,kind,state,action FROM cloud_offline_queue WHERE id=?',
      [id],
    );
    return rows.isEmpty ? null : CloudOfflineAction._read(rows.single);
  }

  List<CloudOfflineAction> pending({int limit = 64}) {
    RangeError.checkValueInInterval(limit, 1, 1024, 'limit');
    return _database
        .select(
          '''
      SELECT id,kind,state,action FROM cloud_offline_queue
      WHERE state IN ('pending', 'running') ORDER BY sequence LIMIT ?
    ''',
          [limit],
        )
        .map(CloudOfflineAction._read)
        .toList(growable: false);
  }

  List<CloudOfflineAction> conflicts({int limit = 64}) {
    RangeError.checkValueInInterval(limit, 1, 1024, 'limit');
    return _database
        .select(
          '''
      SELECT id,kind,state,action FROM cloud_offline_queue
      WHERE state='conflict' ORDER BY sequence LIMIT ?
    ''',
          [limit],
        )
        .map(CloudOfflineAction._read)
        .toList(growable: false);
  }

  int get pendingCount =>
      _database.select('''
    SELECT count(*) AS total FROM cloud_offline_queue WHERE state!='conflict'
  ''').single['total']
          as int;

  int get conflictCount =>
      _database.select('''
    SELECT count(*) AS total FROM cloud_offline_queue WHERE state='conflict'
  ''').single['total']
          as int;

  void markRunning(String id) => _database.execute(
    '''
    UPDATE cloud_offline_queue SET state='running'
    WHERE id=? AND state='pending'
  ''',
    [id],
  );

  void markConflict(String id) => _database.execute(
    '''
    UPDATE cloud_offline_queue SET state='conflict' WHERE id=?
  ''',
    [id],
  );

  /// Accept a new baseline after explicit user resolution. A send previously
  /// rejected by authenticated remote history needs a fresh operation ID.
  CloudOfflineAction retry(
    String id, {
    required Map<String, int?> revisions,
    String? replacementId,
  }) => _catalog.transaction(() {
    final previous = find(id);
    if (previous == null || previous.state != CloudOfflineState.conflict) {
      throw _conflict;
    }
    final action = CloudOfflineAction(
      id: replacementId ?? id,
      kind: previous.kind,
      entries: previous.entries,
      revisions: revisions,
      destinationId: previous.destinationId,
      name: previous.name,
      preparedId: previous.preparedId,
      preparedSize: previous.preparedSize,
      fragmentBytes: previous.fragmentBytes,
    );
    _database.execute(
      '''
      UPDATE cloud_offline_queue SET id=?, action=?, state='pending' WHERE id=?
    ''',
      [action.id, action._encode(), id],
    );
    return action;
  });

  void remove(String id) =>
      _database.execute('DELETE FROM cloud_offline_queue WHERE id=?', [id]);

  /// Carry local work into a replacement catalog. Keep the original until
  /// the vault record durably selects the replacement.
  void copyTo(CloudOfflineQueue other) {
    if (identical(_database, other._database)) return;
    other._catalog.transaction(() {
      var after = 0;
      while (true) {
        final rows = _database.select(
          '''
          SELECT sequence,id,kind,state,action FROM cloud_offline_queue
          WHERE sequence>? ORDER BY sequence LIMIT 64
        ''',
          [after],
        );
        if (rows.isEmpty) return;
        for (final row in rows) {
          final action = CloudOfflineAction._read(row);
          other._insert(action, action.state);
          after = row['sequence'] as int;
        }
      }
    });
  }

  void _insert(CloudOfflineAction action, CloudOfflineState state) {
    final existing = _database.select(
      'SELECT kind,action FROM cloud_offline_queue WHERE id=?',
      [action.id],
    );
    final encoded = action._encode();
    if (existing.isNotEmpty) {
      if (existing.single['kind'] != action.kind.name ||
          existing.single['action'] != encoded) {
        throw _conflict;
      }
      return;
    }
    _database.execute(
      'INSERT INTO cloud_offline_queue(id,kind,state,action) VALUES(?,?,?,?)',
      [action.id, action.kind.name, state.name, encoded],
    );
  }

  static const _conflict = TvlException(
    TvlErrorCode.conflict,
    'Offline action changed',
  );
}
