@TestOn('linux')
library;

import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:sodium/sodium.dart';
import 'package:sqlite3/open.dart';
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
