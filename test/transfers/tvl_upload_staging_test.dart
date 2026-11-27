@TestOn('linux')
library;

import 'dart:ffi';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter_test/flutter_test.dart';
import 'package:sodium/sodium.dart';
import 'package:sqlite3/open.dart';
import 'package:tevelum/adapters/platform/document_sources.dart';
import 'package:tevelum/adapters/sqlite/upload_journal.dart';
import 'package:tevelum/services/tvl_upload_staging.dart';
import 'package:tevelum/services/upload_coordinator.dart';
import 'package:tvl_core/tvl_core.dart';

const _topic = (scope: (accountId: 7, chatId: -8), topicId: 9);

void main() {
  late Sodium sodium;
  late TvlCodec codec;
  late Directory root;
  late Directory scratch;
  late File source;
  late SecureKey master;
  late TvlUploadStaging staging;
  late SqliteUploadJournal journal;

  TvlUploadStaging createStaging() =>
      TvlUploadStaging(sodium, codec, master, scratch);

  SqliteUploadJournal openJournal() => SqliteUploadJournal.open(
    path: '${root.path}/upload.sqlite',
    sodium: sodium,
    masterKey: master,
    installationId: Uint8List(16),
    workspace: 'd' * 32,
  );

  setUpAll(() async {
    open.overrideFor(
      OperatingSystem.linux,
      () => DynamicLibrary.open('libsqlite3.so.0'),
    );
    final library = DynamicLibrary.open(
      Platform.environment['TEVELUM_SODIUM_LIBRARY'] ?? 'libsodium.so.23',
    );
    sodium = await SodiumInit.init(() => library);
    codec = TvlCodec(
      sodium,
      library,
      compression: ZstdCodec(DynamicLibrary.open('libzstd.so.1')),
    );
  });

  setUp(() async {
    root = await Directory.systemTemp.createTemp('tevelum-upload-stage-');
    scratch = await Directory('${root.path}/scratch').create();
    source = File('${root.path}/source.bin');
    master = sodium.secureRandom(32);
    staging = createStaging();
    journal = openJournal();
  });

  tearDown(() async {
    await staging.close();
    journal.close();
    master.dispose();
    await root.delete(recursive: true);
  });

  test('uses one scratch fragment and restores after a lost receipt', () async {
    final original = Uint8List(2050)
      ..fillRange(0, 1024, 0x5a)
      ..setRange(1024, 2050, List.generate(1026, (index) => index % 256));
    await source.writeAsBytes(original);
    final plan = await staging.createPlan(
      sourcePath: source.path,
      target: _topic,
      effectiveFragmentBytes: 1106,
      compressionMode: TvlCompressionMode.on,
    );
    expect(plan.fragmentCount, 3);
    journal.create(plan);
    final wire = _MemoryWire(scratch);
    await expectLater(
      UploadCoordinator(journal, staging, wire).resume(plan.fileId),
      throwsStateError,
    );

    journal.close();
    journal = openJournal();
    await staging.close();
    staging = createStaging();
    expect(
      await UploadCoordinator(journal, staging, wire).resume(plan.fileId),
      UploadResult.done,
    );
    expect(wire.sends, [1, 2, 3, 4]);
    final archive = TvlArchive(sodium, codec);
    final manifest = await archive.readManifest(
      Stream.value(wire.remote[4]!),
      master,
    );
    expect(manifest.parts.map((part) => part.messageId), ['101', '102', '103']);
    final restored = BytesBuilder();
    await archive.restore(
      masterKey: master,
      manifest: manifest,
      open: (part) => Stream.value(wire.remote[part.number]!),
      stage: (bytes) async => restored.add(bytes),
    );
    expect(restored.takeBytes(), original);
    expect(
      await scratch.list(recursive: true).where((e) => e is File).length,
      0,
    );
  });

  test(
    'reuses authenticated ciphertext left before the journal intent',
    () async {
      await source.writeAsString('repeatable source data');
      final plan = await staging.createPlan(
        sourcePath: source.path,
        target: _topic,
        effectiveFragmentBytes: 256,
        compressionMode: TvlCompressionMode.off,
      );
      journal.create(plan);
      expect(await staging.verifySource(plan, []), isTrue);
      final first = await staging.stage(plan, 1, []);
      final encoded = await File(first.path).readAsBytes();
      await staging.close();
      staging = createStaging();
      expect(await staging.verifySource(plan, []), isTrue);
      final second = await staging.stage(plan, 1, []);
      expect(second, first);
      expect(await File(second.path).readAsBytes(), encoded);
    },
  );

  test(
    'reselects a provider source by its full fingerprint after restart',
    () async {
      final original = Uint8List.fromList(
        List.generate(2050, (index) => index % 251),
      );
      final selected = _ProviderDocument(original);
      await staging.close();
      staging = TvlUploadStaging(
        sodium,
        codec,
        master,
        scratch,
        documentSource: selected,
      );
      final plan = await staging.createPlan(
        target: _topic,
        effectiveFragmentBytes: 1106,
        compressionMode: TvlCompressionMode.off,
      );
      expect(plan.sourceRef, 'document:provider.bin');
      expect(TvlUploadStaging.isDocumentReference(plan.sourceRef), isTrue);
      journal.create(plan);
      final wire = _MemoryWire(scratch);
      await expectLater(
        UploadCoordinator(journal, staging, wire).resume(plan.fileId),
        throwsStateError,
      );
      await staging.close();
      expect(selected.closed, isFalse);
      await selected.close();

      journal.close();
      journal = openJournal();
      staging = createStaging();
      expect(
        await UploadCoordinator(journal, staging, wire).resume(plan.fileId),
        UploadResult.needsSource,
      );

      final changed = _ProviderDocument(
        Uint8List.fromList(original)..[2049] ^= 1,
      );
      final rejected = TvlUploadStaging(
        sodium,
        codec,
        master,
        scratch,
        documentSource: changed,
      );
      addTearDown(rejected.close);
      expect(
        await UploadCoordinator(journal, rejected, wire).resume(plan.fileId),
        UploadResult.needsSource,
      );
      expect(wire.sends, [1]);

      final reselected = _ProviderDocument(original);
      staging = TvlUploadStaging(
        sodium,
        codec,
        master,
        scratch,
        documentSource: reselected,
      );
      expect(
        await UploadCoordinator(journal, staging, wire).resume(plan.fileId),
        UploadResult.done,
      );
      expect(wire.sends, [1, 2, 3, 4]);
      expect(reselected.rewinds, 2);
      expect(reselected.readBytes, original.length * 2);
      final archive = TvlArchive(sodium, codec);
      final manifest = await archive.readManifest(
        Stream.value(wire.remote[4]!),
        master,
      );
      expect(manifest.name, 'provider.bin');
      expect(manifest.modified, isNull);
      final restored = BytesBuilder();
      await archive.restore(
        masterKey: master,
        manifest: manifest,
        open: (part) => Stream.value(wire.remote[part.number]!),
        stage: (bytes) async => restored.add(bytes),
      );
      expect(restored.takeBytes(), original);
    },
  );

  test('rejects vanished provider leases including an empty source', () async {
    final selected = _ProviderDocument(Uint8List(0));
    await staging.close();
    staging = TvlUploadStaging(
      sodium,
      codec,
      master,
      scratch,
      documentSource: selected,
    );
    final plan = await staging.createPlan(
      target: _topic,
      effectiveFragmentBytes: 256,
    );
    expect(await staging.verifySource(plan, []), isTrue);
    await selected.close();
    await expectLater(
      staging.stage(plan, 1, []),
      throwsA(
        isA<TvlException>().having(
          (error) => error.code,
          'code',
          TvlErrorCode.conflict,
        ),
      ),
    );
    expect(await staging.verifySource(plan, []), isFalse);
  });

  test('concurrent staging keeps each emitted ciphertext immutable', () async {
    final bytes = Uint8List(1024 * 1024)..fillRange(0, 1024 * 1024, 0x4d);
    await source.writeAsBytes(bytes);
    final plan = await staging.createPlan(
      sourcePath: source.path,
      target: _topic,
      effectiveFragmentBytes: bytes.length + 82,
      compressionMode: TvlCompressionMode.off,
    );
    final other = createStaging();
    addTearDown(other.close);
    expect(await staging.verifySource(plan, []), isTrue);
    expect(await other.verifySource(plan, []), isTrue);
    final results = await Future.wait([
      staging.stage(plan, 1, []),
      other.stage(plan, 1, []),
    ]);
    for (final artifact in results) {
      final file = File(artifact.path);
      expect(file.uri.pathSegments.last, plan.containerName(1));
      final digest = await sodium.crypto.genericHash.stream(
        messages: file.openRead().cast<Uint8List>(),
        outLen: 32,
      );
      final hash = digest
          .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
          .join();
      expect(hash, artifact.containerHash);
    }
    final selected = results.first;
    final remaining = results.last;
    await staging.release(
      plan,
      UploadPart(1, selected, confirmedMessageId: 101),
    );
    if (selected.path != remaining.path) {
      expect(await File(remaining.path).exists(), isTrue);
    }
  });
}

final class _ProviderDocument implements DocumentSource {
  _ProviderDocument(this.bytes);

  final Uint8List bytes;
  int offset = 0;
  int rewinds = 0;
  int readBytes = 0;
  bool closed = false;

  @override
  String get name => 'provider.bin';

  @override
  int get size => bytes.length;

  @override
  Future<Uint8List> read(int maxBytes) async {
    _checkLease();
    expect(maxBytes, inInclusiveRange(1, TvlRecords.maxPlaintextBytes));
    final end = min<int>(bytes.length, offset + min(97, maxBytes));
    final block = Uint8List.sublistView(bytes, offset, end);
    readBytes += block.length;
    offset = end;
    return block;
  }

  @override
  Future<void> rewind() async {
    _checkLease();
    rewinds++;
    offset = 0;
  }

  @override
  Future<void> close() async {
    closed = true;
  }

  void _checkLease() {
    if (closed) throw PlatformException(code: 'expiredLease');
  }
}

final class _MemoryWire implements UploadWire {
  _MemoryWire(this.scratch);
  final Directory scratch;
  final sends = <int>[];
  final remote = <int, Uint8List>{};
  final evidence = <int, UploadConfirmed>{};

  @override
  Future<UploadEvidence> send(UploadPlan plan, UploadPart part) async {
    expect(
      await scratch.list(recursive: true).where((item) => item is File).length,
      1,
    );
    expect(
      part.artifact.path.split(Platform.pathSeparator).last,
      plan.containerName(part.ordinal),
    );
    sends.add(part.ordinal);
    remote[part.ordinal] = await File(part.artifact.path).readAsBytes();
    final confirmed = evidence[part.ordinal] = UploadConfirmed((
      topic: plan.target,
      messageId: 100 + part.ordinal,
    ), part.artifact.containerHash);
    if (part.ordinal == 1) throw StateError('simulated process exit');
    return confirmed;
  }

  @override
  Future<UploadEvidence> reconcile(UploadPlan plan, UploadPart part) async =>
      evidence[part.ordinal] ?? const UploadUnknown();
}
