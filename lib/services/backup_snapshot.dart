import 'dart:convert';
import 'dart:typed_data';

import 'package:tvl_core/tvl_core.dart';

const _invalidSnapshot = TvlException(
  TvlErrorCode.invalidFormat,
  'Invalid backup snapshot',
);
const _invalidHistory = TvlException(
  TvlErrorCode.conflict,
  'Inconsistent backup history',
);
final _hexId = RegExp(r'^[0-9a-f]{32}$');
final _chatId = RegExp(r'^-?[1-9][0-9]*$');
final _topicId = RegExp(r'^(0|[1-9][0-9]*)$');
final _timestampShape = RegExp(
  r'^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z$',
);

final class BackupFolder {
  const BackupFolder({
    required this.id,
    required this.parent,
    required this.name,
    required this.order,
  });

  final String id;
  final String? parent;
  final String name;
  final int order;

  Map<String, Object?> _toJson() => {
    'id': id,
    'parent': parent,
    'name': name,
    'order': order,
  };
}

final class BackupTopic {
  const BackupTopic({
    required this.topic,
    required this.parent,
    required this.order,
  });

  final String topic;
  final String? parent;
  final int order;

  Map<String, Object?> _toJson() => {
    'topic': topic,
    'parent': parent,
    'order': order,
  };
}

/// TVL v1 folder and topic organization. A standalone snapshot can be read
/// without its parents or a current Telegram topic list.
final class BackupSnapshot {
  BackupSnapshot({
    required this.id,
    required this.vault,
    required this.chat,
    required this.device,
    required this.created,
    required this.generation,
    required List<String> parents,
    required List<BackupFolder> folders,
    required List<BackupTopic> topics,
  }) : parents = List.unmodifiable(parents),
       folders = List.unmodifiable(folders),
       topics = List.unmodifiable(topics) {
    _validate();
  }

  static const maxTreeEntries = 100000;
  static const maxDepth = 256;

  final String id;
  final String vault;
  final String chat;
  final String device;
  final DateTime created;
  final int generation;
  final List<String> parents;
  final List<BackupFolder> folders;
  final List<BackupTopic> topics;

  /// Only call with a header and JSON payload authenticated by TVL decoding.
  factory BackupSnapshot.decode(
    Uint8List bytes,
    TvlHeader authenticatedHeader, {
    required String expectedVault,
    required String expectedChat,
  }) {
    if (bytes.length > TvlHeader.maxMetadataBytes) {
      throw const TvlException(
        TvlErrorCode.limitExceeded,
        'Snapshot too large',
      );
    }
    if (authenticatedHeader.kind != TvlKind.backup) {
      throw const TvlException(
        TvlErrorCode.conflict,
        'Expected snapshot header',
      );
    }
    if (bytes.length >= 3 &&
        bytes[0] == 0xef &&
        bytes[1] == 0xbb &&
        bytes[2] == 0xbf) {
      throw _invalidSnapshot;
    }
    final Map<String, Object?> root;
    try {
      root = _object(
        decodeTvlJson(
          utf8.decode(bytes),
          maxRootArrayLengths: const {
            'folders': maxTreeEntries,
            'topics': maxTreeEntries,
          },
        ),
        const {
          'version',
          'id',
          'vault',
          'chat',
          'device',
          'created',
          'generation',
          'parents',
          'folders',
          'topics',
        },
        const {'extensions'},
      );
    } on FormatException {
      throw _invalidSnapshot;
    }
    final version = root['version'];
    if (version is! int) throw _invalidSnapshot;
    if (version != 1) {
      throw const TvlException(TvlErrorCode.unsupported, 'Snapshot version');
    }
    final id = _requireId(root['id']);
    final vault = _requireId(root['vault']);
    final chat = _requireDecimal(root['chat'], _chatId);
    final headerId = authenticatedHeader.objectId
        .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
        .join();
    if (id != headerId || vault != expectedVault || chat != expectedChat) {
      throw const TvlException(
        TvlErrorCode.conflict,
        'Snapshot context mismatch',
      );
    }
    final folders = root['folders'];
    final topics = root['topics'];
    final parents = root['parents'];
    if (folders is! List<Object?> ||
        topics is! List<Object?> ||
        parents is! List<Object?>) {
      throw _invalidSnapshot;
    }
    _checkEntryLimit(folders.length, topics.length);
    return BackupSnapshot(
      id: id,
      vault: vault,
      chat: chat,
      device: _requireId(root['device']),
      created: _requireTimestamp(root['created']),
      generation: _integer(root['generation']),
      parents: parents.map(_requireId).toList(),
      folders: folders.map((entry) {
        final folder = _object(entry, const {'id', 'parent', 'name', 'order'});
        final name = folder['name'];
        if (name is! String) throw _invalidSnapshot;
        return BackupFolder(
          id: _requireId(folder['id']),
          parent: _optionalId(folder['parent']),
          name: name,
          order: _integer(folder['order']),
        );
      }).toList(),
      topics: topics.map((entry) {
        final topic = _object(entry, const {'topic', 'parent', 'order'});
        return BackupTopic(
          topic: _requireDecimal(topic['topic'], _topicId),
          parent: _optionalId(topic['parent']),
          order: _integer(topic['order']),
        );
      }).toList(),
    );
  }

  Uint8List encode() {
    final output = _BoundedJsonOutput();
    final sink = JsonUtf8Encoder().startChunkedConversion(output);
    sink.add({
      'version': 1,
      'id': id,
      'vault': vault,
      'chat': chat,
      'device': device,
      'created': created.toIso8601String(),
      'generation': generation,
      'parents': parents,
      'folders': folders.map((folder) => folder._toJson()).toList(),
      'topics': topics.map((topic) => topic._toJson()).toList(),
    });
    sink.close();
    return output.bytes.takeBytes();
  }

  void _validate() {
    _requireId(id);
    _requireId(vault);
    _requireDecimal(chat, _chatId);
    _requireId(device);
    if (!created.isUtc) throw _invalidSnapshot;
    _requireTimestamp(created.toIso8601String());
    if (generation < 1 || (generation == 1) != parents.isEmpty) {
      throw _invalidHistory;
    }
    final parentIds = <String>{};
    for (final parent in parents) {
      _requireId(parent);
      if (parent == id || !parentIds.add(parent)) throw _invalidHistory;
    }
    _checkEntryLimit(folders.length, topics.length);
    final byId = <String, BackupFolder>{};
    for (final folder in folders) {
      _requireId(folder.id);
      _optionalId(folder.parent);
      _integer(folder.order);
      if (!isTvlScalarText(folder.name) ||
          folder.name.isEmpty ||
          folder.name.runes.length > 255 ||
          byId.containsKey(folder.id)) {
        throw _invalidSnapshot;
      }
      byId[folder.id] = folder;
    }
    final depths = _computeDepths(byId);
    final topicIds = <String>{};
    for (final topic in topics) {
      _requireDecimal(topic.topic, _topicId);
      _optionalId(topic.parent);
      _integer(topic.order);
      if (!topicIds.add(topic.topic)) throw _invalidSnapshot;
      final parent = topic.parent;
      if (parent != null) {
        final depth = depths[parent];
        if (depth == null) throw _invalidSnapshot;
        if (depth >= maxDepth) throw _treeLimit;
      }
    }
  }

  static const _treeLimit = TvlException(
    TvlErrorCode.limitExceeded,
    'Snapshot tree limit',
  );

  static void _checkEntryLimit(int folders, int topics) {
    if (folders > maxTreeEntries || topics > maxTreeEntries - folders) {
      throw _treeLimit;
    }
  }

  static Map<String, int> _computeDepths(Map<String, BackupFolder> folders) {
    final depths = <String, int>{};
    for (final folder in folders.values) {
      if (depths.containsKey(folder.id)) continue;
      final pending = <String>{};
      String? cursor = folder.id;
      while (cursor != null && !depths.containsKey(cursor)) {
        final entry = folders[cursor];
        if (entry == null || !pending.add(cursor)) throw _invalidSnapshot;
        if (pending.length > maxDepth) throw _treeLimit;
        cursor = entry.parent;
      }
      var depth = cursor == null ? 0 : depths[cursor]!;
      if (depth + pending.length > maxDepth) throw _treeLimit;
      for (final id in pending.toList().reversed) {
        depths[id] = ++depth;
      }
    }
    return depths;
  }
}

/// Builds the history of one vault and chat. Missing parent snapshots can be
/// reported while still allowing an authenticated snapshot to be read.
final class BackupGraph {
  BackupGraph(
    Iterable<BackupSnapshot> snapshots, {
    required String vault,
    required String chat,
  }) {
    _requireId(vault);
    _requireDecimal(chat, _chatId);
    final byId = <String, BackupSnapshot>{};
    for (final snapshot in snapshots) {
      if (snapshot.vault != vault ||
          snapshot.chat != chat ||
          byId.containsKey(snapshot.id)) {
        throw _invalidHistory;
      }
      byId[snapshot.id] = snapshot;
    }
    final referenced = <String>{};
    final unknown = <String>{};
    for (final snapshot in byId.values) {
      var allKnown = true;
      var greatest = 0;
      for (final parentId in snapshot.parents) {
        final parent = byId[parentId];
        if (parent == null) {
          allKnown = false;
          unknown.add(parentId);
          continue;
        }
        referenced.add(parentId);
        if (parent.generation >= snapshot.generation) throw _invalidHistory;
        if (parent.generation > greatest) greatest = parent.generation;
      }
      if (allKnown && snapshot.generation - 1 != greatest) {
        throw _invalidHistory;
      }
    }
    missingParents = Set.unmodifiable(unknown);
    heads = List.unmodifiable(
      byId.values
          .where((snapshot) => !referenced.contains(snapshot.id))
          .toList()
        ..sort((left, right) {
          final generation = right.generation.compareTo(left.generation);
          if (generation != 0) return generation;
          final time = right.created.compareTo(left.created);
          return time != 0 ? time : left.id.compareTo(right.id);
        }),
    );
  }

  late final Set<String> missingParents;
  late final List<BackupSnapshot> heads;

  bool get hasConflict => heads.length > 1;
}

final class _BoundedJsonOutput implements Sink<List<int>> {
  final bytes = BytesBuilder(copy: false);

  @override
  void add(List<int> data) {
    if (data.length > TvlHeader.maxMetadataBytes - bytes.length) {
      throw const TvlException(
        TvlErrorCode.limitExceeded,
        'Snapshot too large',
      );
    }
    bytes.add(data);
  }

  @override
  void close() {}
}

Map<String, Object?> _object(
  Object? value,
  Set<String> required, [
  Set<String> optional = const {},
]) {
  if (value is! Map<String, Object?> ||
      !required.every(value.containsKey) ||
      value.keys.any(
        (key) => !required.contains(key) && !optional.contains(key),
      )) {
    throw _invalidSnapshot;
  }
  return value;
}

String _requireId(Object? id) {
  if (id is! String || id.length != 32 || !_hexId.hasMatch(id)) {
    throw _invalidSnapshot;
  }
  return id;
}

String? _optionalId(Object? id) => id == null ? null : _requireId(id);

String _requireDecimal(Object? value, RegExp pattern) {
  if (value is! String ||
      value.length > 20 ||
      pattern.stringMatch(value) != value ||
      int.tryParse(value, radix: 10) == null) {
    throw _invalidSnapshot;
  }
  return value;
}

DateTime _requireTimestamp(Object? value) {
  if (value is! String ||
      value.length != 24 ||
      !_timestampShape.hasMatch(value)) {
    throw _invalidSnapshot;
  }
  final parsed = DateTime.tryParse(value);
  if (parsed == null || parsed.toIso8601String() != value)
    throw _invalidSnapshot;
  return parsed;
}

int _integer(Object? value) {
  if (value is! int || value < 0) throw _invalidSnapshot;
  return value;
}
