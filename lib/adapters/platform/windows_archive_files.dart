import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:tvl_core/tvl_core.dart';

final class _UnicodeString extends Struct {
  @Uint16()
  external int length;

  @Uint16()
  external int maximumLength;

  external Pointer<Utf16> buffer;
}

final class _ObjectAttributes extends Struct {
  @Uint32()
  external int length;

  @IntPtr()
  external int rootDirectory;

  external Pointer<_UnicodeString> objectName;

  @Uint32()
  external int attributes;

  external Pointer<Void> securityDescriptor;
  external Pointer<Void> securityQualityOfService;
}

final class _IoStatus extends Struct {
  @IntPtr()
  external int status;

  @UintPtr()
  external int information;
}

typedef _NtCreate =
    Int32 Function(
      Pointer<IntPtr>,
      Uint32,
      Pointer<_ObjectAttributes>,
      Pointer<_IoStatus>,
      Pointer<Int64>,
      Uint32,
      Uint32,
      Uint32,
      Uint32,
      Pointer<Void>,
      Uint32,
    );
typedef _NtCreateDart =
    int Function(
      Pointer<IntPtr>,
      int,
      Pointer<_ObjectAttributes>,
      Pointer<_IoStatus>,
      Pointer<Int64>,
      int,
      int,
      int,
      int,
      Pointer<Void>,
      int,
    );
typedef _NtSet =
    Int32 Function(IntPtr, Pointer<_IoStatus>, Pointer<Void>, Uint32, Uint32);
typedef _NtSetDart =
    int Function(int, Pointer<_IoStatus>, Pointer<Void>, int, int);
typedef _VolumeInfo =
    Int32 Function(
      IntPtr,
      Pointer<Utf16>,
      Uint32,
      Pointer<Uint32>,
      Pointer<Uint32>,
      Pointer<Uint32>,
      Pointer<Utf16>,
      Uint32,
    );
typedef _VolumeInfoDart =
    int Function(
      int,
      Pointer<Utf16>,
      int,
      Pointer<Uint32>,
      Pointer<Uint32>,
      Pointer<Uint32>,
      Pointer<Utf16>,
      int,
    );
typedef _FileInfo = Int32 Function(IntPtr, Uint32, Pointer<Void>, Uint32);
typedef _FileInfoDart = int Function(int, int, Pointer<Void>, int);
typedef _FileIo =
    Int32 Function(
      IntPtr,
      Pointer<Uint8>,
      Uint32,
      Pointer<Uint32>,
      Pointer<Void>,
    );
typedef _FileIoDart =
    int Function(int, Pointer<Uint8>, int, Pointer<Uint32>, Pointer<Void>);
typedef _TokenInfo =
    Int32 Function(IntPtr, Uint32, Pointer<Void>, Uint32, Pointer<Uint32>);
typedef _TokenInfoDart =
    int Function(int, int, Pointer<Void>, int, Pointer<Uint32>);
typedef _SecurityDescriptor =
    Int32 Function(
      Pointer<Utf16>,
      Uint32,
      Pointer<Pointer<Void>>,
      Pointer<Uint32>,
    );
typedef _SecurityDescriptorDart =
    int Function(Pointer<Utf16>, int, Pointer<Pointer<Void>>, Pointer<Uint32>);

typedef WindowsArchiveMetadata = ({int size, DateTime? modified, int changed});

/// Windows x64 handle-based operations. Run synchronous native I/O from a worker.
final class WindowsArchiveFiles {
  factory WindowsArchiveFiles.open() {
    if (Abi.current() != Abi.windowsX64) {
      throw const TvlException(
        TvlErrorCode.unsupported,
        'Safe native Windows file commit is unavailable on this platform',
      );
    }
    return WindowsArchiveFiles._(
      DynamicLibrary.open('kernel32.dll'),
      DynamicLibrary.open('ntdll.dll'),
      DynamicLibrary.open('advapi32.dll'),
    );
  }

  WindowsArchiveFiles._(
    DynamicLibrary kernel,
    DynamicLibrary nt,
    DynamicLibrary advapi,
  ) : _create = nt.lookupFunction<_NtCreate, _NtCreateDart>('NtCreateFile'),
      _set = nt.lookupFunction<_NtSet, _NtSetDart>('NtSetInformationFile'),
      _device = kernel
          .lookupFunction<
            Uint32 Function(Pointer<Utf16>, Pointer<Uint16>, Uint32),
            int Function(Pointer<Utf16>, Pointer<Uint16>, int)
          >('QueryDosDeviceW'),
      _volume = kernel.lookupFunction<_VolumeInfo, _VolumeInfoDart>(
        'GetVolumeInformationByHandleW',
      ),
      _info = kernel.lookupFunction<_FileInfo, _FileInfoDart>(
        'GetFileInformationByHandleEx',
      ),
      _size = kernel
          .lookupFunction<
            Int32 Function(IntPtr, Pointer<Int64>),
            int Function(int, Pointer<Int64>)
          >('GetFileSizeEx'),
      _read = kernel.lookupFunction<_FileIo, _FileIoDart>('ReadFile'),
      _write = kernel.lookupFunction<_FileIo, _FileIoDart>('WriteFile'),
      _seek = kernel
          .lookupFunction<
            Int32 Function(IntPtr, Int64, Pointer<Int64>, Uint32),
            int Function(int, int, Pointer<Int64>, int)
          >('SetFilePointerEx'),
      _flush = kernel.lookupFunction<Int32 Function(IntPtr), int Function(int)>(
        'FlushFileBuffers',
      ),
      _close = kernel.lookupFunction<Int32 Function(IntPtr), int Function(int)>(
        'CloseHandle',
      ),
      _localFree = kernel
          .lookupFunction<
            Pointer<Void> Function(Pointer<Void>),
            Pointer<Void> Function(Pointer<Void>)
          >('LocalFree'),
      _token = advapi
          .lookupFunction<
            Int32 Function(IntPtr, Uint32, Pointer<IntPtr>),
            int Function(int, int, Pointer<IntPtr>)
          >('OpenProcessToken'),
      _tokenInfo = advapi.lookupFunction<_TokenInfo, _TokenInfoDart>(
        'GetTokenInformation',
      ),
      _sidString = advapi
          .lookupFunction<
            Int32 Function(Pointer<Void>, Pointer<Pointer<Utf16>>),
            int Function(Pointer<Void>, Pointer<Pointer<Utf16>>)
          >('ConvertSidToStringSidW'),
      _security = advapi
          .lookupFunction<_SecurityDescriptor, _SecurityDescriptorDart>(
            'ConvertStringSecurityDescriptorToSecurityDescriptorW',
          );

  final _NtCreateDart _create;
  final _NtSetDart _set;
  final int Function(Pointer<Utf16>, Pointer<Uint16>, int) _device;
  final _VolumeInfoDart _volume;
  final _FileInfoDart _info;
  final int Function(int, Pointer<Int64>) _size;
  final _FileIoDart _read;
  final _FileIoDart _write;
  final int Function(int, int, Pointer<Int64>, int) _seek;
  final int Function(int) _flush;
  final int Function(int) _close;
  final Pointer<Void> Function(Pointer<Void>) _localFree;
  final int Function(int, int, Pointer<IntPtr>) _token;
  final _TokenInfoDart _tokenInfo;
  final int Function(Pointer<Void>, Pointer<Pointer<Utf16>>) _sidString;
  final _SecurityDescriptorDart _security;

  static const _directory = 0x00000001; // FILE_DIRECTORY_FILE.
  static const _file = 0x00000040; // FILE_NON_DIRECTORY_FILE.
  static const _openExisting = 1; // FILE_OPEN.
  static const _createNew = 2; // FILE_CREATE.
  static const _readAttributes = 0x80;
  static const _traverse = 0x20;
  static const _readData = 0x01;
  static const _writeAccess = 0x40000000; // GENERIC_WRITE.
  static const _addChildren = 0x06;
  static const _delete = 0x00010000;
  static const _synchronize = 0x00100000;
  static const _shareRead = 0x01;
  static const _shareWrite = 0x02;
  static const _reparsePoint = 0x400;
  static const _windowsEpoch = 116444736000000000;
  static const _bufferBytes = TvlRecords.maxCiphertextBytes + 4;
  static const _accessFailure = TvlException(
    TvlErrorCode.ioFailure,
    'Windows file access failed',
  );

  int openInput(String path) {
    final (root, parts) = _parse(path);
    if (parts.isEmpty || path.endsWith('/') || path.endsWith('\\')) {
      throw _accessFailure;
    }
    final name = parts.removeLast();
    final parent = _openDirectory(root, parts);
    try {
      // Readers allow other readers and exclude concurrent writers and removal.
      return _relative(parent, name, _readData, _file, share: _shareRead);
    } finally {
      close(parent);
    }
  }

  int openDestination(String path) {
    final (root, parts) = _parse(path);
    final fd = _openDirectory(root, parts, write: true);
    try {
      using((arena) {
        final flags = arena<Uint32>();
        if (_volume(fd, nullptr, 0, nullptr, nullptr, flags, nullptr, 0) == 0) {
          throw _accessFailure;
        }
        if (flags.value & 0x8 == 0) {
          throw const TvlException(
            TvlErrorCode.unsupported,
            'Destination filesystem does not support private staging ACLs',
          );
        }
      });
      return fd;
    } catch (_) {
      close(fd);
      rethrow;
    }
  }

  int createPrivateDirectory(int parent, String name) {
    final acl = _privateSecurity();
    try {
      return _relative(
        parent,
        name,
        _traverse | _addChildren | _delete,
        _directory,
        disposition: _createNew,
        security: acl,
      );
    } finally {
      _localFree(acl);
    }
  }

  int createFile(int parent, String name) => _relative(
    parent,
    name,
    _writeAccess,
    _file,
    disposition: _createNew,
    share: 0,
  );

  int openForCommit(int parent, String name) =>
      _relative(parent, name, _delete, _file, share: 0);

  void publish(int staged, int destination, String name) => using((arena) {
    _checkComponent(name);
    final bytes = name.length * 2;
    // FILE_RENAME_INFORMATION on Win64: BOOLEAN at 0, HANDLE at 8,
    // ULONG at 16, and variable UTF-16 name at 20. ReplaceIfExists is zero.
    final length = 24 + bytes;
    final buffer = arena<Uint8>(length);
    final data = ByteData.sublistView(buffer.asTypedList(length));
    data.setInt64(8, destination, Endian.little);
    data.setUint32(16, bytes, Endian.little);
    for (var i = 0; i < name.length; i++) {
      data.setUint16(20 + 2 * i, name.codeUnitAt(i), Endian.little);
    }
    _checkStatus(_set(staged, arena<_IoStatus>(), buffer.cast(), length, 10));
  });

  void discard(int staged, Iterable<String> names) {
    for (final name in names) {
      final file = openForCommit(staged, name);
      try {
        _markDelete(file);
      } finally {
        close(file);
      }
    }
    _markDelete(staged);
  }

  void _markDelete(int handle) => using((arena) {
    final data = arena<Uint8>()..value = 1;
    _checkStatus(_set(handle, arena<_IoStatus>(), data.cast(), 1, 13));
  });

  WindowsArchiveMetadata metadata(int fd) => using((arena) {
    final length = arena<Int64>();
    if (_size(fd, length) == 0 || length.value < 0) throw _accessFailure;
    final basic = _basicInfo(fd, arena);
    final ticks = basic.getInt64(16, Endian.little);
    final changed = basic.getInt64(24, Endian.little);
    final milliseconds = ticks >= _windowsEpoch
        ? (ticks - _windowsEpoch) ~/ 10000
        : -((_windowsEpoch - ticks) ~/ 10000);
    final modified = ticks > 0 && milliseconds.abs() <= 8640000000000000
        ? DateTime.fromMillisecondsSinceEpoch(milliseconds, isUtc: true)
        : null;
    return (size: length.value, modified: modified, changed: changed);
  });

  WindowsArchiveReader reader(int handle) =>
      WindowsArchiveReader._(handle, _read);

  WindowsArchiveWriter writer(int handle) =>
      WindowsArchiveWriter._(handle, _write);

  void rewind(int fd) {
    if (_seek(fd, 0, nullptr, 0) == 0) throw _accessFailure;
  }

  void flush(int fd) {
    if (_flush(fd) == 0) throw _accessFailure;
  }

  void close(int fd, {bool checked = false}) {
    if (_close(fd) == 0 && checked) throw _accessFailure;
  }

  int _openDirectory(String root, List<String> parts, {bool write = false}) {
    final nativeRoot = using((arena) {
      final drive = root.substring(0, 2).toNativeUtf16(allocator: arena);
      final target = arena<Uint16>(512);
      if (_device(drive, target, 512) == 0) throw _accessFailure;
      final device = target.cast<Utf16>().toDartString();
      if (!RegExp(
        r'^\\Device\\HarddiskVolume[0-9]+$',
        caseSensitive: false,
      ).hasMatch(device)) {
        throw const TvlException(
          TvlErrorCode.unsupported,
          'Only direct local Windows volumes are supported',
        );
      }
      return '$device\\';
    });
    // Open the resolved NT volume directly to avoid following a mutable
    // DOS drive alias, a SUBST path or a mapped network location.
    var fd = _relative(
      0,
      nativeRoot,
      _traverse | (write && parts.isEmpty ? _addChildren : 0),
      _directory,
    );
    try {
      for (var i = 0; i < parts.length; i++) {
        final next = _relative(
          fd,
          parts[i],
          _traverse | (write && i == parts.length - 1 ? _addChildren : 0),
          _directory,
        );
        close(fd);
        fd = next;
      }
      return fd;
    } catch (_) {
      close(fd);
      rethrow;
    }
  }

  int _relative(
    int parent,
    String name,
    int access,
    int options, {
    int disposition = _openExisting,
    int share = _shareRead | _shareWrite,
    Pointer<Void>? security,
  }) => using((arena) {
    if (parent != 0) _checkComponent(name);
    final utf16 = name.toNativeUtf16(allocator: arena);
    final nameStruct = arena<_UnicodeString>();
    nameStruct.ref
      ..length = name.length * 2
      ..maximumLength = name.length * 2 + 2
      ..buffer = utf16;
    final attributes = arena<_ObjectAttributes>();
    attributes.ref
      ..length = sizeOf<_ObjectAttributes>()
      ..rootDirectory = parent
      ..objectName = nameStruct
      ..attributes =
          0x40 |
          0x1000 // CASE_INSENSITIVE | DONT_REPARSE.
      ..securityDescriptor = security ?? nullptr;
    final result = arena<IntPtr>();
    final status = _create(
      result,
      access | _readAttributes | _synchronize,
      attributes,
      arena<_IoStatus>(),
      nullptr,
      disposition == _createNew ? 0x80 : 0, // FILE_ATTRIBUTE_NORMAL.
      share,
      disposition,
      options | 0x20, // FILE_SYNCHRONOUS_IO_NONALERT.
      nullptr,
      0,
    );
    _checkStatus(status);
    final handle = result.value;
    try {
      _basicInfo(handle, arena);
      return handle;
    } catch (_) {
      close(handle);
      rethrow;
    }
  });

  ByteData _basicInfo(int handle, Arena arena) {
    final buffer = arena<Uint8>(40);
    if (_info(handle, 0, buffer.cast(), 40) == 0) throw _accessFailure;
    final data = ByteData.sublistView(buffer.asTypedList(40));
    if (data.getUint32(32, Endian.little) & _reparsePoint != 0) {
      throw _accessFailure;
    }
    return data;
  }

  Pointer<Void> _privateSecurity() => using((arena) {
    final token = arena<IntPtr>();
    if (_token(-1, 8, token) == 0) throw _accessFailure;
    try {
      final user = arena<Pointer<Void>>(17);
      if (_tokenInfo(token.value, 1, user.cast(), 128, arena<Uint32>()) == 0) {
        throw _accessFailure;
      }
      final sid = arena<Pointer<Utf16>>();
      if (_sidString(user.value, sid) == 0) throw _accessFailure;
      try {
        // Protected DACL, full access only to this Windows user. Files and
        // directories staged below it inherit the same explicit user access.
        final sddl = 'D:P(A;OICI;FA;;;${sid.value.toDartString()})';
        final descriptor = arena<Pointer<Void>>();
        if (_security(
              sddl.toNativeUtf16(allocator: arena),
              1,
              descriptor,
              nullptr,
            ) ==
            0) {
          throw _accessFailure;
        }
        return descriptor.value;
      } finally {
        _localFree(sid.value.cast());
      }
    } finally {
      close(token.value);
    }
  });

  void _checkStatus(int status) {
    if (status >= 0) return;
    if (status.toUnsigned(32) == 0xc0000035) {
      throw const TvlException(
        TvlErrorCode.conflict,
        'Local destination exists',
      );
    }
    throw _accessFailure;
  }

  static void _checkComponent(String name) {
    // Bound UTF-16 before populating UNICODE_STRING's 16-bit lengths.
    if (name.length > 255) throw _accessFailure;
    TvlManifest.checkName(name);
  }

  static (String, List<String>) _parse(String original) {
    final path = original.replaceAll('/', '\\');
    if (!RegExp(r'^[A-Za-z]:\\').hasMatch(path)) throw _accessFailure;
    final root = path.substring(0, 3);
    final parts = path.substring(3).split('\\');
    if (parts.last.isEmpty) parts.removeLast();
    try {
      for (final part in parts) {
        _checkComponent(part);
      }
    } on TvlException {
      throw _accessFailure;
    }
    return (root, parts);
  }

  static String basename(String path) => _parse(path).$2.last;

  static String join(String path, String name) =>
      path.endsWith('/') || path.endsWith('\\') ? '$path$name' : '$path\\$name';
}

final class WindowsArchiveReader {
  WindowsArchiveReader._(this._handle, this._read);

  final int _handle;
  final _FileIoDart _read;
  final _memory = Arena();
  late final _buffer = _memory<Uint8>(WindowsArchiveFiles._bufferBytes);
  late final _count = _memory<Uint32>();

  Uint8List read(int size) {
    if (size <= 0 || size > WindowsArchiveFiles._bufferBytes) {
      throw ArgumentError.value(size, 'size');
    }
    if (_read(_handle, _buffer, size, _count, nullptr) == 0 ||
        _count.value > size) {
      throw WindowsArchiveFiles._accessFailure;
    }
    return Uint8List.fromList(_buffer.asTypedList(_count.value));
  }

  void dispose() {
    _buffer
        .asTypedList(WindowsArchiveFiles._bufferBytes)
        .fillRange(0, WindowsArchiveFiles._bufferBytes, 0);
    _memory.releaseAll();
  }
}

final class WindowsArchiveWriter {
  WindowsArchiveWriter._(this._handle, this._write);

  final int _handle;
  final _FileIoDart _write;
  final _memory = Arena();
  late final _buffer = _memory<Uint8>(WindowsArchiveFiles._bufferBytes);
  late final _count = _memory<Uint32>();

  void write(Uint8List bytes) {
    if (bytes.length > WindowsArchiveFiles._bufferBytes) {
      throw ArgumentError.value(bytes.length, 'bytes.length');
    }
    if (bytes.isEmpty) return;
    _buffer.asTypedList(bytes.length).setAll(0, bytes);
    if (_write(_handle, _buffer, bytes.length, _count, nullptr) == 0 ||
        _count.value != bytes.length) {
      throw WindowsArchiveFiles._accessFailure;
    }
  }

  void dispose() {
    _buffer
        .asTypedList(WindowsArchiveFiles._bufferBytes)
        .fillRange(0, WindowsArchiveFiles._bufferBytes, 0);
    _memory.releaseAll();
  }
}
