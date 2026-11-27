import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:sodium/sodium.dart';
import 'package:tvl_core/tvl_core.dart';

import 'local_archive_inputs.dart';

final class LocalArchiveResult {
  const LocalArchiveResult(this.manifest, this.directoryPath);

  final TvlManifest manifest;
  final String directoryPath;

  String get manifestPath =>
      '$directoryPath${Platform.pathSeparator}${manifest.objectId}.tvlm';
}

abstract interface class LocalArchiveOperations {
  Future<LocalArchiveResult> encrypt({
    required SecureKey masterKey,
    required String sourcePath,
    required String destinationDirectory,
    int fragmentBytes = TvlArchive.defaultFragmentBytes,
  });

  Future<String> restore({
    required SecureKey masterKey,
    required String manifestPath,
    required Iterable<String> fragmentPaths,
    required String destinationDirectory,
  });
}

/// Offline TVL file operations for a Linux x64 worker isolate.
///
/// Directory descriptors anchor all source and destination operations. The
/// destination filesystem must support atomic no-replace rename and unnamed
/// temporary files. The service retains neither the vault key nor file data.
final class LocalArchiveService implements LocalArchiveOperations {
  LocalArchiveService(this._archive, this._sodium) : _fs = _LinuxFiles.open();

  static bool get isSupported =>
      Abi.current() == Abi.linuxX64 &&
      DynamicLibrary.process().providesSymbol('renameat2') &&
      DynamicLibrary.process().providesSymbol('statx') &&
      Directory('/proc/self/fd').existsSync();

  final TvlArchive _archive;
  final Sodium _sodium;
  final _LinuxFiles _fs;
  late final _inputs = LocalArchiveInputs(_openArchiveInput, _sodium);

  @override
  Future<LocalArchiveResult> encrypt({
    required SecureKey masterKey,
    required String sourcePath,
    required String destinationDirectory,
    int fragmentBytes = TvlArchive.defaultFragmentBytes,
  }) => _fileOperation(() async {
    final source = _fs.openInput(sourcePath);
    try {
      final before = _fs.metadata(source);
      final name = _pathSegments(sourcePath).last;
      TvlManifest.checkName(name);
      final destination = _fs.openDestination(destinationDirectory);
      try {
        final stageName =
            '.tevelum-${LocalArchiveInputs.hex(_sodium.randombytes.buf(16))}';
        _fs.createDirectory(destination, stageName);
        var published = false;
        final entries = <String>[];
        int? stage;
        try {
          final stageDirectory = stage = _fs.openChildDirectory(
            destination,
            stageName,
          );
          final input = await _descriptor(source).open();
          final TvlManifest manifest;
          try {
            manifest = await _archive.encrypt(
              masterKey: masterKey,
              name: name,
              size: before.size,
              modified: before.modified,
              fragmentBytes: fragmentBytes,
              read: input.read,
              write: (name, bytes) =>
                  _writeDocument(stageDirectory, entries, name, bytes),
            );
            if (_fs.metadata(source) != before) {
              throw const TvlException(
                TvlErrorCode.conflict,
                'Source changed during encryption',
              );
            }
          } finally {
            await input.close();
          }
          _fs.sync(stageDirectory);
          // TvlArchive writes the manifest after every fragment. The entire
          // complete set becomes visible as one directory entry.
          _fs.rename(destination, stageName, manifest.objectId);
          published = true;
          _fs.sync(destination);
          return LocalArchiveResult(
            manifest,
            _join(destinationDirectory, manifest.objectId),
          );
        } finally {
          if (stage case final int directory) {
            if (!published) {
              for (final name in entries.reversed) {
                _fs.remove(directory, name);
              }
            }
            _fs.close(directory);
          }
          if (!published) _fs.remove(destination, stageName, directory: true);
        }
      } finally {
        _fs.close(destination);
      }
    } finally {
      _fs.close(source);
    }
  });

  @override
  Future<String> restore({
    required SecureKey masterKey,
    required String manifestPath,
    required Iterable<String> fragmentPaths,
    required String destinationDirectory,
  }) => _fileOperation(() async {
    final manifest = await _archive.readManifest(
      _inputs.read(manifestPath),
      masterKey,
    );
    final index = await _inputs.index(manifest, fragmentPaths);
    final destination = _fs.openDestination(destinationDirectory);
    try {
      final stage = _fs.createUnnamedFile(destination);
      try {
        final staged = await _descriptor(stage).open(mode: FileMode.writeOnly);
        try {
          await _archive.restore(
            masterKey: masterKey,
            manifest: manifest,
            open: (part) => _inputs.select(index[part.number]!, part),
            stage: (chunk) => staged.writeFrom(chunk),
          );
          await staged.flush();
        } finally {
          await staged.close();
        }
        _fs.publishFile(stage, destination, manifest.name);
        _fs.sync(destination);
        return _join(destinationDirectory, manifest.name);
      } finally {
        // Before publication the inode has no name and disappears on close.
        _fs.close(stage);
      }
    } finally {
      _fs.close(destination);
    }
  });

  Future<void> _writeDocument(
    int directory,
    List<String> entries,
    String name,
    Stream<Uint8List> content,
  ) async {
    final fd = _fs.createFile(directory, name);
    entries.add(name);
    try {
      final file = await _descriptor(fd).open(mode: FileMode.writeOnly);
      try {
        await for (final bytes in content) {
          await file.writeFrom(bytes);
        }
        await file.flush();
      } finally {
        await file.close();
      }
    } finally {
      _fs.close(fd);
    }
  }

  Future<LocalArchiveInput> _openArchiveInput(String path) async {
    final fd = _fs.openInput(path);
    try {
      return _LinuxArchiveInput(await _descriptor(fd).open());
    } finally {
      _fs.close(fd);
    }
  }

  static Future<T> _fileOperation<T>(Future<T> Function() run) async {
    try {
      return await run();
    } on FileSystemException {
      throw const TvlException(
        TvlErrorCode.ioFailure,
        'Local file access failed',
      );
    }
  }
}

List<String> _pathSegments(String path) {
  final parts = path.split('/').where((part) => part.isNotEmpty).toList();
  if (!path.startsWith('/') ||
      path.contains('\u0000') ||
      parts.any((part) => part == '.' || part == '..')) {
    throw const TvlException(TvlErrorCode.ioFailure, 'Unsafe local path');
  }
  return parts;
}

File _descriptor(int fd) => File('/proc/self/fd/$fd');

String _join(String directory, String name) =>
    directory.endsWith('/') ? '$directory$name' : '$directory/$name';

final class _LinuxArchiveInput implements LocalArchiveInput {
  const _LinuxArchiveInput(this._file);

  final RandomAccessFile _file;

  @override
  Future<Uint8List> read(int bytes) => _file.read(bytes);

  @override
  Future<void> rewind() => _file.setPosition(0);

  @override
  Future<void> close() => _file.close();
}

typedef _OpenAtNative = Int Function(Int, Pointer<Utf8>, Int, Uint32);
typedef _OpenAt = int Function(int, Pointer<Utf8>, int, int);
typedef _EntryNative = Int Function(Int, Pointer<Utf8>, Int);
typedef _Entry = int Function(int, Pointer<Utf8>, int);
typedef _MoveNative =
    Int Function(Int, Pointer<Utf8>, Int, Pointer<Utf8>, Uint32);
typedef _Move = int Function(int, Pointer<Utf8>, int, Pointer<Utf8>, int);
typedef _StatNative =
    Int Function(Int, Pointer<Utf8>, Int, Uint32, Pointer<Uint8>);
typedef _Stat = int Function(int, Pointer<Utf8>, int, int, Pointer<Uint8>);
typedef _FdNative = Int Function(Int);
typedef _Fd = int Function(int);

typedef _Metadata = ({
  int size,
  DateTime modified,
  int modifiedNanos,
  int changedSeconds,
  int changedNanos,
});

final class _LinuxFiles {
  factory _LinuxFiles.open() {
    if (!LocalArchiveService.isSupported) {
      throw const TvlException(
        TvlErrorCode.unsupported,
        'Safe native file commit is unavailable on this platform',
      );
    }
    return _LinuxFiles._(DynamicLibrary.process());
  }

  _LinuxFiles._(DynamicLibrary libc)
    : _openAt = libc.lookupFunction<_OpenAtNative, _OpenAt>('openat'),
      _mkdirAt = libc.lookupFunction<_EntryNative, _Entry>('mkdirat'),
      _unlinkAt = libc.lookupFunction<_EntryNative, _Entry>('unlinkat'),
      _renameAt = libc.lookupFunction<_MoveNative, _Move>('renameat2'),
      _linkAt = libc.lookupFunction<_MoveNative, _Move>('linkat'),
      _stat = libc.lookupFunction<_StatNative, _Stat>('statx'),
      _sync = libc.lookupFunction<_FdNative, _Fd>('fsync'),
      close = libc.lookupFunction<_FdNative, _Fd>('close'),
      _uid = libc.lookupFunction<Uint32 Function(), int Function()>('geteuid');

  final _OpenAt _openAt;
  final _Entry _mkdirAt;
  final _Entry _unlinkAt;
  final _Move _renameAt;
  final _Move _linkAt;
  final _Stat _stat;
  final _Fd _sync;
  final _Fd close;
  final int Function() _uid;

  // Linux x86-64 open(2), statx(2), renameat2(2) and linkat(2) ABI.
  static const _cwd = -100;
  static const _directory = 0x10000;
  static const _safe = 0x80000 | 0x20000; // CLOEXEC | NOFOLLOW.
  static const _path = 0x200000;
  static const _temp = 0x400000 | _directory;
  static const _readWrite = 2;
  static const _exclusiveCreate = 0x80 | 0x40;
  static const _statFlags = 0x2c1; // TYPE | MTIME | CTIME | SIZE.
  static const _privateFile = 0x180;
  static const _privateDir = 0x1c0;
  static const _accessFailure = TvlException(
    TvlErrorCode.ioFailure,
    'Local file access failed',
  );

  int openDirectory(String path) {
    final parts = _pathSegments(path);
    var fd = _open(_cwd, '/', _directory | _safe);
    try {
      for (final part in parts) {
        final next = openChildDirectory(fd, part);
        close(fd);
        fd = next;
      }
      return fd;
    } catch (_) {
      close(fd);
      rethrow;
    }
  }

  int openDestination(String path) {
    final fd = openDirectory(path);
    try {
      using((arena) {
        const modeAndUid = 0x0a;
        final value = arena<Uint8>(256);
        if (_stat(
              fd,
              ''.toNativeUtf8(allocator: arena),
              0x1000,
              modeAndUid,
              value,
            ) !=
            0) {
          throw _accessFailure;
        }
        final data = ByteData.sublistView(value.asTypedList(256));
        const order = Endian.little;
        final mode = data.getUint16(28, order);
        if (data.getUint32(0, order) & modeAndUid != modeAndUid ||
            data.getUint32(20, order) != _uid() ||
            mode & 0x12 != 0 && mode & 0x200 == 0) {
          throw const TvlException(
            TvlErrorCode.ioFailure,
            'Destination directory permits untrusted changes',
          );
        }
      });
      return fd;
    } catch (_) {
      close(fd);
      rethrow;
    }
  }

  int openChildDirectory(int directory, String name) =>
      _open(directory, name, _directory | _safe);

  int openInput(String path) {
    final parts = _pathSegments(path);
    if (parts.isEmpty || path.endsWith('/')) throw _accessFailure;
    final name = parts.removeLast();
    final parent = openDirectory('/${parts.join('/')}');
    try {
      // O_PATH binds even an attacker-controlled FIFO or symlink without
      // opening it for I/O. metadata() then permits regular files only.
      final fd = _open(parent, name, _path | _safe);
      try {
        metadata(fd);
        return fd;
      } catch (_) {
        close(fd);
        rethrow;
      }
    } finally {
      close(parent);
    }
  }

  _Metadata metadata(int fd) => using((arena) {
    final value = arena<Uint8>(256);
    if (_stat(
          fd,
          ''.toNativeUtf8(allocator: arena),
          0x1000,
          _statFlags,
          value,
        ) !=
        0) {
      throw _accessFailure;
    }
    final data = ByteData.sublistView(value.asTypedList(256));
    const order = Endian.little;
    if (data.getUint32(0, order) & _statFlags != _statFlags ||
        data.getUint16(28, order) & 0xf000 != 0x8000) {
      throw _accessFailure;
    }
    final size = data.getInt64(40, order);
    final modifiedSeconds = data.getInt64(112, order);
    final modifiedNanos = data.getUint32(120, order);
    if (size < 0 ||
        modifiedSeconds < -8640000000000 ||
        modifiedSeconds > 8640000000000) {
      throw _accessFailure;
    }
    final milliseconds = modifiedSeconds * 1000 + modifiedNanos ~/ 1000000;
    if (milliseconds.abs() > 8640000000000000) throw _accessFailure;
    return (
      size: size,
      modified: DateTime.fromMillisecondsSinceEpoch(milliseconds, isUtc: true),
      modifiedNanos: modifiedNanos,
      changedSeconds: data.getInt64(96, order),
      changedNanos: data.getUint32(104, order),
    );
  });

  int createFile(int directory, String name) => _open(
    directory,
    name,
    _safe | _exclusiveCreate | _readWrite,
    _privateFile,
  );

  int createUnnamedFile(int directory) =>
      _open(directory, '.', _safe | _temp | _readWrite, _privateFile);

  void createDirectory(int directory, String name) => using((arena) {
    if (_mkdirAt(directory, name.toNativeUtf8(allocator: arena), _privateDir) !=
        0) {
      _throwWriteError(directory, name);
    }
  });

  void rename(int directory, String from, String to) => using((arena) {
    if (_renameAt(
          directory,
          from.toNativeUtf8(allocator: arena),
          directory,
          to.toNativeUtf8(allocator: arena),
          1, // RENAME_NOREPLACE.
        ) !=
        0) {
      _throwWriteError(directory, to);
    }
  });

  void publishFile(int fd, int directory, String name) => using((arena) {
    if (_linkAt(
          _cwd,
          _descriptor(fd).path.toNativeUtf8(allocator: arena),
          directory,
          name.toNativeUtf8(allocator: arena),
          0x400, // AT_SYMLINK_FOLLOW for our own proc descriptor.
        ) !=
        0) {
      _throwWriteError(directory, name);
    }
  });

  void remove(int parent, String name, {bool directory = false}) =>
      using((arena) {
        _unlinkAt(
          parent,
          name.toNativeUtf8(allocator: arena),
          directory ? 0x200 : 0,
        );
      });

  void sync(int fd) {
    if (_sync(fd) != 0) throw _accessFailure;
  }

  int _open(int parent, String name, int flags, [int mode = 0]) =>
      using((arena) {
        final fd = _openAt(
          parent,
          name.toNativeUtf8(allocator: arena),
          flags,
          mode,
        );
        if (fd < 0) throw _accessFailure;
        return fd;
      });

  Never _throwWriteError(int directory, String name) => using((arena) {
    // FFI transition code can overwrite errno. Inspect the directory entry
    // without following links. The publication itself already refused replace.
    final value = arena<Uint8>(256);
    if (_stat(
          directory,
          name.toNativeUtf8(allocator: arena),
          0x100,
          1,
          value,
        ) ==
        0) {
      throw const TvlException(
        TvlErrorCode.conflict,
        'Local destination exists',
      );
    }
    throw _accessFailure;
  });
}
