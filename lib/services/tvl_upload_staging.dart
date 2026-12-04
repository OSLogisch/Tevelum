import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/services.dart'
    show MissingPluginException, PlatformException;
import 'package:sodium/sodium.dart';
import 'package:tvl_core/tvl_core.dart';

import '../adapters/platform/document_sources.dart';
import 'local_archive_inputs.dart';
import 'remote_transfer_journal.dart';
import 'storage_transport.dart';
import 'upload_coordinator.dart';

/// TVL staging for a worker with exclusive ownership of one private scratch
/// root. The supplied vault key is borrowed. Call [close] in the worker's
/// finally block. A selected [DocumentSource] is borrowed from the caller,
/// which owns its provider lease and must close it separately. Provider leases
/// are process-local. Resume with a new staging instance and an explicitly
/// reselected document after process exit.
final class TvlUploadStaging implements UploadStaging {
  TvlUploadStaging(
    this._sodium,
    this._codec,
    this._masterKey,
    Directory scratch, {
    DocumentSource? documentSource,
  }) : _scratch = scratch.absolute,
       _documentSource = documentSource;

  final Sodium _sodium;
  final TvlCodec _codec;
  final SecureKey _masterKey;
  final Directory _scratch;
  final DocumentSource? _documentSource;

  static const archiveSourcePrefix = 'document:archive:';

  static const _documentPrefix = 'document:';

  static bool isDocumentReference(String reference) =>
      reference.startsWith(_documentPrefix);

  GenericHashConsumer? _content;
  LocalArchiveInput? _reader;
  String? _recentDocumentPlan;
  String? _verifiedId;
  int _nextOrdinal = 1;
  bool _compress = false;

  Future<UploadPlan> createPlan({
    String? sourcePath,
    String? archiveId,
    required StorageTopicRef target,
    required int effectiveFragmentBytes,
    TvlCompressionMode compressionMode = TvlCompressionMode.auto,
    bool remoteJournal = false,
  }) => _io(() async {
    final source = sourcePath == null
        ? _selectedDocument()
        : _FileUploadSource(File(sourcePath).absolute);
    TvlManifest.checkName(source.name);
    final initial = await source.metadata();
    final capacity = TvlArchive.fragmentCapacity(effectiveFragmentBytes);
    final count = initial.size == 0 ? 1 : (initial.size - 1) ~/ capacity + 1;
    if (count > TvlHeader.maxFragments) throw _limit;
    final fingerprint = await _fingerprint(source, initial);
    final fileId =
        archiveId ?? LocalArchiveInputs.hex(_sodium.randombytes.buf(16));
    if (sourcePath == null) _recentDocumentPlan = fileId;
    return UploadPlan(
      fileId: fileId,
      sourceRef: source.reference,
      sourceFingerprint: fingerprint,
      target: target,
      fragmentCount: count,
      sourceBytes: initial.size,
      modifiedEpochMs: initial.modified,
      fragmentBytes: effectiveFragmentBytes,
      compressionMode: compressionMode,
      remoteJournal: remoteJournal,
    );
  });

  String sourceName(UploadPlan plan) => _resolve(plan.sourceRef).name;

  String legacySourceName(UploadPlan plan) {
    final ref = plan.sourceRef;
    if (ref.startsWith(archiveSourcePrefix))
      return ref.substring(archiveSourcePrefix.length);
    if (ref.startsWith(_documentPrefix))
      return ref.substring(_documentPrefix.length);
    return sourceName(plan);
  }

  Future<String> _fingerprint(
    _UploadSource source,
    _UploadMetadata initial,
  ) async {
    final input = await source.open();
    final digest = _hash();
    late String fingerprint;
    try {
      await for (final bytes in _read(input, initial.size)) {
        digest.add(bytes);
      }
      if ((await input.read(1)).isNotEmpty ||
          await source.metadata() != initial) {
        throw _changed;
      }
    } finally {
      try {
        fingerprint = LocalArchiveInputs.hex(await digest.close());
      } finally {
        await input.close();
      }
    }
    return fingerprint;
  }

  @override
  Future<bool> verifySource(
    UploadPlan plan,
    Iterable<UploadPart> confirmedFragments,
  ) async {
    await close();
    final whole = _hash();
    LocalArchiveInput? input;
    var keep = false;
    try {
      final source = _resolve(plan.sourceRef);
      final metadata = await _checkSource(source, plan);
      // A newly selected provider file may have the same display name and
      // size as the original. On reselect, require its whole-file fingerprint
      // before staging any additional fragment.
      if (isDocumentReference(plan.sourceRef) &&
          _recentDocumentPlan != plan.fileId &&
          await _fingerprint(source, metadata) != plan.sourceFingerprint) {
        return false;
      }
      input = await source.open();
      _compress = switch (plan.compressionMode) {
        TvlCompressionMode.off => false,
        TvlCompressionMode.on => true,
        TvlCompressionMode.auto => TvlArchive(
          _sodium,
          _codec,
        ).shouldCompressAutomatically(await _probe(input, metadata.size)),
      };
      if (plan.compressionMode == TvlCompressionMode.auto &&
          metadata.size > 0) {
        await input.rewind();
      }
      var ordinal = 1;
      for (final part in confirmedFragments) {
        final expected = _plainBytes(plan, ordinal);
        if (part.ordinal != ordinal ||
            part.artifact.plaintextBytes != expected ||
            part.confirmedMessageId == null) {
          throw _changed;
        }
        final digest = _hash();
        late String actual;
        try {
          await for (final bytes in _read(input, expected)) {
            whole.add(bytes);
            digest.add(bytes);
          }
        } finally {
          actual = LocalArchiveInputs.hex(await digest.close());
        }
        if (actual != part.artifact.plaintextHash) throw _changed;
        ordinal++;
      }
      await _checkSource(source, plan);
      _nextOrdinal = ordinal;
      _verifiedId = plan.fileId;
      _content = whole;
      _reader = input;
      keep = true;
      return true;
    } on FileSystemException {
      return false;
    } on TvlException catch (error) {
      if (error.code == TvlErrorCode.conflict) return false;
      rethrow;
    } finally {
      if (!keep) {
        try {
          await whole.close();
        } finally {
          await input?.close();
        }
      }
    }
  }

  static Future<Uint8List> _probe(LocalArchiveInput input, int size) async {
    final probe = BytesBuilder();
    await for (final bytes in _read(input, min(size, 64 * 1024))) {
      probe.add(bytes);
    }
    return probe.takeBytes();
  }

  @override
  Future<UploadArtifact> stage(
    UploadPlan plan,
    int ordinal,
    Iterable<UploadPart> confirmedFragments,
  ) => _io(() async {
    if (_verifiedId != plan.fileId || ordinal != _nextOrdinal) {
      throw StateError('Verify the upload source before staging');
    }
    final source = _resolve(plan.sourceRef);
    final input = _reader!;
    await _checkSource(source, plan);
    final file = await _findOrCreateStage(plan, ordinal);
    final UploadArtifact artifact;
    if (ordinal == plan.manifestOrdinal) {
      if ((await input.read(1)).isNotEmpty) throw _changed;
      final digest = LocalArchiveInputs.hex(await _finishContent());
      if (digest != plan.sourceFingerprint) throw _changed;
      artifact = await _stageManifest(file, plan, confirmedFragments);
    } else {
      final size = _plainBytes(plan, ordinal);
      final plaintext =
          _read(input, size, expectEof: ordinal == plan.fragmentCount).map((
            bytes,
          ) {
            _content!.add(bytes);
            return bytes;
          });
      if (await _type(file.path) == FileSystemEntityType.file) {
        final digest = _hash();
        late String expected;
        try {
          await for (final bytes in plaintext) {
            digest.add(bytes);
          }
        } finally {
          expected = LocalArchiveInputs.hex(await digest.close());
        }
        artifact = await _inspect(file, plan, ordinal, size);
        if (artifact.plaintextHash != expected ||
            artifact.plaintextBytes != size) {
          throw _changed;
        }
      } else {
        artifact = await _encode(file, plan, ordinal, plaintext, size);
      }
      await _checkSource(source, plan);
    }
    _nextOrdinal++;
    return artifact;
  });

  @override
  Future<void> release(UploadPlan plan, UploadPart part) => _io(() async {
    if (part.artifact.path == remoteArtifactPath) return;
    final root = await _stageRoot(plan, create: false);
    final file = File(part.artifact.path);
    final attempt = file.parent;
    if (part.confirmedMessageId == null ||
        attempt.parent.path != root.path ||
        !_isAttempt(attempt) ||
        file.path != _join(attempt.path, plan.containerName(part.ordinal))) {
      throw _unsafe;
    }
    final attemptType = await _type(attempt.path);
    if (attemptType == FileSystemEntityType.notFound) return;
    if (attemptType != FileSystemEntityType.directory) throw _unsafe;
    await _removeFile(file);
    if (await attempt.list(followLinks: false).isEmpty) {
      try {
        await attempt.delete();
      } on FileSystemException {
        if (await _type(attempt.path) != FileSystemEntityType.notFound) rethrow;
      }
    }
  });

  Future<void> close() async {
    _verifiedId = null;
    final reader = _reader;
    _reader = null;
    try {
      if (_content != null) await _finishContent();
    } finally {
      await reader?.close();
    }
  }

  Future<UploadArtifact> _stageManifest(
    File file,
    UploadPlan plan,
    Iterable<UploadPart> parts,
  ) async {
    var number = 0;
    var compression = <TvlCompression>{};
    for (final part in parts) {
      if (part.ordinal != ++number ||
          part.artifact.plaintextBytes != _plainBytes(plan, number) ||
          part.confirmedMessageId == null) {
        throw _changed;
      }
      compression.add(part.artifact.compression);
    }
    if (number != plan.fragmentCount) throw _changed;
    final mode = compression.length == 1
        ? compression.single
        : TvlCompression.mixed;
    if (await _type(file.path) != FileSystemEntityType.file) {
      return _encode(
        file,
        plan,
        plan.manifestOrdinal,
        _manifestBytes(plan, parts, mode, DateTime.now()),
        TvlHeader.maxMetadataBytes,
      );
    }

    // A verified artifact can exist if the process stopped immediately before
    // writing its send intent. Authenticate it and compare its metadata with
    // the durable fragment ledger before reusing its ciphertext.
    final bytes = BytesBuilder(copy: false);
    final artifact = await _inspect(
      file,
      plan,
      plan.manifestOrdinal,
      TvlHeader.maxMetadataBytes,
      onPlaintext: bytes.add,
    );
    final manifest = TvlManifest.decode(
      bytes.takeBytes(),
      TvlHeader(
        kind: TvlKind.manifest,
        objectId: _idBytes(plan.fileId),
        fragmentNumber: 0,
        streamHeader: Uint8List(24),
      ),
    );
    final digest = _hash();
    late String expected;
    try {
      await for (final chunk in _manifestBytes(
        plan,
        parts,
        mode,
        manifest.uploaded,
      )) {
        digest.add(chunk);
      }
    } finally {
      expected = LocalArchiveInputs.hex(await digest.close());
    }
    if (artifact.plaintextHash != expected) throw _changed;
    return artifact;
  }

  Stream<Uint8List> _manifestBytes(
    UploadPlan plan,
    Iterable<UploadPart> parts,
    TvlCompression mode,
    DateTime uploaded,
  ) async* {
    final source = _documentSource;
    final archive = source is ArchiveUploadSource ? source : null;
    final created = archive?.created;
    final modified = archive?.modified;
    final header = jsonEncode({
      'version': 1,
      'id': plan.fileId,
      'name': _resolve(plan.sourceRef).name,
      'size': '${plan.sourceBytes}',
      'mime': archive?.mime,
      'created': created == null ? null : _time(created.millisecondsSinceEpoch),
      'modified': modified != null
          ? _time(modified.millisecondsSinceEpoch)
          : isDocumentReference(plan.sourceRef)
          ? null
          : _time(plan.modifiedEpochMs),
      'uploaded': _time(uploaded.millisecondsSinceEpoch),
      'compression': mode.name,
      'count': plan.fragmentCount,
      'contentHash': plan.sourceFingerprint,
    });
    yield utf8.encode('${header.substring(0, header.length - 1)},"parts":[');
    var first = true;
    for (final part in parts) {
      final item = jsonEncode({
        'n': part.ordinal,
        'plain': '${part.artifact.plaintextBytes}',
        'stored': '${part.artifact.storedBytes}',
        'hash': part.artifact.containerHash,
        'messageId': '${part.confirmedMessageId}',
      });
      yield utf8.encode(first ? item : ',$item');
      first = false;
    }
    yield utf8.encode(']}');
  }

  Future<UploadArtifact> _encode(
    File file,
    UploadPlan plan,
    int ordinal,
    Stream<Uint8List> plaintext,
    int plainLimit,
  ) async {
    final partial = File('${file.path}.partial');
    await partial.create(exclusive: true);
    final plainHash = _hash();
    final cipherHash = _hash();
    var plain = 0;
    var stored = 0;
    final codecs = <TvlRecordCodec>{};
    final kind = _kind(plan, ordinal);
    final limit = _storedLimit(plan, kind);
    var keep = false;
    late String rawDigest, cipherDigest;
    try {
      final output = await partial.open(mode: FileMode.writeOnly);
      try {
        final encoded = _codec.encode(
          plaintext.map((bytes) {
            plain += bytes.length;
            plainHash.add(bytes);
            return bytes;
          }),
          masterKey: _masterKey,
          kind: kind,
          objectId: _idBytes(plan.fileId),
          fragmentNumber: kind == TvlKind.fragment ? ordinal : 0,
          plaintextLimit: plainLimit,
          shouldCompress: (_) => _compress,
          onRecord: codecs.add,
        );
        await for (final bytes in encoded) {
          if (bytes.length > limit - stored) throw _limit;
          stored += bytes.length;
          cipherHash.add(bytes);
          await output.writeFrom(bytes);
        }
        await output.flush();
      } finally {
        await output.close();
      }
      if (await _type(file.path) != FileSystemEntityType.notFound)
        throw _unsafe;
      await partial.rename(file.path);
      keep = true;
    } finally {
      try {
        rawDigest = LocalArchiveInputs.hex(await plainHash.close());
        cipherDigest = LocalArchiveInputs.hex(await cipherHash.close());
      } finally {
        if (!keep) await _removeFile(partial);
      }
    }
    return (
      path: file.path,
      storedBytes: stored,
      containerHash: cipherDigest,
      plaintextBytes: plain,
      plaintextHash: rawDigest,
      compression: _compression(codecs),
    );
  }

  Future<UploadArtifact> _inspect(
    File file,
    UploadPlan plan,
    int ordinal,
    int plainLimit, {
    void Function(Uint8List)? onPlaintext,
  }) async {
    final plainHash = _hash();
    final cipherHash = _hash();
    var plain = 0;
    var stored = 0;
    final codecs = <TvlRecordCodec>{};
    final kind = _kind(plan, ordinal);
    final fragmentNo = kind == TvlKind.fragment ? ordinal : 0;
    final limit = _storedLimit(plan, kind);
    late String rawDigest, cipherDigest;
    try {
      final stream = file.openRead().map((bytes) {
        if (bytes.length > limit - stored) throw _limit;
        stored += bytes.length;
        cipherHash.add(bytes is Uint8List ? bytes : Uint8List.fromList(bytes));
        return bytes;
      });
      final plaintext = _codec.decode(
        stream,
        masterKey: _masterKey,
        expectedKind: kind,
        plaintextLimit: plainLimit,
        onRecord: codecs.add,
        onAuthenticatedHeader: (header) {
          if (header.fragmentNumber != fragmentNo ||
              LocalArchiveInputs.hex(header.objectId) != plan.fileId) {
            throw _unsafe;
          }
        },
      );
      await for (final bytes in plaintext) {
        plain += bytes.length;
        plainHash.add(bytes);
        onPlaintext?.call(bytes);
      }
    } finally {
      rawDigest = LocalArchiveInputs.hex(await plainHash.close());
      cipherDigest = LocalArchiveInputs.hex(await cipherHash.close());
    }
    return (
      path: file.path,
      storedBytes: stored,
      containerHash: cipherDigest,
      plaintextBytes: plain,
      plaintextHash: rawDigest,
      compression: _compression(codecs),
    );
  }

  Future<Directory> _stageRoot(UploadPlan plan, {required bool create}) async {
    if (plan.fileId.length != 32 || !_idPattern.hasMatch(plan.fileId)) {
      throw _unsafe;
    }
    if (await _type(_scratch.path) != FileSystemEntityType.directory) {
      throw _unsafe;
    }
    final directory = Directory(_join(_scratch.path, plan.fileId));
    final state = await _type(directory.path);
    if (state == FileSystemEntityType.notFound && create) {
      await directory.create();
    } else if (state != FileSystemEntityType.directory &&
        state != FileSystemEntityType.notFound) {
      throw _unsafe;
    }
    return directory;
  }

  Future<File> _findOrCreateStage(UploadPlan plan, int ordinal) async {
    final root = await _stageRoot(plan, create: true);
    final name = plan.containerName(ordinal);
    await for (final entry in root.list(followLinks: false)) {
      if (entry is! Directory || !_isAttempt(entry)) continue;
      final candidate = File(_join(entry.path, name));
      if (await _type(candidate.path) == FileSystemEntityType.file) {
        return candidate;
      }
    }
    // A producer owns its attempt directory. Another producer can read
    // completed ciphertext but cannot replace it while the journal arbitrates.
    final attempt = await root.createTemp('attempt-');
    return File(_join(attempt.path, name));
  }

  static bool _isAttempt(Directory directory) =>
      _attemptPattern.hasMatch(_name(directory.path));

  static Future<void> _removeFile(File file) async {
    final type = await _type(file.path);
    if (type == FileSystemEntityType.notFound) return;
    if (type != FileSystemEntityType.file) throw _unsafe;
    await file.delete();
  }

  Future<Uint8List> _finishContent() {
    final content = _content!;
    _content = null;
    return content.close();
  }

  GenericHashConsumer _hash() =>
      _sodium.crypto.genericHash.createConsumer(outLen: 32);

  static TvlCompression _compression(Set<TvlRecordCodec> codecs) =>
      codecs.length > 1
      ? TvlCompression.mixed
      : codecs.single == TvlRecordCodec.zstd
      ? TvlCompression.zstd
      : TvlCompression.raw;

  static int _plainBytes(UploadPlan plan, int ordinal) {
    final capacity = TvlArchive.fragmentCapacity(plan.fragmentBytes);
    return min(capacity, plan.sourceBytes - (ordinal - 1) * capacity);
  }

  static TvlKind _kind(UploadPlan plan, int ordinal) =>
      ordinal == plan.manifestOrdinal ? TvlKind.manifest : TvlKind.fragment;

  static int _storedLimit(UploadPlan plan, TvlKind kind) =>
      kind == TvlKind.fragment
      ? plan.fragmentBytes
      : TvlHeader.maxMetadataBytes + TvlHeader.length + 26 * 64;

  _UploadSource _resolve(String reference) {
    if (!isDocumentReference(reference)) {
      return _FileUploadSource(File(reference));
    }
    final document = _selectedDocument();
    if (document.reference != reference) throw _changed;
    return document;
  }

  _DocumentUploadSource _selectedDocument() {
    final document = _documentSource;
    if (document == null) throw _changed;
    return _DocumentUploadSource(document);
  }

  static Future<_UploadMetadata> _checkSource(
    _UploadSource source,
    UploadPlan plan,
  ) async {
    final actual = await source.metadata();
    if (actual.size != plan.sourceBytes ||
        actual.modified != plan.modifiedEpochMs) {
      throw _changed;
    }
    return actual;
  }

  static Stream<Uint8List> _read(
    LocalArchiveInput source,
    int size, {
    bool expectEof = false,
  }) async* {
    var remaining = size;
    while (remaining > 0) {
      final limit = min(remaining, TvlRecords.maxPlaintextBytes);
      final bytes = await source.read(limit);
      if (bytes.isEmpty || bytes.length > limit) throw _changed;
      remaining -= bytes.length;
      yield bytes;
    }
    if (expectEof && (await source.read(1)).isNotEmpty) throw _changed;
  }

  static Future<FileSystemEntityType> _type(String path) =>
      FileSystemEntity.type(path, followLinks: false);

  static String _join(String dir, String name) =>
      dir.endsWith(Platform.pathSeparator)
      ? '$dir$name'
      : '$dir${Platform.pathSeparator}$name';

  static String _name(String path) => path.split(Platform.pathSeparator).last;

  static String _time(int epochMs) => DateTime.fromMillisecondsSinceEpoch(
    epochMs,
    isUtc: true,
  ).toIso8601String();

  static Uint8List _idBytes(String value) => Uint8List.fromList([
    for (var index = 0; index < value.length; index += 2)
      int.parse(value.substring(index, index + 2), radix: 16),
  ]);

  static Future<T> _io<T>(Future<T> Function() run) async {
    try {
      return await run();
    } on FileSystemException {
      throw const TvlException(TvlErrorCode.ioFailure, 'Upload staging failed');
    }
  }

  static final _attemptPattern = RegExp(r'^attempt-[a-zA-Z0-9_-]+$');
  static final _idPattern = RegExp(r'^[0-9a-f]{32}$');
  static const _unsafe = TvlException(
    TvlErrorCode.conflict,
    'Unsafe upload stage',
  );
  static const _changed = TvlException(
    TvlErrorCode.conflict,
    'Upload source changed',
  );
  static const _limit = TvlException(
    TvlErrorCode.limitExceeded,
    'Upload limit exceeded',
  );
}

typedef _UploadMetadata = ({int size, int modified});

abstract interface class _UploadSource {
  String get name;
  String get reference;
  Future<_UploadMetadata> metadata();
  Future<LocalArchiveInput> open();
}

final class _FileUploadSource implements _UploadSource {
  const _FileUploadSource(this._file);

  final File _file;

  @override
  String get name => TvlUploadStaging._name(reference);

  @override
  String get reference => _file.path;

  @override
  Future<_UploadMetadata> metadata() async {
    if (await TvlUploadStaging._type(reference) != FileSystemEntityType.file) {
      throw TvlUploadStaging._changed;
    }
    final stat = await _file.stat();
    if (stat.type != FileSystemEntityType.file) throw TvlUploadStaging._changed;
    return (size: stat.size, modified: stat.modified.millisecondsSinceEpoch);
  }

  @override
  Future<LocalArchiveInput> open() async =>
      _FileUploadReader(await _file.open());
}

final class _FileUploadReader implements LocalArchiveInput {
  const _FileUploadReader(this._file);

  final RandomAccessFile _file;

  @override
  Future<Uint8List> read(int count) => _file.read(count);

  @override
  Future<void> rewind() async => _file.setPosition(0);

  @override
  Future<void> close() async => _file.close();
}

final class _DocumentUploadSource implements _UploadSource, LocalArchiveInput {
  const _DocumentUploadSource(this._lease);

  final DocumentSource _lease;

  @override
  String get name => _lease.name;

  @override
  String get reference => _lease is ArchiveUploadSource
      ? '${TvlUploadStaging.archiveSourcePrefix}$name'
      : '${TvlUploadStaging._documentPrefix}$name';

  @override
  Future<_UploadMetadata> metadata() async {
    if (_lease.size < 0) throw TvlUploadStaging._changed;
    return (size: _lease.size, modified: 0);
  }

  @override
  Future<LocalArchiveInput> open() async {
    await rewind();
    return this;
  }

  @override
  Future<Uint8List> read(int count) => _borrow(() => _lease.read(count));

  @override
  Future<void> rewind() => _borrow(_lease.rewind);

  @override
  Future<void> close() async {
    // The selecting caller owns the lease and releases it after this worker.
  }

  static Future<T> _borrow<T>(Future<T> Function() operation) async {
    try {
      return await operation();
    } on PlatformException {
      throw TvlUploadStaging._changed;
    } on MissingPluginException {
      throw TvlUploadStaging._changed;
    } on TvlException catch (error) {
      if (error.code == TvlErrorCode.ioFailure) throw TvlUploadStaging._changed;
      rethrow;
    }
  }
}
