import 'package:tvl_core/tvl_core.dart';

import 'cloud_tree.dart';

/// Plans logical edits without unlinking their sources during a transfer.
/// The caller publishes the batch against the revisions captured here.
final class CloudFileOperations {
  const CloudFileOperations(this.tree);

  final CloudTree tree;

  Future<({List<CloudEdit> edits, List<String> ids})> relocate(
    List<String> ids, {
    required bool copy,
    required String? parentId,
    String? name,
    required String Function() newId,
    required Future<int> Function(String id) createTopic,
    required Future<CloudFile> Function(
      CloudEntry entry,
      int destinationTopic,
      String destinationId,
    )
    transfer,
  }) async {
    final roots = _selectedRoots(ids);
    if (name != null && (roots.length != 1 || !CloudEntry.validName(name))) {
      throw _conflict;
    }
    final destination = parentId == null ? null : _entry(parentId);
    if (destination != null &&
        (!destination.isFolder || !tree.isVisible(destination.id))) {
      throw _conflict;
    }
    final destinationPath = destination == null
        ? const <CloudEntry>[]
        : tree.breadcrumbs(destination.id);
    final destinationTopic = destinationPath.firstOrNull?.topicId;
    final ancestorIds = destinationPath.map((entry) => entry.id).toSet();
    for (final root in roots) {
      if (!tree.isVisible(root.id) ||
          parentId == null && !root.isFolder ||
          ancestorIds.contains(root.id)) {
        throw _conflict;
      }
    }

    final edits = <CloudEdit>[];
    final resultIds = <String>[];
    final transferred = <(int, int, int), CloudFile>{};
    for (final root in roots) {
      if (!copy && root.parentId == parentId) {
        resultIds.add(root.id);
        continue;
      }
      final rootId = copy ? newId() : root.id;
      resultIds.add(rootId);
      final sourceTopic = tree.breadcrumbs(root.id).first.topicId!;
      final members = copy || sourceTopic != destinationTopic
          ? _subtree(root, omitTrash: copy)
          : [root];
      final nextIds = <String, String>{root.id: rootId};
      if (copy) {
        for (final member in members.skip(1)) {
          nextIds[member.id] = newId();
        }
      }
      final revisions = {
        if (!copy)
          for (final member in members) member.id: _revision(member),
      };
      final rootTopic = parentId == null ? await createTopic(rootId) : null;
      final targetTopic = rootTopic ?? destinationTopic!;
      for (final member in members) {
        final isRoot = member.id == root.id;
        final id = copy ? nextIds[member.id]! : member.id;
        var file = member.file;
        if (file != null &&
            sourceTopic != targetTopic &&
            file.topicId != targetTopic &&
            member.directKind == null) {
          final payload = (file.topicId, file.manifestMessageId, targetTopic);
          final verified =
              transferred[payload] ?? await transfer(member, targetTopic, id);
          if (verified.topicId != targetTopic || verified.size != file.size) {
            throw _conflict;
          }
          transferred[payload] = verified;
          file = (
            topicId: verified.topicId,
            manifestMessageId: verified.manifestMessageId,
            thumbnailMessageId: verified.thumbnailMessageId,
            size: file.size,
            mimeType: file.mimeType,
            addedAt: file.addedAt,
          );
        }
        if (!copy && !isRoot && file == member.file) continue;
        edits.add(
          CloudEdit.put(
            CloudEntry(
              id: id,
              name: isRoot ? name ?? member.name : member.name,
              parentId: isRoot
                  ? parentId
                  : copy
                  ? nextIds[member.parentId]
                  : member.parentId,
              topicId: isRoot ? rootTopic : member.topicId,
              file: file,
              trashed: member.trashed,
              directKind: member.directKind,
            ),
            expected: revisions[member.id],
          ),
        );
      }
    }
    return (edits: edits, ids: resultIds);
  }

  List<CloudEdit> trash(List<String> ids, {required bool restoring}) {
    final entries = restoring
        ? ids.toSet().map(_entry).toList(growable: false)
        : _selectedRoots(ids);
    final restoringIds = entries.map((entry) => entry.id).toSet();
    final edits = <CloudEdit>[];
    for (final entry in entries) {
      if (restoring) {
        if (!entry.trashed) continue;
        if (tree
            .breadcrumbs(entry.id)
            .any(
              (ancestor) =>
                  ancestor.trashed && !restoringIds.contains(ancestor.id),
            )) {
          throw _conflict;
        }
      } else if (tree.isTrashed(entry.id) || !tree.isVisible(entry.id)) {
        continue;
      }
      edits.add(
        CloudEdit.put(
          CloudEntry(
            id: entry.id,
            name: entry.name,
            parentId: entry.parentId,
            topicId: entry.topicId,
            file: entry.file,
            trashed: !restoring,
            directKind: entry.directKind,
          ),
          expected: _revision(entry),
        ),
      );
    }
    return edits;
  }

  /// Returns payloads eligible for later collection. Their lack of references
  /// must still be verified against the committed history before collection.
  ({List<CloudEdit> edits, List<CloudFile> payloads}) purge(List<String> ids) {
    final roots = _selectedRoots(ids);
    if (roots.any((entry) => !tree.isTrashed(entry.id))) throw _conflict;
    final members = [for (final root in roots) ..._subtree(root)];
    final removed = members.map((entry) => entry.id).toSet();
    final candidates = <(int, int), CloudFile>{};
    for (final entry in members) {
      final file = entry.file;
      if (file != null && entry.directKind == null) {
        candidates[(file.topicId, file.manifestMessageId)] = file;
      }
    }
    return (
      edits: [
        for (final entry in members)
          CloudEdit.remove(entry.id, expected: _revision(entry)),
      ],
      payloads: [
        for (final file in candidates.values)
          if (!tree
              .referencingPayload(file)
              .any(
                (entry) =>
                    !removed.contains(entry.id) || entry.directKind != null,
              ))
            file,
      ],
    );
  }

  List<CloudEntry> _selectedRoots(List<String> ids) {
    final selected = ids.toSet();
    final entries = selected.map(_entry);
    return [
      for (final entry in entries)
        if (!tree
            .breadcrumbs(entry.id)
            .any(
              (ancestor) =>
                  ancestor.id != entry.id && selected.contains(ancestor.id),
            ))
          entry,
    ];
  }

  List<CloudEntry> _subtree(CloudEntry root, {bool omitTrash = false}) {
    final members = <CloudEntry>[root];
    for (var index = 0; index < members.length; index++) {
      final entry = members[index];
      if (!entry.isFolder) continue;
      final children =
          tree
              .childrenOf(entry.id)
              .where((child) => !omitTrash || !child.trashed)
              .toList()
            ..sort((a, b) => a.id.compareTo(b.id));
      members.addAll(children);
    }
    return members;
  }

  CloudEntry _entry(String id) => tree.entries[id] ?? (throw _conflict);

  int _revision(CloudEntry entry) =>
      tree.revisionOf(entry.id) ?? (throw _conflict);

  static const _conflict = TvlException(
    TvlErrorCode.conflict,
    'Cloud entries changed',
  );
}
