import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tevelum/adapters/platform/document_sources.dart';
import 'package:tvl_core/tvl_core.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('app.tevelum/document_sources');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test(
    'reads selected documents in bounded chunks with an opaque lease',
    () async {
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return switch (call.method) {
          'pickSources' => [
            {'token': 'lease', 'name': 'fixture.bin', 'size': 4},
          ],
          'read' => Uint8List.fromList([1, 2]),
          _ => null,
        };
      });
      final source = (await const AndroidDocumentSources().pick(
        multiple: false,
      )).single;
      expect(source.name, 'fixture.bin');
      expect(source.size, 4);
      await expectLater(
        source.read(TvlRecords.maxPlaintextBytes + 1),
        throwsRangeError,
      );
      expect(await source.read(2), [1, 2]);
      await expectLater(source.read(1), throwsA(isA<TvlException>()));
      await source.rewind();
      await source.close();
      expect(calls.map((call) => call.method), [
        'pickSources',
        'read',
        'read',
        'rewind',
        'close',
      ]);
      for (final call in calls.skip(1)) {
        expect(call.arguments['token'], 'lease');
        expect(call.arguments.containsKey('uri'), isFalse);
      }
    },
  );
  test(
    'preflights the private cache and exports only on explicit request',
    () async {
      const picker = NativeDocumentSources();
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return call.method == 'cacheAvailableBytes' ? 123456 : false;
      });
      expect(await picker.availableCacheBytes(), 123456);
      expect(calls.single.method, 'cacheAvailableBytes');
      expect(await picker.export(['/tmp/staged.tvlm']), isFalse);
      expect(calls.last.method, 'exportFiles');
      expect(calls.last.arguments['paths'], ['/tmp/staged.tvlm']);
      expect(calls.last.arguments.containsKey('restoredBatch'), isFalse);
      const batch = [
        '/tmp/tvl-stage-telegram-a/test.bin',
        '/tmp/tvl-stage-telegram-b/test.bin',
      ];
      expect(await picker.export(batch, restoredBatch: true), isFalse);
      expect(calls.last.arguments, {'paths': batch, 'restoredBatch': true});
    },
  );
}
