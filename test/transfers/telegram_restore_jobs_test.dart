@TestOn('linux')
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:tevelum/services/local_vault.dart';
import 'package:tevelum/services/provider_archive.dart';
import 'package:tevelum/services/remote_manifest_index.dart';
import 'package:tevelum/services/storage_transport.dart';
import 'package:tevelum/services/telegram_restore_jobs.dart';
import 'package:tvl_core/tvl_core.dart';

const _topic = (scope: (accountId: 3, chatId: -100123), topicId: 11);
const _password = 'fixture passphrase';

void main() {
  late Directory root;
  late Directory staging;
  late Directory cache;
  late LocalVault vault;
  late _Storage storage;
  late Uint8List original;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('tevelum-restore-worker-');
    addTearDown(() => root.delete(recursive: true));
    staging = await Directory('${root.path}/stage').create();
    cache = await Directory('${root.path}/cache').create();
    vault = LocalVault(directory: () async => root);
    storage = _Storage(cache);
    original = Uint8List.fromList([1, 2, 3, 4, 5]);
    final setup = await vault.prepare(_password);
    await vault.create(setup.wrapper);

    final sodium = await LocalVault.openSodium();
    final master = TvlVaultCrypto(sodium).recover(setup.recoveryCode);
    try {
      final archive = TvlArchive(
        sodium,
        TvlCodec(sodium, LocalVault.sodiumLibrary()),
      );
      var readCompleted = false;
      await archive.encrypt(
        masterKey: master,
        name: 'fixture.bin',
        size: original.length,
        read: (_) async {
          if (readCompleted) return Uint8List(0);
          readCompleted = true;
          return original;
        },
        write: (name, stream) async {
          final bytes = await stream.expand((chunk) => chunk).toList();
          storage.add(name, Uint8List.fromList(bytes));
        },
      );
    } finally {
      master.dispose();
    }
  });

  TelegramRestoreJobs createJobs({Future<int> Function()? availableBytes}) =>
      TelegramRestoreJobs(
        vault,
        storage,
        temporaryDirectory: () async => staging,
        availableBytes: availableBytes,
      );

  test(
    'keeps transport on its owner isolate and returns verified private output',
    () async {
      final checks = <int>[];
      final restored = await createJobs(
        availableBytes: () async {
          checks.add(100000);
          return checks.last;
        },
      ).restore(password: _password, manifestRef: storage.manifest);
      expect(await restored.files.single.readAsBytes(), original);
      expect(restored.manifest.name, 'fixture.bin');
      expect(storage.released, [storage.manifest, storage.fragment]);
      expect(checks, hasLength(2));
      expect(await cache.list().isEmpty, isTrue);
    },
  );

  test(
    'route loss during download releases the lease and removes the stage',
    () async {
      var cancelled = false;
      storage.onDownloaded = (ref) {
        if (ref == storage.fragment) cancelled = true;
      };
      await expectLater(
        createJobs().restore(
          password: _password,
          manifestRef: storage.manifest,
          isCancelled: () => cancelled,
        ),
        throwsA(isA<TelegramRestoreCancelled>()),
      );
      expect(storage.released, [storage.manifest, storage.fragment]);
      expect(await staging.list().isEmpty, isTrue);
      expect(await cache.list().isEmpty, isTrue);
    },
  );

  test(
    'route loss after the final release discards a completed result',
    () async {
      var cancelled = false;
      storage.onReleased = (ref) {
        if (ref == storage.fragment) cancelled = true;
      };
      await expectLater(
        createJobs().restore(
          password: _password,
          manifestRef: storage.manifest,
          isCancelled: () => cancelled,
        ),
        throwsA(isA<TelegramRestoreCancelled>()),
      );
      expect(await staging.list().isEmpty, isTrue);
      expect(await cache.list().isEmpty, isTrue);
    },
  );

  test(
    'inspects only authenticated manifests on the worker without staging plaintext',
    () async {
      final page = await createJobs().inspectPage(
        password: _password,
        topic: _topic,
      );
      final result = page.items.single;
      expect(result.status, RemoteManifestStatus.authenticated);
      expect(result.revisions.single.manifest.name, 'fixture.bin');
      final cached = await createJobs().cachedPage(
        password: _password,
        topic: _topic,
      );
      expect(cached.items.single.metadata.name, 'fixture.bin');
      expect(cached.items.single.ref, storage.manifest);

      expect(storage.released, [storage.manifest]);
      expect(await staging.list().isEmpty, isTrue);
      expect(await cache.list().isEmpty, isTrue);
    },
  );

  test('preserves typed cache space failure across isolates', () async {
    await expectLater(
      createJobs(
        availableBytes: () async => 0,
      ).restore(password: _password, manifestRef: storage.manifest),
      throwsA(isA<ProviderSpaceException>()),
    );
    expect(storage.released, isEmpty);
  });
}

final class _Storage implements StorageTransport {
  _Storage(this._cache);

  final Directory _cache;
  final _documents = <StorageDocumentRef, StorageDocument>{};
  final _data = <StorageDocumentRef, Uint8List>{};
  final released = <StorageDocumentRef>[];
  void Function(StorageDocumentRef)? onDownloaded;
  void Function(StorageDocumentRef)? onReleased;

  StorageDocumentRef get manifest => _documents.keys.last;
  StorageDocumentRef get fragment => _documents.keys.first;

  void add(String name, Uint8List bytes) {
    final ref = (topic: _topic, messageId: 10 + _documents.length);
    _documents[ref] = StorageDocument(
      ref: ref,
      name: name,
      size: bytes.length,
      sentAt: DateTime.utc(2026),
    );
    _data[ref] = bytes;
  }

  @override
  Future<StorageDocument> inspectDocument(
    StorageDocumentRef ref, {
    bool includeNonstandardName = false,
  }) async => _documents[ref]!;

  @override
  Future<StoragePage<StorageDocument, int>> listDocuments(
    StorageTopicRef topic, {
    int? cursor,
    String? fileName,
    bool includeNonstandardNames = false,
  }) async => StoragePage(
    _documents.values
        .where(
          (item) =>
              item.ref.topic == topic &&
              (fileName == null || item.name == fileName),
        )
        .toList(),
    null,
  );

  @override
  Future<File> downloadDocument(
    StorageDocumentRef ref, {
    bool includeNonstandardName = false,
  }) async {
    final file = await _file(ref).writeAsBytes(_data[ref]!);
    onDownloaded?.call(ref);
    return file;
  }

  @override
  Future<void> releaseDownloadedDocument(StorageDocumentRef ref) async {
    await _file(ref).delete();
    released.add(ref);
    onReleased?.call(ref);
  }

  File _file(StorageDocumentRef ref) => File('${_cache.path}/${ref.messageId}');

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
