import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:sodium/sodium.dart';
import 'package:tvl_core/tvl_core.dart';

import 'local_archive_inputs.dart';
import 'storage_transport.dart';
import 'telegram_restore_checkpoint.dart';

/// Owns unfinished plaintext in an app-private, backup-excluded cache.
/// The durable checkpoint only advances after the verified bytes were flushed.
final class TelegramRestoreScratch {
  TelegramRestoreScratch._(
    this._directory,
    this._payload,
    this._store,
    this._lock,
    this._lockPath,
    this.checkpoint,
  );

  static final _active = <String>{};
  final Directory _directory;
  final File _payload;
  final TelegramRestoreCheckpointStore _store;
  final RandomAccessFile _lock;
  final String _lockPath;
  TvlRestoreCheckpoint? checkpoint;

  static Future<TelegramRestoreScratch> open({
    required Directory cache,
    required Directory lockDirectory,
    required Sodium sodium,
    required SecureKey rowKey,
    required StorageDocumentRef ref,
    required Uint8List fingerprint,
  }) async {
    if (await _type(cache.path) != FileSystemEntityType.directory ||
        await _type(lockDirectory.path) != FileSystemEntityType.directory)
      throw _unsafe;
    final root = cache.absolute.path;
    final lockPath =
        '${lockDirectory.absolute.path}${Platform.pathSeparator}.telegram-restore.lock';
    if (!_active.add(lockPath)) throw _busy;
    RandomAccessFile? lock;
    try {
      final lockType = await _type(lockPath);
      if (lockType != FileSystemEntityType.file &&
          lockType != FileSystemEntityType.notFound)
        throw _unsafe;
      lock = await File(lockPath).open(mode: FileMode.append);
      try {
        await lock.lock(FileLock.exclusive);
      } on FileSystemException {
        throw _busy;
      }
      final message = utf8.encode(
        jsonEncode([
          'TVL1 telegram restore scratch',
          ref.topic.scope.accountId,
          ref.topic.scope.chatId,
          ref.topic.topicId,
          ref.messageId,
        ]),
      );
      final digest = sodium.crypto.genericHash(
        message: message,
        key: rowKey,
        outLen: 32,
      );
      final id = LocalArchiveInputs.hex(digest);
      digest.fillRange(0, digest.length, 0);
      final directory = Directory(
        '$root${Platform.pathSeparator}tvl-resume-$id',
      );
      final payload = File('${directory.path}${Platform.pathSeparator}payload');
      final store = TelegramRestoreCheckpointStore(
        sodium,
        directory,
        rowKey: rowKey,
        manifestRef: ref,
        manifestFingerprint: fingerprint,
      );
      final type = await _type(directory.path);
      if (type != FileSystemEntityType.directory &&
          type != FileSystemEntityType.notFound)
        throw _unsafe;
      var checkpoint = type == FileSystemEntityType.directory
          ? await store.load()
          : null;
      final payloadType = await _type(payload.path);
      if (checkpoint == null ||
          payloadType != FileSystemEntityType.file ||
          await payload.length() < checkpoint.plainBytes) {
        // This path is reserved for this restore and locked across processes.
        if (type == FileSystemEntityType.directory)
          await directory.delete(recursive: true);
        await directory.create();
        await payload.create(exclusive: true);
        checkpoint = null;
      }
      return TelegramRestoreScratch._(
        directory,
        payload,
        store,
        lock,
        lockPath,
        checkpoint,
      );
    } catch (_) {
      try {
        await lock?.close();
      } finally {
        _active.remove(lockPath);
      }
      rethrow;
    }
  }

  Future<RandomAccessFile> openOutput() async {
    if (await _type(_payload.path) != FileSystemEntityType.file) throw _unsafe;
    final output = await _payload.open(mode: FileMode.append);
    try {
      final length = checkpoint?.plainBytes ?? 0;
      if (await output.length() < length) throw _unsafe;
      await output.truncate(length);
      return await output.setPosition(length);
    } catch (_) {
      await output.close();
      rethrow;
    }
  }

  Future<RandomAccessFile> openPrefix() async {
    if (await _type(_payload.path) != FileSystemEntityType.file) throw _unsafe;
    return _payload.open();
  }

  Future<void> save(RandomAccessFile output, TvlRestoreCheckpoint next) async {
    await output.flush();
    await _store.save(next);
    checkpoint = next;
  }

  Future<File> publish(String destination) => _payload.rename(destination);

  Future<void> close({required bool preserve}) async {
    try {
      if (preserve && checkpoint != null) {
        final output = await openOutput();
        try {
          await output.flush();
        } finally {
          await output.close();
        }
      } else {
        await _directory.delete(recursive: true);
      }
    } finally {
      try {
        await _lock.close();
      } finally {
        _active.remove(_lockPath);
      }
    }
  }

  static Future<FileSystemEntityType> _type(String path) =>
      FileSystemEntity.type(path, followLinks: false);

  static const _busy = TvlException(
    TvlErrorCode.conflict,
    'Restore scratch already locked',
  );
  static const _unsafe = TvlException(
    TvlErrorCode.ioFailure,
    'Restore scratch unavailable',
  );
}
