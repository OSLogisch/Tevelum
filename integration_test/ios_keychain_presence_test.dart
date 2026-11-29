import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:tevelum/adapters/platform/device_secret_store.dart';
import 'package:tevelum/adapters/platform/native_telegram_storage.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const mode = String.fromEnvironment('TEVELUM_IOS_PRESENCE_PROBE');
  const modes = {'read-then-cancel', 'replace', 'no-passcode'};

  testWidgets(
    'iOS Keychain user-presence policy on a synthetic record',
    (_) async {
      const store = NativeDeviceSecretStore();
      final random = Random.secure();
      final scope = List.generate(
        16,
        (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
      ).join();
      final id = DeviceSecretId(DeviceSecretNamespace.vaultQuickAccess, scope);
      final fixture = Uint8List.fromList(
        List.generate(32, (_) => random.nextInt(256)),
      );
      final replacement = Uint8List.fromList(fixture)..[0] ^= 1;
      final nativeFailure = throwsA(isA<DeviceSecretStoreException>());

      try {
        expect(await store.read(id), isNull);
        if (mode == 'no-passcode') {
          await expectLater(
            store.write(id, fixture, access: DeviceSecretAccess.userPresence),
            nativeFailure,
          );
          expect(await store.read(id), isNull);
          return;
        }

        await store.write(id, fixture, access: DeviceSecretAccess.userPresence);
        await expectLater(
          store.write(id, replacement, access: DeviceSecretAccess.deviceBound),
          nativeFailure,
        );
        await _expectValue(store, id, fixture);
        if (mode == 'replace') {
          await store.write(
            id,
            replacement,
            access: DeviceSecretAccess.userPresence,
          );
          await _expectValue(store, id, replacement);
        } else {
          await expectLater(
            store.read(id),
            throwsA(
              isA<DeviceSecretStoreException>().having(
                (error) => error.code,
                'code',
                DeviceSecretStoreError.unlockCancelled,
              ),
            ),
          );
        }
      } finally {
        fixture.fillRange(0, fixture.length, 0);
        replacement.fillRange(0, replacement.length, 0);
        await store.delete(id);
      }
      expect(await store.read(id), isNull);
    },
    skip: !Platform.isIOS || !modes.contains(mode),
  );
}

Future<void> _expectValue(
  DeviceSecretStore store,
  DeviceSecretId id,
  Uint8List expected,
) async {
  final value = await store.read(id);
  try {
    expect(
      value != null &&
          value.length == expected.length &&
          expected.indexed.every((entry) => value[entry.$1] == entry.$2),
      isTrue,
      reason: 'The Keychain returned an unexpected synthetic record.',
    );
  } finally {
    value?.fillRange(0, value.length, 0);
  }
}
