import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:sodium/sodium.dart';
import 'package:tvl_core/tvl_core.dart';

import '../adapters/platform/document_sources.dart';

/// Private content kept as a TVL fragment. The path and header contain only an
/// opaque ID. Publishing the final path requires a complete encrypted write.
final class EncryptedLocalPayload {
  const EncryptedLocalPayload(this.file, this.id, this.size);

  final File file;
  final String id;
  final int size;

  static const maxBytes = TvlHeader.maxFragmentBytes - 1024 * 1024;

  Uint8List get _object => Uint8List.fromList([
    for (var i = 0; i < id.length; i += 2)
      int.parse(id.substring(i, i + 2), radix: 16),
  ]);

  Future<void> save(
    DocumentSource source,
    TvlCodec codec,
    SecureKey key, {
    required bool Function() isOpen,
  }) async {
    if (size < 0 || size > maxBytes || source.size != size) {
      throw const TvlException(
        TvlErrorCode.limitExceeded,
        'Offline payload size',
      );
    }
    await file.parent.create(recursive: true);
    final stage = await file.parent.createTemp('staging-');
    try {
      final encrypted = File(
        '${stage.path}${Platform.pathSeparator}payload.tvlf',
      );
      final sink = await encrypted.open(mode: FileMode.writeOnly);
      try {
        await for (final block in codec.encode(
          _input(source, isOpen),
          masterKey: key,
          kind: TvlKind.fragment,
          objectId: _object,
          fragmentNumber: 1,
          plaintextLimit: size,
          shouldCompress: (_) => false,
        )) {
          if (!isOpen()) throw _locked;
          await sink.writeFrom(block);
        }
        await sink.flush();
      } finally {
        await sink.close();
      }
      if (!isOpen()) throw _locked;
      await encrypted.rename(file.path);
    } finally {
      await stage.delete(recursive: true);
    }
  }

  Stream<List<int>> _input(
    DocumentSource source,
    bool Function() isOpen,
  ) async* {
    var remaining = size;
    while (remaining != 0) {
      if (!isOpen()) throw _locked;
      final chunk = await source.read(
        remaining < TvlRecords.maxPlaintextBytes
            ? remaining
            : TvlRecords.maxPlaintextBytes,
      );
      try {
        if (chunk.isEmpty || chunk.length > remaining) throw _sourceChanged;
        remaining -= chunk.length;
        yield chunk;
      } finally {
        chunk.fillRange(0, chunk.length, 0);
      }
    }
    if ((await source.read(1)).isNotEmpty) throw _sourceChanged;
  }

  Stream<Uint8List> open(TvlCodec codec, SecureKey key) async* {
    var remaining = size;
    final object = _object;
    await for (final block in codec.decode(
      file.openRead(),
      masterKey: key,
      expectedKind: TvlKind.fragment,
      transientOutput: true,
      plaintextLimit: size,
      onAuthenticatedHeader: (header) {
        if (header.fragmentNumber != 1 ||
            List.generate(
              object.length,
              (i) => i,
            ).any((i) => object[i] != header.objectId[i])) {
          throw _sourceChanged;
        }
      },
    )) {
      remaining -= block.length;
      yield block;
    }
    if (remaining != 0) throw _sourceChanged;
  }

  static const _sourceChanged = TvlException(
    TvlErrorCode.conflict,
    'Offline source has changed',
  );
  static const _locked = TvlException(
    TvlErrorCode.ioFailure,
    'Vault is locked',
  );
}

/// The upload worker opens its own cryptographic reader with the unlocked key.
/// The selected provider need not exist once the encrypted payload is written.
final class EncryptedUploadSource implements DocumentSource {
  EncryptedUploadSource(this.payload, this.name, this.codec, this.key);

  final EncryptedLocalPayload payload;
  final TvlCodec codec;
  final SecureKey key;

  @override
  final String name;
  @override
  int get size => payload.size;
  StreamIterator<Uint8List>? _reader;
  Uint8List? _buffer;
  int _offset = 0;

  @override
  Future<Uint8List> read(int maxBytes) async {
    final reader = _reader ??= StreamIterator(payload.open(codec, key));
    final current = _buffer;
    if (current == null || _offset == current.length) {
      if (!await reader.moveNext()) return Uint8List(0);
      _buffer = reader.current;
      _offset = 0;
    }
    final bytes = _buffer!;
    final end = _offset + maxBytes < bytes.length
        ? _offset + maxBytes
        : bytes.length;
    final result = Uint8List.fromList(
      Uint8List.sublistView(bytes, _offset, end),
    );
    _offset = end;
    return result;
  }

  @override
  Future<void> rewind() => close();

  @override
  Future<void> close() async {
    await _reader?.cancel();
    _reader = null;
    _buffer = null;
    _offset = 0;
  }
}
