import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:flutter/services.dart';
import 'package:sodium/sodium.dart';
import 'package:tvl_core/tvl_core.dart';

import '../adapters/platform/document_sources.dart';
import '../adapters/sqlite/native_sqlite.dart';
import '../adapters/sqlite/upload_journal.dart';
import '../adapters/telegram/tdlib_upload_wire.dart';
import '../adapters/telegram/tdlib_transfer_journal_store.dart';
import 'encrypted_local_payload.dart';
import 'local_archive_inputs.dart';
import 'local_vault.dart';
import 'remote_transfer_journal.dart';
import 'storage_transport.dart';
import 'transfer_activity.dart';
import 'tvl_upload_staging.dart';
import 'upload_coordinator.dart';

enum _Signal {
  noPending,
  checkPause,
  journalReady,
  readJournal,
  writeJournal,
  checkpoint,
}

typedef _WireRequest = (SendPort, bool, UploadPlan, UploadPart);
typedef _Progress = ({int confirmed, int total});

typedef _WorkerInput = ({
  SendPort events,
  String root,
  String? password,
  Uint8List? wrapper,
  TransferableTypedData? sessionKey,
  StorageTopicRef topic,
  String? fileId,
  String? source,
  DocumentSource? document,
  RootIsolateToken? rootToken,
  int fragmentBytes,
  bool resumePending,
  StorageTopicRef? metadataTopic,
  String? parentId,
  bool create,
  EncryptedLocalPayload? prepared,
  String? preparedName,
});

typedef TelegramUploadResult = ({String fileId, UploadResult status});
typedef UnlockedTelegramUploadResult = ({
  String fileId,
  UploadResult status,
  int? manifestMessageId,
});

typedef CloudPendingUpload = ({
  String fileId,
  String name,
  int topicId,
  String? parentId,
  int confirmedParts,
  int fragmentCount,
  int? manifestMessageId,
});

/// Runs the durable ledger and crypto off the UI isolate. The authenticated
/// TDLib client remains on its owning isolate and only sees encrypted files.
final class TelegramUploadJobs {
  const TelegramUploadJobs(this._vault, this._storage);

  final LocalVault _vault;
  final StorageTransport _storage;
  static int _running = 0;
  static bool _legacyRunning = false;
  static final _activeCloudJobs = <String>{};
  static final _waiting = <Completer<void>>[];
  static Future<void> _journalReady = Future<void>.value();
  static bool _pauseRequested = false;

  /// Lets the active upload finish its claimed dispatch and record the result.
  static void requestPause() {
    if (_running != 0) _pauseRequested = true;
  }

  Future<TelegramUploadResult> start({
    required String password,
    required String source,
    required StorageTopicRef topic,
    required int effectiveFragmentBytes,
    void Function(String fileId)? onCreated,
  }) async => _legacy(
    (await _run(
      password: password,
      topic: topic,
      source: source,
      fragmentBytes: effectiveFragmentBytes,
      onCreated: onCreated,
    ))!,
  );

  Future<TelegramUploadResult> startDocument({
    required String password,
    required DocumentSource document,
    required StorageTopicRef topic,
    required int effectiveFragmentBytes,
    void Function(String fileId)? onCreated,
  }) async => _legacy(
    (await _run(
      password: password,
      topic: topic,
      document: document,
      fragmentBytes: effectiveFragmentBytes,
      onCreated: onCreated,
    ))!,
  );

  Future<TelegramUploadResult> resume({
    required String password,
    required StorageTopicRef topic,
    required String fileId,
    DocumentSource? document,
  }) async => _legacy(
    (await _run(
      password: password,
      topic: topic,
      fileId: fileId,
      document: document,
    ))!,
  );

  Future<TelegramUploadResult?> resumePending({
    required String password,
    required StorageTopicRef topic,
    DocumentSource? document,
  }) async {
    final result = await _run(
      password: password,
      topic: topic,
      resumePending: true,
      document: document,
    );
    return result == null ? null : _legacy(result);
  }

  static TelegramUploadResult _legacy(UnlockedTelegramUploadResult result) =>
      (fileId: result.fileId, status: result.status);

  Future<List<CloudPendingUpload>> listUnlocked({
    required SecureKey master,
    required StorageTopicRef topic,
    required StorageTopicRef metadataTopic,
    TransferJournalStore? journalStore,
  }) async {
    if (topic.scope != metadataTopic.scope) throw ArgumentError('Vault scope');
    final sodium = await LocalVault.openSodium();
    final store =
        journalStore ??
        TdlibTransferJournalStore(_storage, await _vault.directory());
    final ledger = RemoteTransferJournal(
      topic,
      metadataTopic,
      store,
      _codec(sodium),
      sodium,
      master,
    );
    await ledger.refresh();
    return [
      for (final job in ledger.jobs.values)
        if (!job.cancelled && !job.raw && !job.archive)
          (
            fileId: job.plan.fileId,
            name: job.name,
            topicId: job.plan.target.topicId,
            parentId: job.folder,
            confirmedParts: min(job.confirmed.length, job.plan.fragmentCount),
            fragmentCount: job.plan.fragmentCount,
            manifestMessageId: job.done
                ? job.confirmed.last.confirmedMessageId
                : null,
          ),
    ];
  }

  /// Persist a provider selection without retaining the provider token or
  /// plaintext after app termination. The caller owns queue metadata and cleanup.
  static Future<EncryptedLocalPayload> prepareUnlocked({
    required SecureKey master,
    required Directory directory,
    required String fileId,
    String? path,
    DocumentSource? document,
    String? name,
    bool Function()? isOpen,
  }) async {
    if ((path == null) == (document == null) ||
        fileId.length != 32 ||
        !RegExp(r'^[0-9a-f]{32}$').hasMatch(fileId)) {
      throw ArgumentError('Invalid prepared upload');
    }
    final input = path == null ? null : File(path);
    final local = input == null
        ? null
        : FileDocumentSource(
            input,
            name ?? input.uri.pathSegments.last,
            await input.length(),
          );
    final source = document ?? local!;
    final payload = EncryptedLocalPayload(
      File.fromUri(directory.absolute.uri.resolve('$fileId.tvlf')),
      fileId,
      source.size,
    );
    final sodium = await LocalVault.openSodium();
    try {
      await source.rewind();
      await payload.save(
        source,
        _codec(sodium),
        master,
        isOpen: isOpen ?? () => true,
      );
      return payload;
    } finally {
      await local?.close();
    }
  }

  static TvlCodec _codec(Sodium sodium) => TvlCodec(
    sodium,
    LocalVault.sodiumLibrary(),
    compression: ZstdCodec(LocalVault.zstdLibrary()),
  );

  Future<UnlockedTelegramUploadResult> startUnlocked({
    required SecureKey master,
    required StorageTopicRef topic,
    required int effectiveFragmentBytes,
    StorageTopicRef? metadataTopic,
    String? fileId,
    String? parentId,
    String? source,
    DocumentSource? document,
    EncryptedLocalPayload? prepared,
    String? preparedName,
    TransferJournalStore? journalStore,
  }) async => (await _run(
    sessionKey: _transferKey(master),
    topic: topic,
    source: source,
    document: document,
    fileId: fileId,
    fragmentBytes: effectiveFragmentBytes,
    metadataTopic: metadataTopic,
    parentId: parentId,
    prepared: prepared,
    preparedName: preparedName,
    journalStore: journalStore,
    create: fileId != null,
  ))!;

  Future<UnlockedTelegramUploadResult> resumeUnlocked({
    required SecureKey master,
    required StorageTopicRef topic,
    required StorageTopicRef metadataTopic,
    required String fileId,
    String? source,
    DocumentSource? document,
    EncryptedLocalPayload? prepared,
    String? preparedName,
    TransferJournalStore? journalStore,
  }) async => (await _run(
    sessionKey: _transferKey(master),
    topic: topic,
    metadataTopic: metadataTopic,
    fileId: fileId,
    source: source,
    document: document,
    prepared: prepared,
    preparedName: preparedName,
    journalStore: journalStore,
  ))!;

  static TransferableTypedData _transferKey(SecureKey master) {
    final bytes = master.extractBytes();
    try {
      return TransferableTypedData.fromList([bytes]);
    } finally {
      bytes.fillRange(0, bytes.length, 0);
    }
  }

  Future<UnlockedTelegramUploadResult?> _run({
    String? password,
    TransferableTypedData? sessionKey,
    required StorageTopicRef topic,
    String? source,
    DocumentSource? document,
    String? fileId,
    int fragmentBytes = 0,
    bool resumePending = false,
    void Function(String)? onCreated,
    StorageTopicRef? metadataTopic,
    String? parentId,
    bool create = false,
    EncryptedLocalPayload? prepared,
    String? preparedName,
    TransferJournalStore? journalStore,
  }) async {
    if ((prepared == null) != (preparedName == null) ||
        (prepared != null && (source != null || document != null)) ||
        (metadataTopic != null && metadataTopic.scope != topic.scope)) {
      throw ArgumentError('Invalid upload source or journal topic');
    }
    final active = metadataTopic == null ? null : fileId;
    if (_legacyRunning ||
        (metadataTopic == null && _running > 0) ||
        (active != null && !_activeCloudJobs.add(active))) {
      throw const TvlException(TvlErrorCode.conflict, 'Upload active');
    }
    if (metadataTopic == null) _legacyRunning = true;
    if (_running < 2) {
      _running++;
    } else {
      final next = Completer<void>();
      _waiting.add(next);
      await next.future;
    }
    final predecessor = _journalReady;
    final ready = Completer<void>();
    _journalReady = ready.future;
    final activity = TransferActivity.instance;
    final transfer = activity.begin(TransferKind.telegramUpload);
    var bytesConfirmed = 0;
    int? totalBytes;
    DateTime? retryAt;
    var phase = TransferPhase.preparing;
    final events = ReceivePort();
    Isolate? worker;
    try {
      await predecessor;
      final directory = await _vault.directory();
      final store =
          journalStore ??
          (metadataTopic == null
              ? null
              : TdlibTransferJournalStore(_storage, directory));
      final rootToken = document == null
          ? null
          : ServicesBinding.rootIsolateToken;
      if (document != null && rootToken == null) {
        throw const TvlException(
          TvlErrorCode.ioFailure,
          'Provider channel unavailable',
        );
      }
      final _WorkerInput input = (
        events: events.sendPort,
        root: directory.path,
        password: password,
        wrapper: sessionKey == null ? await _vault.readWrapper() : null,
        sessionKey: sessionKey,
        topic: topic,
        fileId: fileId,
        source: source,
        document: document,
        rootToken: rootToken,
        fragmentBytes: fragmentBytes,
        resumePending: resumePending,
        metadataTopic: metadataTopic,
        parentId: parentId,
        create: create,
        prepared: prepared,
        preparedName: preparedName,
      );
      final wire = TdlibUploadWire(_storage);
      worker = await Isolate.spawn(
        _execute,
        input,
        onError: events.sendPort,
        onExit: events.sendPort,
      );
      await for (final event in events) {
        switch (event) {
          case _Signal.journalReady:
            if (!ready.isCompleted) ready.complete();
          case (_Signal.checkPause, final SendPort reply):
            reply.send(_pauseRequested);
          case (
            _Signal.readJournal,
            final SendPort reply,
            final StorageTopicRef ref,
            final int after,
            final String prefix,
          ):
            await _respond(
              reply,
              () => store!.read(ref, after: after, namePrefix: prefix),
            );
          case (
            _Signal.writeJournal,
            final SendPort reply,
            final StorageTopicRef ref,
            final String name,
            final Uint8List bytes,
          ):
            await _respond(reply, () => store!.write(ref, name, bytes));
          case (
            _Signal.checkpoint,
            final SendPort reply,
            final TransferJournalEntry entry,
          ):
            await _respond(reply, () async {
              final target = store;
              if (target is TransferJournalCheckpointSink) {
                await (target as TransferJournalCheckpointSink).record(entry);
              }
              return true;
            });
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
          case final UnlockedTelegramUploadResult result:
            final phase = switch (result.status) {
              UploadResult.done => TransferPhase.done,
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
      if (!ready.isCompleted) ready.complete();
      if (active != null) _activeCloudJobs.remove(active);
      if (metadataTopic == null) _legacyRunning = false;
      if (_waiting.isNotEmpty) {
        _waiting.removeAt(0).complete();
      } else if (--_running == 0) {
        _pauseRequested = false;
      }
    }
  }

  static Future<void> _respond<T>(
    SendPort reply,
    Future<T> Function() request,
  ) async {
    try {
      reply.send(await request());
    } on StorageTransportException catch (error) {
      reply.send(error);
    } on Object {
      reply.send(
        const StorageTransportException(StorageTransportProblem.outcomeUnknown),
      );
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

  static Future<UnlockedTelegramUploadResult?> _process(
    _WorkerInput input,
  ) async {
    if (input.rootToken case final token?) {
      BackgroundIsolateBinaryMessenger.ensureInitialized(token);
    }
    final sodium = await LocalVault.openSodium();
    final library = LocalVault.sodiumLibrary();
    final zstd = LocalVault.zstdLibrary();
    final SecureKey master;
    if (input.sessionKey case final transfer?) {
      final bytes = transfer.materialize().asUint8List();
      try {
        master = sodium.secureCopy(bytes);
      } finally {
        bytes.fillRange(0, bytes.length, 0);
      }
    } else {
      master = TvlVaultCrypto(sodium).unwrap(input.wrapper!, input.password!);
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
      var setupLocked = true;
      RandomAccessFile? jobLock;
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
          final prepared = input.prepared;
          final stagedSource = prepared == null
              ? null
              : EncryptedUploadSource(
                  prepared,
                  input.preparedName!,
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
            var id = input.fileId;
            final metadataTopic = input.metadataTopic;
            if (metadataTopic == null && input.resumePending) {
              id = journal
                  .pendingForTopic(input.topic, legacyOnly: true)
                  .firstOrNull
                  ?.plan
                  .fileId;
              if (id == null) return null;
              input.events.send(id);
            }
            // Same-ID cloud calls are serialized on the caller and across
            // processes. SQLite transactions coordinate distinct jobs.
            if (metadataTopic != null) {
              if (id == null) {
                id = LocalArchiveInputs.hex(sodium.randombytes.buf(16));
              }
              if (id.length != 32 || !RegExp(r'^[0-9a-f]{32}$').hasMatch(id)) {
                throw ArgumentError('Invalid upload ID');
              }
              jobLock = await File(
                '${directory.path}${separator}job-$id.lock',
              ).open(mode: FileMode.append);
              await jobLock.lock(FileLock.exclusive);
              await lock.close();
              setupLocked = false;
            }
            input.events.send(_Signal.journalReady);
            final store = _WorkerTransferStore(input.events);
            final remote = metadataTopic == null
                ? null
                : RemoteTransferJournal(
                    input.topic,
                    metadataTopic,
                    store,
                    codec,
                    sodium,
                    master,
                  );
            await remote?.refresh();
            var remoteJob = remote?.jobs[id];
            if (remoteJob != null && remoteJob.cancelled) {
              return (
                fileId: id!,
                status: UploadResult.conflict,
                manifestMessageId: null,
              );
            }
            // Start can be retried with the same file ID after a crash
            // between the server write and the local SQLite transaction.
            final allocate =
                id == null ||
                input.fileId == null && metadataTopic != null ||
                input.create && remoteJob == null && !journal.hasJob(id);
            if (allocate) {
              final plan = await staging.createPlan(
                sourcePath: input.source,
                requestedId: id,
                target: input.topic,
                effectiveFragmentBytes: input.fragmentBytes,
                remoteJournal: remote != null,
              );
              if (remote != null) {
                remoteJob = await remote.start(
                  plan,
                  staging.sourceName(plan),
                  archive: false,
                  folder: input.parentId,
                );
              }
              journal.create(plan);
              id = plan.fileId;
              input.events.send(id);
            }
            if (remoteJob != null) {
              final active = remoteJob.active;
              if (active != null && journal.hasJob(id)) {
                final prior = journal.readPart(id, active.part.ordinal);
                final deadline = prior?.retryAt;
                if (deadline != null &&
                    prior?.artifact.containerHash ==
                        active.part.artifact.containerHash) {
                  await remote!.reject(id, active.message, deadline);
                }
              }
              final resumedPath = !journal.hasJob(id) ? input.source : null;
              UploadPlan? verifiedLocalPlan;
              if (resumedPath != null && !remoteJob.done) {
                final original = remoteJob.plan;
                verifiedLocalPlan = await staging.createPlan(
                  sourcePath: resumedPath,
                  requestedId: id,
                  target: input.topic,
                  effectiveFragmentBytes: original.fragmentBytes,
                  compressionMode: original.compressionMode,
                  remoteJournal: true,
                );
                if (verifiedLocalPlan.sourceFingerprint !=
                        original.sourceFingerprint ||
                    staging.sourceName(verifiedLocalPlan) != remoteJob.name) {
                  return (
                    fileId: id,
                    status: UploadResult.needsSource,
                    manifestMessageId: null,
                  );
                }
              }
              journal.syncRemote(
                remoteJob,
                verifiedLocalPlan: verifiedLocalPlan,
              );
              final deadline = remoteJob.retryAt;
              if (deadline != null && deadline.isAfter(DateTime.now())) {
                input.events.send(deadline);
                return (
                  fileId: id,
                  status: UploadResult.waitingRetry,
                  manifestMessageId: null,
                );
              }
            }
            if (!journal.hasJob(id)) {
              return (
                fileId: id,
                status: UploadResult.needsSource,
                manifestMessageId: null,
              );
            }
            final plan = journal.checkpoint(id).plan;
            if (plan.target != input.topic ||
                plan.remoteJournal != (remoteJob != null)) {
              throw const TvlException(
                TvlErrorCode.conflict,
                'Upload topic changed',
              );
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
            final manifestOrdinal = journal.checkpoint(id).plan.manifestOrdinal;
            return (
              fileId: id,
              status: status,
              manifestMessageId: status == UploadResult.done
                  ? journal.readPart(id, manifestOrdinal)?.confirmedMessageId
                  : null,
            );
          } finally {
            try {
              await staging.close();
            } finally {
              await stagedSource?.close();
            }
          }
        } finally {
          journal.close();
        }
      } finally {
        try {
          await jobLock?.close();
        } finally {
          if (setupLocked) await lock.close();
        }
      }
    } finally {
      master.dispose();
    }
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

final class _WorkerTransferStore
    implements TransferJournalStore, TransferJournalCheckpointSink {
  const _WorkerTransferStore(this._events);
  final SendPort _events;

  @override
  Future<List<TransferJournalEntry>> read(
    StorageTopicRef topic, {
    required int after,
    required String namePrefix,
  }) => _request(
    (reply) => (_Signal.readJournal, reply, topic, after, namePrefix),
  );

  @override
  Future<int> write(StorageTopicRef topic, String name, Uint8List ciphertext) =>
      _request(
        (reply) => (_Signal.writeJournal, reply, topic, name, ciphertext),
      );

  @override
  Future<void> record(TransferJournalEntry entry) async {
    await _request<bool>((reply) => (_Signal.checkpoint, reply, entry));
  }

  Future<T> _request<T>(Object Function(SendPort) message) async {
    final response = ReceivePort();
    try {
      _events.send(message(response.sendPort));
      final result = await response.first;
      if (result is StorageTransportException) throw result;
      return result as T;
    } finally {
      response.close();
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
