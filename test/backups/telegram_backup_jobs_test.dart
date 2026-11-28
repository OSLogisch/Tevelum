@TestOn('linux')
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tevelum/adapters/sqlite/catalog_repository.dart';
import 'package:tevelum/services/backup_service.dart';
import 'package:tevelum/services/local_catalog.dart';
import 'package:tevelum/services/local_vault.dart';
import 'package:tevelum/services/storage_transport.dart';
import 'package:tevelum/services/telegram_backup_jobs.dart';

const _topic = (scope: (accountId: 7, chatId: -100123), topicId: 3);

void main() {
  test(
    'saves the active catalog and restores after an authenticated precaution copy',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'tevelum-backup-jobs-',
      );
      addTearDown(() => root.delete(recursive: true));
      final privateBackups = await Directory(
        '${root.path}/private-backups',
      ).create();
      final vault = LocalVault(directory: () async => root);
      const password = 'synthetic passphrase';
      await vault.create((await vault.prepare(password)).wrapper);
      final transport = _Storage(root);
      final jobs = TelegramBackupJobs(
        vault,
        transport,
        topic: _topic,
        privateBackupDirectory: privateBackups,
      );
      expect((await jobs.history(password: password)).versions, isEmpty);
      final editable = await LocalCatalog.unlock(vault, password);
      await editable.createFolder('Existing');
      await editable.close();

      final saved = await jobs.save(password: password);
      expect(saved.markedClean, isTrue);
      expect(saved.snapshot.folders.single.name, 'Existing');
      expect(
        (await jobs.history(password: password)).versions.single.id,
        saved.snapshot.id,
      );
      final clean = await jobs.overview(password: password);
      expect(clean.dirty, isFalse);
      expect(clean.baseline, saved.snapshot.id);
      expect(clean.history.versions.single.id, saved.snapshot.id);

      final edited = await LocalCatalog.unlock(vault, password);
      await edited.createFolder('More recent');
      await edited.close();
      final dirty = await jobs.overview(password: password);
      expect(dirty.dirty, isTrue);
      expect(dirty.baseline, saved.snapshot.id);
      late final int revision;
      try {
        await jobs.load(password: password);
        fail('Dirty revision requires confirmation');
      } on BackupActionException catch (error) {
        expect(error.code, BackupActionError.dirtyTree);
        revision = error.revision!;
      }
      final restored = await jobs.load(
        password: password,
        confirmedDirtyRevision: revision,
      );
      expect(restored.snapshot.id, saved.snapshot.id);
      final reopened = await LocalCatalog.unlock(vault, password);
      try {
        expect(
          (await reopened.children(CatalogItemKind.folder)).single.name,
          'Existing',
        );
      } finally {
        await reopened.close();
      }
      final copies = Directory(
        '${privateBackups.path}/precautions',
      ).list(recursive: true);
      expect(
        await copies.where((entry) => entry.path.endsWith('.tvlb')).length,
        1,
      );
      expect(transport.releases, greaterThan(0));
    },
  );
}

final class _Storage implements StorageTransport {
  _Storage(this.root);

  final Directory root;
  StorageDocument? document;
  File? remote;
  int releases = 0;

  @override
  Future<StoragePage<StorageDocument, int>> listDocuments(
    StorageTopicRef topic, {
    int? cursor,
    String? fileName,
    bool includeNonstandardNames = false,
  }) async {
    expect(topic, _topic);
    return StoragePage([if (document case final item?) item], null);
  }

  @override
  Future<StorageSendReceipt> sendDocument(
    StorageTopicRef topic,
    File staged,
  ) async {
    expect(topic, _topic);
    remote = await staged.copy('${root.path}/remote.tvlb');
    final item = StorageDocument(
      ref: (topic: topic, messageId: 23),
      name: staged.uri.pathSegments.last,
      size: await staged.length(),
      sentAt: DateTime.utc(2026),
    );
    document = item;
    return StorageSendReceipt(null, Future.value(item), alreadyConfirmed: item);
  }

  @override
  Future<StorageDocument> inspectDocument(
    StorageDocumentRef ref, {
    bool includeNonstandardName = false,
  }) async {
    expect(ref, document!.ref);
    return document!;
  }

  @override
  Future<File> downloadDocument(
    StorageDocumentRef ref, {
    bool includeNonstandardName = false,
  }) async {
    expect(ref, document!.ref);
    return remote!;
  }

  @override
  Future<void> releaseDownloadedDocument(StorageDocumentRef ref) async {
    expect(ref, document!.ref);
    releases++;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
