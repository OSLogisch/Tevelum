import 'dart:collection';
import 'dart:convert';
import 'dart:typed_data';

import 'package:sodium/sodium.dart';
import 'package:tvl_core/tvl_core.dart';

import 'backup_service.dart';
import 'storage_transport.dart';

const forumRootTopicId = 1;
const folderRecordExtension = '.tvlo';
const folderRecordMaxBytes = 4096;
const forumSnapshotTopicName = '_tevelum_metadaten';
const forumPendingTopicPrefix = '_tevelum_pending_';
final _objectId = RegExp(r'^[0-9a-f]{32}$');
final folderRecordName = RegExp(r'^[0-9a-f]{32}\.tvlo$');

enum ForumFolderAction {
  folder,
  appearance,
  file,
  fileName,
  system,
  layout,
  trashTopic,
  trashFolder,
  trashFile,
  transfer,
}

enum ForumTransferKind { file, folder, topic }

typedef ForumTransferTarget = ({int topic, String? parent});

/// A single authenticated change. Telegram message order resolves concurrent
/// edits to the same object, while edits to distinct objects are independent.
final class ForumFolderRecord {
  const ForumFolderRecord.folder(
    this.topic,
    String id,
    this.parent,
    String name,
    this.icon,
    this.color,
  ) : action = ForumFolderAction.folder,
      id = id,
      name = name;
  const ForumFolderRecord.appearance(this.topic, this.icon, this.color)
    : action = ForumFolderAction.appearance,
      id = null,
      parent = null,
      name = null;
  const ForumFolderRecord.file(this.topic, String id, this.parent)
    : action = ForumFolderAction.file,
      id = id,
      icon = 0,
      color = 0,
      name = null;
  ForumFolderRecord.fileName(
    this.topic,
    String id,
    String label,
    String revision,
  ) : action = ForumFolderAction.fileName,
      id = id,
      parent = null,
      icon = 0,
      color = 0,
      name = jsonEncode([label, revision]);

  ({String label, String revision}) get fileName {
    final fields = jsonDecode(name!) as List;
    return (label: fields[0] as String, revision: fields[1] as String);
  }

  const ForumFolderRecord.system(this.topic)
    : action = ForumFolderAction.system,
      id = null,
      parent = null,
      name = null,
      icon = 0,
      color = 0;

  const ForumFolderRecord.layout(bool compact)
    : action = ForumFolderAction.layout,
      topic = forumRootTopicId,
      id = null,
      parent = null,
      name = null,
      icon = compact ? 1 : 0,
      color = 0;

  ForumFolderRecord.trash(
    this.action,
    this.topic,
    this.id,
    this.parent,
    DateTime? deletedAt, {
    int purgePhase = 0,
  }) : name = deletedAt?.toUtc().toIso8601String(),
       icon = purgePhase,
       color = 0;

  ForumFolderRecord.transfer(
    this.topic,
    String operationId,
    this.parent,
    ForumTransferKind kind,
    ForumTransferTarget target,
    bool copy, {
    bool completed = false,
  }) : action = ForumFolderAction.transfer,
       id = operationId,
       name = jsonEncode([kind.name, target.topic, target.parent, copy]),
       icon = completed ? 1 : 0,
       color = 0;

  ({ForumTransferKind kind, ForumTransferTarget target, bool copy})
  get transfer {
    final data = jsonDecode(name!) as List;
    return (
      kind: ForumTransferKind.values.byName(data[0] as String),
      target: (topic: data[1] as int, parent: data[2] as String?),
      copy: data[3] as bool,
    );
  }

  bool get isTrash => switch (action) {
    ForumFolderAction.trashTopic ||
    ForumFolderAction.trashFolder ||
    ForumFolderAction.trashFile => true,
    _ => false,
  };

  int get purgePhase => isTrash ? icon : 0;

  DateTime? get deletedAt => switch (action) {
    ForumFolderAction.trashTopic ||
    ForumFolderAction.trashFolder ||
    ForumFolderAction.trashFile => name == null ? null : DateTime.parse(name!),
    _ => null,
  };

  final ForumFolderAction action;
  final int topic;
  final String? id;
  final String? parent;
  final String? name;
  final int icon;
  final int color;

  static bool validName(String name) =>
      name.isNotEmpty && name.trim() == name && name.runes.length <= 128;

  static bool _validId(Object? id) =>
      id is String && _objectId.stringMatch(id) == id;

  static bool _validStyle(Object? icon, Object? color) =>
      icon is int &&
      icon >= 0 &&
      icon <= 3 &&
      color is int &&
      color >= 0 &&
      color <= 4;

  List<Object?> _json(int chat) => [
    'tevelum-forum-folders-v1',
    chat,
    action.name,
    topic,
    id,
    parent,
    name,
    icon,
    color,
  ];

  static ForumFolderRecord _parse(
    Object? json,
    int chat, {
    bool local = false,
  }) {
    if (json
        case [
          'tevelum-forum-folders-v1',
          int group,
          String action,
          int topic,
          final id,
          final parent,
          final name,
          final icon,
          final color,
        ]
        when group == chat &&
            (topic > 0 || local && topic < 0) &&
            topic.abs() <= 0x7fffffff) {
      switch (action) {
        case 'transfer':
          if (_validId(id) &&
              name is String &&
              (icon == 0 || icon == 1) &&
              color == 0) {
            if (jsonDecode(name)
                case [String kind, int target, final destination, bool copy]
                when (target > 0 || local && target < 0) &&
                    target.abs() <= 0x7fffffff &&
                    (destination == null || _validId(destination))) {
              final type = ForumTransferKind.values
                  .where((value) => value.name == kind)
                  .firstOrNull;
              if (type != null &&
                  (type == ForumTransferKind.topic
                      ? topic != forumRootTopicId && parent == null
                      : _validId(parent))) {
                return ForumFolderRecord.transfer(
                  topic,
                  id as String,
                  parent as String?,
                  type,
                  (topic: target, parent: destination as String?),
                  copy,
                  completed: icon == 1,
                );
              }
            }
          }
        case 'trashTopic':
        case 'trashFolder':
        case 'trashFile':
          final kind = ForumFolderAction.values.byName(action);
          final time = name is String ? DateTime.tryParse(name) : null;
          if (icon is int &&
              icon >= 0 &&
              icon <= 2 &&
              (icon == 1
                  ? time != null
                  : icon == 2
                  ? name == null
                  : true) &&
              color == 0 &&
              (parent == null || _validId(parent)) &&
              (name == null ||
                  time?.toIso8601String() == name && time!.isUtc) &&
              (kind == ForumFolderAction.trashTopic
                  ? topic != forumRootTopicId && id == null && parent == null
                  : _validId(id) &&
                        (parent != id ||
                            kind == ForumFolderAction.trashFile))) {
            return ForumFolderRecord.trash(
              kind,
              topic,
              id as String?,
              parent as String?,
              time,
              purgePhase: icon,
            );
          }
        case 'folder':
          if (_validId(id) &&
              (parent == null || _validId(parent)) &&
              parent != id &&
              name is String &&
              validName(name) &&
              _validStyle(icon, color)) {
            return ForumFolderRecord.folder(
              topic,
              id as String,
              parent as String?,
              name,
              icon as int,
              color as int,
            );
          }
        case 'file':
          if (_validId(id) && (parent == null || _validId(parent))) {
            return ForumFolderRecord.file(
              topic,
              id as String,
              parent as String?,
            );
          }
        case 'fileName':
          if (_validId(id) &&
              parent == null &&
              icon == 0 &&
              color == 0 &&
              name is String) {
            if (jsonDecode(name) case [
              String label,
              String revision,
            ] when revision.isNotEmpty && revision.length <= 256) {
              try {
                TvlManifest.checkName(label);
                return ForumFolderRecord.fileName(
                  topic,
                  id as String,
                  label,
                  revision,
                );
              } on TvlException {
                throw const FormatException('Invalid file name');
              }
            }
          }
        case 'appearance':
          if (_validStyle(icon, color)) {
            return ForumFolderRecord.appearance(
              topic,
              icon as int,
              color as int,
            );
          }
        case 'layout':
          if (topic == forumRootTopicId && (icon == 0 || icon == 1)) {
            return ForumFolderRecord.layout(icon == 1);
          }
        case 'system':
          if (topic != forumRootTopicId) return ForumFolderRecord.system(topic);
      }
    }
    throw const FormatException('Invalid folder metadata');
  }

  ForumFolderRecord remapTopic(int previous, int next) {
    if (action == ForumFolderAction.transfer &&
        transfer.target.topic == previous) {
      final data = transfer;
      return ForumFolderRecord.transfer(
        topic == previous ? next : topic,
        id!,
        parent,
        data.kind,
        (topic: next, parent: data.target.parent),
        data.copy,
        completed: icon == 1,
      );
    }
    if (topic != previous) return this;
    final row = _json(0)..[3] = next;
    return _parse(row, 0, local: true);
  }

  bool usesTopic(int target) =>
      topic == target ||
      action == ForumFolderAction.transfer && transfer.target.topic == target;

  bool get provisional =>
      topic < 0 ||
      action == ForumFolderAction.transfer && transfer.target.topic < 0;

  static Future<({String name, Uint8List bytes})> seal(
    ForumFolderRecord record, {
    required int chat,
    required TvlCodec codec,
    required Sodium sodium,
    required SecureKey key,
  }) async {
    final json = record._json(chat);
    _parse(json, chat);
    return _sealRecord(json, sodium.randombytes.buf(16), codec, key);
  }

  static Future<({String name, Uint8List bytes})> _sealRecord(
    List<Object?> json,
    Uint8List id,
    TvlCodec codec,
    SecureKey key,
  ) async {
    final clear = Uint8List.fromList(utf8.encode(jsonEncode(json)));
    final bytes = BytesBuilder(copy: false);
    try {
      await for (final chunk in codec.encode(
        Stream.value(clear),
        masterKey: key,
        kind: TvlKind.backup,
        objectId: id,
      )) {
        bytes.add(chunk);
      }
      return (
        name: '${_hex(id)}$folderRecordExtension',
        bytes: bytes.takeBytes(),
      );
    } finally {
      clear.fillRange(0, clear.length, 0);
    }
  }

  static Future<ForumFolderRecord> open(
    String name,
    Uint8List bytes, {
    required int chat,
    required TvlCodec codec,
    required SecureKey key,
  }) async => _parse(await _openRecord(name, bytes, codec, key), chat);

  static Future<Object?> _openRecord(
    String name,
    Uint8List bytes,
    TvlCodec codec,
    SecureKey key,
  ) async {
    if (folderRecordName.stringMatch(name) != name ||
        bytes.length > folderRecordMaxBytes) {
      throw const FormatException('Invalid folder metadata envelope');
    }
    final chunks = BytesBuilder();
    try {
      await for (final chunk in codec.decode(
        Stream.value(bytes),
        masterKey: key,
        expectedKind: TvlKind.backup,
        plaintextLimit: folderRecordMaxBytes,
        onAuthenticatedHeader: (header) {
          if ('${_hex(header.objectId)}$folderRecordExtension' != name) {
            throw const FormatException('Invalid folder metadata identity');
          }
        },
      )) {
        chunks.add(chunk);
      }
      final clear = chunks.takeBytes();
      try {
        return jsonDecode(utf8.decode(clear));
      } finally {
        clear.fillRange(0, clear.length, 0);
      }
    } finally {
      final partial = chunks.takeBytes();
      partial.fillRange(0, partial.length, 0);
    }
  }

  static Future<({String name, Uint8List bytes})> sealSnapshot(
    String state, {
    required int chat,
    required TvlCodec codec,
    required Sodium sodium,
    required SecureKey key,
  }) async {
    final id = sodium.randombytes.buf(16);
    final clear = utf8.encode(
      jsonEncode(['tevelum-forum-snapshot-v1', chat, state]),
    );
    final bytes = BytesBuilder(copy: false);
    try {
      await for (final chunk in codec.encode(
        Stream.value(clear),
        masterKey: key,
        kind: TvlKind.backup,
        objectId: id,
      )) {
        bytes.add(chunk);
      }
      return (name: '${_hex(id)}.tvlb', bytes: bytes.takeBytes());
    } finally {
      clear.fillRange(0, clear.length, 0);
    }
  }

  static Future<String> openSnapshot(
    String name,
    Uint8List encrypted, {
    required int chat,
    required TvlCodec codec,
    required SecureKey key,
  }) async {
    final bytes = BytesBuilder();
    try {
      await for (final chunk in codec.decode(
        Stream.value(encrypted),
        masterKey: key,
        expectedKind: TvlKind.backup,
        plaintextLimit: TvlHeader.maxMetadataBytes,
        onAuthenticatedHeader: (header) {
          if ('${_hex(header.objectId)}.tvlb' != name) {
            throw const FormatException('Invalid snapshot identity');
          }
        },
      )) {
        bytes.add(chunk);
      }
      final clear = bytes.takeBytes();
      try {
        if (jsonDecode(utf8.decode(clear)) case [
          'tevelum-forum-snapshot-v1',
          int group,
          String state,
        ] when group == chat) {
          return state;
        }
        throw const FormatException('Invalid snapshot scope');
      } finally {
        clear.fillRange(0, clear.length, 0);
      }
    } finally {
      final partial = bytes.takeBytes();
      partial.fillRange(0, partial.length, 0);
    }
  }

  static String _hex(Uint8List bytes) =>
      bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
}

typedef ForumFolderStyle = ({int icon, int color});

/// A versioned, authenticated batch of metadata patches. The base values
/// identify changed fields and guard edits that race a deletion or restore.
final class ForumChangeBatch {
  ForumChangeBatch(this.id, this.after, Iterable<ForumChange> changes)
    : changes = List.unmodifiable(changes);

  final String id;
  final String? after;
  final List<ForumChange> changes;

  static const maxChanges = 5;
  static const prefix = '46434232';
  static const domain = 'tevelum-forum-changes-v2';
  static final _batchId = RegExp(r'^46434232[0-9a-f]{24}$');

  List<Object?> encode(int chat) => [
    domain,
    chat,
    id,
    after,
    [
      for (final change in changes)
        [change.before?._json(chat), change.record._json(chat)],
    ],
  ];

  static ForumChangeBatch parse(Object? value, int chat, {bool local = false}) {
    if (value case [domain, int group, String id, final after, List rows]
        when group == chat &&
            _batchId.stringMatch(id) == id &&
            (after == null ||
                after is String &&
                    _batchId.stringMatch(after) == after &&
                    after != id) &&
            rows.isNotEmpty &&
            rows.length <= maxChanges) {
      final changes = <ForumChange>[];
      final keys = <(ForumFolderAction, int, String?)>{};
      for (final row in rows) {
        if (row is! List || row.length != 2) {
          throw const FormatException('Invalid change row');
        }
        final before = row[0] == null
            ? null
            : ForumFolderRecord._parse(row[0], chat, local: local);
        final record = ForumFolderRecord._parse(row[1], chat, local: local);
        final key = (record.action, record.topic, record.id);
        if ((before != null &&
                key != (before.action, before.topic, before.id)) ||
            !keys.add(key) ||
            record.purgePhase != 0 ||
            (record.action == ForumFolderAction.transfer && record.icon != 0) ||
            record.action == ForumFolderAction.system) {
          throw const FormatException('Invalid change target');
        }
        changes.add((before: before, record: record));
      }
      return ForumChangeBatch(id, after as String?, changes);
    }
    throw const FormatException('Invalid change batch');
  }

  Future<({String name, Uint8List bytes})> seal(
    int chat,
    TvlCodec codec,
    SecureKey key,
  ) async {
    final value = encode(chat);
    parse(value, chat);
    final object = Uint8List.fromList([
      for (var i = 0; i < id.length; i += 2)
        int.parse(id.substring(i, i + 2), radix: 16),
    ]);
    final sealed = await ForumFolderRecord._sealRecord(
      value,
      object,
      codec,
      key,
    );
    if (sealed.bytes.length > folderRecordMaxBytes) {
      throw const FormatException('Change batch exceeds envelope limit');
    }
    return sealed;
  }

  static Future<Object> open(
    String name,
    Uint8List bytes,
    int chat,
    TvlCodec codec,
    SecureKey key,
  ) async {
    final value = await ForumFolderRecord._openRecord(name, bytes, codec, key);
    if (value is List && value.firstOrNull == domain) {
      final batch = parse(value, chat);
      if (name != '${batch.id}.tvlo') {
        throw const FormatException('Invalid change batch identity');
      }
      return batch;
    }
    return ForumFolderRecord._parse(value, chat);
  }
}

typedef ForumChange = ({ForumFolderRecord? before, ForumFolderRecord record});

final class ForumFolders {
  ForumFolders(this._storage, this.scope);

  StorageTransport? _storage;

  void updateTransport(StorageTransport? storage) => _storage = storage;
  StorageTransport get storage =>
      _storage ??
      (throw const StorageTransportException(
        StorageTransportProblem.unavailable,
      ));
  final StorageScope scope;
  Map<int, StorageTopic> _topics = {};
  final _systems = <int>{};
  final _registeredSystems = <int>{};
  final _records =
      <(ForumFolderAction, int, String?), (int, ForumFolderRecord)>{};
  int _lastScanned = 0;
  final _deleted = <int>{};
  final _batches = <String, (int, bool)>{};

  bool? batchAccepted(String id) => _batches[id]?.$2;

  ForumFolderRecord? current(ForumFolderRecord record) =>
      _records[(record.action, record.topic, record.id)]?.$2;

  ForumFolders preview() => ForumFolders(null, scope)
    .._topics = {..._topics}
    .._systems.addAll(_systems)
    .._registeredSystems.addAll(_registeredSystems)
    .._records.addAll(_records)
    .._deleted.addAll(_deleted)
    .._batches.addAll(_batches)
    .._lastScanned = _lastScanned;

  void previewTopic(int id, String name) {
    final old = _topics[id];
    _topics[id] = StorageTopic(
      ref: (scope: scope, topicId: id),
      name: name,
      isGeneral: false,
      isClosed: old?.isClosed ?? false,
      isHidden: old?.isHidden ?? false,
      isOwned: old?.isOwned ?? true,
    );
  }

  bool applyBatch(int message, ForumChangeBatch batch) {
    if (_batches[batch.id] case final old?) return old.$2;
    final previous =
        <(ForumFolderAction, int, String?), (int, ForumFolderRecord)?>{};
    var accepted = batch.after == null || batchAccepted(batch.after!) == true;
    for (final change in batch.changes) {
      if (!accepted) break;
      final record = _mergeChange(change);
      if (record == null) {
        accepted = false;
        break;
      }
      final key = (record.action, record.topic, record.id);
      previous[key] = _records[key];
      apply(message, record);
    }
    if (!accepted) {
      for (final entry in previous.entries) {
        if (entry.value case final old?) {
          _records[entry.key] = old;
        } else {
          _records.remove(entry.key);
        }
      }
    }
    _batches[batch.id] = (message, accepted);
    return accepted;
  }

  ForumFolderRecord? _mergeChange(ForumChange change) {
    final (:before, :record) = change;
    if (topic(record.topic) == null || isSystemTopic(record.topic)) return null;
    final now = current(record);
    if (record.isTrash) {
      if ((now?.purgePhase ?? 0) != 0 ||
          now?.name != before?.name ||
          (record.name == null &&
              record.action != ForumFolderAction.trashTopic &&
              isFolderHidden(record.topic, record.parent))) {
        return null;
      }
      return record;
    }
    if (record.action == ForumFolderAction.transfer) {
      final (:kind, :target, :copy) = record.transfer;
      final destination = topic(target.topic);
      if (destination == null ||
          destination.isClosed ||
          destination.isHidden ||
          isSystemTopic(target.topic) ||
          isFolderHidden(
            target.topic,
            target.parent,
            excluding:
                record.topic == target.topic && kind == ForumTransferKind.folder
                ? record.parent
                : null,
          ) ||
          isTopicTrashed(record.topic) ||
          kind == ForumTransferKind.file &&
              isFileHidden(record.topic, record.parent!) ||
          kind == ForumTransferKind.folder &&
              isFolderHidden(record.topic, record.parent) ||
          kind == ForumTransferKind.topic && record.topic == target.topic ||
          pendingTransfers.any(
            (operation) =>
                operation.id != record.id &&
                operation.topic == record.topic &&
                operation.parent == record.parent &&
                operation.transfer.kind == kind,
          )) {
        return null;
      }
      return record;
    }
    if (record.action == ForumFolderAction.fileName) {
      return isFileHidden(record.topic, record.id!) ? null : record;
    }
    if (record.action == ForumFolderAction.file) {
      return isFileTrashed(record.topic, record.id!) ||
              isFolderHidden(record.topic, record.parent)
          ? null
          : record;
    }
    if (record.action == ForumFolderAction.appearance) {
      if (isTopicTrashed(record.topic)) return null;
      return ForumFolderRecord.appearance(
        record.topic,
        (before?.icon ?? 0) == record.icon ? now?.icon ?? 0 : record.icon,
        (before?.color ?? 0) == record.color ? now?.color ?? 0 : record.color,
      );
    }
    if (record.action != ForumFolderAction.folder) return record;
    if (_trashed(ForumFolderAction.trashFolder, record.topic, record.id) ||
        (before == null) != (now == null)) {
      return null;
    }
    final merged = now == null || before == null
        ? record
        : ForumFolderRecord.folder(
            record.topic,
            record.id!,
            before.parent == record.parent ? now.parent : record.parent,
            before.name == record.name ? now.name! : record.name!,
            before.icon == record.icon ? now.icon : record.icon,
            before.color == record.color ? now.color : record.color,
          );
    if (isFolderHidden(merged.topic, merged.parent, excluding: merged.id) ||
        children(merged.topic, merged.parent).any(
          (other) =>
              other.id != merged.id &&
              other.name!.toLowerCase() == merged.name!.toLowerCase(),
        )) {
      return null;
    }
    return merged;
  }

  StorageTopic? get root => _topics[forumRootTopicId];

  Iterable<int> get topicIds => _topics.keys;
  Iterable<StorageTopic> get snapshotTopics => _topics.values.where(
    (topic) => topic.name == forumSnapshotTopicName && !topic.isGeneral,
  );
  int get lastScanned => _lastScanned;

  Iterable<StorageTopic> get mainFolders => _topics.values.where(
    (topic) =>
        !topic.isGeneral &&
        !isSystemTopic(topic.ref.topicId) &&
        !isTopicTrashed(topic.ref.topicId),
  );

  void hideSystemTopic(int id) {
    if (id != forumRootTopicId) _systems.add(id);
  }

  bool isSystemTopic(int id) =>
      _systems.contains(id) ||
      _topics[id]?.name == forumSnapshotTopicName ||
      _topics[id]?.name.startsWith(forumPendingTopicPrefix) == true;
  bool isRegisteredSystemTopic(int id) => _registeredSystems.contains(id);

  Future<void> refresh({Iterable<int> known = const []}) async {
    final nextTopics = <int, StorageTopic>{};
    final cursors = <StorageTopicCursor>{};
    StorageTopicCursor? cursor;
    do {
      final page = await storage.listTopics(scope, cursor: cursor);
      for (final topic in page.items) {
        if (topic.ref.scope != scope ||
            topic.ref.topicId <= 0 ||
            topic.isGeneral != (topic.ref.topicId == forumRootTopicId)) {
          throw const StorageTransportException(
            StorageTransportProblem.malformedResponse,
          );
        }
        if (!_deleted.contains(topic.ref.topicId)) {
          nextTopics[topic.ref.topicId] = topic;
        }
      }
      cursor = page.next;
      if (cursor != null && !cursors.add(cursor)) {
        throw const StorageTransportException(
          StorageTransportProblem.malformedResponse,
        );
      }
    } while (cursor != null);
    final missing = {..._topics.keys, ...known}
      ..remove(forumRootTopicId)
      ..remove(0)
      ..removeAll(_deleted)
      ..removeAll(nextTopics.keys);
    final removed = <int>{};
    final lookup = storage;
    for (final id in missing) {
      if (lookup is StorageTopicLookup) {
        final ref = (scope: scope, topicId: id);
        try {
          final topic = await (lookup as StorageTopicLookup).inspectTopic(ref);
          if (topic.ref != ref || topic.isGeneral) {
            throw const StorageTransportException(
              StorageTransportProblem.malformedResponse,
            );
          }
          nextTopics[id] = topic;
          continue;
        } on StorageTransportException catch (error) {
          if (error.problem != StorageTransportProblem.notFound) rethrow;
        }
        removed.add(id);
      } else if (_topics[id] case final previous?) {
        nextTopics[id] = previous;
      }
    }
    _topics = nextTopics;
    _deleted.addAll(removed);
    _records.removeWhere((key, _) => removed.contains(key.$2));
  }

  Future<StorageTopic> create(String name) async {
    if (!ForumFolderRecord.validName(name)) throw ArgumentError.value(name);
    final created = await storage.createTopic(scope, name);
    if (created.ref.scope != scope ||
        created.ref.topicId <= forumRootTopicId ||
        created.isGeneral ||
        _topics.containsKey(created.ref.topicId)) {
      throw const StorageTransportException(
        StorageTransportProblem.outcomeUnknown,
      );
    }
    _topics[created.ref.topicId] = created;
    return created;
  }

  Future<void> rename(
    StorageTopic topic,
    String name, {
    bool finishCreation = false,
  }) async {
    if (!ForumFolderRecord.validName(name)) throw ArgumentError.value(name);
    final id = topic.ref.topicId;
    final active = _topics[id];
    if (active == null ||
        active.ref != topic.ref ||
        id == forumRootTopicId ||
        (isSystemTopic(id) &&
            !(finishCreation &&
                active.name.startsWith(forumPendingTopicPrefix)))) {
      throw const StorageTransportException(StorageTransportProblem.outOfScope);
    }
    await storage.renameTopic(active.ref, name);
    _topics[id] = StorageTopic(
      ref: active.ref,
      name: name,
      isGeneral: false,
      isClosed: active.isClosed,
      isHidden: active.isHidden,
      isOwned: active.isOwned,
    );
  }

  void apply(int message, ForumFolderRecord record) {
    if (_deleted.contains(record.topic)) return;
    if (record.action == ForumFolderAction.system) {
      hideSystemTopic(record.topic);
      _registeredSystems.add(record.topic);
      return;
    }
    final equivalentTrash = switch (record.action) {
      ForumFolderAction.file ||
      ForumFolderAction.fileName => ForumFolderAction.trashFile,
      ForumFolderAction.folder => ForumFolderAction.trashFolder,
      _ => null,
    };
    if (equivalentTrash != null &&
        _records[(equivalentTrash, record.topic, record.id)]?.$2.purgePhase ==
            2)
      return;
    final key = (record.action, record.topic, record.id);
    final previous = _records[key];
    if (record.action == ForumFolderAction.transfer &&
        previous?.$2.icon == 1 &&
        record.icon == 0)
      return;
    if (previous != null &&
        (previous.$2.purgePhase > record.purgePhase ||
            (previous.$2.purgePhase == record.purgePhase &&
                previous.$1 >= message)))
      return;
    _records[key] = (message, record);
    if (record.purgePhase == 2) {
      if (record.action == ForumFolderAction.trashFile) {
        _records.remove((ForumFolderAction.file, record.topic, record.id));
        _records.remove((ForumFolderAction.fileName, record.topic, record.id));
      } else if (record.action == ForumFolderAction.trashFolder) {
        _records.remove((ForumFolderAction.folder, record.topic, record.id));
      }
    }
  }

  ForumFolderRecord? folder(int topic, String id) =>
      _records[(ForumFolderAction.folder, topic, id)]?.$2;

  Iterable<ForumFolderRecord> children(int topic, String? parent) => _records
      .values
      .map((entry) => entry.$2)
      .where(
        (record) =>
            record.action == ForumFolderAction.folder &&
            record.topic == topic &&
            record.parent == parent &&
            !isFolderHidden(topic, record.id),
      );

  Iterable<ForumFolderRecord> get pendingTransfers => _records.values
      .map((entry) => entry.$2)
      .where(
        (record) =>
            record.action == ForumFolderAction.transfer && record.icon == 0,
      );

  bool isQueuedTransfer(ForumFolderRecord record) {
    final revision =
        _records[(ForumFolderAction.transfer, record.topic, record.id)]?.$1;
    return revision != null &&
        _batches.values.any((receipt) => receipt.$1 == revision && receipt.$2);
  }

  ForumFolderRecord? findTransfer(String id, int topic) =>
      _records[(ForumFolderAction.transfer, topic, id)]?.$2;

  StorageTopic? topic(int id) => _topics[id];

  Iterable<ForumFolderRecord> get trash => _records.values
      .map((entry) => entry.$2)
      .where(
        (record) => switch (record.action) {
          ForumFolderAction.trashTopic ||
          ForumFolderAction.trashFolder ||
          ForumFolderAction.trashFile =>
            record.name != null &&
                _topics.containsKey(record.topic) &&
                !isSystemTopic(record.topic),
          _ => false,
        },
      );

  bool _trashed(ForumFolderAction action, int topic, String? id) =>
      switch (_records[(action, topic, id)]?.$2) {
        final record? => record.name != null || record.purgePhase != 0,
        null => false,
      };

  bool isTopicTrashed(int topic) =>
      _trashed(ForumFolderAction.trashTopic, topic, null);

  bool isFolderHidden(int topic, String? id, {String? excluding}) {
    if (isTopicTrashed(topic)) return true;
    final visited = <String>{};
    while (id != null) {
      if (id == excluding ||
          !visited.add(id) ||
          _trashed(ForumFolderAction.trashFolder, topic, id))
        return true;
      final item = folder(topic, id);
      if (item == null) return true;
      id = item.parent;
    }
    return false;
  }

  bool isFileHidden(int topic, String id) =>
      _trashed(ForumFolderAction.trashFile, topic, id) ||
      isFolderHidden(topic, fileParent(topic, id));

  ForumFolderRecord? currentTrash(ForumFolderRecord record) =>
      _records[(record.action, record.topic, record.id)]?.$2;

  Iterable<ForumFolderRecord> allChildren(int topic, String? parent) => _records
      .values
      .map((entry) => entry.$2)
      .where(
        (record) =>
            record.action == ForumFolderAction.folder &&
            record.topic == topic &&
            record.parent == parent,
      );

  bool isPurgedFolder(int topic, String id) =>
      _records[(ForumFolderAction.trashFolder, topic, id)]?.$2.purgePhase == 2;

  bool isFileTrashed(int topic, String id) =>
      _trashed(ForumFolderAction.trashFile, topic, id);

  bool isPurgedFile(int topic, String id) =>
      _records[(ForumFolderAction.trashFile, topic, id)]?.$2.purgePhase == 2;

  String fileLabel(int topic, String id, String? revision, String fallback) {
    final record = _records[(ForumFolderAction.fileName, topic, id)]?.$2;
    return record != null && record.fileName.revision == revision
        ? record.fileName.label
        : fallback;
  }

  String? fileParent(int topic, String id) {
    final parent = _records[(ForumFolderAction.file, topic, id)]?.$2.parent;
    return parent != null && folder(topic, parent) != null ? parent : null;
  }

  bool get compact =>
      _records[(ForumFolderAction.layout, forumRootTopicId, null)]?.$2.icon ==
      1;

  ForumFolderStyle style(int topic) {
    final record = _records[(ForumFolderAction.appearance, topic, null)]?.$2;
    return (icon: record?.icon ?? 0, color: record?.color ?? 0);
  }

  bool covers(ForumFolders older) =>
      _lastScanned >= older._lastScanned &&
      _registeredSystems.containsAll(older._registeredSystems) &&
      older._records.entries.every((entry) {
        final key = entry.key;
        final action = switch (key.$1) {
          ForumFolderAction.folder => ForumFolderAction.trashFolder,
          ForumFolderAction.file ||
          ForumFolderAction.fileName => ForumFolderAction.trashFile,
          _ => key.$1,
        };
        final purge = _records[(action, key.$2, key.$3)]?.$2.purgePhase ?? 0;
        return purge == 2 || (_records[key]?.$1 ?? -1) >= entry.value.$1;
      });

  /// Cache routing and authenticated organization together. The repository
  /// encrypts the serialized state before it reaches SQLite.
  String encodeState() => jsonEncode([
    3,
    _lastScanned,
    _deleted.toList()..sort(),
    [
      for (final entry in _batches.entries)
        [entry.key, entry.value.$1, entry.value.$2],
    ],
    for (final topic in _topics.values)
      [
        topic.ref.topicId,
        topic.name,
        topic.isGeneral,
        topic.isClosed,
        topic.isHidden,
        topic.isOwned,
      ],
    [
      for (final (message, record) in _records.values)
        [message, record._json(scope.chatId)],
      for (final topic in _registeredSystems)
        [0, ForumFolderRecord.system(topic)._json(scope.chatId)],
    ],
  ]);

  void loadState(String state, {bool preserveTopics = false}) {
    final parsed = jsonDecode(state);
    if (parsed is! List ||
        parsed.length < 3 ||
        !const [1, 2, 3].contains(parsed.first) ||
        parsed[1] is! int ||
        (parsed[1] as int) < 0 ||
        parsed.last is! List) {
      throw const FormatException('Invalid cached forum');
    }
    final firstTopic = (parsed.first as int) + 1;
    final deleted = <int>{};
    if (firstTopic >= 3) {
      final entries = parsed[2];
      if (parsed.length < 4 || entries is! List) {
        throw const FormatException('Invalid cached topic tombstones');
      }
      for (final id in entries) {
        if (id is! int || id <= forumRootTopicId || !deleted.add(id)) {
          throw const FormatException('Invalid cached topic tombstone');
        }
      }
    }
    final batches = <String, (int, bool)>{};
    if (firstTopic == 4) {
      if (parsed.length < 5 || parsed[3] is! List) {
        throw const FormatException('Invalid batch receipts');
      }
      for (final item in parsed[3] as List) {
        if (item case [String id, int message, bool accepted]
            when ForumChangeBatch._batchId.stringMatch(id) == id &&
                message > 0 &&
                message <= (parsed[1] as int) &&
                !batches.containsKey(id)) {
          batches[id] = (message, accepted);
        } else {
          throw const FormatException('Invalid batch receipt');
        }
      }
    }
    final topics = <int, StorageTopic>{};
    for (final entry
        in parsed.skip(firstTopic).take(parsed.length - firstTopic - 1)) {
      if (entry
          case [
            int id,
            String name,
            bool general,
            bool closed,
            bool hidden,
            bool owner,
          ]
          when id > 0 &&
              general == (id == forumRootTopicId) &&
              !topics.containsKey(id) &&
              !deleted.contains(id)) {
        topics[id] = StorageTopic(
          ref: (scope: scope, topicId: id),
          name: name,
          isGeneral: general,
          isClosed: closed,
          isHidden: hidden,
          isOwned: owner,
        );
      } else {
        throw const FormatException('Invalid cached forum topic');
      }
    }
    final records = <(int, ForumFolderRecord)>[];
    for (final entry in parsed.last as List) {
      if (entry case [int message, final Object? data] when message >= 0) {
        records.add((message, ForumFolderRecord._parse(data, scope.chatId)));
      } else {
        throw const FormatException('Invalid cached forum record');
      }
    }
    if (!preserveTopics) _topics = topics;
    _deleted.addAll(deleted);
    _topics.removeWhere((id, _) => _deleted.contains(id));
    _records.removeWhere((key, _) => _deleted.contains(key.$2));
    _lastScanned = parsed[1] as int;
    for (final entry in batches.entries) {
      _batches.putIfAbsent(entry.key, () => entry.value);
    }
    for (final (message, record) in records) {
      apply(message, record);
    }
  }

  Future<void> readMetadata(
    BackupTransport transport,
    Future<Object> Function(String, Uint8List) decode,
  ) async {
    final pending = SplayTreeMap<int, Object>();
    final window = <BackupDocument>[];
    var latest = _lastScanned;

    Future<void> read(BackupDocument document) async {
      final id = int.parse(document.id);
      Object? record;
      try {
        final bytes = BytesBuilder(copy: false);
        await for (final chunk in transport.open(document)) {
          if (bytes.length + chunk.length > folderRecordMaxBytes) {
            throw const FormatException('Folder metadata too large');
          }
          bytes.add(chunk);
        }
        record = await decode(document.name, bytes.takeBytes());
      } on FormatException {
        // A user-created document may advertise a folder record filename.
      } on TvlException catch (error) {
        if (error.code == TvlErrorCode.ioFailure) rethrow;
      } on StorageTransportException catch (error) {
        if (error.problem != StorageTransportProblem.invalidDocument) rethrow;
      }
      if (record != null) pending[id] = record;
    }

    Future<void> flush() async {
      try {
        await Future.wait(window.map(read));
      } on StorageTransportException catch (error) {
        if (!error.downloadInUse) rethrow;
        // Forwarded messages may share a TDLib file lease.
        for (final document in window) {
          await read(document);
        }
      }
      window.clear();
    }

    await for (final document in transport.listNewestFirst()) {
      final id = int.parse(document.id);
      if (id <= _lastScanned) break;
      if (id > latest) latest = id;
      window.add(document);
      if (window.length == 2) await flush();
    }
    if (window.isNotEmpty) await flush();
    for (final entry in pending.entries) {
      switch (entry.value) {
        case final ForumChangeBatch batch:
          applyBatch(entry.key, batch);
        case final ForumFolderRecord record:
          apply(entry.key, record);
      }
    }
    _lastScanned = latest;
  }

  Future<void> publish(
    BackupTransport transport,
    ForumFolderRecord record,
    Future<({String name, Uint8List bytes})> Function(ForumFolderRecord) encode,
  ) async {
    final sealed = await encode(record);
    final confirmed = await transport.sendConfirmed(
      sealed.name,
      Stream.value(sealed.bytes),
    );
    final id = int.parse(confirmed.id);
    apply(id, record);
  }
}
