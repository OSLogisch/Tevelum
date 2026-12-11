import 'dart:io';

/// Keeps only opaque, already authenticated TVL ciphertext in private storage.
/// Eviction is best-effort, so cache failures never prevent a verified restore.
final class EncryptedTransferCache {
  EncryptedTransferCache(
    this.directory, {
    this.maxBytes = 12 * 1024 * 1024 * 1024,
  });

  final Directory directory;
  final int maxBytes;
  static final _names = RegExp(r'^[a-f0-9]{64}\.tvl[fmt]$');
  static final _maintenance = <String>{};
  int _writes = 0;

  Future<File?> find(
    String name, {
    required int minBytes,
    required int maxBytes,
  }) async {
    final file = _file(name);
    try {
      final stat = await file.stat();
      if (stat.type != FileSystemEntityType.file ||
          stat.size < minBytes ||
          stat.size > maxBytes) {
        return null;
      }
      try {
        await file.setLastModified(DateTime.now());
      } on FileSystemException {
        // Reading can still succeed on a temporarily read-only volume.
      }
      return file;
    } on FileSystemException {
      return null;
    }
  }

  Future<void> put(String name, File authenticated, int size) =>
      _put(name, size, (staged) async {
        await authenticated.copy(staged.path);
        final handle = await staged.open(mode: FileMode.append);
        try {
          await handle.flush();
        } finally {
          await handle.close();
        }
      });

  Future<void> putBytes(String name, List<int> authenticated) => _put(
    name,
    authenticated.length,
    (staged) => staged.writeAsBytes(authenticated, flush: true),
  );

  Future<void> _put(
    String name,
    int size,
    Future<void> Function(File) write,
  ) async {
    if (size <= 0 || size > maxBytes) return;
    final target = _file(name);
    try {
      await directory.create(recursive: true);
      final scratch = await directory.createTemp('write-');
      try {
        final staged = File.fromUri(scratch.uri.resolve('payload'));
        await write(staged);
        if (await staged.length() != size) return;
        await staged.rename(target.path);
      } finally {
        await scratch.delete(recursive: true);
      }
      if (_writes++ % 16 == 0 || size > 64 * 1024 * 1024) await _trim();
    } on FileSystemException {
      // A full cache volume or a locked file does not invalidate the source.
    }
  }

  Future<void> discard(String name) async {
    try {
      await _file(name).delete();
    } on FileSystemException {
      // Already evicted or temporarily in use.
    }
  }

  File _file(String name) {
    if (name.length != 69 || !_names.hasMatch(name)) {
      throw ArgumentError('Invalid ciphertext cache key');
    }
    return File.fromUri(directory.absolute.uri.resolve(name));
  }

  Future<void> _trim() async {
    final path = directory.absolute.path;
    if (!_maintenance.add(path)) return;
    try {
      final files = <(File, FileStat)>[];
      var bytes = 0;
      await for (final entry in directory.list(followLinks: false)) {
        if (entry is! File || !_names.hasMatch(entry.uri.pathSegments.last))
          continue;
        final stat = await entry.stat();
        if (stat.type != FileSystemEntityType.file) continue;
        bytes += stat.size;
        files.add((entry, stat));
      }
      files.sort(
        (left, right) => left.$2.modified.compareTo(right.$2.modified),
      );
      for (final (file, stat) in files) {
        if (bytes <= maxBytes) break;
        try {
          await file.delete();
          bytes -= stat.size;
        } on FileSystemException {
          // Retrying later also lets Windows complete an active read.
        }
      }
    } finally {
      _maintenance.remove(path);
    }
  }
}
