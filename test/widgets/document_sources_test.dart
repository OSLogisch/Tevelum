import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tevelum/adapters/platform/document_sources.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('uses the same document lease for an iOS photo selection', () async {
    const channel = MethodChannel('app.tevelum/document_sources');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final calls = <String>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      return switch (call.method) {
        'pickPhoto' => [
          {'token': 'photo-token', 'size': 3, 'name': 'Bild.heic'},
        ],
        _ => null,
      };
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    final photo = await const NativeDocumentSources().pickPhoto();
    expect(photo?.name, 'Bild.heic');
    expect(photo?.size, 3);
    await photo!.close();
    expect(calls, ['pickPhoto', 'close']);
  });
}
