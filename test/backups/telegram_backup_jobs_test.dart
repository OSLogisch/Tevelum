@TestOn('linux')
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:tevelum/adapters/sqlite/catalog_repository.dart';
import 'package:tevelum/services/backup_service.dart';
import 'package:tevelum/services/backup_snapshot.dart';
import 'package:tevelum/services/local_catalog.dart';
import 'package:tevelum/services/local_vault.dart';
import 'package:tevelum/services/storage_transport.dart';
import 'package:tevelum/services/telegram_backup_jobs.dart';
import 'package:tevelum/services/telegram_vault_recovery.dart';
import 'package:tevelum/services/vault_library.dart';
import 'package:tvl_core/tvl_core.dart';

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

  test(
    'syncs between unlocked catalog workers without a password prompt',
    () async {
      final root = await Directory.systemTemp.createTemp('tevelum-trash-jobs-');
      addTearDown(() => root.delete(recursive: true));
      final backups = await Directory('${root.path}/backups').create();
      final firstRoot = await Directory('${root.path}/first').create();
      final secondRoot = await Directory('${root.path}/second').create();
      final firstVault = LocalVault(directory: () async => firstRoot);
      final secondVault = LocalVault(directory: () async => secondRoot);
      const password = 'synthetic passphrase';
      final setup = await firstVault.prepare(password);
      await firstVault.create(setup.wrapper);
      await secondVault.create(setup.wrapper);
      final first = await LocalCatalog.unlock(firstVault, password);
      addTearDown(first.close);
      final second = await LocalCatalog.unlock(secondVault, password);
      addTearDown(second.close);
      final sodium = await LocalVault.openSodium();
      final key = TvlVaultCrypto(sodium).unwrap(setup.wrapper, password);
      final TvlManifest file;
      try {
        file =
            await TvlArchive(
              sodium,
              TvlCodec(sodium, LocalVault.sodiumLibrary()),
            ).encrypt(
              masterKey: key,
              name: 'Test.txt',
              size: 0,
              uploaded: DateTime.utc(2026),
              read: (_) async => Uint8List(0),
              write: (_, bytes) => bytes.drain<void>(),
            );
      } finally {
        key.dispose();
      }
      for (final catalog in [first, second]) {
        await catalog.putFile(file);
      }
      final remote = _Storage(root);
      await first.setFilesTrashed(_topic.scope, [file.objectId], true);
      expect(await first.syncTrash(remote, _topic, backups), isFalse);
      expect(await second.syncTrash(remote, _topic, backups), isTrue);
      expect((await second.trashedFiles(_topic.scope)).single.name, 'Test.txt');
      await second.setFilesTrashed(_topic.scope, [file.objectId], false);
      expect(await second.syncTrash(remote, _topic, backups), isFalse);
      expect(await first.syncTrash(remote, _topic, backups), isTrue);
      expect(await first.trashedFiles(_topic.scope), isEmpty);
    },
  );

  test(
    'recovers from Telegram with the current password and verified backup',
    () async {
      final root = await Directory.systemTemp.createTemp('tevelum-recovery-');
      addTearDown(() => root.delete(recursive: true));
      const originalPassword = 'first synthetic password';
      const rotatedPassword = 'second synthetic password';
      final vault = LocalVault(directory: () async => root);
      await vault.create((await vault.prepare(originalPassword)).wrapper);
      await VaultLibrary(vault).rename(vault, 'Archiv', VaultIcon.archive);
      final storage = _Storage(root);
      final private = await Directory('${root.path}/backups').create();
      final jobs = TelegramBackupJobs(
        vault,
        storage,
        topic: _topic,
        privateBackupDirectory: private,
      );
      final catalog = await LocalCatalog.unlock(vault, originalPassword);
      await catalog.createFolder('Dokumente');
      await catalog.close();
      final saved = await jobs.save(password: originalPassword);
      final recovery = TelegramVaultRecovery(storage, _topic);

      Future<void> publish(String password, {String? previousPassword}) =>
          recovery.publish(
            vault: vault,
            password: password,
            snapshotId: saved.snapshot.id,
            privateDirectory: private,
            previousPassword: previousPassword,
          );
      final denied = throwsA(
        isA<TvlException>().having(
          (error) => error.code,
          'code',
          TvlErrorCode.authenticationFailed,
        ),
      );
      await publish(originalPassword);
      await publish(originalPassword);
      expect(storage.documents, hasLength(2));
      final first = await recovery.recover(password: originalPassword);
      expect(first.snapshot.id, saved.snapshot.id);
      expect(first.wrapper, await vault.readWrapper());
      await expectLater(recovery.recover(password: 'wrong password'), denied);

      await vault.changePassword(originalPassword, rotatedPassword);
      await expectLater(
        publish(rotatedPassword),
        throwsA(isA<TelegramRecoveryPreviousPasswordRequired>()),
      );
      await publish(rotatedPassword, previousPassword: originalPassword);
      await expectLater(recovery.recover(password: originalPassword), denied);
      final current = await recovery.recover(password: rotatedPassword);
      expect(current.wrapper, await vault.readWrapper());

      final edits = await LocalCatalog.unlock(vault, rotatedPassword);
      final originalFolder = (await edits.children(
        CatalogItemKind.folder,
      )).single;
      await edits.renameFolder(originalFolder.id, 'Aktuelle Dokumente');
      await edits.close();
      await VaultLibrary(vault).rename(vault, 'Forschung', VaultIcon.briefcase);
      final newest = (await jobs.save(password: rotatedPassword)).snapshot;
      expect(newest.parents, [saved.snapshot.id]);

      Future<void> append(BackupSnapshot snapshot) async {
        final sodium = await LocalVault.openSodium();
        final key = TvlVaultCrypto(
          sodium,
        ).unwrap(current.wrapper, rotatedPassword);
        final staged = File('${private.path}/${snapshot.id}.tvlb');
        try {
          final sink = staged.openWrite();
          try {
            await sink.addStream(
              TvlCodec(sodium, LocalVault.sodiumLibrary()).encode(
                Stream.value(snapshot.encode()),
                masterKey: key,
                kind: TvlKind.backup,
                objectId: Uint8List.fromList([
                  for (var i = 0; i < snapshot.id.length; i += 2)
                    int.parse(snapshot.id.substring(i, i + 2), radix: 16),
                ]),
              ),
            );
          } finally {
            await sink.close();
          }
          await (await storage.sendDocument(_topic, staged)).confirmed;
        } finally {
          key.dispose();
          await staged.delete();
        }
      }

      final fileId = '5' * 32;
      await append(
        BackupSnapshot(
          id: '6' * 32,
          vault: newest.vault,
          chat: newest.chat,
          device: newest.device,
          created: DateTime.utc(2026, 12, 1),
          generation: 1,
          parents: const [],
          folders: const [],
          topics: const [],
          trashOnly: true,
          trash: [
            BackupTrashEntry(
              fileId: fileId,
              originalFolder: originalFolder.id,
              deletedAt: DateTime.utc(2026, 12, 1),
              revision: 1,
              operationId: '7' * 32,
              trashed: true,
            ),
          ],
        ),
      );
      final options = await recovery.recoveryOptions(password: rotatedPassword);
      expect(options.automatic?.id, newest.id);
      final material = options.select(newest.id);

      final blank = await Directory('${root.path}/new-device').create();
      final library = VaultLibrary(LocalVault(directory: () async => blank));
      await expectLater(
        recovery.install(
          library,
          material,
          password: rotatedPassword,
          bind: (_) async => throw StateError('Unable to attach the group'),
        ),
        throwsStateError,
      );
      expect(await library.entries(), isEmpty);
      final installed = await recovery.install(
        library,
        material,
        password: rotatedPassword,
      );
      final display = (await library.entries()).single;
      expect(display.name, 'Forschung');
      expect(display.icon, VaultIcon.briefcase);
      final restored = await LocalCatalog.unlock(installed, rotatedPassword);
      try {
        expect(
          (await restored.children(CatalogItemKind.folder)).single.name,
          'Aktuelle Dokumente',
        );
        expect((await restored.trashedFiles(_topic.scope)).single.id, fileId);
      } finally {
        await restored.close();
      }

      final fork = BackupSnapshot(
        id: '8' * 32,
        vault: newest.vault,
        chat: newest.chat,
        device: newest.device,
        created: DateTime.utc(2026, 12, 1),
        generation: newest.generation,
        parents: [saved.snapshot.id],
        folders: saved.snapshot.folders,
        topics: [],
      );
      await append(fork);
      final conflict = await recovery.recoveryOptions(
        password: rotatedPassword,
      );
      expect(conflict.automatic, isNull);
      expect(conflict.candidates.map((snapshot) => snapshot.id).toSet(), {
        newest.id,
        fork.id,
      });
      expect(conflict.select(fork.id).snapshot.id, fork.id);

      final capsule = (await recovery.newestCapsule())!;
      storage.documents.remove(capsule.ref);
      await expectLater(
        recovery.install(library, material, password: rotatedPassword),
        throwsA(
          isA<TvlException>().having(
            (error) => error.code,
            'code',
            TvlErrorCode.conflict,
          ),
        ),
      );
      storage.documents[capsule.ref] = capsule;
      final file = storage.files[capsule.ref]!;
      final bytes = await file.readAsBytes();
      bytes.last ^= 1;
      await file.writeAsBytes(bytes);
      await expectLater(
        recovery.install(library, material, password: rotatedPassword),
        throwsA(
          isA<TvlException>().having(
            (error) => error.code,
            'code',
            TvlErrorCode.conflict,
          ),
        ),
      );
      expect(await library.entries(), hasLength(1));

      await expectLater(
        recovery.recover(password: rotatedPassword),
        throwsA(
          isA<StorageTransportException>().having(
            (error) => error.problem,
            'problem',
            StorageTransportProblem.invalidDocument,
          ),
        ),
      );
    },
  );
}

final class _Storage implements StorageTransport {
  _Storage(this.root);

  final Directory root;
  final documents = <StorageDocumentRef, StorageDocument>{};
  final files = <StorageDocumentRef, File>{};
  int releases = 0;

  @override
  Future<StoragePage<StorageDocument, int>> listDocuments(
    StorageTopicRef topic, {
    int? cursor,
    String? fileName,
    bool includeNonstandardNames = false,
  }) async {
    expect(topic, _topic);
    return StoragePage(documents.values.toList().reversed.toList(), null);
  }

  @override
  Future<StorageSendReceipt> sendDocument(
    StorageTopicRef topic,
    File staged,
  ) async {
    expect(topic, _topic);
    final ref = (topic: topic, messageId: 23 + documents.length);
    files[ref] = await staged.copy('${root.path}/remote-${ref.messageId}');
    final item = StorageDocument(
      ref: ref,
      name: staged.uri.pathSegments.last,
      size: await staged.length(),
      sentAt: DateTime.utc(2026),
    );
    documents[ref] = item;
    return StorageSendReceipt(null, Future.value(item), alreadyConfirmed: item);
  }

  @override
  Future<StorageDocument> inspectDocument(
    StorageDocumentRef ref, {
    bool includeNonstandardName = false,
  }) async {
    return documents[ref]!;
  }

  @override
  Future<File> downloadDocument(
    StorageDocumentRef ref, {
    bool includeNonstandardName = false,
  }) async {
    return files[ref]!;
  }

  @override
  Future<void> releaseDownloadedDocument(StorageDocumentRef ref) async {
    expect(documents.containsKey(ref), isTrue);
    releases++;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
