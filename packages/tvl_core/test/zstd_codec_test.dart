@TestOn('linux')
library;

import 'dart:ffi';
import 'dart:math';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:tvl_core/src/format.dart';
import 'package:tvl_core/src/zstd_codec.dart';

void main() {
  late ZstdCodec codec;
  final invalidFormat = isA<TvlException>().having(
    (error) => error.code,
    'code',
    TvlErrorCode.invalidFormat,
  );
  final limitExceeded = isA<TvlException>().having(
    (error) => error.code,
    'code',
    TvlErrorCode.limitExceeded,
  );

  setUp(() {
    codec = ZstdCodec(DynamicLibrary.open('libzstd.so.1'));
  });

  test('compresses and restores one maximum-size record', () {
    final plaintext = Uint8List(TvlRecords.maxPlaintextBytes)
      ..fillRange(0, TvlRecords.maxPlaintextBytes, 0x5a);
    final frame = codec.compressIfSmaller(plaintext)!;
    expect(frame.length, lessThan(plaintext.length));
    expect(codec.decompress(frame, plaintext.length), plaintext);
  });

  test('declines zstd if raw is smaller and for empty records', () {
    final random = Random(918);
    final plaintext = Uint8List.fromList(
      List.generate(4096, (_) => random.nextInt(256)),
    );
    expect(codec.compressIfSmaller(plaintext), isNull);
    expect(codec.compressIfSmaller(Uint8List(0)), isNull);
  });

  test('rejects truncated, concatenated, and skippable frames', () {
    final plaintext = Uint8List(1024);
    final frame = codec.compressIfSmaller(plaintext)!;
    for (final invalid in [
      Uint8List.sublistView(frame, 0, frame.length - 1),
      Uint8List.fromList([...frame, ...frame]),
      Uint8List.fromList([0x50, 0x2a, 0x4d, 0x18, 0, 0, 0, 0]),
    ]) {
      expect(
        () => codec.decompress(invalid, plaintext.length),
        throwsA(invalidFormat),
      );
    }
    expect(() => codec.decompress(frame, 1023), throwsA(invalidFormat));
  });

  test('rejects a window above one MiB and an unknown content size', () {
    // Non-single-segment frame with a 2 MiB window, known 256-byte content:
    // FHD 0x40, WD 0x58, 2-byte FCS 0 (+256), compressed-size illustration.
    final oversizedWindow = Uint8List.fromList([
      0x28,
      0xb5,
      0x2f,
      0xfd,
      0x40,
      0x58,
      0x00,
      0x00,
      0x03,
      0x08,
      0x00,
      0x7f,
    ]);
    final unknownSize = Uint8List.fromList([
      0x28,
      0xb5,
      0x2f,
      0xfd,
      0x00,
      0x00,
      0x0b,
      0x00,
      0x00,
      0x7f,
    ]);
    expect(
      () => codec.decompress(oversizedWindow, 256),
      throwsA(limitExceeded),
    );
    expect(() => codec.decompress(unknownSize, 1), throwsA(invalidFormat));
  });

  test('rejects a frame header that identifies a dictionary', () {
    // Single segment, 1-byte dictionary ID, known 128-byte content, RLE block.
    final dictionary = Uint8List.fromList([
      0x28,
      0xb5,
      0x2f,
      0xfd,
      0x21,
      0x09,
      0x80,
      0x03,
      0x04,
      0x00,
      0xff,
    ]);
    expect(() => codec.decompress(dictionary, 128), throwsA(invalidFormat));
  });

  test('checks caller-supplied input and output limits before native work', () {
    final overLimit = TvlRecords.maxPlaintextBytes + 1;
    expect(
      () => codec.compressIfSmaller(Uint8List(overLimit)),
      throwsA(limitExceeded),
    );
    expect(
      () => codec.decompress(Uint8List(6), overLimit),
      throwsA(limitExceeded),
    );
    expect(() => codec.decompress(Uint8List(6), 0), throwsA(invalidFormat));
  });
}
