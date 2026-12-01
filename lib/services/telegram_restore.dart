import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:sodium/sodium.dart';
import 'package:tvl_core/tvl_core.dart';

import 'local_archive_inputs.dart';
import 'provider_archive.dart';
import 'storage_transport.dart';
import 'telegram_restore_scratch.dart';

/// The requester paused between transport operations.
final class TelegramRestorePaused implements Exception {
  const TelegramRestorePaused({this.transferId});

  final int? transferId;
}

/// Restore one explicitly selected Telegram manifest. The transport must
/// validate that downloaded files belong to its controlled cache directory.
final class TelegramRestore {
  TelegramRestore(
    this._transport,
    this._archive,
    this._sodium,
    this._privateCache, {
    Future<int> Function()? availableBytes,
    SecureKey? resumeRowKey,
    Directory? resumeLockDirectory,
    this.maxSearchPages = 20,
    this.maxCandidatesPerPart = 16,
    this.maxDeepScanDownloads = 128,
    this.maxDeepScanExtraBytes = defaultMaxDeepScanExtraBytes,
  }) : _availableBytes = availableBytes,
       _resumeRowKey = resumeRowKey,
       _resumeLockDirectory = resumeLockDirectory ?? _privateCache {
    if (maxSearchPages < 1 ||
        maxCandidatesPerPart < 1 ||
        maxDeepScanDownloads < 1 ||
        maxDeepScanExtraBytes < 1) {
      throw ArgumentError('Search bounds must be positive');
    }
  }

  final StorageTransport _transport;
  final TvlArchive _archive;
  final Sodium _sodium;
  final Directory _privateCache;
  final Future<int> Function()? _availableBytes;
  final SecureKey? _resumeRowKey;
  final Directory _resumeLockDirectory;
  final int maxSearchPages;
  final int maxCandidatesPerPart;
  final int maxDeepScanDownloads;
  final int maxDeepScanExtraBytes;

  /// Download budget for probing candidates without a manifest hash match.
  static const defaultMaxDeepScanExtraBytes = 6 * 1024 * 1024 * 1024;

  // A valid metadata container can use one nonempty byte per record. Bound
  // the encrypted download even when a remote sender uses that layout.
  static const _manifestLimit =
      TvlHeader.length + 27 * TvlHeader.maxMetadataBytes;
  static const _chunkBytes = 128 * 1024;
  static final _manifestName = RegExp(r'^[0-9a-f]{32}\.tvlm$');

  static bool canResumeAfter(StorageTransportProblem problem) =>
      switch (problem) {
        StorageTransportProblem.unavailable ||
        StorageTransportProblem.rateLimited ||
        StorageTransportProblem.outcomeUnknown => true,
        _ => false,
      };

  Future<ProviderArchiveArtifacts> restore({
    required StorageDocumentRef manifestRef,
    required SecureKey masterKey,
    bool deepScan = false,
    void Function(int verified, int total)? onProgress,
    Directory? leasedExportStage,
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
    final resumeKey = _resumeRowKey;
    final digest = resumeKey == null
        ? null
        : _sodium.crypto.genericHash.createConsumer(outLen: 32);
    final TvlManifest manifest;
    final Uint8List? fingerprint;
    try {
      manifest = await _archive.readManifest(
        _downloadManifest(manifestRef, storedBytes).map((chunk) {
          digest?.add(chunk);
          return chunk;
        }),
        masterKey,
      );
    } finally {
      fingerprint = await digest?.close();
    }
    if (selected.name != '${manifest.objectId}.tvlm') throw _conflict;
    final scan = deepScan
        ? _DeepScan(
            _transport,
            manifestRef,
            manifest.parts.map((part) => part.storedBytes).toSet(),
            maxSearchPages,
            maxDeepScanDownloads,
            maxDeepScanExtraBytes,
          )
        : null;
    TvlManifest.checkName(manifest.name);
    final scratch = resumeKey == null
        ? null
        : await TelegramRestoreScratch.open(
            cache: _privateCache,
            lockDirectory: _resumeLockDirectory,
            sodium: _sodium,
            rowKey: resumeKey,
            ref: manifestRef,
            fingerprint: fingerprint!,
          );
    Directory? stage;
    var scratchClosed = false;
    try {
      final checkpoint = scratch?.checkpoint;
      final completed = checkpoint?.completedParts ?? 0;
      final prefixBytes = checkpoint?.plainBytes ?? 0;
      if (completed > manifest.parts.length || prefixBytes > manifest.size)
        throw _conflict;
      // The cache retains at most one TDLib fragment while plaintext grows.
      final largest = manifest.parts
          .skip(completed)
          .fold<int>(0, (maxPart, part) => max(maxPart, part.storedBytes));
      await _checkSpace(manifest.size - prefixBytes, largest);
      onProgress?.call(0, manifest.size);
      final RandomAccessFile output;
      if (scratch == null) {
        final initialDirectory =
            leasedExportStage ??
            (stage = await _privateCache.createTemp('tvl-stage-'));
        final file = File(
          '${initialDirectory.path}${Platform.pathSeparator}${manifest.name}',
        );
        await file.create(exclusive: true);
        output = await file.open(mode: FileMode.writeOnly);
      } else {
        output = await scratch.openOutput();
      }
      RandomAccessFile? reader;
      try {
        if (checkpoint != null) reader = await scratch!.openPrefix();
        var verified = prefixBytes;
        await _archive.restore(
          masterKey: masterKey,
          manifest: manifest,
          open: (part) =>
              _fragment(manifestRef.topic, manifest.objectId, part, scan),
          stage: (bytes) => output.writeFrom(bytes),
          resumeFrom: checkpoint,
          readPrefix: reader?.read,
          onCheckpoint: scratch == null
              ? null
              : (next) => scratch.save(output, next),
          onFragmentVerified: (part) {
            verified += part.plainBytes;
            onProgress?.call(verified, manifest.size);
          },
        );
        await output.flush();
      } finally {
        try {
          await reader?.close();
        } finally {
          await output.close();
        }
      }
      final resultDirectory =
          leasedExportStage ??
          (stage ??= await _privateCache.createTemp('tvl-stage-'));
      final file = File(
        '${resultDirectory.path}${Platform.pathSeparator}${manifest.name}',
      );
      if (scratch != null) {
        await scratch.publish(file.path);
        scratchClosed = true;
        await scratch.close(preserve: false);
      }
      return (directory: resultDirectory, files: [file], manifest: manifest);
    } catch (error) {
      final preserve =
          error is FileSystemException ||
          error is ProviderSpaceException ||
          error is TelegramRestorePaused ||
          error is StorageTransportException && canResumeAfter(error.problem);
      try {
        await stage?.delete(recursive: true);
      } on FileSystemException {
        // A locked or unavailable volume can also prevent stage cleanup.
      } finally {
        if (!scratchClosed) {
          try {
            await scratch?.close(preserve: preserve);
          } on FileSystemException {
            // Keep the original restore failure and release the scratch lock.
          }
        }
      }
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
    _DeepScan? scan,
  ) async* {
    final name = '${id}_${part.number.toString().padLeft(6, '0')}.tvlf';
    var sawCandidate = false;
    await for (final (candidate, discovery) in _candidates(
      topic,
      name,
      part,
      scan,
    )) {
      discovery?.reserveDownload(part.storedBytes);
      if (discovery == null) sawCandidate = true;
      final File file;
      try {
        file = await downloadStorageDocument(
          _transport,
          candidate.ref,
          maxBytes: part.storedBytes,
          includeNonstandardName: discovery != null || candidate.name != name,
        );
      } on StorageTransportException catch (error) {
        if (error.problem == StorageTransportProblem.notFound ||
            error.problem == StorageTransportProblem.invalidDocument) {
          discovery?.remember(candidate.ref, null);
          continue;
        }
        rethrow;
      }
      try {
        final input = await file.open();
        try {
          if (await input.length() != part.storedBytes) {
            discovery?.remember(candidate.ref, null);
            continue;
          }
          if (discovery != null) {
            String? headerName;
            try {
              final header = TvlHeader.decode(
                await input.read(TvlHeader.length),
              );
              headerName = header.fileName;
            } on TvlException {
              // The size also matches documents with no supported TVL header.
            }
            discovery.remember(candidate.ref, headerName);
            if (headerName != name) continue;
            sawCandidate = true;
            await input.setPosition(0);
          }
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
          discovery?.refundVerifiedDownload(part.storedBytes);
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

  Stream<(StorageDocument, _DeepScan?)> _candidates(
    StorageTopicRef topic,
    String name,
    TvlManifestPart part,
    _DeepScan? scan,
  ) async* {
    final tried = <int>{};
    await for (final document in _fastCandidates(topic, name, part, tried)) {
      yield (document, null);
    }
    if (scan == null) return;
    await for (final document in scan.candidates(part.storedBytes, name)) {
      if (!tried.contains(document.ref.messageId)) yield (document, scan);
    }
  }

  Stream<StorageDocument> _fastCandidates(
    StorageTopicRef topic,
    String name,
    TvlManifestPart part,
    Set<int> tried,
  ) async* {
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

/// Keeps one topic listing per restore and remembers headers from any
/// downloaded candidate, so an unrelated same-size file is probed only once.
final class _DeepScan {
  _DeepScan(
    this._transport,
    this._manifestRef,
    this._sizes,
    this._maxPages,
    this._maxDownloads,
    this._remainingBytes,
  );

  final StorageTransport _transport;
  final StorageDocumentRef _manifestRef;
  final Set<int> _sizes;
  final int _maxPages;
  final int _maxDownloads;
  final _documents = <int, List<StorageDocument>>{};
  final _seen = <int>{};
  final _headers = <int, String?>{};
  final _cursors = <int>{};
  int? _next;
  int _pages = 0;
  int _downloads = 0;
  int _remainingBytes;
  bool _finished = false;

  void reserveDownload(int bytes) {
    if (_downloads == _maxDownloads || bytes > _remainingBytes) {
      throw TelegramRestore._limit;
    }
    _downloads++;
    _remainingBytes -= bytes;
  }

  void refundVerifiedDownload(int bytes) => _remainingBytes += bytes;

  void remember(StorageDocumentRef ref, String? headerName) {
    _headers[ref.messageId] = headerName;
  }

  Stream<StorageDocument> candidates(int size, String name) async* {
    final documents = _documents.putIfAbsent(size, () => []);
    var offset = 0;
    while (true) {
      while (offset < documents.length) {
        final document = documents[offset++];
        final id = document.ref.messageId;
        if (!_headers.containsKey(id) || _headers[id] == name) yield document;
      }
      if (_finished) return;
      if (_pages == _maxPages) throw TelegramRestore._limit;
      final page = await _transport.listDocuments(
        _manifestRef.topic,
        cursor: _next,
        includeNonstandardNames: true,
      );
      _pages++;
      for (final document in page.items) {
        final ref = document.ref;
        if (ref.topic != _manifestRef.topic || ref.messageId <= 0) {
          throw TelegramRestore._conflict;
        }
        final documentSize = document.size;
        if (ref == _manifestRef ||
            documentSize == null ||
            !_sizes.contains(documentSize) ||
            !_seen.add(ref.messageId)) {
          continue;
        }
        _documents.putIfAbsent(documentSize, () => []).add(document);
      }
      final next = page.next;
      if (next != null && !_cursors.add(next)) throw TelegramRestore._limit;
      _next = next;
      _finished = next == null;
    }
  }
}
