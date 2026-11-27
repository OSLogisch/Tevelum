import 'dart:ffi';
import 'dart:typed_data';

import 'package:sodium/sodium.dart';
import 'package:tvl_core/tvl_core.dart';

import '../adapters/platform/windows_archive_files.dart';
import 'local_archive_inputs.dart';
import 'local_archive_service.dart';

/// Worker-isolate TVL file operations for Windows x64 local volumes with ACLs.
final class WindowsLocalArchiveService implements LocalArchiveOperations {
  WindowsLocalArchiveService(this._archive, this._sodium)
    : _files = WindowsArchiveFiles.open();

  static bool get isSupported => Abi.current() == Abi.windowsX64;

  final TvlArchive _archive;
  final Sodium _sodium;
  final WindowsArchiveFiles _files;
  late final _inputs = LocalArchiveInputs(_openInput, _sodium);

  @override
  Future<LocalArchiveResult> encrypt({
    required SecureKey masterKey,
    required String sourcePath,
    required String destinationDirectory,
    int fragmentBytes = TvlArchive.defaultFragmentBytes,
  }) async {
    final source = _files.openInput(sourcePath);
    try {
      final before = _files.metadata(source);
      final name = WindowsArchiveFiles.basename(sourcePath);
      TvlManifest.checkName(name);
      final destination = _files.openDestination(destinationDirectory);
      try {
        final staged = _files.createPrivateDirectory(destination, _stageName());
        final entries = <String>[];
        var published = false;
        try {
          final input = _files.reader(source);
          final TvlManifest manifest;
          try {
            manifest = await _archive.encrypt(
              masterKey: masterKey,
              name: name,
              size: before.size,
              modified: before.modified,
              fragmentBytes: fragmentBytes,
              read: (bytes) async => input.read(bytes),
              write: (name, bytes) =>
                  _writeDocument(staged, entries, name, bytes),
            );
            if (_files.metadata(source) != before) {
              throw const TvlException(
                TvlErrorCode.conflict,
                'Source changed during encryption',
              );
            }
          } finally {
            input.dispose();
          }
          // The manifest is staged last. All entries were flushed and closed.
          _files.publish(staged, destination, manifest.objectId);
          published = true;
          return LocalArchiveResult(
            manifest,
            WindowsArchiveFiles.join(destinationDirectory, manifest.objectId),
          );
        } finally {
          try {
            if (!published) _files.discard(staged, entries);
          } finally {
            _files.close(staged);
          }
        }
      } finally {
        _files.close(destination);
      }
    } finally {
      _files.close(source);
    }
  }

  @override
  Future<String> restore({
    required SecureKey masterKey,
    required String manifestPath,
    required Iterable<String> fragmentPaths,
    required String destinationDirectory,
  }) async {
    final manifest = await _archive.readManifest(
      _inputs.read(manifestPath),
      masterKey,
    );
    final index = await _inputs.index(manifest, fragmentPaths);
    final destination = _files.openDestination(destinationDirectory);
    try {
      final staged = _files.createPrivateDirectory(destination, _stageName());
      final entries = <String>[];
      const scratch = 'restore';
      try {
        final file = _files.createFile(staged, scratch);
        entries.add(scratch);
        try {
          final output = _files.writer(file);
          try {
            await _archive.restore(
              masterKey: masterKey,
              manifest: manifest,
              open: (part) => _inputs.select(index[part.number]!, part),
              stage: (bytes) async => output.write(bytes),
            );
            _files.flush(file);
          } finally {
            output.dispose();
          }
        } finally {
          _files.close(file, checked: true);
        }
        final verified = _files.openForCommit(staged, scratch);
        try {
          _files.publish(verified, destination, manifest.name);
          entries.clear();
        } finally {
          _files.close(verified);
        }
        return WindowsArchiveFiles.join(destinationDirectory, manifest.name);
      } finally {
        try {
          _files.discard(staged, entries);
        } finally {
          _files.close(staged);
        }
      }
    } finally {
      _files.close(destination);
    }
  }

  Future<void> _writeDocument(
    int directory,
    List<String> entries,
    String name,
    Stream<Uint8List> bytes,
  ) async {
    final file = _files.createFile(directory, name);
    entries.add(name);
    try {
      final output = _files.writer(file);
      try {
        await for (final chunk in bytes) {
          output.write(chunk);
        }
        _files.flush(file);
      } finally {
        output.dispose();
      }
    } finally {
      _files.close(file, checked: true);
    }
  }

  String _stageName() =>
      '.tevelum-${LocalArchiveInputs.hex(_sodium.randombytes.buf(16))}';

  Future<LocalArchiveInput> _openInput(String path) async {
    final handle = _files.openInput(path);
    try {
      return _WindowsArchiveInput(_files, handle, _files.reader(handle));
    } catch (_) {
      _files.close(handle);
      rethrow;
    }
  }
}

final class _WindowsArchiveInput implements LocalArchiveInput {
  const _WindowsArchiveInput(this._files, this._handle, this._input);

  final WindowsArchiveFiles _files;
  final int _handle;
  final WindowsArchiveReader _input;

  @override
  Future<Uint8List> read(int bytes) async => _input.read(bytes);

  @override
  Future<void> rewind() async => _files.rewind(_handle);

  @override
  Future<void> close() async {
    _input.dispose();
    _files.close(_handle);
  }
}
