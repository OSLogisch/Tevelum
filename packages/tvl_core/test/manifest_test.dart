import 'dart:convert';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:tvl_core/tvl_core.dart';

void main() {
  final header = TvlHeader(
    kind: TvlKind.manifest,
    objectId: Uint8List(16),
    fragmentNumber: 0,
    streamHeader: Uint8List(24),
  );
  final hash = '0' * 64;
  final manifest = <String, Object?>{
    'version': 1,
    'id': '0' * 32,
    'name': 'Datei 🚀.txt',
    'size': '1',
    'mime': 'text/plain',
    'created': null,
    'modified': null,
    'uploaded': '2026-11-26T12:00:00.000Z',
    'compression': 'raw',
    'count': 1,
    'parts': [
      {'n': 1, 'plain': '1', 'stored': '83', 'hash': hash},
    ],
    'contentHash': hash,
  };
  TvlManifest parse(String json) =>
      TvlManifest.decode(utf8.encode(json), header);

  test('checks portable metadata and the fragment sequence', () {
    final result = parse(jsonEncode(manifest));
    expect(result.name, 'Datei 🚀.txt');
    expect(result.size, 1);
    expect(result.parts.single.storedBytes, 83);
    expect(result.uploaded, DateTime.utc(2026, 11, 26, 12));
  });

  test('rejects duplicate keys in both metadata and ignored extensions', () {
    final json = jsonEncode(manifest);
    expect(
      () => parse(json.replaceFirst('"version":1', '"version":1,"version":1')),
      throwsA(isA<TvlException>()),
    );
    expect(
      () => parse(
        '${json.substring(0, json.length - 1)},"extensions":{"a":1,"a":2}}',
      ),
      throwsA(isA<TvlException>()),
    );
  });

  test('rejects malformed scalar values and unsafe names', () {
    final json = jsonEncode(manifest);
    expect(
      () => parse(json.replaceFirst('Datei 🚀.txt', r'\ud800')),
      throwsA(isA<TvlException>()),
    );
    for (final name in ['../x', r'C:\x', 'LPT¹.txt', 'bad.']) {
      expect(
        () => parse(jsonEncode({...manifest, 'name': name})),
        throwsA(isA<TvlException>()),
      );
    }
  });

  test('rejects the wrong identity, size sums and normalized dates', () {
    for (final changes in [
      {'id': '1' * 32},
      {'size': '2'},
      {'uploaded': '2026-02-30T12:00:00.000Z'},
    ]) {
      expect(
        () => parse(jsonEncode({...manifest, ...changes})),
        throwsA(isA<TvlException>()),
      );
    }
  });
}
