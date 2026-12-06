import 'dart:collection';

/// The Telegram location of a TVL manifest and its optional encrypted preview.
/// Locations are relative to the containing vault's forum.
typedef CloudFile = ({
  int topicId,
  int manifestMessageId,
  int? thumbnailMessageId,
  int size,
  String mimeType,
  DateTime addedAt,
});

typedef CloudGallery = ({
  String id,
  String name,
  int icon,
  int color,
  String folderId,
});

final class CloudVaultProfile {
  CloudVaultProfile({
    required this.name,
    required this.icon,
    required this.color,
    Iterable<CloudGallery> galleries = const [],
  }) : galleries = List.unmodifiable(galleries);

  final String name;
  final int icon;
  final int color;
  final List<CloudGallery> galleries;
}

typedef CloudProfileEdit = ({CloudVaultProfile value, int? expected});

final class CloudEntry {
  const CloudEntry({
    required this.id,
    required this.name,
    this.parentId,
    this.topicId,
    this.file,
  });

  final String id;
  final String name;
  final String? parentId;

  /// Only top-level folders have their own Telegram topic.
  final int? topicId;
  final CloudFile? file;

  bool get isFolder => file == null;

  static final _forbiddenNameCharacters = RegExp(r'[/\\\x00-\x1f]');

  static bool validName(String name) =>
      name.length <= 1024 &&
      name.trim().isNotEmpty &&
      name != '.' &&
      name != '..' &&
      !_forbiddenNameCharacters.hasMatch(name);
}

final class CloudEdit {
  CloudEdit.put(CloudEntry value, {this.expected})
    : id = value.id,
      entry = value;

  const CloudEdit.remove(this.id, {required int this.expected}) : entry = null;

  final String id;
  final CloudEntry? entry;

  /// Revision last seen by the writer. Null means this is a new entry.
  final int? expected;
}

final class CloudChange {
  CloudChange(
    this.messageId,
    this.operationId,
    Iterable<CloudEdit> edits, {
    this.profile,
    this.recovered = false,
  }) : edits = List.unmodifiable(edits);

  final int messageId;
  final String operationId;
  final List<CloudEdit> edits;
  final CloudProfileEdit? profile;
  final bool recovered;
}

/// Reconstructs the logical tree from authenticated changes in one metadata
/// topic, using Telegram's server-assigned message order. Optimistic revisions
/// make concurrent edits deterministic on every device.
final class CloudTree {
  CloudTree();

  factory CloudTree.replay(Iterable<CloudChange> changes) {
    final ordered = changes.toList()
      ..sort((left, right) => left.messageId.compareTo(right.messageId));
    final tree = CloudTree();
    for (final change in ordered) {
      tree.apply(change);
    }
    return tree;
  }

  final _entries = <String, CloudEntry>{};
  final _children = <String?, Set<String>>{};
  final _topics = <int, String>{};
  final _claimedTopics = <int>{};
  final _unavailableTopics = <int>{};
  final _revisions = <String, int>{};
  final _folderTotals = <String, ({int files, int bytes})>{};
  final _seen = <String>{};
  final _conflicts = <String>[];
  int _lastMessageId = 0;
  CloudVaultProfile? _profile;
  int? _profileRevision;

  late final Map<String, CloudEntry> entries = UnmodifiableMapView(_entries);
  late final List<String> conflicts = UnmodifiableListView(_conflicts);
  int get lastMessageId => _lastMessageId;
  CloudVaultProfile? get profile => _profile;
  int? get profileRevision => _profileRevision;

  int? revisionOf(String id) =>
      _entries.containsKey(id) ? _revisions[id] : null;
  bool hasTopicHistory(int topicId) => _claimedTopics.contains(topicId);

  bool setTopicAvailable(int topicId, bool available) => available
      ? _unavailableTopics.remove(topicId)
      : _unavailableTopics.add(topicId);

  bool isVisible(String id) {
    final initial = _entries[id];
    if (initial == null) return false;
    var entry = initial;
    while (entry.parentId != null) {
      entry = _entries[entry.parentId]!;
    }
    return !_unavailableTopics.contains(entry.topicId);
  }

  Iterable<CloudEntry> get visibleEntries =>
      _entries.values.where((entry) => isVisible(entry.id));

  Iterable<CloudEntry> visibleChildrenOf(String? parentId) =>
      childrenOf(parentId).where((entry) => isVisible(entry.id));

  bool hasOperation(String id) => _seen.contains(id);
  bool hasEntryHistory(String id) => _revisions.containsKey(id);

  Iterable<CloudEntry> childrenOf(String? parentId) =>
      (_children[parentId] ?? const <String>{}).map((id) => _entries[id]!);

  ({int files, int bytes}) folderTotals(String id) {
    final previous = _folderTotals[id];
    if (previous != null) return previous;
    final folders = <String>[id];
    var files = 0;
    var bytes = 0;
    while (folders.isNotEmpty) {
      final folder = folders.removeLast();
      if (_folderTotals[folder] case final known?) {
        files += known.files;
        bytes += known.bytes;
        continue;
      }
      for (final entry in childrenOf(folder)) {
        if (entry.file case final file?) {
          files++;
          bytes += file.size;
        } else {
          folders.add(entry.id);
        }
      }
    }
    return _folderTotals[id] = (files: files, bytes: bytes);
  }

  List<CloudEntry> breadcrumbs(String id) {
    final path = <CloudEntry>[];
    for (
      var entry = _entries[id];
      entry != null;
      entry = _entries[entry.parentId]
    ) {
      path.add(entry);
    }
    return path.reversed.toList(growable: false);
  }

  /// Applies a newly synchronized message without downloading or replaying
  /// older messages. Recovery supplies the same changes to [CloudTree.replay].
  void apply(CloudChange change) {
    if (change.messageId <= _lastMessageId) {
      throw ArgumentError.value(change.messageId, 'messageId', 'Out of order');
    }
    _lastMessageId = change.messageId;
    if (!_seen.add(change.operationId)) return;

    final edits = {for (final edit in change.edits) edit.id: edit};
    final profile = change.profile;
    if (edits.isEmpty && profile == null ||
        profile != null && profile.expected != _profileRevision ||
        edits.length != change.edits.length ||
        !_validEdits(edits)) {
      _conflicts.add(change.operationId);
      return;
    }

    if (profile != null) {
      _profile = profile.value;
      _profileRevision = change.messageId;
    }
    if (edits.isNotEmpty) _folderTotals.clear();
    for (final id in edits.keys) {
      final previous = _entries.remove(id);
      if (previous == null) continue;
      final siblings = _children[previous.parentId]!;
      siblings.remove(id);
      if (siblings.isEmpty) _children.remove(previous.parentId);
      if (previous.topicId case final topic?) _topics.remove(topic);
    }
    for (final edit in edits.values) {
      _revisions[edit.id] = change.messageId;
      final entry = edit.entry;
      if (entry == null) continue;
      _entries[entry.id] = entry;
      (_children[entry.parentId] ??= {}).add(entry.id);
      if (entry.topicId case final topic?) {
        _topics[topic] = entry.id;
        _claimedTopics.add(topic);
      }
    }
  }

  bool _validEdits(Map<String, CloudEdit> edits) {
    CloudEntry? after(String? id) =>
        edits.containsKey(id) ? edits[id]?.entry : _entries[id];

    final topicClaims = <int>{};
    for (final edit in edits.values) {
      final current = _entries[edit.id];
      if (_revisions[edit.id] != edit.expected ||
          (current == null && edit.expected != null)) {
        return false;
      }
      final entry = edit.entry;
      if (entry == null) {
        if (current == null ||
            childrenOf(
              edit.id,
            ).any((child) => after(child.id)?.parentId == edit.id)) {
          return false;
        }
        continue;
      }
      if (entry.id.isEmpty ||
          !CloudEntry.validName(entry.name) ||
          current != null && current.isFolder != entry.isFolder) {
        return false;
      }
      if (entry.parentId == null) {
        final topic = entry.topicId;
        if (!entry.isFolder ||
            topic == null ||
            topic <= 0 ||
            !topicClaims.add(topic)) {
          return false;
        }
        final owner = _topics[topic];
        if (owner != null &&
            owner != entry.id &&
            after(owner)?.topicId == topic) {
          return false;
        }
      } else if (entry.topicId != null ||
          after(entry.parentId)?.isFolder != true) {
        return false;
      }
      final visited = {entry.id};
      for (
        var parent = entry.parentId;
        parent != null;
        parent = after(parent)?.parentId
      ) {
        if (!visited.add(parent)) return false;
      }
    }
    return true;
  }
}
