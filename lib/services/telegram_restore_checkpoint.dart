import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:sodium/sodium.dart';
import 'package:tvl_core/tvl_core.dart';

import 'local_archive_inputs.dart';
import 'storage_transport.dart';

/// Stores resume evidence for one authenticated manifest. The caller owns the
/// private scratch directory, serializes its restore, and keeps [rowKey] alive
/// for the lifetime of the store. The fingerprint hashes the exact authenticated
/// manifest ciphertext, including its header.
final class TelegramRestoreCheckpointStore {
  TelegramRestoreCheckpointStore(
    this._sodium,
    this._scratch, {
    required SecureKey rowKey,
    required StorageDocumentRef manifestRef,
    required Uint8List manifestFingerprint,
  }) : _rowKey = rowKey,
       _aad = _associatedData(manifestRef, manifestFingerprint) {
    if (rowKey.length != 32) throw ArgumentError('Invalid restore row key');
  }

  static const _version = 1;
  static const _nonceBytes = 24;
  static const _tagBytes = 16;
  static const _digestBytes = 32;
  // Version, completed part count, plaintext bytes, prefix hash, codec usage.
  static const _payloadBytes = 1 + 4 + 8 + _digestBytes + 1;
  static const _recordBytes = _nonceBytes + _payloadBytes + _tagBytes;
  static final _hex = RegExp(r'^[0-9a-f]{64}$');

  final Sodium _sodium;
  final Directory _scratch;
  final SecureKey _rowKey;
  final Uint8List _aad;

  File get _checkpoint =>
      File('${_scratch.path}${Platform.pathSeparator}.restore-checkpoint');
  File get _pending => File('${_checkpoint.path}.tmp');

  /// Missing, uncommitted or invalid evidence requires a fresh restore.
  Future<TvlRestoreCheckpoint?> load() async {
    if (await _type(_scratch) != FileSystemEntityType.directory) return null;
    final record = await _readRecord(_checkpoint);
    if (record == null) return null;

    Uint8List? payload;
    try {
      payload = _sodium.crypto.aeadXChaCha20Poly1305IETF.decrypt(
        cipherText: Uint8List.sublistView(record, _nonceBytes),
        nonce: Uint8List.sublistView(record, 0, _nonceBytes),
        key: _rowKey,
        additionalData: _aad,
      );
      if (payload[0] != _version) return null;
      final bytes = ByteData.sublistView(payload);
      final count = bytes.getUint32(1);
      final size = bytes.getInt64(5);
      final compression = switch (payload.last) {
        0 => TvlCompression.raw,
        1 => TvlCompression.zstd,
        2 => TvlCompression.mixed,
        _ => null,
      };
      if (!_validBoundary(count, size) || compression == null) return null;
      return TvlRestoreCheckpoint(
        completedParts: count,
        plainBytes: size,
        prefixHash: LocalArchiveInputs.hex(
          Uint8List.sublistView(payload, 13, 13 + _digestBytes),
        ),
        compression: compression,
      );
    } on SodiumException {
      return null;
    } finally {
      payload?.fillRange(0, payload.length, 0);
    }
  }

  /// Replaces the checkpoint only after the new file was flushed and read back.
  Future<void> save(TvlRestoreCheckpoint checkpoint) async {
    final record = _seal(checkpoint);
    if (await _type(_scratch) != FileSystemEntityType.directory) {
      throw FileSystemException(
        'Invalid restore scratch directory',
        _scratch.path,
      );
    }
    final destination = _checkpoint;
    final pending = _pending;
    final destinationType = await _type(destination);
    if (destinationType != FileSystemEntityType.notFound &&
        destinationType != FileSystemEntityType.file) {
      throw FileSystemException(
        'Invalid restore checkpoint path',
        destination.path,
      );
    }
    await _removeOwnedEntry(pending);
    await pending.create(exclusive: true);
    try {
      await pending.writeAsBytes(record, flush: true);
      final written = await _readRecord(pending);
      if (written == null ||
          !record.indexed.every((entry) => entry.$2 == written[entry.$1])) {
        throw FileSystemException(
          'Restore checkpoint write did not verify',
          pending.path,
        );
      }
      await pending.rename(destination.path);
    } finally {
      await _removeOwnedEntry(pending);
    }
  }

  /// Removes only the two reserved checkpoint entries in this job directory.
  Future<void> discard() async {
    if (await _type(_scratch) != FileSystemEntityType.directory) return;
    await _removeOwnedEntry(_checkpoint);
    await _removeOwnedEntry(_pending);
  }

  Uint8List _seal(TvlRestoreCheckpoint checkpoint) {
    if (!_validBoundary(checkpoint.completedParts, checkpoint.plainBytes) ||
        !_hex.hasMatch(checkpoint.prefixHash)) {
      throw ArgumentError('Invalid restore checkpoint');
    }
    final payload = Uint8List(_payloadBytes);
    final bytes = ByteData.sublistView(payload);
    bytes.setUint8(0, _version);
    bytes.setUint32(1, checkpoint.completedParts);
    bytes.setInt64(5, checkpoint.plainBytes);
    for (var index = 0; index < _digestBytes; index++) {
      final offset = index * 2;
      payload[13 + index] = int.parse(
        checkpoint.prefixHash.substring(offset, offset + 2),
        radix: 16,
      );
    }
    payload[payload.length - 1] = switch (checkpoint.compression) {
      TvlCompression.raw => 0,
      TvlCompression.zstd => 1,
      TvlCompression.mixed => 2,
    };
    try {
      final nonce = _sodium.randombytes.buf(_nonceBytes);
      final cipher = _sodium.crypto.aeadXChaCha20Poly1305IETF.encrypt(
        message: payload,
        nonce: nonce,
        key: _rowKey,
        additionalData: _aad,
      );
      return Uint8List.fromList([...nonce, ...cipher]);
    } finally {
      payload.fillRange(0, payload.length, 0);
    }
  }

  static Future<Uint8List?> _readRecord(File file) async {
    if (await restoreScratchEntryType(file) != FileSystemEntityType.file ||
        await file.length() != _recordBytes) {
      return null;
    }
    final input = await file.open();
    try {
      final bytes = await input.read(_recordBytes + 1);
      return bytes.length == _recordBytes ? bytes : null;
    } finally {
      await input.close();
    }
  }

  static Future<void> _removeOwnedEntry(File file) async {
    final type = await _type(file);
    if (type == FileSystemEntityType.file) {
      await file.delete();
    } else if (type == FileSystemEntityType.link) {
      await Link(file.path).delete();
    }
  }

  static Future<FileSystemEntityType> _type(FileSystemEntity entity) =>
      FileSystemEntity.type(entity.path, followLinks: false);

  static bool _validBoundary(int count, int size) =>
      count > 0 &&
      count <= TvlHeader.maxFragments &&
      (size >= count || (count == 1 && size == 0));

  static Uint8List _associatedData(StorageDocumentRef ref, Uint8List digest) {
    if (digest.length != _digestBytes) {
      throw ArgumentError('Invalid restore manifest fingerprint');
    }
    return utf8.encode(
      jsonEncode([
        _version,
        'telegram_restore_checkpoint',
        'payload',
        [
          '${ref.topic.scope.accountId}',
          '${ref.topic.scope.chatId}',
          '${ref.topic.topicId}',
          '${ref.messageId}',
          LocalArchiveInputs.hex(digest),
        ],
      ]),
    );
  }
}

/// Distinguishes an absent scratch entry from inaccessible file metadata.
Future<FileSystemEntityType> restoreScratchEntryType(File file) async {
  final type = await FileSystemEntity.type(file.path, followLinks: false);
  if (type == FileSystemEntityType.notFound &&
      await file.parent
          .list(followLinks: false)
          .any((entry) => entry.path == file.path)) {
    throw FileSystemException(
      'Restore scratch entry is unavailable',
      file.path,
    );
  }
  return type;
}
