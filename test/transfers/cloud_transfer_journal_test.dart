@TestOn('linux')
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:tevelum/adapters/telegram/tdlib_transfer_journal_store.dart';
import 'package:tevelum/services/cloud_payload_collection.dart';
import 'package:tevelum/services/local_vault.dart';
import 'package:tevelum/services/remote_transfer_journal.dart';
import 'package:tevelum/services/storage_transport.dart';
import 'package:tevelum/services/telegram_restore.dart';
import 'package:tevelum/services/telegram_upload_jobs.dart';
import 'package:tevelum/services/upload_coordinator.dart';
import 'package:tvl_core/tvl_core.dart';

const _topic = (scope: (accountId: 7, chatId: -100123), topicId: 3);
final _metadata = (scope: _topic.scope, topicId: 4);
const _fileId = '87654321876543218765432187654321';
const _folder = '12345678123456781234567812345678';

void main() {
  test(
    'prepared upload resumes on another installation without a duplicate',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'tevelum-cloud-transfer-',
      );
      addTearDown(() => root.delete(recursive: true));
      final server = _Storage(await root.createTemp('server-'));
      final first = await root.createTemp('first-');
      final second = await root.createTemp('second-');
      final sodium = await LocalVault.openSodium();
      final key = sodium.secureRandom(32);
      addTearDown(key.dispose);
      final source = await File.fromUri(
        root.uri.resolve('sample.txt'),
      ).writeAsString('A synthetic transfer payload.');
      final prepared = await TelegramUploadJobs.prepareUnlocked(
        master: key,
        directory: await root.createTemp('prepared-'),
        fileId: _fileId,
        path: source.path,
      );
      expect(
        String.fromCharCodes(await prepared.file.readAsBytes()),
        isNot(contains('synthetic transfer payload')),
      );
      await source.delete();

      final firstDevice = TelegramUploadJobs(
        LocalVault(directory: () async => first),
        server,
      );
      final result = await firstDevice.startUnlocked(
        master: key,
        topic: _topic,
        metadataTopic: _metadata,
        fileId: _fileId,
        parentId: _folder,
        prepared: prepared,
        preparedName: 'sample.txt',
        effectiveFragmentBytes: 1024,
      );
      expect(result.status, UploadResult.uncertain);
      expect(server.sentMedia, ['${_fileId}_000001.tvlf']);

      final cache = <int, TransferJournalEntry>{};
      final store = TdlibTransferJournalStore(
        server,
        second,
        readCache: (after, prefix) => cache.values.where(
          (entry) =>
              entry.document.ref.messageId > after &&
              entry.document.name.startsWith(prefix),
        ),
        onAuthenticated: (entry) => cache[entry.document.ref.messageId] = entry,
      );
      final secondDevice = TelegramUploadJobs(
        LocalVault(directory: () async => second),
        server,
      );
      final resumed = await secondDevice.resumeUnlocked(
        master: key,
        topic: _topic,
        metadataTopic: _metadata,
        fileId: _fileId,
        prepared: prepared,
        preparedName: 'sample.txt',
        journalStore: store,
      );
      expect(resumed.status, UploadResult.done);
      expect(server.sentMedia, ['${_fileId}_000001.tvlf', '$_fileId.tvlm']);
      expect(cache, isNotEmpty);
      expect(
        (await secondDevice.listUnlocked(
          master: key,
          topic: _topic,
          metadataTopic: _metadata,
          journalStore: store,
        )).single,
        (
          fileId: _fileId,
          name: 'sample.txt',
          topicId: _topic.topicId,
          parentId: _folder,
          confirmedParts: 1,
          fragmentCount: 1,
          manifestMessageId: resumed.manifestMessageId,
        ),
      );
      final collector = CloudPayloadCollection(
        server,
        store,
        TvlCodec(sodium, LocalVault.sodiumLibrary()),
        sodium,
        second,
      );
      final manifestRef = (
        topic: _topic,
        messageId: resumed.manifestMessageId!,
      );
      final sibling = server.put(
        _topic,
        '$_fileId.tvlm',
        await server.file(manifestRef).readAsBytes(),
      );
      expect(
        await collector.collect(
          manifestRef: manifestRef,
          metadataTopic: _metadata,
          master: key,
          stillRetired: () async => true,
        ),
        isFalse,
      );
      expect(server.deleted, isEmpty);
      server.documents.remove(sibling.ref);
      final foreign = server.put(_topic, 'family.pdf', Uint8List(8));
      expect(
        await collector.collect(
          manifestRef: manifestRef,
          metadataTopic: _metadata,
          master: key,
          stillRetired: () async => true,
        ),
        isTrue,
      );
      expect(server.deleted, ['${_fileId}_000001.tvlf', '$_fileId.tvlm']);
      expect(server.documents[foreign.ref], same(foreign));
      expect(
        await collector.collect(
          manifestRef: manifestRef,
          metadataTopic: _metadata,
          master: key,
          stillRetired: () async => true,
        ),
        isTrue,
      );
    },
  );

  test(
    'uploads and restores a file with an offset beyond 4 GiB',
    () async {
      const fourGiB = 4 * 1024 * 1024 * 1024;
      const marker = [0x9e, 0x11, 0xa6, 0x42];
      final root = await Directory.systemTemp.createTemp(
        'tevelum-large-transfer-',
      );
      addTearDown(() => root.delete(recursive: true));
      final server = _Storage(await root.createTemp('server-'))
        .._loseFirstReceipt = false;
      final local = await root.createTemp('vault-');
      final sodium = await LocalVault.openSodium();
      final key = sodium.secureRandom(32);
      addTearDown(key.dispose);
      final source = File.fromUri(root.uri.resolve('large.bin'));
      final writer = await source.open(mode: FileMode.writeOnly);
      try {
        // A sparse fixture exercises 64-bit offsets without storing 4 GiB
        // of input blocks. The worker still reads and encrypts every byte.
        await writer.setPosition(fourGiB + 1);
        await writer.writeFrom(marker);
      } finally {
        await writer.close();
      }
      final jobs = TelegramUploadJobs(
        LocalVault(directory: () async => local),
        server,
      );
      final result = await jobs.startUnlocked(
        master: key,
        topic: _topic,
        metadataTopic: _metadata,
        fileId: _fileId,
        parentId: _folder,
        source: source.path,
        effectiveFragmentBytes: 1024 * 1024 * 1024,
      );
      expect(result.status, UploadResult.done);
      expect(
        server.sentMedia.where((name) => name.endsWith('.tvlf')),
        hasLength(5),
      );
      await source.delete();
      final codec = TvlCodec(
        sodium,
        LocalVault.sodiumLibrary(),
        compression: ZstdCodec(LocalVault.zstdLibrary()),
      );
      final restored =
          await TelegramRestore(
            server,
            TvlArchive(sodium, codec),
            sodium,
            root,
          ).restore(
            manifestRef: (topic: _topic, messageId: result.manifestMessageId!),
            masterKey: key,
          );
      final input = await restored.files.single.open();
      try {
        expect(await input.length(), fourGiB + 1 + marker.length);
        await input.setPosition(fourGiB + 1);
        expect(await input.read(marker.length), marker);
      } finally {
        await input.close();
      }
    },
    timeout: const Timeout(Duration(minutes: 4)),
    skip: !const bool.fromEnvironment('TEVELUM_LARGE_TRANSFER_TESTS'),
  );
}

final class _Storage
    implements StorageTransport, ManagedPayloadHistory, TransferJournalHistory {
  _Storage(this.directory);
  final Directory directory;
  int _nextId = 0;
  bool _loseFirstReceipt = true;
  final documents = <StorageDocumentRef, StorageDocument>{};
  final sentMedia = <String>[];
  final deleted = <String>[];

  File file(StorageDocumentRef ref) =>
      File.fromUri(directory.uri.resolve('${ref.messageId}'));

  StorageDocument put(StorageTopicRef topic, String name, Uint8List bytes) {
    final ref = (topic: topic, messageId: ++_nextId);
    final doc = StorageDocument(
      ref: ref,
      name: name,
      size: bytes.length,
      sentAt: DateTime.utc(2026),
    );
    file(ref).writeAsBytesSync(bytes);
    documents[ref] = doc;
    return doc;
  }

  @override
  Future<StorageSendReceipt> sendDocument(
    StorageTopicRef topic,
    File staged,
  ) async {
    final doc = put(
      topic,
      staged.uri.pathSegments.last,
      await staged.readAsBytes(),
    );
    if (topic == _topic) {
      sentMedia.add(doc.name);
      if (_loseFirstReceipt) {
        _loseFirstReceipt = false;
        throw const StorageTransportException(
          StorageTransportProblem.outcomeUnknown,
        );
      }
    }
    return StorageSendReceipt(null, Future.value(doc), alreadyConfirmed: doc);
  }

  Future<StoragePage<StorageDocument, int>> _list(
    StorageTopicRef topic,
    int? before,
    bool Function(String) predicate,
  ) async => StoragePage([
    for (final doc in documents.values.toList().reversed)
      if (doc.ref.topic == topic &&
          (before == null || doc.ref.messageId < before) &&
          predicate(doc.name))
        doc,
  ], null);

  @override
  Future<StoragePage<StorageDocument, int>> listDocuments(
    StorageTopicRef topic, {
    int? cursor,
    String? fileName,
    bool includeNonstandardNames = false,
  }) => _list(topic, cursor, (name) => fileName == null || fileName == name);

  @override
  Future<StoragePage<StorageDocument, int>> listTransferJournal(
    StorageTopicRef topic, {
    int? before,
  }) => _list(topic, before, (name) => name.endsWith('.tvlo'));

  @override
  Future<StoragePage<StorageDocument, int>> listManagedManifests(
    StorageTopicRef topic, {
    int? before,
  }) => _list(topic, before, (name) => name.endsWith('.tvlm'));

  @override
  Future<StorageDocument> inspectDocument(
    StorageDocumentRef ref, {
    bool includeNonstandardName = false,
  }) async =>
      documents[ref] ??
      (throw const StorageTransportException(StorageTransportProblem.notFound));

  @override
  Future<File> downloadDocument(
    StorageDocumentRef ref, {
    bool includeNonstandardName = false,
  }) async => file(ref);

  @override
  Future<void> releaseDownloadedDocument(StorageDocumentRef ref) async {}

  @override
  Future<void> deleteDocument(
    StorageDocumentRef ref, {
    required bool confirmed,
  }) async {
    expect(confirmed, isTrue);
    deleted.add(documents.remove(ref)!.name);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
