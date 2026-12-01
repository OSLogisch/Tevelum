@TestOn('linux')
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:tevelum/adapters/platform/device_secret_store.dart';
import 'package:tevelum/adapters/sqlite/catalog_repository.dart';
import 'package:tevelum/services/local_catalog.dart';
import 'package:tevelum/services/local_vault.dart';
import 'package:tevelum/services/storage_transport.dart';
import 'package:tevelum/services/telegram_restore_jobs.dart';
import 'package:tevelum/services/vault_operation_credential.dart';
import 'package:tevelum/services/vault_quick_access.dart';
import 'package:tvl_core/tvl_core.dart';

void main() {
  Matcher failsWith(TvlErrorCode code) =>
      throwsA(isA<TvlException>().having((error) => error.code, 'code', code));

  test(
    'device access opens the selected vault and expires after password rotation',
    () async {
      final root = await Directory.systemTemp.createTemp();
      addTearDown(() => root.delete(recursive: true));
      final vault = LocalVault(directory: () async => root);
      await vault.create((await vault.prepare('original passphrase')).wrapper);
      final original = await LocalCatalog.unlock(vault, 'original passphrase');
      try {
        await original.createFolder('Vorhandener Ordner');
      } finally {
        await original.close();
      }
      final secrets = _Secrets();
      final access = VaultQuickAccess(vault, secrets: secrets);

      expect(await access.enabled(), isFalse);
      await expectLater(
        access.enable('incorrect passphrase'),
        failsWith(TvlErrorCode.authenticationFailed),
      );
      expect(secrets.records, isEmpty);
      await access.enable('original passphrase');
      final catalog = await LocalCatalog.unlockWithDeviceProtection(
        vault,
        access,
      );
      try {
        expect(
          (await catalog.children(CatalogItemKind.folder)).single.name,
          'Vorhandener Ordner',
        );
      } finally {
        await catalog.close();
      }
      expect(await access.enabled(), isTrue);
      expect(secrets.records.values.single.length, 124);

      final credential = (await VaultOperationCredential.device(access))!;
      addTearDown(credential.dispose);
      const topic = (scope: (accountId: 7, chatId: -42), topicId: 2);
      final jobs = TelegramRestoreJobs(vault, _NoNetwork());
      expect(
        (await jobs.cachedPage(topic: topic, credential: credential)).items,
        isEmpty,
      );

      final second = LocalVault(
        directory: () async => Directory('${root.path}/second'),
      );
      await second.create((await second.prepare('second passphrase')).wrapper);
      await expectLater(
        LocalCatalog.unlockWithDeviceProtection(second, access),
        failsWith(TvlErrorCode.conflict),
      );

      await vault.changePassword(
        'original passphrase',
        'replacement passphrase',
      );
      await expectLater(
        LocalCatalog.unlockWithDeviceProtection(vault, access),
        failsWith(TvlErrorCode.conflict),
      );
      expect(await VaultOperationCredential.device(access), isNull);
      await expectLater(
        jobs.cachedPage(topic: topic, credential: credential),
        failsWith(TvlErrorCode.conflict),
      );
      credential.dispose();
      await expectLater(
        jobs.cachedPage(topic: topic, credential: credential),
        throwsStateError,
      );
      await access.disable();
      expect(await access.enabled(), isFalse);
      expect(secrets.records, isEmpty);
      await expectLater(
        LocalCatalog.unlockWithDeviceProtection(vault, access),
        failsWith(TvlErrorCode.ioFailure),
      );
    },
  );
}

final class _Secrets implements DeviceSecretStore {
  final records = <DeviceSecretId, Uint8List>{};

  @override
  Future<Uint8List?> read(DeviceSecretId id) async {
    final bytes = records[id];
    return bytes == null ? null : Uint8List.fromList(bytes);
  }

  @override
  Future<void> write(
    DeviceSecretId id,
    Uint8List value, {
    required DeviceSecretAccess access,
  }) async {
    expect(id.namespace, DeviceSecretNamespace.vaultQuickAccess);
    expect(access, DeviceSecretAccess.userPresence);
    records[id] = Uint8List.fromList(value);
  }

  @override
  Future<void> delete(DeviceSecretId id) async => records.remove(id);
}

final class _NoNetwork implements StorageTransport {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
