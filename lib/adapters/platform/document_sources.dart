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
  Future<bool> export(List<String> paths, {bool restoredBatch = false}) async =>
      await _channel.invokeMethod<bool>('exportFiles', {
        'paths': paths,
        if (restoredBatch) 'restoredBatch': true,
      }) ??
      false;

  Future<List<DocumentSource>> pick({required bool multiple}) =>
      _pick('pickSources', {'multiple': multiple});

  Future<bool> photoPickerAvailable() async =>
      await _channel.invokeMethod<bool>('photoPickerAvailable') ?? false;

  Future<DocumentSource?> pickPhoto() async =>
      (await _pick('pickPhoto', const {})).singleOrNull;

  Future<List<DocumentSource>> _pick(
    String method,
    Map<String, Object> options,
  ) async {
    final response = await _channel.invokeListMethod<Object?>(method, options);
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
