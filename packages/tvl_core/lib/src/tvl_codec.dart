import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:sodium/sodium.dart';

import 'format.dart';
import 'key_domains.dart';
import 'record_compression.dart';

/// Streams a single TVL v1 object. Run both methods on a worker isolate.
///
/// Output from decoding is authenticated one record at a time. Keep the full
/// result in private staging until the stream closes successfully and the
/// caller has verified any required manifest sizes and hashes.
final class TvlCodec {
  TvlCodec(this._sodium, DynamicLibrary library, {this.compression})
    : _native = _Secretstream(library) {
    final secretstream = _sodium.crypto.secretStream;
    if (secretstream.aBytes != 17 ||
        secretstream.headerBytes != 24 ||
        secretstream.keyBytes != 32) {
      throw StateError('Unexpected libsodium Secretstream ABI');
    }
  }

  final Sodium _sodium;
  final _Secretstream _native;
  final TvlRecordCompression? compression;
  static const _payloadPrefix = 5;
  static const _overhead = 17;

  Stream<Uint8List> encode(
    Stream<List<int>> source, {
    required SecureKey masterKey,
    required TvlKind kind,
    required Uint8List objectId,
    int fragmentNumber = 0,
    int? plaintextLimit,
    void Function(TvlRecordCodec)? onRecord,
    bool Function(Uint8List firstRecord)? shouldCompress,
  }) async* {
    final identity = TvlHeader(
      kind: kind,
      objectId: objectId,
      fragmentNumber: fragmentNumber,
      streamHeader: Uint8List(24),
    );
    var remaining = _budget(kind, plaintextLimit);
    var remainingContainer = TvlHeader.maxFragmentBytes - TvlHeader.length;
    final input = _ByteReader(source);
    final session = _SecretstreamSession(_native);
    try {
      final sodiumHeader = _withObjectKey(
        session,
        masterKey,
        identity,
        session.initPush,
      );
      final header = TvlHeader(
        kind: identity.kind,
        objectId: identity.objectId,
        fragmentNumber: identity.fragmentNumber,
        streamHeader: sodiumHeader,
      );
      yield header.encode();
      var index = 0;
      var compress = false;
      do {
        final bytes = await input.read(
          min(TvlRecords.maxPlaintextBytes, remaining + 1),
          reuse: true,
        );
        if (bytes.length > remaining) {
          throw const TvlException(
            TvlErrorCode.limitExceeded,
            'Plaintext budget exceeded',
          );
        }
        remaining -= bytes.length;
        final finalRecord = !await input.hasByte();
        if (bytes.isEmpty &&
            (kind != TvlKind.fragment || fragmentNumber != 1)) {
          throw const TvlException(
            TvlErrorCode.invalidFormat,
            'Empty record outside an empty file',
          );
        }

        if (index == 0 && kind == TvlKind.fragment && bytes.isNotEmpty) {
          compress = shouldCompress?.call(bytes) ?? true;
        }
        final compressed = compress
            ? compression?.compressIfSmaller(bytes)
            : null;
        final useCompression =
            compressed != null &&
            compressed.isNotEmpty &&
            compressed.length < bytes.length;
        final codec = useCompression ? TvlRecordCodec.zstd : TvlRecordCodec.raw;
        final body = useCompression ? compressed : bytes;
        final ciphertextLength = _payloadPrefix + body.length + _overhead;
        if (kind == TvlKind.fragment &&
            ciphertextLength + 4 > remainingContainer) {
          throw const TvlException(
            TvlErrorCode.limitExceeded,
            'Fragment container limit exceeded',
          );
        }
        remainingContainer -= ciphertextLength + 4;
        final ad = header.additionalData(
          index: index,
          ciphertextLength: ciphertextLength,
        );
        final tag = finalRecord ? TvlRecords.finalTag : TvlRecords.messageTag;
        final Uint8List record;
        try {
          record = session.push(body, bytes.length, useCompression, ad, tag);
        } finally {
          bytes.fillRange(0, bytes.length, 0);
        }
        onRecord?.call(codec);
        yield record;
        if (finalRecord) break;
        index++;
      } while (true);
    } finally {
      session.dispose();
      await input.cancel();
    }
  }

  Stream<Uint8List> decode(
    Stream<List<int>> source, {
    required SecureKey masterKey,
    TvlKind? expectedKind,
    int? plaintextLimit,
    // With transient output, consumers must copy bytes they retain before
    // requesting another chunk or cancelling the stream.
    bool transientOutput = false,
    void Function(TvlHeader)? onAuthenticatedHeader,
    void Function(TvlRecordCodec)? onRecord,
  }) async* {
    final input = _ByteReader(source);
    final session = _SecretstreamSession(_native);
    try {
      final header = TvlHeader.decode(
        await input.read(TvlHeader.length, exact: true),
      );
      if (expectedKind != null && header.kind != expectedKind) {
        throw const TvlException(
          TvlErrorCode.invalidFormat,
          'Unexpected object type',
        );
      }
      var remaining = _budget(header.kind, plaintextLimit);
      var remainingContainer = TvlHeader.maxFragmentBytes - TvlHeader.length;
      _withObjectKey(
        session,
        masterKey,
        header,
        (key) => session.initPull(key, header.streamHeader),
      );
      for (var index = 0; ; index++) {
        if (header.kind == TvlKind.fragment && remainingContainer < 4) {
          throw const TvlException(
            TvlErrorCode.limitExceeded,
            'Fragment container limit exceeded',
          );
        }
        final prefix = await input.read(4, exact: true);
        final length = TvlRecords.decodeCiphertextLength(prefix);
        if (header.kind == TvlKind.fragment &&
            length + 4 > remainingContainer) {
          throw const TvlException(
            TvlErrorCode.limitExceeded,
            'Fragment container limit exceeded',
          );
        }
        remainingContainer -= length + 4;
        final ciphertext = await input.read(length, exact: true);
        final ad = header.additionalData(
          index: index,
          ciphertextLength: length,
        );
        final (plaintext, tag) = session.pull(ciphertext, ad);
        Uint8List? expanded;
        try {
          final payload = TvlRecords.decodePayload(
            plaintext,
            kind: header.kind,
            remainingBudget: remaining,
          );
          TvlRecords.validateTag(
            tag,
            payload: payload,
            header: header,
            index: index,
          );
          remaining -= payload.originalLength;
          final finalRecord = tag == TvlRecords.finalTag;
          if (finalRecord && await input.hasByte()) {
            throw const TvlException(
              TvlErrorCode.invalidFormat,
              'Bytes after FINAL record',
            );
          }
          final Uint8List body;
          if (payload.codec == TvlRecordCodec.zstd) {
            final decoder = compression;
            if (decoder == null) {
              throw const TvlException(
                TvlErrorCode.unsupported,
                'Zstd adapter unavailable',
              );
            }
            body = expanded = decoder.decompress(
              payload.body,
              payload.originalLength,
            );
            if (body.length != payload.originalLength) {
              throw const TvlException(
                TvlErrorCode.invalidFormat,
                'Decoded record length mismatch',
              );
            }
          } else {
            body = payload.body;
          }
          if (index == 0) onAuthenticatedHeader?.call(header);
          onRecord?.call(payload.codec);
          if (body.isNotEmpty) yield body;
          if (finalRecord) break;
        } finally {
          if (transientOutput) {
            plaintext.fillRange(0, plaintext.length, 0);
            expanded?.fillRange(0, expanded.length, 0);
          }
        }
      }
    } finally {
      session.dispose();
      await input.cancel();
    }
  }

  int _budget(TvlKind kind, int? requested) {
    if (requested != null && requested < 0) {
      throw ArgumentError.value(
        requested,
        'plaintextLimit',
        'Must be non-negative',
      );
    }
    // Every wire record carries <= 1 MiB plaintext and is >= 26 bytes long.
    // This defensible bound also keeps remaining + 1 in the portable int range.
    final maximum = kind == TvlKind.fragment
        ? TvlHeader.maxFragmentBytes ~/
              (TvlRecords.minCiphertextBytes + 4) *
              TvlRecords.maxPlaintextBytes
        : TvlHeader.maxMetadataBytes;
    return requested == null ? maximum : min(requested, maximum);
  }

  T _withObjectKey<T>(
    _SecretstreamSession session,
    SecureKey master,
    TvlHeader identity,
    T Function(Pointer<Uint8>) use,
  ) {
    if (master.length != 32) {
      throw ArgumentError('A TVL master key must contain 32 bytes');
    }
    final key = _sodium.crypto.genericHash(
      message: TvlKeyDomains.object(identity),
      outLen: 32,
      key: master,
    );
    Pointer<Uint8>? nativeKey;
    try {
      nativeKey = session.native.allocate(32);
      nativeKey.asTypedList(32).setAll(0, key);
      return use(nativeKey);
    } finally {
      if (nativeKey != null) session.native.free(nativeKey);
      key.fillRange(0, key.length, 0);
    }
  }
}

final class _ByteReader {
  _ByteReader(Stream<List<int>> source) : _source = StreamIterator(source);

  final StreamIterator<List<int>> _source;
  List<int> _chunk = const [];
  int _offset = 0;
  Uint8List? _reusable;

  Future<bool> hasByte() async {
    while (_offset == _chunk.length) {
      final bool more;
      try {
        more = await _source.moveNext();
      } on IOException {
        throw const TvlException(
          TvlErrorCode.ioFailure,
          'Could not read TVL source',
        );
      }
      if (!more) return false;
      _chunk = _source.current;
      _offset = 0;
    }
    return true;
  }

  Future<Uint8List> read(
    int count, {
    bool exact = false,
    bool reuse = false,
  }) async {
    final bytes = reuse
        ? _reusable ??= Uint8List(TvlRecords.maxPlaintextBytes)
        : Uint8List(count);
    var written = 0;
    while (written < count && await hasByte()) {
      final length = min(count - written, _chunk.length - _offset);
      bytes.setRange(written, written + length, _chunk, _offset);
      written += length;
      _offset += length;
    }
    if (exact && written != count) {
      throw const TvlException(
        TvlErrorCode.invalidFormat,
        'Truncated TVL object',
      );
    }
    return Uint8List.sublistView(bytes, 0, written);
  }

  Future<void> cancel() {
    final bytes = _reusable;
    if (bytes != null) bytes.fillRange(0, bytes.length, 0);
    return _source.cancel();
  }
}

typedef _InitNative =
    Int Function(Pointer<Uint8>, Pointer<Uint8>, Pointer<Uint8>);
typedef _Init = int Function(Pointer<Uint8>, Pointer<Uint8>, Pointer<Uint8>);
typedef _PushNative =
    Int Function(
      Pointer<Uint8>,
      Pointer<Uint8>,
      Pointer<Uint64>,
      Pointer<Uint8>,
      Uint64,
      Pointer<Uint8>,
      Uint64,
      Uint8,
    );
typedef _Push =
    int Function(
      Pointer<Uint8>,
      Pointer<Uint8>,
      Pointer<Uint64>,
      Pointer<Uint8>,
      int,
      Pointer<Uint8>,
      int,
      int,
    );
typedef _PullNative =
    Int Function(
      Pointer<Uint8>,
      Pointer<Uint8>,
      Pointer<Uint64>,
      Pointer<Uint8>,
      Pointer<Uint8>,
      Uint64,
      Pointer<Uint8>,
      Uint64,
    );
typedef _Pull =
    int Function(
      Pointer<Uint8>,
      Pointer<Uint8>,
      Pointer<Uint64>,
      Pointer<Uint8>,
      Pointer<Uint8>,
      int,
      Pointer<Uint8>,
      int,
    );

// The high-level sodium push transformer emits its header while processing the
// first message. TVL needs that header before constructing the message AD.
final class _Secretstream {
  _Secretstream(DynamicLibrary library)
    : _malloc = library
          .lookupFunction<
            Pointer<Uint8> Function(Size),
            Pointer<Uint8> Function(int)
          >('sodium_malloc'),
      free = library
          .lookupFunction<
            Void Function(Pointer<Uint8>),
            void Function(Pointer<Uint8>)
          >('sodium_free'),
      clear = library
          .lookupFunction<
            Void Function(Pointer<Uint8>, Size),
            void Function(Pointer<Uint8>, int)
          >('sodium_memzero'),
      stateBytes = library.lookupFunction<Size Function(), int Function()>(
        'crypto_secretstream_xchacha20poly1305_statebytes',
      )(),
      initPush = library.lookupFunction<_InitNative, _Init>(
        'crypto_secretstream_xchacha20poly1305_init_push',
      ),
      initPull = library.lookupFunction<_InitNative, _Init>(
        'crypto_secretstream_xchacha20poly1305_init_pull',
      ),
      push = library.lookupFunction<_PushNative, _Push>(
        'crypto_secretstream_xchacha20poly1305_push',
      ),
      pull = library.lookupFunction<_PullNative, _Pull>(
        'crypto_secretstream_xchacha20poly1305_pull',
      );

  final Pointer<Uint8> Function(int) _malloc;
  final void Function(Pointer<Uint8>) free;
  final void Function(Pointer<Uint8>, int) clear;
  final int stateBytes;
  final _Init initPush;
  final _Init initPull;
  final _Push push;
  final _Pull pull;

  Pointer<Uint8> allocate(int bytes) {
    final pointer = _malloc(bytes);
    if (pointer == nullptr) {
      throw const TvlException(
        TvlErrorCode.ioFailure,
        'Could not allocate crypto buffer',
      );
    }
    return pointer;
  }
}

final class _SecretstreamSession {
  _SecretstreamSession(this.native);
  final _Secretstream native;
  final _allocations = <Pointer<Uint8>>[];

  late final _state = _allocate(native.stateBytes);
  late final _scratch = _allocate(68);
  late final _input = _allocate(TvlRecords.maxCiphertextBytes);
  late final _output = _allocate(TvlRecords.maxCiphertextBytes);
  late final _tag = _allocate(1);

  Pointer<Uint8> _allocate(int length) {
    final pointer = native.allocate(length);
    _allocations.add(pointer);
    return pointer;
  }

  Uint8List initPush(Pointer<Uint8> key) {
    if (native.initPush(_state, _scratch, key) != 0) {
      throw const TvlException(
        TvlErrorCode.ioFailure,
        'Could not initialize TVL encryption',
      );
    }
    return Uint8List.fromList(_scratch.asTypedList(24));
  }

  void initPull(Pointer<Uint8> key, Uint8List header) {
    _scratch.asTypedList(24).setAll(0, header);
    if (native.initPull(_state, _scratch, key) != 0) {
      throw const TvlException(
        TvlErrorCode.authenticationFailed,
        'Invalid Secretstream header',
      );
    }
  }

  Uint8List push(
    Uint8List body,
    int originalLength,
    bool compressed,
    Uint8List ad,
    int tag,
  ) {
    _scratch.asTypedList(ad.length).setAll(0, ad);
    const prefix = TvlCodec._payloadPrefix;
    final payloadLength = prefix + body.length;
    final ciphertextLength = payloadLength + TvlCodec._overhead;
    try {
      final payload = _input.asTypedList(payloadLength)
        ..[0] = compressed ? 1 : 0
        ..setRange(prefix, payloadLength, body);
      ByteData.sublistView(payload).setUint32(1, originalLength, Endian.little);
      if (native.push(
            _state,
            _output,
            nullptr,
            _input,
            payloadLength,
            _scratch,
            ad.length,
            tag,
          ) !=
          0) {
        throw const TvlException(
          TvlErrorCode.ioFailure,
          'Could not encrypt TVL record',
        );
      }
      final record = Uint8List(4 + ciphertextLength)
        ..setRange(
          4,
          4 + ciphertextLength,
          _output.asTypedList(ciphertextLength),
        );
      ByteData.sublistView(
        record,
      ).setUint32(0, ciphertextLength, Endian.little);
      return record;
    } finally {
      native.clear(_input, payloadLength);
    }
  }

  (Uint8List, int) pull(Uint8List ciphertext, Uint8List ad) {
    _scratch.asTypedList(ad.length).setAll(0, ad);
    _input.asTypedList(ciphertext.length).setAll(0, ciphertext);
    final plaintextLength = ciphertext.length - TvlCodec._overhead;
    try {
      if (native.pull(
            _state,
            _output,
            nullptr,
            _tag,
            _input,
            ciphertext.length,
            _scratch,
            ad.length,
          ) !=
          0) {
        throw const TvlException(
          TvlErrorCode.authenticationFailed,
          'TVL record authentication failed',
        );
      }
      return (
        Uint8List.fromList(_output.asTypedList(plaintextLength)),
        _tag.value,
      );
    } finally {
      native.clear(_output, plaintextLength);
    }
  }

  void dispose() {
    for (final pointer in _allocations.reversed) {
      native.free(pointer);
    }
  }
}
