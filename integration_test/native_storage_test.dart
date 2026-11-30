import 'dart:io';
import 'dart:math';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:tevelum/adapters/platform/device_secret_store.dart';
import 'package:tevelum/adapters/platform/native_telegram_storage.dart';
import 'package:tevelum/adapters/telegram/telegram_profile_store.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const store = NativeDeviceSecretStore();
  const directories = NativeTelegramSessionDirectories();
  final random = Random.secure();

  String id() => List.generate(
    16,
    (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();

  testWidgets(
    'native protected records round-trip and unsupported presence fails closed',
    (_) async {
      final key = DeviceSecretId(DeviceSecretNamespace.telegramDatabase, id());
      final fixture = Uint8List.fromList(
        List.generate(32, (_) => random.nextInt(256)),
      );
      try {
        expect(await store.read(key), isNull);
        await store.write(key, fixture, access: DeviceSecretAccess.deviceBound);
        expect(await const NativeDeviceSecretStore().read(key), fixture);
        await expectLater(
          store.write(
            key,
            Uint8List(32),
            access: DeviceSecretAccess.userPresence,
          ),
          throwsA(isA<DeviceSecretStoreException>()),
        );
        expect(await store.read(key), fixture);
      } finally {
        fixture.fillRange(0, fixture.length, 0);
        await store.delete(key);
      }
      expect(await store.read(key), isNull);
    },
  );

  testWidgets(
    'fresh native Telegram profile opens and reopens its database key',
    (_) async {
      final profiles = TelegramProfileStore(
        secrets: store,
        directories: directories,
      );
      final profileId = profiles.newProfileId();
      expect(await profiles.getProfile(profileId), isNull);
      await profiles.configure(
        profileId,
        apiId: 1,
        apiHash: '00000000000000000000000000000000',
      );
      Uint8List? key;
      try {
        final first = await profiles.openSession(profileId);
        try {
          key = Uint8List.fromList(first.databaseKey);
          expect(await Directory(first.databaseDirectory).exists(), isTrue);
        } finally {
          await first.close();
        }
        final reopened = await profiles.openSession(profileId);
        try {
          expect(reopened.databaseKey, key);
        } finally {
          await reopened.close();
        }
      } finally {
        if (key != null) key.fillRange(0, key.length, 0);
        await profiles.removeLocalSession(profileId, forgetConfiguration: true);
      }
    },
  );

  testWidgets('native directory lease excludes a second owner and reopens', (
    _,
  ) async {
    final profile = id();
    final first = await directories.acquire(profile);
    try {
      expect(await first.hasSessionData(), isFalse);
      await expectLater(
        directories.acquire(profile),
        throwsA(
          isA<TelegramProfileException>().having(
            (error) => error.code,
            'code',
            TelegramProfileError.sessionInUse,
          ),
        ),
      );
      await first.prepare();
      final file = File(
        '${first.databaseDirectory}${Platform.pathSeparator}probe',
      );
      await file.writeAsBytes([1], flush: true);
      expect(await first.hasSessionData(), isTrue);
    } finally {
      await first.release();
    }
    final reopened = await directories.acquire(profile);
    try {
      expect(reopened.databaseDirectory, first.databaseDirectory);
      expect(await reopened.hasSessionData(), isTrue);
    } finally {
      try {
        await reopened.remove();
      } finally {
        await reopened.release();
      }
    }
  });

  testWidgets('native backup directory supports private precaution writes', (
    _,
  ) async {
    final directory = await nativeBackupDirectory();
    final probe = File(
      '${directory.path}${Platform.pathSeparator}${id()}.probe',
    );
    try {
      await probe.create(exclusive: true);
      await probe.writeAsBytes([1, 2], flush: true);
      expect(await probe.readAsBytes(), [1, 2]);
    } finally {
      if (await probe.exists()) await probe.delete();
    }
  });

  if (Platform.isWindows || Platform.isIOS) {
    testWidgets('native restore scratch is distinct from backup storage', (
      _,
    ) async {
      final directory = await nativeRestoreScratchDirectory();
      final backups = await nativeBackupDirectory();
      expect(directory.isAbsolute, isTrue);
      expect(directory.path != backups.path, isTrue);
      final probe = File(
        '${directory.path}${Platform.pathSeparator}${id()}.probe',
      );
      try {
        await probe.create(exclusive: true);
        await probe.writeAsBytes([2, 1], flush: true);
        expect(await probe.readAsBytes(), [2, 1]);
        expect(
          (await nativeRestoreScratchDirectory()).path == directory.path,
          isTrue,
        );
      } finally {
        if (await probe.exists()) await probe.delete();
      }
    });
  }
}
