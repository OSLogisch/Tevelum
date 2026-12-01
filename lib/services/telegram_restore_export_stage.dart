import 'dart:io';

/// The owner isolate holds this lease until the native picker has finished.
/// The OS releases its lock if the process exits before cleanup.
final class TelegramRestoreExportStage {
  TelegramRestoreExportStage._(this.directory, this._marker, this._lock);

  static const _prefix = 'tvl-stage-telegram-';
  static const _suffix = '.lease';
  static const _scanLimit = 64;
  static final _markerName = RegExp(r'^tvl-stage-telegram-([0-9]+)-.+\.lease$');

  final Directory directory;
  final File _marker;
  final RandomAccessFile _lock;
  Future<void>? _discarding;

  static Future<TelegramRestoreExportStage> create(Directory cache) async {
    final root = Directory(await cache.resolveSymbolicLinks());
    await clearAbandoned(root);
    final directory = await root.createTemp('$_prefix$pid-');
    final marker = File('${directory.path}$_suffix');
    RandomAccessFile? lock;
    var ownsMarker = false;
    try {
      await marker.create(exclusive: true);
      ownsMarker = true;
      lock = await marker.open(mode: FileMode.append);
      await lock.lock(FileLock.exclusive);
      // A reaper may encounter an empty marker during setup. Only an armed
      // marker can have a published payload, and it is written under the lock.
      await lock.writeByte(1);
      await lock.flush();
      return TelegramRestoreExportStage._(directory, marker, lock);
    } catch (_) {
      await _removeDirectory(directory);
      try {
        await lock?.close();
        if (ownsMarker) await _removeMarker(marker);
      } on FileSystemException {
        // Preserve the original setup failure.
      }
      rethrow;
    }
  }

  Future<void> discard() => _discarding ??= _discard();

  Future<void> _discard() async {
    try {
      final removed = await _removeDirectory(directory);
      await _lock.close();
      if (removed) await _removeMarker(_marker);
    } on FileSystemException {
      // Keep the marker available for a future process to reclaim the stage.
    }
  }

  static Future<void> clearAbandoned(
    Directory root, {
    int? limit = _scanLimit,
  }) async {
    var inspected = 0;
    try {
      await for (final entry in root.list(followLinks: false)) {
        if (entry is! File) continue;
        final match = _markerName.firstMatch(entry.uri.pathSegments.last);
        if (match == null) continue;
        // POSIX locks are process-scoped. Never open a second handle to a
        // marker this process might own, even from a different isolate.
        if (int.tryParse(match[1]!) == pid) continue;
        await _reclaimStage(entry);
        if (limit != null && ++inspected == limit) break;
      }
    } on FileSystemException {
      // Cleanup is opportunistic, including after a device is unlocked.
    }
  }

  static Future<void> _reclaimStage(File marker) async {
    RandomAccessFile? lock;
    var removed = false;
    try {
      if (await FileSystemEntity.type(marker.path, followLinks: false) !=
              FileSystemEntityType.file ||
          await marker.length() != 1)
        return;
      lock = await marker.open(mode: FileMode.append);
      await lock.lock(FileLock.exclusive);
      final path = marker.path.substring(
        0,
        marker.path.length - _suffix.length,
      );
      removed = await _removeDirectory(Directory(path));
    } on FileSystemException {
      // A different process can still be exporting this file.
    } finally {
      await lock?.close();
    }
    if (removed) await _removeMarker(marker);
  }

  static Future<bool> _removeDirectory(Directory directory) async {
    try {
      final type = await FileSystemEntity.type(
        directory.path,
        followLinks: false,
      );
      if (type == FileSystemEntityType.notFound) {
        // Some platforms also report inaccessible metadata as not found.
        return !await directory.parent
            .list(followLinks: false)
            .any((entry) => entry.path == directory.path);
      }
      if (type != FileSystemEntityType.directory) return false;
      await directory.delete(recursive: true);
      return true;
    } on FileSystemException {
      return false;
    }
  }

  static Future<void> _removeMarker(File marker) async {
    try {
      await marker.delete();
    } on FileSystemException {
      // A later scan can remove the marker if it is still present.
    }
  }
}
