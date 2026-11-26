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
