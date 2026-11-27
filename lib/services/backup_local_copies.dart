import 'dart:io';

import 'package:tvl_core/tvl_core.dart';

import 'backup_service.dart';

/// Stores encrypted precaution copies below an application-owned directory
/// that the platform has excluded from device backup. The caller provisions
/// that directory before using this store.
final class FileBackupLocalCopies implements BackupLocalCopies {
  const FileBackupLocalCopies(this._directory);

  final Directory _directory;

  static final _name = RegExp(r'^[0-9a-f]{32}\.tvlb$');
  static const _maximumContainerBytes =
      TvlHeader.length + 27 * TvlHeader.maxMetadataBytes;

  @override
  Future<BackupReader> writeAtomically(
    String filename,
    Stream<List<int>> ciphertext,
  ) async {
    if (filename.length != 37 || !_name.hasMatch(filename)) {
      throw const TvlException(
        TvlErrorCode.invalidFormat,
        'Invalid backup name',
      );
    }
    if (await FileSystemEntity.type(_directory.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      throw _unavailable;
    }

    // A fresh, exclusively created directory for every copy makes the final
    // rename collision-free, including when independent callers use one ID.
    final stage = await _directory.createTemp('precaution-');
    final partial = File(_path(stage, '.partial'));
    final published = File(_path(stage, filename));
    try {
      await partial.create(exclusive: true);
      final output = await partial.open(mode: FileMode.writeOnly);
      var length = 0;
      try {
        await for (final chunk in ciphertext) {
          if (chunk.length > _maximumContainerBytes - length) {
            throw const TvlException(
              TvlErrorCode.limitExceeded,
              'Backup too large',
            );
          }
          await output.writeFrom(chunk);
          length += chunk.length;
        }
        if (length < TvlHeader.length + 26) {
          throw const TvlException(
            TvlErrorCode.invalidFormat,
            'Incomplete backup',
          );
        }
        await output.flush();
      } finally {
        await output.close();
      }
      await partial.rename(published.path);
      return () => _reopen(published, length);
    } catch (_) {
      await stage.delete(recursive: true);
      rethrow;
    }
  }

  static Stream<List<int>> _reopen(File file, int length) async* {
    if (await FileSystemEntity.type(file.path, followLinks: false) !=
            FileSystemEntityType.file ||
        await file.length() != length) {
      throw _unavailable;
    }
    yield* file.openRead(0, length);
  }

  static String _path(Directory directory, String name) =>
      '${directory.path}${Platform.pathSeparator}$name';

  static const _unavailable = TvlException(
    TvlErrorCode.ioFailure,
    'Private backup storage unavailable',
  );
}
