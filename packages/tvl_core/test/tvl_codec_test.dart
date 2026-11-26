import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:sodium/sodium_sumo.dart';
import 'package:test/test.dart';
import 'package:tvl_core/tvl_core.dart';

void main() {
  late TvlCodec codec;
  late SodiumSumo sodium;
  late DynamicLibrary sodiumLibrary;
  late SecureKey master;

  setUpAll(() async {
    final name =
        Platform.environment['TEVELUM_TEST_SODIUM'] ?? 'libsodium.so.23';
    sodiumLibrary = DynamicLibrary.open(name);
    sodium = await SodiumSumoInit.init(() => sodiumLibrary);
    codec = TvlCodec(sodium, sodiumLibrary);
  });

  setUp(() {
    master = sodium.secureCopy(Uint8List.fromList(List.generate(32, (i) => i)));
    addTearDown(master.dispose);
  });

  Future<Uint8List> encode(Uint8List bytes, {int? plaintextLimit}) => _collect(
    codec.encode(
      _chunks(bytes, 32117),
      masterKey: master,
      kind: TvlKind.fragment,
      objectId: Uint8List(16),
      fragmentNumber: 1,
      plaintextLimit: plaintextLimit,
    ),
  );

  Future<Uint8List> decode(Uint8List bytes, {int? plaintextLimit}) => _collect(
    codec.decode(
      _chunks(bytes, 17311),
      masterKey: master,
      plaintextLimit: plaintextLimit,
    ),
  );

  test('reads native raw fragment with a byte-at-a-time source', () async {
    final data = await File(
      '../../test_vectors/v1/000102030405060708090a0b0c0d0e0f_000001.tvlf',
    ).readAsBytes();
    final decoded = await _collect(
      codec.decode(_chunks(data, 1), masterKey: master),
    );
    expect(utf8.decode(decoded), 'tvl test');
  });

  test(
    'reads the compressed native fragment after record authentication',
    () async {
      final name = Platform.environment['TEVELUM_TEST_ZSTD'] ?? 'libzstd.so.1';
      final compressedCodec = TvlCodec(
        sodium,
        sodiumLibrary,
        compression: ZstdCodec(DynamicLibrary.open(name)),
      );
      final data = File(
        '../../test_vectors/v1/000102030405060708090a0b0c0d0e0f_000002.tvlf',
      );
      final records = <TvlRecordCodec>[];
      final decoded = await _collect(
        compressedCodec.decode(
          data.openRead(),
          masterKey: master,
          onRecord: records.add,
        ),
      );
      expect(decoded, List.filled(8192, 0x5a));
      expect(records, [TvlRecordCodec.zstd]);
    },
    testOn: 'linux',
  );

  test(
    'streams a cross-record round trip and emits a fresh header each time',
    () async {
      final source = Uint8List(TvlRecords.maxPlaintextBytes + 1)
        ..[0] = 1
        ..[TvlRecords.maxPlaintextBytes] = 2;
      final first = await encode(source);
      final second = await encode(source);
      expect(first.sublist(32, 56), isNot(second.sublist(32, 56)));
      expect(await decode(first), source);
    },
  );

  test('writes the one-record empty fragment', () async {
    final encrypted = await encode(Uint8List(0));
    expect(encrypted.length, 56 + 4 + 22);
    expect(await decode(encrypted), isEmpty);
  });

  test('rejects tampering before releasing that record', () async {
    final encrypted = await encode(Uint8List.fromList([11, 12, 13]));
    encrypted[encrypted.length - 1] ^= 1;
    final received = <Uint8List>[];
    await expectLater(
      codec
          .decode(Stream.value(encrypted), masterKey: master)
          .forEach(received.add),
      _error(TvlErrorCode.authenticationFailed),
    );
    expect(received, isEmpty);
  });

  test('rejects an unauthenticated header identity', () async {
    final encrypted = await encode(Uint8List.fromList([11, 12, 13]));
    encrypted[12] ^= 1;
    await expectLater(
      decode(encrypted),
      _error(TvlErrorCode.authenticationFailed),
    );
  });

  test('rejects a stream cut off before its final record', () async {
    final source = Uint8List(TvlRecords.maxPlaintextBytes + 1);
    final encrypted = await encode(source);
    final firstRecordEnd = 56 + 4 + TvlRecords.maxCiphertextBytes;
    await expectLater(
      decode(Uint8List.sublistView(encrypted, 0, firstRecordEnd)),
      _error(TvlErrorCode.invalidFormat),
    );
  });

  test(
    'rejects any trailing bytes after FINAL before releasing that record',
    () async {
      final encrypted = await encode(Uint8List.fromList([11, 12, 13]));
      final received = <Uint8List>[];
      await expectLater(
        codec
            .decode(
              Stream.fromIterable([encrypted, Uint8List(1)]),
              masterKey: master,
            )
            .forEach(received.add),
        _error(TvlErrorCode.invalidFormat),
      );
      expect(received, isEmpty);
    },
  );

  test('enforces the caller plaintext budget on encode and decode', () async {
    final source = Uint8List.fromList([11, 12, 13]);
    await expectLater(
      encode(source, plaintextLimit: 2),
      _error(TvlErrorCode.limitExceeded),
    );
    await expectLater(
      decode(await encode(source), plaintextLimit: 2),
      _error(TvlErrorCode.limitExceeded),
    );
  });
}

Matcher _error(TvlErrorCode code) =>
    throwsA(isA<TvlException>().having((error) => error.code, 'code', code));

Future<Uint8List> _collect(Stream<Uint8List> stream) async {
  final builder = BytesBuilder();
  await stream.forEach(builder.add);
  return builder.takeBytes();
}

Stream<Uint8List> _chunks(Uint8List bytes, int size) async* {
  for (var offset = 0; offset < bytes.length; offset += size) {
    final end = offset + size;
    yield Uint8List.sublistView(
      bytes,
      offset,
      end < bytes.length ? end : bytes.length,
    );
  }
}
