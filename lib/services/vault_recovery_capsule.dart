import 'dart:typed_data';

import 'package:tvl_core/tvl_core.dart';

/// Portable TVK wrapper and the identity of its authenticated TVLB snapshot.
final class VaultRecoveryCapsule {
  const VaultRecoveryCapsule._(
    this.wrapper,
    this.snapshotId,
    this.payload,
    this.tag,
  );

  static const _payloadLength = 112;
  static const tagLength = 32;
  static const byteLength = _payloadLength + tagLength;
  static const _wrapperEnd = 96;
  static const _magic = [84, 86, 75, 67]; // TVKC
  static const _wrapperMagic = [84, 86, 75, 49]; // TVK1
  static final _filename = RegExp(r'^[0-9a-f]{32}\.tvk$');
  static final _id = RegExp(r'^[0-9a-f]{32}$');

  final Uint8List wrapper;
  final String snapshotId;
  final Uint8List payload;
  final Uint8List tag;

  static bool isFilename(String name) => _filename.stringMatch(name) == name;

  static Uint8List encodePayload(Uint8List wrapper, String snapshotId) {
    if (wrapper.length != 92 || _id.stringMatch(snapshotId) != snapshotId) {
      throw _invalid;
    }
    final result = Uint8List(_payloadLength)
      ..setRange(0, 4, _magic)
      ..setRange(4, _wrapperEnd, wrapper);
    for (var index = 0; index < 16; index++) {
      result[_wrapperEnd + index] = int.parse(
        snapshotId.substring(index * 2, index * 2 + 2),
        radix: 16,
      );
    }
    return result;
  }

  static VaultRecoveryCapsule decode(Uint8List bytes) {
    if (bytes.length != byteLength ||
        !_startsWith(bytes, 0, _magic) ||
        !_startsWith(bytes, 4, _wrapperMagic))
      throw _invalid;
    return VaultRecoveryCapsule._(
      Uint8List.sublistView(bytes, 4, _wrapperEnd),
      bytes
          .skip(_wrapperEnd)
          .take(16)
          .map((value) => value.toRadixString(16).padLeft(2, '0'))
          .join(),
      Uint8List.sublistView(bytes, 0, _payloadLength),
      Uint8List.sublistView(bytes, _payloadLength),
    );
  }

  static bool _startsWith(Uint8List bytes, int offset, List<int> magic) =>
      magic.indexed.every((entry) => bytes[offset + entry.$1] == entry.$2);

  static const _invalid = TvlException(
    TvlErrorCode.invalidFormat,
    'Invalid vault recovery capsule',
  );
}
