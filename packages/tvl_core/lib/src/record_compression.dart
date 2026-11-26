import 'dart:typed_data';

/// Compression for a single authenticated TVL v1 fragment record.
abstract interface class TvlRecordCompression {
  /// Return a valid Zstd frame if it is smaller than the original.
  Uint8List? compressIfSmaller(Uint8List plaintext);

  /// Validate and decode one frame with exactly [originalLength] output bytes.
  Uint8List decompress(Uint8List frame, int originalLength);
}
