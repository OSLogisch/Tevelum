import 'dart:convert';
import 'dart:typed_data';

import 'format.dart';

enum TvlLocalKey { row, search, database }

/// Byte-exact v1 inputs for 32-byte keyed BLAKE2b via libsodium.
/// Hashing and master-key memory ownership stay with the native crypto adapter.
abstract final class TvlKeyDomains {
  static Uint8List vault() => ascii.encode('TVL1 vault');

  static Uint8List object(TvlHeader header) {
    final prefix = ascii.encode('TVL1 object');
    final input = Uint8List(prefix.length + 21)
      ..setRange(0, prefix.length, prefix)
      ..[prefix.length] = header.kind.wireValue
      ..setRange(prefix.length + 1, prefix.length + 17, header.objectId);
    ByteData.sublistView(
      input,
    ).setUint32(prefix.length + 17, header.fragmentNumber, Endian.little);
    return input;
  }

  static Uint8List local(Uint8List installationId, TvlLocalKey purpose) {
    if (installationId.length != 16) {
      throw const TvlException(
        TvlErrorCode.invalidFormat,
        'Invalid installation ID size',
      );
    }
    final label = switch (purpose) {
      TvlLocalKey.row => 'row',
      TvlLocalKey.search => 'search',
      TvlLocalKey.database => 'database',
    };
    return Uint8List.fromList([
      ...ascii.encode('TVL1 local'),
      ...installationId,
      ...ascii.encode(label),
    ]);
  }
}
