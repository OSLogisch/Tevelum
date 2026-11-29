import 'tdlib_client.dart';

typedef TelegramTextChat = ({int id, String title, int unread});
typedef TelegramTextMessage = ({int id, String text, bool outgoing});

/// The text-only subset supported by the messaging prototype.
final class TdlibTextChats {
  TdlibTextChats(this._client, {required bool Function() isReady})
    : _isReady = isReady;

  final TdlibClient _client;
  final bool Function() _isReady;

  Stream<TdlibJson> get updates => _client.updates.where((_) => _isReady());

  Future<TdlibJson> _request(TdlibJson request) async {
    if (!_isReady()) throw StateError('Telegram session is not ready.');
    final result = await _client.request(request);
    if (!_isReady()) throw StateError('Telegram session changed.');
    return result;
  }

  Future<List<TelegramTextChat>> list() async {
    const limit = 50;
    final result = await _request({'@type': 'getChats', 'limit': limit});
    final available = result['chat_ids'] as List;
    if (available.length < limit) {
      try {
        await _request({
          '@type': 'loadChats',
          'limit': limit - available.length,
        });
      } on TdlibRequestError catch (error) {
        if (error.code != 404) rethrow;
      }
    }
    final chats = await _request({'@type': 'getChats', 'limit': limit});
    final people = await Future.wait(
      (chats['chat_ids'] as List).whereType<int>().map(_supportedChat),
    );
    return people.whereType<TelegramTextChat>().toList();
  }

  Future<TelegramTextChat?> _supportedChat(int chatId) async {
    final chat = await _request({'@type': 'getChat', 'chat_id': chatId});
    final type = chat['type'];
    if (type is! TdlibJson) return null;
    switch (type['@type']) {
      case 'chatTypePrivate':
        final user = await _request({
          '@type': 'getUser',
          'user_id': type['user_id'],
        });
        final userType = user['type'];
        if (userType is! TdlibJson || userType['@type'] != 'userTypeRegular') {
          return null;
        }
      case 'chatTypeBasicGroup':
        break;
      case 'chatTypeSupergroup' when type['is_channel'] == false:
        final group = await _request({
          '@type': 'getSupergroup',
          'supergroup_id': type['supergroup_id'],
        });
        if (group['is_forum'] != false ||
            group['is_direct_messages_group'] == true ||
            group['restriction_info'] != null) {
          return null;
        }
      default:
        return null;
    }
    return (
      id: chatId,
      title: (chat['title'] as String?) ?? '',
      unread: (chat['unread_count'] as int?) ?? 0,
    );
  }

  Future<void> open(int chatId) async {
    if (await _supportedChat(chatId) == null) {
      throw StateError('Unsupported chat type.');
    }
    await _request({'@type': 'openChat', 'chat_id': chatId});
  }

  Future<void> close(int chatId) async {
    if (!_isReady()) return;
    await _request({'@type': 'closeChat', 'chat_id': chatId});
  }

  Future<List<TelegramTextMessage>> history(int chatId) async {
    final response = await _request({
      '@type': 'getChatHistory',
      'chat_id': chatId,
      'from_message_id': 0,
      'offset': 0,
      'limit': 40,
      'only_local': false,
    });
    return (response['messages'] as List)
        .map(readMessage)
        .whereType<TelegramTextMessage>()
        .toList();
  }

  static TelegramTextMessage? readMessage(Object? value) {
    if (value is! TdlibJson ||
        value['self_destruct_type'] != null ||
        value['ephemeral_content'] != null ||
        value['topic_id'] != null ||
        value['restriction_info'] != null ||
        (value['auto_delete_in'] as num? ?? 0) > 0 ||
        (value['paid_message_star_count'] as int? ?? 0) > 0) {
      return null;
    }
    final content = value['content'];
    final text = content is TdlibJson && content['@type'] == 'messageText'
        ? content['text']
        : null;
    if (text is! TdlibJson || text['text'] is! String || value['id'] is! int) {
      return null;
    }
    return (
      id: value['id'] as int,
      text: text['text'] as String,
      outgoing: value['is_outgoing'] == true,
    );
  }

  Future<void> markRead(int chatId, int messageId) async {
    await _request({
      '@type': 'viewMessages',
      'chat_id': chatId,
      'message_ids': [messageId],
      'source': {'@type': 'messageSourceChatHistory'},
      'force_read': false,
    });
  }

  Future<void> typing(int chatId, bool active) async {
    await _request({
      '@type': 'sendChatAction',
      'chat_id': chatId,
      'business_connection_id': '',
      'action': active ? {'@type': 'chatActionTyping'} : null,
    });
  }

  Future<void> send(int chatId, String text) async {
    await _request({
      '@type': 'sendMessage',
      'chat_id': chatId,
      'input_message_content': {
        '@type': 'inputMessageText',
        'text': {'@type': 'formattedText', 'text': text, 'entities': []},
        'clear_draft': false,
      },
    });
  }
}
