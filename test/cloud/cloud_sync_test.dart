@TestOn('linux')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tevelum/features/cloud/cloud_files.dart';
import 'package:tevelum/features/cloud/cloud_style.dart';
import 'package:tevelum/services/cloud_metadata.dart';
import 'package:tevelum/services/cloud_sync.dart';
import 'package:tevelum/services/cloud_tree.dart';
import 'package:tevelum/services/cloud_vault_session.dart';
import 'package:tevelum/services/cloud_vault_store.dart';
import 'package:tevelum/services/local_catalog.dart';
import 'package:tevelum/services/local_vault.dart';
import 'package:tevelum/services/storage_transport.dart';
import 'package:tvl_core/tvl_core.dart';

const topic = (scope: (accountId: 1, chatId: -100123), topicId: 3);
const operationA = '11111111111111111111111111111111';
const operationB = '22222222222222222222222222222222';
const rootId = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  for (final deleteTopic in [false, true]) {
    test(
      'unlocks and recovers a missing index (topic deleted: $deleteTopic)',
      () async {
        final directory = await Directory.systemTemp.createTemp('index-loss-');
        addTearDown(() => directory.delete(recursive: true));
        final local = LocalVault(directory: () async => directory);
        final storage = _History(directory);
        final store = CloudVaultStore(local);
        const password = 'Fixture password';
        final setup = await local.prepare(password);
        final record = await store.attach(
          storage,
          topic.scope,
          setup: setup,
          password: password,
          initialProfile: CloudVaultProfile(
            name: 'Tresor',
            icon: 2,
            color: 0xffdcff37,
          ),
        );
        final wrapper = await store.localTools(record).readWrapper();

        storage.historyFailure = StorageTransportProblem.unavailable;
        await expectLater(
          store.unlock(
            storage,
            record,
            password: password,
            confirmRecovery: (_) async =>
                throw StateError('Unexpected recovery'),
          ),
          throwsA(
            isA<StorageTransportException>().having(
              (error) => error.problem,
              'problem',
              StorageTransportProblem.unavailable,
            ),
          ),
        );
        storage.historyFailure = null;
        storage.documents.clear();
        storage.metadataDeleted = deleteTopic;

        final declined = await store.unlock(
          storage,
          record,
          password: password,
          confirmRecovery: (empty) async {
            expect(empty, isTrue);
            return false;
          },
        );
        expect(declined.profile?.name, record.name);
        expect(storage.documents, isEmpty);
        expect(storage.topics, isEmpty);
        await declined.close();

        StorageDocument? manifest;
        if (deleteTopic) {
          final folder = await storage.createTopic(
            topic.scope,
            'Surviving folder',
          );
          final sodium = await LocalVault.openSodium();
          final key = TvlVaultCrypto(sodium).unwrap(wrapper, password);
          try {
            final codec = TvlCodec(sodium, LocalVault.sodiumLibrary());
            final staged = File('${directory.path}/$rootId.tvlm');
            await codec
                .encode(
                  Stream.value(
                    utf8.encode(
                      jsonEncode({
                        'version': 1,
                        'id': rootId,
                        'name': 'Archiv.txt',
                        'size': '1',
                        'mime': 'text/plain',
                        'created': null,
                        'modified': null,
                        'uploaded': '2026-12-01T00:00:00.000Z',
                        'compression': 'raw',
                        'count': 1,
                        'parts': [
                          {
                            'n': 1,
                            'plain': '1',
                            'stored': '83',
                            'hash': 'a' * 64,
                            'messageId': '12',
                          },
                        ],
                        'contentHash': 'b' * 64,
                      }),
                    ),
                  ),
                  kind: TvlKind.manifest,
                  objectId: Uint8List.fromList(List.filled(16, 0xaa)),
                  masterKey: key,
                )
                .cast<List<int>>()
                .pipe(staged.openWrite());
            manifest = await (await storage.sendDocument(
              folder.ref,
              staged,
            )).confirmed;
          } finally {
            key.dispose();
          }
        }
        final recovered = await store.unlock(
          storage,
          record,
          password: password,
          confirmRecovery: (empty) async {
            expect(empty, !deleteTopic);
            return true;
          },
        );
        expect(recovered.profile?.name, record.name);
        expect(recovered.tree.entries.length, deleteTopic ? 2 : 0);
        if (manifest != null) {
          expect(recovered.tree.entries[rootId]?.name, 'Archiv.txt');
          expect(
            recovered.tree.entries[rootId]?.file?.manifestMessageId,
            manifest.ref.messageId,
          );
          expect(storage.documents, contains(manifest));
        }
        await recovered.close();

        final persisted = (await store.list()).single;
        expect(persisted.id, record.id);
        expect(persisted.topic == record.topic, !deleteTopic);
        expect(await store.localTools(persisted).readWrapper(), wrapper);
        final reopened = await store.unlock(
          storage,
          persisted,
          password: password,
          confirmRecovery: (_) async => throw StateError('Unexpected recovery'),
        );
        await reopened.close();
      },
    );
  }

  test('recovers a deleted change while keeping surviving metadata', () async {
    final directory = await Directory.systemTemp.createTemp(
      'partial-index-loss-',
    );
    addTearDown(() => directory.delete(recursive: true));
    final storage = _History(directory);
    final local = LocalVault(directory: () async => directory);
    final store = CloudVaultStore(local);
    const password = 'Fixture password';
    final record = await store.attach(
      storage,
      topic.scope,
      setup: await local.prepare(password),
      password: password,
      initialProfile: CloudVaultProfile(
        name: 'Tresor',
        icon: 2,
        color: 0xffdcff37,
      ),
    );
    final before = await store.unlock(storage, record, password: password);
    final root = await before.createFolder('Archiv');
    final nested = await before.createFolder('Unterordner', parentId: root);
    await before.close();
    final original = storage.documents.first;
    storage.documents.removeRange(1, storage.documents.length);

    final recovered = await store.unlock(
      storage,
      record,
      password: password,
      confirmRecovery: (empty) async {
        expect(empty, isFalse);
        expect(storage.documents, [original]);
        return true;
      },
    );
    expect(recovered.tree.childrenOf(null).single.name, 'Archiv');
    expect(recovered.tree.entries[nested]?.parentId, root);
    expect(storage.documents.first, original);
    await recovered.close();

    final reopened = await store.unlock(
      storage,
      record,
      password: password,
      confirmRecovery: (_) async => throw StateError('Unexpected recovery'),
    );
    expect(reopened.tree.childrenOf(null).single.name, 'Archiv');
    await reopened.close();
  });

  test(
    'creates a vault on first use without a local support directory',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'cloud-first-use-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final support = Directory.fromUri(directory.uri.resolve('support/'));
      final local = LocalVault(directory: () async => support);
      final store = CloudVaultStore(local);
      const password = 'Fixture password';
      final setup = await local.prepare(password);
      expect(await support.exists(), isFalse);

      final record = await store.attach(
        _History(directory),
        topic.scope,
        setup: setup,
        password: password,
        initialProfile: CloudVaultProfile(
          name: 'Erster Tresor',
          icon: 0,
          color: 0xffdcff37,
        ),
      );

      expect((await store.list()).single.id, record.id);
    },
  );

  test(
    'registers a vault, migrates nested legacy folders and recovers on another device',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'cloud-vault-test-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final firstRoot = await directory.createTemp('first-');
      final secondRoot = await directory.createTemp('second-');
      final firstLocal = LocalVault(directory: () async => firstRoot);
      final secondLocal = LocalVault(directory: () async => secondRoot);
      final transport = _History(directory);
      const password = 'First fixture password';
      const secondPassword = 'Different fixture password';
      final setup = await firstLocal.prepare(password);
      await firstLocal.create(setup.wrapper);
      final legacy = await LocalCatalog.unlock(firstLocal, password);
      addTearDown(legacy.close);
      await legacy.createFolder('Alte Ablage');

      final first = CloudVaultStore(firstLocal);
      final record = await first.attach(
        transport,
        topic.scope,
        setup: setup,
        password: password,
        initialProfile: CloudVaultProfile(
          name: 'Dokumentensafe',
          icon: 2,
          color: 0xff68b5fc,
        ),
      );
      expect((await first.list()).single.id, record.id);
      await expectLater(
        first.unlock(transport, record, password: 'wrong'),
        throwsA(isA<TvlException>()),
      );
      final session = await first.unlock(transport, record, password: password);
      addTearDown(session.close);
      await session.migrateLegacy(legacy);
      await session.migrateLegacy(legacy);
      expect(session.tree.childrenOf(null).single.name, 'Alte Ablage');

      final recovery = await secondLocal.prepare(
        secondPassword,
        recoveryCode: setup.recoveryCode,
      );
      final second = CloudVaultStore(secondLocal);
      final recovered = await second.attach(
        transport,
        topic.scope,
        setup: recovery,
        password: secondPassword,
      );
      expect(recovered.name, record.name);
      final reopened = await second.unlock(
        transport,
        recovered,
        password: secondPassword,
      );
      addTearDown(reopened.close);
      expect(
        reopened.tree.childrenOf(null).single.id,
        session.tree.childrenOf(null).single.id,
      );
      expect(await firstLocal.exists(), isTrue);
    },
  );

  test(
    'a session creates topics only for roots and moves and copies trees',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'cloud-files-test-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final transport = _History(directory);
      final sodium = await LocalVault.openSodium();
      final key = TvlVaultCrypto(sodium).createMasterKey();
      addTearDown(key.dispose);
      final codec = CloudMetadataCodec(
        sodium,
        chatId: topic.scope.chatId,
        topicId: topic.topicId,
      );
      final sync = CloudSync(
        transport,
        topic,
        codec,
        directory: () async => directory,
      );
      final session = CloudVaultSession(transport, sync, codec, key);
      addTearDown(session.close);
      await session.saveProfile(
        CloudVaultProfile(name: 'Tresor', icon: 0, color: 0xffd4fa34),
      );
      final first = await session.createFolder('Bilder');
      final child = await session.createFolder('Reisen', parentId: first);
      final grandchild = await session.createFolder('Sommer', parentId: child);
      final second = await session.createFolder('Archiv');
      expect(transport.topics, hasLength(2));
      expect(transport.topics, ['Bilder', 'Archiv']);

      await session.move(child, parentId: second);
      expect(session.tree.breadcrumbs(grandchild).map((entry) => entry.name), [
        'Archiv',
        'Reisen',
        'Sommer',
      ]);
      final copy = await session.copy(child, parentId: first);
      expect(session.tree.entries[copy]!.id, isNot(child));
      expect(session.tree.childrenOf(copy).single.name, 'Sommer');
      expect(transport.topics, hasLength(2));

      await session.delete(second);
      expect(session.tree.entries[grandchild], isNull);
      expect(session.tree.entries[copy], isNotNull);

      final restored = CloudSync(
        transport,
        topic,
        codec,
        directory: () async => directory,
      );
      await restored.refresh(key);
      expect(restored.tree.profile!.name, 'Tresor');
      expect(restored.tree.entries[copy]!.name, 'Reisen');
    },
  );

  testWidgets('CloudFiles follows native forum topics', (tester) async {
    final directory = (await tester.runAsync(
      () => Directory.systemTemp.createTemp('cloud-topic-ui-'),
    ))!;
    addTearDown(() => directory.delete(recursive: true));
    final transport = _History(directory);
    final session = (await tester.runAsync(() async {
      final sodium = await LocalVault.openSodium();
      final key = TvlVaultCrypto(sodium).createMasterKey();
      final codec = CloudMetadataCodec(
        sodium,
        chatId: topic.scope.chatId,
        topicId: topic.topicId,
      );
      final sync = CloudSync(
        transport,
        topic,
        codec,
        directory: () async => directory,
      );
      final vault = CloudVaultSession(transport, sync, codec, key);
      key.dispose();
      await vault.saveProfile(
        CloudVaultProfile(name: 'Tresor', icon: 0, color: 0xffdcff37),
      );
      await transport.createTopic(topic.scope, 'Leere Ablage');
      await transport.createTopic(topic.scope, '_backend');
      await vault.refresh();
      return vault;
    }))!;
    addTearDown(session.close);
    await tester.pumpWidget(
      MaterialApp(
        theme: cloudTheme(),
        home: Scaffold(
          body: CloudFiles(
            session: session,
            record: const CloudVaultRecord(
              id: 'fixture',
              topic: topic,
              name: 'Tresor',
              icon: 0,
              color: 0xffdcff37,
            ),
            local: const LocalVault(),
            onBack: () {},
            onLock: () {},
            onEdit: () {},
            connected: true,
          ),
        ),
      ),
    );
    expect(find.text('Leere Ablage'), findsOneWidget);
    expect(find.text('_backend'), findsNothing);
    final root = session.tree.childrenOf(null).single;
    final ref = (scope: topic.scope, topicId: root.topicId!);

    await tester.runAsync(() async {
      await session.createFolder('Unterordner', parentId: root.id);
      await session.rename(root.id, 'In Tevelum benannt');
      expect((await transport.inspectTopic(ref)).name, 'In Tevelum benannt');
      expect(transport.topics, hasLength(2));
      await transport.renameTopic(ref, 'In Telegram benannt');
      transport.omittedTopic = ref.topicId;
      await session.refresh();
    });
    await tester.pump();
    expect(find.text('In Telegram benannt'), findsOneWidget);
    expect(session.tree.entries[root.id]!.topicId, ref.topicId);
    await tester.tap(find.text('In Telegram benannt'));
    await tester.pumpAndSettle();
    expect(find.text('Unterordner'), findsOneWidget);

    await tester.runAsync(() async {
      await transport.renameTopic(ref, '_backend');
      await session.refresh();
    });
    await tester.pumpAndSettle();
    expect(find.text('Unterordner'), findsNothing);
    await tester.runAsync(() async {
      await transport.renameTopic(ref, 'In Telegram benannt');
      await session.refresh();
    });
    await tester.pumpAndSettle();
    expect(find.text('In Telegram benannt'), findsOneWidget);

    await tester.runAsync(() async {
      transport._additionalTopics.removeWhere((item) => item.ref == ref);
      await session.refresh();
    });
    await tester.pumpAndSettle();
    expect(find.text('In Telegram benannt'), findsNothing);
    expect(find.text('Unterordner'), findsNothing);
    expect(session.tree.entries, contains(root.id));
    expect(transport.topics, hasLength(2));
  });

  test(
    'offline restart lists the catalog and replays trash and copy once',
    () async {
      final fixture = await _offlineFixture();
      final online = await fixture.open();
      addTearDown(online.close);
      final root = await online.createFolder('Documents');
      final destination = await online.createFolder(
        'Copy here',
        parentId: root,
      );
      final discarded = await online.createFolder('Old folder', parentId: root);
      final CloudFile payload = (
        topicId: online.tree.entries[root]!.topicId!,
        manifestMessageId: 1234,
        thumbnailMessageId: null,
        size: 12,
        mimeType: 'application/pdf',
        addedAt: DateTime.utc(2026),
      );
      final original = await online.addFile(
        'Original.pdf',
        payload,
        parentId: root,
      );
      final before = fixture.storage.documents.last.ref.messageId;
      await online.close();

      fixture.storage.downloads.clear();
      final offline = await fixture.open(offline: true);
      addTearDown(offline.close);
      expect(offline.tree.entries[original]?.file, payload);
      expect(offline.tree.breadcrumbs(discarded).map((entry) => entry.name), [
        'Documents',
        'Old folder',
      ]);
      await offline.copyMany([original], parentId: destination);
      await offline.trashMany([discarded]);
      expect(offline.pendingCount, 2);
      expect(fixture.storage.downloads, isEmpty);
      expect(fixture.storage.documents.last.ref.messageId, before);
      await offline.close();

      final restarted = await fixture.open(offline: true);
      addTearDown(restarted.close);
      expect(restarted.pendingCount, 2);
      restarted.bindStorage(fixture.storage);
      await restarted.refresh();
      expect(restarted.pendingCount, 0);
      final copied = restarted.tree.visibleChildrenOf(destination).single;
      expect(copied.id, isNot(original));
      expect(copied.file, payload);
      expect(restarted.tree.isTrashed(discarded), isTrue);
      expect(fixture.storage.downloads, isNotEmpty);
      expect(fixture.storage.downloads, everyElement(greaterThan(before)));

      final sent = fixture.storage.documents.length;
      await restarted.refresh();
      expect(fixture.storage.documents.length, sent);
      expect(
        restarted.tree.visibleChildrenOf(destination).single.id,
        copied.id,
      );
    },
  );

  test(
    'an offline move detects a newer remote revision and can be retried',
    () async {
      final fixture = await _offlineFixture();
      final online = await fixture.open();
      addTearDown(online.close);
      final root = await online.createFolder('Root');
      final source = await online.createFolder('Source', parentId: root);
      final target = await online.createFolder('Target', parentId: root);
      await online.close();

      final offline = await fixture.open(offline: true);
      addTearDown(offline.close);
      await offline.moveMany([source], parentId: target);
      expect(offline.pendingCount, 1);
      await offline.close();

      final remoteStore = CloudVaultStore(
        LocalVault(
          directory: () async =>
              Directory.fromUri(fixture.directory.uri.resolve('other/')),
        ),
      );
      final remoteRecord = await remoteStore.attach(
        fixture.storage,
        topic.scope,
        setup: fixture.setup,
        password: _offlinePassword,
      );
      final other = await remoteStore.unlock(
        fixture.storage,
        remoteRecord,
        password: _offlinePassword,
      );
      addTearDown(other.close);
      await other.rename(source, 'Source from other device');
      await other.close();

      final restarted = await fixture.open(offline: true);
      addTearDown(restarted.close);
      restarted.bindStorage(fixture.storage);
      await restarted.refresh();
      expect(restarted.tree.entries[source]?.name, 'Source from other device');
      expect(restarted.tree.entries[source]?.parentId, root);
      expect(restarted.pendingCount, 0);
      final conflict = restarted.queuedConflicts.single;
      await restarted.retryQueued(conflict.id);
      await restarted.refresh();
      expect(restarted.conflictCount, 0);
      expect(restarted.tree.entries[source]?.parentId, target);
      expect(restarted.tree.entries[source]?.name, 'Source from other device');
    },
  );

  test(
    'a lost send receipt does not duplicate queued operations on restart',
    () async {
      final fixture = await _offlineFixture();
      final online = await fixture.open();
      addTearDown(online.close);
      final root = await online.createFolder('Root');
      final source = await online.createFolder('Copy me', parentId: root);
      final target = await online.createFolder('Copy here', parentId: root);
      await online.close();

      final offline = await fixture.open(offline: true);
      addTearDown(offline.close);
      await offline.copyMany([source], parentId: target);
      final count = fixture.storage.documents.length;
      offline.bindStorage(fixture.storage);
      fixture.storage.loseNextReceipt = true;
      try {
        await offline.refresh();
      } on StorageTransportException catch (error) {
        expect(error.problem, StorageTransportProblem.outcomeUnknown);
      }
      expect(fixture.storage.documents.length, count + 1);
      final outgoing = Directory.fromUri(
        fixture.directory.uri.resolve(
          'device/tevelum-cloud-pending/1--100123-3/',
        ),
      );
      expect(await outgoing.list().length, 1);
      await offline.close();

      final restarted = await fixture.open(offline: true);
      addTearDown(restarted.close);
      restarted.bindStorage(fixture.storage);
      await restarted.refresh();
      expect(fixture.storage.documents.length, count + 1);
      expect(await outgoing.list().isEmpty, isTrue);
      expect(restarted.pendingCount, 0);
      expect(restarted.tree.visibleChildrenOf(target).single.name, 'Copy me');
    },
  );

  test(
    'prepared offline upload survives restart after source removal',
    () async {
      final fixture = await _offlineFixture();
      final online = await fixture.open();
      addTearDown(online.close);
      final parent = await online.createFolder('Uploads');
      await online.close();

      const contents = 'Prepared synthetic upload';
      final source = await File.fromUri(
        fixture.directory.uri.resolve('offline.txt'),
      ).writeAsString(contents);
      final offline = await fixture.open(offline: true);
      addTearDown(offline.close);
      await offline.upload(
        parentId: parent,
        fragmentBytes: 1024,
        path: source.path,
      );
      expect(offline.pendingCount, 1);
      expect(offline.tree.visibleChildrenOf(parent), isEmpty);
      await source.delete();
      await offline.close();

      final restarted = await fixture.open(offline: true);
      addTearDown(restarted.close);
      expect(restarted.pendingCount, 1);
      restarted.bindStorage(fixture.storage);
      await restarted.refresh();
      expect(restarted.pendingCount, 0);
      expect(restarted.conflictCount, 0);
      final file = restarted.tree.visibleChildrenOf(parent).single;
      expect(file.name, 'offline.txt');
      expect(file.file?.size, utf8.encode(contents).length);
      expect(
        fixture.storage.documents.where((doc) => doc.name.endsWith('.tvlf')),
        hasLength(1),
      );
      expect(
        fixture.storage.documents.where((doc) => doc.name.endsWith('.tvlm')),
        hasLength(1),
      );
    },
  );

  test('a missing history result keeps the verified local tree', () async {
    final fixture = await _offlineFixture();
    final session = await fixture.open();
    addTearDown(session.close);
    final folder = await session.createFolder('Keep this');
    final omitted = session.tree.revisionOf(folder)!;
    final before = fixture.storage.documents.length;
    fixture.storage.omittedMetadata = omitted;

    var reportedLoss = false;
    session.onHistoryLoss = () => reportedLoss = true;
    try {
      await session.refresh();
    } on StorageTransportException catch (error) {
      expect(error.problem, StorageTransportProblem.unavailable);
    }
    expect(reportedLoss, isFalse);
    expect(session.tree.entries[folder]?.name, 'Keep this');
    expect(fixture.storage.documents.length, before);
    await session.close();

    final restarted = await fixture.open(offline: true);
    addTearDown(restarted.close);
    expect(restarted.tree.entries[folder]?.name, 'Keep this');
  });

  test(
    'keeps a Telegram original unless its verified conversion was approved for deletion',
    () async {
      final fixture = await _offlineFixture();
      const channel = MethodChannel('plugins.flutter.io/path_provider');
      final messenger = binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        expect(call.method, 'getTemporaryDirectory');
        return fixture.directory.path;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final session = await fixture.open(discoverDirectFiles: true);
      addTearDown(session.close);
      final root = await session.createFolder('External');
      final ref = (
        scope: topic.scope,
        topicId: session.tree.entries[root]!.topicId!,
      );
      for (final confirmed in [false, true]) {
        final source = File('${fixture.directory.path}/sample-$confirmed.txt');
        await source.writeAsString('Synthetic Telegram document');
        final original = await (await fixture.storage.sendDocument(
          ref,
          source,
        )).confirmed;
        fixture.storage.downloads.clear();
        await session.refresh();
        expect(
          fixture.storage.downloads,
          isNot(contains(original.ref.messageId)),
        );
        final entry = session.tree
            .childrenOf(root)
            .singleWhere(
              (item) => item.file?.manifestMessageId == original.ref.messageId,
            );
        expect(entry.directKind, CloudDirectKind.plain);
        await session.encryptDirect(entry.id, deleteOriginal: confirmed);
        final encrypted = session.tree.entries[entry.id]!;
        expect(encrypted.directKind, isNull);
        expect(
          fixture.storage.documents.any(
            (document) => document.ref == original.ref,
          ),
          !confirmed,
        );
        final restored = await session.restore(encrypted.file!);
        addTearDown(() => restored.directory.delete(recursive: true));
        expect(
          await restored.files.single.readAsString(),
          'Synthetic Telegram document',
        );
      }
      final removable = File('${fixture.directory.path}/remote-deletion.txt');
      await removable.writeAsString('Synthetic Telegram document');
      final remote = await (await fixture.storage.sendDocument(
        ref,
        removable,
      )).confirmed;
      await session.refresh();
      final imported = session.tree
          .childrenOf(root)
          .singleWhere(
            (entry) => entry.file?.manifestMessageId == remote.ref.messageId,
          );
      fixture.storage.documents.remove(remote);
      final updated = session.updates.firstWhere(
        (_) =>
            session.tree.entries[imported.id]?.directKind ==
            CloudDirectKind.unreadable,
      );
      fixture.storage.events.add((
        kind: StorageChangeKind.removed,
        scope: ref.scope,
        topicId: null,
        messageId: remote.ref.messageId,
      ));
      await updated.timeout(const Duration(seconds: 5));
    },
  );

  test(
    'restores nested and trashed folders on a new device after total index loss',
    () async {
      final fixture = await _offlineFixture();
      final first = await fixture.open();
      final root = await first.createFolder('Snapshot root');
      final nested = await first.createFolder('Virtual', parentId: root);
      final trash = await first.createFolder('Archived', parentId: nested);
      await first.trashMany([trash]);
      await first.createSnapshot();
      await first.createSnapshot();
      await first.close();

      // The complete metadata topic is gone; both independent snapshot chains
      // and the user topics remain unchanged on Telegram.
      fixture.storage.documents.removeWhere(
        (document) => document.ref.topic == topic,
      );
      fixture.storage.metadataDeleted = true;
      final local = LocalVault(
        directory: () async =>
            Directory.fromUri(fixture.directory.uri.resolve('device/')),
      );
      final store = CloudVaultStore(local);
      final old = (await store.list()).single;
      CloudVaultRecord? replacement;
      final recovered = await store.unlock(
        fixture.storage,
        old,
        password: _offlinePassword,
        confirmRecovery: (empty) async {
          expect(empty, isFalse);
          return true;
        },
        onRecovered: (record) => replacement = record,
      );
      addTearDown(recovered.close);
      expect(replacement?.topic, isNot(old.topic));
      expect(recovered.tree.entries[nested]?.parentId, root);
      expect(recovered.tree.entries[trash]?.trashed, isTrue);

      final cold = CloudVaultStore(
        LocalVault(
          directory: () async =>
              Directory.fromUri(fixture.directory.uri.resolve('cold/')),
        ),
      );
      final attached = await cold.attach(
        fixture.storage,
        topic.scope,
        setup: fixture.setup,
        password: _offlinePassword,
      );
      final offline = await cold.unlock(
        null,
        attached,
        password: _offlinePassword,
      );
      addTearDown(offline.close);
      expect(offline.tree.entries[nested]?.parentId, root);
      expect(offline.tree.entries[trash]?.trashed, isTrue);
    },
  );

  test(
    'recovers paginated history and fetches only new metadata on refresh',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'cloud-sync-test-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final transport = _History(directory);
      final sodium = await LocalVault.openSodium();
      final key = TvlVaultCrypto(sodium).createMasterKey();
      addTearDown(key.dispose);
      final codec = CloudMetadataCodec(
        sodium,
        chatId: topic.scope.chatId,
        topicId: topic.topicId,
      );
      final first = CloudSync(
        transport,
        topic,
        codec,
        directory: () async => directory,
      );
      final second = CloudSync(
        transport,
        topic,
        codec,
        directory: () async => directory,
      );

      await first.publish(key, operationA, [
        CloudEdit.put(const CloudEntry(id: rootId, name: 'Bilder', topicId: 5)),
      ]);
      await second.refresh(key);
      expect(second.tree.entries[rootId]!.name, 'Bilder');

      await first.publish(key, operationB, [
        CloudEdit.put(
          const CloudEntry(id: rootId, name: 'Fotos', topicId: 5),
          expected: first.tree.revisionOf(rootId),
        ),
      ]);
      transport.downloads.clear();
      await second.refresh(key);
      expect(second.tree.entries[rootId]!.name, 'Fotos');
      expect(transport.downloads, [2]);
      expect(transport.releases, transport.allDownloads);

      final restored = CloudSync(
        transport,
        topic,
        codec,
        directory: () async => directory,
      );
      await restored.refresh(key);
      expect(restored.tree.entries[rootId]!.name, 'Fotos');

      await first.publish(key, operationB, [
        CloudEdit.put(
          const CloudEntry(id: rootId, name: 'Fotos', topicId: 5),
          expected: 1,
        ),
      ]);
      expect(transport.documents, hasLength(2));
    },
  );
}

const _offlinePassword = 'Offline fixture password';

Future<
  ({
    Directory directory,
    _History storage,
    VaultSetup setup,
    Future<CloudVaultSession> Function({bool offline, bool discoverDirectFiles})
    open,
  })
>
_offlineFixture() async {
  final directory = await Directory.systemTemp.createTemp('cloud-offline-');
  addTearDown(() => directory.delete(recursive: true));
  final local = LocalVault(
    directory: () async => Directory.fromUri(directory.uri.resolve('device/')),
  );
  final storage = _History(directory);
  addTearDown(storage.events.close);
  final setup = await local.prepare(_offlinePassword);
  final store = CloudVaultStore(local);
  final record = await store.attach(
    storage,
    topic.scope,
    setup: setup,
    password: _offlinePassword,
    initialProfile: CloudVaultProfile(
      name: 'Offline',
      icon: 0,
      color: 0xffdcff37,
    ),
  );
  return (
    directory: directory,
    storage: storage,
    setup: setup,
    open: ({bool offline = false, bool discoverDirectFiles = false}) =>
        store.unlock(
          offline ? null : storage,
          record,
          password: _offlinePassword,
          discoverDirectFiles: discoverDirectFiles,
        ),
  );
}

final class _History
    implements
        StorageTransport,
        CloudMetadataHistory,
        StorageTopicLookup,
        TransferJournalHistory,
        ExternalStorageDocuments {
  _History(this.directory);

  final Directory directory;
  final events = StreamController<StorageChange>.broadcast();
  final documents = <StorageDocument>[];
  final downloads = <int>[];
  final allDownloads = <int>[];
  final releases = <int>[];
  final topics = <String>[];
  final _additionalTopics = <StorageTopic>[];
  int? omittedTopic;
  int? omittedMetadata;
  bool metadataDeleted = false;
  bool loseNextReceipt = false;
  StorageTransportProblem? historyFailure;
  int _nextMessageId = 0;

  @override
  Stream<StorageChange> changes(StorageScope scope) => events.stream;

  @override
  Future<StorageGroup> inspectGroup(StorageScope scope) async => StorageGroup(
    scope: scope,
    title: 'Fixture',
    memberCount: 1,
    autoDelete: Duration.zero,
    canSendDocuments: true,
    canCreateTopics: true,
    canManageTopics: true,
    canDeleteMessages: true,
  );

  @override
  Future<StoragePage<StorageTopic, StorageTopicCursor>> listTopics(
    StorageScope scope, {
    StorageTopicCursor? cursor,
  }) async => StoragePage([
    if (!metadataDeleted)
      const StorageTopic(
        ref: topic,
        name: CloudVaultStore.metadataTopic,
        isGeneral: false,
        isClosed: false,
        isHidden: false,
        isOwned: true,
      ),
    ..._additionalTopics.where((item) => item.ref.topicId != omittedTopic),
  ], null);

  @override
  Future<StorageTopic> inspectTopic(StorageTopicRef ref) async =>
      _additionalTopics.where((item) => item.ref == ref).firstOrNull ??
      (throw const StorageTransportException(StorageTransportProblem.notFound));

  @override
  Future<void> renameTopic(StorageTopicRef ref, String name) async {
    final previous = await inspectTopic(ref);
    _additionalTopics[_additionalTopics.indexOf(previous)] = StorageTopic(
      ref: ref,
      name: name,
      isGeneral: previous.isGeneral,
      isClosed: previous.isClosed,
      isHidden: previous.isHidden,
      isOwned: previous.isOwned,
    );
  }

  @override
  Future<StorageTopic> createTopic(StorageScope scope, String name) async {
    topics.add(name);
    final created = StorageTopic(
      ref: (scope: scope, topicId: topics.length + 5),
      name: name,
      isGeneral: false,
      isClosed: false,
      isHidden: false,
      isOwned: true,
    );
    _additionalTopics.add(created);
    return created;
  }

  @override
  Future<StoragePage<StorageDocument, int>> listMetadata(
    StorageTopicRef ref, {
    int? before,
  }) async {
    if (historyFailure case final problem?) {
      throw StorageTransportException(problem);
    }
    if (metadataDeleted && ref == topic) {
      throw const StorageTransportException(StorageTransportProblem.notFound);
    }
    return _history(
      ref,
      before,
      (document) =>
          document.ref.messageId != omittedMetadata &&
          CloudMetadataCodec.operationFromFilename(document.name) != null,
    );
  }

  @override
  Future<StoragePage<StorageDocument, int>> listTransferJournal(
    StorageTopicRef ref, {
    int? before,
  }) async =>
      _history(ref, before, (document) => document.name.endsWith('.tvlo'));

  StoragePage<StorageDocument, int> _history(
    StorageTopicRef ref,
    int? before,
    bool Function(StorageDocument) match,
  ) {
    final document = documents.reversed
        .where(
          (document) =>
              document.ref.topic == ref &&
              (before == null || document.ref.messageId < before) &&
              match(document),
        )
        .firstOrNull;
    return document == null
        ? const StoragePage([], null)
        : StoragePage([document], document.ref.messageId);
  }

  @override
  Future<StorageDocument> inspectDocument(
    StorageDocumentRef ref, {
    bool includeNonstandardName = false,
  }) async =>
      documents.where((document) => document.ref == ref).firstOrNull ??
      (throw const StorageTransportException(StorageTransportProblem.notFound));

  @override
  Future<StoragePage<StorageDocument, int>> listDocuments(
    StorageTopicRef ref, {
    int? cursor,
    String? fileName,
    bool includeNonstandardNames = false,
  }) async => StoragePage(
    documents
        .where(
          (document) =>
              document.ref.topic == ref &&
              (fileName == null || document.name == fileName),
        )
        .toList(),
    null,
  );

  @override
  Future<StorageSendReceipt> sendDocument(
    StorageTopicRef ref,
    File staged,
  ) async {
    final id = ++_nextMessageId;
    final document = StorageDocument(
      ref: (topic: ref, messageId: id),
      name: staged.uri.pathSegments.last,
      size: await staged.length(),
      remoteIdentity: 'file-$id',
      sentAt: DateTime.utc(2026),
    );
    await staged.copy('${directory.path}/$id');
    documents.add(document);
    if (loseNextReceipt) {
      loseNextReceipt = false;
      throw const StorageTransportException(
        StorageTransportProblem.outcomeUnknown,
      );
    }
    return StorageSendReceipt(
      null,
      Future.value(document),
      alreadyConfirmed: document,
    );
  }

  @override
  Future<File> downloadDocument(
    StorageDocumentRef ref, {
    bool includeNonstandardName = false,
  }) async {
    downloads.add(ref.messageId);
    allDownloads.add(ref.messageId);
    return File('${directory.path}/${ref.messageId}');
  }

  @override
  Future<void> releaseDownloadedDocument(StorageDocumentRef ref) async {
    releases.add(ref.messageId);
  }

  @override
  Future<void> deleteExternalDocument(
    StorageDocumentRef ref, {
    required bool confirmed,
    required String expectedName,
    required int expectedSize,
    required String expectedRemoteIdentity,
  }) async {
    final found = await inspectDocument(ref, includeNonstandardName: true);
    if (!confirmed ||
        found.name != expectedName ||
        found.size != expectedSize) {
      throw const StorageTransportException(StorageTransportProblem.forbidden);
    }
    documents.remove(found);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
