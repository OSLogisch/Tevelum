import 'dart:io';
import 'dart:typed_data';

import 'package:tvl_core/tvl_core.dart';

import 'tdlib_client.dart';

typedef TelegramTextChat = ({int id, String title, int unread, bool protected});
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
    this._client, {
    required bool Function() isReady,
    required Directory mediaCache,
  }) : _isReady = isReady,
       _mediaCache = mediaCache;

  static const maxPhotoSide = 1600;

  final TdlibClient _client;
  final Directory _mediaCache;
  final bool Function() _isReady;
  int? _pendingMediaFile;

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
    if (chat['@type'] != 'chat' || chat['id'] != chatId) return null;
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
    final chat = await _supportedChat(chatId);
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
    final parsed = readMessage(message);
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

  Future<void> mediaOpened(int chatId, int messageId) async {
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
    if (messageId <= 0 || await _supportedChat(chatId) == null) {
      throw StateError('The message is outside the supported chat scope.');
    }
    final message = await _request({
      '@type': 'getMessage',
      'chat_id': chatId,
      'message_id': messageId,
    });
    final parsed = readMessage(message);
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
    if (replyTo != null) {
      await _verifyMessageAction(chatId, replyTo, 'can_be_replied');
    }
    await _request({
      '@type': 'sendMessage',
      'chat_id': chatId,
      if (replyTo != null)
        'reply_to': {
          '@type': 'inputMessageReplyToMessage',
          'message_id': replyTo,
        },
      'input_message_content': _inputText(text),
    });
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
    final parsed = readMessage(changed);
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
