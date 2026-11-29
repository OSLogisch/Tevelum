import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:tevelum/adapters/platform/document_sources.dart';
import 'package:tevelum/adapters/telegram/tdlib_client.dart';
import 'package:tevelum/adapters/telegram/telegram_document_outbox.dart';

const _payload = [4, 9, 1, 2];
const _chat = -7;
const _topic = 8;

final class _Source implements DocumentSource {
  int _offset = 0;

  @override
  String get name => 'Beleg.pdf';

  @override
  int get size => _payload.length;

  @override
  Future<Uint8List> read(int maxBytes) async {
    final bytes = _payload.skip(_offset).take(maxBytes).toList();
    _offset += bytes.length;
    return Uint8List.fromList(bytes);
  }

  @override
  Future<void> rewind() async => _offset = 0;

  @override
  Future<void> close() async {}
}

final class _Client extends TdlibClient {
  _Client() : super(() => throw UnimplementedError());

  final events = StreamController<TdlibJson>.broadcast();
  final calls = <TdlibJson>[];
  bool ambiguous = false;
  File? source;

  @override
  Stream<TdlibJson> get updates => events.stream;

  TdlibJson message(File path, int id, {bool pending = true}) => {
    '@type': 'message',
    'chat_id': _chat,
    'id': id,
    'topic_id': {'@type': 'messageTopicForum', 'forum_topic_id': _topic},
    'is_outgoing': true,
    if (pending) 'sending_state': {'@type': 'messageSendingStatePending'},
    'content': {
      '@type': 'messageDocument',
      'document': {
        'file_name': 'Beleg.pdf',
        'document': {
          'size': _payload.length,
          'local': {'path': path.path},
        },
      },
    },
  };

  @override
  Future<TdlibJson> request(
    TdlibJson request, {
    Duration timeout = const Duration(seconds: 30),
  }) async {
    calls.add(request);
    final content = request['input_message_content'] as TdlibJson;
    final document = content['document'] as TdlibJson;
    final input = document['document'] as TdlibJson;
    final file = source = File(input['path'] as String);
    expect(await file.readAsBytes(), _payload);
    if (ambiguous) throw TimeoutException('Simulated uncertain response');
    return message(file, 73);
  }
}

Future<TelegramDocumentSendResult> _send(
  TelegramDocumentOutbox outbox, {
  bool Function()? active,
  Future<void> Function()? verify,
}) => outbox.send(
  chat: _chat,
  topic: _topic,
  source: _Source(),
  active: active ?? () => true,
  verifyTarget: verify ?? () async {},
  availableBytes: () async => 16,
);

Future<void> _expectRemoved(File file) async {
  for (var attempt = 0; attempt < 50; attempt++) {
    if (!await file.exists()) return;
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  fail('The terminal update did not release the staged file.');
}

void main() {
  late Directory profile;
  late _Client client;
  late TelegramDocumentOutbox outbox;

  setUp(() async {
    profile = await Directory.systemTemp.createTemp('tevelum-chat-outbox-');
    client = _Client();
    outbox = TelegramDocumentOutbox(client, profile);
    addTearDown(() => profile.delete(recursive: true));
    addTearDown(client.events.close);
  });

  test(
    'an accepted send keeps its source until a matching terminal update',
    () async {
      expect(await _send(outbox), TelegramDocumentSendResult.pending);
      final source = client.source!;
      expect(await source.exists(), isTrue);
      await expectLater(
        _send(outbox),
        throwsA(isA<TelegramDocumentSendPending>()),
      );
      expect(client.calls.single['topic_id'], {
        '@type': 'messageTopicForum',
        'forum_topic_id': _topic,
      });
      client.events.add({
        '@type': 'updateMessageSendSucceeded',
        'old_message_id': 73,
        'message': client.message(source, 91, pending: false),
      });
      await _expectRemoved(source);
    },
  );

  test(
    'an ambiguous send rebinds by file path after process restart',
    () async {
      client.ambiguous = true;
      expect(await _send(outbox), TelegramDocumentSendResult.uncertain);
      final source = client.source!;
      expect(await source.exists(), isTrue);
      final restoredClient = _Client();
      final restarted = TelegramDocumentOutbox(restoredClient, profile);
      addTearDown(restoredClient.events.close);
      await expectLater(
        _send(restarted),
        throwsA(isA<TelegramDocumentSendPending>()),
      );
      expect(restoredClient.calls, isEmpty);
      restoredClient.events.add({
        '@type': 'updateNewMessage',
        'message': restoredClient.message(source, 255),
      });
      restoredClient.events.add({
        '@type': 'updateMessageSendSucceeded',
        'old_message_id': 255,
        'message': restoredClient.message(
          File('/different/path'),
          900,
          pending: false,
        ),
      });
      await _expectRemoved(source);
      expect(restoredClient.calls, isEmpty);
    },
  );

  test('cancellation before dispatch never writes to Telegram', () async {
    var active = true;
    await expectLater(
      _send(outbox, active: () => active, verify: () async => active = false),
      throwsStateError,
    );
    expect(client.calls, isEmpty);
    expect(await profile.list().toList(), isEmpty);
  });
}
