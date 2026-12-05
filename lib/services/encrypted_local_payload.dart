import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:sodium/sodium.dart';
import 'package:tvl_core/tvl_core.dart';

import '../adapters/platform/document_sources.dart';

/// Private content kept as one or more TVL fragments. The path and header contain only an
/// opaque ID. Publishing the final path requires a complete encrypted write.
final class EncryptedLocalPayload {
  const EncryptedLocalPayload(this.file, this.id, this.size);

  final File file;
  final String id;
  final int size;

  static const _legacyLimit = TvlHeader.maxFragmentBytes - 1024 * 1024;
  static const _fragmentBytes = 1024 * 1024 * 1024;
  static const maxBytes = _fragmentBytes * TvlHeader.maxFragments;

  bool get _multipart => size > _legacyLimit;

  int get _fragmentCount =>
      _multipart ? (size + _fragmentBytes - 1) ~/ _fragmentBytes : 1;

  int _partSize(int index) =>
      _multipart ? min(size - index * _fragmentBytes, _fragmentBytes) : size;

  static int _storedSize(int bytes) {
    final recordBytes = TvlRecords.maxPlaintextBytes;
    final records = max(1, (bytes + recordBytes - 1) ~/ recordBytes);
    return TvlHeader.length +
        bytes +
        records * (TvlRecords.minCiphertextBytes + 4);
  }

  // Bind subsequent fragments to this particular write. Replacement uses the
  // same payload ID but the codec generates a fresh first stream header.
  static Uint8List _continuationId(TvlHeader header) =>
      Uint8List.fromList(sha256.convert(header.encode()).bytes.sublist(0, 16));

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
        var object = _object;
        for (var index = 0; index < _fragmentCount; index++) {
          final bytes = _partSize(index);
          var firstBlock = true;
          await for (final block in codec.encode(
            _input(source, bytes, isOpen),
            masterKey: key,
            kind: TvlKind.fragment,
            objectId: object,
            fragmentNumber: index + 1,
            plaintextLimit: bytes,
            shouldCompress: (_) => false,
          )) {
            if (!isOpen()) throw _locked;
            if (_multipart && index == 0 && firstBlock) {
              object = _continuationId(TvlHeader.decode(block));
              firstBlock = false;
            }
            await sink.writeFrom(block);
          }
        }
        if ((await source.read(1)).isNotEmpty) throw _sourceChanged;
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
    int bytes,
    bool Function() isOpen,
  ) async* {
    var remaining = bytes;
    while (remaining != 0) {
      if (!isOpen()) throw _locked;
      final limit = min(remaining, TvlRecords.maxPlaintextBytes);
      final chunk = await source.read(limit);
      try {
        if (chunk.isEmpty || chunk.length > limit) throw _sourceChanged;
        remaining -= chunk.length;
        yield chunk;
      } finally {
        chunk.fillRange(0, chunk.length, 0);
      }
    }
  }

  Stream<Uint8List> open(TvlCodec codec, SecureKey key) async* {
    if (size < 0 || size > maxBytes) throw _sourceChanged;
    final count = _fragmentCount;
    if (_multipart &&
        await file.length() !=
            (count - 1) * _storedSize(_fragmentBytes) +
                _storedSize(_partSize(count - 1))) {
      throw _sourceChanged;
    }
    var object = _object;
    var offset = 0;
    for (var index = 0; index < count; index++) {
      final bytes = _partSize(index);
      final end = offset + _storedSize(bytes);
      var remaining = bytes;
      await for (final block in codec.decode(
        _multipart ? file.openRead(offset, end) : file.openRead(),
        masterKey: key,
        expectedKind: TvlKind.fragment,
        transientOutput: true,
        plaintextLimit: bytes,
        onAuthenticatedHeader: (header) {
          if (header.fragmentNumber != index + 1) throw _sourceChanged;
          for (var byte = 0; byte < object.length; byte++) {
            if (object[byte] != header.objectId[byte]) throw _sourceChanged;
          }
          if (_multipart && index == 0) object = _continuationId(header);
        },
      )) {
        remaining -= block.length;
        yield block;
      }
      if (remaining != 0) throw _sourceChanged;
      offset = end;
    }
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
