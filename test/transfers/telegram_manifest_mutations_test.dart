@TestOn('linux')
library;

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:sodium/sodium.dart';
import 'package:tevelum/services/storage_transport.dart';
import 'package:tevelum/services/telegram_manifest_mutations.dart';
import 'package:tevelum/services/telegram_archive_evidence.dart';
import 'package:tvl_core/tvl_core.dart';

const _topic = (scope: (accountId: 3, chatId: -100123), topicId: 11);
const _ref = (topic: _topic, messageId: 42);
const _sibling = (topic: _topic, messageId: 43);
const _part = (topic: _topic, messageId: 55);
final _id = '00' * 16;
final _manifestName = '$_id.tvlm';
final _original =
    '''{
  "version": 1, "id": "$_id", "\\u006eame" : "Old.txt", "size": "1",
  "mime": "text/plain", "created": null, "modified": null,
  "uploaded": "2026-11-27T00:00:00.000Z", "compression": "raw", "count": 1,
  "parts": [{"n": 1, "plain": "1", "stored": "83", "hash": "${'a' * 64}", "messageId": "55"}],
  "contentHash": "${'b' * 64}",
  "extensions": {"name": "Old.txt", "value": 1.000000000000000001}
}''';

void main() {
  late Sodium sodium;
  late SecureKey key;
  late TvlCodec codec;
  late _Transport transport;
  late TelegramManifestMutations service;
  late Directory scratch;

  setUpAll(() async {
    final library = DynamicLibrary.open('libsodium.so.23');
    sodium = await SodiumInit.init(() => library);
    codec = TvlCodec(sodium, library);
  });

  Future<Uint8List> encrypt(String text) async {
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in codec.encode(
      Stream.value(utf8.encode(text)),
      masterKey: key,
      kind: TvlKind.manifest,
      objectId: Uint8List(16),
    )) {
      bytes.add(chunk);
    }
    return bytes.takeBytes();
  }

  setUp(() async {
    key = sodium.secureRandom(32);
    addTearDown(key.dispose);
    final root = await Directory.systemTemp.createTemp('manifest-mutations-');
    addTearDown(() => root.delete(recursive: true));
    final cache = await Directory('${root.path}/cache').create();
    scratch = await Directory('${root.path}/scratch').create();
    transport = _Transport(cache);
    service = TelegramManifestMutations(
      transport,
      codec,
      sodium,
      _topic,
      scratch,
    );
    transport.data[_ref] = await encrypt(_original);
  });

  test(
    'authenticates destructive evidence and permits retry after part deletion',
    () async {
      final fragment = BytesBuilder();
      await for (final chunk in codec.encode(
        Stream.value(Uint8List.fromList([42])),
        masterKey: key,
        kind: TvlKind.fragment,
        objectId: Uint8List(16),
        fragmentNumber: 1,
      )) {
        fragment.add(chunk);
      }
      final stored = fragment.takeBytes();
      final digest = sodium.crypto
          .genericHash(message: stored, outLen: 32)
          .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
          .join();
      transport.data[_part] = stored;
      transport.data[_ref] = await encrypt(
        _original
            .replaceFirst('"stored": "83"', '"stored": "${stored.length}"')
            .replaceFirst('a' * 64, digest),
      );
      final manifest = await transport.inspectDocument(_ref);
      final part = await transport.inspectDocument(_part);
      final evidence = await verifyArchiveDocuments(
        transport,
        service,
        sodium,
        key,
        manifest,
        [manifest, part],
      );
      expect(evidence.fragments.single.ref, _part);
      expect(evidence.missingFragments, isFalse);

      stored[stored.length - 1] ^= 1;
      await expectLater(
        verifyArchiveDocuments(transport, service, sodium, key, manifest, [
          manifest,
          part,
        ], allowMissing: true),
        throwsA(_conflict),
      );
      transport.data.remove(_part);
      final retry = await verifyArchiveDocuments(
        transport,
        service,
        sodium,
        key,
        manifest,
        [manifest],
        allowMissing: true,
      );
      expect(retry.fragments, isEmpty);
      expect(retry.missingFragments, isTrue);
      expect(transport.deleted, isEmpty);
    },
  );

  test('renames and reads back the exact fresh encrypted edit', () async {
    final revision = await service.inspect(_ref, masterKey: key);
    final oldBytes = transport.data[_ref]!;
    final updated = await service.rename(
      revision,
      name: 'Frühstück [2026].txt',
      masterKey: key,
    );
    expect(updated.document.ref, _ref);
    expect(updated.manifest.name, 'Frühstück [2026].txt');
    expect(updated.fingerprint, isNot(revision.fingerprint));
    expect(transport.releases, [_ref, _ref, _ref, _ref]);
    final newBytes = transport.data[_ref]!;
    expect(
      newBytes.take(TvlHeader.length),
      isNot(oldBytes.take(TvlHeader.length)),
    );
    final plaintext = BytesBuilder(copy: false);
    await for (final chunk in codec.decode(
      Stream.value(newBytes),
      masterKey: key,
    )) {
      plaintext.add(chunk);
    }
    expect(
      utf8.decode(plaintext.takeBytes()),
      _original.replaceFirst('"Old.txt"', '"Frühstück [2026].txt"'),
    );
    expect(await scratch.list().isEmpty, isTrue);
    expect(transport.maxLeaseBytes, [
      oldBytes.length,
      oldBytes.length,
      oldBytes.length,
      newBytes.length,
    ]);
  });

  test('refuses stale revisions when only extensions changed', () async {
    final revision = await service.inspect(_ref, masterKey: key);
    transport.data[_ref] = await encrypt(
      _original.replaceFirst('0000000001}', '0000000002}'),
    );
    await expectLater(
      service.rename(revision, name: 'New.txt', masterKey: key),
      throwsA(_conflict),
    );
    await expectLater(
      service.deleteManifest(revision, confirmed: true, masterKey: key),
      throwsA(_conflict),
    );
    expect(transport.replaced, isEmpty);
    expect(transport.deleted, isEmpty);
    expect(transport.releases, [_ref, _ref, _ref]);
  });

  test('refuses rename if another canonical candidate exists', () async {
    final revision = await service.inspect(_ref, masterKey: key);
    transport.data[_sibling] = Uint8List(100);
    await expectLater(
      service.rename(revision, name: 'New.txt', masterKey: key),
      throwsA(_conflict),
    );
    expect(transport.replaced, isEmpty);
  });

  test('detects a competing edit after transport confirmation', () async {
    final revision = await service.inspect(_ref, masterKey: key);
    final other = await encrypt(_original.replaceFirst('Old.txt', 'Other.txt'));
    transport.afterReplace = () => transport.data[_ref] = other;
    await expectLater(
      service.rename(revision, name: 'New.txt', masterKey: key),
      throwsA(_conflict),
    );
    expect(transport.replaced, [_ref]);
    expect(await scratch.list().isEmpty, isTrue);
  });

  test('keeps only encrypted staging after ambiguous dispatch', () async {
    final revision = await service.inspect(_ref, masterKey: key);
    transport.afterReplace = () => throw _unknown;
    await expectLater(
      service.rename(revision, name: 'Private new name.txt', masterKey: key),
      throwsA(_unknownOutcome),
    );
    final staged =
        await scratch
                .list(recursive: true)
                .where((entry) => entry is File)
                .single
            as File;
    final bytes = await staged.readAsBytes();
    expect(bytes, transport.data[_ref]!);
    expect(latin1.decode(bytes), isNot(contains('Private new name.txt')));
    expect(transport.replaced, [_ref]);
  });

  test('releases the bounded lease after failed authentication', () async {
    transport.data[_ref]![TvlHeader.length + 8] ^= 1;
    await expectLater(
      service.inspect(_ref, masterKey: key),
      throwsA(isA<TvlException>()),
    );
    expect(transport.leases, isEmpty);
    expect(transport.releases, [_ref]);
  });

  test(
    'deletes only the explicitly confirmed manifest and retains fragments',
    () async {
      transport.data[_sibling] = transport.data[_ref]!;
      transport.data[_part] = Uint8List(100);
      final revision = await service.inspect(_ref, masterKey: key);
      await expectLater(
        service.deleteManifest(revision, confirmed: false, masterKey: key),
        throwsA(_forbidden),
      );
      expect(transport.releases, [_ref]);
      final result = await service.deleteManifest(
        revision,
        confirmed: true,
        masterKey: key,
      );
      expect(result.retainedFragments, 1);
      expect(transport.deleted, [_ref]);
      expect(transport.data.keys, unorderedEquals([_sibling, _part]));
      expect(transport.releases, [_ref, _ref]);
    },
  );

  test('reports an unverified deletion outcome without retry', () async {
    final revision = await service.inspect(_ref, masterKey: key);
    transport.keepDeletedMessage = true;
    await expectLater(
      service.deleteManifest(revision, confirmed: true, masterKey: key),
      throwsA(_unknownOutcome),
    );
    expect(transport.deleted, [_ref]);
    expect(transport.data.keys, [_ref]);
  });
}

final _conflict = isA<TvlException>().having(
  (error) => error.code,
  'code',
  TvlErrorCode.conflict,
);
final _forbidden = isA<StorageTransportException>().having(
  (error) => error.problem,
  'problem',
  StorageTransportProblem.forbidden,
);
const _unknown = StorageTransportException(
  StorageTransportProblem.outcomeUnknown,
);
final _unknownOutcome = isA<StorageTransportException>().having(
  (error) => error.problem,
  'problem',
  StorageTransportProblem.outcomeUnknown,
);

final class _Transport implements StorageTransport, BoundedStorageDownloads {
  _Transport(this.cache);
  final Directory cache;
  final data = <StorageDocumentRef, Uint8List>{};
  final leases = <StorageDocumentRef, File>{};
  final releases = <StorageDocumentRef>[];
  final maxLeaseBytes = <int>[];
  final deleted = <StorageDocumentRef>[];
  final replaced = <StorageDocumentRef>[];
  void Function()? afterReplace;
  bool keepDeletedMessage = false;

  @override
  Future<StorageDocument> inspectDocument(
    StorageDocumentRef ref, {
    bool includeNonstandardName = false,
  }) async {
    final bytes = data[ref];
    if (bytes == null)
      throw const StorageTransportException(StorageTransportProblem.notFound);
    return StorageDocument(
      ref: ref,
      name: ref == _part ? '${_id}_000001.tvlf' : _manifestName,
      size: bytes.length,
      sentAt: DateTime.utc(2026),
    );
  }

  @override
  Future<StoragePage<StorageDocument, int>> listDocuments(
    StorageTopicRef topic, {
    int? cursor,
    String? fileName,
    bool includeNonstandardNames = false,
  }) async => StoragePage([
    for (final ref in data.keys)
      if (ref.topic == topic && ref != _part) await inspectDocument(ref),
  ], null);

  @override
  Future<File> downloadDocumentBounded(
    StorageDocumentRef ref, {
    required int maxBytes,
    bool includeNonstandardName = false,
  }) async {
    final bytes = data[ref]!;
    expect(bytes.length, lessThanOrEqualTo(maxBytes));
    maxLeaseBytes.add(maxBytes);
    final file = File('${cache.path}/${ref.messageId}');
    expect(leases.containsKey(ref), isFalse);
    leases[ref] = file;
    return file.writeAsBytes(bytes);
  }

  @override
  Future<void> releaseDownloadedDocument(StorageDocumentRef ref) async {
    releases.add(ref);
    await leases.remove(ref)!.delete();
  }

  @override
  Future<StorageDocument> replaceManifest(
    StorageDocumentRef ref,
    File staged,
  ) async {
    expect(staged.uri.pathSegments.last, _manifestName);
    replaced.add(ref);
    data[ref] = await staged.readAsBytes();
    final result = await inspectDocument(ref);
    afterReplace?.call();
    return result;
  }

  @override
  Future<void> deleteDocument(
    StorageDocumentRef ref, {
    required bool confirmed,
  }) async {
    expect(confirmed, isTrue);
    deleted.add(ref);
    if (!keepDeletedMessage) data.remove(ref);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
