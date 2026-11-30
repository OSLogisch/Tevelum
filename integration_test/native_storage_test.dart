import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:tevelum/adapters/platform/device_secret_store.dart';
import 'package:tevelum/adapters/platform/native_telegram_storage.dart';
import 'package:tevelum/adapters/telegram/telegram_profile_store.dart';
import 'package:tevelum/adapters/telegram/tdlib_client.dart';
import 'package:tevelum/adapters/telegram/telegram_auth_controller.dart';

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

  testWidgets(
    'native iOS profile completes the simulated production login',
    (_) async {
      final profiles = TelegramProfileStore(
        secrets: store,
        directories: directories,
      );
      final profileId = profiles.newProfileId();
      const phone = '+12025550100';
      final wire = _PhoneAuthWire(phone);
      final auth = TelegramAuthController(
        profiles: profiles,
        createClient: () => TdlibClient(() => wire),
        systemLanguageCode: 'de',
        deviceModel: 'Synthetic iOS fixture',
        appVersion: '0.0.0',
      );
      try {
        await profiles.configure(
          profileId,
          apiId: 1,
          apiHash: '00000000000000000000000000000000',
        );
        Future<void> advance(
          Future<void> Function() action,
          TelegramAuthStep step,
        ) async {
          final next = auth.states.firstWhere((state) => state.step == step);
          await action();
          await next.timeout(const Duration(seconds: 10));
        }

        await advance(() => auth.start(profileId), TelegramAuthStep.phone);
        await advance(
          () => auth.submitPhone('+1 (202) 555-0100'),
          TelegramAuthStep.emailAddress,
        );
        await advance(
          () => auth.submitEmailAddress('login@example.invalid'),
          TelegramAuthStep.emailCode,
        );
        await advance(
          () => auth.submitEmailCode('123456'),
          TelegramAuthStep.code,
        );
        await advance(
          () => auth.submitCode('654321'),
          TelegramAuthStep.password,
        );
        await advance(
          () => auth.submitPassword('synthetic password'),
          TelegramAuthStep.ready,
        );
        expect(auth.state.accountId, 42);
        expect(wire.phoneRequests, 1);
      } finally {
        await auth.dispose();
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

// Exercises the Dart request lifecycle on an actual iOS engine and native
// profile. This fixture does not contact Telegram or need API credentials.
final class _PhoneAuthWire implements TdlibWire {
  _PhoneAuthWire(this.phone);
  final String phone;
  int phoneRequests = 0;
  final _events = StreamController<TdlibJson>.broadcast();

  @override
  Stream<TdlibJson> get messages => _events.stream;

  void _auth(String step) => _events.add({
    '@type': 'updateAuthorizationState',
    'authorization_state': {'@type': 'authorizationState$step'},
  });

  @override
  Future<void> start() async => _auth('WaitTdlibParameters');

  @override
  void send(TdlibJson request) {
    switch (request['@type']) {
      case 'setTdlibParameters':
        expect(request['use_test_dc'], isFalse);
        _auth('WaitPhoneNumber');
      case 'setAuthenticationPhoneNumber':
        expect(request['phone_number'], phone);
        expect(request['settings'], isNull);
        phoneRequests++;
        _auth('WaitEmailAddress');
      case 'setAuthenticationEmailAddress':
        expect(request['email_address'], 'login@example.invalid');
        _auth('WaitEmailCode');
      case 'checkAuthenticationEmailCode':
        expect(request['code'], {
          '@type': 'emailAddressAuthenticationCode',
          'code': '123456',
        });
        _auth('WaitCode');
      case 'checkAuthenticationCode':
        expect(request['code'], '654321');
        _auth('WaitPassword');
      case 'checkAuthenticationPassword':
        expect(request['password'], 'synthetic password');
        _auth('Ready');
      case 'getMe':
        _events.add({'@type': 'user', 'id': 42, '@extra': request['@extra']});
        return;
      case 'close':
        _auth('Closed');
        unawaited(_events.close());
        return;
      default:
        throw StateError('Unexpected test request');
    }
    _events.add({'@type': 'ok', '@extra': request['@extra']});
  }
}
