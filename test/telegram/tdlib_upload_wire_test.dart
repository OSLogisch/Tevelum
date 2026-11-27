@TestOn('linux')
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:sodium/sodium_sumo.dart';
import 'package:tevelum/adapters/telegram/tdlib_upload_wire.dart';
import 'package:tevelum/services/local_vault.dart';
import 'package:tevelum/services/storage_transport.dart';
import 'package:tevelum/services/upload_coordinator.dart';
import 'package:tvl_core/tvl_core.dart';

const _scope = (accountId: 7, chatId: -100123);
const _topic = (scope: _scope, topicId: 3);
const _id = '00000000000000000000000000000000';
const _plan = UploadPlan(
  fileId: _id,
  sourceRef: 'fixture',
  sourceFingerprint: 'fixture',
  target: _topic,
  fragmentCount: 1,
  sourceBytes: 0,
  modifiedEpochMs: 0,
  fragmentBytes: TvlArchive.defaultFragmentBytes,
  compressionMode: TvlCompressionMode.off,
);
const _name = '${_id}_000001.tvlf';
const _size = TvlHeader.length + 26;

StorageDocument _document(int id, {StorageTopicRef topic = _topic}) =>
    StorageDocument(
      ref: (topic: topic, messageId: id),
      name: _name,
      size: _size,
      sentAt: DateTime.utc(2026),
    );

class _Transport implements StorageTransport {
  int sends = 0;
  int downloads = 0;
  int releases = 0;
  int confirmations = 0;
  final pages = <int?, StoragePage<StorageDocument, int>>{};
  final requestedCursors = <int?>[];
  late File remoteCacheFile;
  Future<StorageSendReceipt> Function()? sendResult;
  Future<StorageDocument> Function()? confirmationResult;

  @override
  Future<StorageSendReceipt> sendDocument(StorageTopicRef topic, File staged) {
    expect(topic, _topic);
    expect(staged.uri.pathSegments.last, _name);
    sends++;
    return sendResult!();
  }

  @override
  Future<StoragePage<StorageDocument, int>> listDocuments(
    StorageTopicRef topic, {
    int? cursor,
    String? fileName,
    bool includeNonstandardNames = false,
  }) async {
    expect(topic, _topic);
    expect(fileName, _name);
    requestedCursors.add(cursor);
    return pages[cursor] ?? const StoragePage([], null);
  }

  @override
  Future<StorageDocument> confirmSend(StoragePendingSend pending) {
    confirmations++;
    expect(pending.topic, _topic);
    expect(pending.fileName, _name);
    return confirmationResult!();
  }

  @override
  Future<File> downloadDocument(
    StorageDocumentRef ref, {
    bool includeNonstandardName = false,
  }) async {
    expect(ref.topic, _topic);
    downloads++;
    return remoteCacheFile;
  }

  @override
  Future<void> releaseDownloadedDocument(StorageDocumentRef ref) async {
    expect(ref.topic, _topic);
    releases++;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late SodiumSumo sodium;
  late _Transport transport;
  late TdlibUploadWire wire;
  late UploadArtifact artifact;
  late Uint8List bytes;

  setUpAll(() async {
    sodium = await LocalVault.openSodium();
  });

  setUp(() async {
    final dir = await Directory.systemTemp.createTemp('tevelum-upload-wire-');
    addTearDown(() => dir.delete(recursive: true));
    final header = TvlHeader(
      kind: TvlKind.fragment,
      objectId: Uint8List(16),
      fragmentNumber: 1,
      streamHeader: Uint8List(24),
    );
    bytes = Uint8List.fromList([...header.encode(), ...Uint8List(26)]);
    final staged = await File('${dir.path}/$_name').writeAsBytes(bytes);
    final digest = sodium.crypto.genericHash.call(message: bytes, outLen: 32);
    artifact = (
      path: staged.path,
      storedBytes: bytes.length,
      containerHash: digest
          .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
          .join(),
      plaintextBytes: 0,
      plaintextHash: 'fixture',
      compression: TvlCompression.raw,
    );
    transport = _Transport()
      ..remoteCacheFile = await File('${dir.path}/remote').writeAsBytes(bytes);
    wire = TdlibUploadWire(transport);
  });

  test(
    'persists an accepted temporary ID and trusts its exact bound acknowledgment',
    () async {
      final confirmation = Completer<StorageDocument>();
      transport.sendResult = () async => StorageSendReceipt((
        topic: _topic,
        temporaryMessageId: 12,
        fileName: _name,
        size: _size,
      ), confirmation.future);
      final result = await wire.send(_plan, UploadPart(1, artifact));
      expect((result as UploadPending).ref.messageId, 12);
      confirmation.complete(_document(300));
      final verified =
          await wire.reconcile(
                _plan,
                UploadPart(1, artifact, temporaryMessageId: 12),
              )
              as UploadConfirmed;
      expect(verified.ref.messageId, 300);
      expect(verified.containerHash, artifact.containerHash);
      expect(transport.sends, 1);
      expect(transport.downloads, 0);
    },
  );

  test('changed staging blocks the first send', () async {
    bytes[bytes.length - 1] = 23;
    await File(artifact.path).writeAsBytes(bytes);
    expect(
      await wire.send(_plan, UploadPart(1, artifact)),
      isA<UploadConflict>(),
    );
    expect(transport.sends, 0);
  });

  test('lost ack requires scoped pages, exact digest and release', () async {
    transport.pages[null] = const StoragePage([], 20);
    transport.pages[20] = StoragePage([_document(300)], null);
    final result = await wire.reconcile(_plan, UploadPart(1, artifact));
    expect((result as UploadConfirmed).ref.messageId, 300);
    expect(result.containerHash, artifact.containerHash);
    expect(transport.requestedCursors, [null, 20]);
    expect(transport.downloads, 1);
    expect(transport.releases, 1);
    expect(transport.sends, 0);
  });

  test(
    'same name and byte count with changed ciphertext are a conflict',
    () async {
      bytes[bytes.length - 1] = 52;
      await transport.remoteCacheFile.writeAsBytes(bytes);
      transport.pages[null] = StoragePage([_document(300)], null);
      expect(
        await wire.reconcile(_plan, UploadPart(1, artifact)),
        isA<UploadConflict>(),
      );
      expect(transport.releases, 1);
      expect(transport.sends, 0);
    },
  );

  test('multiple IDs across pages do not produce a confirmed target', () async {
    transport.pages[null] = StoragePage([_document(300)], 20);
    transport.pages[20] = StoragePage([_document(299)], null);
    expect(
      await wire.reconcile(_plan, UploadPart(1, artifact)),
      isA<UploadConflict>(),
    );
    expect(transport.downloads, 0);
    expect(transport.sends, 0);
  });

  test('only a definitive dispatch rejection becomes retry evidence', () async {
    transport.sendResult = () async =>
        throw const StorageTransportException.sendRateLimited(
          retryAfter: Duration(seconds: 42),
        );
    expect(
      await wire.send(_plan, UploadPart(1, artifact)),
      isA<UploadDispatchRateLimited>().having(
        (e) => e.delay,
        'delay',
        const Duration(seconds: 42),
      ),
    );
    expect(transport.sends, 1);
  });

  test(
    'rate limit keeps its delay and never triggers an internal retry',
    () async {
      transport.sendResult = () async => throw const StorageTransportException(
        StorageTransportProblem.rateLimited,
        retryAfter: Duration(seconds: 42),
      );
      await expectLater(
        wire.send(_plan, UploadPart(1, artifact)),
        throwsA(
          isA<StorageTransportException>()
              .having(
                (e) => e.problem,
                'problem',
                StorageTransportProblem.rateLimited,
              )
              .having(
                (e) => e.retryAfter,
                'delay',
                const Duration(seconds: 42),
              ),
        ),
      );
      expect(transport.sends, 1);
    },
  );
}
