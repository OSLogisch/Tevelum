import 'dart:convert';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:tvl_core/tvl_core.dart';

void main() {
  final objectId = Uint8List.fromList(List.generate(16, (index) => index));
  final installationId = Uint8List.fromList(List.filled(16, 0xab));

  test(
    'binds the object key to type, ID and little endian fragment number',
    () {
      final header = TvlHeader(
        kind: TvlKind.fragment,
        objectId: objectId,
        fragmentNumber: 256,
        streamHeader: Uint8List(24),
      );
      expect(TvlKeyDomains.object(header), [
        ...ascii.encode('TVL1 object'),
        1,
        ...objectId,
        0,
        1,
        0,
        0,
      ]);
    },
  );

  test('separates catalog row and search keys across installations', () {
    expect(TvlKeyDomains.local(installationId, TvlLocalKey.row), [
      ...ascii.encode('TVL1 local'),
      ...installationId,
      ...ascii.encode('row'),
    ]);
    expect(TvlKeyDomains.local(installationId, TvlLocalKey.search), [
      ...ascii.encode('TVL1 local'),
      ...installationId,
      ...ascii.encode('search'),
    ]);
  });

  test('uses the vault domain literal without a terminator', () {
    expect(TvlKeyDomains.vault(), ascii.encode('TVL1 vault'));
  });
}
