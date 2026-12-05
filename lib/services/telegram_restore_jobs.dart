import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:path_provider/path_provider.dart';
import 'package:sodium/sodium.dart';
import 'package:sodium/sodium_sumo.dart' show SodiumSumo;
import 'package:tvl_core/tvl_core.dart';

import '../adapters/platform/native_telegram_storage.dart';

import '../adapters/sqlite/native_sqlite.dart';
import '../adapters/sqlite/remote_catalog.dart';
import 'local_archive_inputs.dart';
import 'local_catalog.dart';
import 'local_vault.dart';
import 'provider_archive.dart';
import 'remote_manifest_index.dart';
import 'storage_transport.dart';
import 'telegram_manifest_mutations.dart';
import 'telegram_archive_evidence.dart';
import 'telegram_direct_files.dart';
import 'telegram_restore.dart';
import 'telegram_restore_export_stage.dart';
import 'transfer_activity.dart';

enum _Operation {
  inspect,
  list,
  history,
  download,
  release,
  availableBytes,
  checkCacheWrite,
  replaceManifest,
  deleteManifest,
}

typedef _ManifestMutation = ({RemoteManifestRevision revision, String? name});
typedef _RestoreProgress = ({int verified, int total});
typedef TelegramCatalogRebuildStep = ({bool completed, int scannedPages});

typedef _Request = ({
  SendPort reply,
  _Operation operation,
  StorageDocumentRef? ref,
  StorageTopicRef? topic,
  int? cursor,
  String? name,
  String? stagedPath,
  bool nonstandard,
  int? maxBytes,
});

typedef _EvidenceRequest = ({
  StorageDocument manifest,
  List<StorageDocument> history,
  bool allowMissing,
});

typedef _WorkerInput = ({
  SendPort events,
  String cachePath,
  String rootPath,
  String? exportPath,
  Uint8List wrapper,
  String? password,
  TransferableTypedData? syncKey,
  bool syncCatalog,
  StorageDocumentRef? manifest,
  bool deepScan,
  _ManifestMutation? mutation,
  _EvidenceRequest? evidence,
  CachedRemoteManifest? recheck,
  bool? restartRebuild,
  StorageTopicRef topic,
  int? pageCursor,
  bool readCache,
  bool directHistory,
  bool reconcile,
  RemoteCatalogCursor? cacheCursor,
  bool checkSpace,
});

/// Signals that the requesting route no longer needs the result.
final class TelegramRestoreCancelled implements Exception {
  const TelegramRestoreCancelled();
}

/// Verified private files remain leased until export finishes or is discarded.
final class VerifiedTelegramRestore {
  const VerifiedTelegramRestore._(this._artifacts, this._stage);

  final ProviderArchiveArtifacts _artifacts;
  final TelegramRestoreExportStage _stage;

  Directory get directory => _artifacts.directory;
  List<File> get files => _artifacts.files;
  TvlManifest get manifest => _artifacts.manifest;

  Future<void> discard() => _stage.discard();
}

/// Decrypts and verifies a Telegram archive on a worker isolate. TDLib and
/// optional platform capacity queries remain on the requesting isolate.
final class TelegramRestoreJobs {
  const TelegramRestoreJobs(
    this._vault,
    this._storage, {
    Future<Directory> Function()? temporaryDirectory,
    Future<int> Function()? availableBytes,
    LocalCatalog? unlockedCatalog,
    bool Function()? shouldPause,
  }) : _catalog = unlockedCatalog,
       _shouldPause = shouldPause,
       _temporaryDirectory = temporaryDirectory ?? restoreScratchDirectory,
       _availableBytes = availableBytes;

  final LocalVault _vault;
  final StorageTransport _storage;
  final LocalCatalog? _catalog;
  final bool Function()? _shouldPause;
  final Future<Directory> Function() _temporaryDirectory;

  static Future<Directory> restoreScratchDirectory() =>
      Platform.isIOS || Platform.isWindows
      ? nativeRestoreScratchDirectory()
      : getTemporaryDirectory();
  final Future<int> Function()? _availableBytes;
  static bool _running = false;
  static bool _syncRunning = false;

  /// When [isCancelled] becomes true, stops requesting encrypted documents
  /// and discards any private output before returning. The callback runs on
  /// the requesting isolate, so it can safely check widget lifecycle state.
  ///
  /// After success, the caller owns the returned private staging directory.
  Future<VerifiedTelegramRestore> restore({
    required String? password,
    required StorageDocumentRef manifestRef,
    bool deepScan = false,
    bool forExport = true,
    bool Function()? isCancelled,
  }) => _run(
    password: password,
    topic: manifestRef.topic,
    manifestRef: manifestRef,
    deepScan: deepScan,
    forExport: forExport,
    isCancelled: isCancelled,
  );

  Future<StoragePage<RemoteManifestFile, int>> inspectPage({
    required String password,
    required StorageTopicRef topic,
    int? cursor,
    bool Function()? isCancelled,
  }) => _run(
    password: password,
    topic: topic,
    pageCursor: cursor,
    isCancelled: isCancelled,
  );

  Future<StoragePage<CachedRemoteManifest, RemoteCatalogCursor>> cachedPage({
    required String password,
    required StorageTopicRef topic,
    RemoteCatalogCursor? after,
    bool Function()? isCancelled,
  }) => _run(
    password: password,
    topic: topic,
    readCache: true,
    cacheCursor: after,
    isCancelled: isCancelled,
  );

  /// Checks one cached reference directly against its current Telegram message.
  Future<RemoteManifestFile> recheckCachedManifest({
    required String password,
    required CachedRemoteManifest cached,
    bool Function()? isCancelled,
  }) => _run(
    password: password,
    topic: cached.ref.topic,
    recheck: cached,
    isCancelled: isCancelled,
  );

  Future<void> syncTopic({
    required LocalCatalog catalog,
    required StorageTopicRef topic,
    required bool Function() isCancelled,
    bool reconcile = true,
  }) async {
    final key = await catalog.syncKey();
    // Pass the key directly to the worker. If there was a cancellation, zero
    // the transfer buffer here because no worker will receive it.
    try {
      await _run<bool>(
        syncKey: key,
        topic: topic,
        isCancelled: isCancelled,
        reconcile: reconcile,
      );
    } finally {
      try {
        final unused = key.materialize().asUint8List();
        unused.fillRange(0, unused.length, 0);
      } on StateError {
        // The worker took ownership.
      } on ArgumentError {
        // The worker took ownership.
      }
    }
  }

  /// Rebuilds a bounded batch without clearing previously authenticated data.
  Future<TelegramCatalogRebuildStep> rebuildCatalog({
    required String password,
    required StorageTopicRef topic,
    bool restart = false,
    bool Function()? isCancelled,
  }) => _run(
    password: password,
    topic: topic,
    restartRebuild: restart,
    isCancelled: isCancelled,
  );

  /// Renames the exact document represented by the selected authenticated row.
  /// Cancellation is accepted only before the owner isolate dispatches the edit.
  Future<RemoteManifestFile> renameManifest({
    required String password,
    required RemoteManifestRevision revision,
    required String name,
    bool Function()? isCancelled,
  }) => _run(
    password: password,
    topic: revision.document.ref.topic,
    mutation: (revision: revision, name: name),
    isCancelled: isCancelled,
  );

  /// Deletes the selected verified manifest after explicit confirmation.
  /// All referenced fragment messages are retained.
  Future<TelegramManifestDeletion> deleteManifest({
    required String password,
    required RemoteManifestRevision revision,
    required bool confirmed,
    bool Function()? isCancelled,
  }) async {
    if (!confirmed) {
      throw const StorageTransportException(StorageTransportProblem.forbidden);
    }
    return _run(
      password: password,
      topic: revision.document.ref.topic,
      mutation: (revision: revision, name: null),
      isCancelled: isCancelled,
    );
  }

  Future<TelegramArchiveEvidence> archiveEvidence({
    required String? password,
    required StorageDocument manifest,
    required List<StorageDocument> history,
    bool allowMissing = false,
  }) => _run(
    password: password,
    topic: manifest.ref.topic,
    evidence: (
      manifest: manifest,
      history: history,
      allowMissing: allowMissing,
    ),
  );

  Future<T> _run<T>({
    String? password,
    TransferableTypedData? syncKey,
    required StorageTopicRef topic,
    StorageDocumentRef? manifestRef,
    bool deepScan = false,
    bool reconcile = true,
    bool forExport = true,
    _ManifestMutation? mutation,
    _EvidenceRequest? evidence,
    CachedRemoteManifest? recheck,
    bool? restartRebuild,
    int? pageCursor,
    bool readCache = false,
    RemoteCatalogCursor? cacheCursor,
    bool Function()? isCancelled,
  }) async {
    final syncing = syncKey != null;
    if (syncing ? _syncRunning : _running) {
      throw const TvlException(TvlErrorCode.conflict, 'Restore active');
    }
    final callerCancelled = isCancelled;
    isCancelled = () =>
        callerCancelled?.call() == true ||
        _shouldPause?.call() == true ||
        _catalog?.isOpen == false;
    _checkCancellation(isCancelled);
    if (syncing) {
      _syncRunning = true;
    } else {
      _running = true;
    }
    final activity = TransferActivity.instance;
    final transfer = manifestRef == null
        ? null
        : activity.begin(TransferKind.telegramRestore);
    final events = ReceivePort();
    final leases = <StorageDocumentRef>{};
    var mutationDispatched = false;
    bool cancelled() => !mutationDispatched && isCancelled?.call() == true;
    Isolate? worker;
    TelegramRestoreExportStage? exportStage;
    TransferableTypedData? accessKey;
    try {
      final root = await _vault.directory();
      final cache = readCache || syncing ? root : await _temporaryDirectory();
      accessKey =
          syncKey ?? (password == null ? await _catalog!.syncKey() : null);
      final wrapper = accessKey != null
          ? Uint8List(0)
          : await _vault.readWrapper();
      _checkCancellation(isCancelled);
      if (manifestRef != null) {
        exportStage = await TelegramRestoreExportStage.create(cache);
        _checkCancellation(isCancelled);
      }
      final _WorkerInput input = (
        events: events.sendPort,
        cachePath: cache.path,
        rootPath: root.path,
        exportPath: exportStage?.directory.path,
        wrapper: wrapper,
        password: password,
        syncKey: accessKey,
        syncCatalog: syncing,
        manifest: manifestRef,
        deepScan: deepScan,
        mutation: mutation,
        evidence: evidence,
        recheck: recheck,
        restartRebuild: restartRebuild,
        topic: topic,
        pageCursor: pageCursor,
        readCache: readCache,
        directHistory:
            _storage is StorageDirectFiles && _storage is StorageTopicHistory,
        reconcile: reconcile,
        cacheCursor: cacheCursor,
        checkSpace: _availableBytes != null,
      );
      worker = await Isolate.spawn(
        _execute,
        input,
        onError: events.sendPort,
        onExit: events.sendPort,
      );
      await for (final event in events) {
        switch (event) {
          case final _Request request:
            if (transfer != null && request.operation == _Operation.download) {
              activity.report(transfer, TransferPhase.transferring);
            }
            await _respond(
              request,
              topic,
              leases,
              cancelled,
              mutation,
              () => mutationDispatched = true,
            );
          case final _RestoreProgress progress:
            if (transfer != null) {
              activity.report(
                transfer,
                TransferPhase.transferring,
                bytes: progress.verified,
                totalBytes: progress.total,
              );
            }
          case final ProviderArchiveArtifacts artifacts:
            _checkCancellation(isCancelled);
            final stage = exportStage;
            if (stage == null ||
                stage.directory.path != artifacts.directory.path)
              throw _workerFailure;
            if (transfer != null && forExport) {
              activity.readyForExport(
                artifacts.directory,
                transfer,
                artifacts.manifest.size,
              );
            } else if (transfer != null) {
              activity.report(
                transfer,
                TransferPhase.done,
                bytes: artifacts.manifest.size,
                totalBytes: artifacts.manifest.size,
              );
            }
            exportStage = null;
            return VerifiedTelegramRestore._(artifacts, stage) as T;
          case final StoragePage<RemoteManifestFile, int> page:
            _checkCancellation(isCancelled);
            return page as T;
          case final StoragePage<CachedRemoteManifest, RemoteCatalogCursor>
          page:
            _checkCancellation(isCancelled);
            return page as T;
          case final RemoteManifestFile file:
            _checkCancellation(cancelled);
            return file as T;
          case true when syncing:
            _checkCancellation(cancelled);
            return true as T;
          case final TelegramCatalogRebuildStep step:
            _checkCancellation(cancelled);
            return step as T;
          case final TelegramArchiveEvidence proof:
            return proof as T;
          case final TelegramManifestDeletion deletion:
            return deletion as T;
          case final Exception error:
            _checkCancellation(cancelled);
            throw error;
          default:
            throw _workerFailure;
        }
      }
      throw _workerFailure;
    } on TelegramRestoreCancelled {
      if (transfer != null) activity.report(transfer, TransferPhase.cancelled);
      rethrow;
    } catch (error) {
      if (transfer != null) {
        final phase = switch (error) {
          ProviderSpaceException() => TransferPhase.needsSpace,
          StorageTransportException(:final problem)
              when TelegramRestore.canResumeAfter(problem) =>
            TransferPhase.waiting,
          _ => TransferPhase.failed,
        };
        activity.report(transfer, phase);
      }
      rethrow;
    } finally {
      events.close();
      worker?.kill();
      if (!syncing && accessKey != null) {
        try {
          final unused = accessKey.materialize().asUint8List();
          unused.fillRange(0, unused.length, 0);
        } on Object {
          // The worker received and consumed the transfer.
        }
      }
      try {
        await exportStage?.discard();
        // A failed worker may still hold a native file lease. Only release
        // downloads that this job obtained successfully.
        for (final ref in leases) {
          try {
            await _storage.releaseDownloadedDocument(ref);
          } on Exception {
            // The adapter owns cleanup when the Telegram session closes.
          }
        }
      } finally {
        if (syncing) {
          _syncRunning = false;
        } else {
          _running = false;
        }
      }
    }
  }

  Future<void> _respond(
    _Request request,
    StorageTopicRef boundTopic,
    Set<StorageDocumentRef> leases,
    bool Function() isCancelled,
    _ManifestMutation? mutation,
    void Function() startMutation,
  ) async {
    try {
      if (request.operation != _Operation.release) {
        _checkCancellation(isCancelled);
      }
      final ref = request.ref;
      if ((ref != null && (ref.topic != boundTopic || ref.messageId <= 0)) ||
          (request.topic != null && request.topic != boundTopic)) {
        throw const StorageTransportException(
          StorageTransportProblem.outOfScope,
        );
      }
      final Object? result;
      switch (request.operation) {
        case _Operation.inspect:
          result = await _storage.inspectDocument(
            ref!,
            includeNonstandardName: request.nonstandard,
          );
        case _Operation.list:
          result = await _storage.listDocuments(
            request.topic!,
            cursor: request.cursor,
            fileName: request.name,
            includeNonstandardNames: request.nonstandard,
          );
        case _Operation.history:
          final storage = _storage;
          result =
              storage is StorageDirectFiles && storage is StorageTopicHistory
              ? await (storage as StorageTopicHistory).listTopicHistory(
                  boundTopic,
                  cursor: request.cursor,
                )
              : const StoragePage<StorageDocument, int>([], null);
        case _Operation.download:
          if (leases.isNotEmpty) {
            throw const TvlException(
              TvlErrorCode.conflict,
              'Restore cache already leased',
            );
          }
          final file = await downloadStorageDocument(
            _storage,
            ref!,
            maxBytes: request.maxBytes!,
            includeNonstandardName: request.nonstandard,
          );
          leases.add(ref);
          if (isCancelled()) {
            await _storage.releaseDownloadedDocument(ref);
            leases.remove(ref);
            throw const TelegramRestoreCancelled();
          }
          result = file.path;
        case _Operation.release:
          if (!leases.contains(ref)) {
            throw const StorageTransportException(
              StorageTransportProblem.outOfScope,
            );
          }
          await _storage.releaseDownloadedDocument(ref!);
          leases.remove(ref);
          result = null;
        case _Operation.availableBytes:
          result = await _availableBytes!.call();
        case _Operation.checkCacheWrite:
          result = null;
        case _Operation.replaceManifest:
          if (mutation?.name == null ||
              ref != mutation?.revision.document.ref) {
            throw const StorageTransportException(
              StorageTransportProblem.outOfScope,
            );
          }
          final staged = File(request.stagedPath!);
          startMutation();
          result = await _storage.replaceManifest(ref!, staged);
        case _Operation.deleteManifest:
          if (mutation == null ||
              mutation.name != null ||
              ref != mutation.revision.document.ref) {
            throw const StorageTransportException(
              StorageTransportProblem.outOfScope,
            );
          }
          startMutation();
          await _storage.deleteDocument(ref!, confirmed: true);
          result = null;
      }
      request.reply.send(result);
    } on StorageTransportException catch (error) {
      request.reply.send(error);
    } on TelegramRestoreCancelled catch (error) {
      request.reply.send(error);
    } on TvlException catch (error) {
      request.reply.send(error);
    } on Object {
      request.reply.send(_workerFailure);
    }
  }

  static Future<void> _execute(_WorkerInput input) async {
    try {
      final key = input.syncKey?.materialize().asUint8List();
      final SodiumSumo sodium;
      final SecureKey master;
      try {
        sodium = await LocalVault.openSodium();
        master = key == null
            ? TvlVaultCrypto(sodium).unwrap(input.wrapper, input.password!)
            : sodium.secureCopy(key);
      } finally {
        key?.fillRange(0, key.length, 0);
      }
      final wire = _RestoreWire(input.events);
      final Object result;
      try {
        if (input.readCache) {
          final catalog = await _openCatalog(input, sodium, master);
          try {
            result = catalog.readPage(after: input.cacheCursor);
          } finally {
            catalog.close();
          }
        } else {
          final codec = TvlCodec(
            sodium,
            LocalVault.sodiumLibrary(),
            compression: ZstdCodec(LocalVault.zstdLibrary()),
          );
          final archive = TvlArchive(sodium, codec);
          final available = input.checkSpace ? wire.availableBytes : null;
          final manifest = input.manifest;
          final mutation = input.mutation;
          final cached = input.recheck;
          final restartRebuild = input.restartRebuild;
          if (input.syncCatalog) {
            await _syncTopic(input, wire, sodium, archive, master);
            result = true;
          } else if (input.evidence case final evidence?) {
            result = await verifyArchiveDocuments(
              wire,
              TelegramManifestMutations(
                wire,
                codec,
                sodium,
                input.topic,
                Directory(input.cachePath),
                availableBytes: available,
              ),
              sodium,
              master,
              evidence.manifest,
              evidence.history,
              allowMissing: evidence.allowMissing,
              availableBytes: available,
            );
          } else if (mutation != null) {
            result = await _mutateManifest(
              input,
              mutation,
              wire,
              sodium,
              codec,
              archive,
              master,
              available,
            );
          } else if (restartRebuild != null) {
            result = await _rebuildCatalog(
              input,
              wire,
              sodium,
              archive,
              master,
              available,
              restart: restartRebuild,
            );
          } else if (cached != null) {
            final row =
                await RemoteManifestIndex(
                  wire,
                  archive,
                  sodium,
                  input.topic,
                  availableBytes: available,
                ).inspect(
                  StorageDocument(
                    ref: cached.ref,
                    name: '${cached.objectId}.tvlm',
                    size: null,
                    sentAt: cached.metadata.uploaded,
                  ),
                  masterKey: master,
                );
            if (row.status == RemoteManifestStatus.authenticated ||
                row.status == RemoteManifestStatus.missing) {
              final catalog = await _openCatalog(input, sodium, master);
              try {
                await wire.checkCacheWrite();
                if (row.status == RemoteManifestStatus.missing) {
                  catalog.recordVerifiedDeletion(
                    cached.ref,
                    expectedFingerprint: cached.fingerprint,
                  );
                } else {
                  catalog.putPage([row]);
                }
              } finally {
                catalog.close();
              }
            }
            result = row;
          } else if (manifest == null) {
            final page = await RemoteManifestIndex(
              wire,
              archive,
              sodium,
              input.topic,
              availableBytes: available,
            ).scanPage(masterKey: master, cursor: input.pageCursor);
            final catalog = await _openCatalog(input, sodium, master);
            try {
              catalog.putPage(page.items);
            } finally {
              catalog.close();
            }
            result = page;
          } else {
            final root = Directory(input.rootPath);
            final installation = await LocalCatalog.installationId(
              root,
              sodium.randombytes.buf(16),
            );
            final derived = sodium.crypto.genericHash(
              message: TvlKeyDomains.local(installation, TvlLocalKey.row),
              key: master,
              outLen: 32,
            );
            final SecureKey rowKey;
            try {
              rowKey = sodium.secureCopy(derived);
            } finally {
              derived.fillRange(0, derived.length, 0);
            }
            try {
              result =
                  await TelegramRestore(
                    wire,
                    archive,
                    sodium,
                    Directory(input.cachePath),
                    availableBytes: available,
                    resumeRowKey: rowKey,
                    resumeLockDirectory: root,
                  ).restore(
                    manifestRef: manifest,
                    masterKey: master,
                    deepScan: input.deepScan,
                    leasedExportStage: Directory(input.exportPath!),
                    onProgress: (verified, total) {
                      final _RestoreProgress progress = (
                        verified: verified,
                        total: total,
                      );
                      input.events.send(progress);
                    },
                  );
            } finally {
              rowKey.dispose();
            }
          }
        }
      } finally {
        master.dispose();
      }
      Isolate.exit(input.events, result);
    } on TvlException catch (error) {
      Isolate.exit(input.events, error);
    } on StorageTransportException catch (error) {
      Isolate.exit(input.events, error);
    } on ProviderSpaceException catch (error) {
      Isolate.exit(input.events, error);
    } on TelegramRestoreCancelled catch (error) {
      Isolate.exit(input.events, error);
    } on Object {
      Isolate.exit(input.events, _workerFailure);
    }
  }

  static Future<void> _syncTopic(
    _WorkerInput input,
    _RestoreWire wire,
    Sodium sodium,
    TvlArchive archive,
    SecureKey master,
  ) async {
    final catalog = await _openCatalog(input, sodium, master);
    try {
      final index = RemoteManifestIndex(wire, archive, sodium, input.topic);
      final marker = catalog.readSyncMarker();
      final manifestBoundary = input.reconcile ? null : marker?.manifest;
      var latestManifest = marker?.manifest ?? 0;
      final seen = <int>{};
      int? cursor;
      do {
        final page = await index.scanPage(
          masterKey: master,
          cursor: cursor,
          alreadyIndexed: (document) {
            final id = document.ref.messageId;
            if (id > latestManifest) latestManifest = id;
            if (manifestBoundary != null && id <= manifestBoundary) return true;
            if (manifestBoundary == null) seen.add(id);
            return catalog.alreadyIndexed(document);
          },
        );
        final next = page.next;
        if (cursor != null && next != null && next >= cursor) {
          throw const StorageTransportException(
            StorageTransportProblem.malformedResponse,
          );
        }
        if (page.items.isNotEmpty) {
          await wire.checkCacheWrite();
          catalog.putPage(page.items);
        }
        cursor = next;
      } while (cursor != null &&
          (manifestBoundary == null || cursor > manifestBoundary));

      // Search pagination is not proof of deletion. Ask for the exact
      // reference before recording a tombstone in the rebuildable cache.
      if (manifestBoundary == null) {
        RemoteCatalogCursor? after;
        do {
          final page = catalog.readPage(after: after);
          for (final row in page.items) {
            if (seen.contains(row.ref.messageId)) continue;
            try {
              await wire.inspectDocument(row.ref);
            } on StorageTransportException catch (error) {
              if (error.problem != StorageTransportProblem.notFound) rethrow;
              await wire.checkCacheWrite();
              catalog.recordVerifiedDeletion(
                row.ref,
                expectedFingerprint: row.fingerprint,
              );
            }
          }
          after = page.next;
        } while (after != null);
      }
      final latestDirect = input.directHistory
          ? await _syncDirectFiles(
              wire,
              catalog,
              afterMessage: input.reconcile ? null : marker?.direct,
            )
          : null;
      final nextMarker = (manifest: latestManifest, direct: latestDirect);
      if (nextMarker != marker) {
        await wire.checkCacheWrite();
        catalog.writeSyncMarker(nextMarker);
      }
    } finally {
      catalog.close();
    }
  }

  static Future<int> _syncDirectFiles(
    _RestoreWire wire,
    SqliteRemoteCatalog catalog, {
    required int? afterMessage,
  }) async {
    var latest = afterMessage ?? 0;
    final seen = <int>{};
    int? cursor;
    do {
      final page = await wire.history(catalog.topic, cursor);
      final next = page.next;
      if (cursor != null && next != null && next >= cursor) {
        throw const StorageTransportException(
          StorageTransportProblem.malformedResponse,
        );
      }
      final files = <CachedDirectFile>[];
      for (final document in page.items) {
        if (document.ref.topic != catalog.topic) {
          throw const StorageTransportException(
            StorageTransportProblem.outOfScope,
          );
        }
        final id = document.ref.messageId;
        if (id > latest) latest = id;
        if (afterMessage != null && id <= afterMessage) continue;
        if (TelegramDirectFiles.visible(document)) {
          if (afterMessage == null) seen.add(id);
          files.add((document: document, status: DirectFileStatus.unknown));
        }
      }
      await wire.checkCacheWrite();
      if (files.isNotEmpty) catalog.putDirectFiles(files);
      cursor = next;
    } while (cursor != null && (afterMessage == null || cursor > afterMessage));

    if (afterMessage != null) return latest;
    int? after;
    do {
      final page = catalog.readDirectFiles(after: after);
      final removed = <int>[];
      for (final row in page.items) {
        final ref = row.document.ref;
        if (seen.contains(ref.messageId)) continue;
        try {
          final current = await wire.inspectDocument(
            ref,
            includeNonstandardName: true,
          );
          if (current.ref != ref) {
            throw const StorageTransportException(
              StorageTransportProblem.outOfScope,
            );
          }
          // A message can be edited again. Only a confirmed disappearance
          // establishes a permanent message tombstone.
        } on StorageTransportException catch (error) {
          if (error.problem != StorageTransportProblem.notFound) rethrow;
          removed.add(ref.messageId);
        }
      }
      if (removed.isNotEmpty) {
        await wire.checkCacheWrite();
        catalog.putDirectFiles([], removed: removed);
      }
      after = page.next;
    } while (after != null);
    return latest;
  }

  static Future<TelegramCatalogRebuildStep> _rebuildCatalog(
    _WorkerInput input,
    _RestoreWire wire,
    Sodium sodium,
    TvlArchive archive,
    SecureKey master,
    Future<int> Function()? available, {
    required bool restart,
  }) async {
    const batchPages = 4;
    final catalog = await _openCatalog(input, sodium, master);
    try {
      final checkpoint = restart ? null : catalog.readRebuildCheckpoint();
      if (checkpoint?.completed == true)
        return (completed: true, scannedPages: 0);
      if (checkpoint == null) {
        await wire.checkCacheWrite();
        catalog.writeRebuildCheckpoint((cursor: null, completed: false));
      }
      final index = RemoteManifestIndex(
        wire,
        archive,
        sodium,
        input.topic,
        availableBytes: available,
      );
      var cursor = checkpoint?.cursor;
      if (cursor != null) {
        final recent = await index.scanPage(masterKey: master);
        await wire.checkCacheWrite();
        catalog.putPage(recent.items);
      }
      for (var count = 1; count <= batchPages; count++) {
        final page = await index.scanPage(masterKey: master, cursor: cursor);
        final next = page.next;
        if (cursor != null && next != null && next >= cursor) {
          throw const StorageTransportException(
            StorageTransportProblem.malformedResponse,
          );
        }
        await wire.checkCacheWrite();
        // If interrupted after putPage, replaying the page is safe.
        catalog.putPage(page.items);
        catalog.writeRebuildCheckpoint((cursor: next, completed: next == null));
        if (next == null) return (completed: true, scannedPages: count);
        cursor = next;
      }
      return (completed: false, scannedPages: batchPages);
    } finally {
      catalog.close();
    }
  }

  static Future<Object> _mutateManifest(
    _WorkerInput input,
    _ManifestMutation mutation,
    _RestoreWire wire,
    Sodium sodium,
    TvlCodec codec,
    TvlArchive archive,
    SecureKey master,
    Future<int> Function()? available,
  ) async {
    final service = TelegramManifestMutations(
      wire,
      codec,
      sodium,
      input.topic,
      Directory(input.cachePath),
      availableBytes: available,
    );
    final index = RemoteManifestIndex(wire, archive, sodium, input.topic);
    final selected = mutation.revision;
    const changed = TvlException(
      TvlErrorCode.conflict,
      'Manifest revision changed',
    );
    final TelegramManifestRevision current;
    try {
      current = await service.inspect(selected.document.ref, masterKey: master);
    } on StorageTransportException catch (error) {
      if (error.problem == StorageTransportProblem.notFound ||
          error.problem == StorageTransportProblem.invalidDocument)
        throw changed;
      rethrow;
    } on TvlException catch (error) {
      if (error.code != TvlErrorCode.ioFailure) throw changed;
      rethrow;
    }
    if (current.document.name != selected.document.name ||
        current.fingerprint != selected.envelopeFingerprint) {
      throw changed;
    }
    final catalog = await _openCatalog(input, sodium, master);
    try {
      final name = mutation.name;
      if (name == null) {
        // Refresh evidence first so the confirmed deletion can tombstone this
        // revision even when an overlapping scan cached a different revision.
        catalog.putPage([
          await index.fromAuthenticatedManifest(
            current.document,
            current.manifest,
            current.fingerprint,
          ),
        ]);
        final deletion = await service.deleteManifest(
          current,
          confirmed: true,
          masterKey: master,
        );
        catalog.recordVerifiedDeletion(
          selected.document.ref,
          expectedFingerprint: selected.fingerprint,
        );
        return deletion;
      }
      final renamed = await service.rename(
        current,
        name: name,
        masterKey: master,
      );
      final file = await index.fromAuthenticatedManifest(
        renamed.document,
        renamed.manifest,
        renamed.fingerprint,
      );
      catalog.putPage([file]);
      return file;
    } finally {
      catalog.close();
    }
  }

  static Future<SqliteRemoteCatalog> _openCatalog(
    _WorkerInput input,
    Sodium sodium,
    SecureKey master,
  ) async {
    final root = Directory(input.rootPath);
    final installationId = await LocalCatalog.installationId(
      root,
      sodium.randombytes.buf(16),
    );
    final digest = sodium.crypto.genericHash(
      message: TvlKeyDomains.vault(),
      key: master,
      outLen: 32,
    );
    final workspace = LocalArchiveInputs.hex(
      Uint8List.sublistView(digest, 0, 16),
    );
    configureNativeSqlite();
    return SqliteRemoteCatalog.open(
      path: '${root.path}${Platform.pathSeparator}remote-catalog.sqlite3',
      sodium: sodium,
      masterKey: master,
      installationId: installationId,
      workspace: workspace,
      topic: input.topic,
    );
  }

  static void _checkCancellation(bool Function()? cancelled) {
    if (cancelled?.call() == true) throw const TelegramRestoreCancelled();
  }

  static const _workerFailure = TvlException(
    TvlErrorCode.ioFailure,
    'Restore worker unavailable',
  );
}

final class _RestoreWire implements StorageTransport, BoundedStorageDownloads {
  const _RestoreWire(this._events);

  final SendPort _events;

  Future<T> _call<T>(
    _Operation operation, {
    StorageDocumentRef? ref,
    StorageTopicRef? topic,
    int? cursor,
    String? name,
    String? stagedPath,
    bool nonstandard = false,
    int? maxBytes,
  }) async {
    final messages = ReceivePort();
    try {
      final _Request request = (
        reply: messages.sendPort,
        operation: operation,
        ref: ref,
        topic: topic,
        cursor: cursor,
        name: name,
        stagedPath: stagedPath,
        nonstandard: nonstandard,
        maxBytes: maxBytes,
      );
      _events.send(request);
      final response = await messages.first;
      if (response is Exception) throw response;
      return response as T;
    } finally {
      messages.close();
    }
  }

  Future<int> availableBytes() => _call(_Operation.availableBytes);

  Future<StoragePage<StorageDocument, int>> history(
    StorageTopicRef topic,
    int? cursor,
  ) => _call(_Operation.history, topic: topic, cursor: cursor);

  Future<void> checkCacheWrite() => _call<void>(_Operation.checkCacheWrite);

  @override
  Future<StorageDocument> inspectDocument(
    StorageDocumentRef ref, {
    bool includeNonstandardName = false,
  }) =>
      _call(_Operation.inspect, ref: ref, nonstandard: includeNonstandardName);

  @override
  Future<StoragePage<StorageDocument, int>> listDocuments(
    StorageTopicRef topic, {
    int? cursor,
    String? fileName,
    bool includeNonstandardNames = false,
  }) => _call(
    _Operation.list,
    topic: topic,
    cursor: cursor,
    name: fileName,
    nonstandard: includeNonstandardNames,
  );

  @override
  Future<File> downloadDocument(
    StorageDocumentRef ref, {
    bool includeNonstandardName = false,
  }) => downloadDocumentBounded(
    ref,
    maxBytes: TvlHeader.maxFragmentBytes,
    includeNonstandardName: includeNonstandardName,
  );

  @override
  Future<File> downloadDocumentBounded(
    StorageDocumentRef ref, {
    required int maxBytes,
    bool includeNonstandardName = false,
  }) async => File(
    await _call<String>(
      _Operation.download,
      ref: ref,
      nonstandard: includeNonstandardName,
      maxBytes: maxBytes,
    ),
  );

  @override
  Future<void> releaseDownloadedDocument(StorageDocumentRef ref) =>
      _call<void>(_Operation.release, ref: ref);

  @override
  Future<StorageDocument> replaceManifest(
    StorageDocumentRef ref,
    File staged,
  ) async {
    try {
      return await _call(
        _Operation.replaceManifest,
        ref: ref,
        stagedPath: staged.path,
      );
    } on TelegramRestoreCancelled catch (error) {
      throw TelegramManifestEditNotDispatched(error);
    }
  }

  @override
  Future<void> deleteDocument(
    StorageDocumentRef ref, {
    required bool confirmed,
  }) async {
    if (!confirmed) {
      throw const StorageTransportException(StorageTransportProblem.forbidden);
    }
    await _call<void>(_Operation.deleteManifest, ref: ref);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
