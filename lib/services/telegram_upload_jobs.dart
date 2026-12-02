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
import 'local_archive_inputs.dart';
import 'local_vault.dart';
import 'storage_transport.dart';
import 'transfer_activity.dart';
import 'tvl_upload_staging.dart';
import 'upload_coordinator.dart';

enum _Signal { noPending, checkPause }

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
});

typedef TelegramUploadResult = ({String fileId, UploadResult status});
typedef UnlockedTelegramUploadResult = ({
  String fileId,
  UploadResult status,
  int? manifestMessageId,
});

/// Runs the durable ledger and crypto off the UI isolate. The authenticated
/// TDLib client remains on its owning isolate and only sees encrypted files.
final class TelegramUploadJobs {
  const TelegramUploadJobs(this._vault, this._storage);

  final LocalVault _vault;
  final StorageTransport _storage;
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

  Future<UnlockedTelegramUploadResult> startUnlocked({
    required SecureKey master,
    required StorageTopicRef topic,
    required int effectiveFragmentBytes,
    String? source,
    DocumentSource? document,
  }) async {
    final bytes = master.extractBytes();
    final TransferableTypedData key;
    try {
      key = TransferableTypedData.fromList([bytes]);
    } finally {
      bytes.fillRange(0, bytes.length, 0);
    }
    return (await _run(
      sessionKey: key,
      topic: topic,
      source: source,
      document: document,
      fragmentBytes: effectiveFragmentBytes,
    ))!;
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
    try {
      final directory = await _vault.directory();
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
          case (_Signal.checkPause, final SendPort reply):
            reply.send(_pauseRequested);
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
          final staging = TvlUploadStaging(
            sodium,
            TvlCodec(sodium, library, compression: ZstdCodec(zstd)),
            master,
            scratch,
            documentSource: input.document,
          );
          try {
            var id = input.fileId;
            if (input.resumePending) {
              id = journal.pendingForTopic(input.topic);
              if (id == null) return null;
              input.events.send(id);
            }
            if (id == null) {
              final plan = await staging.createPlan(
                sourcePath: input.source,
                target: input.topic,
                effectiveFragmentBytes: input.fragmentBytes,
              );
              journal.create(plan);
              id = plan.fileId;
              input.events.send(id);
            }
            if (journal.checkpoint(id).plan.target != input.topic) {
              throw const TvlException(
                TvlErrorCode.conflict,
                'Upload topic changed',
              );
            }
            final coordinator = UploadCoordinator(
              journal,
              staging,
              _WorkerWire(input.events),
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
            await staging.close();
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
