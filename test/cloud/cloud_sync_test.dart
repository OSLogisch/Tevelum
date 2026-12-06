@TestOn('linux')
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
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
    await before.createFolder('Archiv');
    await before.close();
    final original = storage.documents.first;
    storage.documents.removeLast();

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

final class _History
    implements StorageTransport, CloudMetadataHistory, StorageTopicLookup {
  _History(this.directory);

  final Directory directory;
  final documents = <StorageDocument>[];
  final downloads = <int>[];
  final allDownloads = <int>[];
  final releases = <int>[];
  final topics = <String>[];
  final _additionalTopics = <StorageTopic>[];
  int? omittedTopic;
  bool metadataDeleted = false;
  StorageTransportProblem? historyFailure;
  int _nextMessageId = 0;

  @override
  Stream<StorageChange> changes(StorageScope scope) => const Stream.empty();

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
    final candidates = documents.reversed.where(
      (document) =>
          document.ref.topic == ref &&
          (before == null || document.ref.messageId < before),
    );
    if (candidates.isEmpty) return const StoragePage([], null);
    final document = candidates.first;
    return StoragePage([document], document.ref.messageId);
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
    documents.where((document) => document.ref.topic == ref).toList(),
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
      sentAt: DateTime.utc(2026),
    );
    await staged.copy('${directory.path}/$id');
    documents.add(document);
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
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
