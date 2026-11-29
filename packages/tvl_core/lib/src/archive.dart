import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:sodium/sodium.dart';

import 'format.dart';
import 'manifest.dart';
import 'tvl_codec.dart';

enum TvlCompressionMode { off, auto, on }

typedef TvlReadChunk = Future<Uint8List> Function(int maxBytes);
typedef TvlWriteDocument =
    Future<void> Function(String name, Stream<Uint8List> bytes);

/// Evidence for the verified, unpublished plaintext ending at a part boundary.
/// Store this value in an authenticated journal bound to the restore operation.
final class TvlRestoreCheckpoint {
  const TvlRestoreCheckpoint({
    required this.completedParts,
    required this.plainBytes,
    required this.prefixHash,
    required this.compression,
  });

  final int completedParts;
  final int plainBytes;
  final String prefixHash;
  final TvlCompression compression;
}

/// Coordinates one complete TVL document set on a worker isolate.
/// Callers own the source, destinations and any transaction around the set.
final class TvlArchive {
  const TvlArchive(this._sodium, this._codec);

  final Sodium _sodium;
  final TvlCodec _codec;

  static const defaultFragmentBytes = 1900000000;

  Future<TvlManifest> encrypt({
    required SecureKey masterKey,
    required String name,
    required int size,
    required TvlReadChunk read,
    required TvlWriteDocument write,
    int fragmentBytes = defaultFragmentBytes,
    TvlCompressionMode compressionMode = TvlCompressionMode.auto,
    String? mime,
    DateTime? created,
    DateTime? modified,
    DateTime? uploaded,
  }) async {
    TvlManifest.checkName(name);
    final capacity = fragmentCapacity(fragmentBytes);
    if (size < 0) throw ArgumentError.value(size, 'size');
    final count = size == 0 ? 1 : (size - 1) ~/ capacity + 1;
    if (count > TvlHeader.maxFragments) {
      throw const TvlException(
        TvlErrorCode.limitExceeded,
        'Too many fragments',
      );
    }
    final objectId = _sodium.randombytes.buf(16);
    final id = _hex(objectId);
    final parts = <Map<String, Object>>[];
    final codecs = <TvlRecordCodec>{};
    bool? compressionEnabled;
    final content = _hash();
    String contentHash;
    try {
      var remaining = size;
      for (var number = 1; number <= count; number++) {
        final plainBytes = min(remaining, capacity);
        final partHash = _hash();
        var stored = 0;
        var exhausted = false;
        String hash;
        try {
          final encoded = _codec.encode(
            _readPart(read, plainBytes, content),
            masterKey: masterKey,
            kind: TvlKind.fragment,
            objectId: objectId,
            fragmentNumber: number,
            plaintextLimit: plainBytes,
            onRecord: codecs.add,
            shouldCompress: (bytes) =>
                compressionEnabled ??= switch (compressionMode) {
                  TvlCompressionMode.off => false,
                  TvlCompressionMode.auto => shouldCompressAutomatically(bytes),
                  TvlCompressionMode.on => true,
                },
          );
          final name = '${id}_${number.toString().padLeft(6, '0')}.tvlf';
          await write(name, () async* {
            await for (final bytes in encoded) {
              stored += bytes.length;
              partHash.add(bytes);
              yield bytes;
            }
            exhausted = true;
          }());
          if (!exhausted) {
            throw const TvlException(TvlErrorCode.ioFailure, 'Incomplete sink');
          }
        } finally {
          hash = _hex(await partHash.close());
        }
        parts.add({
          'n': number,
          'plain': '$plainBytes',
          'stored': '$stored',
          'hash': hash,
        });
        remaining -= plainBytes;
      }
      if ((await read(1)).isNotEmpty) throw _sourceChanged;
    } finally {
      contentHash = _hex(await content.close());
    }
    final metadata = utf8.encode(
      jsonEncode({
        'version': 1,
        'id': id,
        'name': name,
        'size': '$size',
        'mime': mime,
        'created': _time(created),
        'modified': _time(modified),
        'uploaded': _time(uploaded ?? DateTime.now()),
        'compression': _compression(codecs).name,
        'count': count,
        'parts': parts,
        'contentHash': contentHash,
      }),
    );
    final manifest = TvlManifest.decode(
      metadata,
      TvlHeader(
        kind: TvlKind.manifest,
        objectId: objectId,
        fragmentNumber: 0,
        streamHeader: Uint8List(24),
      ),
    );
    var exhausted = false;
    await write('$id.tvlm', () async* {
      yield* _codec.encode(
        Stream.value(metadata),
        masterKey: masterKey,
        kind: TvlKind.manifest,
        objectId: objectId,
      );
      exhausted = true;
    }());
    if (!exhausted) {
      throw const TvlException(TvlErrorCode.ioFailure, 'Incomplete sink');
    }
    return manifest;
  }

  Future<TvlManifest> readManifest(
    Stream<List<int>> source,
    SecureKey masterKey,
  ) async {
    final plaintext = BytesBuilder(copy: false);
    late TvlHeader header;
    await for (final chunk in _codec.decode(
      source,
      masterKey: masterKey,
      expectedKind: TvlKind.manifest,
      onAuthenticatedHeader: (value) => header = value,
    )) {
      plaintext.add(chunk);
    }
    return TvlManifest.decode(plaintext.takeBytes(), header);
  }

  /// Writes only authenticated records to [stage]. Publish the stage only
  /// when this method returns successfully, and discard it on any error.
  /// [onFragmentVerified] reports a fragment after its length and hash match.
  /// [onCheckpoint] is awaited before opening the next fragment. The caller
  /// can flush the stage and persist the new checkpoint in that order.
  /// To resume, [readPrefix] must read exactly the staged prefix from offset
  /// zero, honor its byte limit and return empty at EOF. Replay completes
  /// before [open] or [stage] is called.
  Future<void> restore({
    required SecureKey masterKey,
    required TvlManifest manifest,
    required Stream<List<int>> Function(TvlManifestPart part) open,
    required Future<void> Function(Uint8List chunk) stage,
    void Function(TvlManifestPart part)? onFragmentVerified,
    TvlRestoreCheckpoint? resumeFrom,
    TvlReadChunk? readPrefix,
    Future<void> Function(TvlRestoreCheckpoint checkpoint)? onCheckpoint,
  }) async {
    if ((resumeFrom == null) != (readPrefix == null)) {
      throw ArgumentError(
        'resumeFrom and readPrefix must be supplied together',
      );
    }
    final codecs = <TvlRecordCodec>{};
    var chain = '';
    var completedBytes = 0;
    final content = _hash();
    String contentHash;
    try {
      if (resumeFrom != null) {
        final count = resumeFrom.completedParts;
        if (count < 1 || count > manifest.parts.length) throw _mismatch;
        final parts = manifest.parts.take(count);
        completedBytes = parts.fold<int>(0, (n, part) => n + part.plainBytes);
        if (completedBytes != resumeFrom.plainBytes) throw _mismatch;
        final read = readPrefix!;
        for (final part in parts) {
          final plainHash = _hash();
          late Uint8List digest;
          try {
            var remaining = part.plainBytes;
            while (remaining > 0) {
              final limit = min(remaining, TvlRecords.maxPlaintextBytes);
              final bytes = await read(limit);
              if (bytes.isEmpty || bytes.length > limit) throw _mismatch;
              plainHash.add(bytes);
              content.add(bytes);
              remaining -= bytes.length;
            }
          } finally {
            digest = await plainHash.close();
          }
          chain = _extendPrefix(manifest, part, chain, digest);
        }
        if (_checkpointHash(chain, resumeFrom.compression) !=
                resumeFrom.prefixHash ||
            (await read(1)).isNotEmpty) {
          throw _mismatch;
        }
        if (resumeFrom.compression != TvlCompression.zstd) {
          codecs.add(TvlRecordCodec.raw);
        }
        if (resumeFrom.compression != TvlCompression.raw) {
          codecs.add(TvlRecordCodec.zstd);
        }
      }
      for (final part in manifest.parts.skip(resumeFrom?.completedParts ?? 0)) {
        final partHash = _hash();
        var stored = 0;
        final plainHash = onCheckpoint == null ? null : _hash();
        Uint8List? digest;
        var plain = 0;
        String hash;
        try {
          final source = open(part).map((bytes) {
            if (bytes.length > part.storedBytes - stored) throw _mismatch;
            stored += bytes.length;
            partHash.add(
              bytes is Uint8List ? bytes : Uint8List.fromList(bytes),
            );
            return bytes;
          });
          final decoded = _codec.decode(
            source,
            masterKey: masterKey,
            expectedKind: TvlKind.fragment,
            plaintextLimit: part.plainBytes,
            onAuthenticatedHeader: (value) {
              if (value.fragmentNumber != part.number ||
                  _hex(value.objectId) != manifest.objectId) {
                throw const TvlException(
                  TvlErrorCode.conflict,
                  'Fragment identity mismatch',
                );
              }
            },
            onRecord: codecs.add,
          );
          await for (final bytes in decoded) {
            plainHash?.add(bytes);
            plain += bytes.length;
            content.add(bytes);
            await stage(bytes);
          }
        } finally {
          digest = await plainHash?.close();
          hash = _hex(await partHash.close());
        }
        if (stored != part.storedBytes ||
            plain != part.plainBytes ||
            hash != part.hash) {
          throw _mismatch;
        }
        onFragmentVerified?.call(part);
        if (onCheckpoint != null) {
          chain = _extendPrefix(manifest, part, chain, digest!);
          completedBytes += plain;
          final compression = _compression(codecs);
          await onCheckpoint(
            TvlRestoreCheckpoint(
              completedParts: part.number,
              plainBytes: completedBytes,
              prefixHash: _checkpointHash(chain, compression),
              compression: compression,
            ),
          );
        }
      }
    } finally {
      contentHash = _hex(await content.close());
    }
    if (contentHash != manifest.contentHash ||
        _compression(codecs) != manifest.compression) {
      throw _mismatch;
    }
  }

  // All fields are canonical decimal, lowercase hex or fixed enum names.
  // Domains and field separators keep the transcripts unambiguous.
  String _extendPrefix(
    TvlManifest manifest,
    TvlManifestPart part,
    String previous,
    Uint8List digest,
  ) => _hashText(
    'tvl.restore.part.v1|${manifest.objectId}|${manifest.contentHash}|'
    '${part.number}|${part.plainBytes}|${part.hash}|$previous|${_hex(digest)}',
  );

  String _checkpointHash(String chain, TvlCompression compression) =>
      _hashText('tvl.restore.checkpoint.v1|$chain|${compression.name}');

  String _hashText(String value) =>
      _hex(_sodium.crypto.genericHash(message: utf8.encode(value), outLen: 32));

  /// TVL Auto mode uses one bounded sample and skips common compressed formats.
  bool shouldCompressAutomatically(Uint8List bytes) {
    final compression = _codec.compression;
    if (compression == null ||
        _startsWith(bytes, const [0xff, 0xd8, 0xff]) ||
        _startsWith(bytes, const [0x1f, 0x8b]) ||
        _startsWith(bytes, const [0x50, 0x4b]) ||
        _startsWith(bytes, const [0x89, 0x50, 0x4e, 0x47]) ||
        _startsWith(bytes, const [0x66, 0x74, 0x79, 0x70], offset: 4)) {
      return false;
    }
    final sample = Uint8List.sublistView(bytes, 0, min(bytes.length, 65536));
    final compressed = compression.compressIfSmaller(sample);
    return compressed != null && compressed.length * 100 <= sample.length * 95;
  }

  static bool _startsWith(Uint8List bytes, List<int> magic, {int offset = 0}) {
    if (bytes.length < magic.length + offset) return false;
    for (var index = 0; index < magic.length; index++) {
      if (bytes[offset + index] != magic[index]) return false;
    }
    return true;
  }

  GenericHashConsumer _hash() =>
      _sodium.crypto.genericHash.createConsumer(outLen: 32);

  static Stream<Uint8List> _readPart(
    TvlReadChunk read,
    int bytes,
    GenericHashConsumer hash,
  ) async* {
    var remaining = bytes;
    while (remaining > 0) {
      final request = min(remaining, TvlRecords.maxPlaintextBytes);
      final chunk = await read(request);
      if (chunk.isEmpty || chunk.length > request) throw _sourceChanged;
      remaining -= chunk.length;
      hash.add(chunk);
      yield chunk;
    }
  }

  /// Maximum plain bytes that fit the container even when every record is raw.
  static int fragmentCapacity(int limit) {
    if (limit <= TvlHeader.length + 26 || limit > TvlHeader.maxFragmentBytes) {
      throw ArgumentError.value(limit, 'fragmentBytes');
    }
    const record = TvlRecords.maxPlaintextBytes;
    final budget = limit - TvlHeader.length;
    return budget ~/ (record + 26) * record +
        max(0, budget % (record + 26) - 26);
  }

  static TvlCompression _compression(Set<TvlRecordCodec> codecs) {
    if (codecs.length > 1) return TvlCompression.mixed;
    return codecs.single == TvlRecordCodec.raw
        ? TvlCompression.raw
        : TvlCompression.zstd;
  }

  static String _hex(Uint8List value) =>
      value.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();

  static String? _time(DateTime? value) {
    if (value == null) return null;
    final utc = value.toUtc();
    return DateTime.fromMillisecondsSinceEpoch(
      utc.millisecondsSinceEpoch,
      isUtc: true,
    ).toIso8601String();
  }

  static const _sourceChanged = TvlException(
    TvlErrorCode.conflict,
    'Source length changed during encryption',
  );
  static const _mismatch = TvlException(
    TvlErrorCode.authenticationFailed,
    'Document set integrity mismatch',
  );
}
