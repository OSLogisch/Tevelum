import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:tvl_core/tvl_core.dart';

typedef _Available =
    Int32 Function(
      Pointer<Utf16>,
      Pointer<Uint64>,
      Pointer<Uint64>,
      Pointer<Uint64>,
    );

int windowsAvailableBytes(Directory directory) {
  if (!Platform.isWindows)
    throw UnsupportedError('Windows disk API unavailable');
  final capacity = DynamicLibrary.open('kernel32.dll')
      .lookupFunction<
        _Available,
        int Function(
          Pointer<Utf16>,
          Pointer<Uint64>,
          Pointer<Uint64>,
          Pointer<Uint64>,
        )
      >('GetDiskFreeSpaceExW');
  final path = directory.absolute.path.toNativeUtf16(allocator: calloc);
  final bytes = calloc<Uint64>();
  try {
    if (capacity(path, bytes, nullptr, nullptr) == 0) {
      throw const TvlException(
        TvlErrorCode.ioFailure,
        'Available disk space unknown',
      );
    }
    return bytes.value;
  } finally {
    calloc.free(bytes);
    calloc.free(path);
  }
}
