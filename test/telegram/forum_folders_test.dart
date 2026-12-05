import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tevelum/services/backup_service.dart';
import 'package:tevelum/services/forum_folders.dart';
import 'package:tevelum/services/local_catalog.dart';
import 'package:tevelum/services/local_vault.dart';
import 'package:tevelum/services/storage_transport.dart';
import 'package:tevelum/services/telegram_direct_files.dart';

const scope = (accountId: 42, chatId: -12);

StorageTopic topic(int id, {String name = 'Fotos'}) => StorageTopic(
  ref: (scope: scope, topicId: id),
  name: name,
  isGeneral: id == 1,
  isClosed: false,
  isHidden: false,
  isOwned: false,
);

void main() {
  test('confirmed batches merge fields and reject cycles atomically', () async {
    final folders = ForumFolders(_Forum(), scope);
    await folders.refresh();
    const parent = '1a111111111111111111111111111111';
    const child = '2a222222222222222222222222222222';
    const missing = '3a333333333333333333333333333333';
    const rootFolder = ForumFolderRecord.folder(7, parent, null, 'A', 0, 0);
    const leafFolder = ForumFolderRecord.folder(7, child, null, 'B', 0, 0);
    folders.apply(1, rootFolder);
    folders.apply(2, leafFolder);

    ForumChangeBatch batch(
      int id,
      List<ForumChange> changes, {
      String? after,
    }) => ForumChangeBatch(
      '46434232${id.toRadixString(16).padLeft(24, '0')}',
      after,
      changes,
    );
    final rename = batch(1, [
      (
        before: leafFolder,
        record: const ForumFolderRecord.folder(7, child, null, 'Neu', 0, 0),
      ),
    ]);
    final move = batch(2, [
      (
        before: leafFolder,
        record: const ForumFolderRecord.folder(7, child, parent, 'B', 2, 0),
      ),
    ]);
    expect(folders.applyBatch(3, rename), isTrue);
    expect(folders.applyBatch(4, move), isTrue);
    expect(folders.folder(7, child)?.name, 'Neu');
    expect(folders.folder(7, child)?.parent, parent);
    expect(folders.folder(7, child)?.icon, 2);

    final laterRename = batch(3, [
      (
        before: leafFolder,
        record: const ForumFolderRecord.folder(7, child, null, 'Später', 0, 0),
      ),
    ]);
    expect(folders.applyBatch(5, laterRename), isTrue);
    expect(folders.applyBatch(6, rename), isTrue);
    expect(folders.folder(7, child)?.name, 'Später');
    expect(folders.folder(7, child)?.parent, parent);

    final cycle = batch(4, [
      (before: null, record: const ForumFolderRecord.layout(true)),
      (
        before: rootFolder,
        record: const ForumFolderRecord.folder(7, parent, child, 'A', 0, 0),
      ),
    ]);
    expect(folders.applyBatch(7, cycle), isFalse);
    expect(folders.compact, isFalse);
    expect(folders.folder(7, parent)?.parent, isNull);
    expect(
      folders.applyBatch(
        8,
        batch(5, [
          (before: null, record: const ForumFolderRecord.layout(true)),
        ], after: cycle.id),
      ),
      isFalse,
    );
    expect(
      folders.applyBatch(
        9,
        batch(6, [
          (
            before: leafFolder,
            record: const ForumFolderRecord.folder(
              7,
              child,
              missing,
              'B',
              0,
              0,
            ),
          ),
        ]),
      ),
      isFalse,
    );

    folders.apply(
      10,
      ForumFolderRecord.trash(
        ForumFolderAction.trashFolder,
        7,
        child,
        parent,
        null,
        purgePhase: 2,
      ),
    );
    expect(
      folders.applyBatch(
        11,
        batch(7, [
          (
            before: leafFolder,
            record: const ForumFolderRecord.folder(7, child, null, 'Alt', 0, 0),
          ),
        ]),
      ),
      isFalse,
    );
    expect(folders.folder(7, child), isNull);
    expect(folders.isPurgedFolder(7, child), isTrue);
  });

  test(
    'file rename follows its authenticated revision and is dropped by a tombstone',
    () async {
      final folders = ForumFolders(_Forum(), scope);
      await folders.refresh();
      const id = 'abababababababababababababababab';
      final record = ForumFolderRecord.fileName(
        7,
        id,
        'Alias.txt',
        'authenticated-revision',
      );
      expect(
        folders.applyBatch(
          1,
          ForumChangeBatch('46434232${'1' * 24}', null, [
            (before: null, record: record),
          ]),
        ),
        isTrue,
      );
      expect(
        folders.fileLabel(7, id, 'authenticated-revision', 'Original.txt'),
        'Alias.txt',
      );
      expect(folders.fileLabel(7, id, 'external-edit', 'New.txt'), 'New.txt');
      folders.apply(
        2,
        ForumFolderRecord.trash(
          ForumFolderAction.trashFile,
          7,
          id,
          null,
          null,
          purgePhase: 2,
        ),
      );
      expect(
        folders.fileLabel(7, id, 'authenticated-revision', 'Original.txt'),
        'Original.txt',
      );
      expect(
        folders.applyBatch(
          3,
          ForumChangeBatch('46434232${'2' * 24}', null, [
            (before: null, record: record),
          ]),
        ),
        isFalse,
      );
    },
  );

  test('keeps the last complete topic list when pagination fails', () async {
    final storage = _Forum();
    final folders = ForumFolders(storage, scope);
    await folders.refresh();
    expect(folders.mainFolders.map((topic) => topic.ref.topicId), [7, 8]);

    storage.topics = [topic(1), topic(7, name: 'Neu')];
    storage.failSecondPage = true;
    await expectLater(
      folders.refresh(),
      throwsA(isA<StorageTransportException>()),
    );
    expect(folders.mainFolders.map((topic) => topic.ref.topicId), [7, 8]);
    expect(folders.mainFolders.first.name, 'Fotos');

    storage.failSecondPage = false;
    await folders.refresh();
    expect(folders.mainFolders.single.ref.topicId, 7);
    expect(folders.mainFolders.single.name, 'Neu');
    expect(storage.creations, 0);
  });

  test('confirms disappeared topic IDs before removing a folder', () async {
    final storage = _Forum();
    final folders = ForumFolders(storage, scope);
    await folders.refresh();
    storage.topics.removeLast();
    storage.lookup = topic(8, name: 'Umbenannt');
    await folders.refresh();
    expect(folders.mainFolders.last.name, 'Umbenannt');

    storage.lookup = null;
    storage.lookupProblem = StorageTransportProblem.unavailable;
    await expectLater(
      folders.refresh(),
      throwsA(isA<StorageTransportException>()),
    );
    expect(folders.mainFolders.last.ref.topicId, 8);

    storage.lookupProblem = StorageTransportProblem.notFound;
    await folders.refresh();
    expect(folders.mainFolders.single.ref.topicId, 7);
  });

  test(
    'a verified topic tombstone beats stale Telegram topic listings',
    () async {
      final transport = _Forum();
      final folders = ForumFolders(transport, scope);
      await folders.refresh();
      transport.topics.removeLast();
      await folders.refresh();
      expect(folders.topic(8), isNull);
      final state = folders.encodeState();

      transport.topics.add(topic(8));
      await folders.refresh();
      expect(folders.topic(8), isNull);
      final newDevice = ForumFolders(transport, scope);
      await newDevice.refresh();
      expect(newDevice.topic(8), isNotNull);
      newDevice.loadState(state, preserveTopics: true);
      expect(newDevice.topic(8), isNull);
      await newDevice.refresh();
      expect(newDevice.topic(8), isNull);
    },
  );

  test(
    'trash hides descendants, survives snapshots and restores placement',
    () async {
      final folders = ForumFolders(_Forum(), scope);
      await folders.refresh();
      final parent = 'a' * 32;
      final child = 'b' * 32;
      final file = 'c' * 32;
      final now = DateTime.utc(2026, 12, 4);
      folders.apply(10, ForumFolderRecord.folder(7, parent, null, 'A', 0, 0));
      folders.apply(11, ForumFolderRecord.folder(7, child, parent, 'B', 0, 0));
      folders.apply(12, ForumFolderRecord.file(7, file, child));
      folders.apply(
        13,
        ForumFolderRecord.trash(
          ForumFolderAction.trashFolder,
          7,
          parent,
          null,
          now,
        ),
      );
      expect(folders.children(7, null), isEmpty);
      expect(folders.isFileHidden(7, file), isTrue);

      final restored = ForumFolders(null, scope)
        ..loadState(folders.encodeState());
      expect(restored.trash.single.deletedAt, now);
      expect(restored.fileParent(7, file), child);
      restored.apply(
        14,
        ForumFolderRecord.trash(
          ForumFolderAction.trashFile,
          7,
          file,
          child,
          now,
        ),
      );
      final restore = ForumFolderRecord.trash(
        ForumFolderAction.trashFolder,
        7,
        parent,
        null,
        null,
      );
      restored.apply(15, restore);
      restored.apply(13, folders.trash.single);
      expect(restored.children(7, parent).single.id, child);
      expect(restored.isFileHidden(7, file), isTrue);
      expect(restored.trash.single.parent, child);
      restored.apply(
        16,
        ForumFolderRecord.trash(
          ForumFolderAction.trashFile,
          7,
          file,
          child,
          null,
        ),
      );
      expect(restored.isFileHidden(7, file), isFalse);

      restored.apply(
        17,
        ForumFolderRecord.trash(
          ForumFolderAction.trashTopic,
          7,
          null,
          null,
          now,
        ),
      );
      expect(restored.mainFolders.map((topic) => topic.ref.topicId), [8]);
      expect(restored.isFileHidden(7, file), isTrue);
    },
  );

  test('rejects a destination inside the source or a cyclic tree', () async {
    final folders = ForumFolders(_Forum(), scope);
    await folders.refresh();
    final a = 'a' * 32;
    final b = 'b' * 32;
    folders.apply(10, ForumFolderRecord.folder(7, a, null, 'A', 0, 0));
    folders.apply(11, ForumFolderRecord.folder(7, b, a, 'B', 0, 0));
    expect(folders.isFolderHidden(7, b, excluding: a), isTrue);
    expect(folders.isFolderHidden(7, b), isFalse);
    folders.apply(12, ForumFolderRecord.folder(7, a, b, 'A', 0, 0));
    expect(folders.isFolderHidden(7, b), isTrue);
  });

  test(
    'purge state survives replay and suppresses obsolete file placements',
    () async {
      final folders = ForumFolders(_Forum(), scope);
      await folders.refresh();
      final id = 'c' * 32;
      final at = DateTime.utc(2026, 12, 4);
      folders.apply(12, ForumFolderRecord.file(7, id, null));
      final pending = ForumFolderRecord.trash(
        ForumFolderAction.trashFile,
        7,
        id,
        null,
        at,
        purgePhase: 1,
      );
      folders.apply(13, pending);
      folders.apply(
        14,
        ForumFolderRecord.trash(ForumFolderAction.trashFile, 7, id, null, null),
      );
      expect(folders.trash.single.purgePhase, 1);
      folders.apply(
        15,
        ForumFolderRecord.trash(
          ForumFolderAction.trashFile,
          7,
          id,
          null,
          null,
          purgePhase: 2,
        ),
      );
      final recovered = ForumFolders(null, scope)
        ..loadState(folders.encodeState());
      recovered.apply(16, pending);
      expect(recovered.isFileHidden(7, id), isTrue);
      expect(recovered.trash, isEmpty);
    },
  );

  test('transfer intent and completion survive a vault snapshot', () async {
    final folders = ForumFolders(_Forum(), scope);
    await folders.refresh();
    final id = 'c' * 32;
    final source = 'd' * 32;
    const target = (topic: 8, parent: null);
    final pending = ForumFolderRecord.transfer(
      7,
      id,
      source,
      ForumTransferKind.file,
      target,
      true,
    );
    folders.apply(12, pending);
    final recovered = ForumFolders(null, scope)
      ..loadState(folders.encodeState());
    expect(recovered.pendingTransfers.single.transfer.target, target);
    recovered.apply(
      13,
      ForumFolderRecord.transfer(
        7,
        id,
        source,
        ForumTransferKind.file,
        target,
        true,
        completed: true,
      ),
    );
    recovered.apply(14, pending);
    expect(recovered.pendingTransfers, isEmpty);
  });

  test('binds encrypted metadata to its group and envelope', () async {
    final root = await Directory.systemTemp.createTemp(
      'tevelum-folder-record-',
    );
    addTearDown(() => root.delete(recursive: true));
    final vault = LocalVault(directory: () async => root);
    const password = 'synthetic test passphrase for folders';
    await vault.create((await vault.prepare(password)).wrapper);
    final one = await LocalCatalog.unlock(vault, password);
    addTearDown(one.close);
    const label = 'Vertraulicher Ordnername';
    final id = await one.newFolderId();
    final sealed = await one.sealForumFolder(
      scope.chatId,
      ForumFolderRecord.folder(7, id, null, label, 2, 4),
    );
    expect(latin1.decode(sealed.bytes), isNot(contains(label)));

    final two = await LocalCatalog.unlock(vault, password);
    addTearDown(two.close);
    final record = await two.openForumFolder(
      scope.chatId,
      sealed.name,
      sealed.bytes,
    );
    expect(
      (record.id, record.name, record.icon, record.color),
      (id, label, 2, 4),
    );
    await expectLater(
      two.openForumFolder(-13, sealed.name, sealed.bytes),
      throwsFormatException,
    );
    await expectLater(
      two.openForumFolder(scope.chatId, '${'f' * 32}.tvlo', sealed.bytes),
      throwsFormatException,
    );
  }, testOn: 'linux');

  test(
    'persists the encrypted forum and restores its snapshot offline',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'tevelum-folder-cache-',
      );
      addTearDown(() => root.delete(recursive: true));
      final vault = LocalVault(directory: () async => root);
      const password = 'fixture for an offline forum';
      await vault.create((await vault.prepare(password)).wrapper);
      final unlocked = await LocalCatalog.unlock(vault, password);
      addTearDown(unlocked.close);
      final folders = ForumFolders(_Forum(), scope);
      await folders.refresh();
      final id = await unlocked.newFolderId();
      folders.apply(
        123,
        ForumFolderRecord.folder(7, id, null, 'Private test folder', 2, 4),
      );
      final state = folders.encodeState();
      await unlocked.writeForumState(scope, state);
      final snapshot = await unlocked.sealForumSnapshot(scope, state);
      expect(
        latin1.decode(snapshot.bytes),
        isNot(contains('Private test folder')),
      );
      await unlocked.close();

      final reopened = await LocalCatalog.unlock(vault, password);
      addTearDown(reopened.close);
      expect(await reopened.readForumState(scope), state);
      final restored = ForumFolders(null, scope)
        ..loadState(
          await reopened.openForumSnapshot(
            scope,
            snapshot.name,
            snapshot.bytes,
          ),
        );
      expect(restored.mainFolders.map((topic) => topic.ref.topicId), [7, 8]);
      final folder = restored.folder(7, id)!;
      expect(
        (folder.name, folder.icon, folder.color),
        ('Private test folder', 2, 4),
      );
      final wrongScope = (accountId: scope.accountId, chatId: -13);
      await expectLater(
        reopened.openForumSnapshot(wrongScope, snapshot.name, snapshot.bytes),
        throwsFormatException,
      );
      snapshot.bytes[snapshot.bytes.length - 1] ^= 1;
      await expectLater(
        reopened.openForumSnapshot(scope, snapshot.name, snapshot.bytes),
        throwsA(isA<Exception>()),
      );
    },
    testOn: 'linux',
  );

  test(
    'restores direct files on a new installation and preserves deletions',
    () async {
      final sourceRoot = await Directory.systemTemp.createTemp('forum-source-');
      final targetRoot = await Directory.systemTemp.createTemp('forum-target-');
      addTearDown(() => sourceRoot.delete(recursive: true));
      addTearDown(() => targetRoot.delete(recursive: true));
      final sourceVault = LocalVault(directory: () async => sourceRoot);
      final targetVault = LocalVault(directory: () async => targetRoot);
      const password = 'snapshot migration fixture';
      final wrapper = (await sourceVault.prepare(password)).wrapper;
      await sourceVault.create(wrapper);
      await targetVault.create(wrapper);
      final source = await LocalCatalog.unlock(sourceVault, password);
      final target = await LocalCatalog.unlock(targetVault, password);
      addTearDown(source.close);
      addTearDown(target.close);

      final folders = ForumFolders(_Forum(), scope);
      await folders.refresh();
      final ref = topic(7).ref;
      CachedDirectFile file(int id) => (
        document: StorageDocument(
          ref: (topic: ref, messageId: id),
          name: 'Private photograph $id.jpg',
          size: 4096,
          sentAt: DateTime.utc(2026, 1, 1),
          revision: 'telegram-revision-$id',
          mediaKind: StorageMediaKind.photo,
          mimeType: 'image/jpeg',
        ),
        status: DirectFileStatus.plaintext,
      );

      await source.putDirectFiles(ref, [file(100), file(101)]);
      final state = folders.encodeState();
      final older = await source.sealForumSnapshot(scope, state);
      await source.putDirectFiles(ref, [], removed: [101]);
      final newer = await source.sealForumSnapshot(scope, state);
      expect(latin1.decode(newer.bytes), isNot(contains('Private photograph')));
      await target.openForumSnapshot(
        scope,
        older.name,
        older.bytes,
        restore: true,
      );
      expect(
        (await target.cachedDirectFiles(
          ref,
        )).items.map((row) => row.document.ref.messageId),
        [file(100).document.ref.messageId, file(101).document.ref.messageId],
      );
      await target.openForumSnapshot(
        scope,
        newer.name,
        newer.bytes,
        restore: true,
      );
      await target.openForumSnapshot(
        scope,
        older.name,
        older.bytes,
        restore: true,
      );
      await target.putDirectFiles(ref, [file(101)]);
      final row = (await target.cachedDirectFiles(ref)).items.single;
      expect(row.document.ref, file(100).document.ref);
      expect(row.document.name, file(100).document.name);
      expect(row.document.revision, file(100).document.revision);
      expect(row.status, DirectFileStatus.plaintext);
    },
    testOn: 'linux',
  );

  test(
    'skips malformed metadata and caches records after a complete read',
    () async {
      final folders = ForumFolders(_Forum(), scope);
      await folders.refresh();
      final transport = _FolderDocuments();
      Future<void> sync() => folders.readMetadata(
        transport,
        (name, _) async => ForumFolderRecord.appearance(7, 1, 2),
      );

      await sync();
      expect(folders.style(7), (icon: 1, color: 2));
      await sync();
      final reopened = ForumFolders(null, scope)
        ..loadState(folders.encodeState());
      await reopened.readMetadata(
        transport,
        (_, _) async => throw StateError('Downloaded existing metadata'),
      );
      expect(reopened.style(7), (icon: 1, color: 2));
      expect(transport.downloads, 2);
    },
  );

  test(
    'projects nested folders and file assignments by topic and object ID',
    () {
      final folders = ForumFolders(_Forum(), scope);
      const parent = '11111111111111111111111111111111';
      const child = '22222222222222222222222222222222';
      const file = '33333333333333333333333333333333';
      folders.apply(1, ForumFolderRecord.folder(7, parent, null, '2026', 0, 0));
      folders.apply(
        2,
        ForumFolderRecord.folder(7, child, parent, 'Juni', 0, 0),
      );
      folders.apply(3, ForumFolderRecord.file(7, file, child));
      folders.apply(4, ForumFolderRecord.file(8, file, child));
      expect(folders.children(7, parent).single.id, child);
      expect(folders.fileParent(7, file), child);
      expect(folders.fileParent(8, file), isNull);
      folders.apply(4, const ForumFolderRecord.layout(true));
      expect(folders.compact, isTrue);
      folders.apply(
        5,
        ForumFolderRecord.folder(7, child, parent, 'Juli', 2, 3),
      );
      expect(folders.children(7, parent).single.name, 'Juli');
      expect(folders.fileParent(7, file), child);
    },
  );
}

final class _Forum implements StorageTransport, StorageTopicLookup {
  var topics = [topic(1), topic(7), topic(8)];
  var failSecondPage = false;
  var creations = 0;
  StorageTopic? lookup;
  var lookupProblem = StorageTransportProblem.notFound;

  @override
  Future<StorageTopic> inspectTopic(StorageTopicRef ref) async {
    final value = lookup;
    if (value?.ref == ref) return value!;
    throw StorageTransportException(lookupProblem);
  }

  @override
  Future<StoragePage<StorageTopic, StorageTopicCursor>> listTopics(
    StorageScope requested, {
    StorageTopicCursor? cursor,
  }) async {
    if (failSecondPage && cursor != null) {
      throw const StorageTransportException(
        StorageTransportProblem.unavailable,
      );
    }
    return cursor == null
        ? StoragePage(topics, (date: 1, messageId: 2, topicId: 3))
        : const StoragePage([], null);
  }

  @override
  Future<StorageTopic> createTopic(StorageScope scope, String name) async {
    creations++;
    return topic(99, name: name);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _FolderDocuments implements BackupTransport {
  int downloads = 0;

  @override
  Stream<BackupDocument> listNewestFirst() => Stream.fromIterable([
    BackupDocument(id: '2', name: '${'2' * 32}.tvlo'),
    BackupDocument(id: '1', name: '${'1' * 32}.tvlo'),
  ]);

  @override
  Stream<List<int>> open(BackupDocument document) async* {
    downloads++;
    if (document.id == '2') {
      throw const StorageTransportException(
        StorageTransportProblem.invalidDocument,
      );
    }
    yield [1, 2, 3];
  }

  @override
  Future<BackupDocument> sendConfirmed(
    String name,
    Stream<List<int>> ciphertext,
  ) => throw UnimplementedError();
}
