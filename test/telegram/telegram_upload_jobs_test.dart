@TestOn('linux')
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:tevelum/adapters/platform/device_secret_store.dart';
import 'package:tevelum/services/local_vault.dart';
import 'package:tevelum/services/storage_transport.dart';
import 'package:tevelum/services/telegram_upload_jobs.dart';
import 'package:tevelum/services/transfer_activity.dart';
import 'package:tevelum/services/upload_coordinator.dart';
import 'package:tevelum/services/vault_operation_credential.dart';
import 'package:tevelum/services/vault_quick_access.dart';

const _topic = (scope: (accountId: 7, chatId: -100123), topicId: 3);

void main() {
  test(
    'pauses after an in-flight confirmation and resumes the checkpoint',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'tevelum-upload-pause-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final source = await File(
        '${directory.path}/fixture.bin',
      ).writeAsBytes([1, 2, 3]);
      final vault = LocalVault(directory: () async => directory);
      final setup = await vault.prepare('synthetic passphrase');
      await vault.create(setup.wrapper);
      final access = VaultQuickAccess(vault, secrets: _DeviceSecrets());
      await access.enable('synthetic passphrase');
      final credential = (await VaultOperationCredential.device(access))!;
      addTearDown(credential.dispose);
      final storage = _Storage();
      final confirmation = Completer<StorageDocument>();
      final pending = Completer<StorageDocument>();
      storage.delayConfirmation = (document) {
        pending.complete(document);
        return confirmation.future;
      };
      final upload = TelegramUploadJobs(vault, storage).start(
        credential: credential,
        source: source.path,
        topic: _topic,
        effectiveFragmentBytes: 1024,
        onCreated: (id) => storage.id = id,
      );

      final document = await pending.future;
      final activity = TransferActivity.instance;
      final confirming = Completer<void>();
      void observeConfirmation() {
        if (!confirming.isCompleted &&
            activity.entries.value.first.phase == TransferPhase.confirming) {
          confirming.complete();
        }
      }

      activity.entries.addListener(observeConfirmation);
      try {
        observeConfirmation();
        await confirming.future.timeout(const Duration(seconds: 5));
        TelegramUploadJobs.requestPause();
        expect(await storage.staged!.exists(), isTrue);
      } finally {
        activity.entries.removeListener(observeConfirmation);
        confirmation.complete(document);
        await upload;
      }
      final paused = await upload;

      expect(paused.status, UploadResult.paused);
      expect(activity.entries.value.first.bytes, 3);
      expect(activity.entries.value.first.phase, TransferPhase.paused);
      expect(storage.names, ['${paused.fileId}_000001.tvlf']);
      expect(await storage.staged!.exists(), isFalse);
      storage.delayConfirmation = (document) async {
        final progress = activity.entries.value.first;
        expect(progress.bytes, 3);
        expect(progress.totalBytes, 3);
        return document;
      };
      final resumed = await TelegramUploadJobs(
        vault,
        storage,
      ).resumePending(credential: credential, topic: _topic);
      expect(resumed, (fileId: paused.fileId, status: UploadResult.done));
      expect(storage.names, [
        '${paused.fileId}_000001.tvlf',
        '${paused.fileId}.tvlm',
      ]);
    },
  );

  test(
    'worker journals before TDLib send and does not resend after a restart',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'tevelum-upload-job-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final source = await File(
        '${directory.path}/fixture.bin',
      ).writeAsBytes([1, 2, 3]);
      final vault = LocalVault(directory: () async => directory);
      final setup = await vault.prepare('synthetic passphrase');
      await vault.create(setup.wrapper);
      final storage = _Storage();
      final jobs = TelegramUploadJobs(vault, storage);

      final first = await jobs.start(
        password: 'synthetic passphrase',
        source: source.path,
        topic: _topic,
        effectiveFragmentBytes: 1024,
        onCreated: (id) => storage.id = id,
      );
      expect(first.status, UploadResult.done);
      expect(storage.names, [
        '${first.fileId}_000001.tvlf',
        '${first.fileId}.tvlm',
      ]);
      final second = await jobs.resume(
        password: 'synthetic passphrase',
        topic: _topic,
        fileId: first.fileId,
      );
      expect(second, first);
      expect(storage.names, hasLength(2));
      expect(
        await jobs.resumePending(
          password: 'synthetic passphrase',
          topic: _topic,
        ),
        isNull,
      );

      storage.ambiguous = true;
      final interrupted = await jobs.start(
        password: 'synthetic passphrase',
        source: source.path,
        topic: _topic,
        effectiveFragmentBytes: 1024,
        onCreated: (id) => storage.id = id,
      );
      expect(interrupted.status, UploadResult.uncertain);
      final reloaded = TelegramUploadJobs(vault, storage);
      expect(
        await reloaded.resumePending(
          password: 'synthetic passphrase',
          topic: (scope: _topic.scope, topicId: 4),
        ),
        isNull,
      );
      expect(
        await reloaded.resumePending(
          password: 'synthetic passphrase',
          topic: _topic,
        ),
        interrupted,
      );
      expect(storage.names, hasLength(3));
    },
  );

  test(
    'reports a durable retry deadline after reopening the journal',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'tevelum-upload-retry-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final source = await File(
        '${directory.path}/fixture.bin',
      ).writeAsBytes([1, 2, 3]);
      final vault = LocalVault(directory: () async => directory);
      final setup = await vault.prepare('synthetic passphrase');
      await vault.create(setup.wrapper);
      final storage = _Storage()..retryAfter = const Duration(minutes: 10);
      final first = await TelegramUploadJobs(vault, storage).start(
        password: 'synthetic passphrase',
        source: source.path,
        topic: _topic,
        effectiveFragmentBytes: 1024,
        onCreated: (id) => storage.id = id,
      );
      expect(first.status, UploadResult.waitingRetry);
      final activity = TransferActivity.instance;
      final deadline = activity.entries.value.first.retryAt;
      expect(deadline?.isAfter(DateTime.now()), isTrue);

      final reopened = await TelegramUploadJobs(
        vault,
        storage,
      ).resumePending(password: 'synthetic passphrase', topic: _topic);
      expect(reopened, first);
      expect(storage.names, hasLength(1));
      expect(activity.entries.value.first.phase, TransferPhase.waiting);
      expect(activity.entries.value.first.retryAt, deadline);
    },
  );
}

final class _Storage implements StorageTransport {
  final names = <String>[];
  String? id;
  bool ambiguous = false;
  Duration? retryAfter;
  File? staged;
  Future<StorageDocument> Function(StorageDocument)? delayConfirmation;

  @override
  Future<StorageSendReceipt> sendDocument(
    StorageTopicRef topic,
    File staged,
  ) async {
    expect(topic, _topic);
    expect(id, isNotNull);
    final name = staged.uri.pathSegments.last;
    expect(name, startsWith(id!));
    names.add(name);
    this.staged = staged;
    if (ambiguous) {
      throw const StorageTransportException(
        StorageTransportProblem.outcomeUnknown,
      );
    }
    if (retryAfter case final delay?) {
      throw StorageTransportException.sendRateLimited(retryAfter: delay);
    }
    final document = StorageDocument(
      ref: (topic: topic, messageId: names.length << 20),
      name: name,
      size: await staged.length(),
      sentAt: DateTime.utc(2026),
    );
    if (delayConfirmation case final delay?) {
      return StorageSendReceipt((
        topic: topic,
        temporaryMessageId: -1,
        fileName: name,
        size: document.size!,
      ), delay(document));
    }
    return StorageSendReceipt(
      null,
      Future.value(document),
      alreadyConfirmed: document,
    );
  }

  @override
  Future<StoragePage<StorageDocument, int>> listDocuments(
    StorageTopicRef topic, {
    int? cursor,
    String? fileName,
    bool includeNonstandardNames = false,
  }) async {
    expect(topic, _topic);
    return const StoragePage([], null);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _DeviceSecrets implements DeviceSecretStore {
  Uint8List? _record;

  @override
  Future<Uint8List?> read(DeviceSecretId id) async =>
      _record == null ? null : Uint8List.fromList(_record!);

  @override
  Future<void> write(
    DeviceSecretId id,
    Uint8List value, {
    required DeviceSecretAccess access,
  }) async {
    expect(access, DeviceSecretAccess.userPresence);
    _record = Uint8List.fromList(value);
  }

  @override
  Future<void> delete(DeviceSecretId id) async {
    _record?.fillRange(0, _record!.length, 0);
    _record = null;
  }
}
