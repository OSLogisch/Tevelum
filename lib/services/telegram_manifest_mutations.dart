import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:sodium/sodium.dart';
import 'package:tvl_core/tvl_core.dart';

import 'local_archive_inputs.dart';
import 'provider_archive.dart';
import 'storage_transport.dart';

/// One authenticated message and the digest of its exact TVL envelope.
/// Obtain this from [TelegramManifestMutations.inspect] when selecting the
/// revision. The catalog's semantic fingerprint has different guarantees.
final class TelegramManifestRevision {
  const TelegramManifestRevision._(
    this.document,
    this.manifest,
    this.fingerprint,
  );

  final StorageDocument document;
  final TvlManifest manifest;
  final String fingerprint;
}

typedef TelegramManifestDeletion = ({
  int retainedFragments,
  int deletedFragments,
});

/// The transport owner stopped the edit before sending it to Telegram.
final class TelegramManifestEditNotDispatched implements Exception {
  const TelegramManifestEditNotDispatched(this.cause);

  final Exception cause;
}

typedef _Opened = ({
  TelegramManifestRevision revision,
  Uint8List plaintext,
  TvlHeader header,
});

/// Edits authenticated manifests in one bound topic. Run TVL and local I/O
/// on a worker with a proxy to the transport if required.
final class TelegramManifestMutations {
  TelegramManifestMutations(
    this._transport,
    this._codec,
    this._sodium,
    this.topic,
    this._privateScratch, {
    Future<int> Function()? availableBytes,
  }) : _availableBytes = availableBytes;

  final StorageTransport _transport;
  final TvlCodec _codec;
  final Sodium _sodium;
  final StorageTopicRef topic;
  final Directory _privateScratch;
  final Future<int> Function()? _availableBytes;
  bool _mutating = false;

  static final _manifestName = RegExp(r'^[0-9a-f]{32}\.tvlm$');
  static const _maxStoredBytes =
      TvlHeader.length + 27 * TvlHeader.maxMetadataBytes;
  static const _invalidDocument = StorageTransportException(
    StorageTransportProblem.invalidDocument,
  );
  static const _changed = TvlException(
    TvlErrorCode.conflict,
    'Manifest revision changed',
  );
  static const _unknown = StorageTransportException(
    StorageTransportProblem.outcomeUnknown,
  );

  Future<TelegramManifestRevision> inspect(
    StorageDocumentRef ref, {
    required SecureKey masterKey,
  }) async {
    final opened = await _open(ref, masterKey);
    _clear(opened.plaintext);
    return opened.revision;
  }

  /// Re-encrypts the same manifest with only its top-level name changed.
  /// Telegram provides no atomic compare-and-edit. Recheck before dispatch
  /// and verify the exact staged envelope after the transport confirms.
  Future<TelegramManifestRevision> rename(
    TelegramManifestRevision revision, {
    required String name,
    required SecureKey masterKey,
  }) => _mutate(() async {
    _checkScope(revision.document.ref);
    TvlManifest.checkName(name);
    await _checkSiblings(revision.document);
    final current = await _reopen(
      revision.document,
      revision.fingerprint,
      masterKey,
    );
    final Uint8List plaintext;
    try {
      if (name == current.revision.manifest.name) return current.revision;
      plaintext = _renamePlaintext(current.plaintext, name);
    } finally {
      _clear(current.plaintext);
    }

    Directory? staging;
    var retainStaging = false;
    try {
      final recordCount =
          (plaintext.length + TvlRecords.maxPlaintextBytes - 1) ~/
          TvlRecords.maxPlaintextBytes;
      await _checkSpace(TvlHeader.length + plaintext.length + 26 * recordCount);
      if (await FileSystemEntity.type(
            _privateScratch.path,
            followLinks: false,
          ) !=
          FileSystemEntityType.directory) {
        throw const TvlException(
          TvlErrorCode.ioFailure,
          'Invalid manifest staging directory',
        );
      }
      staging = await _privateScratch.createTemp('manifest-edit-');
      final file = File(
        '${staging.path}${Platform.pathSeparator}${revision.document.name}',
      );
      final (size, fingerprint) = await _stage(
        file,
        plaintext,
        current.header,
        masterKey,
      );

      // Stage first so the last check is as close to the edit as possible.
      await _checkSiblings(revision.document);
      final beforeEdit = await _reopen(
        revision.document,
        revision.fingerprint,
        masterKey,
      );
      _clear(beforeEdit.plaintext);
      retainStaging = true;
      final StorageDocument replaced;
      try {
        replaced = await _transport.replaceManifest(
          revision.document.ref,
          file,
        );
      } on TelegramManifestEditNotDispatched catch (error) {
        retainStaging = false;
        throw error.cause;
      }
      if (replaced.ref != revision.document.ref ||
          replaced.name != revision.document.name ||
          replaced.size != size) {
        throw _unknown;
      }
      retainStaging = false;

      final afterEdit = await _reopen(replaced, fingerprint, masterKey);
      _clear(afterEdit.plaintext);
      await _checkSiblings(replaced);
      return afterEdit.revision;
    } finally {
      _clear(plaintext);
      // After an ambiguous dispatch TDLib may still be reading this file.
      if (staging != null && !retainStaging)
        await staging.delete(recursive: true);
    }
  });

  /// Deletes only the selected manifest message, once explicitly confirmed
  /// and re-authenticated. Fragment references do not establish ownership.
  /// All fragments and all other manifest messages are therefore retained.
  Future<TelegramManifestDeletion> deleteManifest(
    TelegramManifestRevision revision, {
    required bool confirmed,
    required SecureKey masterKey,
  }) => _mutate(() async {
    if (!confirmed)
      throw const StorageTransportException(StorageTransportProblem.forbidden);
    final current = await _reopen(
      revision.document,
      revision.fingerprint,
      masterKey,
    );
    _clear(current.plaintext);
    await _deleteAndVerify(current.revision.document.ref);
    return (
      retainedFragments: current.revision.manifest.parts.length,
      deletedFragments: 0,
    );
  });

  /// Deletes the authenticated fragment messages before the manifest so a
  /// partial deletion can be retried against the same authenticated revision.
  Future<TelegramManifestDeletion> deleteArchive(
    TelegramManifestRevision revision, {
    required bool confirmed,
    required SecureKey masterKey,
  }) => _mutate(() async {
    if (!confirmed) {
      throw const StorageTransportException(StorageTransportProblem.forbidden);
    }
    final current = await _reopen(
      revision.document,
      revision.fingerprint,
      masterKey,
    );
    _clear(current.plaintext);
    final manifest = current.revision.manifest;
    final parts = <StorageDocumentRef, TvlManifestPart>{};
    for (final part in manifest.parts) {
      final id = int.tryParse(part.messageId ?? '');
      if (id == null || id <= 0) throw _changed;
      final ref = (topic: topic, messageId: id);
      if (ref == revision.document.ref || parts.containsKey(ref))
        throw _changed;
      parts[ref] = part;
    }
    await _checkSiblings(revision.document, unfiltered: true);
    final transport = _transport;
    final preflight = transport is StorageDeletionPreflight
        ? transport as StorageDeletionPreflight
        : null;
    await preflight?.checkDeletionAllowed(revision.document.ref);
    for (final entry in parts.entries) {
      if (await _verifyArchivePart(manifest.objectId, entry.key, entry.value)) {
        await preflight?.checkDeletionAllowed(entry.key);
      }
    }
    final rechecked = await _reopen(
      revision.document,
      revision.fingerprint,
      masterKey,
    );
    _clear(rechecked.plaintext);
    await _checkSiblings(revision.document, unfiltered: true);
    var removed = 0;
    for (final entry in parts.entries) {
      if (!await _verifyArchivePart(
        manifest.objectId,
        entry.key,
        entry.value,
      )) {
        continue;
      }
      await _deleteAndVerify(entry.key);
      removed++;
    }
    final finalManifest = await _reopen(
      revision.document,
      revision.fingerprint,
      masterKey,
    );
    _clear(finalManifest.plaintext);
    await _checkSiblings(revision.document, unfiltered: true);
    await _deleteAndVerify(revision.document.ref);
    return (retainedFragments: 0, deletedFragments: removed);
  });

  Future<bool> _verifyArchivePart(
    String objectId,
    StorageDocumentRef ref,
    TvlManifestPart part,
  ) async {
    final StorageDocument document;
    try {
      document = await _transport.inspectDocument(
        ref,
        includeNonstandardName: true,
      );
    } on StorageTransportException catch (error) {
      if (error.problem == StorageTransportProblem.notFound) return false;
      rethrow;
    }
    final expectedName =
        '${objectId}_${part.number.toString().padLeft(6, '0')}.tvlf';
    if (document.ref != ref ||
        document.name != expectedName ||
        document.size != part.storedBytes)
      throw _changed;
    final file = await downloadStorageDocument(
      _transport,
      ref,
      maxBytes: part.storedBytes,
    );
    try {
      if (await file.length() != part.storedBytes) throw _changed;
      final input = await file.open();
      try {
        final header = TvlHeader.decode(await input.read(TvlHeader.length));
        if (header.fileName != expectedName) throw _changed;
      } finally {
        await input.close();
      }
      final hash = _sodium.crypto.genericHash.createConsumer(outLen: 32);
      Uint8List digest;
      try {
        await for (final bytes in _readExact(file, part.storedBytes)) {
          hash.add(bytes);
        }
      } finally {
        digest = await hash.close();
      }
      if (LocalArchiveInputs.hex(digest) != part.hash) throw _changed;
      return true;
    } finally {
      await _transport.releaseDownloadedDocument(ref);
    }
  }

  Future<void> _deleteAndVerify(StorageDocumentRef ref) async {
    await _transport.deleteDocument(ref, confirmed: true);
    try {
      await _transport.inspectDocument(ref, includeNonstandardName: true);
    } on StorageTransportException catch (error) {
      if (error.problem == StorageTransportProblem.notFound) return;
      throw _unknown;
    }
    throw _unknown;
  }

  Future<T> _mutate<T>(Future<T> Function() action) async {
    if (_mutating) throw _changed;
    _mutating = true;
    try {
      return await action();
    } finally {
      _mutating = false;
    }
  }

  Future<void> _checkSiblings(
    StorageDocument selected, {
    bool unfiltered = false,
  }) async {
    int? cursor;
    final seen = <int>{};
    var sawSelected = false;
    do {
      final page = await _transport.listDocuments(
        topic,
        cursor: cursor,
        fileName: unfiltered ? null : selected.name,
      );
      if (page.items.length > 50) {
        throw const StorageTransportException(
          StorageTransportProblem.malformedResponse,
        );
      }
      for (final document in page.items) {
        _checkScope(document.ref);
        if (document.ref == selected.ref && document.name == selected.name) {
          sawSelected = true;
        }
        if (document.name == selected.name && document.ref != selected.ref)
          throw _changed;
      }
      cursor = page.next;
      if (cursor != null && (cursor <= 0 || !seen.add(cursor))) {
        throw const StorageTransportException(
          StorageTransportProblem.malformedResponse,
        );
      }
    } while (cursor != null);
    if (unfiltered && !sawSelected) throw _changed;
  }

  Future<_Opened> _reopen(
    StorageDocument document,
    String fingerprint,
    SecureKey masterKey,
  ) async {
    final _Opened opened;
    try {
      opened = await _open(document.ref, masterKey);
    } on StorageTransportException catch (error) {
      if (error.problem == StorageTransportProblem.notFound ||
          error.problem == StorageTransportProblem.invalidDocument)
        throw _changed;
      rethrow;
    } on TvlException catch (error) {
      if (error.code != TvlErrorCode.ioFailure) throw _changed;
      rethrow;
    }
    if (opened.revision.document.name != document.name ||
        opened.revision.fingerprint != fingerprint) {
      _clear(opened.plaintext);
      throw _changed;
    }
    return opened;
  }

  Future<_Opened> _open(StorageDocumentRef ref, SecureKey masterKey) async {
    _checkScope(ref);
    final document = await _transport.inspectDocument(ref);
    if (document.ref != ref)
      throw const StorageTransportException(StorageTransportProblem.outOfScope);
    final size = document.size;
    if (_manifestName.stringMatch(document.name) != document.name ||
        size == null ||
        size < TvlHeader.length + 27 ||
        size > _maxStoredBytes) {
      throw _invalidDocument;
    }
    await _checkSpace(size);

    final file = await downloadStorageDocument(_transport, ref, maxBytes: size);
    final output = BytesBuilder();
    Uint8List? plaintext;
    try {
      final digest = _sodium.crypto.genericHash.createConsumer(outLen: 32);
      TvlHeader? header;
      Uint8List? hash;
      try {
        await for (final chunk in _codec.decode(
          _readExact(file, size).map((chunk) {
            digest.add(chunk);
            return chunk;
          }),
          masterKey: masterKey,
          expectedKind: TvlKind.manifest,
          onAuthenticatedHeader: (value) => header = value,
        )) {
          output.add(chunk);
        }
      } finally {
        hash = await digest.close();
      }
      plaintext = output.takeBytes();
      final manifest = TvlManifest.decode(plaintext, header!);
      if ('${manifest.objectId}.tvlm' != document.name) throw _invalidDocument;
      return (
        revision: TelegramManifestRevision._(
          document,
          manifest,
          LocalArchiveInputs.hex(hash),
        ),
        plaintext: plaintext,
        header: header!,
      );
    } catch (_) {
      _clear(plaintext ?? output.takeBytes());
      rethrow;
    } finally {
      try {
        await _transport.releaseDownloadedDocument(ref);
      } catch (_) {
        if (plaintext != null) _clear(plaintext);
        rethrow;
      }
    }
  }

  Future<(int, String)> _stage(
    File file,
    Uint8List plaintext,
    TvlHeader header,
    SecureKey masterKey,
  ) async {
    await file.create(exclusive: true);
    final output = await file.open(mode: FileMode.writeOnly);
    final digest = _sodium.crypto.genericHash.createConsumer(outLen: 32);
    var size = 0;
    Uint8List? hash;
    try {
      await for (final chunk in _codec.encode(
        Stream.value(plaintext),
        masterKey: masterKey,
        kind: TvlKind.manifest,
        objectId: header.objectId,
      )) {
        await output.writeFrom(chunk);
        size += chunk.length;
        digest.add(chunk);
      }
      await output.flush();
    } finally {
      try {
        await output.close();
      } finally {
        hash = await digest.close();
      }
    }
    return (size, LocalArchiveInputs.hex(hash));
  }

  void _checkScope(StorageDocumentRef ref) {
    if (ref.topic != topic || ref.messageId <= 0) {
      throw const StorageTransportException(StorageTransportProblem.outOfScope);
    }
  }

  Future<void> _checkSpace(int bytes) async {
    final available = await _availableBytes?.call();
    if (available != null && bytes > available)
      throw const ProviderSpaceException();
  }

  static Stream<Uint8List> _readExact(File file, int size) async* {
    final input = await file.open();
    try {
      if (await input.length() != size) throw _invalidDocument;
      var remaining = size;
      while (remaining > 0) {
        final chunk = await input.read(min(remaining, 128 * 1024));
        if (chunk.isEmpty) throw _invalidDocument;
        remaining -= chunk.length;
        yield chunk;
      }
      if ((await input.read(1)).isNotEmpty) throw _invalidDocument;
    } finally {
      await input.close();
    }
  }

  static void _clear(Uint8List bytes) => bytes.fillRange(0, bytes.length, 0);
}

/// The source has already passed TVL's strict JSON parser. Locate the one
/// top-level name value without normalizing any extension values or tokens.
Uint8List _renamePlaintext(Uint8List source, String name) {
  const maxEncodedKeyLength = 2 + 6 * 4; // Quotes and four Unicode escapes.
  var depth = 0;
  for (var i = 0; i < source.length; i++) {
    switch (source[i]) {
      case 0x7b || 0x5b: // { [
        depth++;
      case 0x7d || 0x5d: // } ]
        depth--;
      case 0x22: // "
        final end = _endOfString(source, i);
        if (depth == 1 && end - i <= maxEncodedKeyLength) {
          final next = _skipWhitespace(source, end);
          if (next < source.length &&
              source[next] == 0x3a &&
              jsonDecode(utf8.decode(Uint8List.sublistView(source, i, end))) ==
                  'name') {
            final start = _skipWhitespace(source, next + 1);
            final valueEnd = _endOfString(source, start);
            final newValue = utf8.encode(jsonEncode(name));
            if (source.length - (valueEnd - start) + newValue.length >
                TvlHeader.maxMetadataBytes) {
              throw const TvlException(
                TvlErrorCode.limitExceeded,
                'Manifest too large',
              );
            }
            final result = Uint8List(
              source.length - (valueEnd - start) + newValue.length,
            );
            result.setRange(0, start, source);
            result.setRange(start, start + newValue.length, newValue);
            result.setRange(
              start + newValue.length,
              result.length,
              source,
              valueEnd,
            );
            return result;
          }
        }
        i = end - 1;
    }
  }
  throw const TvlException(
    TvlErrorCode.invalidFormat,
    'Manifest name field is missing',
  );
}

int _endOfString(Uint8List source, int start) {
  for (var i = start + 1; i < source.length; i++) {
    if (source[i] == 0x22) return i + 1;
    if (source[i] == 0x5c) i++;
  }
  throw const TvlException(
    TvlErrorCode.invalidFormat,
    'Unterminated manifest string',
  );
}

int _skipWhitespace(Uint8List source, int index) {
  while (index < source.length) {
    if (source[index] case 0x20 || 0x09 || 0x0a || 0x0d) {
      index++;
    } else {
      break;
    }
  }
  return index;
}
