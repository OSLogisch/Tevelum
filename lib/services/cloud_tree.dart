import 'dart:collection';
import 'dart:convert';
import 'dart:typed_data';

import 'package:sodium/sodium.dart';
import 'package:sqlite3/sqlite3.dart';

import '../adapters/sqlite/native_sqlite.dart';

part 'cloud_catalog.dart';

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

typedef CloudPayloadRef = ({int topicId, int manifestMessageId});
typedef CloudPayloadRetirement = ({
  int topicId,
  int manifestMessageId,
  bool direct,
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

enum CloudDirectKind { plain, foreignEncrypted, unreadable }

enum CloudEntryOrder { name, newest, oldest, size }

typedef CloudEntryPage = ({List<CloudEntry> items, CloudEntryCursor? next});

/// The complete sort key of the last visible row in a catalog page.
final class CloudEntryCursor {
  const CloudEntryCursor._(this.folderRank, this.sortValue, this.name, this.id);

  final int folderRank;
  final int sortValue;
  final String name;
  final String id;
}

final class CloudEntry {
  const CloudEntry({
    required this.id,
    required this.name,
    this.parentId,
    this.topicId,
    this.file,
    this.trashed = false,
    this.directKind,
  });

  final String id;
  final String name;
  final String? parentId;

  /// Only top-level folders have their own Telegram topic.
  final int? topicId;
  final CloudFile? file;
  final bool trashed;
  final CloudDirectKind? directKind;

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
    Iterable<CloudPayloadRetirement> retiredPayloads = const [],
  }) : edits = List.unmodifiable(edits),
       retiredPayloads = List.unmodifiable(retiredPayloads);

  final int messageId;
  final String operationId;
  final List<CloudEdit> edits;
  final CloudProfileEdit? profile;
  final bool recovered;
  final List<CloudPayloadRetirement> retiredPayloads;
}

/// Reconstructs the logical tree from authenticated changes in one metadata
/// topic, using Telegram's server-assigned message order. Optimistic revisions
/// make concurrent edits deterministic on every device.
final class CloudTree {
  CloudTree() : _catalog = null;

  CloudTree._(this._catalog);

  factory CloudTree.replay(Iterable<CloudChange> changes) {
    final ordered = changes.toList()
      ..sort((left, right) => left.messageId.compareTo(right.messageId));
    final tree = CloudTree();
    for (final change in ordered) {
      tree.apply(change);
    }
    return tree;
  }

  final CloudCatalog? _catalog;
  final _entries = <String, CloudEntry>{};
  final _children = <String?, Set<String>>{};
  final _topics = <int, String>{};
  final _claimedTopics = <int>{};
  final _unavailableTopics = <int>{};
  final _revisions = <String, int>{};
  final _retiredPayloads = <CloudPayloadRef>{};
  final _folderTotals = <String, ({int files, int bytes})>{};
  final _seen = <String>{};
  final _conflicts = <String>[];
  int _lastMessageId = 0;
  CloudVaultProfile? _profile;
  int? _profileRevision;

  late final Map<String, CloudEntry> entries = UnmodifiableMapView(
    _catalog == null ? _entries : _CatalogEntries(_catalog),
  );
  List<String> get conflicts => _catalog == null
      ? UnmodifiableListView(_conflicts)
      : _catalog._conflicts();
  bool hasConflict(String operationId) =>
      _catalog?._hasConflict(operationId) ?? _conflicts.contains(operationId);
  int get lastMessageId => _catalog?._lastMessageId ?? _lastMessageId;
  CloudVaultProfile? get profile => _catalog?._profile ?? _profile;
  int? get profileRevision => _catalog?._profileRevision ?? _profileRevision;

  int? revisionOf(String id) => entries.containsKey(id) ? _revision(id) : null;
  int? _revision(String id) => _catalog?._revision(id) ?? _revisions[id];
  bool hasTopicHistory(int topicId) =>
      _catalog?._hasTopicHistory(topicId) ?? _claimedTopics.contains(topicId);

  bool setTopicAvailable(int topicId, bool available) =>
      _catalog?._setTopicAvailable(topicId, available) ??
      (available
          ? _unavailableTopics.remove(topicId)
          : _unavailableTopics.add(topicId));

  bool isVisible(String id) {
    final path = breadcrumbs(id);
    if (path.isEmpty || path.any((entry) => entry.trashed)) return false;
    final topic = path.first.topicId!;
    return !(_catalog?._isTopicUnavailable(topic) ??
        _unavailableTopics.contains(topic));
  }

  bool isTrashed(String id) => breadcrumbs(id).any((entry) => entry.trashed);

  Iterable<CloudEntry> get trashedRoots =>
      _catalog?._trashedRoots() ??
      _entries.values.where(
        (entry) =>
            entry.trashed &&
            (entry.parentId == null || !isTrashed(entry.parentId!)),
      );

  Iterable<CloudEntry> get visibleEntries =>
      _catalog?._visibleEntries() ??
      _entries.values.where((entry) => isVisible(entry.id));

  Iterable<CloudEntry> visibleChildrenOf(String? parentId) =>
      childrenOf(parentId).where((entry) => isVisible(entry.id));

  /// Includes hidden and trashed placements so shared payloads stay protected.
  Iterable<CloudEntry> referencingPayload(CloudFile file) =>
      _referencingPayload(_payloadRef(file));

  bool isPayloadRetired(CloudPayloadRef ref) =>
      _catalog?._isPayloadRetired(ref) ?? _retiredPayloads.contains(ref);

  static CloudPayloadRef _payloadRef(CloudFile file) =>
      (topicId: file.topicId, manifestMessageId: file.manifestMessageId);

  Iterable<CloudEntry> _referencingPayload(CloudPayloadRef ref) =>
      _catalog?._referencingPayload(ref) ??
      _entries.values.where((entry) {
        final file = entry.file;
        return file != null && _payloadRef(file) == ref;
      });

  bool hasOperation(String id) =>
      _catalog?._hasOperation(id) ?? _seen.contains(id);
  bool hasEntryHistory(String id) => _revision(id) != null;

  Iterable<CloudEntry> childrenOf(String? parentId) =>
      _catalog?._childrenOf(parentId) ??
      (_children[parentId] ?? const <String>{}).map((id) => _entries[id]!);

  CloudEntryPage page({
    String? parentId,
    String query = '',
    CloudEntryOrder order = CloudEntryOrder.name,
    CloudEntryCursor? after,
    int limit = 60,
    bool foldersOnly = false,
    bool mediaOnly = false,
    bool trashOnly = false,
    bool allFolders = false,
  }) {
    if (limit <= 0 || limit > 1000) throw RangeError.range(limit, 1, 1000);
    final name = query.trim().toLowerCase();
    final catalog = _catalog;
    if (catalog != null) {
      return catalog._page(
        parentId,
        name,
        order,
        after,
        limit,
        foldersOnly,
        mediaOnly,
        trashOnly,
        allFolders,
      );
    }
    final candidates = trashOnly
        ? trashedRoots
        : allFolders || name.isNotEmpty
        ? visibleEntries.where(
            (entry) =>
                parentId == null ||
                breadcrumbs(entry.id).any(
                  (ancestor) =>
                      ancestor.id == parentId && ancestor.id != entry.id,
                ),
          )
        : visibleChildrenOf(parentId);
    final rows = <({CloudEntry entry, CloudEntryCursor key})>[];
    for (final entry in candidates) {
      if ((foldersOnly || allFolders) && !entry.isFolder ||
          mediaOnly && !_isMedia(entry) ||
          !entry.name.toLowerCase().contains(name))
        continue;
      final key = _pageKey(entry, order, mediaOnly);
      if (after == null || _compareKeys(key, after) > 0) {
        rows.add((entry: entry, key: key));
      }
    }
    rows.sort((a, b) => _compareKeys(a.key, b.key));
    return (
      items: rows.take(limit).map((row) => row.entry).toList(growable: false),
      next: rows.length > limit ? rows[limit - 1].key : null,
    );
  }

  static bool _isMedia(CloudEntry entry) {
    final mime = entry.file?.mimeType;
    return mime != null &&
        (mime.startsWith('image/') || mime.startsWith('video/'));
  }

  static CloudEntryCursor _pageKey(
    CloudEntry entry,
    CloudEntryOrder order,
    bool mediaOnly,
  ) {
    final date = entry.file?.addedAt.millisecondsSinceEpoch ?? 0;
    return CloudEntryCursor._(
      entry.isFolder ? 0 : 1,
      switch (order) {
        CloudEntryOrder.name => 0,
        CloudEntryOrder.newest => -date,
        CloudEntryOrder.oldest => date,
        CloudEntryOrder.size => -(entry.file?.size ?? 0),
      },
      mediaOnly && order != CloudEntryOrder.name
          ? ''
          : entry.name.toLowerCase(),
      entry.id,
    );
  }

  static int _compareKeys(CloudEntryCursor left, CloudEntryCursor right) {
    var result = left.folderRank.compareTo(right.folderRank);
    if (result != 0) return result;
    result = left.sortValue.compareTo(right.sortValue);
    if (result != 0) return result;
    result = left.name.compareTo(right.name);
    return result == 0 ? left.id.compareTo(right.id) : result;
  }

  ({int files, int bytes}) folderTotals(String id) {
    if (_catalog case final catalog?) return catalog._folderTotals(id);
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
        if (entry.trashed) continue;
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
      var entry = entries[id];
      entry != null;
      entry = entries[entry.parentId]
    ) {
      path.add(entry);
    }
    return path.reversed.toList(growable: false);
  }

  /// Applies a newly synchronized message without downloading or replaying
  /// older messages. Recovery supplies the same changes to [CloudTree.replay].
  void apply(CloudChange change) {
    final catalog = _catalog;
    if (catalog == null) {
      _apply(change);
    } else {
      catalog.transaction(() => _apply(change));
    }
  }

  void _apply(CloudChange change) {
    if (change.messageId <= lastMessageId) {
      throw ArgumentError.value(change.messageId, 'messageId', 'Out of order');
    }
    final catalog = _catalog;
    final seen = hasOperation(change.operationId);
    if (catalog == null) {
      _lastMessageId = change.messageId;
    } else {
      catalog._advance(change.messageId);
    }
    if (seen) return;

    final edits = {for (final edit in change.edits) edit.id: edit};
    final retirements = {
      for (final item in change.retiredPayloads)
        (topicId: item.topicId, manifestMessageId: item.manifestMessageId):
            item.direct,
    };
    final profile = change.profile;
    final conflict =
        edits.isEmpty && profile == null ||
        profile != null && profile.expected != profileRevision ||
        edits.length != change.edits.length ||
        retirements.length != change.retiredPayloads.length ||
        !_validEdits(edits, retirements);
    if (catalog != null) {
      catalog._apply(change, conflict);
      return;
    }
    _seen.add(change.operationId);
    if (conflict) {
      _conflicts.add(change.operationId);
      return;
    }

    if (profile != null) {
      _profile = profile.value;
      _profileRevision = change.messageId;
    }
    _retiredPayloads.addAll(retirements.keys);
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

  bool _validEdits(
    Map<String, CloudEdit> edits,
    Map<CloudPayloadRef, bool> retirements,
  ) {
    CloudEntry? after(String? id) =>
        edits.containsKey(id) ? edits[id]?.entry : entries[id];

    for (final MapEntry(key: ref, value: direct) in retirements.entries) {
      if (ref.topicId <= 0 ||
          ref.manifestMessageId <= 0 ||
          isPayloadRetired(ref)) {
        return false;
      }
      var owned = false;
      for (final entry in _referencingPayload(ref)) {
        if ((entry.directKind != null) != direct ||
            !edits.containsKey(entry.id)) {
          return false;
        }
        owned = true;
      }
      if (!owned) return false;
    }

    final topicClaims = <int>{};
    for (final edit in edits.values) {
      final current = entries[edit.id];
      if (_revision(edit.id) != edit.expected ||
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
          entry.isFolder && entry.directKind != null ||
          current != null && current.isFolder != entry.isFolder) {
        return false;
      }
      if (entry.file case final file?) {
        final ref = _payloadRef(file);
        if (isPayloadRetired(ref) || retirements.containsKey(ref)) return false;
      }
      if (entry.parentId == null) {
        final topic = entry.topicId;
        if (!entry.isFolder ||
            topic == null ||
            topic <= 0 ||
            !topicClaims.add(topic)) {
          return false;
        }
        final owner = _catalog?._topicOwner(topic) ?? _topics[topic];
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
