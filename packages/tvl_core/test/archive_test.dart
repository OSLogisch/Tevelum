import 'dart:ffi';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:sodium/sodium_sumo.dart';
import 'package:test/test.dart';
import 'package:tvl_core/tvl_core.dart';

void main() {
  late TvlArchive archive;
  late SodiumSumo sodium;
  late SecureKey master;
  const sourceSize = 16384;
  final documents = <String, Uint8List>{};

  setUpAll(() async {
    final sodiumLibrary = DynamicLibrary.open(
      Platform.environment['TEVELUM_TEST_SODIUM'] ?? 'libsodium.so.23',
    );
    sodium = await SodiumSumoInit.init(() => sodiumLibrary);
    final zstd = DynamicLibrary.open(
      Platform.environment['TEVELUM_TEST_ZSTD'] ?? 'libzstd.so.1',
    );
    archive = TvlArchive(
      sodium,
      TvlCodec(sodium, sodiumLibrary, compression: ZstdCodec(zstd)),
    );
  });

  setUp(() {
    master = sodium.secureRandom(32);
    documents.clear();
  });
  tearDown(() => master.dispose());

  Future<TvlManifest> write(
    Uint8List input,
    TvlCompressionMode mode, {
    int? declaredSize,
  }) {
    var offset = 0;
    return archive.encrypt(
      masterKey: master,
      name: 'fixture.bin',
      size: declaredSize ?? input.length,
      fragmentBytes: 8500,
      compressionMode: mode,
      read: (limit) async {
        final next = min(input.length, offset + limit);
        final bytes = Uint8List.sublistView(input, offset, next);
        offset = next;
        return bytes;
      },
      write: (name, source) async {
        final staged = BytesBuilder(copy: false);
        await for (final chunk in source) {
          staged.add(chunk);
        }
        documents[name] = staged.takeBytes();
      },
    );
  }

  test('off writes raw and on prefers smaller frames', () async {
    final input = Uint8List(sourceSize);
    final raw = await write(input, TvlCompressionMode.off);
    final compressed = await write(input, TvlCompressionMode.on);
    expect(raw.compression, TvlCompression.raw);
    expect(compressed.compression, TvlCompression.zstd);
    expect(compressed.parts.length, greaterThan(1));
    expect(documents.keys.last, '${compressed.objectId}.tvlm');
  });

  test(
    'auto skips recognized compressed formats across all fragments',
    () async {
      final input = Uint8List(sourceSize)..setRange(0, 3, [0xff, 0xd8, 0xff]);
      final auto = await write(input, TvlCompressionMode.auto);
      final on = await write(input, TvlCompressionMode.on);
      expect(auto.compression, TvlCompression.raw);
      expect(on.compression, TvlCompression.zstd);
    },
  );

  Stream<List<int>> openPart(TvlManifest manifest, TvlManifestPart part) {
    final suffix = part.number.toString().padLeft(6, '0');
    return Stream.value(documents['${manifest.objectId}_$suffix.tvlf']!);
  }

  TvlReadChunk reader(Uint8List bytes) {
    var offset = 0;
    return (int limit) async {
      expect(limit, inInclusiveRange(1, TvlRecords.maxPlaintextBytes));
      final end = min<int>(bytes.length, offset + min<int>(limit, 947));
      final result = Uint8List.sublistView(bytes, offset, end);
      offset = end;
      return result;
    };
  }

  test('replays only verified parts and resumes mixed compression', () async {
    final capacity = TvlArchive.fragmentCapacity(8500);
    final input = Uint8List(3 * capacity);
    final random = Random(187);
    for (var i = capacity; i < input.length; i++) {
      input[i] = random.nextInt(256);
    }
    final manifest = await write(input, TvlCompressionMode.on);
    expect(manifest.compression, TvlCompression.mixed);
    final uninterrupted = <TvlRestoreCheckpoint>[];
    await archive.restore(
      masterKey: master,
      manifest: manifest,
      open: (part) => openPart(manifest, part),
      stage: (_) async {},
      onCheckpoint: (value) async => uninterrupted.add(value),
    );
    expect(uninterrupted.first.compression, TvlCompression.zstd);
    for (var count = 1; count <= manifest.parts.length; count++) {
      final point = uninterrupted[count - 1];
      final prefix = Uint8List.sublistView(input, 0, point.plainBytes);
      final stage = BytesBuilder()..add(prefix);
      final opened = <int>[];
      final continued = <String>[];
      await archive.restore(
        masterKey: master,
        manifest: manifest,
        resumeFrom: point,
        readPrefix: reader(prefix),
        open: (part) {
          opened.add(part.number);
          return openPart(manifest, part);
        },
        stage: (bytes) async => stage.add(bytes),
        onCheckpoint: (value) async => continued.add(value.prefixHash),
      );
      expect(stage.takeBytes(), input);
      expect(opened, manifest.parts.skip(count).map((part) => part.number));
      expect(continued, uninterrupted.skip(count).map((p) => p.prefixHash));
    }
  });

  test('resumes a completed empty archive after checking stage EOF', () async {
    final manifest = await write(Uint8List(0), TvlCompressionMode.off);
    late TvlRestoreCheckpoint checkpoint;
    await archive.restore(
      masterKey: master,
      manifest: manifest,
      open: (part) => openPart(manifest, part),
      stage: (bytes) async => expect(bytes, isEmpty),
      onCheckpoint: (value) async => checkpoint = value,
    );
    expect(checkpoint.completedParts, 1);
    expect(checkpoint.plainBytes, 0);
    var probes = 0;
    await archive.restore(
      masterKey: master,
      manifest: manifest,
      resumeFrom: checkpoint,
      readPrefix: (limit) async {
        expect(limit, 1);
        probes++;
        return Uint8List(0);
      },
      open: (_) => fail('reopened an empty fragment'),
      stage: (_) async => fail('appended to an empty stage'),
    );
    expect(probes, 1);
  });

  test('rejects invalid prefix evidence before opening or appending', () async {
    final manifest = await write(Uint8List(sourceSize), TvlCompressionMode.off);
    late TvlRestoreCheckpoint point;
    final prefix = BytesBuilder();
    final pause = StateError('pause');
    await expectLater(
      archive.restore(
        masterKey: master,
        manifest: manifest,
        open: (part) => openPart(manifest, part),
        stage: (bytes) async => prefix.add(bytes),
        onCheckpoint: (value) async {
          point = value;
          throw pause;
        },
      ),
      throwsA(same(pause)),
    );
    final bytes = prefix.takeBytes();
    TvlRestoreCheckpoint changed({
      int? parts,
      int? length,
      String? hash,
      TvlCompression? compression,
    }) => TvlRestoreCheckpoint(
      completedParts: parts ?? point.completedParts,
      plainBytes: length ?? point.plainBytes,
      prefixHash: hash ?? point.prefixHash,
      compression: compression ?? point.compression,
    );
    for (final (checkpoint, read) in <(TvlRestoreCheckpoint, TvlReadChunk)>[
      (point, reader(Uint8List.fromList(bytes)..[0] ^= 1)),
      (point, reader(Uint8List(bytes.length + 1))),
      (point, reader(Uint8List(bytes.length - 1))),
      (point, (limit) async => Uint8List(limit + 1)),
      (changed(parts: 0), reader(bytes)),
      (changed(parts: 3), reader(bytes)),
      (changed(length: bytes.length - 1), reader(bytes)),
      (changed(hash: 'invalid'), reader(bytes)),
      (changed(compression: TvlCompression.zstd), reader(bytes)),
    ]) {
      await expectLater(
        archive.restore(
          masterKey: master,
          manifest: manifest,
          resumeFrom: checkpoint,
          readPrefix: read,
          open: (_) => fail('opened fragment'),
          stage: (_) async => fail('appended to stage'),
        ),
        throwsA(isA<TvlException>()),
      );
    }
  });

  test('a shrinking or growing source never produces a manifest', () async {
    final input = Uint8List(sourceSize);
    for (final delta in [-1, 1]) {
      documents.clear();
      await expectLater(
        write(
          input,
          TvlCompressionMode.off,
          declaredSize: input.length + delta,
        ),
        throwsA(isA<TvlException>()),
      );
      expect(documents.keys.where((name) => name.endsWith('.tvlm')), isEmpty);
    }
  });
}
