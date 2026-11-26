import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'format.dart';
import 'record_compression.dart';

/// One-shot Zstd records using a caller-supplied native libzstd (1.4.0 or newer).
///
/// Callers must authenticate the record and enforce the remaining output budget
/// before calling [decompress]. Move compression and decoding off the UI isolate.
final class ZstdCodec implements TvlRecordCompression {
  ZstdCodec(DynamicLibrary library)
    : _compressBound = library
          .lookupFunction<Size Function(Size), int Function(int)>(
            'ZSTD_compressBound',
          ),
      _compress = library.lookupFunction<_CompressNative, _Compress>(
        'ZSTD_compress',
      ),
      _decompress = library.lookupFunction<_DecompressNative, _Decompress>(
        'ZSTD_decompress',
      ),
      _isError = library
          .lookupFunction<Uint32 Function(Size), int Function(int)>(
            'ZSTD_isError',
          ),
      _contentSize = library
          .lookupFunction<
            Uint64 Function(Pointer<Uint8>, Size),
            int Function(Pointer<Uint8>, int)
          >('ZSTD_getFrameContentSize'),
      _dictId = library
          .lookupFunction<
            Uint32 Function(Pointer<Uint8>, Size),
            int Function(Pointer<Uint8>, int)
          >('ZSTD_getDictID_fromFrame'),
      _frameSize = library
          .lookupFunction<
            Size Function(Pointer<Uint8>, Size),
            int Function(Pointer<Uint8>, int)
          >('ZSTD_findFrameCompressedSize');

  final int Function(int) _compressBound;
  final _Compress _compress;
  final _Decompress _decompress;
  final int Function(int) _isError;
  final int Function(Pointer<Uint8>, int) _contentSize;
  final int Function(Pointer<Uint8>, int) _dictId;
  final int Function(Pointer<Uint8>, int) _frameSize;

  @override
  Uint8List? compressIfSmaller(Uint8List plaintext) {
    final length = plaintext.length;
    _checkLimit(length);
    if (length < 2) return null;
    return using((arena) {
      final input = arena<Uint8>(length);
      final inputBytes = input.asTypedList(length)..setAll(0, plaintext);
      final capacity = _compressBound(length);
      final output = arena<Uint8>(capacity);
      try {
        // Level 1 favors speed and bounds the encoder's working set.
        final size = _compress(output, capacity, input, length, 1);
        if (_isError(size) != 0) {
          throw const TvlException(
            TvlErrorCode.ioFailure,
            'Zstd compression failed',
          );
        }
        if (size >= length) return null;
        final frame = output.asTypedList(size);
        _validateFrame(frame, output, length);
        return Uint8List.fromList(frame);
      } finally {
        inputBytes.fillRange(0, length, 0);
        output.asTypedList(capacity).fillRange(0, capacity, 0);
      }
    });
  }

  @override
  Uint8List decompress(Uint8List frame, int originalLength) {
    _checkLimit(originalLength);
    _checkLimit(frame.length);
    if (originalLength <= 0 || frame.length < 6) {
      _invalidFrame();
    }
    return using((arena) {
      final input = arena<Uint8>(frame.length);
      final inputBytes = input.asTypedList(frame.length)..setAll(0, frame);
      try {
        _validateFrame(inputBytes, input, originalLength);
        final output = arena<Uint8>(originalLength);
        final outputBytes = output.asTypedList(originalLength);
        try {
          final size = _decompress(output, originalLength, input, frame.length);
          if (_isError(size) != 0 || size != originalLength) _invalidFrame();
          return Uint8List.fromList(outputBytes);
        } finally {
          outputBytes.fillRange(0, originalLength, 0);
        }
      } finally {
        inputBytes.fillRange(0, frame.length, 0);
      }
    });
  }

  void _validateFrame(
    Uint8List frame,
    Pointer<Uint8> nativeFrame,
    int originalLength,
  ) {
    // The stable Zstd APIs below validate sizes and dictionary IDs. Read the
    // window descriptor directly to avoid depending on ZSTD_frameHeader's ABI.
    if (frame.length < 6 ||
        ByteData.sublistView(frame).getUint32(0, Endian.little) != 0xfd2fb528) {
      _invalidFrame();
    }
    final singleSegment = frame[4] & 0x20 != 0;
    if (!singleSegment && frame[5] > 0x50) {
      // 0x50 encodes a base window of 2^20 with zero mantissa.
      throw const TvlException(
        TvlErrorCode.limitExceeded,
        'Zstd window exceeds one MiB',
      );
    }
    if (_contentSize(nativeFrame, frame.length) != originalLength ||
        _dictId(nativeFrame, frame.length) != 0 ||
        _frameSize(nativeFrame, frame.length) != frame.length) {
      _invalidFrame();
    }
  }

  static void _checkLimit(int size) {
    if (size > TvlRecords.maxPlaintextBytes) {
      throw const TvlException(
        TvlErrorCode.limitExceeded,
        'Zstd record exceeds one MiB',
      );
    }
  }

  static Never _invalidFrame() {
    throw const TvlException(TvlErrorCode.invalidFormat, 'Invalid Zstd frame');
  }
}

typedef _CompressNative =
    Size Function(
      Pointer<Uint8> output,
      Size capacity,
      Pointer<Uint8> input,
      Size length,
      Int32 level,
    );
typedef _Compress =
    int Function(
      Pointer<Uint8> output,
      int capacity,
      Pointer<Uint8> input,
      int length,
      int level,
    );
typedef _DecompressNative =
    Size Function(
      Pointer<Uint8> output,
      Size capacity,
      Pointer<Uint8> input,
      Size length,
    );
typedef _Decompress =
    int Function(
      Pointer<Uint8> output,
      int capacity,
      Pointer<Uint8> input,
      int length,
    );
