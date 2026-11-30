import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tevelum/adapters/platform/device_secret_store.dart';
import 'package:tevelum/adapters/platform/native_telegram_storage.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = 'app.tevelum/private_storage';
  const codec = StandardMethodCodec();
  const store = NativeDeviceSecretStore();
  const key = DeviceSecretId(
    DeviceSecretNamespace.telegramProfile,
    '11111111111111111111111111111111',
  );
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  tearDown(() => messenger.setMockMessageHandler(channel, null));

  test('missing native Keychain entry decodes as null', () async {
    messenger.setMockMessageHandler(
      channel,
      (_) async => codec.encodeSuccessEnvelope(null).asUnmodifiableView(),
    );
    expect(await store.read(key), isNull);
  });

  test('returns owned bytes from a read-only engine response', () async {
    final envelope = codec.encodeSuccessEnvelope(Uint8List.fromList([1, 2, 3]));
    messenger.setMockMessageHandler(
      channel,
      (_) async => envelope.asUnmodifiableView(),
    );
    final result = (await store.read(key))!;
    expect(result, [1, 2, 3]);
    result.fillRange(0, result.length, 0);
    expect(result, [0, 0, 0]);
    expect(codec.decodeEnvelope(envelope), [1, 2, 3]);
  });
}
