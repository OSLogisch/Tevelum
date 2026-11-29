import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tevelum/adapters/telegram/tdlib_client.dart';
import 'package:tevelum/adapters/telegram/tdlib_text_chats.dart';

const _chat = -7;
const _message = 24;

final class _ActionClient extends TdlibClient {
  _ActionClient() : super(() => throw UnimplementedError());

  final mutations = <TdlibJson>[];
  int sourceChat = _chat;
  bool permitted = true;
  bool outgoing = true;

  TdlibJson _text() => {
    '@type': 'message',
    'chat_id': sourceChat,
    'id': _message,
    'is_outgoing': outgoing,
    'content': {
      '@type': 'messageText',
      'text': {'text': 'Text'},
    },
  };

  @override
  Future<TdlibJson> request(
    TdlibJson request, {
    Duration timeout = const Duration(seconds: 30),
  }) async {
    switch (request['@type']) {
      case 'getChat':
        return {
          '@type': 'chat',
          'id': _chat,
          'type': {'@type': 'chatTypeBasicGroup'},
        };
      case 'getMessage':
        return _text();
      case 'getMessageProperties':
        return {
          '@type': 'messageProperties',
          'can_be_replied': permitted,
          'can_be_edited': permitted,
          'can_be_deleted_for_self': permitted,
        };
      case 'sendMessage':
      case 'editMessageText':
        mutations.add(request);
        return _text();
      case 'deleteMessages':
        mutations.add(request);
        return {'@type': 'ok'};
      default:
        throw StateError('Unexpected TDLib request');
    }
  }
}

void main() {
  late _ActionClient client;
  late TdlibTextChats chats;

  setUp(() {
    client = _ActionClient();
    chats = TdlibTextChats(
      client,
      isReady: () => true,
      mediaCache: Directory.systemTemp,
    );
  });

  test('reply sends only to the verified message in the active chat', () async {
    client.sourceChat = -98;
    await expectLater(
      chats.send(_chat, 'Antwort', replyTo: _message),
      throwsStateError,
    );
    expect(client.mutations, isEmpty);
    client.sourceChat = _chat;
    await chats.send(_chat, 'Antwort', replyTo: _message);
    expect(client.mutations.single['reply_to'], {
      '@type': 'inputMessageReplyToMessage',
      'message_id': _message,
    });
  });

  test('text edits require an outgoing message and permission', () async {
    client.outgoing = false;
    await expectLater(
      chats.editText(_chat, _message, 'Edit'),
      throwsStateError,
    );
    client.outgoing = true;
    client.permitted = false;
    await expectLater(
      chats.editText(_chat, _message, 'Edit'),
      throwsStateError,
    );
    expect(client.mutations, isEmpty);
    client.permitted = true;
    await chats.editText(_chat, _message, 'Edit');
    expect(client.mutations.single['@type'], 'editMessageText');
  });

  test('delete never removes a message for other members', () async {
    client.permitted = false;
    await expectLater(chats.deleteForSelf(_chat, _message), throwsStateError);
    expect(client.mutations, isEmpty);
    client.permitted = true;
    await chats.deleteForSelf(_chat, _message);
    expect(client.mutations.single, {
      '@type': 'deleteMessages',
      'chat_id': _chat,
      'message_ids': [_message],
      'revoke': false,
    });
  });
}
