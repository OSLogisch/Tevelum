import 'dart:io';
import 'dart:typed_data';

import 'tdlib_client.dart';

typedef TelegramTextChat = ({int id, String title, int unread, bool protected});
typedef TelegramChatMessage = ({
  int id,
  String text,
  bool outgoing,
  bool hasPhoto,
});

/// The ordinary chat subset supported by the messaging prototype.
final class TdlibTextChats {
  TdlibTextChats(
    this._client, {
    required bool Function() isReady,
    required Directory mediaCache,
  }) : _isReady = isReady,
       _mediaCache = mediaCache;

  static const _maxPhotoBytes = 8 * 1024 * 1024;
  static const maxPhotoSide = 1600;

  final TdlibClient _client;
  final Directory _mediaCache;
  final bool Function() _isReady;
  int? _pendingPhotoFile;

  Stream<TdlibJson> get updates => _client.updates.where((_) => _isReady());

  Future<TdlibJson> _request(
    TdlibJson request, {
    Duration timeout = const Duration(seconds: 30),
  }) async {
    if (!_isReady()) throw StateError('Telegram session is not ready.');
    final result = await _client.request(request, timeout: timeout);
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
      protected: chat['has_protected_content'] == true,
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

  Future<List<TelegramChatMessage>> history(int chatId) async {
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
        .whereType<TelegramChatMessage>()
        .toList();
  }

  static TelegramChatMessage? readMessage(Object? value) {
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
    if (content is! TdlibJson || value['id'] is! int) return null;
    final hasPhoto = _photoFile(content) != null;
    final text = switch (content['@type']) {
      'messageText' => content['text'],
      'messagePhoto' when hasPhoto => content['caption'],
      _ => null,
    };
    if (text is! TdlibJson || text['text'] is! String) return null;
    return (
      id: value['id'] as int,
      text: text['text'] as String,
      outgoing: value['is_outgoing'] == true,
      hasPhoto: hasPhoto,
    );
  }

  static ({int id, int bytes})? _photoFile(TdlibJson content) {
    if (content['@type'] != 'messagePhoto' ||
        content['is_secret'] != false ||
        content['has_spoiler'] != false ||
        content['video'] != null) {
      return null;
    }
    final photo = content['photo'];
    final sizes = photo is TdlibJson ? photo['sizes'] : null;
    if (sizes is! List) return null;

    ({int id, int bytes})? best;
    var largestArea = 0;
    for (final variant in sizes.whereType<TdlibJson>()) {
      final width = variant['width'];
      final height = variant['height'];
      final file = variant['photo'];
      if (width is! int ||
          height is! int ||
          width <= 0 ||
          height <= 0 ||
          width > maxPhotoSide ||
          height > maxPhotoSide ||
          file is! TdlibJson) {
        continue;
      }
      final id = file['id'];
      final size = file['size'];
      final expectedSize = file['expected_size'];
      final bytes = switch ((size, expectedSize)) {
        (final int size, _) when size > 0 => size,
        (_, final int expectedSize) when expectedSize > 0 => expectedSize,
        _ => null,
      };
      final local = file['local'];
      final area = width * height;
      if (id is int &&
          id > 0 &&
          bytes is int &&
          bytes > 0 &&
          bytes <= _maxPhotoBytes &&
          area > largestArea &&
          local is TdlibJson &&
          (local['can_be_downloaded'] == true ||
              local['is_downloading_completed'] == true)) {
        best = (id: id, bytes: bytes);
        largestArea = area;
      }
    }
    return best;
  }

  Future<({int id, int bytes})> _allowedPhoto(int chatId, int messageId) async {
    final chat = await _supportedChat(chatId);
    if (chat == null || chat.protected) {
      throw StateError('This chat does not allow photo previews.');
    }
    final properties = await _request({
      '@type': 'getMessageProperties',
      'chat_id': chatId,
      'message_id': messageId,
    });
    if (properties['@type'] != 'messageProperties' ||
        properties['can_be_saved'] != true ||
        properties['has_protected_content_by_current_user'] != false ||
        properties['has_protected_content_by_other_user'] != false) {
      throw StateError('This photo does not allow previews.');
    }
    final message = await _request({
      '@type': 'getMessage',
      'chat_id': chatId,
      'message_id': messageId,
    });
    final parsed = readMessage(message);
    final content = message['content'];
    if (message['chat_id'] == chatId &&
        parsed?.id == messageId &&
        parsed?.hasPhoto == true &&
        content is TdlibJson) {
      final file = _photoFile(content);
      if (file != null) return file;
    }
    throw StateError('This photo is no longer available.');
  }

  Future<Uint8List> previewPhoto(
    int chatId,
    int messageId, {
    required bool Function() isViewing,
  }) async {
    final selected = await _allowedPhoto(chatId, messageId);
    if (!isViewing() || _pendingPhotoFile != null) {
      throw StateError('The photo preview is no longer active.');
    }
    _pendingPhotoFile = selected.id;
    final TdlibJson file;
    try {
      file = await _request({
        '@type': 'downloadFile',
        'file_id': selected.id,
        'priority': 16,
        'offset': 0,
        'limit': _maxPhotoBytes,
        'synchronous': true,
      }, timeout: const Duration(minutes: 2));
    } finally {
      _pendingPhotoFile = null;
    }
    if (!isViewing()) throw StateError('The photo preview was closed.');
    final local = file['local'];
    final path = local is TdlibJson ? local['path'] : null;
    if (file['@type'] != 'file' ||
        file['id'] != selected.id ||
        local is! TdlibJson ||
        local['is_downloading_completed'] != true ||
        path is! String ||
        path.isEmpty ||
        await FileSystemEntity.type(path, followLinks: false) !=
            FileSystemEntityType.file) {
      throw StateError('Telegram did not finish downloading this photo.');
    }
    final root = await _mediaCache.resolveSymbolicLinks();
    final resolved = await File(path).resolveSymbolicLinks();
    final size = file['size'];
    if (!resolved.startsWith('$root${Platform.pathSeparator}') ||
        size is! int ||
        size <= 0 ||
        size > _maxPhotoBytes ||
        await _allowedPhoto(chatId, messageId) !=
            (id: selected.id, bytes: size)) {
      throw StateError('This photo is outside the active media scope.');
    }
    final handle = await File(resolved).open();
    try {
      if (await handle.length() != size) {
        throw StateError('The downloaded photo length changed.');
      }
      final bytes = await handle.read(size);
      if (!_isReady() || !isViewing() || bytes.length != size) {
        bytes.fillRange(0, bytes.length, 0);
        throw StateError('The photo is no longer available in this session.');
      }
      return bytes;
    } finally {
      await handle.close();
    }
  }

  Future<void> cancelPhotoPreview() async {
    final fileId = _pendingPhotoFile;
    if (fileId == null || !_isReady()) return;
    try {
      await _request({
        '@type': 'cancelDownloadFile',
        'file_id': fileId,
        'only_if_pending': false,
      });
    } on Object {
      // The preview has already been abandoned by the user.
    }
  }

  Future<void> photoOpened(int chatId, int messageId) async {
    await _request({
      '@type': 'openMessageContent',
      'chat_id': chatId,
      'message_id': messageId,
    });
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
