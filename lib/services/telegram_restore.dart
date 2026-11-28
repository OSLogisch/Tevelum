import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:sodium/sodium.dart';
import 'package:tvl_core/tvl_core.dart';

import 'local_archive_inputs.dart';
import 'provider_archive.dart';
import 'storage_transport.dart';

/// Restore one explicitly selected Telegram manifest. The transport must
/// validate that downloaded files belong to its controlled cache directory.
final class TelegramRestore {
  TelegramRestore(
    this._transport,
    this._archive,
    this._sodium,
    this._privateCache, {
    Future<int> Function()? availableBytes,
    this.maxSearchPages = 20,
    this.maxCandidatesPerPart = 16,
  }) : _availableBytes = availableBytes {
    if (maxSearchPages < 1 || maxCandidatesPerPart < 1) {
      throw ArgumentError('Search bounds must be positive');
    }
  }

  final StorageTransport _transport;
  final TvlArchive _archive;
  final Sodium _sodium;
  final Directory _privateCache;
  final Future<int> Function()? _availableBytes;
  final int maxSearchPages;
  final int maxCandidatesPerPart;

  // A valid metadata container can use one nonempty byte per record. Bound
  // the encrypted download even when a remote sender uses that layout.
  static const _manifestLimit =
      TvlHeader.length + 27 * TvlHeader.maxMetadataBytes;
  static const _chunkBytes = 128 * 1024;
  static final _manifestName = RegExp(r'^[0-9a-f]{32}\.tvlm$');

  Future<ProviderArchiveArtifacts> restore({
    required StorageDocumentRef manifestRef,
    required SecureKey masterKey,
    void Function(int verified, int total)? onProgress,
  }) async {
    final selected = await _transport.inspectDocument(manifestRef);
    if (selected.ref != manifestRef ||
        manifestRef.messageId <= 0 ||
        !_manifestName.hasMatch(selected.name)) {
      throw _conflict;
    }
    final storedBytes = selected.size;
    if (storedBytes == null ||
        storedBytes < TvlHeader.length + 27 ||
        storedBytes > _manifestLimit) {
      throw _limit;
    }
    await _checkSpace(storedBytes, 0);
    final manifest = await _archive.readManifest(
      _downloadManifest(manifestRef, storedBytes),
      masterKey,
    );
    if (selected.name != '${manifest.objectId}.tvlm') throw _conflict;
    // The cache retains at most one TDLib fragment while plaintext grows.
    final largest = manifest.parts.fold<int>(
      0,
      (maxPart, part) => max(maxPart, part.storedBytes),
    );
    await _checkSpace(manifest.size, largest);
    onProgress?.call(0, manifest.size);

    TvlManifest.checkName(manifest.name);
    final stage = await _privateCache.createTemp('tvl-stage-');
    try {
      final file = File(
        '${stage.path}${Platform.pathSeparator}${manifest.name}',
      );
      await file.create(exclusive: true);
      final output = await file.open(mode: FileMode.writeOnly);
      try {
        var verified = 0;
        await _archive.restore(
          masterKey: masterKey,
          manifest: manifest,
          open: (part) => _fragment(manifestRef.topic, manifest.objectId, part),
          stage: (bytes) => output.writeFrom(bytes),
          onFragmentVerified: (part) {
            verified += part.plainBytes;
            onProgress?.call(verified, manifest.size);
          },
        );
        await output.flush();
      } finally {
        await output.close();
      }
      return (directory: stage, files: [file], manifest: manifest);
    } catch (_) {
      await stage.delete(recursive: true);
      rethrow;
    }
  }

  Stream<Uint8List> _downloadManifest(StorageDocumentRef ref, int size) async* {
    final file = await downloadStorageDocument(_transport, ref, maxBytes: size);
    try {
      final input = await file.open();
      try {
        yield* _readExact(input, size);
      } finally {
        await input.close();
      }
    } finally {
      await _transport.releaseDownloadedDocument(ref);
    }
  }

  Stream<Uint8List> _fragment(
    StorageTopicRef topic,
    String id,
    TvlManifestPart part,
  ) async* {
    final name = '${id}_${part.number.toString().padLeft(6, '0')}.tvlf';
    var sawCandidate = false;
    await for (final candidate in _candidates(topic, name, part)) {
      sawCandidate = true;
      final File file;
      try {
        file = await downloadStorageDocument(
          _transport,
          candidate.ref,
          maxBytes: part.storedBytes,
          includeNonstandardName: candidate.name != name,
        );
      } on StorageTransportException catch (error) {
        if (error.problem == StorageTransportProblem.notFound ||
            error.problem == StorageTransportProblem.invalidDocument)
          continue;
        rethrow;
      }
      try {
        final input = await file.open();
        try {
          if (await input.length() != part.storedBytes) continue;
          final hash = _sodium.crypto.genericHash.createConsumer(outLen: 32);
          try {
            await for (final bytes in _readExact(input, part.storedBytes)) {
              hash.add(bytes);
            }
          } on TvlException catch (error) {
            if (error.code != TvlErrorCode.conflict) rethrow;
            await hash.close();
            continue;
          } catch (_) {
            await hash.close();
            rethrow;
          }
          if (LocalArchiveInputs.hex(await hash.close()) != part.hash) continue;
          await input.setPosition(0);
          yield* _readExact(input, part.storedBytes);
          return;
        } finally {
          await input.close();
        }
      } finally {
        await _transport.releaseDownloadedDocument(candidate.ref);
      }
    }
    throw sawCandidate
        ? const TvlException(
            TvlErrorCode.authenticationFailed,
            'No matching remote fragment',
          )
        : const TvlException(
            TvlErrorCode.missingPart,
            'Remote fragment unavailable',
          );
  }

  Stream<StorageDocument> _candidates(
    StorageTopicRef topic,
    String name,
    TvlManifestPart part,
  ) async* {
    final tried = <int>{};
    final hint = int.tryParse(part.messageId ?? '');
    if (hint != null && hint > 0) {
      final ref = (topic: topic, messageId: hint);
      try {
        final document = await _transport.inspectDocument(
          ref,
          includeNonstandardName: true,
        );
        if (document.ref != ref) throw _conflict;
        if (document.size == part.storedBytes) {
          tried.add(hint);
          yield document;
        }
      } on StorageTransportException catch (error) {
        if (error.problem != StorageTransportProblem.notFound &&
            error.problem != StorageTransportProblem.invalidDocument)
          rethrow;
      }
    }
    final cursors = <int>{};
    int? cursor;
    for (var pageIndex = 0; pageIndex < maxSearchPages; pageIndex++) {
      final page = await _transport.listDocuments(
        topic,
        cursor: cursor,
        fileName: name,
      );
      for (final document in page.items) {
        if (document.ref.topic != topic || document.ref.messageId <= 0)
          throw _conflict;
        if (document.name != name ||
            document.size != part.storedBytes ||
            tried.contains(document.ref.messageId))
          continue;
        if (tried.length == maxCandidatesPerPart) throw _limit;
        tried.add(document.ref.messageId);
        yield document;
      }
      cursor = page.next;
      if (cursor == null) return;
      if (!cursors.add(cursor)) throw _limit;
    }
    throw _limit;
  }

  static Stream<Uint8List> _readExact(RandomAccessFile input, int size) async* {
    var remaining = size;
    while (remaining > 0) {
      final chunk = await input.read(min(_chunkBytes, remaining));
      if (chunk.isEmpty) throw _conflict;
      remaining -= chunk.length;
      yield chunk;
    }
    if ((await input.read(1)).isNotEmpty) throw _conflict;
  }

  Future<void> _checkSpace(int output, int scratch) async {
    final available = await _availableBytes?.call();
    if (available != null && output > available - scratch) {
      throw const ProviderSpaceException();
    }
  }

  static const _conflict = TvlException(
    TvlErrorCode.conflict,
    'Remote document changed',
  );
  static const _limit = TvlException(
    TvlErrorCode.limitExceeded,
    'Remote restore limit reached',
  );
}
