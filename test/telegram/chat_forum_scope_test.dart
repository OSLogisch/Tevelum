import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tevelum/adapters/telegram/tdlib_client.dart';
import 'package:tevelum/adapters/telegram/tdlib_text_chats.dart';

const _chat = -123;
const _topic = 5;

TdlibJson _topicInfo(int id, String name, {bool closed = false}) => {
  '@type': 'forumTopic',
  'info': {
    '@type': 'forumTopicInfo',
    'chat_id': _chat,
    'forum_topic_id': id,
    'name': name,
    'is_closed': closed,
  },
};

TdlibJson _message(int id, int topic, {TdlibJson? content}) => {
  '@type': 'message',
  'chat_id': _chat,
  'id': id,
  'is_outgoing': false,
  'topic_id': {'@type': 'messageTopicForum', 'forum_topic_id': topic},
  'content':
      content ??
      {
        '@type': 'messageText',
        'text': {'text': 'Hallo'},
      },
};

final class _ForumClient extends TdlibClient {
  _ForumClient() : super(() => throw UnimplementedError());

  final requests = <TdlibJson>[];
  bool closed = false;
  int messageTopic = _topic;

  @override
  Future<TdlibJson> request(
    TdlibJson request, {
    Duration timeout = const Duration(seconds: 30),
  }) async {
    requests.add(request);
    return switch (request['@type']) {
      'getChat' => {
        '@type': 'chat',
        'id': _chat,
        'type': {
          '@type': 'chatTypeSupergroup',
          'supergroup_id': 123,
          'is_channel': false,
        },
      },
      'getSupergroup' => {'@type': 'supergroup', 'is_forum': true},
      'getForumTopics' => {
        '@type': 'forumTopics',
        'topics': [_topicInfo(8, '_backend'), _topicInfo(_topic, 'Austausch')],
      },
      'getForumTopic' => _topicInfo(_topic, 'Austausch', closed: closed),
      'getForumTopicHistory' => {
        '@type': 'messages',
        'messages': switch (request['from_message_id']) {
          90 => [
            _message(90, _topic),
            _message(79, 7),
            {..._message(77, _topic), 'chat_id': -124},
            _message(80, _topic, content: {'@type': 'messageVideo'}),
          ],
          80 => [_message(80, _topic), _message(70, _topic)],
          70 => [_message(70, _topic)],
          _ => [
            _message(90, _topic),
            _message(91, 7),
            _message(
              92,
              _topic,
              content: {
                '@type': 'messageDocument',
                'caption': {'text': ''},
                'document': {
                  'file_name': '06ef05a0c71a4f31ab2c3d48c9ff874e.tvlm',
                  'document': {
                    'id': 222,
                    'size': 100,
                    'local': {'can_be_downloaded': true},
                  },
                },
              },
            ),
          ],
        },
      },
      'getMessage' => _message(90, messageTopic),
      'getMessageProperties' => {
        '@type': 'messageProperties',
        'can_be_replied': true,
      },
      'sendMessage' || 'viewMessages' => {'@type': 'ok'},
      _ => throw StateError('Unexpected TDLib request'),
    };
  }
}

void main() {
  late _ForumClient client;
  late TdlibTextChats chats;
  late bool allowForum;

  setUp(() {
    client = _ForumClient();
    allowForum = true;
    chats = TdlibTextChats(
      client,
      isReady: () => true,
      mayUseForum: (_) async => allowForum,
      mediaCache: Directory.systemTemp,
    );
  });

  test('the selected storage forum never lists messaging topics', () async {
    allowForum = false;
    await expectLater(chats.forumTopics(_chat), throwsStateError);
    await expectLater(chats.history(_chat), throwsStateError);
    await expectLater(chats.send(_chat, 'Hallo'), throwsStateError);
    expect(
      client.requests.any(
        (r) => [
          'getForumTopics',
          'getChatHistory',
          'sendMessage',
        ].contains(r['@type']),
      ),
      isFalse,
    );
  });

  test(
    'topic history hides other topics and Tevelum storage artifacts',
    () async {
      final topics = await chats.forumTopics(_chat);
      expect(topics.single.title, 'Austausch');
      final messages = await chats.forTopic(topics.single).history(_chat);
      expect(messages.messages.single.id, 90);
      expect(messages.next, 90);
      expect(
        client.requests.singleWhere(
          (r) => r['@type'] == 'getForumTopicHistory',
        ),
        containsPair('forum_topic_id', _topic),
      );
    },
  );

  test(
    'earlier history advances through hidden messages without duplicates',
    () async {
      final topic = chats.forTopic((await chats.forumTopics(_chat)).single);
      final latest = await topic.history(_chat);
      final hidden = await topic.history(_chat, before: latest.next);
      expect(hidden.messages, isEmpty);
      expect(hidden.next, 80);
      final older = await topic.history(_chat, before: hidden.next);
      expect(older.messages.map((message) => message.id), [70]);
      final finished = await topic.history(_chat, before: older.next);
      expect(finished.messages, isEmpty);
      expect(finished.next, isNull);
      expect(
        client.requests
            .where((r) => r['@type'] == 'getForumTopicHistory')
            .map(
              (r) => (topic: r['forum_topic_id'], before: r['from_message_id']),
            ),
        [
          (topic: _topic, before: 0),
          (topic: _topic, before: 90),
          (topic: _topic, before: 80),
          (topic: _topic, before: 70),
        ],
      );
    },
  );

  test(
    'writes respect the active topic, its closed state and read scope',
    () async {
      final topic = chats.forTopic((await chats.forumTopics(_chat)).single);
      client.messageTopic = 7;
      expect(
        await topic.markVisibleIncoming(_chat, [90], isVisible: (_) => true),
        isEmpty,
      );
      await expectLater(
        topic.send(_chat, 'Antwort', replyTo: 90),
        throwsStateError,
      );
      client.closed = true;
      await expectLater(topic.send(_chat, 'Hallo'), throwsStateError);
      expect(
        client.requests.any(
          (r) => ['sendMessage', 'viewMessages'].contains(r['@type']),
        ),
        isFalse,
      );
      client.closed = false;
      await topic.send(_chat, 'Hallo');
      expect(
        client.requests.singleWhere(
          (r) => r['@type'] == 'sendMessage',
        )['topic_id'],
        {'@type': 'messageTopicForum', 'forum_topic_id': _topic},
      );
    },
  );
}
