@TestOn('linux')
library;

import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:tevelum/adapters/sqlite/remote_catalog.dart';
import 'package:tevelum/services/local_vault.dart';
import 'package:tevelum/services/forum_folders.dart';
import 'package:tevelum/services/local_catalog.dart';
import 'package:tevelum/services/provider_archive.dart';
import 'package:tevelum/services/remote_manifest_index.dart';
import 'package:tevelum/services/storage_transport.dart';
import 'package:tevelum/services/telegram_restore_export_stage.dart';
import 'package:tevelum/services/telegram_restore_jobs.dart';
import 'package:tevelum/services/transfer_activity.dart';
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
    'sync uses the unlocked catalog and never downloads file fragments',
    () async {
      final catalog = await LocalCatalog.unlock(vault, _password);
      addTearDown(catalog.close);
      final ref = storage.manifest;
      final candidate = storage._documents[ref]!;
      storage._documents[ref] = StorageDocument(
        ref: ref,
        name: candidate.name,
        size: candidate.size,
        sentAt: candidate.sentAt,
        revision: '0:fixture',
      );
      final jobs = createJobs();
      await jobs.syncTopic(
        catalog: catalog,
        topic: _topic,
        isCancelled: () => false,
      );
      await jobs.syncTopic(
        catalog: catalog,
        topic: _topic,
        isCancelled: () => false,
      );
      expect(storage.released, [ref]);
      expect((await catalog.cachedManifests(_topic)).items.single.ref, ref);

      final snapshot = await catalog.sealForumSnapshot(
        _topic.scope,
        ForumFolders(null, _topic.scope).encodeState(),
      );
      final newRoot = await Directory.systemTemp.createTemp(
        'tevelum-sync-recovery-',
      );
      addTearDown(() => newRoot.delete(recursive: true));
      final recoveredVault = LocalVault(directory: () async => newRoot);
      await recoveredVault.create(await vault.readWrapper());
      final recovered = await LocalCatalog.unlock(recoveredVault, _password);
      addTearDown(recovered.close);
      await recovered.createFolder('Ungesicherter Ordner');
      await recovered.openForumSnapshot(
        _topic.scope,
        snapshot.name,
        snapshot.bytes,
        restore: true,
      );
      expect((await recovered.cachedManifests(_topic)).items.single.ref, ref);
      expect(
        (await recovered.search('Ungesicherter')).single.name,
        'Ungesicherter Ordner',
      );

      // A fresh installation uses the authenticated scan marker to avoid
      // revisiting older document pages during delta sync.
      storage.rebuildPages = {
        null: StoragePage([storage._documents[ref]!], ref.messageId),
      };
      await jobs.syncTopic(
        catalog: recovered,
        topic: _topic,
        isCancelled: () => false,
        reconcile: false,
      );
      expect(storage.rebuildRequests, [null]);
      storage.rebuildPages = null;

      storage._documents.remove(ref);
      await jobs.syncTopic(
        catalog: catalog,
        topic: _topic,
        isCancelled: () => false,
      );
      expect((await catalog.cachedManifests(_topic)).items, isEmpty);
      expect(storage.released, [ref]);
      expect(storage.deleted, isEmpty);
    },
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
      addTearDown(restored.discard);
      expect(await restored.files.single.readAsBytes(), original);
      expect(restored.manifest.name, 'fixture.bin');
      expect(storage.released, [storage.manifest, storage.fragment]);
      expect(checks, hasLength(2));
      expect(await cache.list().isEmpty, isTrue);
    },
  );

  test(
    'reclaims an abandoned export while retaining another verified file',
    () async {
      final abandoned = await staging.createTemp(
        'tvl-stage-telegram-${pid + 1}-',
      );
      await File('${abandoned.path}.lease').writeAsBytes([1]);
      await File('${abandoned.path}/fixture.bin').writeAsBytes([42]);
      final unrelated = await staging.createTemp('tvl-stage-');
      final first = await createJobs().restore(
        password: _password,
        manifestRef: storage.manifest,
      );
      addTearDown(first.discard);
      expect(await abandoned.exists(), isFalse);
      expect(await File('${abandoned.path}.lease').exists(), isFalse);
      expect(await unrelated.exists(), isTrue);

      final stagePath = staging.path;
      await Isolate.run(() async {
        final stage = await TelegramRestoreExportStage.create(
          Directory(stagePath),
        );
        await stage.discard();
      });

      final second = await createJobs().restore(
        password: _password,
        manifestRef: storage.manifest,
      );
      addTearDown(second.discard);
      expect(await first.files.single.readAsBytes(), original);
      expect(await second.files.single.readAsBytes(), original);
      await second.discard();
      expect(await second.directory.exists(), isFalse);
      expect(await File('${second.directory.path}.lease').exists(), isFalse);
      expect(await first.files.single.readAsBytes(), original);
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

  test('passes explicit renamed-fragment search to the worker', () async {
    final ref = storage.fragment;
    final document = storage._documents[ref]!;
    storage._documents[ref] = StorageDocument(
      ref: ref,
      name: 'Renamed document.bin',
      size: document.size,
      sentAt: document.sentAt,
    );
    final restored = await createJobs().restore(
      password: _password,
      manifestRef: storage.manifest,
      deepScan: true,
    );
    addTearDown(restored.discard);
    expect(await restored.files.single.readAsBytes(), original);
    expect(storage.released, [storage.manifest, ref]);
  });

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
    expect(
      TransferActivity.instance.entries.value.first.phase,
      TransferPhase.needsSpace,
    );
  });

  test('reports an interrupted Telegram restore as waiting', () async {
    storage.onInspected = () {
      throw const StorageTransportException(
        StorageTransportProblem.unavailable,
      );
    };
    await expectLater(
      createJobs().restore(password: _password, manifestRef: storage.manifest),
      throwsA(isA<StorageTransportException>()),
    );
    expect(
      TransferActivity.instance.entries.value.first.phase,
      TransferPhase.waiting,
    );
  });

  Future<RemoteManifestRevision> selectManifest(
    TelegramRestoreJobs jobs,
  ) async {
    final result = await jobs.inspectPage(password: _password, topic: _topic);
    return result.items.single.revisions.single;
  }

  Future<CachedRemoteManifest> cacheManifest(TelegramRestoreJobs jobs) async {
    await selectManifest(jobs);
    return (await jobs.cachedPage(
      password: _password,
      topic: _topic,
    )).items.single;
  }

  test(
    'rebuilds in durable batches and overlaps the current first page',
    () async {
      final jobs = createJobs();
      storage.rebuildPages = {
        null: StoragePage([storage._documents[storage.manifest]!], 100),
        100: const StoragePage([], 90),
        90: const StoragePage([], 80),
        80: const StoragePage([], 70),
        70: const StoragePage([], null),
      };
      expect(await jobs.rebuildCatalog(password: _password, topic: _topic), (
        completed: false,
        scannedPages: 4,
      ));
      expect(storage.rebuildRequests, [null, 100, 90, 80]);
      storage.rebuildRequests.clear();
      expect(
        await createJobs().rebuildCatalog(password: _password, topic: _topic),
        (completed: true, scannedPages: 1),
      );
      expect(storage.rebuildRequests, [null, 70]);
      storage.rebuildRequests.clear();
      expect(await jobs.rebuildCatalog(password: _password, topic: _topic), (
        completed: true,
        scannedPages: 0,
      ));
      expect(storage.rebuildRequests, isEmpty);
      final page = await jobs.cachedPage(password: _password, topic: _topic);
      expect(page.items.single.metadata.name, 'fixture.bin');
    },
  );

  test('interrupted rebuild resumes at the last committed cursor', () async {
    final jobs = createJobs();
    var cancelled = false;
    storage.rebuildPages = {
      null: StoragePage([storage._documents[storage.manifest]!], 100),
      100: const StoragePage([], null),
    };
    storage.onListRebuild = (cursor) {
      if (cursor == 100) cancelled = true;
    };
    await expectLater(
      jobs.rebuildCatalog(
        password: _password,
        topic: _topic,
        isCancelled: () => cancelled,
      ),
      throwsA(isA<TelegramRestoreCancelled>()),
    );
    storage.rebuildRequests.clear();
    expect(
      await createJobs().rebuildCatalog(password: _password, topic: _topic),
      (completed: true, scannedPages: 1),
    );
    expect(storage.rebuildRequests, [null, 100]);
  });

  test(
    'rechecks the exact cached message and indexes an authenticated edit',
    () async {
      final jobs = createJobs();
      final prior = await cacheManifest(jobs);
      final sodium = await LocalVault.openSodium();
      final codec = TvlCodec(sodium, LocalVault.sodiumLibrary());
      final key = TvlVaultCrypto(
        sodium,
      ).unwrap(await vault.readWrapper(), _password);
      try {
        final old = storage._data[prior.ref]!;
        final header = TvlHeader.decode(old.sublist(0, TvlHeader.length));
        final plaintext = await codec
            .decode(
              Stream.value(old),
              masterKey: key,
              expectedKind: TvlKind.manifest,
            )
            .expand((chunk) => chunk)
            .toList();
        final json = jsonDecode(utf8.decode(plaintext)) as Map<String, dynamic>;
        json['name'] = 'updated.bin';
        final renewed = await codec
            .encode(
              Stream.value(utf8.encode(jsonEncode(json))),
              masterKey: key,
              kind: TvlKind.manifest,
              objectId: header.objectId,
            )
            .expand((chunk) => chunk)
            .toList();
        storage.replaceBytes(prior.ref, Uint8List.fromList(renewed));
      } finally {
        key.dispose();
      }
      storage.released.clear();
      storage.downloadBounds.clear();
      storage.rejectListing = true;

      final changed = await jobs.recheckCachedManifest(
        password: _password,
        cached: prior,
      );
      expect(changed.revisions.single.document.ref, prior.ref);
      expect(changed.revisions.single.manifest.name, 'updated.bin');
      final persisted = (await jobs.cachedPage(
        password: _password,
        topic: _topic,
      )).items.single;
      expect(persisted.metadata.name, 'updated.bin');
      expect(persisted.fingerprint, isNot(prior.fingerprint));
      expect(storage.released, [prior.ref]);
      expect(storage.downloadBounds, [storage._data[prior.ref]!.length]);
      expect(await cache.list().isEmpty, isTrue);
    },
  );

  test('tombstones a cached row when its scoped message is gone', () async {
    final jobs = createJobs();
    final prior = await cacheManifest(jobs);
    storage._documents.remove(prior.ref);
    storage._data.remove(prior.ref);
    storage.rejectListing = true;

    final gone = await jobs.recheckCachedManifest(
      password: _password,
      cached: prior,
    );
    expect(gone.status, RemoteManifestStatus.missing);
    expect(gone.revisions, isEmpty);
    expect(
      (await jobs.cachedPage(password: _password, topic: _topic)).items,
      isEmpty,
    );
  });

  test(
    'preserves cached evidence when the current envelope is unverified',
    () async {
      final jobs = createJobs();
      final prior = await cacheManifest(jobs);
      final corrupt = Uint8List.fromList(storage._data[prior.ref]!)
        ..[TvlHeader.length + 10] ^= 1;
      storage.replaceBytes(prior.ref, corrupt);

      final unverified = await jobs.recheckCachedManifest(
        password: _password,
        cached: prior,
      );
      expect(unverified.status, RemoteManifestStatus.unverified);
      expect(unverified.revisions, isEmpty);
      expect(
        (await jobs.cachedPage(
          password: _password,
          topic: _topic,
        )).items.single,
        prior,
      );
    },
  );

  test('a missing download alone cannot tombstone a cached row', () async {
    final jobs = createJobs();
    final prior = await cacheManifest(jobs);
    storage.rejectDownload = true;

    final result = await jobs.recheckCachedManifest(
      password: _password,
      cached: prior,
    );
    expect(result.status, RemoteManifestStatus.unverified);
    expect(
      (await jobs.cachedPage(password: _password, topic: _topic)).items.single,
      prior,
    );
  });

  test('cancelled recheck does not publish a tombstone', () async {
    final jobs = createJobs();
    final prior = await cacheManifest(jobs);
    storage._documents.remove(prior.ref);
    var cancelled = false;
    storage.onInspected = () => cancelled = true;

    await expectLater(
      jobs.recheckCachedManifest(
        password: _password,
        cached: prior,
        isCancelled: () => cancelled,
      ),
      throwsA(isA<TelegramRestoreCancelled>()),
    );
    expect(
      (await jobs.cachedPage(password: _password, topic: _topic)).items.single,
      prior,
    );
  });

  test('renames in the worker and refreshes the encrypted cache', () async {
    final jobs = createJobs();
    final selected = await selectManifest(jobs);
    storage.downloadBounds.clear();
    var cancelled = false;
    storage.afterReplace = () => cancelled = true;
    final renamed = await jobs.renameManifest(
      password: _password,
      revision: selected,
      name: 'renamed.bin',
      isCancelled: () => cancelled,
    );
    expect(renamed.revisions.single.manifest.name, 'renamed.bin');
    expect(storage.replaced, [selected.document.ref]);
    expect(storage.downloadBounds, isNotEmpty);
    final cached = await jobs.cachedPage(password: _password, topic: _topic);
    expect(cached.items.single.metadata.name, 'renamed.bin');
    expect(await staging.list().isEmpty, isTrue);
    expect(await cache.list().isEmpty, isTrue);

    await expectLater(
      jobs.deleteManifest(
        password: _password,
        revision: selected,
        confirmed: true,
      ),
      throwsA(
        isA<TvlException>().having(
          (error) => error.code,
          'code',
          TvlErrorCode.conflict,
        ),
      ),
    );
    expect(storage.deleted, isEmpty);
  });

  test('rejects a new envelope for the same authenticated metadata', () async {
    final jobs = createJobs();
    final selected = await selectManifest(jobs);
    final sodium = await LocalVault.openSodium();
    final codec = TvlCodec(sodium, LocalVault.sodiumLibrary());
    final key = TvlVaultCrypto(
      sodium,
    ).unwrap(await vault.readWrapper(), _password);
    try {
      final ref = selected.document.ref;
      final original = storage._data[ref]!;
      final header = TvlHeader.decode(original.sublist(0, TvlHeader.length));
      final plaintext = codec.decode(
        Stream.value(original),
        masterKey: key,
        expectedKind: TvlKind.manifest,
      );
      final renewed = await codec
          .encode(
            plaintext,
            masterKey: key,
            kind: TvlKind.manifest,
            objectId: header.objectId,
          )
          .expand((chunk) => chunk)
          .toList();
      storage._data[ref] = Uint8List.fromList(renewed);
      final current = await selectManifest(jobs);
      expect(current.fingerprint, selected.fingerprint);
      expect(current.envelopeFingerprint, isNot(selected.envelopeFingerprint));
      await expectLater(
        jobs.deleteManifest(
          password: _password,
          revision: selected,
          confirmed: true,
        ),
        throwsA(
          isA<TvlException>().having(
            (error) => error.code,
            'code',
            TvlErrorCode.conflict,
          ),
        ),
      );
      expect(storage.deleted, isEmpty);
    } finally {
      key.dispose();
    }
  });

  test(
    'removes staged ciphertext when cancelled at the dispatch boundary',
    () async {
      final jobs = createJobs();
      final selected = await selectManifest(jobs);
      var releases = 0;
      var stagedAtCancellation = false;
      storage.onReleased = (_) {
        releases++;
        if (releases == 3) {
          stagedAtCancellation = staging.listSync().isNotEmpty;
        }
      };
      await expectLater(
        jobs.renameManifest(
          password: _password,
          revision: selected,
          name: 'renamed.bin',
          isCancelled: () => stagedAtCancellation,
        ),
        throwsA(isA<TelegramRestoreCancelled>()),
      );
      expect(stagedAtCancellation, isTrue);
      expect(storage.replaced, isEmpty);
      expect(await staging.list().isEmpty, isTrue);
      expect(await cache.list().isEmpty, isTrue);
    },
  );

  test(
    'cancels rename before dispatch and cleans up its bounded lease',
    () async {
      final jobs = createJobs();
      final selected = await selectManifest(jobs);
      var cancelled = false;
      storage.onDownloaded = (_) => cancelled = true;
      await expectLater(
        jobs.renameManifest(
          password: _password,
          revision: selected,
          name: 'renamed.bin',
          isCancelled: () => cancelled,
        ),
        throwsA(isA<TelegramRestoreCancelled>()),
      );
      expect(storage.replaced, isEmpty);
      expect(await staging.list().isEmpty, isTrue);
      expect(await cache.list().isEmpty, isTrue);
    },
  );

  test(
    'tombstones confirmed deletion and leaves encrypted fragments intact',
    () async {
      final jobs = createJobs();
      final selected = await selectManifest(jobs);
      final fragment = storage.fragment;
      await expectLater(
        jobs.deleteManifest(
          password: _password,
          revision: selected,
          confirmed: false,
        ),
        throwsA(
          isA<StorageTransportException>().having(
            (error) => error.problem,
            'problem',
            StorageTransportProblem.forbidden,
          ),
        ),
      );
      expect(storage.deleted, isEmpty);

      var cancelled = false;
      storage.afterDelete = () => cancelled = true;
      final result = await jobs.deleteManifest(
        password: _password,
        revision: selected,
        confirmed: true,
        isCancelled: () => cancelled,
      );
      expect(result.retainedFragments, 1);
      expect(storage.deleted, [selected.document.ref]);
      expect(storage._documents.keys, [fragment]);
      final cached = await jobs.cachedPage(password: _password, topic: _topic);
      expect(cached.items, isEmpty);
    },
  );
}

final class _Storage implements StorageTransport, BoundedStorageDownloads {
  _Storage(this._cache);

  final Directory _cache;
  final _documents = <StorageDocumentRef, StorageDocument>{};
  final _data = <StorageDocumentRef, Uint8List>{};
  final released = <StorageDocumentRef>[];
  final replaced = <StorageDocumentRef>[];
  final deleted = <StorageDocumentRef>[];
  final downloadBounds = <int>[];
  void Function(StorageDocumentRef)? onDownloaded;
  void Function(StorageDocumentRef)? onReleased;
  void Function()? afterReplace;
  void Function()? afterDelete;
  bool rejectListing = false;
  bool rejectDownload = false;
  void Function()? onInspected;
  Map<int?, StoragePage<StorageDocument, int>>? rebuildPages;
  final rebuildRequests = <int?>[];
  void Function(int? cursor)? onListRebuild;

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

  void replaceBytes(StorageDocumentRef ref, Uint8List bytes) {
    final previous = _documents[ref]!;
    _documents[ref] = StorageDocument(
      ref: ref,
      name: previous.name,
      size: bytes.length,
      sentAt: previous.sentAt,
    );
    _data[ref] = bytes;
  }

  @override
  Future<StorageDocument> inspectDocument(
    StorageDocumentRef ref, {
    bool includeNonstandardName = false,
  }) async {
    onInspected?.call();
    return _documents[ref] ??
        (throw const StorageTransportException(
          StorageTransportProblem.notFound,
        ));
  }

  @override
  Future<StoragePage<StorageDocument, int>> listDocuments(
    StorageTopicRef topic, {
    int? cursor,
    String? fileName,
    bool includeNonstandardNames = false,
  }) async {
    if (rejectListing) throw StateError('Exact recheck requested a page');
    if (rebuildPages case final pages?) {
      rebuildRequests.add(cursor);
      onListRebuild?.call(cursor);
      return pages[cursor]!;
    }
    return StoragePage(
      _documents.values
          .where(
            (item) =>
                item.ref.topic == topic &&
                (fileName == null || item.name == fileName),
          )
          .toList(),
      null,
    );
  }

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
  Future<File> downloadDocumentBounded(
    StorageDocumentRef ref, {
    required int maxBytes,
    bool includeNonstandardName = false,
  }) {
    if (rejectDownload)
      throw const StorageTransportException(StorageTransportProblem.notFound);
    expect(_data[ref]!.length, lessThanOrEqualTo(maxBytes));
    downloadBounds.add(maxBytes);
    return downloadDocument(
      ref,
      includeNonstandardName: includeNonstandardName,
    );
  }

  @override
  Future<void> releaseDownloadedDocument(StorageDocumentRef ref) async {
    await _file(ref).delete();
    released.add(ref);
    onReleased?.call(ref);
  }

  @override
  Future<StorageDocument> replaceManifest(
    StorageDocumentRef ref,
    File staged,
  ) async {
    final prior = _documents[ref]!;
    final bytes = await staged.readAsBytes();
    final updated = StorageDocument(
      ref: ref,
      name: prior.name,
      size: bytes.length,
      sentAt: prior.sentAt,
    );
    _documents[ref] = updated;
    _data[ref] = bytes;
    replaced.add(ref);
    afterReplace?.call();
    return updated;
  }

  @override
  Future<void> deleteDocument(
    StorageDocumentRef ref, {
    required bool confirmed,
  }) async {
    expect(confirmed, isTrue);
    _documents.remove(ref);
    _data.remove(ref);
    deleted.add(ref);
    afterDelete?.call();
  }

  File _file(StorageDocumentRef ref) => File('${_cache.path}/${ref.messageId}');

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
