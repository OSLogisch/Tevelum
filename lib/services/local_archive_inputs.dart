import 'dart:typed_data';

import 'package:sodium/sodium.dart';
import 'package:tvl_core/tvl_core.dart';

abstract interface class LocalArchiveInput {
  Future<Uint8List> read(int bytes);
  Future<void> rewind();
  Future<void> close();
}

typedef OpenLocalArchiveInput = Future<LocalArchiveInput> Function(String);

final class LocalArchiveInputs {
  const LocalArchiveInputs(this._open, this._sodium);

  final OpenLocalArchiveInput _open;
  final Sodium _sodium;

  Stream<Uint8List> read(String path) async* {
    final input = await _open(path);
    try {
      yield* _chunks(input);
    } finally {
      await input.close();
    }
  }

  Future<Map<int, List<String>>> index(
    TvlManifest manifest,
    Iterable<String> paths,
  ) async {
    final index = <int, List<String>>{};
    for (final path in paths.toSet()) {
      final input = await _open(path);
      try {
        final TvlHeader header;
        try {
          header = TvlHeader.decode(await input.read(TvlHeader.length));
        } on TvlException catch (error) {
          if (error.code == TvlErrorCode.invalidFormat ||
              error.code == TvlErrorCode.unsupported) {
            continue;
          }
          rethrow;
        }
        if (header.kind == TvlKind.fragment &&
            hex(header.objectId) == manifest.objectId &&
            header.fragmentNumber <= manifest.parts.length) {
          index.putIfAbsent(header.fragmentNumber, () => []).add(path);
        }
      } finally {
        await input.close();
      }
    }
    if (index.length != manifest.parts.length) {
      throw const TvlException(
        TvlErrorCode.missingPart,
        'Missing TVL fragment',
      );
    }
    return index;
  }

  Stream<Uint8List> select(
    List<String> candidates,
    TvlManifestPart part,
  ) async* {
    if (candidates.length == 1) {
      yield* read(candidates.single);
      return;
    }
    for (final path in candidates) {
      final input = await _open(path);
      try {
        final hash = _sodium.crypto.genericHash.createConsumer(outLen: 32);
        var remaining = part.storedBytes;
        final Uint8List digest;
        try {
          await for (final bytes in _chunks(input)) {
            if (bytes.length > remaining) {
              remaining = -1;
              break;
            }
            remaining -= bytes.length;
            hash.add(bytes);
          }
        } finally {
          digest = await hash.close();
        }
        if (remaining != 0 || hex(digest) != part.hash) continue;
        await input.rewind();
        yield* _chunks(input);
        return;
      } finally {
        await input.close();
      }
    }
    throw const TvlException(
      TvlErrorCode.authenticationFailed,
      'No fragment matches the manifest hash',
    );
  }

  static Stream<Uint8List> _chunks(LocalArchiveInput input) async* {
    while (true) {
      final bytes = await input.read(64 * 1024);
      if (bytes.isEmpty) return;
      yield bytes;
    }
  }

  static String hex(List<int> bytes) =>
      bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
}
