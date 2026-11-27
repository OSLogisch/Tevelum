@TestOn('linux')
library;

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:sodium/sodium.dart';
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
  _Transport(this.cache);

  final Directory cache;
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
  }) {
    final ref = (topic: topic, messageId: id);
    final result = StorageDocument(
      ref: ref,
      name: name,
      size: bytes.length,
      sentAt: DateTime.utc(2026, 11, 27),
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
    expect(topic, _topic);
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
    expect(ref.topic, _topic);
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
