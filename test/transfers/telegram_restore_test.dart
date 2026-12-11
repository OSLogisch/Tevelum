@TestOn('linux')
library;

import 'dart:ffi';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:sodium/sodium.dart';
import 'package:tevelum/services/encrypted_transfer_cache.dart';
import 'package:tevelum/services/provider_archive.dart';
import 'package:tevelum/services/storage_transport.dart';
import 'package:tevelum/services/telegram_restore.dart';
import 'package:tvl_core/tvl_core.dart';

const _topic = (scope: (accountId: 3, chatId: -100123), topicId: 11);
const _foreignTopic = (scope: (accountId: 7, chatId: -100123), topicId: 11);

void main() {
  late Sodium sodium;
  late TvlArchive archive;
  late SecureKey master;
  late _Storage storage;
  late Directory staging;
  late Directory cache;
  late List<StorageDocument> documents;
  late Uint8List original;

  setUpAll(() async {
    final library = DynamicLibrary.open('libsodium.so.23');
    sodium = await SodiumInit.init(() => library);
    archive = TvlArchive(sodium, TvlCodec(sodium, library));
  });

  setUp(() async {
    final root = await Directory.systemTemp.createTemp('tevelum-tg-download-');
    addTearDown(() => root.delete(recursive: true));
    staging = await Directory('${root.path}/staging').create();
    cache = await Directory('${root.path}/cache').create();
    storage = _Storage(cache);
    master = sodium.secureRandom(32);
    addTearDown(master.dispose);
    original = Uint8List.fromList(List.generate(190, (index) => index));
    documents = [];
    var offset = 0;
    await archive.encrypt(
      masterKey: master,
      name: 'fixture.bin',
      size: original.length,
      fragmentBytes: 150,
      read: (limit) async {
        final end = min<int>(original.length, offset + limit);
        final result = Uint8List.sublistView(original, offset, end);
        offset = end;
        return result;
      },
      write: (name, bytes) async {
        final data = await bytes.expand((chunk) => chunk).toList();
        documents.add(
          storage.add(10 + documents.length, name, Uint8List.fromList(data)),
        );
      },
    );
  });

  TelegramRestore restore({
    int? availableBytes,
    SecureKey? resumeRowKey,
    int maxDeepScanDownloads = 128,
    int maxDeepScanExtraBytes = TelegramRestore.defaultMaxDeepScanExtraBytes,
  }) => TelegramRestore(
    storage,
    archive,
    sodium,
    staging,
    availableBytes: availableBytes == null ? null : () async => availableBytes,
    resumeRowKey: resumeRowKey,
    resumeLockDirectory: staging.parent,
    maxDeepScanDownloads: maxDeepScanDownloads,
    maxDeepScanExtraBytes: maxDeepScanExtraBytes,
  );

  test(
    'verified ciphertext survives an interrupted restore and serves offline',
    () async {
      final retained = await staging.parent.createTemp('encrypted-');
      TelegramRestore reader(StorageTransport? transport) => TelegramRestore(
        transport,
        archive,
        sodium,
        staging,
        encryptedCache: EncryptedTransferCache(retained),
      );
      final manifest = documents.last.ref;
      final first = documents.first.ref;
      storage.unavailable = documents[1].ref;
      await expectLater(
        reader(storage).restore(manifestRef: manifest, masterKey: master),
        throwsA(isA<StorageTransportException>()),
      );
      expect(await staging.list().toList(), isEmpty);
      expect(await retained.list().length, 2);
      final count = storage.released.where((ref) => ref == first).length;
      storage.unavailable = null;
      final restored = await reader(
        storage,
      ).restore(manifestRef: manifest, masterKey: master);
      expect(await restored.files.single.readAsBytes(), original);
      expect(storage.released.where((ref) => ref == first).length, count);
      await restored.directory.delete(recursive: true);

      final disconnected = await reader(
        null,
      ).restore(manifestRef: manifest, masterKey: master);
      expect(await disconnected.files.single.readAsBytes(), original);
      expect(storage.released.where((ref) => ref == first).length, count);
    },
  );

  test(
    'resumes after an interrupted download and drops its uncommitted tail',
    () async {
      final key = sodium.secureRandom(32);
      addTearDown(key.dispose);
      final manifest = documents.last.ref;
      final first = documents.first.ref;
      storage.unavailable = documents[1].ref;
      await expectLater(
        restore(
          resumeRowKey: key,
        ).restore(manifestRef: manifest, masterKey: master),
        throwsA(isA<StorageTransportException>()),
      );
      final pending = await staging.list().single;
      expect(pending.path, contains('tvl-resume-'));
      await File(
        '${pending.path}/payload',
      ).writeAsBytes([0xaa], mode: FileMode.append);
      storage.unavailable = null;
      storage.released.clear();
      final result = await restore(
        resumeRowKey: key,
      ).restore(manifestRef: manifest, masterKey: master);
      expect(await result.files.single.readAsBytes(), original);
      expect(storage.released, isNot(contains(first)));
      expect(await Directory(pending.path).exists(), isFalse);
      expect((await staging.list().single).path, result.directory.path);
    },
  );

  test(
    'retains the last checkpoint when private storage becomes unavailable',
    () async {
      final key = sodium.secureRandom(32);
      addTearDown(key.dispose);
      final manifest = documents.last.ref;
      const failure = FileSystemException(
        'Synthetic protected-storage failure',
      );
      var verifiedFragments = 0;
      await expectLater(
        restore(resumeRowKey: key).restore(
          manifestRef: manifest,
          masterKey: master,
          onProgress: (verified, _) {
            if (verified > 0 && ++verifiedFragments == 2) throw failure;
          },
        ),
        throwsA(same(failure)),
      );
      expect((await staging.list().single).path, contains('tvl-resume-'));

      storage.released.clear();
      final result = await restore(
        resumeRowKey: key,
      ).restore(manifestRef: manifest, masterKey: master);
      expect(await result.files.single.readAsBytes(), original);
      expect(storage.released, isNot(contains(documents.first.ref)));
      expect(storage.released, contains(documents[1].ref));
    },
  );

  test(
    'rejects a manipulated prefix before borrowing another fragment',
    () async {
      final key = sodium.secureRandom(32);
      addTearDown(key.dispose);
      final manifest = documents.last.ref;
      storage.unavailable = documents[1].ref;
      await expectLater(
        restore(
          resumeRowKey: key,
        ).restore(manifestRef: manifest, masterKey: master),
        throwsA(isA<StorageTransportException>()),
      );
      final pending = await staging.list().single;
      final payload = File('${pending.path}/payload');
      final bytes = await payload.readAsBytes();
      bytes[0] ^= 1;
      await payload.writeAsBytes(bytes, flush: true);
      storage.unavailable = null;
      storage.released.clear();
      await expectLater(
        restore(
          resumeRowKey: key,
        ).restore(manifestRef: manifest, masterKey: master),
        throwsA(isA<TvlException>()),
      );
      expect(storage.released, [manifest]);
      expect(await staging.list().isEmpty, isTrue);
    },
  );

  test(
    'hashes bounded candidates before staging and releases each cache file',
    () async {
      final firstPart = documents.first;
      final bad = Uint8List.fromList(storage.data[firstPart.ref]!);
      bad[bad.length - 1] ^= 9;
      storage.candidates[firstPart.name] = [
        storage.add(5, firstPart.name, bad),
        firstPart,
      ];
      final progress = <int>[];
      final result = await restore().restore(
        manifestRef: documents.last.ref,
        masterKey: master,
        onProgress: (verified, total) {
          expect(total, original.length);
          progress.add(verified);
        },
      );
      expect(await result.files.single.readAsBytes(), original);
      expect(progress.first, 0);
      expect(progress.last, original.length);
      expect(progress, hasLength(documents.length));
      expect(storage.released.map((item) => item.messageId), [
        documents.last.ref.messageId,
        5,
        ...documents
            .take(documents.length - 1)
            .map((item) => item.ref.messageId),
      ]);
      expect(await cache.list().isEmpty, isTrue);
    },
  );

  test(
    'corrupt late fragment never leaves a published plaintext file',
    () async {
      final lastPart = documents[documents.length - 2].ref;
      final bytes = storage.data[lastPart]!;
      bytes[bytes.length - 1] ^= 23;
      final progress = <int>[];
      await expectLater(
        restore().restore(
          manifestRef: documents.last.ref,
          masterKey: master,
          onProgress: (verified, _) => progress.add(verified),
        ),
        throwsA(
          isA<TvlException>().having(
            (error) => error.code,
            'code',
            TvlErrorCode.authenticationFailed,
          ),
        ),
      );
      expect(storage.released, contains(lastPart));
      expect(progress.last, lessThan(original.length));
      expect(await staging.list().isEmpty, isTrue);
      expect(await cache.list().isEmpty, isTrue);
    },
  );

  test('rejects foreign-scope candidates and never downloads them', () async {
    final firstPart = documents.first;
    storage.candidates[firstPart.name] = [
      storage.add(
        5,
        firstPart.name,
        storage.data[firstPart.ref]!,
        topic: _foreignTopic,
      ),
    ];
    await expectLater(
      restore().restore(manifestRef: documents.last.ref, masterKey: master),
      throwsA(
        isA<TvlException>().having(
          (error) => error.code,
          'code',
          TvlErrorCode.conflict,
        ),
      ),
    );
    expect(storage.released, [documents.last.ref]);
    expect(await staging.list().isEmpty, isTrue);
  });

  test('checks cache headroom before starting any download', () async {
    await expectLater(
      restore(
        availableBytes: 1,
      ).restore(manifestRef: documents.last.ref, masterKey: master),
      throwsA(isA<ProviderSpaceException>()),
    );
    expect(storage.released, isEmpty);
    expect(await staging.list().isEmpty, isTrue);
  });

  test('the default restore does not scan for renamed fragments', () async {
    final part = documents.first;
    storage.add(part.ref.messageId, 'renamed', storage.data[part.ref]!);
    await expectLater(
      restore().restore(manifestRef: documents.last.ref, masterKey: master),
      throwsA(
        isA<TvlException>().having(
          (error) => error.code,
          'code',
          TvlErrorCode.missingPart,
        ),
      ),
    );
    expect(storage.deepScanCursors, isEmpty);
    expect(storage.released, [documents.last.ref]);
  });

  test('canonical fragments skip the topic scan even when enabled', () async {
    final result = await restore().restore(
      manifestRef: documents.last.ref,
      masterKey: master,
      deepScan: true,
    );
    expect(await result.files.single.readAsBytes(), original);
    expect(storage.deepScanCursors, isEmpty);
  });

  test(
    'one deep scan recovers renamed fragments using the manifest hash',
    () async {
      final first = documents.first;
      final stored = storage.data[first.ref]!;
      final wrongIdentity = Uint8List.fromList(stored)..[12] ^= 1;
      final wrongHash = Uint8List.fromList(stored)..[stored.length - 1] ^= 1;
      final unrelated = storage.add(5, 'wrong-size', Uint8List(3));
      final wrongHeader = storage.add(6, 'wrong-identity', wrongIdentity);
      final corrupt = storage.add(7, 'corrupt', wrongHash);
      final renamed = documents.take(documents.length - 1).map((part) {
        return storage.add(
          part.ref.messageId,
          'renamed-${part.ref.messageId}.bin',
          storage.data[part.ref]!,
        );
      }).toList();
      storage.deepScanPages[null] = StoragePage([
        unrelated,
        wrongHeader,
        corrupt,
      ], 1);
      storage.deepScanPages[1] = StoragePage(renamed, null);

      final result = await restore().restore(
        manifestRef: documents.last.ref,
        masterKey: master,
        deepScan: true,
      );
      expect(await result.files.single.readAsBytes(), original);
      expect(storage.deepScanCursors, [null, 1]);
      expect(storage.released, [
        documents.last.ref,
        wrongHeader.ref,
        corrupt.ref,
        ...renamed.map((document) => document.ref),
      ]);
      expect(await cache.list().isEmpty, isTrue);
    },
  );

  test('the deep scan stops when its download budget is exhausted', () async {
    final first = documents.first;
    final bytes = storage.data[first.ref]!;
    final impostor = storage.add(5, 'impostor', Uint8List(bytes.length));
    final renamed = storage.add(first.ref.messageId, 'renamed', bytes);
    storage.deepScanPages[null] = StoragePage([impostor, renamed], null);

    await expectLater(
      restore(maxDeepScanDownloads: 1).restore(
        manifestRef: documents.last.ref,
        masterKey: master,
        deepScan: true,
      ),
      throwsA(
        isA<TvlException>().having(
          (error) => error.code,
          'code',
          TvlErrorCode.limitExceeded,
        ),
      ),
    );
    expect(storage.released, [documents.last.ref, impostor.ref]);
    expect(await staging.list().isEmpty, isTrue);
    expect(await cache.list().isEmpty, isTrue);
  });

  test('the deep scan stops at the topic page limit', () async {
    final part = documents.first;
    storage.add(part.ref.messageId, 'renamed', storage.data[part.ref]!);
    final service = restore();
    final requested = List.generate(service.maxSearchPages, (index) => index);
    for (final page in requested) {
      storage.deepScanPages[page == 0 ? null : page] = StoragePage(
        [],
        page + 1,
      );
    }

    await expectLater(
      service.restore(
        manifestRef: documents.last.ref,
        masterKey: master,
        deepScan: true,
      ),
      throwsA(
        isA<TvlException>().having(
          (error) => error.code,
          'code',
          TvlErrorCode.limitExceeded,
        ),
      ),
    );
    expect(storage.deepScanCursors, [null, ...requested.skip(1)]);
    expect(storage.released, [documents.last.ref]);
    expect(await staging.list().isEmpty, isTrue);
  });

  test(
    'the deep scan stops before exceeding its additional byte budget',
    () async {
      final first = documents.first;
      final bytes = storage.data[first.ref]!;
      final impostor = storage.add(5, 'impostor', Uint8List(bytes.length));
      final renamed = storage.add(first.ref.messageId, 'renamed', bytes);
      storage.deepScanPages[null] = StoragePage([impostor, renamed], null);

      await expectLater(
        restore(maxDeepScanExtraBytes: bytes.length).restore(
          manifestRef: documents.last.ref,
          masterKey: master,
          deepScan: true,
        ),
        throwsA(
          isA<TvlException>().having(
            (error) => error.code,
            'code',
            TvlErrorCode.limitExceeded,
          ),
        ),
      );
      expect(storage.released, [documents.last.ref, impostor.ref]);
      expect(await staging.list().isEmpty, isTrue);
    },
  );

  test('verified fragments replenish the deep scan byte budget', () async {
    final renamed = documents.take(documents.length - 1).map((part) {
      return storage.add(
        part.ref.messageId,
        'renamed-${part.ref.messageId}',
        storage.data[part.ref]!,
      );
    }).toList();
    storage.deepScanPages[null] = StoragePage(renamed, null);
    final largest = renamed.map((item) => item.size!).reduce(max);

    final result = await restore(maxDeepScanExtraBytes: largest).restore(
      manifestRef: documents.last.ref,
      masterKey: master,
      deepScan: true,
    );
    expect(await result.files.single.readAsBytes(), original);
    expect(storage.released, [
      documents.last.ref,
      ...renamed.map((document) => document.ref),
    ]);
  });
}

final class _Storage implements StorageTransport {
  _Storage(this.cache);

  final Directory cache;
  final records = <StorageDocumentRef, StorageDocument>{};
  final data = <StorageDocumentRef, Uint8List>{};
  final candidates = <String, List<StorageDocument>>{};
  final deepScanPages = <int?, StoragePage<StorageDocument, int>>{};
  final deepScanCursors = <int?>[];
  final released = <StorageDocumentRef>[];
  StorageDocumentRef? unavailable;
  StorageDocumentRef? _cached;

  StorageDocument add(
    int id,
    String name,
    Uint8List bytes, {
    StorageTopicRef topic = _topic,
  }) {
    final ref = (topic: topic, messageId: id);
    final document = StorageDocument(
      ref: ref,
      name: name,
      size: bytes.length,
      sentAt: DateTime.utc(2026),
    );
    records[ref] = document;
    data[ref] = bytes;
    return document;
  }

  @override
  Future<StorageDocument> inspectDocument(
    StorageDocumentRef ref, {
    bool includeNonstandardName = false,
  }) async =>
      records[ref] ??
      (throw const StorageTransportException(StorageTransportProblem.notFound));

  @override
  Future<StoragePage<StorageDocument, int>> listDocuments(
    StorageTopicRef topic, {
    int? cursor,
    String? fileName,
    bool includeNonstandardNames = false,
  }) async {
    expect(topic, _topic);
    if (includeNonstandardNames) {
      expect(fileName, isNull);
      deepScanCursors.add(cursor);
      return deepScanPages[cursor]!;
    }
    final selected =
        candidates[fileName] ??
        records.values.where((document) => document.name == fileName).toList();
    return StoragePage(selected, null);
  }

  @override
  Future<File> downloadDocument(
    StorageDocumentRef ref, {
    bool includeNonstandardName = false,
  }) async {
    expect(_cached, isNull);
    expect(ref.topic, _topic);
    if (ref == unavailable) {
      throw const StorageTransportException(
        StorageTransportProblem.unavailable,
      );
    }
    if (!includeNonstandardName) {
      expect(
        records[ref]!.name,
        matches(r'^[0-9a-f]{32}(?:\.tvlm|_\d{6}\.tvlf)$'),
      );
    }
    _cached = ref;
    return File('${cache.path}/download').writeAsBytes(data[ref]!);
  }

  @override
  Future<void> releaseDownloadedDocument(StorageDocumentRef ref) async {
    expect(_cached, ref);
    _cached = null;
    released.add(ref);
    await File('${cache.path}/download').delete();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
