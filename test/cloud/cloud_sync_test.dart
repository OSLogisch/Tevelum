@TestOn('linux')
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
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
      expect(transport.topics, isNot(contains('Bilder')));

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

final class _History implements StorageTransport, CloudMetadataHistory {
  _History(this.directory);

  final Directory directory;
  final documents = <StorageDocument>[];
  final downloads = <int>[];
  final allDownloads = <int>[];
  final releases = <int>[];
  final topics = <String>[];
  final _additionalTopics = <StorageTopic>[];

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
    const StorageTopic(
      ref: topic,
      name: CloudVaultStore.metadataTopic,
      isGeneral: false,
      isClosed: false,
      isHidden: false,
      isOwned: true,
    ),
    ..._additionalTopics,
  ], null);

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
    expect(ref, topic);
    final candidates = documents.reversed.where(
      (document) => before == null || document.ref.messageId < before,
    );
    if (candidates.isEmpty) return const StoragePage([], null);
    final document = candidates.first;
    return StoragePage([document], document.ref.messageId);
  }

  @override
  Future<StorageSendReceipt> sendDocument(
    StorageTopicRef ref,
    File staged,
  ) async {
    final id = documents.length + 1;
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
