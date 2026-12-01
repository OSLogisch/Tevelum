import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tevelum/services/storage_transport.dart';
import 'package:tevelum/services/storage_usage.dart';
import 'package:tevelum/services/telegram_restore_export_stage.dart';

void main() {
  test('counts actual bytes and clears only abandoned export leases', () async {
    final root = await Directory.systemTemp.createTemp('tevelum-storage-');
    addTearDown(() => root.delete(recursive: true));
    final cache = await Directory('${root.path}/cache').create();
    final files = await Directory('${root.path}/files').create();
    await File('${files.path}/vault.tvk').writeAsBytes([1, 2, 3]);
    final active = await TelegramRestoreExportStage.create(cache);
    addTearDown(active.discard);
    await File('${active.directory.path}/data').writeAsBytes([0]);
    if (!Platform.isWindows) {
      await Link('${cache.path}/external').create(files.path);
    }
    expect(
      await storageDirectoryBytes(
        root,
        excludedPaths: {await cache.resolveSymbolicLinks()},
      ),
      3,
    );

    final abandoned = await cache.createTemp('tvl-stage-telegram-${pid + 1}-');
    await File('${abandoned.path}.lease').writeAsBytes([1]);
    await File('${abandoned.path}/data').writeAsBytes([0, 0]);
    expect(await storageDirectoryBytes(cache), 5);
    await TelegramRestoreExportStage.clearAbandoned(cache);
    expect(await storageDirectoryBytes(cache), 2);
    expect(await File('${files.path}/vault.tvk').readAsBytes(), [1, 2, 3]);
  });

  test(
    'sums unique cloud messages across pages and handles cancellation',
    () async {
      final storage = _Storage();
      expect(
        await telegramStorageBytes(storage, _scope, cancelled: () => false),
        12,
      );
      expect(
        await telegramStorageBytes(storage, _scope, cancelled: () => true),
        isNull,
      );
    },
  );
}

const _scope = (accountId: 8, chatId: -10);
const _topic = (scope: _scope, topicId: 2);

class _Storage implements StorageTransport {
  @override
  Future<StoragePage<StorageTopic, StorageTopicCursor>> listTopics(
    StorageScope scope, {
    StorageTopicCursor? cursor,
  }) async => const StoragePage([
    StorageTopic(
      ref: _topic,
      name: 'Dateien',
      isGeneral: false,
      isClosed: false,
      isHidden: false,
      isOwned: true,
    ),
  ], null);

  @override
  Future<StoragePage<StorageDocument, int>> listDocuments(
    StorageTopicRef topic, {
    int? cursor,
    String? fileName,
    bool includeNonstandardNames = false,
  }) async {
    StorageDocument item(int id, int size) => StorageDocument(
      ref: (topic: topic, messageId: id),
      name: 'document',
      size: size,
      sentAt: DateTime.utc(2026),
    );
    return cursor == null
        ? StoragePage([item(1, 4)], 1)
        : StoragePage([item(1, 4), item(2, 8)], null);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
