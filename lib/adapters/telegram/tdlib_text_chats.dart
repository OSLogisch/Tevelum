import 'dart:io';
import 'dart:typed_data';

import 'package:tvl_core/tvl_core.dart';

import '../platform/document_sources.dart';
import 'tdlib_client.dart';
import 'telegram_document_outbox.dart';

typedef TelegramTextChat = ({
  int id,
  String title,
  int unread,
  bool protected,
  bool forum,
});
typedef TelegramChatTopic = ({
  int chatId,
  int id,
  String title,
  int unread,
  bool closed,
});
typedef TelegramChatMessage = ({
  int id,
  String text,
  bool outgoing,
  bool hasPhoto,
  String? documentName,
  int? replyTo,
});

typedef _MediaFile = ({int id, int bytes, String? name});

enum _ChatMedia {
  photo(8 * 1024 * 1024),
  document(128 * 1024 * 1024);

  const _ChatMedia(this.maxBytes);
  final int maxBytes;
}

/// The ordinary chat subset supported by the messaging prototype.
final class TdlibTextChats {
  TdlibTextChats(
    TdlibClient client, {
    required bool Function() isReady,
    required Directory mediaCache,
    Future<bool> Function(int)? mayUseForum,
    TelegramDocumentOutbox? documentOutbox,
  }) : this._(
         client,
         isReady: isReady,
         mediaCache: mediaCache,
         mayUseForum: mayUseForum,
         documentOutbox: documentOutbox,
       );

  TdlibTextChats._(
    this._client, {
    required bool Function() isReady,
    required Directory mediaCache,
    required Future<bool> Function(int)? mayUseForum,
    required TelegramDocumentOutbox? documentOutbox,
    TelegramChatTopic? topic,
  }) : _isReady = isReady,
       _mediaCache = mediaCache,
       _mayUseForum = mayUseForum,
       _documentOutbox = documentOutbox,
       _topic = topic;

  static const maxPhotoSide = 1600;

  final TdlibClient _client;
  final Directory _mediaCache;
  final bool Function() _isReady;
  final Future<bool> Function(int)? _mayUseForum;
  final TelegramChatTopic? _topic;
  final TelegramDocumentOutbox? _documentOutbox;

  bool get canSendAttachments => _documentOutbox != null;
  int? _pendingMediaFile;

  Stream<TdlibJson> get updates => _client.updates.where((update) {
    if (!_isReady()) return false;
    final topic = _topic;
    if (topic == null) return true;
    final message = update['message'];
    if (message is TdlibJson) {
      return message['chat_id'] == topic.chatId &&
          _matchesTopic(message['topic_id'], topic.id);
    }
    if (update['chat_id'] != topic.chatId) return false;
    return update['@type'] != 'updateChatAction' ||
        _matchesTopic(update['topic_id'], topic.id);
  });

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
    if (chat['@type'] != 'chat' || chat['id'] != chatId) return null;
    final type = chat['type'];
    if (type is! TdlibJson) return null;
    var forum = false;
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
        if (group['is_forum'] is! bool ||
            group['is_direct_messages_group'] == true ||
            group['restriction_info'] != null) {
          return null;
        }
        forum = group['is_forum'] == true;
        if (forum && await _mayUseForum?.call(chatId) != true) return null;
      default:
        return null;
    }
    return (
      id: chatId,
      title: (chat['title'] as String?) ?? '',
      unread: (chat['unread_count'] as int?) ?? 0,
      protected: chat['has_protected_content'] == true,
      forum: forum,
    );
  }

  Future<void> open(int chatId) async {
    if (await _conversationChat(chatId) == null) {
      throw StateError('Unsupported chat type.');
    }
    await _request({'@type': 'openChat', 'chat_id': chatId});
  }

  Future<void> close(int chatId) async {
    if (!_isReady()) return;
    await _request({'@type': 'closeChat', 'chat_id': chatId});
  }

  Future<List<TelegramChatTopic>> forumTopics(int chatId) async {
    if ((await _supportedChat(chatId))?.forum != true) {
      throw StateError('This chat is not an available forum.');
    }
    final response = await _request({
      '@type': 'getForumTopics',
      'chat_id': chatId,
      'query': '',
      'icon_custom_emoji_id': '0',
      'exclude_open': false,
      'exclude_closed': false,
      'offset_date': 0,
      'offset_message_id': 0,
      'offset_forum_topic_id': 0,
      'limit': 50,
    });
    if (response['@type'] != 'forumTopics' ||
        await _mayUseForum?.call(chatId) != true) {
      throw StateError('The forum is no longer available.');
    }
    return (response['topics'] as List)
        .map((topic) => _readTopic(topic, chatId))
        .whereType<TelegramChatTopic>()
        .toList();
  }

  TdlibTextChats forTopic(TelegramChatTopic topic) => TdlibTextChats._(
    _client,
    isReady: _isReady,
    mediaCache: _mediaCache,
    mayUseForum: _mayUseForum,
    documentOutbox: _documentOutbox,
    topic: topic,
  );

  static TelegramChatTopic? _readTopic(Object? value, int chatId) {
    final info = value is TdlibJson ? value['info'] : null;
    if (info is! TdlibJson || info['chat_id'] != chatId) return null;
    final id = info['forum_topic_id'];
    final name = info['name'];
    if (id is! int ||
        id <= 0 ||
        name is! String ||
        name.trim().isEmpty ||
        name.trim().toLowerCase() == '_backend' ||
        info['is_hidden'] == true) {
      return null;
    }
    return (
      chatId: chatId,
      id: id,
      title: name,
      unread: (value as TdlibJson)['unread_count'] as int? ?? 0,
      closed: info['is_closed'] == true,
    );
  }

  Future<TelegramTextChat?> _conversationChat(
    int chatId, {
    bool requireWrite = false,
  }) async {
    final chat = await _supportedChat(chatId);
    if (chat == null) return null;
    final expected = _topic;
    if (expected == null) return chat.forum ? null : chat;
    if (!chat.forum || chatId != expected.chatId) return null;
    final response = await _request({
      '@type': 'getForumTopic',
      'chat_id': chatId,
      'forum_topic_id': expected.id,
    });
    final current = _readTopic(response, chatId);
    return current?.id == expected.id &&
            (!requireWrite || current?.closed == false)
        ? chat
        : null;
  }

  Future<void> _verifyConversation(
    int chatId, {
    bool requireWrite = false,
  }) async {
    if (await _conversationChat(chatId, requireWrite: requireWrite) == null) {
      throw StateError('The conversation is not available for this action.');
    }
  }

  TdlibJson? get _messageTopic {
    final topic = _topic;
    return topic == null
        ? null
        : {'@type': 'messageTopicForum', 'forum_topic_id': topic.id};
  }

  static bool _matchesTopic(Object? topic, int id) =>
      topic is TdlibJson &&
      topic['@type'] == 'messageTopicForum' &&
      topic['forum_topic_id'] == id;

  TelegramChatMessage? decodeMessage(Object? value) {
    final topic = _topic;
    if (topic != null &&
        (value is! TdlibJson || value['chat_id'] != topic.chatId)) {
      return null;
    }
    return readMessage(value, forumTopicId: topic?.id);
  }

  Future<({List<TelegramChatMessage> messages, int? next})> history(
    int chatId, {
    int? before,
  }) async {
    if (before != null && (before <= 0 || before > 0x1fffffffffffff)) {
      throw ArgumentError.value(before, 'before');
    }
    await _verifyConversation(chatId);
    final topic = _topic;
    final response = await _request({
      '@type': topic == null ? 'getChatHistory' : 'getForumTopicHistory',
      'chat_id': chatId,
      if (topic != null) 'forum_topic_id': topic.id,
      'from_message_id': before ?? 0,
      'offset': 0,
      'limit': 40,
      if (topic == null) 'only_local': false,
    });
    if (topic != null) await _verifyConversation(chatId);
    final raw = response['messages'];
    if (response['@type'] != 'messages' || raw is! List) {
      throw StateError('Telegram did not return message history.');
    }

    final displayed = <int, TelegramChatMessage>{};
    int? oldest;
    for (final value in raw.whereType<TdlibJson>()) {
      final id = value['id'];
      final actualTopic = value['topic_id'];
      if (value['chat_id'] != chatId ||
          (topic == null
              ? actualTopic != null
              : !_matchesTopic(actualTopic, topic.id)) ||
          id is! int ||
          id <= 0 ||
          id > 0x1fffffffffffff ||
          (before != null && id >= before)) {
        continue;
      }

      // Hidden or unsupported media also advances the native cursor. TDLib
      // may return few results even when more messages remain.
      if (oldest == null || id < oldest) oldest = id;
      if (decodeMessage(value) case final message?) displayed[id] = message;
    }
    return (messages: displayed.values.toList(), next: oldest);
  }

  static TelegramChatMessage? readMessage(Object? value, {int? forumTopicId}) {
    if (value is! TdlibJson ||
        value['self_destruct_type'] != null ||
        value['ephemeral_content'] != null ||
        (forumTopicId == null
            ? value['topic_id'] != null
            : !_matchesTopic(value['topic_id'], forumTopicId)) ||
        value['restriction_info'] != null ||
        (value['auto_delete_in'] as num? ?? 0) > 0 ||
        (value['paid_message_star_count'] as int? ?? 0) > 0) {
      return null;
    }
    final content = value['content'];
    if (content is! TdlibJson || value['id'] is! int) return null;
    final hasPhoto = _photoFile(content) != null;
    final document = _documentFile(content);
    final text = switch (content['@type']) {
      'messageText' => content['text'],
      'messagePhoto' when hasPhoto => content['caption'],
      'messageDocument' when document != null => content['caption'],
      _ => null,
    };
    if (text is! TdlibJson || text['text'] is! String) return null;
    final reply = value['reply_to'];
    final chatId = value['chat_id'];
    final replyTo =
        reply is TdlibJson &&
            reply['@type'] == 'messageReplyToMessage' &&
            chatId is int &&
            reply['chat_id'] == chatId
        ? reply['message_id']
        : null;
    return (
      id: value['id'] as int,
      text: text['text'] as String,
      outgoing: value['is_outgoing'] == true,
      hasPhoto: hasPhoto,
      documentName: document?.name,
      replyTo: replyTo is int && replyTo > 0 ? replyTo : null,
    );
  }

  static _MediaFile? _photoFile(TdlibJson content) {
    if (content['@type'] != 'messagePhoto' ||
        content['is_secret'] != false ||
        content['has_spoiler'] != false ||
        content['video'] != null) {
      return null;
    }
    final photo = content['photo'];
    final sizes = photo is TdlibJson ? photo['sizes'] : null;
    if (sizes is! List) return null;

    _MediaFile? best;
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
      final candidate = _availableFile(file, _ChatMedia.photo);
      final area = width * height;
      if (candidate != null && area > largestArea) {
        best = candidate;
        largestArea = area;
      }
    }
    return best;
  }

  static _MediaFile? _documentFile(TdlibJson content) {
    if (content['@type'] != 'messageDocument') return null;
    final document = content['document'];
    if (document is! TdlibJson) return null;
    final name = document['file_name'];
    final file = document['document'];
    if (name is! String || file is! TdlibJson) return null;
    final lower = name.toLowerCase();
    if (lower.endsWith('.tvlf') ||
        lower.endsWith('.tvlm') ||
        lower.endsWith('.tvlb')) {
      return null;
    }
    try {
      TvlManifest.checkName(name);
    } on TvlException {
      return null;
    }
    return _availableFile(file, _ChatMedia.document, name: name);
  }

  static _MediaFile? _availableFile(
    TdlibJson file,
    _ChatMedia media, {
    String? name,
  }) {
    final id = file['id'];
    final size = file['size'];
    final expectedSize = file['expected_size'];
    final bytes = switch ((size, expectedSize)) {
      (final int size, _) when size > 0 => size,
      (_, final int expectedSize) when expectedSize > 0 => expectedSize,
      _ => null,
    };
    final local = file['local'];
    if (id is! int ||
        id <= 0 ||
        bytes == null ||
        bytes > media.maxBytes ||
        local is! TdlibJson ||
        (local['can_be_downloaded'] != true &&
            local['is_downloading_completed'] != true)) {
      return null;
    }
    return (id: id, bytes: bytes, name: name);
  }

  Future<_MediaFile> _allowedMedia(
    int chatId,
    int messageId,
    _ChatMedia media,
  ) async {
    final chat = await _conversationChat(chatId);
    if (chat == null || chat.protected) {
      throw StateError('This chat does not allow media access.');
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
      throw StateError('This message does not allow media access.');
    }
    final message = await _request({
      '@type': 'getMessage',
      'chat_id': chatId,
      'message_id': messageId,
    });
    final parsed = decodeMessage(message);
    final content = message['content'];
    if (message['chat_id'] == chatId &&
        parsed?.id == messageId &&
        content is TdlibJson) {
      final file = switch (media) {
        _ChatMedia.photo => _photoFile(content),
        _ChatMedia.document => _documentFile(content),
      };
      if (file != null) return file;
    }
    throw StateError('The media is no longer available.');
  }

  Future<({File file, _MediaFile media})> _downloadMedia(
    int chatId,
    int messageId,
    _ChatMedia type, {
    required bool Function() isActive,
    Future<int> Function()? availableBytes,
  }) async {
    final selected = await _allowedMedia(chatId, messageId, type);
    final space = await availableBytes?.call();
    if (space != null && space < 2 * selected.bytes) {
      throw const FileSystemException('Insufficient cache space.');
    }
    if (!isActive() || _pendingMediaFile != null) {
      throw StateError('The media request is no longer active.');
    }
    _pendingMediaFile = selected.id;
    final TdlibJson file;
    try {
      file = await _request({
        '@type': 'downloadFile',
        'file_id': selected.id,
        'priority': 16,
        'offset': 0,
        'limit': type.maxBytes,
        'synchronous': true,
      }, timeout: const Duration(minutes: 2));
    } finally {
      _pendingMediaFile = null;
    }
    if (!isActive()) throw StateError('The media request was closed.');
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
      throw StateError('Telegram did not finish downloading this file.');
    }
    final root = await _mediaCache.resolveSymbolicLinks();
    final resolved = await File(path).resolveSymbolicLinks();
    final size = file['size'];
    if (!resolved.startsWith('$root${Platform.pathSeparator}') ||
        size is! int ||
        size <= 0 ||
        size > type.maxBytes ||
        await _allowedMedia(chatId, messageId, type) !=
            (id: selected.id, bytes: size, name: selected.name)) {
      throw StateError('This photo is outside the active media scope.');
    }
    if (!isActive()) throw StateError('The media request was closed.');
    return (
      file: File(resolved),
      media: (id: selected.id, bytes: size, name: selected.name),
    );
  }

  Future<Uint8List> previewPhoto(
    int chatId,
    int messageId, {
    required bool Function() isViewing,
  }) async {
    final source = await _downloadMedia(
      chatId,
      messageId,
      _ChatMedia.photo,
      isActive: isViewing,
    );
    final size = source.media.bytes;
    final handle = await source.file.open();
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

  Future<File> stageDocument(
    int chatId,
    int messageId,
    Directory destination, {
    required bool Function() isActive,
    required Future<int> Function() availableBytes,
  }) async {
    final source = await _downloadMedia(
      chatId,
      messageId,
      _ChatMedia.document,
      isActive: isActive,
      availableBytes: availableBytes,
    );
    final size = source.media.bytes;
    if (await availableBytes() < size) {
      throw const FileSystemException('Insufficient staging space.');
    }
    final input = await source.file.open();
    final target = File(
      '${destination.path}${Platform.pathSeparator}${source.media.name!}',
    );
    try {
      if (!_isReady() || !isActive() || await input.length() != size) {
        throw StateError('The document is no longer available.');
      }
      await target.create(exclusive: true);
      final output = await target.open(mode: FileMode.writeOnly);
      try {
        for (var remaining = size; remaining > 0;) {
          if (!_isReady() || !isActive()) {
            throw StateError('The document request was closed.');
          }
          final bytes = await input.read(remaining > 65536 ? 65536 : remaining);
          if (bytes.isEmpty) {
            throw StateError('The downloaded document length changed.');
          }
          try {
            await output.writeFrom(bytes);
          } finally {
            bytes.fillRange(0, bytes.length, 0);
          }
          remaining -= bytes.length;
        }
        if (await input.readByte() != -1) {
          throw StateError('The downloaded document length changed.');
        }
        await output.flush();
      } finally {
        await output.close();
      }
    } finally {
      await input.close();
    }
    final current = await _allowedMedia(chatId, messageId, _ChatMedia.document);
    if (!_isReady() || !isActive() || current != source.media) {
      throw StateError('The document cannot be exported.');
    }
    return target;
  }

  Future<void> cancelMediaDownload() async {
    final fileId = _pendingMediaFile;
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

  Future<void> _verifyTopicMessage(int chatId, int messageId) async {
    final topic = _topic;
    if (topic == null) return;
    await _verifyConversation(chatId);
    final message = await _request({
      '@type': 'getMessage',
      'chat_id': chatId,
      'message_id': messageId,
    });
    if (decodeMessage(message)?.id != messageId) {
      throw StateError('The message is outside the active topic.');
    }
  }

  Future<void> mediaOpened(int chatId, int messageId) async {
    await _verifyTopicMessage(chatId, messageId);
    await _request({
      '@type': 'openMessageContent',
      'chat_id': chatId,
      'message_id': messageId,
    });
  }

  Future<Set<int>> markVisibleIncoming(
    int chatId,
    Iterable<int> messageIds, {
    required bool Function(int id) isVisible,
  }) async {
    final candidates = messageIds
        .where((id) => id > 0 && isVisible(id))
        .toSet()
        .take(32);
    if (candidates.isEmpty) return const {};
    await _verifyConversation(chatId);
    final verified = await Future.wait(
      candidates.where(isVisible).map((id) async {
        try {
          final message = await _request({
            '@type': 'getMessage',
            'chat_id': chatId,
            'message_id': id,
          });
          return message['@type'] == 'message' &&
                  message['chat_id'] == chatId &&
                  message['is_outgoing'] == false &&
                  decodeMessage(message)?.id == id
              ? id
              : null;
        } on TdlibRequestError catch (error) {
          if (error.code != 404) rethrow;
          return null;
        }
      }),
    );
    final visible = verified.whereType<int>().where(isVisible).toList();
    if (visible.isEmpty) return const {};
    final response = await _request({
      '@type': 'viewMessages',
      'chat_id': chatId,
      'message_ids': visible,
      'source': {'@type': 'messageSourceChatHistory'},
      'force_read': false,
    });
    return response['@type'] == 'ok' ? visible.toSet() : const {};
  }

  Future<void> typing(int chatId, bool active) async {
    if (_topic != null) await _verifyConversation(chatId, requireWrite: active);
    await _request({
      '@type': 'sendChatAction',
      'chat_id': chatId,
      'business_connection_id': '',
      if (_messageTopic case final topic?) 'topic_id': topic,
      'action': active ? {'@type': 'chatActionTyping'} : null,
    });
  }

  static TdlibJson _inputText(String text) => {
    '@type': 'inputMessageText',
    'text': {'@type': 'formattedText', 'text': text, 'entities': []},
    'clear_draft': false,
  };

  Future<void> _verifyMessageAction(
    int chatId,
    int messageId,
    String permission, {
    bool ownText = false,
  }) async {
    if (messageId <= 0 || await _conversationChat(chatId) == null) {
      throw StateError('The message is outside the supported chat scope.');
    }
    final message = await _request({
      '@type': 'getMessage',
      'chat_id': chatId,
      'message_id': messageId,
    });
    final parsed = decodeMessage(message);
    if (message['chat_id'] != chatId ||
        parsed?.id != messageId ||
        message['sending_state'] != null ||
        (ownText &&
            (parsed?.outgoing != true ||
                parsed?.hasPhoto == true ||
                parsed?.documentName != null))) {
      throw StateError('The message cannot be changed.');
    }
    final properties = await _request({
      '@type': 'getMessageProperties',
      'chat_id': chatId,
      'message_id': messageId,
    });
    if (properties['@type'] != 'messageProperties' ||
        properties[permission] != true) {
      throw StateError('Telegram does not allow this message action.');
    }
  }

  Future<void> send(int chatId, String text, {int? replyTo}) async {
    await _verifyConversation(chatId, requireWrite: true);
    if (replyTo != null) {
      await _verifyMessageAction(chatId, replyTo, 'can_be_replied');
    }
    await _request({
      '@type': 'sendMessage',
      'chat_id': chatId,
      if (_messageTopic case final topic?) 'topic_id': topic,
      if (replyTo != null)
        'reply_to': {
          '@type': 'inputMessageReplyToMessage',
          'message_id': replyTo,
        },
      'input_message_content': _inputText(text),
    });
  }

  Future<TelegramDocumentSendResult> sendAttachment(
    int chatId,
    DocumentSource source, {
    required TelegramAttachmentKind kind,
    required bool Function() isActive,
    required Future<int> Function() availableBytes,
  }) async {
    final outbox = _documentOutbox;
    if (outbox == null || !_isReady()) {
      throw StateError('This session does not support attachment sending.');
    }
    final name = source.name.toLowerCase();
    if (name.endsWith('.tvlf') ||
        name.endsWith('.tvlm') ||
        name.endsWith('.tvlb')) {
      throw StateError('Use the encrypted storage workspace for TVL files.');
    }
    await _verifyConversation(chatId, requireWrite: true);
    return outbox.send(
      chat: chatId,
      topic: _topic?.id,
      source: source,
      attachmentKind: kind,
      active: () => _isReady() && isActive(),
      verifyTarget: () => _verifyConversation(chatId, requireWrite: true),
      availableBytes: availableBytes,
    );
  }

  Future<TelegramChatMessage> editText(
    int chatId,
    int messageId,
    String text,
  ) async {
    await _verifyMessageAction(
      chatId,
      messageId,
      'can_be_edited',
      ownText: true,
    );
    final changed = await _request({
      '@type': 'editMessageText',
      'chat_id': chatId,
      'message_id': messageId,
      'input_message_content': _inputText(text),
    });
    final parsed = decodeMessage(changed);
    if (parsed == null ||
        parsed.id != messageId ||
        changed['chat_id'] != chatId) {
      throw StateError('Telegram did not confirm the edit.');
    }
    return parsed;
  }

  Future<void> deleteForSelf(int chatId, int messageId) async {
    await _verifyMessageAction(chatId, messageId, 'can_be_deleted_for_self');
    final result = await _request({
      '@type': 'deleteMessages',
      'chat_id': chatId,
      'message_ids': [messageId],
      'revoke': false,
    });
    if (result['@type'] != 'ok') {
      throw StateError('Telegram did not confirm the deletion.');
    }
  }
}
