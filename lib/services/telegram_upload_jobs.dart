import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:flutter/services.dart';
import 'package:sodium/sodium.dart';
import 'package:tvl_core/tvl_core.dart';

import '../adapters/platform/document_sources.dart';
import '../adapters/sqlite/native_sqlite.dart';
import '../adapters/sqlite/upload_journal.dart';
import '../adapters/telegram/tdlib_transfer_journal_store.dart';
import '../adapters/telegram/tdlib_upload_wire.dart';
import 'encrypted_local_payload.dart';
import 'local_archive_inputs.dart';
import 'local_catalog.dart';
import 'local_vault.dart';
import 'remote_transfer_journal.dart';
import 'storage_transport.dart';
import 'telegram_archive_evidence.dart';
import 'telegram_direct_files.dart';
import 'transfer_activity.dart';
import 'tvl_upload_staging.dart';
import 'upload_coordinator.dart';

enum _Signal { noPending, checkPause, transferJournal }

typedef _WireRequest = (SendPort, bool, UploadPlan, UploadPart);
typedef _Move = ({
  List<StorageDocument> source,
  List<StorageDocument> destination,
});
typedef _RawCopy = (StorageDocument?, StorageDocumentRef);
typedef _Progress = ({int confirmed, int total});

typedef _WorkerInput = ({
  SendPort events,
  String root,
  String? password,
  Uint8List? wrapper,
  TransferableTypedData? unlockedKey,
  EncryptedLocalPayload? staged,
  String? stagedName,
  StorageTopicRef topic,
  String? fileId,
  String? source,
  DocumentSource? document,
  RootIsolateToken? rootToken,
  int fragmentBytes,
  bool resumePending,
  bool createArchive,
  bool remoteJournal,
  String? folder,
  StorageDocumentRef? remoteSource,
  bool cancel,
  bool list,
  bool direct,
  String? sourceRevision,
  _Move? move,
  _RawCopy? rawCopy,
});

typedef PendingTelegramUpload = ({
  String id,
  String name,
  int confirmed,
  int fragments,
  bool cancelled,
  bool legacy,
  StorageDocumentRef? directSource,
  String? sourceRevision,
});
typedef TelegramUploadResult = ({String fileId, UploadResult status});

/// Runs the durable ledger and crypto off the UI isolate. The authenticated
/// TDLib client remains on its owning isolate and only sees encrypted files.
final class TelegramUploadJobs {
  const TelegramUploadJobs(this._vault, this._storage, {LocalCatalog? catalog})
    : _catalog = catalog;

  final LocalVault _vault;
  final StorageTransport _storage;
  final LocalCatalog? _catalog;
  static bool _running = false;
  static bool _pauseRequested = false;

  /// Lets the active upload finish its claimed dispatch and record the result.
  static void requestPause() {
    if (_running) _pauseRequested = true;
  }

  Future<TelegramUploadResult> start({
    required String password,
    required String source,
    required StorageTopicRef topic,
    required int effectiveFragmentBytes,
    void Function(String fileId)? onCreated,
    String? folder,
    Future<void> Function(String id, String folder)? placeFolder,
  }) async => (await _run(
    password: password,
    topic: topic,
    source: source,
    fragmentBytes: effectiveFragmentBytes,
    onCreated: onCreated,
    folder: folder,
    placeFolder: placeFolder,
  ))!;

  Future<TelegramUploadResult> startDocument({
    required String password,
    required DocumentSource document,
    required StorageTopicRef topic,
    required int effectiveFragmentBytes,
    void Function(String fileId)? onCreated,
    String? folder,
    Future<void> Function(String id, String folder)? placeFolder,
  }) async => (await _run(
    password: password,
    topic: topic,
    document: document,
    fragmentBytes: effectiveFragmentBytes,
    onCreated: onCreated,
    folder: folder,
    placeFolder: placeFolder,
  ))!;

  Future<TelegramUploadResult> resume({
    required String password,
    required StorageTopicRef topic,
    required String fileId,
    DocumentSource? document,
    Future<void> Function(String id, String folder)? placeFolder,
  }) async => (await _run(
    password: password,
    topic: topic,
    fileId: fileId,
    document: document,
    placeFolder: placeFolder,
  ))!;

  Future<TelegramUploadResult?> resumePending({
    required String password,
    required StorageTopicRef topic,
    DocumentSource? document,
    Future<void> Function(String id, String folder)? placeFolder,
  }) => _run(
    password: password,
    topic: topic,
    resumePending: true,
    document: document,
    placeFolder: placeFolder,
  );

  Future<List<PendingTelegramUpload>> pending({
    required String password,
    required StorageTopicRef topic,
  }) async {
    var result = <PendingTelegramUpload>[];
    await _run(
      password: password,
      topic: topic,
      onPending: (jobs) => result = jobs,
    );
    return result;
  }

  Future<TelegramUploadResult> cancel({
    required String password,
    required StorageTopicRef topic,
    required String fileId,
  }) async => (await _run(
    password: password,
    topic: topic,
    fileId: fileId,
    cancel: true,
  ))!;

  Future<TelegramUploadResult> copyArchive({
    required String? password,
    bool Function()? shouldPause,
    required StorageTopicRef topic,
    required String fileId,
    required ArchiveUploadSource source,
    required int fragmentBytes,
    required bool create,
    StorageDocumentRef? sourceRef,
    String? folder,
    bool direct = false,
    String? sourceRevision,
  }) async => (await _run(
    password: password,
    shouldPause: shouldPause,
    topic: topic,
    fileId: fileId,
    document: source,
    fragmentBytes: fragmentBytes,
    createArchive: create,
    remoteSource: sourceRef,
    folder: folder,
    direct: direct,
    sourceRevision: sourceRevision,
  ))!;

  Future<TelegramUploadResult> moveArchive({
    required String? password,
    bool Function()? shouldPause,
    required StorageTopicRef topic,
    required String id,
    required List<StorageDocument> source,
    required List<StorageDocument> destination,
    String? folder,
  }) async => (await _run(
    password: password,
    shouldPause: shouldPause,
    topic: topic,
    fileId: id,
    folder: folder,
    move: (source: source, destination: destination),
  ))!;

  Future<StorageDocument> copyDirect({
    required String? password,
    bool Function()? shouldPause,
    required StorageTopicRef topic,
    required String id,
    required StorageDocumentRef sourceRef,
    required StorageDocument? source,
    String? folder,
  }) async {
    StorageDocument? confirmed;
    final result = await _run(
      password: password,
      shouldPause: shouldPause,
      topic: topic,
      fileId: id,
      folder: folder,
      rawCopy: (source, sourceRef),
      onCopied: (value) => confirmed = value,
    );
    if (result?.status != UploadResult.done || confirmed == null) {
      throw const StorageTransportException(
        StorageTransportProblem.outcomeUnknown,
      );
    }
    return confirmed!;
  }

  Future<TelegramUploadResult> runStaged({
    required StorageTopicRef topic,
    required EncryptedLocalPayload payload,
    required String name,
    required int fragmentBytes,
    String? folder,
    required bool Function() shouldPause,
    required Future<void> Function(String, String) placeFolder,
    bool cancel = false,
  }) async {
    if (_catalog == null || _storage is! StorageTopicHistory) {
      throw const StorageTransportException(
        StorageTransportProblem.unavailable,
      );
    }
    return (await _run(
      password: null,
      topic: topic,
      staged: payload,
      stagedName: name,
      fileId: payload.id,
      fragmentBytes: fragmentBytes,
      folder: folder,
      placeFolder: placeFolder,
      shouldPause: shouldPause,
      cancel: cancel,
    ))!;
  }

  Future<TelegramUploadResult?> _run({
    required String? password,
    required StorageTopicRef topic,
    String? source,
    DocumentSource? document,
    String? fileId,
    int fragmentBytes = 0,
    bool resumePending = false,
    bool createArchive = false,
    void Function(String)? onCreated,
    Future<void> Function(String id, String folder)? placeFolder,
    String? folder,
    StorageDocumentRef? remoteSource,
    bool cancel = false,
    bool direct = false,
    String? sourceRevision,
    _Move? move,
    _RawCopy? rawCopy,
    void Function(StorageDocument)? onCopied,
    void Function(List<PendingTelegramUpload>)? onPending,
    EncryptedLocalPayload? staged,
    String? stagedName,
    bool Function()? shouldPause,
  }) async {
    if (_running)
      throw const TvlException(TvlErrorCode.conflict, 'Upload active');
    _running = true;
    final activity = TransferActivity.instance;
    final transfer = activity.begin(TransferKind.telegramUpload);
    var bytesConfirmed = 0;
    int? totalBytes;
    DateTime? retryAt;
    var phase = TransferPhase.preparing;
    final events = ReceivePort();
    Isolate? worker;
    TransferableTypedData? key;
    try {
      final directory = await _vault.directory();
      final nativeDocument =
          document != null && document is! FileDocumentSource;
      final rootToken = nativeDocument
          ? ServicesBinding.rootIsolateToken
          : null;
      if (nativeDocument && rootToken == null) {
        throw const TvlException(
          TvlErrorCode.ioFailure,
          'Provider channel unavailable',
        );
      }
      key = password == null ? await _catalog!.syncKey() : null;
      final _WorkerInput input = (
        events: events.sendPort,
        root: directory.path,
        password: password,
        wrapper: password == null ? null : await _vault.readWrapper(),
        unlockedKey: key,
        staged: staged,
        stagedName: stagedName,
        topic: topic,
        fileId: fileId,
        source: source,
        document: document,
        rootToken: rootToken,
        fragmentBytes: fragmentBytes,
        resumePending: resumePending,
        createArchive: createArchive,
        remoteJournal: _storage is StorageTopicHistory,
        folder: folder,
        remoteSource: remoteSource,
        cancel: cancel,
        list: onPending != null,
        direct: direct,
        sourceRevision: sourceRevision,
        move: move,
        rawCopy: rawCopy,
      );
      final wire = TdlibUploadWire(_storage);
      final store = TdlibTransferJournalStore(
        _storage,
        Directory('${directory.path}${Platform.pathSeparator}transfer-staging'),
      );
      worker = await Isolate.spawn(
        _execute,
        input,
        onError: events.sendPort,
        onExit: events.sendPort,
      );
      await for (final event in events) {
        switch (event) {
          case (_Signal.checkPause, final SendPort reply):
            reply.send(_pauseRequested || shouldPause?.call() == true);
          case (
            _Signal.transferJournal,
            final SendPort reply,
            final Object operation,
          ):
            try {
              switch (operation) {
                case final UploadPlan plan:
                  final documents = await topicHistory(_storage, plan.target);
                  if (documents.any(
                    (doc) =>
                        doc.name == plan.containerName(plan.manifestOrdinal),
                  )) {
                    throw archiveChanged;
                  }
                  reply.send(true);
                case (final String id, final String folder):
                  if (placeFolder == null) throw archiveChanged;
                  await placeFolder(id, folder);
                  reply.send(true);
                case (
                  final StorageTopicRef topic,
                  final int after,
                  final String prefix,
                ):
                  final checkpoint = await _catalog?.transferCheckpoint(
                    topic.scope,
                  );
                  final cursor = checkpoint?.cursor ?? 0;
                  reply.send([
                    if (after < cursor)
                      for (final entry in checkpoint!.entries)
                        if (entry.document.ref.messageId > after &&
                            entry.document.name.startsWith(prefix))
                          entry,
                    ...await store.read(
                      topic,
                      after: max(after, cursor),
                      namePrefix: prefix,
                    ),
                  ]);
                case (
                  final StorageTopicRef topic,
                  final String name,
                  final Uint8List ciphertext,
                ):
                  if (shouldPause?.call() == true) {
                    throw const StorageTransportException(
                      StorageTransportProblem.unavailable,
                    );
                  }
                  reply.send(await store.write(topic, name, ciphertext));
                case (final UploadPlan plan, final UploadPart part):
                  if (shouldPause?.call() == true) {
                    throw const StorageTransportException(
                      StorageTransportProblem.unavailable,
                    );
                  }
                  await wire.deleteConfirmedFragment(plan, part);
                  reply.send(true);
                case (final UploadPlan plan, final UploadPart part, true):
                  reply.send(await wire.verifyConfirmed(plan, part));
                case (final StorageDocumentRef ref, true):
                  reply.send(
                    await _storage.inspectDocument(
                      ref,
                      includeNonstandardName: true,
                    ),
                  );
                case (
                  final StorageDocument document,
                  final StorageTopicRef topic,
                  true,
                ):
                  if (shouldPause?.call() == true) {
                    throw const StorageTransportException(
                      StorageTransportProblem.unavailable,
                    );
                  }
                  final reuse = _storage as StorageDirectFileCopy;
                  reply.send(
                    await (await reuse.copyDirectFile(
                      document,
                      topic,
                    )).confirmed,
                  );
                case (
                  final StorageDocument document,
                  final StorageTopicRef topic,
                ):
                  if (shouldPause?.call() == true) {
                    throw const StorageTransportException(
                      StorageTransportProblem.unavailable,
                    );
                  }
                  final reuse = _storage as StorageDocumentReuse;
                  final receipt = await reuse.reuseDocument(document, topic);
                  reply.send(await receipt.confirmed);
                default:
                  throw StateError('Invalid transfer journal request');
              }
            } on Exception catch (error) {
              reply.send(error);
            } on Object {
              reply.send(
                const StorageTransportException(
                  StorageTransportProblem.outcomeUnknown,
                ),
              );
            }
          case final StorageDocument document:
            onCopied?.call(document);
          case final List<PendingTelegramUpload> jobs:
            onPending?.call(jobs);
          case final DateTime deadline:
            retryAt = deadline;
          case final _Progress progress:
            bytesConfirmed = progress.confirmed;
            totalBytes = progress.total;
            activity.report(
              transfer,
              phase,
              bytes: bytesConfirmed,
              totalBytes: totalBytes,
            );
          case final _WireRequest request:
            final (reply, sending, plan, part) = request;
            try {
              if (sending && shouldPause?.call() == true) {
                throw const StorageTransportException(
                  StorageTransportProblem.unavailable,
                );
              }
              phase = sending
                  ? TransferPhase.transferring
                  : TransferPhase.confirming;
              activity.report(
                transfer,
                phase,
                bytes: bytesConfirmed,
                totalBytes: totalBytes,
              );
              final evidence = await (sending
                  ? wire.send(plan, part)
                  : wire.reconcile(plan, part));
              reply.send(evidence);
            } on StorageTransportException catch (error) {
              reply.send(error);
            } on Object {
              reply.send(
                const StorageTransportException(
                  StorageTransportProblem.outcomeUnknown,
                ),
              );
            }
          case final TelegramUploadResult result:
            final phase = switch (result.status) {
              UploadResult.done => TransferPhase.done,
              UploadResult.cancelled => TransferPhase.cancelled,
              UploadResult.paused => TransferPhase.paused,
              UploadResult.needsSource => TransferPhase.needsSource,
              UploadResult.conflict => TransferPhase.failed,
              _ => TransferPhase.waiting,
            };
            activity.report(
              transfer,
              phase,
              bytes: phase == TransferPhase.done ? totalBytes : bytesConfirmed,
              totalBytes: totalBytes,
              retryAt: retryAt,
            );
            return result;
          case _Signal.noPending:
            activity.report(transfer, TransferPhase.cancelled);
            return null;
          case final String id:
            onCreated?.call(id);
          case final Exception error:
            throw error;
          default:
            throw const TvlException(
              TvlErrorCode.ioFailure,
              'Upload worker stopped',
            );
        }
      }
      throw const TvlException(TvlErrorCode.ioFailure, 'Upload worker stopped');
    } catch (_) {
      activity.report(transfer, TransferPhase.failed);
      rethrow;
    } finally {
      events.close();
      worker?.kill();
      if (key != null) {
        try {
          final unused = key.materialize().asUint8List();
          unused.fillRange(0, unused.length, 0);
        } on Object {
          // The worker received and consumed the transfer.
        }
      }
      _pauseRequested = false;
      _running = false;
    }
  }

  static Future<void> _execute(_WorkerInput input) async {
    try {
      final result = await _process(input);
      input.events.send(result ?? _Signal.noPending);
    } on TvlException catch (error) {
      input.events.send(error);
    } on StorageTransportException catch (error) {
      input.events.send(error);
    } on Object {
      input.events.send(
        const TvlException(TvlErrorCode.ioFailure, 'Upload unavailable'),
      );
    }
  }

  static Future<TelegramUploadResult?> _process(_WorkerInput input) async {
    if (input.rootToken case final token?) {
      BackgroundIsolateBinaryMessenger.ensureInitialized(token);
    }
    final sodium = await LocalVault.openSodium();
    final library = LocalVault.sodiumLibrary();
    final zstd = LocalVault.zstdLibrary();
    final transferred = input.unlockedKey?.materialize().asUint8List();
    final SecureKey master;
    try {
      master = transferred == null
          ? TvlVaultCrypto(sodium).unwrap(input.wrapper!, input.password!)
          : sodium.secureCopy(transferred);
    } finally {
      transferred?.fillRange(0, transferred.length, 0);
    }
    try {
      final workspace = LocalArchiveInputs.hex(
        Uint8List.fromList(
          sodium.crypto
              .genericHash(
                message: TvlKeyDomains.vault(),
                outLen: 32,
                key: master,
              )
              .take(16)
              .toList(),
        ),
      );
      final separator = Platform.pathSeparator;
      final directory = Directory(
        '${input.root}${separator}uploads-$workspace',
      );
      await directory.create(recursive: true);
      final lock = await File(
        '${directory.path}${separator}upload.lock',
      ).open(mode: FileMode.append);
      try {
        await lock.lock(FileLock.exclusive);
        final installation = await _installationId(
          directory,
          sodium.randombytes.buf(16),
        );
        configureNativeSqlite();
        final journal = SqliteUploadJournal.open(
          path: '${directory.path}${separator}journal.sqlite3',
          sodium: sodium,
          masterKey: master,
          installationId: installation,
          workspace: workspace,
        );
        try {
          final scratch = Directory('${directory.path}${separator}scratch');
          await scratch.create();
          final codec = TvlCodec(sodium, library, compression: ZstdCodec(zstd));
          final stagedSource = input.staged == null
              ? null
              : EncryptedUploadSource(
                  input.staged!,
                  input.stagedName!,
                  codec,
                  master,
                );
          final staging = TvlUploadStaging(
            sodium,
            codec,
            master,
            scratch,
            documentSource: stagedSource ?? input.document,
          );
          try {
            final store = _WorkerTransferStore(input.events);
            final remote = input.remoteJournal
                ? RemoteTransferJournal(
                    input.topic,
                    store,
                    codec,
                    sodium,
                    master,
                  )
                : null;
            await remote?.refresh();
            if (input.rawCopy != null) {
              if (remote == null)
                throw const StorageTransportException(
                  StorageTransportProblem.unavailable,
                );
              final document = await _copyDirect(input, remote, store, sodium);
              input.events.send(document);
              return (fileId: input.fileId!, status: UploadResult.done);
            }
            if (input.move != null) {
              if (remote == null)
                throw const StorageTransportException(
                  StorageTransportProblem.unavailable,
                );
              return (
                fileId: input.fileId!,
                status: await _move(input, remote, store, sodium),
              );
            }
            if (input.list) {
              input.events.send(<PendingTelegramUpload>[
                for (final job
                    in remote?.jobs.values ?? const <RemoteTransferJob>[])
                  if (!job.raw &&
                      (!job.archive || job.directSource != null) &&
                      !job.done &&
                      !job.cleaned)
                    (
                      id: job.plan.fileId,
                      name: job.name,
                      confirmed: job.confirmed.length,
                      fragments: job.plan.fragmentCount,
                      cancelled: job.cancelled,
                      legacy: job.nextOrdinal <= job.legacyParts,
                      directSource: job.directSource,
                      sourceRevision: job.sourceRevision,
                    ),
                for (final (:plan, :nextOrdinal) in journal.pendingForTopic(
                  input.topic,
                  legacyOnly: true,
                ))
                  if (remote?.jobs[plan.fileId] == null)
                    (
                      id: plan.fileId,
                      name: staging.legacySourceName(plan),
                      confirmed: nextOrdinal - 1,
                      fragments: plan.fragmentCount,
                      cancelled: false,
                      legacy: true,
                      directSource: null,
                      sourceRevision: null,
                    ),
              ]);
              return null;
            }
            var id = input.fileId;
            if (input.resumePending) {
              id =
                  remote?.jobs.values
                      .where(
                        (job) => !job.archive && !job.cancelled && !job.done,
                      )
                      .firstOrNull
                      ?.plan
                      .fileId ??
                  journal
                      .pendingForTopic(input.topic, legacyOnly: remote != null)
                      .firstOrNull
                      ?.plan
                      .fileId;
              if (id == null) return null;
              input.events.send(id);
            }
            var remoteJob = remote?.jobs[id];
            if (input.cancel) {
              if (remoteJob == null || !await remote!.cancel(id!)) {
                return (fileId: id!, status: UploadResult.conflict);
              }
              if (!remoteJob.cleaned) {
                if (remoteJob.confirmed.isNotEmpty)
                  await store.checkNoManifest(remoteJob.plan);
                for (final part in remoteJob.confirmed) {
                  await store.delete(remoteJob.plan, part);
                }
                await remote.finishCleanup(id);
              }
              return (fileId: id, status: UploadResult.cancelled);
            }
            if (remote != null &&
                id != null &&
                !input.createArchive &&
                input.staged == null &&
                !input.cancel &&
                (remoteJob == null ||
                    remoteJob.nextOrdinal <= remoteJob.legacyParts)) {
              final UploadCheckpoint previous;
              try {
                previous = journal.checkpoint(id);
              } on UploadJournalException catch (error) {
                if (error.code != UploadJournalError.missingJob ||
                    remoteJob == null)
                  rethrow;
                return (fileId: id, status: UploadResult.uncertain);
              }
              if (!previous.plan.remoteJournal &&
                  previous.plan.target == input.topic) {
                remoteJob = await _migrateLegacy(
                  previous,
                  journal,
                  remote,
                  staging,
                  store,
                  _WorkerWire(input.events),
                  remoteJob,
                );
                if (remoteJob == null)
                  return (fileId: id, status: UploadResult.uncertain);
              }
            }
            if (remoteJob != null) {
              if (remoteJob.cancelled)
                return (fileId: id!, status: UploadResult.conflict);
              final active = remoteJob.active;
              if (active != null) {
                final local = journal.readPart(id!, active.part.ordinal);
                final deadline = local?.retryAt;
                if (deadline != null &&
                    local?.artifact.containerHash ==
                        active.part.artifact.containerHash) {
                  if (deadline.isAfter(DateTime.now())) {
                    input.events.send(deadline);
                    return (fileId: id, status: UploadResult.waitingRetry);
                  }
                  await remote!.reject(id, active.message, deadline);
                }
              }
              journal.syncRemote(remoteJob);
              final retryAt = remoteJob.retryAt;
              if (retryAt != null && retryAt.isAfter(DateTime.now())) {
                input.events.send(retryAt);
                return (fileId: id!, status: UploadResult.waitingRetry);
              }
            }
            var needsPlan = id == null;
            if (id != null && stagedSource != null && remoteJob == null) {
              try {
                journal.checkpoint(id);
              } on UploadJournalException catch (error) {
                if (error.code != UploadJournalError.missingJob) rethrow;
                needsPlan = true;
              }
            }
            if (id != null && input.document is ArchiveUploadSource) {
              try {
                final existing = journal.checkpoint(id);
                if (!existing.plan.sourceRef.startsWith(
                  TvlUploadStaging.archiveSourcePrefix,
                )) {
                  throw const TvlException(
                    TvlErrorCode.conflict,
                    'Archive job ID in use',
                  );
                }
              } on UploadJournalException catch (error) {
                if (error.code != UploadJournalError.missingJob ||
                    !input.createArchive)
                  rethrow;
                needsPlan = true;
              }
            }
            if (needsPlan) {
              final plan = await staging.createPlan(
                sourcePath: input.source,
                archiveId: id,
                target: input.topic,
                effectiveFragmentBytes: input.fragmentBytes,
                remoteJournal: remote != null,
              );
              if (remote != null) {
                remoteJob = await remote.start(
                  plan,
                  staging.sourceName(plan),
                  archive: input.document is ArchiveUploadSource,
                  folder: input.folder,
                  source: input.remoteSource,
                  direct: input.direct,
                  sourceRevision: input.sourceRevision,
                );
              }
              journal.create(plan);
              id = plan.fileId;
              input.events.send(id);
            }
            id = id!;
            final plan = journal.checkpoint(id).plan;
            if ((plan.remoteJournal && remoteJob == null) ||
                plan.target != input.topic) {
              throw const TvlException(
                TvlErrorCode.conflict,
                'Upload topic changed',
              );
            }
            if (remoteJob case RemoteTransferJob(
              archive: false,
              done: false,
              folder: final folder?,
            )) {
              await store.placeFolder(id, folder);
            }
            final wire = _WorkerWire(input.events);
            final coordinator = UploadCoordinator(
              journal,
              staging,
              remote != null && remoteJob != null
                  ? _JournaledUploadWire(wire, remote, remoteJob, journal)
                  : wire,
            );
            final status = await coordinator.resume(
              id,
              shouldPause: () => _shouldPause(input.events),
              onCheckpoint: (checkpoint) {
                final plan = checkpoint.plan;
                final capacity = TvlArchive.fragmentCapacity(
                  plan.fragmentBytes,
                );
                final _Progress progress = (
                  confirmed: min(
                    plan.sourceBytes,
                    (checkpoint.nextOrdinal - 1) * capacity,
                  ),
                  total: plan.sourceBytes,
                );
                input.events.send(progress);
              },
            );
            if (status == UploadResult.waitingRetry) {
              final checkpoint = journal.checkpoint(id);
              final retryAt = journal
                  .readPart(id, checkpoint.nextOrdinal)
                  ?.retryAt;
              if (retryAt != null) input.events.send(retryAt);
            }
            return (fileId: id, status: status);
          } finally {
            await staging.close();
            await stagedSource?.close();
            if (input.document case final FileDocumentSource source)
              await source.close();
          }
        } finally {
          journal.close();
        }
      } finally {
        await lock.close();
      }
    } finally {
      master.dispose();
    }
  }

  static Future<RemoteTransferJob?> _migrateLegacy(
    UploadCheckpoint checkpoint,
    SqliteUploadJournal local,
    RemoteTransferJournal remote,
    TvlUploadStaging staging,
    _WorkerTransferStore store,
    UploadWire wire,
    RemoteTransferJob? existing,
  ) async {
    final plan = checkpoint.plan;
    final id = plan.fileId;
    var count = checkpoint.nextOrdinal - 1;
    int? verifiedOrdinal;
    if (existing == null && count < plan.manifestOrdinal) {
      final part = local.readPart(id, count + 1);
      if (part != null && part.retryAt == null) {
        final evidence = await (part.confirmedMessageId == null
            ? wire.reconcile(plan, part)
            : store.verifyConfirmed(plan, part));
        if (evidence is! UploadConfirmed) return null;
        local.confirm(id, part.ordinal, evidence.ref.messageId);
        await staging.release(plan, local.readPart(id, part.ordinal)!);
        local.advance(id, part.ordinal);
        verifiedOrdinal = part.ordinal;
        count++;
      } else if (part?.retryAt case final deadline?
          when deadline.isAfter(DateTime.now())) {
        return null;
      }
    }
    final name = staging.legacySourceName(plan);
    final job =
        existing ??
        await remote.start(
          plan,
          name,
          archive: plan.sourceRef.startsWith(
            TvlUploadStaging.archiveSourcePrefix,
          ),
          legacyParts: count,
        );
    if (job.legacyParts != count) throw archiveChanged;
    for (var ordinal = job.nextOrdinal; ordinal <= count; ordinal++) {
      final part = local.readPart(id, ordinal);
      if (part == null ||
          (verifiedOrdinal != ordinal &&
              await store.verifyConfirmed(plan, part) is! UploadConfirmed))
        return null;
      await remote.adopt(id, part);
    }
    return job;
  }

  static Future<StorageDocument> _copyDirect(
    _WorkerInput input,
    RemoteTransferJournal journal,
    _WorkerTransferStore store,
    Sodium sodium,
  ) async {
    const unknown = StorageTransportException(
      StorageTransportProblem.outcomeUnknown,
    );
    final (source, sourceRef) = input.rawCopy!;
    final id = input.fileId!;
    String? fingerprint(StorageDocument doc) {
      final identity = doc.revision?.split(':').last;
      if (identity == null ||
          doc.size == null ||
          !TelegramDirectFiles.visible(doc))
        return null;
      return LocalArchiveInputs.hex(
        sodium.crypto.genericHash(
          message: utf8.encode(
            jsonEncode([
              doc.mediaKind.name,
              doc.size,
              identity,
              if (doc.mediaKind != StorageMediaKind.photo &&
                  !(doc.mediaKind == StorageMediaKind.video &&
                      doc.name == 'Video-${doc.ref.messageId}.mp4'))
                doc.name,
            ]),
          ),
          outLen: 32,
        ),
      );
    }

    var job = journal.jobs[id];
    if (job == null) {
      final hash = source == null ? null : fingerprint(source);
      if (source == null || source.ref != sourceRef || hash == null)
        throw unknown;
      final plan = UploadPlan(
        fileId: id,
        sourceRef: 'document:archive:${source.name}',
        sourceFingerprint: hash,
        target: input.topic,
        fragmentCount: 1,
        sourceBytes: source.size!,
        modifiedEpochMs: 0,
        fragmentBytes: TvlArchive.defaultFragmentBytes,
        compressionMode: TvlCompressionMode.off,
      );
      job = await journal.start(
        plan,
        source.name,
        archive: true,
        move: true,
        direct: true,
        raw: true,
        source: sourceRef,
        sourceRevision: source.revision,
        folder: input.folder,
      );
    }
    if (!job.raw ||
        job.directSource != sourceRef ||
        job.folder != input.folder ||
        (source != null &&
            (source.ref != sourceRef ||
                source.revision != job.sourceRevision ||
                fingerprint(source) != job.plan.sourceFingerprint)))
      throw unknown;
    if (job.done) {
      final document = await store.inspect((
        topic: input.topic,
        messageId: job.confirmed.single.confirmedMessageId!,
      ));
      if (fingerprint(document) != job.plan.sourceFingerprint) throw unknown;
      return document;
    }
    final now = DateTime.now();
    if (job.retryAt case final deadline? when deadline.isAfter(now)) {
      throw StorageTransportException(
        StorageTransportProblem.rateLimited,
        retryAfter: deadline.difference(now),
      );
    }
    if (source == null || job.active != null) throw unknown;
    final hash = job.plan.sourceFingerprint;
    final claim = await journal.claim(
      id,
      UploadPart(1, (
        path: remoteArtifactPath,
        storedBytes: TvlHeader.length + 26,
        containerHash: hash,
        plaintextBytes: 0,
        plaintextHash: hash,
        compression: TvlCompression.raw,
      )),
    );
    if (claim == null) throw unknown;
    final StorageDocument result;
    try {
      result = await store.copyDirect(source, input.topic);
    } on StorageTransportException catch (error) {
      if (error.retryAfter case final Duration delay
          when error.rejectedBeforeAcceptance && delay > Duration.zero) {
        await journal.reject(id, claim, DateTime.now().add(delay));
      }
      rethrow;
    }
    if (result.ref.topic != input.topic ||
        result.ref.messageId == sourceRef.messageId ||
        fingerprint(result) != hash)
      throw unknown;
    await journal.confirm(id, claim, result.ref.messageId);
    return result;
  }

  static Future<UploadResult> _move(
    _WorkerInput input,
    RemoteTransferJournal journal,
    _WorkerTransferStore store,
    Sodium sodium,
  ) async {
    final move = input.move!;
    final id = input.fileId!;
    final source = move.source;
    final documents = source.map(
      (doc) => [doc.ref.messageId, doc.name, doc.size, doc.revision],
    );
    String fingerprint(Object value) => LocalArchiveInputs.hex(
      sodium.crypto.genericHash(
        message: utf8.encode(jsonEncode(value)),
        outLen: 32,
      ),
    );
    final plan = UploadPlan(
      fileId: id,
      sourceRef: 'document:archive:${source.last.name}',
      sourceFingerprint: fingerprint(documents.toList()),
      target: input.topic,
      fragmentCount: source.length - 1,
      sourceBytes: 0,
      modifiedEpochMs: 0,
      fragmentBytes: TvlArchive.defaultFragmentBytes,
      compressionMode: TvlCompressionMode.off,
    );
    final job = await journal.start(
      plan,
      source.last.name,
      archive: true,
      move: true,
      folder: input.folder,
      source: source.last.ref,
    );
    final history = move.destination.toList();
    for (final (index, doc) in source.indexed) {
      final ordinal = index + 1;
      final matches = history
          .where((candidate) => candidate.name == doc.name)
          .toList();
      if (matches.length > 1 ||
          matches.isNotEmpty && !sameRemoteDocument(doc, matches.single))
        return UploadResult.conflict;
      if (ordinal < job.nextOrdinal) {
        if (matches.singleOrNull?.ref.messageId !=
            job.confirmed[index].confirmedMessageId)
          return UploadResult.conflict;
        continue;
      }
      if (job.retryAt?.isAfter(DateTime.now()) == true) {
        input.events.send(job.retryAt);
        return UploadResult.waitingRetry;
      }
      final hash = fingerprint([
        doc.ref.messageId,
        doc.name,
        doc.size,
        doc.revision,
      ]);
      final active = job.active;
      if (active != null) {
        if (active.part.ordinal != ordinal ||
            active.part.artifact.containerHash != hash)
          return UploadResult.conflict;
        if (matches.isEmpty) return UploadResult.uncertain;
        await journal.confirm(id, active.message, matches.single.ref.messageId);
        continue;
      }
      final part = UploadPart(ordinal, (
        path: remoteArtifactPath,
        storedBytes: doc.size!,
        containerHash: hash,
        plaintextBytes: 0,
        plaintextHash: hash,
        compression: TvlCompression.raw,
      ));
      final claim = await journal.claim(id, part);
      if (claim == null) return UploadResult.uncertain;
      final StorageDocument confirmed;
      try {
        confirmed = matches.singleOrNull ?? await store.reuse(doc, input.topic);
      } on StorageTransportException catch (error) {
        final delay = error.retryAfter;
        if (error.rejectedBeforeAcceptance &&
            delay != null &&
            delay > Duration.zero) {
          final deadline = DateTime.now().add(delay);
          await journal.reject(id, claim, deadline);
          input.events.send(deadline);
          return UploadResult.waitingRetry;
        }
        rethrow;
      }
      if (confirmed.ref.topic != input.topic ||
          !sameRemoteDocument(doc, confirmed))
        return UploadResult.conflict;
      await journal.confirm(id, claim, confirmed.ref.messageId);
      history.add(confirmed);
    }
    return UploadResult.done;
  }

  static Future<bool> _shouldPause(SendPort events) async {
    final reply = ReceivePort();
    try {
      events.send((_Signal.checkPause, reply.sendPort));
      return await reply.first as bool;
    } finally {
      reply.close();
    }
  }

  static Future<Uint8List> _installationId(
    Directory directory,
    Uint8List fresh,
  ) async {
    final separator = Platform.pathSeparator;
    final target = File('${directory.path}${separator}installation-id');
    if (await target.exists()) {
      final input = await target.open();
      try {
        final value = await input.read(17);
        if (value.length != 16) {
          throw const TvlException(
            TvlErrorCode.invalidFormat,
            'Invalid upload installation ID',
          );
        }
        return value;
      } finally {
        await input.close();
      }
    }
    final stage = await directory.createTemp('installation-stage-');
    try {
      final file = await File(
        '${stage.path}${separator}id',
      ).writeAsBytes(fresh, flush: true);
      await file.rename(target.path);
      return fresh;
    } finally {
      await stage.delete(recursive: true);
    }
  }
}

final class _WorkerTransferStore implements TransferJournalStore {
  const _WorkerTransferStore(this._events);

  final SendPort _events;

  @override
  Future<List<TransferJournalEntry>> read(
    StorageTopicRef topic, {
    required int after,
    required String namePrefix,
  }) => _request((topic, after, namePrefix));

  @override
  Future<int> write(StorageTopicRef topic, String name, Uint8List ciphertext) =>
      _request((topic, name, ciphertext));

  Future<StorageDocument> reuse(
    StorageDocument source,
    StorageTopicRef target,
  ) => _request((source, target));

  Future<StorageDocument> inspect(StorageDocumentRef ref) =>
      _request((ref, true));

  Future<StorageDocument> copyDirect(
    StorageDocument source,
    StorageTopicRef target,
  ) => _request((source, target, true));

  Future<UploadEvidence> verifyConfirmed(UploadPlan plan, UploadPart part) =>
      _request((plan, part, true));

  Future<bool> checkNoManifest(UploadPlan plan) => _request(plan);

  Future<bool> placeFolder(String id, String folder) => _request((id, folder));

  Future<bool> delete(UploadPlan plan, UploadPart part) =>
      _request((plan, part));

  Future<T> _request<T>(Object operation) async {
    final reply = ReceivePort();
    try {
      _events.send((_Signal.transferJournal, reply.sendPort, operation));
      final response = await reply.first;
      if (response is Exception) throw response;
      return response as T;
    } finally {
      reply.close();
    }
  }
}

/// A slot's first ordered claim is its only dispatch ticket. Other devices
/// can observe an accepted upload by exact hash. They never resend an intent
/// whose outcome Telegram cannot establish.
final class _JournaledUploadWire implements UploadWire {
  const _JournaledUploadWire(this._wire, this._journal, this._job, this._local);

  final UploadWire _wire;
  final RemoteTransferJournal _journal;
  final RemoteTransferJob _job;
  final UploadJournal _local;

  @override
  Future<UploadEvidence> send(UploadPlan plan, UploadPart part) async {
    final claim = await _journal.claim(plan.fileId, part);
    if (claim == null) return const UploadUnknown();
    final evidence = await _wire.send(plan, part);
    if (evidence case UploadDispatchRateLimited(:final delay)) {
      final retryAt = DateTime.now()
          .add(delay)
          .add(const Duration(milliseconds: 1));
      try {
        await _journal.reject(plan.fileId, claim, retryAt);
      } on Exception {
        _local.deferRejectedDispatch(plan.fileId, part.ordinal, retryAt);
        rethrow;
      }
    }
    return _record(plan, part, claim, evidence);
  }

  @override
  Future<UploadEvidence> reconcile(UploadPlan plan, UploadPart part) async {
    final active = _job.active;
    if (active == null ||
        active.part.ordinal != part.ordinal ||
        active.part.artifact.containerHash != part.artifact.containerHash) {
      return const UploadUnknown();
    }
    return _record(
      plan,
      part,
      active.message,
      await _wire.reconcile(plan, part),
    );
  }

  Future<UploadEvidence> _record(
    UploadPlan plan,
    UploadPart part,
    int claim,
    UploadEvidence evidence,
  ) async {
    if (evidence case UploadConfirmed(:final ref, :final containerHash)
        when ref.topic == plan.target &&
            ref.messageId > 0 &&
            containerHash == part.artifact.containerHash) {
      await _journal.confirm(plan.fileId, claim, ref.messageId);
    }
    return evidence;
  }
}

final class _WorkerWire implements UploadWire {
  const _WorkerWire(this._events);

  final SendPort _events;

  @override
  Future<UploadEvidence> send(UploadPlan plan, UploadPart part) =>
      _request(true, plan, part);

  @override
  Future<UploadEvidence> reconcile(UploadPlan plan, UploadPart part) =>
      _request(false, plan, part);

  Future<UploadEvidence> _request(
    bool send,
    UploadPlan plan,
    UploadPart part,
  ) async {
    final reply = ReceivePort();
    try {
      final _WireRequest request = (reply.sendPort, send, plan, part);
      _events.send(request);
      final response = await reply.first;
      if (response is StorageTransportException) throw response;
      return response as UploadEvidence;
    } finally {
      reply.close();
    }
  }
}
