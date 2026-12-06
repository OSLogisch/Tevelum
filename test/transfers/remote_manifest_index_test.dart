@TestOn('linux')
library;

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:sodium/sodium.dart';
import 'package:tevelum/adapters/sqlite/catalog_repository.dart';
import 'package:tevelum/adapters/sqlite/native_sqlite.dart';
import 'package:tevelum/adapters/sqlite/remote_catalog.dart';
import 'package:tevelum/services/local_archive_inputs.dart';
import 'package:tevelum/services/local_vault.dart';
import 'package:tevelum/services/offline_remote_catalog.dart';
import 'package:tevelum/services/provider_archive.dart';
import 'package:tevelum/services/remote_manifest_index.dart';
import 'package:tevelum/services/storage_transport.dart';
import 'package:tvl_core/tvl_core.dart';

const _topic = (scope: (accountId: 3, chatId: -100123), topicId: 11);
const _foreign = (scope: (accountId: 4, chatId: -100123), topicId: 11);
final _id = '00' * 16;

void main() {
  late Sodium sodium;
  late TvlCodec codec;
  late TvlArchive archive;
  late SecureKey master;
  late _Transport transport;

  setUpAll(() async {
    configureNativeSqlite();
    final library = DynamicLibrary.open('libsodium.so.23');
    sodium = await SodiumInit.init(() => library);
    codec = TvlCodec(sodium, library);
    archive = TvlArchive(sodium, codec);
  });

  setUp(() async {
    master = sodium.secureRandom(32);
    addTearDown(master.dispose);
    final cache = await Directory.systemTemp.createTemp(
      'tevelum-index-fixture-',
    );
    addTearDown(() => cache.delete(recursive: true));
    transport = _Transport(cache);
  });

  Future<Uint8List> fixture({
    String name = 'Archiv.txt',
    bool differentId = false,
    int hint = 12,
  }) async {
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in codec.encode(
      Stream.value(
        utf8.encode(
          jsonEncode({
            'version': 1,
            'id': differentId ? 'ab' * 16 : _id,
            'name': name,
            'size': '1',
            'mime': 'text/plain',
            'created': null,
            'modified': null,
            'uploaded': '2026-11-27T00:00:00.000Z',
            'compression': 'raw',
            'count': 1,
            'parts': [
              {
                'n': 1,
                'plain': '1',
                'stored': '83',
                'hash': 'a' * 64,
                'messageId': '$hint',
              },
            ],
            'contentHash': 'b' * 64,
          }),
        ),
      ),
      kind: TvlKind.manifest,
      objectId: Uint8List(16)..fillRange(0, 16, differentId ? 0xab : 0),
      masterKey: master,
    )) {
      bytes.add(chunk);
    }
    return bytes.takeBytes();
  }

  RemoteManifestIndex index({int? free}) => RemoteManifestIndex(
    transport,
    archive,
    sodium,
    _topic,
    availableBytes: free == null ? null : () async => free,
  );

  SqliteRemoteCatalog openCache(
    String path, {
    StorageTopicRef topic = _topic,
  }) => SqliteRemoteCatalog.open(
    path: path,
    sodium: sodium,
    masterKey: master,
    installationId: Uint8List(16),
    workspace: 'f' * 32,
    topic: topic,
  );

  test(
    'downloads only changed manifest revisions after reopening the cache',
    () async {
      final path = '${transport.cache.path}/remote.sqlite3';
      final original = transport.add(
        10,
        '$_id.tvlm',
        await fixture(),
        revision: '0:a',
      );
      final copy = transport.add(
        9,
        '$_id.tvlm',
        await fixture(),
        revision: '0:b',
      );
      transport.pages[null] = StoragePage([original, copy], null);
      final reader = index();
      final first = openCache(path);
      first.putPage(
        (await reader.scanPage(
          masterKey: master,
          alreadyIndexed: first.alreadyIndexed,
        )).items,
      );
      first.close();

      final reopened = openCache(path);
      addTearDown(reopened.close);
      final edited = transport.add(
        10,
        '$_id.tvlm',
        await fixture(name: 'Geändert.txt'),
        revision: '1:c',
      );
      transport.pages[null] = StoragePage([edited, copy], null);
      transport.downloads.clear();
      final delta = await reader.scanPage(
        masterKey: master,
        alreadyIndexed: reopened.alreadyIndexed,
      );
      reopened.putPage(delta.items);
      expect(transport.downloads, [edited.ref]);
      expect(reopened.readPage().items.last.metadata.name, 'Geändert.txt');
      expect(
        (await reader.scanPage(
          masterKey: master,
          alreadyIndexed: reopened.alreadyIndexed,
        )).items,
        isEmpty,
      );
      expect(transport.downloads, [edited.ref]);
    },
  );

  test(
    'enumerates selected group topics and opens authenticated files offline',
    () async {
      final root = transport.cache;
      final vault = LocalVault(directory: () async => root);
      const password = 'fixture catalog password';
      await vault.create(
        TvlVaultCrypto(await LocalVault.openSodium()).wrap(master, password),
      );
      final reader = await OfflineRemoteCatalog.unlock(
        vault,
        password,
        _topic.scope,
      );
      addTearDown(reader.close);
      final path = '${root.path}/remote-catalog.sqlite3';
      expect((await reader.topics()).items, isEmpty);
      expect(await File(path).exists(), isFalse);

      final payload = await fixture();
      final installationId = Uint8List(16);
      await File('${root.path}/installation-id').writeAsBytes(installationId);
      final workspace = LocalArchiveInputs.hex(
        sodium.crypto
            .genericHash(
              message: TvlKeyDomains.vault(),
              key: master,
              outLen: 32,
            )
            .sublist(0, 16),
      );

      Future<void> seed(StorageTopicRef topic, String vaultWorkspace) async {
        final source = _Transport(root, expectedTopic: topic);
        final item = source.add(9, '$_id.tvlm', payload, topic: topic);
        source.pages[null] = StoragePage([item], null);
        final indexed = await RemoteManifestIndex(
          source,
          archive,
          sodium,
          topic,
        ).scanPage(masterKey: master);
        final cache = SqliteRemoteCatalog.open(
          path: path,
          sodium: sodium,
          masterKey: master,
          installationId: installationId,
          workspace: vaultWorkspace,
          topic: topic,
        );
        try {
          cache.putPage(indexed.items);
        } finally {
          cache.close();
        }
      }

      await seed(_topic, workspace);
      await seed((scope: _topic.scope, topicId: 15), workspace);
      await seed((
        scope: (accountId: 3, chatId: -100124),
        topicId: 21,
      ), workspace);
      await seed((scope: _foreign.scope, topicId: 22), workspace);
      await seed((scope: _topic.scope, topicId: 23), 'f' * 32);

      expect((await reader.topics()).items, [11, 15]);
      final first = SqliteRemoteCatalog.readTopics(
        path: path,
        sodium: sodium,
        masterKey: master,
        installationId: installationId,
        workspace: workspace,
        scope: _topic.scope,
        limit: 1,
      );
      expect(first.items, [11]);
      expect((await reader.topics(after: first.next)).items, [15]);
      expect(
        (await reader.manifests(15)).items.single.metadata.name,
        'Archiv.txt',
      );
      expect((await reader.manifests(21)).items, isEmpty);
      expect((await reader.manifests(22)).items, isEmpty);
      expect((await reader.manifests(23)).items, isEmpty);
    },
  );

  test(
    'caches encrypted distinct revisions across pages and reopens offline',
    () async {
      final a = transport.add(
        9,
        '$_id.tvlm',
        await fixture(name: 'Private name.txt'),
      );
      final b = transport.add(
        8,
        '$_id.tvlm',
        await fixture(name: 'Older name.txt'),
      );
      transport.pages[null] = StoragePage([a], 8);
      transport.pages[8] = StoragePage([b], null);
      final first = await index().scanPage(masterKey: master);
      final second = await index().scanPage(
        masterKey: master,
        cursor: first.next,
      );
      final path = '${transport.cache.path}/catalog.sqlite3';
      final cache = openCache(path);
      cache.putPage(first.items);
      cache.putPage(second.items);
      cache.putPage(first.items);
      cache.close();

      final file = await File(path).readAsBytes();
      expect(latin1.decode(file), isNot(contains('Private name.txt')));
      expect(latin1.decode(file), isNot(contains('Older name.txt')));
      final reopen = openCache(path);
      addTearDown(reopen.close);
      final page = reopen.readPage(limit: 1);
      expect(page.items.single.ref, b.ref);
      expect(page.items.single.metadata.name, 'Older name.txt');
      final tail = reopen.readPage(after: page.next, limit: 1);
      expect(tail.items.single.ref, a.ref);
      expect(tail.items.single.metadata.name, 'Private name.txt');
      expect(
        tail.items.single.fingerprint,
        isNot(page.items.single.fingerprint),
      );
      expect(tail.next, isNull);

      final foreign = openCache(path, topic: _foreign);
      addTearDown(foreign.close);
      expect(foreign.readPage().items, isEmpty);
      expect(() => foreign.putPage(first.items), throwsArgumentError);
    },
  );

  test(
    'blocks stale scan resurrection after an exact confirmed deletion',
    () async {
      final a = transport.add(9, '$_id.tvlm', await fixture());
      final b = transport.add(
        8,
        '$_id.tvlm',
        await fixture(name: 'Unverified.txt'),
      );
      transport.data[b.ref]![TvlHeader.length + 8] ^= 1;
      transport.pages[null] = StoragePage([a, b], null);
      final page = await index().scanPage(masterKey: master);
      final path = '${transport.cache.path}/catalog.sqlite3';
      final cache = openCache(path);
      cache.putPage(page.items);
      final revision = cache.readPage().items.single;
      expect(revision.ref, a.ref);
      expect(cache.lookupTrashFile(revision.objectId), (
        name: revision.metadata.name,
        deleted: false,
      ));
      expect(
        cache.recordVerifiedDeletion(a.ref, expectedFingerprint: '0' * 64),
        isFalse,
      );
      expect(
        cache.recordVerifiedDeletion(
          a.ref,
          expectedFingerprint: revision.fingerprint,
        ),
        isTrue,
      );
      expect(cache.lookupTrashFile(revision.objectId), (
        name: null,
        deleted: true,
      ));
      expect(cache.lookupTrashFile('f' * 32), (name: null, deleted: false));
      cache.close();

      final reopen = openCache(path);
      addTearDown(reopen.close);
      reopen.putPage(page.items);
      expect(reopen.readPage().items, isEmpty);
    },
  );

  test(
    'authenticates metadata against the exact remote message identity',
    () async {
      final original = transport.add(9, '$_id.tvlm', await fixture());
      transport.pages[null] = StoragePage([original], null);
      final page = await index().scanPage(masterKey: master);
      final path = '${transport.cache.path}/catalog.sqlite3';
      final cache = openCache(path);
      cache.putPage(page.items);
      final raw = openVaultDatabase(
        path,
        sodium: sodium,
        masterKey: master,
        installationId: Uint8List(16),
      );
      try {
        raw.execute('UPDATE remote_manifests SET message_id = 10');
      } finally {
        raw.dispose();
      }
      addTearDown(cache.close);
      expect(
        cache.readPage,
        throwsA(
          isA<CatalogException>().having(
            (error) => error.code,
            'code',
            CatalogError.corrupt,
          ),
        ),
      );
    },
  );

  test(
    'downloads only manifest candidates and consolidates equivalent copies',
    () async {
      final a = transport.add(9, '$_id.tvlm', await fixture());
      final duplicate = transport.add(8, '$_id.tvlm', await fixture(hint: 14));
      final part = transport.add(5, '${_id}_000001.tvlf', Uint8List(100));
      final external = transport.add(4, 'untrusted.txt', Uint8List(100));
      transport.pages[null] = StoragePage([a, duplicate, part, external], 4);

      final page = await index().scanPage(masterKey: master);
      expect(page.next, 4);
      final row = page.items.single;
      expect(row.status, RemoteManifestStatus.authenticated);
      expect(row.revisions.single.manifest.name, 'Archiv.txt');
      expect(row.revisions.single.document.ref, a.ref);
      expect(transport.downloads, [a.ref, duplicate.ref]);
      expect(transport.releases, transport.downloads);
      expect(await transport.cache.list().isEmpty, isTrue);
    },
  );

  test(
    'reports conflict between authenticated distinct revisions across pages',
    () async {
      final a = transport.add(9, '$_id.tvlm', await fixture());
      final b = transport.add(7, '$_id.tvlm', await fixture(name: 'Neu.txt'));
      transport.pages[null] = StoragePage([a], 8);
      transport.pages[8] = StoragePage([b], null);
      final reader = index();
      final first = await reader.scanPage(masterKey: master);
      final second = await reader.scanPage(
        masterKey: master,
        cursor: first.next,
      );
      final combined = first.items.single.merge(second.items.single);
      expect(combined.status, RemoteManifestStatus.conflict);
      expect(combined.revisions.map((revision) => revision.manifest.name), [
        'Archiv.txt',
        'Neu.txt',
      ]);
      expect(transport.releases, [a.ref, b.ref]);
    },
  );

  test(
    'keeps wrong identity, corrupt, and missing candidates unauthenticated',
    () async {
      final valid = await fixture();
      final wrongId = transport.add(
        8,
        '$_id.tvlm',
        await fixture(differentId: true),
      );
      final corrupt = transport.add(
        7,
        '$_id.tvlm',
        Uint8List.fromList(valid)..[TvlHeader.length + 10] ^= 0x38,
      );
      final missing = transport.add(6, '$_id.tvlm', valid);
      transport.data.remove(missing.ref);
      transport.pages[null] = StoragePage([wrongId, corrupt, missing], null);

      final reader = index();
      final row = (await reader.scanPage(masterKey: master)).items.single;
      expect(row.status, RemoteManifestStatus.unverified);
      expect(row.revisions, isEmpty);
      final gone = await reader.inspect(missing, masterKey: master);
      expect(gone.status, RemoteManifestStatus.missing);
      expect(gone.revisions, isEmpty);
      expect(transport.releases, [wrongId.ref, corrupt.ref]);
    },
  );

  test(
    'refuses cross-account pages and storage preflight before borrowing files',
    () async {
      final valid = await fixture();
      final local = transport.add(9, '$_id.tvlm', valid);
      final foreign = transport.add(8, '$_id.tvlm', valid, topic: _foreign);
      transport.pages[null] = StoragePage([local, foreign], null);
      await expectLater(
        index().scanPage(masterKey: master),
        throwsA(
          isA<StorageTransportException>().having(
            (error) => error.problem,
            'problem',
            StorageTransportProblem.outOfScope,
          ),
        ),
      );
      transport.pages[null] = StoragePage([local], null);
      await expectLater(
        index(free: 1).scanPage(masterKey: master),
        throwsA(isA<ProviderSpaceException>()),
      );
      expect(transport.downloads, isEmpty);
      expect(transport.releases, isEmpty);
    },
  );
}

final class _Transport implements StorageTransport {
  _Transport(this.cache, {this.expectedTopic = _topic});

  final Directory cache;
  final StorageTopicRef expectedTopic;
  final pages = <int?, StoragePage<StorageDocument, int>>{};
  final records = <StorageDocumentRef, StorageDocument>{};
  final data = <StorageDocumentRef, Uint8List>{};
  final downloads = <StorageDocumentRef>[];
  final releases = <StorageDocumentRef>[];
  StorageDocumentRef? _leased;

  StorageDocument add(
    int id,
    String name,
    Uint8List bytes, {
    StorageTopicRef topic = _topic,
    String? revision,
  }) {
    final ref = (topic: topic, messageId: id);
    final result = StorageDocument(
      ref: ref,
      name: name,
      size: bytes.length,
      sentAt: DateTime.utc(2026, 11, 27),
      revision: revision,
    );
    records[ref] = result;
    data[ref] = bytes;
    return result;
  }

  @override
  Future<StoragePage<StorageDocument, int>> listDocuments(
    StorageTopicRef topic, {
    int? cursor,
    String? fileName,
    bool includeNonstandardNames = false,
  }) async {
    expect(topic, expectedTopic);
    expect(fileName, isNull);
    expect(includeNonstandardNames, isFalse);
    return pages[cursor]!;
  }

  @override
  Future<StorageDocument> inspectDocument(
    StorageDocumentRef ref, {
    bool includeNonstandardName = false,
  }) async {
    if (!data.containsKey(ref)) {
      throw const StorageTransportException(StorageTransportProblem.notFound);
    }
    return records[ref]!;
  }

  @override
  Future<File> downloadDocument(
    StorageDocumentRef ref, {
    bool includeNonstandardName = false,
  }) async {
    expect(ref.topic, expectedTopic);
    expect(_leased, isNull);
    downloads.add(ref);
    final bytes = data[ref];
    if (bytes == null) {
      throw const StorageTransportException(StorageTransportProblem.notFound);
    }
    _leased = ref;
    return File('${cache.path}/file').writeAsBytes(bytes);
  }

  @override
  Future<void> releaseDownloadedDocument(StorageDocumentRef ref) async {
    expect(_leased, ref);
    releases.add(ref);
    await File('${cache.path}/file').delete();
    _leased = null;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
