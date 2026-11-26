import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:tvl_core/tvl_core.dart';

final _vector = Uint8List.fromList([
  0x54,
  0x56,
  0x4c,
  0,
  1,
  1,
  56,
  0,
  0,
  0,
  1,
  0,
  ...List.generate(16, (index) => index),
  0x3f,
  0x42,
  0x0f,
  0,
  ...List.filled(24, 0xa1),
]);

Matcher _error(TvlErrorCode code) =>
    throwsA(isA<TvlException>().having((error) => error.code, 'code', code));

void main() {
  test('round trips all v1 header fields in byte order', () {
    final header = TvlHeader.decode(_vector);
    expect(header.kind, TvlKind.fragment);
    expect(header.fragmentNumber, 999999);
    expect(header.objectId, List.generate(16, (index) => index));
    expect(header.streamHeader, List.filled(24, 0xa1));
    expect(header.encode(), _vector);
    expect(header.fileName, '000102030405060708090a0b0c0d0e0f_999999.tvlf');
  });

  for (final offset in [4, 5, 6, 8, 10, 11]) {
    test('reports incompatible header field at offset $offset', () {
      final bytes = Uint8List.fromList(_vector)..[offset] = 127;
      expect(() => TvlHeader.decode(bytes), _error(TvlErrorCode.unsupported));
    });
  }

  test('rejects invalid magic and fragment identity', () {
    final badMagic = Uint8List.fromList(_vector)..[0] = 0;
    expect(
      () => TvlHeader.decode(badMagic),
      _error(TvlErrorCode.invalidFormat),
    );
    final badNumber = Uint8List.fromList(_vector)..[5] = 2;
    expect(
      () => TvlHeader.decode(badNumber),
      _error(TvlErrorCode.invalidFormat),
    );
  });

  test('rejects short and oversized headers', () {
    for (final length in [55, 57]) {
      expect(
        () => TvlHeader.decode(Uint8List(length)),
        _error(TvlErrorCode.invalidFormat),
      );
    }
  });

  test(
    'binds the complete header, record index and length as additional data',
    () {
      final header = TvlHeader.decode(_vector);
      expect(
        header.additionalData(index: 0x0102030405060708, ciphertextLength: 22),
        [..._vector, 8, 7, 6, 5, 4, 3, 2, 1, 22, 0, 0, 0],
      );
    },
  );

  test('rejects out-of-range ciphertext lengths before reading data', () {
    for (final length in [21, 1048599]) {
      final prefix = ByteData(4)..setUint32(0, length, Endian.little);
      expect(
        () => TvlRecords.decodeCiphertextLength(prefix.buffer.asUint8List()),
        _error(TvlErrorCode.invalidFormat),
      );
    }
  });

  test('rejects mismatched authenticated raw record lengths', () {
    expect(
      () => TvlRecords.decodePayload(
        Uint8List.fromList([0, 2, 0, 0, 0, 3]),
        kind: TvlKind.fragment,
        remainingBudget: 2,
      ),
      _error(TvlErrorCode.invalidFormat),
    );
  });

  test('rejects records exceeding the remaining plaintext budget', () {
    expect(
      () => TvlRecords.decodePayload(
        Uint8List.fromList([1, 2, 0, 0, 0, 3]),
        kind: TvlKind.fragment,
        remainingBudget: 1,
      ),
      _error(TvlErrorCode.limitExceeded),
    );
  });

  test('rejects compressed metadata records', () {
    expect(
      () => TvlRecords.decodePayload(
        Uint8List.fromList([1, 2, 0, 0, 0, 3]),
        kind: TvlKind.backup,
        remainingBudget: 2,
      ),
      _error(TvlErrorCode.unsupported),
    );
  });

  test(
    'accepts an empty record only as the first and final record of fragment 1',
    () {
      final payload = TvlRecords.decodePayload(
        Uint8List(5),
        kind: TvlKind.fragment,
        remainingBudget: 0,
      );
      TvlRecords.validateTag(
        3,
        payload: payload,
        header: _emptyFragment(),
        index: 0,
      );
      for (final (tag, index, header) in [
        (0, 0, _emptyFragment()),
        (3, 1, _emptyFragment()),
        (3, 0, TvlHeader.decode(_vector)),
      ]) {
        expect(
          () => TvlRecords.validateTag(
            tag,
            payload: payload,
            header: header,
            index: index,
          ),
          _error(TvlErrorCode.invalidFormat),
        );
      }
    },
  );

  test('rejects unsupported authenticated stream tags', () {
    final payload = TvlRecords.decodePayload(
      Uint8List.fromList([0, 1, 0, 0, 0, 42]),
      kind: TvlKind.fragment,
      remainingBudget: 1,
    );
    expect(payload.body, [42]);
    expect(
      () => TvlRecords.validateTag(
        2,
        payload: payload,
        header: _emptyFragment(),
        index: 0,
      ),
      _error(TvlErrorCode.unsupported),
    );
  });
}

TvlHeader _emptyFragment() {
  final bytes = Uint8List.fromList(_vector);
  ByteData.sublistView(bytes).setUint32(28, 1, Endian.little);
  return TvlHeader.decode(bytes);
}
