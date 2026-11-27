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

/// User-selected Android SAF documents. Reads managed by a background
/// Flutter isolate must first initialize its binary messenger.
final class AndroidDocumentSources {
  const AndroidDocumentSources();

  static const _channel = MethodChannel('app.tevelum/document_sources');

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
            _AndroidDocumentSource(name, size, token),
          _ => throw const TvlException(
            TvlErrorCode.ioFailure,
            'Invalid source',
          ),
        },
    ];
  }
}

final class _AndroidDocumentSource implements DocumentSource {
  const _AndroidDocumentSource(this.name, this.size, this._token);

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
  ]) => AndroidDocumentSources._channel.invokeMethod<T>(method, {
    ...arguments,
    'token': _token,
  });
}
