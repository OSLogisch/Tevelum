import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:tevelum/adapters/platform/device_secret_store.dart';
import 'package:tevelum/adapters/platform/native_telegram_storage.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const phase = String.fromEnvironment('TEVELUM_NATIVE_RESTART_PHASE');
  const probe = String.fromEnvironment('TEVELUM_NATIVE_RESTART_PROBE');

  testWidgets(
    'native storage through two separate app processes',
    (_) async {
      if (!RegExp(r'^f347[0-9a-f]{28}$').hasMatch(probe) ||
          (phase != 'seed' && phase != 'verify')) {
        fail('Provide a synthetic restart probe and a valid phase.');
      }
      const store = NativeDeviceSecretStore();
      const id = DeviceSecretId(DeviceSecretNamespace.vaultQuickAccess, probe);
      final fixture = Uint8List.fromList([
        for (var i = 0; i < probe.length; i += 2)
          int.parse(probe.substring(i, i + 2), radix: 16),
        ...List.filled(16, 0x5a),
      ]);
      final existing = await store.read(id);
      try {
        if (phase == 'seed') {
          if (existing != null)
            fail('The synthetic restart probe already exists.');
          await store.write(
            id,
            fixture,
            access: DeviceSecretAccess.deviceBound,
          );
        } else {
          // A mismatched record could belong to a different operation.
          // Do not update it or include its contents in the test output.
          if (!listEquals(existing, fixture))
            fail('The native restart probe could not be verified.');
          await store.delete(id);
          expect(await store.read(id) == null, isTrue);
        }
      } finally {
        existing?.fillRange(0, existing.length, 0);
        fixture.fillRange(0, fixture.length, 0);
      }
    },
    skip: phase.isEmpty && probe.isEmpty,
  );
}
