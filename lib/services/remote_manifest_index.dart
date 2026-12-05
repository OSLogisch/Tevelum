import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:sodium/sodium.dart';
import 'package:tvl_core/tvl_core.dart';

import 'local_archive_inputs.dart';
import 'provider_archive.dart';
import 'storage_transport.dart';

enum RemoteManifestStatus { authenticated, conflict, missing, unverified }

enum RemoteManifestFailure { malformed, authentication, unknown }

/// Authenticated metadata from one revision. Fragment presence and content
/// are still unchecked. Persist this metadata only in an encrypted catalog.
final class RemoteManifestRevision {
  const RemoteManifestRevision._(
    this.document,
    this.manifest,
    this.fingerprint,
    this.envelopeFingerprint,
  );

  final StorageDocument document;
  final RemoteManifestMetadata manifest;
  final String fingerprint;

  /// Exact authenticated bytes selected online for a later change.
  final String envelopeFingerprint;
}

typedef RemoteManifestMetadata = ({
  String name,
  int size,
  String? mime,
  DateTime uploaded,
  DateTime? modified,
  int partCount,
});

/// One logical file in a fixed topic. ID-shaped filenames on missing or
/// unverified rows are hints only. Valid revisions come from TVL authentication.
final class RemoteManifestFile {
  const RemoteManifestFile._(
    this.objectId,
    this.latestCandidate,
    this.revisions,
    this._sawUnverified, [
    this.failure,
  ]);

  final String objectId;
  final StorageDocument latestCandidate;
  final List<RemoteManifestRevision> revisions;
  final bool _sawUnverified;
  final RemoteManifestFailure? failure;

  StorageTopicRef get topic => latestCandidate.ref.topic;

  RemoteManifestStatus get status {
    if (revisions.length > 1) return RemoteManifestStatus.conflict;
    if (revisions.isNotEmpty) return RemoteManifestStatus.authenticated;
    return _sawUnverified
        ? RemoteManifestStatus.unverified
        : RemoteManifestStatus.missing;
  }

  /// Combine independently scanned pages before writing the logical row.
  /// Distinct authenticated revisions remain available for explicit choice.
  /// A subsequent refresh of a deleted message must replace old evidence
  /// for that reference, rather than merging a stale page indefinitely.
  RemoteManifestFile merge(RemoteManifestFile other) {
    if (topic != other.topic || objectId != other.objectId) {
      throw ArgumentError('Different logical files');
    }
    final combined = <String, RemoteManifestRevision>{};
    for (final revision in [...revisions, ...other.revisions]) {
      final previous = combined[revision.fingerprint];
      if (previous == null ||
          revision.document.ref.messageId > previous.document.ref.messageId) {
        combined[revision.fingerprint] = revision;
      }
    }
    final ordered = combined.values.toList()
      ..sort(
        (a, b) => b.document.ref.messageId.compareTo(a.document.ref.messageId),
      );
    return RemoteManifestFile._(
      objectId,
      latestCandidate.ref.messageId >= other.latestCandidate.ref.messageId
          ? latestCandidate
          : other.latestCandidate,
      List.unmodifiable(ordered),
      _sawUnverified || other._sawUnverified,
      latestCandidate.ref.messageId >= other.latestCandidate.ref.messageId
          ? failure
          : other.failure,
    );
  }
}

/// Scans one Telegram topic in pages from the transport's 50-message API.
/// Calls are sequential so the catalog borrows at most one TDLib cache file.
/// Run TVL work on a worker and keep the transport on its owning isolate.
final class RemoteManifestIndex {
  const RemoteManifestIndex(
    this._transport,
    this._archive,
    this._sodium,
    this.topic, {
    Future<int> Function()? availableBytes,
  }) : _availableBytes = availableBytes;

  final StorageTransport _transport;
  final TvlArchive _archive;
  final Sodium _sodium;
  final StorageTopicRef topic;
  final Future<int> Function()? _availableBytes;

  static final _manifestName = RegExp(r'^[0-9a-f]{32}\.tvlm$');
  static const _maxStoredBytes =
      TvlHeader.length + 27 * TvlHeader.maxMetadataBytes;

  Future<StoragePage<RemoteManifestFile, int>> scanPage({
    required SecureKey masterKey,
    int? cursor,
    bool Function(StorageDocument)? alreadyIndexed,
  }) async {
    if (cursor != null && cursor <= 0)
      throw ArgumentError.value(cursor, 'cursor');
    final page = await _transport.listDocuments(topic, cursor: cursor);
    if (page.items.length > 50 ||
        (page.next != null && (page.next! <= 0 || page.next == cursor))) {
      throw const StorageTransportException(
        StorageTransportProblem.malformedResponse,
      );
    }
    for (final document in page.items) {
      _checkScope(document.ref);
    }
    final rows = <String, RemoteManifestFile>{};
    final deltaRows = <RemoteManifestFile>[];
    for (final document in page.items) {
      if (_manifestName.stringMatch(document.name) != document.name) continue;
      if (alreadyIndexed?.call(document) == true) continue;
      final candidate = await _read(document, masterKey);
      if (alreadyIndexed != null) {
        if (document.revision != null && candidate.revisions.isNotEmpty) {
          final current = await _transport.inspectDocument(document.ref);
          if (current.ref != document.ref ||
              current.name != document.name ||
              current.revision != document.revision) {
            throw _changed;
          }
        }
        deltaRows.add(candidate);
        continue;
      }
      final previous = rows[candidate.objectId];
      rows[candidate.objectId] = previous?.merge(candidate) ?? candidate;
    }
    return StoragePage(
      List.unmodifiable(alreadyIndexed == null ? rows.values : deltaRows),
      page.next,
    );
  }

  /// Recheck a stored manifest reference before showing or using its metadata.
  /// A missing reference returns a row whose status is [RemoteManifestStatus.missing].
  Future<RemoteManifestFile> inspect(
    StorageDocument candidate, {
    required SecureKey masterKey,
  }) async {
    _checkScope(candidate.ref);
    if (_manifestName.stringMatch(candidate.name) != candidate.name) {
      throw ArgumentError('Expected a canonical manifest candidate');
    }
    final id = candidate.name.substring(0, 32);
    try {
      final current = await _transport.inspectDocument(candidate.ref);
      _checkScope(current.ref);
      if (current.ref != candidate.ref || current.name != candidate.name) {
        return RemoteManifestFile._(id, candidate, const [], true);
      }
      return await _read(current, masterKey);
    } on StorageTransportException catch (error) {
      if (error.problem == StorageTransportProblem.notFound) {
        return RemoteManifestFile._(id, candidate, const [], false);
      }
      if (error.problem == StorageTransportProblem.invalidDocument) {
        return RemoteManifestFile._(id, candidate, const [], true);
      }
      rethrow;
    }
  }

  Future<RemoteManifestFile> _read(
    StorageDocument candidate,
    SecureKey masterKey,
  ) async {
    final id = candidate.name.substring(0, 32);
    final size = candidate.size;
    if (size == null ||
        size < TvlHeader.length + 27 ||
        size > _maxStoredBytes) {
      return RemoteManifestFile._(
        id,
        candidate,
        const [],
        true,
        size == null
            ? RemoteManifestFailure.unknown
            : RemoteManifestFailure.malformed,
      );
    }
    final available = await _availableBytes?.call();
    if (available != null && size > available) {
      throw const ProviderSpaceException();
    }

    final File file;
    try {
      file = await downloadStorageDocument(
        _transport,
        candidate.ref,
        maxBytes: size,
      );
    } on StorageTransportException catch (error) {
      if (error.problem == StorageTransportProblem.notFound ||
          error.problem == StorageTransportProblem.invalidDocument) {
        return RemoteManifestFile._(id, candidate, const [], true);
      }
      rethrow;
    }

    try {
      final TvlManifest manifest;
      final String envelopeFingerprint;
      final digest = _sodium.crypto.genericHash.createConsumer(outLen: 32);
      try {
        manifest = await _archive.readManifest(
          _readExact(file, size).map((chunk) {
            digest.add(chunk);
            return chunk;
          }),
          masterKey,
        );
      } finally {
        envelopeFingerprint = LocalArchiveInputs.hex(await digest.close());
      }
      if (manifest.objectId != id) {
        return RemoteManifestFile._(id, candidate, const [], true);
      }
      return await fromAuthenticatedManifest(
        candidate,
        manifest,
        envelopeFingerprint,
      );
    } on TvlException catch (error) {
      if (error.code == TvlErrorCode.ioFailure) rethrow;
      return RemoteManifestFile._(
        id,
        candidate,
        const [],
        true,
        switch (error.code) {
          TvlErrorCode.invalidFormat => RemoteManifestFailure.malformed,
          TvlErrorCode.authenticationFailed =>
            RemoteManifestFailure.authentication,
          _ => RemoteManifestFailure.unknown,
        },
      );
    } finally {
      await _transport.releaseDownloadedDocument(candidate.ref);
    }
  }

  /// Projects an already authenticated manifest into an index row.
  /// This preserves the catalog's semantic fingerprint across entry points.
  Future<RemoteManifestFile> fromAuthenticatedManifest(
    StorageDocument document,
    TvlManifest manifest,
    String envelopeFingerprint,
  ) async {
    _checkScope(document.ref);
    if (document.name != '${manifest.objectId}.tvlm') throw _changed;
    final metadata = (
      name: manifest.name,
      size: manifest.size,
      mime: manifest.mime,
      uploaded: manifest.uploaded,
      modified: manifest.modified,
      partCount: manifest.parts.length,
    );
    final revision = RemoteManifestRevision._(
      document,
      metadata,
      await fingerprint(_sodium, manifest),
      envelopeFingerprint,
    );
    return RemoteManifestFile._(
      manifest.objectId,
      document,
      List.unmodifiable([revision]),
      false,
    );
  }

  void _checkScope(StorageDocumentRef ref) {
    if (ref.topic != topic || ref.messageId <= 0) {
      throw const StorageTransportException(StorageTransportProblem.outOfScope);
    }
  }

  static Future<String> fingerprint(Sodium sodium, TvlManifest manifest) async {
    final digest = sodium.crypto.genericHash.createConsumer(outLen: 32);
    try {
      digest.add(
        utf8.encode(
          jsonEncode([
            manifest.objectId,
            manifest.name,
            manifest.size,
            manifest.mime,
            manifest.created?.toIso8601String(),
            manifest.modified?.toIso8601String(),
            manifest.uploaded.toIso8601String(),
            manifest.compression.name,
            manifest.contentHash,
          ]),
        ),
      );
      for (final part in manifest.parts) {
        // Message IDs only hint at location. Part identities and hashes
        // establish equivalent copies when new messages hold the same data.
        digest.add(
          utf8.encode(
            jsonEncode([
              part.number,
              part.plainBytes,
              part.storedBytes,
              part.hash,
            ]),
          ),
        );
      }
    } catch (_) {
      await digest.close();
      rethrow;
    }
    return LocalArchiveInputs.hex(await digest.close());
  }

  static Stream<Uint8List> _readExact(File file, int size) async* {
    final input = await file.open();
    try {
      if (await input.length() != size) throw _changed;
      var remaining = size;
      while (remaining > 0) {
        final chunk = await input.read(min<int>(remaining, 128 * 1024));
        if (chunk.isEmpty) throw _changed;
        remaining -= chunk.length;
        yield chunk;
      }
      if ((await input.read(1)).isNotEmpty) throw _changed;
    } finally {
      await input.close();
    }
  }

  static const _changed = TvlException(
    TvlErrorCode.conflict,
    'Manifest download changed',
  );
}
