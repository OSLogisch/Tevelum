@TestOn('linux')
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tevelum/services/local_vault.dart';
import 'package:tevelum/services/storage_transport.dart';
import 'package:tevelum/services/telegram_upload_jobs.dart';
import 'package:tevelum/services/transfer_activity.dart';
import 'package:tevelum/services/upload_coordinator.dart';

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
      final storage = _Storage();
      final confirmation = Completer<StorageDocument>();
      final pending = Completer<StorageDocument>();
      storage.delayConfirmation = (document) {
        pending.complete(document);
        return confirmation.future;
      };
      final upload = TelegramUploadJobs(vault, storage).start(
        password: 'synthetic passphrase',
        source: source.path,
        topic: _topic,
        effectiveFragmentBytes: 1024,
        onCreated: (id) => storage.id = id,
      );

      final document = await pending.future;
      TelegramUploadJobs.requestPause();
      expect(await storage.staged!.exists(), isTrue);
      confirmation.complete(document);
      final paused = await upload;

      expect(paused.status, UploadResult.paused);
      final activity = TransferActivity.instance;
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
      ).resumePending(password: 'synthetic passphrase', topic: _topic);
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
}

final class _Storage implements StorageTransport {
  final names = <String>[];
  String? id;
  bool ambiguous = false;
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
