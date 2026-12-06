@TestOn('linux')
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:tevelum/adapters/platform/document_sources.dart';
import 'package:tevelum/services/encrypted_local_payload.dart';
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
    'encrypts queued source bytes and resumes without the selected provider',
    () async {
      final root = await Directory.systemTemp.createTemp('offline-upload-');
      addTearDown(() => root.delete(recursive: true));
      final directory = await root.createTemp('vault-');
      final vault = LocalVault(directory: () async => directory);
      await vault.create((await vault.prepare(_password)).wrapper);
      var catalog = await LocalCatalog.unlock(vault, _password);
      addTearDown(() => catalog.close());
      final storage = _Transport(await root.createTemp('server-'));
      var session = ForumFolderSession(storage, _topic.scope, catalog, vault);
      await session.refreshTopics(null);
      await session.refreshMetadata(null);
      session.folders.updateTransport(null);
      final source = await File(
        '${root.path}/original.txt',
      ).writeAsString('private source body');
      final document = FileDocumentSource(
        source,
        'original.txt',
        await source.length(),
      );
      await session.queueUpload(
        topic: 3,
        parent: null,
        source: document,
        fragmentBytes: 1024,
      );
      await document.close();
      await source.delete();
      final id = session.pendingUploads.single.id;
      final file = File('${directory.path}/offline-uploads-v1/$id.tvlf');
      expect(await file.exists(), isTrue);
      expect(
        String.fromCharCodes(await file.readAsBytes()),
        isNot(contains('private source body')),
      );
      expect(storage.documents, isEmpty);
      await catalog.close();
      catalog = await LocalCatalog.unlock(vault, _password);
      session = ForumFolderSession(storage, _topic.scope, catalog, vault);
      await session.loadLocal();
      await session.refreshTopics(null);
      await session.refreshMetadata(null);
      await session.drainUploads(cancelled: () => false);
      expect(session.pendingUploads.single.status, UploadResult.uncertain);
      expect(await file.exists(), isTrue);
      await catalog.close();
      catalog = await LocalCatalog.unlock(vault, _password);
      session = ForumFolderSession(storage, _topic.scope, catalog, vault);
      await session.loadLocal();
      await session.refreshTopics(null);
      await session.refreshMetadata(null);
      await Future.wait([
        session.drainUploads(cancelled: () => false),
        session.drainUploads(cancelled: () => false),
      ]);
      expect(session.pendingUploads, isEmpty);
      expect(storage.media, ['${id}_000001.tvlf', '$id.tvlm']);
      expect(await file.exists(), isFalse);
    },
  );

  test(
    'retains authenticated bytes across lock and rejects damaged offline content',
    () async {
      final root = await Directory.systemTemp.createTemp('offline-content-');
      addTearDown(() => root.delete(recursive: true));
      final vault = LocalVault(directory: () async => root);
      await vault.create((await vault.prepare(_password)).wrapper);
      var catalog = await LocalCatalog.unlock(vault, _password);
      addTearDown(() => catalog.close());
      final source = await File(
        '${root.path}/input',
      ).writeAsBytes([0, 8, 255, 12]);
      final document = FileDocumentSource(source, 'input.dat', 4);
      final id = await catalog.newFolderId();
      final payload = EncryptedLocalPayload(
        File('${root.path}/$id.tvlf'),
        id,
        4,
      );
      await catalog.retainPayload(payload, document);
      await document.close();
      await source.delete();
      await catalog.close();
      await expectLater(catalog.previewPayload(payload), throwsStateError);
      catalog = await LocalCatalog.unlock(vault, _password);
      expect(await catalog.previewPayload(payload), [0, 8, 255, 12]);
      final damaged = await payload.file.readAsBytes();
      damaged[damaged.length - 1] ^= 1;
      await payload.file.writeAsBytes(damaged);
      await expectLater(
        catalog.previewPayload(payload),
        throwsA(isA<TvlException>()),
      );
    },
  );

  test(
    'automatically resumes a confirmed offline copy using the unlocked vault key',
    () async {
      final root = await Directory.systemTemp.createTemp('queued-copy-');
      addTearDown(() => root.delete(recursive: true));
      final directory = await root.createTemp('vault-');
      final fixed = LocalVault(directory: () async => directory);
      await fixed.create((await fixed.prepare(_password)).wrapper);
      final catalog = await LocalCatalog.unlock(fixed, _password);
      addTearDown(catalog.close);
      final storage = _Transport(await root.createTemp('server-'))
        ..lose = false;
      final source = await File(
        '${root.path}/source.txt',
      ).writeAsString('archive copy');
      final upload = await TelegramUploadJobs(fixed, storage).start(
        password: _password,
        topic: _topic,
        source: source.path,
        effectiveFragmentBytes: 1024,
      );
      expect(upload.status, UploadResult.done);
      final session = ForumFolderSession(storage, _topic.scope, catalog, fixed);
      await session.refreshTopics(null);
      await session.refreshMetadata(null);
      await session.queueTransfers(
        sourceTopic: 3,
        kind: ForumTransferKind.file,
        sources: [upload.fileId],
        target: (topic: 8, parent: null),
        copy: true,
      );
      expect(session.folders.pendingTransfers, isEmpty);
      await session.drainPending(cancelled: () => false);
      final intent = session.folders.pendingTransfers.single;
      expect(session.folders.isQueuedTransfer(intent), isTrue);
      await ForumArchiveOperations(
        session,
        null,
        temporaryDirectory: () async => root,
      ).resume(intent);
      expect(session.folders.pendingTransfers, isEmpty);
      expect(
        storage.documents.values.where(
          (doc) => doc.ref.topic.topicId == 8 && doc.name.endsWith('.tvlm'),
        ),
        hasLength(1),
      );
      expect(
        storage.documents.values.where(
          (doc) => doc.ref.topic == _topic && doc.name.endsWith('.tvlm'),
        ),
        hasLength(1),
      );
    },
  );

  test(
    'durable metadata edits reopen offline and accepted sends are never repeated',
    () async {
      final root = await Directory.systemTemp.createTemp('queued-forum-');
      addTearDown(() => root.delete(recursive: true));
      final directory = await root.createTemp('vault-');
      final fixedVault = LocalVault(directory: () async => directory);
      await fixedVault.create((await fixedVault.prepare(_password)).wrapper);
      var catalog = await LocalCatalog.unlock(fixedVault, _password);
      addTearDown(() => catalog.close());
      final storage = _Transport(await root.createTemp('server-'));
      var session = ForumFolderSession(
        storage,
        _topic.scope,
        catalog,
        fixedVault,
      );
      await session.refreshTopics(null);
      await session.refreshMetadata(null);
      session.folders.updateTransport(null);

      const id = '11111111111111111111111111111111';
      await session.queue([
        const ForumFolderRecord.folder(
          3,
          id,
          null,
          'Private test folder',
          1,
          2,
        ),
        const ForumFolderRecord.layout(true),
      ]);
      final batch = session.pending.single.batch;
      expect(batch.changes.length, 2);
      expect(session.folders.folder(3, id), isNull);
      expect(session.view.folder(3, id)?.name, 'Private test folder');
      final persisted = await File(
        '${directory.path}/catalog.sqlite3',
      ).readAsBytes();
      expect(
        String.fromCharCodes(persisted),
        isNot(contains('Private test folder')),
      );
      final snapshot = await catalog.sealForumSnapshot(
        _topic.scope,
        session.folders.encodeState(),
      );
      final confirmed = ForumFolders(null, _topic.scope)
        ..loadState(
          await catalog.openForumSnapshot(
            _topic.scope,
            snapshot.name,
            snapshot.bytes,
          ),
        );
      expect(confirmed.folder(3, id), isNull);

      await catalog.close();
      await session.drainPending(cancelled: () => false);
      expect(storage.documents, isEmpty);
      catalog = await LocalCatalog.unlock(fixedVault, _password);
      session = ForumFolderSession(storage, _topic.scope, catalog, fixedVault);
      await session.loadLocal();
      expect(session.view.folder(3, id)?.name, 'Private test folder');
      await session.refreshTopics(null);
      await session.refreshMetadata(null);
      storage.loseMetadata = true;
      await expectLater(
        session.drainPending(cancelled: () => false),
        throwsA(isA<StorageTransportException>()),
      );
      expect(
        session.pending.single.status,
        ForumChangeStatus.awaitingConfirmation,
      );
      expect(storage.documents.length, 1);

      await catalog.close();
      catalog = await LocalCatalog.unlock(fixedVault, _password);
      session = ForumFolderSession(storage, _topic.scope, catalog, fixedVault);
      await session.loadLocal();
      await expectLater(
        session.cancelPending(batch.id),
        throwsA(isA<StorageTransportException>()),
      );
      await session.refreshTopics(null);
      await session.refreshMetadata(null);
      await session.drainPending(cancelled: () => false);
      expect(storage.documents.length, 1);
      expect(session.folders.folder(3, id)?.name, 'Private test folder');
      expect(session.pending, isEmpty);

      await session.queue([const ForumFolderRecord.layout(false)]);
      await session.queue([const ForumFolderRecord.appearance(3, 1, 0)]);
      await session.cancelPending(session.pending.first.batch.id);
      expect(session.pending, isEmpty);
      expect(session.view.compact, isTrue);
      await session.delaySync(const Duration(minutes: 2));
      await catalog.close();
      catalog = await LocalCatalog.unlock(fixedVault, _password);
      session = ForumFolderSession(null, _topic.scope, catalog, fixedVault);
      await session.loadLocal();
      expect(session.rateLimited, isTrue);
    },
  );

  test(
    'maps a provisional topic after losing both Telegram receipts',
    () async {
      final root = await Directory.systemTemp.createTemp('queued-topic-');
      addTearDown(() => root.delete(recursive: true));
      final directory = await root.createTemp('vault-');
      final vault = LocalVault(directory: () async => directory);
      await vault.create((await vault.prepare(_password)).wrapper);
      var catalog = await LocalCatalog.unlock(vault, _password);
      addTearDown(() => catalog.close());
      final storage = _Transport(await root.createTemp('server-'))
        ..loseCreate = true
        ..loseRename = true;
      var session = ForumFolderSession(storage, _topic.scope, catalog, vault);
      await session.refreshTopics(null);
      await session.refreshMetadata(null);
      await session.queueTopic(name: 'Neuer Hauptordner');
      final temporary = session.pendingTopics.single.id;
      expect(temporary, isNegative);
      const child = '11111111111111111111111111111111';
      await session.queue([
        ForumFolderRecord.folder(temporary, child, null, 'Unterordner', 1, 2),
      ]);
      expect(session.view.folder(temporary, child)?.name, 'Unterordner');
      expect(session.folders.topic(temporary), isNull);
      await expectLater(
        session.drainTopics(cancelled: () => false),
        throwsA(isA<StorageTransportException>()),
      );

      Future<void> reopen() async {
        await catalog.close();
        catalog = await LocalCatalog.unlock(vault, _password);
        session = ForumFolderSession(storage, _topic.scope, catalog, vault);
        await session.loadLocal();
        await session.refreshTopics(null);
        await session.refreshMetadata(null);
      }

      await reopen();
      await expectLater(
        session.drainTopics(cancelled: () => false),
        throwsA(isA<StorageTransportException>()),
      );
      await reopen();
      await session.drainTopics(cancelled: () => false);
      await session.drainPending(cancelled: () => false);
      final resolved = session.resolveTopic(temporary);
      expect(resolved, 101);
      expect(session.folders.topic(resolved)?.name, 'Neuer Hauptordner');
      expect(session.folders.folder(resolved, child)?.name, 'Unterordner');
      expect((storage.creates, storage.renames), (1, 1));
      expect(session.pending, isEmpty);
      expect(session.pendingTopics, isEmpty);
    },
  );

  test(
    'restores an unresolved dispatch claim from a snapshot and resumes through deltas',
    () async {
      final root = await Directory.systemTemp.createTemp('journal-checkpoint-');
      addTearDown(() => root.delete(recursive: true));
      final a = await root.createTemp('vault-a-');
      final b = await root.createTemp('vault-b-');
      final first = LocalVault(directory: () async => a);
      final second = LocalVault(directory: () async => b);
      final wrapper = (await first.prepare(_password)).wrapper;
      await first.create(wrapper);
      await second.create(wrapper);
      final catalog = await LocalCatalog.unlock(first, _password);
      final restored = await LocalCatalog.unlock(second, _password);
      addTearDown(catalog.close);
      addTearDown(restored.close);
      final storage = _Transport(await root.createTemp('server-'));
      final source = await File('${a.path}/input.bin').writeAsBytes([1, 2, 3]);
      final upload = await TelegramUploadJobs(first, storage).start(
        password: _password,
        topic: _topic,
        source: source.path,
        effectiveFragmentBytes: 1024,
      );
      expect(upload.status, UploadResult.uncertain);
      final session = ForumFolderSession(storage, _topic.scope, catalog, first);
      await session.refreshTopics(null);
      await session.refreshMetadata(null);
      final direct = _doc(_topic, 500, 'direct.txt', 3);
      await catalog.putDirectFiles(_topic, [
        (document: direct, status: DirectFileStatus.plaintext),
      ]);
      await session.maintainSnapshots();
      final checkpoint = await catalog.transferCheckpoint(_topic.scope);
      expect(checkpoint.entries.length, 2);
      final copies = storage.documents.values
          .where((document) => document.name.endsWith('.tvlb'))
          .toList();
      expect(copies.map((copy) => copy.name).toSet(), hasLength(2));
      for (final copy in copies) {
        final bytes = await File(
          '${storage.server.path}/${copy.ref.messageId}',
        ).readAsBytes();
        final verified = await restored.readForumSnapshot(
          _topic.scope,
          copy.name,
          bytes,
        );
        expect(
          (verified.version, verified.transferCursor),
          (3, checkpoint.cursor),
        );
      }
      await storage.deleteDocument(copies.last.ref, confirmed: true);
      final newDevice = ForumFolderSession(
        storage,
        _topic.scope,
        restored,
        second,
      );
      await newDevice.refreshTopics(null);
      expect(await newDevice.bootstrapSnapshot(), isTrue);
      expect(
        (await restored.cachedDirectFiles(_topic)).items.single.document.name,
        'direct.txt',
      );
      final metadata = (scope: _topic.scope, topicId: 1);
      storage.documents.removeWhere(
        (ref, _) => ref.topic == metadata && ref.messageId <= checkpoint.cursor,
      );
      final resumed =
          await TelegramUploadJobs(second, storage, catalog: restored).resume(
            password: _password,
            topic: _topic,
            fileId: upload.fileId,
            document: FileDocumentSource(source, 'input.bin', 3),
          );
      expect(resumed.status, UploadResult.done);
      expect(storage.media.where((name) => name.endsWith('.tvlf')).length, 1);
      expect(storage.media.where((name) => name.endsWith('.tvlm')).length, 1);
    },
  );

  test('removes equivalent snapshots and exact batch repeats only', () async {
    final root = await Directory.systemTemp.createTemp('metadata-retention-');
    addTearDown(() => root.delete(recursive: true));
    final directory = await root.createTemp('vault-');
    final vault = LocalVault(directory: () async => directory);
    await vault.create((await vault.prepare(_password)).wrapper);
    final catalog = await LocalCatalog.unlock(vault, _password);
    addTearDown(catalog.close);
    final storage = _Transport(await root.createTemp('server-'))
      ..serializeDownloads = true;
    final session = ForumFolderSession(storage, _topic.scope, catalog, vault);
    final scope = _topic.scope;
    final general = (scope: scope, topicId: 1);
    await session.refreshTopics(null);
    await session.refreshMetadata(null);
    await session.maintainSnapshots();
    await session.refreshMetadata(null);
    final destination = session.folders.snapshotTopics.single.ref;

    Future<StorageDocument> send(
      StorageTopicRef topic,
      String name,
      Uint8List contents,
    ) async {
      final file = await File('${root.path}/$name').writeAsBytes(contents);
      return (await storage.sendDocument(topic, file)).confirmed;
    }

    final change = ForumChangeBatch(
      '${ForumChangeBatch.prefix}${'0' * 24}',
      null,
      [
        (
          before: null,
          record: ForumFolderRecord.folder(3, _id, null, 'Kept', 0, 0),
        ),
      ],
    );
    final batch = await catalog.sealForumChanges(scope.chatId, change);
    final original = await send(general, batch.name, batch.bytes);
    final repeat = await send(general, batch.name, batch.bytes);
    final damaged = await send(general, batch.name, Uint8List(100));
    await session.refreshMetadata(null);
    expect(storage.leaseConflicts, greaterThan(0));
    final distinct = storage.documents.values
        .where((doc) => doc.name.endsWith('.tvlb'))
        .toList();
    final journal = await catalog.transferCheckpoint(scope);
    final duplicates = <StorageDocument>[];
    for (var i = 0; i < 3; i++) {
      final sealed = await catalog.sealForumSnapshot(
        scope,
        session.folders.encodeState(),
        journal: journal.encode(),
      );
      duplicates.add(await send(destination, sealed.name, sealed.bytes));
    }
    await session.maintainSnapshots();
    expect(storage.documents, contains(original.ref));
    expect(storage.documents, isNot(contains(repeat.ref)));
    expect(storage.documents, contains(damaged.ref));
    expect(storage.documents, isNot(contains(duplicates.first.ref)));
    for (final copy in [...duplicates.skip(1), ...distinct]) {
      expect(storage.documents, contains(copy.ref));
    }
    final newDevice = ForumFolderSession(storage, scope, catalog, vault);
    await newDevice.refreshTopics(null);
    expect(await newDevice.bootstrapSnapshot(), isTrue);
    await newDevice.refreshMetadata(null);
    expect(newDevice.folders.folder(3, _id)?.name, 'Kept');
  });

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
  bool loseMetadata = false;
  bool loseCreate = false;
  bool loseRename = false;
  int creates = 0;
  int renames = 0;
  final extraTopics = <int, StorageTopic>{};
  int reuses = 0;
  bool pause = false;
  int _nextId = 0;
  bool serializeDownloads = false;
  int leaseConflicts = 0;
  StorageDocumentRef? downloadLease;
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
    ...extraTopics.values,
  ], null);

  @override
  Future<StorageTopic> createTopic(StorageScope scope, String name) async {
    final id = 100 + ++creates;
    final created = extraTopics[id] = StorageTopic(
      ref: (scope: scope, topicId: id),
      name: name,
      isGeneral: false,
      isClosed: false,
      isHidden: false,
      isOwned: true,
    );
    if (loseCreate) {
      loseCreate = false;
      throw const StorageTransportException(
        StorageTransportProblem.outcomeUnknown,
      );
    }
    return created;
  }

  @override
  Future<void> renameTopic(StorageTopicRef ref, String name) async {
    renames++;
    extraTopics[ref.topicId] = StorageTopic(
      ref: ref,
      name: name,
      isGeneral: false,
      isClosed: false,
      isHidden: false,
      isOwned: true,
    );
    if (loseRename) {
      loseRename = false;
      throw const StorageTransportException(
        StorageTransportProblem.outcomeUnknown,
      );
    }
  }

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
    if (topic.topicId == 1 && loseMetadata) {
      loseMetadata = false;
      throw const StorageTransportException(
        StorageTransportProblem.outcomeUnknown,
      );
    }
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
  Future<void> requireDocumentReuseAllowed(StorageDocument document) async {
    final active = documents[document.ref];
    expect(active, isNotNull);
    expect(
      (active!.name, active.size, active.revision),
      (document.name, document.size, document.revision),
    );
  }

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
  }) async {
    if (serializeDownloads) {
      if (downloadLease != null) {
        leaseConflicts++;
        throw const StorageTransportException.leasedDownload();
      }
      downloadLease = ref;
    }
    return File('${server.path}/${ref.messageId}');
  }

  @override
  Future<void> releaseDownloadedDocument(StorageDocumentRef ref) async {
    if (downloadLease == ref) downloadLease = null;
  }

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
