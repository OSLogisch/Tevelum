import 'dart:io';

import 'package:flutter/services.dart';
import 'package:tvl_core/tvl_core.dart';

/// A selected, streaming document with a provider-owned access lease.
abstract interface class DocumentSource {
  String get name;
  int get size;
  Future<Uint8List> read(int maxBytes);
  Future<void> rewind();
  Future<void> close();
}

/// Reopens a verified, privately leased restore in the upload worker.
final class ArchiveUploadSource extends FileDocumentSource {
  ArchiveUploadSource(
    super.file,
    super.name,
    super.size, {
    this.mime,
    this.created,
    this.modified,
  });

  final String? mime;
  final DateTime? created;
  final DateTime? modified;
}

/// User-selected Android SAF and Apple document-provider files. Reads managed by a background
/// Flutter isolate must first initialize its binary messenger.
final class NativeDocumentSources {
  const NativeDocumentSources();

  static const _channel = MethodChannel('app.tevelum/document_sources');

  Future<int> availableCacheBytes() async {
    final bytes = await _channel.invokeMethod<int>(
      'cacheAvailableBytes',
      const {},
    );
    if (bytes == null || bytes < 0) {
      throw const TvlException(
        TvlErrorCode.ioFailure,
        'Cache capacity unavailable',
      );
    }
    return bytes;
  }

  /// Exports already verified files through the user's native picker.
  Future<bool> export(List<String> paths) async =>
      await _channel.invokeMethod<bool>('exportFiles', {'paths': paths}) ??
      false;

  Future<bool> previewVideo(String path) async =>
      await _channel.invokeMethod<bool>('previewVideo', {'path': path}) ??
      false;

  Future<List<DocumentSource>> pick({required bool multiple}) async {
    final response = await _channel.invokeListMethod<Object?>('pickSources', {
      'multiple': multiple,
    });
    if (response == null) return const [];
    return [
      for (final item in response)
        switch (item) {
          {
            'token': final String token,
            'size': final int size,
            'name': final String name,
          }
              when size >= 0 =>
            _NativeDocumentSource(name, size, token),
          _ => throw const TvlException(
            TvlErrorCode.ioFailure,
            'Invalid source',
          ),
        },
    ];
  }
}

final class _NativeDocumentSource implements DocumentSource {
  const _NativeDocumentSource(this.name, this.size, this._token);

  @override
  final String name;
  @override
  final int size;
  final String _token;

  @override
  Future<Uint8List> read(int maxBytes) async {
    RangeError.checkValueInInterval(maxBytes, 1, TvlRecords.maxPlaintextBytes);
    final bytes = await _invoke<Uint8List>('read', {'maxBytes': maxBytes});
    if (bytes == null || bytes.length > maxBytes) {
      throw const TvlException(TvlErrorCode.ioFailure, 'Invalid source read');
    }
    return bytes;
  }

  @override
  Future<void> rewind() async => _invoke<void>('rewind');

  @override
  Future<void> close() async => _invoke<void>('close');

  Future<T?> _invoke<T>(
    String method, [
    Map<String, Object> arguments = const {},
  ]) => NativeDocumentSources._channel.invokeMethod<T>(method, {
    ...arguments,
    'token': _token,
  });
}

/// Compatibility name for callers using the Android picker.
typedef AndroidDocumentSources = NativeDocumentSources;

/// A user-selected desktop source. Only the worker opens the file handle.
class FileDocumentSource implements DocumentSource {
  FileDocumentSource(this.file, this.name, this.size);

  final File file;
  @override
  final String name;
  @override
  final int size;
  RandomAccessFile? _input;

  @override
  Future<Uint8List> read(int maxBytes) async =>
      (_input ??= await file.open()).read(maxBytes);

  @override
  Future<void> rewind() async => (_input ??= await file.open()).setPosition(0);

  @override
  Future<void> close() async {
    await _input?.close();
    _input = null;
  }
}
