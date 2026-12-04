@TestOn('linux')
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:tevelum/adapters/platform/document_sources.dart';
import 'package:tevelum/services/forum_archive_operations.dart';
import 'package:tevelum/services/forum_folders.dart';
import 'package:tevelum/services/forum_folder_session.dart';
import 'package:tevelum/services/local_catalog.dart';
import 'package:tevelum/services/local_vault.dart';
import 'package:tevelum/services/remote_transfer_journal.dart';
import 'package:tevelum/services/storage_transport.dart';
import 'package:tevelum/services/telegram_direct_files.dart';
import 'package:tevelum/services/telegram_upload_jobs.dart';
import 'package:tevelum/services/upload_coordinator.dart';
import 'package:tvl_core/tvl_core.dart';

const _topic = (scope: (accountId: 7, chatId: -100123), topicId: 3);
const _id = '87654321876543218765432187654321';
const _password = 'synthetic transfer password';
final _plan = UploadPlan(
  fileId: _id,
  sourceRef: '/private/original',
  sourceFingerprint: '1' * 64,
  target: _topic,
  fragmentCount: 1,
  sourceBytes: 3,
  modifiedEpochMs: 0,
  fragmentBytes: 1024,
  compressionMode: TvlCompressionMode.off,
);
UploadPart part(String digit) => UploadPart(1, (
  path: '/private/stage',
  storedBytes: 85,
  containerHash: digit * 64,
  plaintextBytes: 3,
  plaintextHash: '3' * 64,
  compression: TvlCompression.raw,
));

void main() {
  test(
    'elects the first ordered claim and mirrors confirmation to a fresh device',
    () async {
      final sodium = await LocalVault.openSodium();
      final codec = TvlCodec(sodium, LocalVault.sodiumLibrary());
      final key = TvlVaultCrypto(sodium).createMasterKey();
      addTearDown(key.dispose);
      final store = _Store();
      RemoteTransferJournal device() =>
          RemoteTransferJournal(_topic, store, codec, sodium, key);
      final a = device();
      final b = device();
      await a.start(_plan, 'private-name.bin', archive: false);
      await b.refresh();
      final claims = await Future.wait([
        a.claim(_id, part('2')),
        b.claim(_id, part('4')),
      ]);
      expect(claims.whereType<int>(), hasLength(1));
      expect(a.jobs[_id]!.active!.part.artifact.containerHash, '2' * 64);
      expect(b.jobs[_id]!.active!.part.artifact.containerHash, '2' * 64);
      expect(await b.cancel(_id), isFalse);
      await a.confirm(_id, claims.first!, 123);
      final fresh = device();
      await fresh.refresh();
      expect(fresh.jobs[_id]!.confirmed.single.confirmedMessageId, 123);
      expect(fresh.jobs[_id]!.plan.sourceRef, 'document:private-name.bin');
      expect(fresh.jobs[_id]!.active, isNull);
      expect(await fresh.cancel(_id), isTrue);
      expect(await a.claim(_id, UploadPart(2, part('4').artifact)), isNull);
      for (final entry in store.entries) {
        expect(
          String.fromCharCodes(entry.bytes),
          isNot(contains('private-name.bin')),
        );
        expect(String.fromCharCodes(entry.bytes), isNot(contains('/private/')));
      }
    },
  );

  test(
    'only a definitive rejection opens another slot after the shared deadline',
    () async {
      final sodium = await LocalVault.openSodium();
      final codec = TvlCodec(sodium, LocalVault.sodiumLibrary());
      final key = TvlVaultCrypto(sodium).createMasterKey();
      addTearDown(key.dispose);
      final store = _Store();
      final first = RemoteTransferJournal(_topic, store, codec, sodium, key);
      await first.start(_plan, 'source.bin', archive: false);
      final ticket = (await first.claim(_id, part('2')))!;
      final deadline = DateTime.utc(2026, 12, 6);
      await first.reject(_id, ticket, deadline);
      final next = RemoteTransferJournal(_topic, store, codec, sodium, key);
      await next.refresh();
      expect(next.jobs[_id]!.retryAt, deadline);
      expect(
        await next.claim(
          _id,
          part('4'),
          now: deadline.subtract(const Duration(milliseconds: 1)),
        ),
        isNull,
      );
      final retried = await next.claim(_id, part('4'), now: deadline);
      expect(retried, greaterThan(ticket));
      expect(next.jobs[_id]!.active!.part.artifact.containerHash, '4' * 64);
    },
  );

  test(
    'corrupt or foreign envelopes cannot produce a dispatch ticket',
    () async {
      final sodium = await LocalVault.openSodium();
      final codec = TvlCodec(sodium, LocalVault.sodiumLibrary());
      final vault = TvlVaultCrypto(sodium);
      final key = vault.createMasterKey();
      final foreign = vault.createMasterKey();
      addTearDown(key.dispose);
      addTearDown(foreign.dispose);
      final store = _Store();
      await RemoteTransferJournal(
        _topic,
        store,
        codec,
        sodium,
        key,
      ).start(_plan, 'source.bin', archive: false);
      final other = RemoteTransferJournal(
        _topic,
        store,
        codec,
        sodium,
        foreign,
      );
      await other.refresh();
      expect(other.jobs, isEmpty);
      store.entries.single.bytes.last ^= 1;
      final damaged = RemoteTransferJournal(_topic, store, codec, sodium, key);
      await expectLater(
        damaged.refresh(),
        throwsA(isA<StorageTransportException>()),
      );
      expect(damaged.jobs, isEmpty);
    },
  );

  test(
    'a second installation recovers a lost acknowledgement and reuses the verified fragment',
    () async {
      final temporary = await Directory.systemTemp.createTemp(
        'remote-transfer-',
      );
      addTearDown(() => temporary.delete(recursive: true));
      final rootA = await temporary.createTemp('a-');
      final rootB = await temporary.createTemp('b-');
      final server = await temporary.createTemp('server-');
      final vaultA = LocalVault(directory: () async => rootA);
      final vaultB = LocalVault(directory: () async => rootB);
      final setup = await vaultA.prepare(_password);
      await vaultA.create(setup.wrapper);
      await vaultB.create(setup.wrapper);
      final path = await File(
        '${temporary.path}/fixture.bin',
      ).writeAsBytes([1, 2, 3]);
      final transport = _Transport(server);
      final begun = await TelegramUploadJobs(vaultA, transport).start(
        password: _password,
        source: path.path,
        topic: _topic,
        effectiveFragmentBytes: 1024,
      );
      expect(begun.status, UploadResult.uncertain);
      final jobsB = TelegramUploadJobs(vaultB, transport);
      final blocked = await jobsB.cancel(
        password: _password,
        topic: _topic,
        fileId: begun.fileId,
      );
      expect(blocked.status, UploadResult.conflict);
      expect(transport.removed, isEmpty);
      final recovered = await jobsB.resumePending(
        password: _password,
        topic: _topic,
      );
      expect(recovered, (
        fileId: begun.fileId,
        status: UploadResult.needsSource,
      ));
      expect(transport.media, ['${begun.fileId}_000001.tvlf']);
      final unchanged = FileDocumentSource(path, 'fixture.bin', 3);
      final finished = await jobsB.resume(
        password: _password,
        topic: _topic,
        fileId: begun.fileId,
        document: unchanged,
      );
      expect(finished.status, UploadResult.done);
      expect(transport.media, [
        '${begun.fileId}_000001.tvlf',
        '${begun.fileId}.tvlm',
      ]);
      transport.pause = true;
      final paused = await TelegramUploadJobs(vaultA, transport).start(
        password: _password,
        source: path.path,
        topic: _topic,
        effectiveFragmentBytes: 1024,
      );
      expect(paused.status, UploadResult.paused);
      final cancelled = await jobsB.cancel(
        password: _password,
        topic: _topic,
        fileId: paused.fileId,
      );
      expect(cancelled.status, UploadResult.cancelled);
      expect(transport.removed, ['${paused.fileId}_000001.tvlf']);
      expect(await jobsB.pending(password: _password, topic: _topic), isEmpty);
      expect(
        await TelegramUploadJobs(
          vaultA,
          transport,
        ).resumePending(password: _password, topic: _topic),
        isNull,
      );
      expect(await path.readAsBytes(), [1, 2, 3]);
    },
  );

  test(
    'migrates a legacy upload with an accepted receipt missing, then resumes on a second installation',
    () async {
      final root = await Directory.systemTemp.createTemp('legacy-migration-');
      addTearDown(() => root.delete(recursive: true));
      final folderA = await root.createTemp('first-');
      final folderB = await root.createTemp('second-');
      final first = LocalVault(directory: () async => folderA);
      final second = LocalVault(directory: () async => folderB);
      final setup = await first.prepare(_password);
      await first.create(setup.wrapper);
      await second.create(setup.wrapper);
      final source = await File(
        '${root.path}/legacy.bin',
      ).writeAsBytes(List.filled(1400, 42));
      final storage = _Transport(await root.createTemp('server-'));
      final legacy = await TelegramUploadJobs(first, _LegacyTransport(storage))
          .start(
            password: _password,
            source: source.path,
            topic: _topic,
            effectiveFragmentBytes: 1024,
          );
      expect(legacy.status, UploadResult.uncertain);
      final accepted = storage.documents.values.single;
      storage.documents.remove(accepted.ref);
      final jobs = TelegramUploadJobs(first, storage);
      expect(
        (await jobs.resume(
          password: _password,
          topic: _topic,
          fileId: legacy.fileId,
        )).status,
        UploadResult.uncertain,
      );
      expect(storage.media, [accepted.name]);
      storage.documents[accepted.ref] = accepted;
      storage.pause = true;
      final migrated = await jobs.resume(
        password: _password,
        topic: _topic,
        fileId: legacy.fileId,
      );
      expect(migrated.status, UploadResult.paused);
      final finished = await TelegramUploadJobs(second, storage).resume(
        password: _password,
        topic: _topic,
        fileId: legacy.fileId,
        document: FileDocumentSource(
          source,
          'legacy.bin',
          await source.length(),
        ),
      );
      expect(finished.status, UploadResult.done);
      expect(
        storage.media.where((name) => name == accepted.name),
        hasLength(1),
      );
      expect(storage.media.last, '${legacy.fileId}.tvlm');
    },
  );

  test(
    'raw copy is idempotent across installations and never repeats an uncertain dispatch',
    () async {
      final root = await Directory.systemTemp.createTemp('raw-copy-');
      addTearDown(() => root.delete(recursive: true));
      final folderA = await root.createTemp('first-');
      final folderB = await root.createTemp('second-');
      final first = LocalVault(directory: () async => folderA);
      final second = LocalVault(directory: () async => folderB);
      final setup = await first.prepare(_password);
      await first.create(setup.wrapper);
      await second.create(setup.wrapper);
      final transport = _Transport(await root.createTemp('server-'));
      final source = _doc(
        (scope: _topic.scope, topicId: 8),
        100,
        'ordinary.pdf',
        5,
      );
      Future<StorageDocument> copy(
        LocalVault vault,
        String id,
        StorageDocument? doc,
      ) => TelegramUploadJobs(vault, transport).copyDirect(
        password: _password,
        topic: _topic,
        id: id,
        sourceRef: source.ref,
        source: doc,
      );
      final unresolved = 'a' * 32;
      await expectLater(
        copy(first, unresolved, source),
        throwsA(isA<StorageTransportException>()),
      );
      await expectLater(
        copy(second, unresolved, source),
        throwsA(isA<StorageTransportException>()),
      );
      expect(transport.reuses, 1);
      final saved = await copy(first, _id, source);
      final recovered = await copy(second, _id, null);
      expect(recovered.ref, saved.ref);
      expect(recovered.name, source.name);
      expect(transport.reuses, 2);
      expect(transport.removed, isEmpty);
    },
  );

  test(
    'moves direct media with its folder metadata and restores and purges only the selected revision',
    () async {
      final root = await Directory.systemTemp.createTemp('direct-forum-');
      addTearDown(() => root.delete(recursive: true));
      final folder = await root.createTemp('vault-');
      final vault = LocalVault(directory: () async => folder);
      await vault.create((await vault.prepare(_password)).wrapper);
      final catalog = await LocalCatalog.unlock(vault, _password);
      addTearDown(catalog.close);
      final storage = _Transport(await root.createTemp('server-'))
        ..lose = false;
      final origin = (scope: _topic.scope, topicId: 8);
      final source = _doc(origin, 100, 'direct.bin', 32);
      final sibling = _doc(origin, 101, 'another.bin', 32);
      storage.documents[source.ref] = source;
      storage.documents[sibling.ref] = sibling;
      final session = ForumFolderSession(storage, _topic.scope, catalog, vault);
      await session.refreshTopics(null);
      await session.refreshMetadata(null);
      final operations = ForumArchiveOperations(session, _password);
      const parent = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
      await session.publish(
        ForumFolderRecord.folder(
          _topic.topicId,
          parent,
          null,
          'Destination',
          0,
          0,
        ),
      );
      await operations.transfer(
        sourceTopic: origin.topicId,
        kind: ForumTransferKind.file,
        sources: [TelegramDirectFiles.id(source)],
        target: (topic: _topic.topicId, parent: parent),
        copy: false,
      );
      expect(storage.documents.keys, isNot(contains(source.ref)));
      expect(storage.documents[sibling.ref], sibling);
      final destination = storage.documents.values.singleWhere(
        (doc) => doc.ref.topic == _topic,
      );
      final id = TelegramDirectFiles.id(destination);
      expect(session.folders.fileParent(_topic.topicId, id), parent);
      expect(
        (await catalog.cachedDirectFiles(_topic)).items.single.document.ref,
        destination.ref,
      );

      final entry = ForumFolderRecord.trash(
        ForumFolderAction.trashFile,
        _topic.topicId,
        id,
        parent,
        null,
      );
      await session.trashItems([entry]);
      expect(session.folders.isFileHidden(_topic.topicId, id), isTrue);
      expect(storage.documents[destination.ref], destination);
      await session.restoreTrash(session.folders.currentTrash(entry)!);
      expect(session.folders.isFileHidden(_topic.topicId, id), isFalse);
      await session.trashItems([entry]);
      storage.documents[destination.ref] = _doc(
        _topic,
        destination.ref.messageId,
        'replaced.bin',
        17,
      );
      await expectLater(
        operations.purge(session.folders.trash),
        throwsA(isA<TvlException>()),
      );
      expect(storage.documents[destination.ref]?.name, 'replaced.bin');
      storage.documents[destination.ref] = destination;
      await operations.purge(session.folders.trash);
      expect(storage.documents.keys, isNot(contains(destination.ref)));
      expect(storage.documents[sibling.ref], sibling);
      expect((await catalog.cachedDirectFiles(_topic)).items, isEmpty);
    },
  );

  test(
    'a move reuses an accepted destination fragment after losing its receipt',
    () async {
      final root = await Directory.systemTemp.createTemp('remote-move-');
      addTearDown(() => root.delete(recursive: true));
      final rootA = await root.createTemp('a-');
      final rootB = await root.createTemp('b-');
      final first = LocalVault(directory: () async => rootA);
      final second = LocalVault(directory: () async => rootB);
      final setup = await first.prepare(_password);
      await first.create(setup.wrapper);
      await second.create(setup.wrapper);
      final transport = _Transport(await root.createTemp('server-'));
      final origin = (scope: _topic.scope, topicId: 8);
      final source = [
        _doc(origin, 100, '${_id}_000001.tvlf', 100),
        _doc(origin, 101, '$_id.tvlm', 125),
      ];
      await expectLater(
        TelegramUploadJobs(first, transport).moveArchive(
          password: _password,
          topic: _topic,
          id: _id,
          source: source,
          destination: [],
        ),
        throwsA(isA<StorageTransportException>()),
      );
      expect(transport.reuses, 1);
      final current = await transport.listTopicHistory(_topic);
      final result = await TelegramUploadJobs(second, transport).moveArchive(
        password: _password,
        topic: _topic,
        id: _id,
        source: source,
        destination: current.items,
      );
      expect(result.status, UploadResult.done);
      expect(transport.reuses, 2);
      expect(transport.removed, isEmpty);
    },
  );
}

final class _Store implements TransferJournalStore {
  final entries = <TransferJournalEntry>[];

  @override
  Future<List<TransferJournalEntry>> read(
    StorageTopicRef topic, {
    required int after,
    required String namePrefix,
  }) async => [
    for (final entry in entries)
      if (entry.document.ref.messageId > after &&
          entry.document.name.startsWith(namePrefix))
        entry,
  ];

  @override
  Future<int> write(
    StorageTopicRef topic,
    String name,
    Uint8List ciphertext,
  ) async {
    final id = entries.length + 1;
    entries.add((
      document: _doc(topic, id, name, ciphertext.length),
      bytes: ciphertext,
    ));
    return id;
  }
}

StorageDocument _doc(StorageTopicRef topic, int id, String name, int size) =>
    StorageDocument(
      ref: (topic: topic, messageId: id),
      name: name,
      size: size,
      sentAt: DateTime.utc(2026),
      revision: '0:$id',
    );

final class _Transport
    implements
        StorageTransport,
        StorageTopicHistory,
        StorageDocumentReuse,
        StorageDirectFiles,
        StorageDirectFileCopy {
  _Transport(this.server);
  final Directory server;
  final documents = <StorageDocumentRef, StorageDocument>{};
  final media = <String>[];
  bool lose = true;
  int reuses = 0;
  bool pause = false;
  int _nextId = 0;
  final removed = <String>[];

  @override
  Future<StorageGroup> inspectGroup(StorageScope scope) async => StorageGroup(
    scope: scope,
    title: 'Fixture forum',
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
    for (final id in [1, _topic.topicId, 8])
      StorageTopic(
        ref: (scope: scope, topicId: id),
        name: 'Fixture topic $id',
        isGeneral: id == 1,
        isClosed: false,
        isHidden: false,
        isOwned: true,
      ),
  ], null);

  @override
  Future<void> requireDirectFileAccess(StorageDocument document) async {
    expect(documents[document.ref], document);
  }

  @override
  Future<void> deleteDirectFiles(
    List<StorageDocument> documents, {
    required bool confirmed,
  }) async {
    for (final document in documents) {
      expect(this.documents[document.ref], document);
      await deleteDocument(document.ref, confirmed: confirmed);
    }
  }

  @override
  Future<StorageSendReceipt> sendDocument(
    StorageTopicRef topic,
    File staged,
  ) async {
    final name = staged.uri.pathSegments.last;
    final doc = _doc(topic, ++_nextId, name, await staged.length());
    documents[doc.ref] = doc;
    await staged.copy('${server.path}/${doc.ref.messageId}');
    if (topic == _topic) {
      media.add(name);
      if (pause) TelegramUploadJobs.requestPause();
      if (lose) {
        lose = false;
        throw const StorageTransportException(
          StorageTransportProblem.outcomeUnknown,
        );
      }
    }
    return StorageSendReceipt(null, Future.value(doc), alreadyConfirmed: doc);
  }

  @override
  Future<StorageSendReceipt> copyDirectFile(
    StorageDocument source,
    StorageTopicRef target,
  ) => reuseDocument(source, target);

  @override
  Future<StorageSendReceipt> reuseDocument(
    StorageDocument source,
    StorageTopicRef target,
  ) async {
    reuses++;
    final copied = StorageDocument(
      ref: (topic: target, messageId: ++_nextId),
      name: source.name,
      size: source.size,
      sentAt: source.sentAt,
      revision: source.revision,
    );
    documents[copied.ref] = copied;
    if (lose) {
      lose = false;
      throw const StorageTransportException(
        StorageTransportProblem.outcomeUnknown,
      );
    }
    return StorageSendReceipt(
      null,
      Future.value(copied),
      alreadyConfirmed: copied,
    );
  }

  @override
  Future<StoragePage<StorageDocument, int>> listTopicHistory(
    StorageTopicRef topic, {
    int? cursor,
  }) => listDocuments(topic, cursor: cursor);

  @override
  Future<StoragePage<StorageDocument, int>> listDocuments(
    StorageTopicRef topic, {
    int? cursor,
    String? fileName,
    bool includeNonstandardNames = false,
  }) async => StoragePage([
    for (final doc in documents.values.toList().reversed)
      if (doc.ref.topic == topic && (fileName == null || doc.name == fileName))
        doc,
  ], null);

  @override
  Future<StorageDocument> inspectDocument(
    StorageDocumentRef ref, {
    bool includeNonstandardName = false,
  }) async =>
      documents[ref] ??
      (throw const StorageTransportException(StorageTransportProblem.notFound));

  @override
  Future<void> requireDocumentDeletionAllowed(StorageDocument document) async {
    expect(documents[document.ref], same(document));
  }

  @override
  Future<void> deleteDocument(
    StorageDocumentRef ref, {
    required bool confirmed,
  }) async {
    expect(confirmed, isTrue);
    removed.add(documents.remove(ref)!.name);
  }

  @override
  Future<File> downloadDocument(
    StorageDocumentRef ref, {
    bool includeNonstandardName = false,
  }) async => File('${server.path}/${ref.messageId}');

  @override
  Future<void> releaseDownloadedDocument(StorageDocumentRef ref) async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _LegacyTransport implements StorageTransport {
  _LegacyTransport(this.remote);
  final _Transport remote;

  @override
  Future<StorageSendReceipt> sendDocument(StorageTopicRef topic, File staged) =>
      remote.sendDocument(topic, staged);

  @override
  Future<StoragePage<StorageDocument, int>> listDocuments(
    StorageTopicRef topic, {
    int? cursor,
    String? fileName,
    bool includeNonstandardNames = false,
  }) => remote.listDocuments(topic, cursor: cursor, fileName: fileName);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
