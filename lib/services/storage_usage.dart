import 'dart:io';

import 'storage_transport.dart';

/// Counts regular file lengths without following links into other storage.
Future<int> storageDirectoryBytes(
  Directory directory, {
  Set<String> excludedPaths = const {},
}) async {
  if (!await directory.exists()) return 0;
  var bytes = 0;
  final pending = [Directory(await directory.resolveSymbolicLinks())];
  while (pending.isNotEmpty) {
    final current = pending.removeLast();
    if (excludedPaths.contains(current.path)) continue;
    try {
      await for (final entry in current.list(followLinks: false)) {
        if (entry is Directory) pending.add(entry);
        if (entry is File) {
          try {
            bytes += await entry.length();
          } on PathNotFoundException {
            // A file was removed during the scan.
          }
        }
      }
    } on PathNotFoundException {
      // A directory was removed during the scan.
    }
  }
  return bytes;
}

/// Estimates the encrypted document volume in the selected forum.
Future<int?> telegramStorageBytes(
  StorageTransport storage,
  StorageScope scope, {
  required bool Function() cancelled,
}) async {
  var bytes = 0;
  final topics = <StorageTopicRef>{};
  final topicCursors = <StorageTopicCursor>{};
  StorageTopicCursor? cursor;
  do {
    if (cancelled()) return null;
    final page = await storage.listTopics(scope, cursor: cursor);
    for (final topic in page.items) {
      if (!topics.add(topic.ref)) continue;
      final documents = <int>{};
      final documentCursors = <int>{};
      int? position;
      do {
        if (cancelled()) return null;
        final result = await storage.listDocuments(topic.ref, cursor: position);
        for (final document in result.items) {
          if (!documents.add(document.ref.messageId)) continue;
          final size = document.size;
          if (size == null || size < 0) return null;
          bytes += size;
        }
        position = result.next;
        if (position != null && !documentCursors.add(position)) return null;
      } while (position != null);
    }
    cursor = page.next;
    if (cursor != null && !topicCursors.add(cursor)) return null;
  } while (cursor != null);
  return bytes;
}
