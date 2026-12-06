import 'dart:async';
import 'dart:io';

import 'package:tvl_core/tvl_core.dart';

import '../../services/forum_folders.dart';
import '../../services/storage_transport.dart';
import 'tdlib_client.dart';

/// Uses one authenticated TDLib client. The account predicate must cover the
/// selected session, authorization, connectivity, and the external live gate.
final class TdlibStorageTransport
    implements
        StorageTransport,
        StorageTopicLookup,
        BoundedStorageDownloads,
        StorageTopicHistory,
        StorageDirectFiles,
        StorageDirectFileCopy,
        StorageDocumentReuse {
  TdlibStorageTransport(
    this._client, {
    required this.accountId,
    required bool Function() isAccountReady,
    this.downloadCache,
    this.confirmationTimeout = const Duration(hours: 2),
  }) : _isAccountReady = isAccountReady;

  static const _pageSize = 50;
  static const _maxTdlibSize = 0x1fffffffffffff;
  static final _clientDownloads =
      Expando<Map<StorageDocumentRef, _DownloadLease>>();
  static final _floodDeadline = Expando<DateTime>();
  static final _validName = RegExp(
    r'^[0-9a-f]{32}(?:_[0-9]{6}\.tvlf|\.tvl[mbo])$',
  );

  final TdlibClient _client;
  final int accountId;
  final bool Function() _isAccountReady;

  bool get isReady => _isAccountReady();
  final Duration confirmationTimeout;
  final Directory? downloadCache;

  final _downloadOwner = Object();
  Map<StorageDocumentRef, _DownloadLease> get _downloads =>
      _clientDownloads[_client] ??= {};

  @override
  Future<StoragePage<StorageGroup, StorageGroupCursor>> listGroups({
    StorageGroupCursor? cursor,
  }) => _mapped(() async {
    final archived = cursor?.archived ?? false;
    final scanned = cursor?.scanned ?? 0;
    if (scanned < 0 || scanned > 0x7fffffff - _pageSize) {
      throw ArgumentError('Invalid chat cursor');
    }
    final list = {'@type': archived ? 'chatListArchive' : 'chatListMain'};
    final limit = scanned + _pageSize;
    Future<List<Object?>> cached() async {
      final result = await _request('getChats', {
        'chat_list': list,
        'limit': limit,
      }, expects: 'chats');
      return _list(result['chat_ids']);
    }

    var ids = await cached();
    var exhausted = false;
    if (ids.length < limit) {
      try {
        await _request('loadChats', {
          'chat_list': list,
          'limit': limit - ids.length,
        }, expects: 'ok');
      } on TdlibRequestError catch (error) {
        if (error.code != 404) throw _failure(error);
        exhausted = true;
      }
      if (!exhausted) ids = await cached();
    }
    final groups = <StorageGroup>[];
    for (final value in ids.skip(scanned).take(_pageSize)) {
      if (value is! int || value >= 0) continue;
      final scope = (accountId: accountId, chatId: value);
      try {
        groups.add((await _loadGroup(scope)).group);
      } on StorageTransportException catch (error) {
        if (error.problem != StorageTransportProblem.outOfScope &&
            error.problem != StorageTransportProblem.notFound) {
          rethrow;
        }
      } on TdlibRequestError catch (error) {
        if (error.code != 404) throw _failure(error);
      }
    }
    final next = exhausted
        ? (archived ? null : (archived: true, scanned: 0))
        : (
            archived: archived,
            scanned: ids.length > scanned ? ids.length : scanned,
          );
    return StoragePage(List.unmodifiable(groups), next);
  });

  @override
  Future<StorageGroup> inspectGroup(StorageScope scope) async {
    final loaded = await _mapped(() => _loadGroup(scope));
    final details = await _mapped(
      () => _request('getSupergroupFullInfo', {
        'supergroup_id': loaded.supergroupId,
      }, expects: 'supergroupFullInfo'),
    );
    final count = details['member_count'];
    final group = loaded.group;
    return StorageGroup(
      scope: group.scope,
      title: group.title,
      memberCount: count is int && count > 0 ? count : group.memberCount,
      autoDelete: group.autoDelete,
      canSendDocuments: group.canSendDocuments,
      canCreateTopics: group.canCreateTopics,
      canManageTopics: group.canManageTopics,
      canDeleteMessages: group.canDeleteMessages,
    );
  }

  @override
  Future<StoragePage<StorageGroupMember, int>> listGroupMembers(
    StorageScope scope, {
    int? cursor,
  }) => _mapped(() async {
    final offset = cursor ?? 0;
    if (offset < 0 || offset > 0x7fffffff - _pageSize) {
      throw ArgumentError('Invalid member cursor');
    }
    final loaded = await _loadGroup(scope);
    final result = await _request('getSupergroupMembers', {
      'supergroup_id': loaded.supergroupId,
      'filter': {'@type': 'supergroupMembersFilterRecent'},
      'offset': offset,
      'limit': _pageSize,
    }, expects: 'chatMembers');
    final items = <StorageGroupMember>[];
    final members = _list(result['members']);
    for (final raw in members) {
      final member = _map(raw) ?? _malformed();
      final sender = _map(member['member_id']);
      final id = sender?['user_id'];
      if (sender?['@type'] != 'messageSenderUser' || id is! int || id <= 0) {
        continue;
      }
      final user = await _request('getUser', {'user_id': id}, expects: 'user');
      if (user['id'] != id) _malformed();
      final name =
          '${_string(user['first_name'])} ${_string(user['last_name'])}'.trim();
      final role = switch (_map(member['status'])?['@type']) {
        'chatMemberStatusCreator' => StorageMemberRole.owner,
        'chatMemberStatusAdministrator' => StorageMemberRole.administrator,
        'chatMemberStatusMember' => StorageMemberRole.member,
        'chatMemberStatusRestricted' => StorageMemberRole.restricted,
        _ => StorageMemberRole.unknown,
      };
      items.add((userId: id, displayName: name, role: role));
    }
    // TDLib's total_count is approximate. Continue until a page is empty.
    return StoragePage(
      List.unmodifiable(items),
      members.isEmpty ? null : offset + members.length,
    );
  });

  Future<({StorageGroup group, int supergroupId})> _loadGroup(
    StorageScope scope,
  ) async {
    _requireScope(scope);
    final chat = await _request('getChat', {
      'chat_id': scope.chatId,
    }, expects: 'chat');
    final type = _map(chat['type']);
    if (chat['id'] != scope.chatId ||
        type?['@type'] != 'chatTypeSupergroup' ||
        type?['is_channel'] != false ||
        type?['supergroup_id'] is! int) {
      throw const StorageTransportException(StorageTransportProblem.outOfScope);
    }
    final groupId = type!['supergroup_id'] as int;
    final info = await _request('getSupergroup', {
      'supergroup_id': groupId,
    }, expects: 'supergroup');
    final usernames = info['usernames'];
    final active = _map(usernames)?['active_usernames'];
    if (info['id'] != groupId ||
        info['is_channel'] != false ||
        info['is_forum'] != true ||
        info['is_direct_messages_group'] != false ||
        info['has_location'] != false ||
        info['has_linked_chat'] == true ||
        (usernames != null && (active is! List || active.isNotEmpty))) {
      throw const StorageTransportException(StorageTransportProblem.outOfScope);
    }
    final status = _map(info['status']);
    final kind = status?['@type'];
    final creator =
        kind == 'chatMemberStatusCreator' && status?['is_member'] == true;
    final admin = kind == 'chatMemberStatusAdministrator';
    final member = kind == 'chatMemberStatusMember';
    final restricted =
        kind == 'chatMemberStatusRestricted' && status?['is_member'] == true;
    if (!(creator || admin || member || restricted)) {
      throw const StorageTransportException(StorageTransportProblem.outOfScope);
    }
    final rights = _map(status?['rights']);
    final permissions = _map(
      restricted ? (status?['permissions']) : chat['permissions'],
    );
    final count = info['member_count'];
    final ttl = _integer(chat['message_auto_delete_time']);
    if (ttl < 0) _malformed();
    return (
      group: StorageGroup(
        scope: scope,
        title: _string(chat['title']),
        memberCount: count is int && count > 0 ? count : null,
        autoDelete: Duration(seconds: ttl),
        canSendDocuments:
            creator ||
            admin ||
            (info['paid_message_star_count'] == 0 &&
                permissions?['can_send_documents'] == true),
        canCreateTopics:
            creator ||
            rights?['can_manage_topics'] == true ||
            permissions?['can_create_topics'] == true,
        canManageTopics: creator || rights?['can_manage_topics'] == true,
        canDeleteMessages: creator || rights?['can_delete_messages'] == true,
      ),
      supergroupId: groupId,
    );
  }

  @override
  Future<StoragePage<StorageTopic, StorageTopicCursor>> listTopics(
    StorageScope scope, {
    StorageTopicCursor? cursor,
  }) => _mapped(() async {
    await _loadGroup(scope);
    final response = await _request('getForumTopics', {
      'chat_id': scope.chatId,
      'query': '',
      'icon_custom_emoji_id': '0',
      'exclude_open': false,
      'exclude_closed': false,
      'offset_date': cursor?.date ?? 0,
      'offset_message_id': cursor?.messageId ?? 0,
      'offset_forum_topic_id': cursor?.topicId ?? 0,
      'limit': _pageSize,
    }, expects: 'forumTopics');
    final topics = _list(response['topics'])
        .map(
          (topic) => _topic(scope, _map(_map(topic)?['info']) ?? _malformed()),
        )
        .toList();
    final next = (
      date: _integer(response['next_offset_date']),
      messageId: _integer(response['next_offset_message_id']),
      topicId: _integer(response['next_offset_forum_topic_id']),
    );
    return StoragePage(
      List.unmodifiable(topics),
      next.topicId == 0 ? null : next,
    );
  });

  @override
  Future<StorageTopic> createTopic(StorageScope scope, String name) =>
      _mapped(() async {
        _validateTopicName(name);
        final group = (await _loadGroup(scope)).group;
        _permit(group.canCreateTopics);
        final info = await _request('createForumTopic', {
          'chat_id': scope.chatId,
          'name': name,
          'is_name_implicit': false,
          'icon': {
            '@type': 'forumTopicIcon',
            'color': 0x6fb9f0,
            'custom_emoji_id': '0',
          },
        }, expects: 'forumTopicInfo');
        return _topic(scope, info);
      });

  @override
  Future<void> renameTopic(StorageTopicRef ref, String name) =>
      _mapped(() async {
        _validateTopicName(name);
        final group = (await _loadGroup(ref.scope)).group;
        final topic = await _readTopic(ref);
        _permit(group.canManageTopics || (!topic.isGeneral && topic.isOwned));
        await _request('editForumTopic', {
          ..._topicIds(ref),
          'name': name,
          'edit_icon_custom_emoji': false,
          'icon_custom_emoji_id': '0',
        }, expects: 'ok');
      });

  @override
  Future<void> setTopicClosed(StorageTopicRef ref, bool closed) =>
      _mapped(() async {
        final group = (await _loadGroup(ref.scope)).group;
        final topic = await _readTopic(ref);
        _permit(group.canManageTopics || (!topic.isGeneral && topic.isOwned));
        await _request('toggleForumTopicIsClosed', {
          ..._topicIds(ref),
          'is_closed': closed,
        }, expects: 'ok');
      });

  @override
  Future<void> deleteTopic(StorageTopicRef ref, {required bool confirmed}) =>
      _mapped(() async {
        _permit(confirmed);
        final group = (await _loadGroup(ref.scope)).group;
        final topic = await _readTopic(ref);
        _permit(group.canDeleteMessages && !topic.isGeneral);
        await _request('deleteForumTopic', _topicIds(ref), expects: 'ok');
      });

  @override
  Future<StoragePage<StorageDocument, int>> listTopicHistory(
    StorageTopicRef topic, {
    int? cursor,
  }) => _mapped(() async {
    await _loadGroup(topic.scope);
    final response = await _request('getForumTopicHistory', {
      ..._topicIds(topic),
      'from_message_id': cursor ?? 0,
      'offset': 0,
      'limit': _pageSize,
    }, expects: 'messages');
    final documents = <StorageDocument>[];
    int? oldest;
    for (final raw in _list(response['messages'])) {
      final value = _map(raw) ?? _malformed();
      final id = _integer(value['id']);
      if (value['chat_id'] != topic.scope.chatId ||
          _map(value['topic_id'])?['forum_topic_id'] != topic.topicId ||
          id <= 0) {
        _malformed();
      }
      if (cursor != null && id >= cursor) continue;
      if (oldest == null || id < oldest) oldest = id;
      if (value['sending_state'] != null || value['scheduling_state'] != null) {
        throw const StorageTransportException(
          StorageTransportProblem.outcomeUnknown,
        );
      }
      final content = _map(value['content']);
      if (const {
        'messageForumTopicCreated',
        'messageForumTopicEdited',
        'messageForumTopicIsClosedToggled',
      }.contains(content?['@type']))
        continue;
      final doc = _document(topic, value, includeNonstandardName: true);
      documents.add(
        doc?.document ??
            StorageDocument(
              ref: (topic: topic, messageId: id),
              name: '',
              size: null,
              sentAt: DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
            ),
      );
    }
    return StoragePage(documents, oldest);
  });

  @override
  Future<void> deleteEmptyTopic(StorageTopicRef topic) async {
    final info = await inspectTopic(topic);
    _permit(!info.isGeneral && info.isClosed);
    int? cursor;
    do {
      final page = await listTopicHistory(topic, cursor: cursor);
      _permit(page.items.isEmpty);
      cursor = page.next;
    } while (cursor != null);
    await _mapped(() async {
      final group = (await _loadGroup(topic.scope)).group;
      final current = await _readTopic(topic);
      _permit(
        group.canDeleteMessages && !current.isGeneral && current.isClosed,
      );
      // Inspect the head again after the permission and closed-state checks.
      final latest = await listTopicHistory(topic);
      _permit(latest.items.isEmpty);
      await _request('deleteForumTopic', _topicIds(topic), expects: 'ok');
    });
  }

  @override
  Future<StorageTopic> inspectTopic(StorageTopicRef ref) => _mapped(() async {
    try {
      await _loadGroup(ref.scope);
    } on TdlibRequestError catch (error) {
      if (error.code != 404) rethrow;
      throw const StorageTransportException(StorageTransportProblem.outOfScope);
    }
    try {
      return await _readTopic(ref);
    } on TdlibRequestError {
      _requireReady();
      rethrow;
    }
  });

  Future<StorageTopic> _readTopic(StorageTopicRef ref) async {
    final response = await _request(
      'getForumTopic',
      _topicIds(ref),
      expects: 'forumTopic',
    );
    final topic = _topic(ref.scope, _map(response['info']) ?? _malformed());
    if (topic.ref != ref) _malformed();
    return topic;
  }

  StorageTopic _topic(StorageScope scope, TdlibJson info) {
    final id = _integer(info['forum_topic_id']);
    if (info['chat_id'] != scope.chatId || id <= 0 || id > 0x7fffffff) {
      _malformed();
    }
    return StorageTopic(
      ref: (scope: scope, topicId: id),
      name: _string(info['name']),
      isGeneral: info['is_general'] == true,
      isClosed: info['is_closed'] == true,
      isHidden: info['is_hidden'] == true,
      isOwned: info['is_outgoing'] == true,
    );
  }

  static TdlibJson _topicIds(StorageTopicRef ref) {
    if (ref.topicId <= 0 || ref.topicId > 0x7fffffff) {
      throw ArgumentError('Invalid forum topic');
    }
    return {'chat_id': ref.scope.chatId, 'forum_topic_id': ref.topicId};
  }

  static void _validateTopicName(String name) {
    final length = name.runes.length;
    if (length < 1 || length > 128 || name.trim().isEmpty) {
      throw ArgumentError('Invalid forum topic name');
    }
  }

  static TdlibJson _messageTopic(StorageTopicRef ref) {
    _topicIds(ref);
    return {'@type': 'messageTopicForum', 'forum_topic_id': ref.topicId};
  }

  @override
  Future<StoragePage<StorageDocument, int>> listDocuments(
    StorageTopicRef topic, {
    int? cursor,
    String? fileName,
    bool includeNonstandardNames = false,
  }) => _mapped(() async {
    if (fileName != null && !_validName.hasMatch(fileName)) {
      throw ArgumentError('Invalid TVL document name');
    }
    await _loadGroup(topic.scope);
    final response = await _request('searchChatMessages', {
      'chat_id': topic.scope.chatId,
      'topic_id': _messageTopic(topic),
      'query': fileName ?? '',
      'from_message_id': cursor ?? 0,
      'offset': 0,
      'limit': _pageSize,
      'filter': {'@type': 'searchMessagesFilterDocument'},
    }, expects: 'foundChatMessages');
    final items = <StorageDocument>[];
    for (final raw in _list(response['messages'])) {
      final document = _document(
        topic,
        _map(raw) ?? _malformed(),
        includeNonstandardName: includeNonstandardNames,
      );
      if (document != null &&
          (fileName == null || fileName == document.document.name)) {
        items.add(document.document);
      }
    }
    final next = _integer(response['next_from_message_id']);
    return StoragePage(
      List.unmodifiable(items),
      next == 0 || next == cursor ? null : next,
    );
  });

  @override
  Future<StorageDocument> inspectDocument(
    StorageDocumentRef ref, {
    bool includeNonstandardName = false,
  }) => _mapped(() async {
    try {
      await _loadGroup(ref.topic.scope);
    } on TdlibRequestError catch (error) {
      if (error.code != 404) rethrow;
      throw const StorageTransportException(StorageTransportProblem.outOfScope);
    }
    return (await _loadDocument(
      ref,
      includeNonstandardName,
      exact: true,
    )).document;
  });

  Future<({StorageDocument document, int fileId})> _loadDocument(
    StorageDocumentRef ref,
    bool includeNonstandardName, {
    bool exact = false,
  }) async {
    final message = await _request('getMessage', {
      'chat_id': ref.topic.scope.chatId,
      'message_id': ref.messageId,
    }, expects: 'message');
    final candidate = _document(
      ref.topic,
      message,
      includeNonstandardName: includeNonstandardName,
    );
    if (candidate == null || candidate.document.ref != ref) {
      throw StorageTransportException(
        exact
            ? StorageTransportProblem.invalidDocument
            : StorageTransportProblem.notFound,
      );
    }
    return candidate;
  }

  static ({StorageDocument document, int fileId})? _document(
    StorageTopicRef topic,
    TdlibJson message, {
    bool includeNonstandardName = false,
    bool allowPending = false,
  }) {
    if (message['chat_id'] != topic.scope.chatId ||
        _map(message['topic_id'])?['@type'] != 'messageTopicForum' ||
        _map(message['topic_id'])?['forum_topic_id'] != topic.topicId ||
        (!allowPending && message['sending_state'] != null) ||
        message['scheduling_state'] != null) {
      return null;
    }
    final id = _integer(message['id']);
    final content = _map(message['content']);
    final StorageMediaKind kind;
    final TdlibJson? file;
    final String name;
    final String? mime;
    switch (content?['@type']) {
      case 'messageDocument':
        final document = _map(content?['document']);
        name = _string(document?['file_name']);
        if (!includeNonstandardName && !_validName.hasMatch(name)) return null;
        mime = document?['mime_type'] as String?;
        file = _map(document?['document']);
        kind = StorageMediaKind.document;
      case 'messageVideo' when includeNonstandardName:
        final video = _map(content?['video']);
        final original = video?['file_name'];
        name = original is String && original.isNotEmpty
            ? original
            : 'Video-$id.mp4';
        mime = video?['mime_type'] as String?;
        file = _map(video?['video']);
        kind = StorageMediaKind.video;
      case 'messagePhoto' when includeNonstandardName:
        final photo = _map(content?['photo']);
        final sizes = photo?['sizes'];
        if (sizes is! List) return null;
        TdlibJson? largest;
        var area = 0;
        for (final size in sizes) {
          final variant = _map(size);
          final width = variant?['width'];
          final height = variant?['height'];
          final candidate = _map(variant?['photo']);
          if (width is int &&
              height is int &&
              width > 0 &&
              height > 0 &&
              candidate != null &&
              width * height > area) {
            largest = candidate;
            area = width * height;
          }
        }
        if (largest == null) return null;
        name = 'Bild-$id.jpg';
        mime = 'image/jpeg';
        file = largest;
        kind = StorageMediaKind.photo;
      default:
        return null;
    }
    final fileId = _integer(file?['id']);
    final date = _integer(message['date']);
    final uniqueId = _map(file?['remote'])?['unique_id'];
    final editDate = message['edit_date'];
    final expectedSize = file?['expected_size'];
    final size =
        file?['size'] == 0 && allowPending && message['sending_state'] != null
        ? expectedSize
        : file?['size'];
    if (id == 0 || fileId == 0 || date <= 0 || date > 0x7fffffff) _malformed();
    return (
      document: StorageDocument(
        ref: (topic: topic, messageId: id),
        name: name,
        size: size is int && size > 0 ? size : null,
        sentAt: DateTime.fromMillisecondsSinceEpoch(date * 1000, isUtc: true),
        mediaKind: kind,
        mimeType: mime,
        revision: uniqueId is String && uniqueId.isNotEmpty && editDate is int
            ? '$editDate:$uniqueId'
            : null,
      ),
      fileId: fileId,
    );
  }

  @override
  Future<StorageSendReceipt> sendDocument(StorageTopicRef topic, File staged) =>
      _mapped(() async {
        final info = await _staged(staged);
        return _sendDocument(
          topic,
          info.name,
          info.size,
          _inputDocument(staged),
        );
      });

  @override
  Future<StorageSendReceipt> reuseDocument(
    StorageDocument source,
    StorageTopicRef target,
  ) => _mapped(() async {
    _permit(
      source.ref.topic.scope == target.scope && source.ref.topic != target,
    );
    final fileId = await _reusableFileId(source);
    return _sendDocument(target, source.name, source.size!, {
      '@type': 'inputMessageDocument',
      'document': {
        '@type': 'inputDocument',
        'document': {'@type': 'inputFileId', 'id': fileId},
        'disable_content_type_detection': true,
      },
    });
  });

  @override
  Future<void> requireDocumentReuseAllowed(StorageDocument source) =>
      _mapped(() async {
        await _reusableFileId(source);
      });

  Future<int> _reusableFileId(StorageDocument source) async {
    await _loadGroup(source.ref.topic.scope);
    final chat = await _request('getChat', {
      'chat_id': source.ref.topic.scope.chatId,
    }, expects: 'chat');
    _permit(chat['has_protected_content'] == false);
    final current = await _loadDocument(source.ref, false, exact: true);
    _permit(
      current.document.name == source.name &&
          current.document.size == source.size &&
          source.revision != null &&
          current.document.revision == source.revision,
    );
    final props = await _request('getMessageProperties', {
      'chat_id': source.ref.topic.scope.chatId,
      'message_id': source.ref.messageId,
    }, expects: 'messageProperties');
    _permit(
      props['can_be_forwarded'] == true &&
          props['has_protected_content_by_current_user'] == false &&
          props['has_protected_content_by_other_user'] == false,
    );
    return current.fileId;
  }

  @override
  Future<StorageSendReceipt> copyDirectFile(
    StorageDocument source,
    StorageTopicRef target,
  ) => _mapped(() async {
    _permit(source.ref.topic.scope == target.scope && source.size != null);
    await requireDirectFileAccess(source);
    return _sendDocument(target, source.name, source.size!, {
      '@type': 'inputMessageForwarded',
      'from_chat_id': source.ref.topic.scope.chatId,
      'message_id': source.ref.messageId,
      'in_game_share': false,
      'replace_video_start_timestamp': false,
      'new_video_start_timestamp': 0,
      'copy_options': {
        '@type': 'messageCopyOptions',
        'send_copy': true,
        'replace_caption': false,
      },
    }, direct: source.mediaKind);
  });

  Future<StorageSendReceipt> _sendDocument(
    StorageTopicRef topic,
    String name,
    int size,
    TdlibJson content, {
    StorageMediaKind? direct,
  }) => _mapped(() async {
    final group = (await _loadGroup(topic.scope)).group;
    final info = await _readTopic(topic);
    _permit(group.canSendDocuments && !info.isClosed && !info.isHidden);
    if (name.endsWith(folderRecordExtension)) {
      _permit(group.autoDelete == Duration.zero && info.isGeneral);
    }
    final watch = _SendWatch(
      _client.updates,
      topic,
      name,
      size,
      confirmationTimeout,
      _isAccountReady,
      direct: direct,
    );
    var awaitingConfirmation = false;
    try {
      final message = await _request('sendMessage', {
        'chat_id': topic.scope.chatId,
        'topic_id': _messageTopic(topic),
        'options': {
          '@type': 'messageSendOptions',
          'disable_notification': true,
          'allow_paid_broadcast': false,
          'paid_message_star_count': 0,
        },
        'input_message_content': content,
      }, expects: 'message');
      final document = watch.requireMatch(message);
      final state = _map(message['sending_state']);
      if (state == null) {
        return StorageSendReceipt(
          null,
          Future.value(document),
          alreadyConfirmed: document,
        );
      }
      if (state['@type'] == 'messageSendingStateFailed') {
        throw _sendFailure(_map(state['error']), state);
      }
      if (state['@type'] != 'messageSendingStatePending') _malformed();
      final pending = (
        topic: topic,
        temporaryMessageId: document.ref.messageId,
        fileName: name,
        size: size,
      );
      awaitingConfirmation = true;
      return StorageSendReceipt(
        pending,
        watch.forId(pending.temporaryMessageId),
      );
    } on TdlibRequestError catch (error) {
      if (error.code == 429) {
        throw StorageTransportException.sendRateLimited(
          retryAfter: error.retryAfter,
        );
      }
      rethrow;
    } on TimeoutException {
      throw const StorageTransportException(
        StorageTransportProblem.outcomeUnknown,
      );
    } on TdlibUnavailable {
      throw const StorageTransportException(
        StorageTransportProblem.outcomeUnknown,
      );
    } on StorageTransportException catch (error) {
      if (error.problem == StorageTransportProblem.unavailable ||
          error.problem == StorageTransportProblem.malformedResponse) {
        throw const StorageTransportException(
          StorageTransportProblem.outcomeUnknown,
        );
      }
      rethrow;
    } finally {
      if (!awaitingConfirmation) await watch.dispose();
    }
  });

  @override
  Future<StorageDocument> replaceManifest(
    StorageDocumentRef ref,
    File staged,
  ) => _mapped(() async {
    await _loadGroup(ref.topic.scope);
    final previous = await _loadDocument(ref, false);
    final replacement = await _staged(staged);
    if (!replacement.name.endsWith('.tvlm') ||
        replacement.name != previous.document.name) {
      throw const StorageTransportException(
        StorageTransportProblem.invalidDocument,
      );
    }
    final ids = {
      'chat_id': ref.topic.scope.chatId,
      'message_id': ref.messageId,
    };
    final properties = await _request(
      'getMessageProperties',
      ids,
      expects: 'messageProperties',
    );
    _permit(properties['can_edit_media'] == true);
    final message = await _request(
      'editMessageMedia',
      {...ids, 'input_message_content': _inputDocument(staged)},
      expects: 'message',
      timeout: confirmationTimeout,
    );
    final updated = _document(ref.topic, message)?.document;
    if (updated == null ||
        updated.ref != ref ||
        updated.name != replacement.name ||
        updated.size != replacement.size) {
      throw const StorageTransportException(
        StorageTransportProblem.outcomeUnknown,
      );
    }
    return updated;
  });

  static TdlibJson _inputDocument(File staged) => {
    '@type': 'inputMessageDocument',
    'document': {
      '@type': 'inputDocument',
      'document': {'@type': 'inputFileLocal', 'path': staged.absolute.path},
      'disable_content_type_detection': true,
    },
  };

  @override
  Future<StorageDocument> confirmSend(
    StoragePendingSend pending,
  ) => _mapped(() async {
    await _loadGroup(pending.topic.scope);
    final watch = _SendWatch(
      _client.updates,
      pending.topic,
      pending.fileName,
      pending.size,
      confirmationTimeout,
      _isAccountReady,
    );
    final confirmation = watch.forId(pending.temporaryMessageId);
    try {
      final message = await _request('getMessageLocally', {
        'chat_id': pending.topic.scope.chatId,
        'message_id': pending.temporaryMessageId,
      }, expects: 'message');
      final document = watch.requireMatch(message);
      if (document.ref.messageId != pending.temporaryMessageId) _malformed();
      final state = _map(message['sending_state']);
      if (state == null) return document;
      if (state['@type'] == 'messageSendingStateFailed') {
        throw _sendFailure(_map(state['error']), state);
      }
      if (state['@type'] != 'messageSendingStatePending') _malformed();
      return await confirmation;
    } on TdlibRequestError catch (error) {
      if (error.code == 404) {
        // The old ID may already have been replaced. Only a matching update
        // or a transfer journal reconciliation may confirm this attempt.
        if (watch.hasOutcome) return await confirmation;
        throw const StorageTransportException(StorageTransportProblem.notFound);
      }
      rethrow;
    } finally {
      await watch.dispose();
    }
  });

  @override
  Future<File> downloadDocument(
    StorageDocumentRef ref, {
    bool includeNonstandardName = false,
  }) => downloadDocumentBounded(
    ref,
    maxBytes: TvlHeader.maxFragmentBytes,
    includeNonstandardName: includeNonstandardName,
  );

  @override
  Future<File> downloadDocumentBounded(
    StorageDocumentRef ref, {
    required int maxBytes,
    bool includeNonstandardName = false,
  }) => _download(
    ref,
    maxBytes: maxBytes,
    includeNonstandardName: includeNonstandardName,
  );

  Future<File> downloadMatchingDocument(
    StorageDocument expected,
    int maxBytes,
  ) => _download(expected.ref, maxBytes: maxBytes, expected: expected);

  Future<File> _download(
    StorageDocumentRef ref, {
    required int maxBytes,
    bool includeNonstandardName = false,
    StorageDocument? expected,
  }) => _mapped(() async {
    if (maxBytes < 1) throw ArgumentError.value(maxBytes, 'maxBytes');
    if (downloadCache == null) {
      throw const StorageTransportException(
        StorageTransportProblem.unavailable,
      );
    }
    _requireScope(ref.topic.scope);
    final downloads = _downloads;
    if (downloads.containsKey(ref)) {
      throw const StorageTransportException(
        StorageTransportProblem.unavailable,
      );
    }
    final lease = _DownloadLease(_downloadOwner);
    downloads[ref] = lease;
    try {
      await _loadGroup(ref.topic.scope);
      final candidate = await _loadDocument(ref, includeNonstandardName);
      final current = candidate.document;
      final size = current.size;
      if (size == null ||
          size > maxBytes ||
          size > _maxTdlibSize ||
          expected != null &&
              (current.name != expected.name ||
                  size != expected.size ||
                  current.revision != expected.revision ||
                  current.mediaKind != expected.mediaKind)) {
        throw const StorageTransportException(
          StorageTransportProblem.invalidDocument,
        );
      }
      // A second message can reference the same TDLib file. Do not let one
      // consumer delete it while another consumer still has it on loan.
      if (downloads.values.any((other) => other.fileId == candidate.fileId)) {
        throw const StorageTransportException(
          StorageTransportProblem.unavailable,
        );
      }
      lease.fileId = candidate.fileId;
      lease.direct =
          !_validName.hasMatch(candidate.document.name) ||
          candidate.document.mediaKind != StorageMediaKind.document;
      final file = await _request(
        'downloadFile',
        {
          'file_id': candidate.fileId,
          'priority': 16,
          'offset': 0,
          'limit': size,
          'synchronous': true,
        },
        expects: 'file',
        timeout: const Duration(hours: 2),
      );
      final local = _map(file['local']);
      final path = local?['path'];
      if (file['id'] != candidate.fileId ||
          local?['is_downloading_completed'] != true ||
          path is! String ||
          path.isEmpty) {
        throw const StorageTransportException(StorageTransportProblem.failed);
      }
      final actual = await _canonicalCachePath(path);
      if (actual == null || await File(actual).length() != size) {
        throw const StorageTransportException(
          StorageTransportProblem.invalidDocument,
        );
      }
      if (downloads.values.any((other) => other.path == actual)) {
        throw const StorageTransportException(
          StorageTransportProblem.unavailable,
        );
      }
      lease.path = actual;
      return File(actual);
    } catch (_) {
      try {
        if (lease case _DownloadLease(direct: true, fileId: final int fileId)) {
          await _request(
            'cancelDownloadFile',
            {'file_id': fileId, 'only_if_pending': false},
            expects: 'ok',
            localCleanup: true,
          );
          await _releaseFile(lease);
        }
      } on Exception {
        // The original download failure is the actionable error.
      } finally {
        downloads.remove(ref);
      }
      rethrow;
    }
  });

  @override
  Future<void> releaseDownloadedDocument(StorageDocumentRef ref) =>
      _mapped(() async {
        final downloads = _downloads;
        final lease = downloads[ref];
        final path = lease?.path;
        final fileId = lease?.fileId;
        if (lease == null ||
            !identical(lease.owner, _downloadOwner) ||
            lease.releasing ||
            path == null ||
            fileId == null) {
          return;
        }
        lease.releasing = true;
        try {
          if (!lease.direct) _requireScope(ref.topic.scope);
          await _releaseFile(lease);
        } finally {
          downloads.remove(ref);
        }
      });

  Future<void> _releaseFile(_DownloadLease lease) async {
    final fileId = lease.fileId!;
    final result = await _request(
      'getFile',
      {'file_id': fileId},
      expects: 'file',
      localCleanup: lease.direct,
    );
    if (result['id'] != fileId) _malformed();
    final local = _map(result['local']);
    final path = local?['path'];
    if (local?['can_be_deleted'] != true || path is! String || path.isEmpty)
      return;
    final current = await _canonicalCachePath(path);
    if (current == null ||
        (lease.path != null && current != lease.path) ||
        (lease.path == null &&
            _downloads.values.any((other) => other.path == current)) ||
        (!lease.direct && local?['is_downloading_completed'] != true))
      return;
    await _request(
      'deleteFile',
      {'file_id': fileId},
      expects: 'ok',
      localCleanup: lease.direct,
    );
  }

  Future<String?> _canonicalCachePath(String path) async {
    final cache = downloadCache;
    if (cache == null ||
        await FileSystemEntity.type(path, followLinks: false) !=
            FileSystemEntityType.file) {
      return null;
    }
    final root = await cache.resolveSymbolicLinks();
    final actual = await File(path).resolveSymbolicLinks();
    final separator = Platform.pathSeparator;
    final prefix = root.endsWith(separator) ? root : '$root$separator';
    return actual.startsWith(prefix) ? actual : null;
  }

  @override
  Future<void> requireDocumentDeletionAllowed(StorageDocument document) =>
      _mapped(() async {
        final ref = document.ref;
        await _loadGroup(ref.topic.scope);
        final current = (await _loadDocument(ref, true, exact: true)).document;
        _permit(
          current.mediaKind == document.mediaKind &&
              current.name == document.name &&
              current.size == document.size &&
              document.revision != null &&
              current.revision == document.revision,
        );
        await _requireDocumentDeletion(ref);
      });

  Future<void> _requireDocumentDeletion(StorageDocumentRef ref) async {
    final properties = await _request('getMessageProperties', {
      'chat_id': ref.topic.scope.chatId,
      'message_id': ref.messageId,
    }, expects: 'messageProperties');
    _permit(properties['can_be_deleted_for_all_users'] == true);
  }

  @override
  Future<void> requireDirectFileAccess(StorageDocument document) =>
      _mapped(() async {
        await _loadGroup(document.ref.topic.scope);
        await _checkDirectFile(document);
        final chat = await _request('getChat', {
          'chat_id': document.ref.topic.scope.chatId,
        }, expects: 'chat');
        final props = await _request('getMessageProperties', {
          'chat_id': document.ref.topic.scope.chatId,
          'message_id': document.ref.messageId,
        }, expects: 'messageProperties');
        _permit(
          chat['has_protected_content'] == false &&
              props['can_be_forwarded'] == true &&
              props['has_protected_content_by_current_user'] == false &&
              props['has_protected_content_by_other_user'] == false,
        );
      });

  Future<void> _checkDirectFile(StorageDocument document) async {
    final current = (await _loadDocument(
      document.ref,
      true,
      exact: true,
    )).document;
    _permit(
      document.revision != null &&
          current.revision == document.revision &&
          current.mediaKind == document.mediaKind &&
          current.name == document.name &&
          current.size == document.size,
    );
  }

  @override
  Future<void> deleteDirectFiles(
    List<StorageDocument> documents, {
    required bool confirmed,
  }) => _mapped(() async {
    _permit(confirmed && documents.isNotEmpty);
    final topic = documents.first.ref.topic;
    _permit(documents.every((document) => document.ref.topic == topic));
    await _loadGroup(topic.scope);
    for (final document in documents) {
      await _requireDocumentDeletion(document.ref);
      await _checkDirectFile(document);
    }
    await _deleteMessages(
      topic,
      documents.map((document) => document.ref.messageId).toSet().toList(),
    );
  });

  @override
  Future<void> deleteDocument(
    StorageDocumentRef ref, {
    required bool confirmed,
  }) => _mapped(() async {
    _permit(confirmed);
    await _loadGroup(ref.topic.scope);
    await _loadDocument(ref, false);
    await _requireDocumentDeletion(ref);
    await _deleteMessages(ref.topic, [ref.messageId]);
  });

  Future<void> _deleteMessages(StorageTopicRef topic, List<int> ids) async {
    await _request('deleteMessages', {
      'chat_id': topic.scope.chatId,
      'message_ids': ids,
      'revoke': true,
    }, expects: 'ok');
  }

  @override
  Stream<StorageChange> changes(StorageScope scope) async* {
    final loaded = await _mapped(() => _loadGroup(scope));
    await for (final update in _client.updates) {
      if (!_isAccountReady()) continue;
      final type = update['@type'];
      if (type == 'updateNewMessage' || type == 'updateMessageSendSucceeded') {
        final message = _map(update['message']);
        final topic = _map(message?['topic_id']);
        final topicId = topic?['forum_topic_id'];
        final messageId = message?['id'];
        if (message?['chat_id'] == scope.chatId &&
            topic?['@type'] == 'messageTopicForum' &&
            topicId is int &&
            messageId is int &&
            const {
              'messageDocument',
              'messagePhoto',
              'messageVideo',
            }.contains(_map(message?['content'])?['@type']) &&
            message?['sending_state'] == null) {
          yield (
            kind: StorageChangeKind.document,
            scope: scope,
            topicId: topicId,
            messageId: messageId,
          );
        }
      } else if (type == 'updateSupergroup' &&
          _map(update['supergroup'])?['id'] == loaded.supergroupId) {
        yield (
          kind: StorageChangeKind.group,
          scope: scope,
          topicId: null,
          messageId: null,
        );
      } else if (type == 'updateForumTopicInfo') {
        final info = _map(update['info']);
        final topicId = info?['forum_topic_id'];
        if (info?['chat_id'] == scope.chatId && topicId is int) {
          yield (
            kind: StorageChangeKind.topic,
            scope: scope,
            topicId: topicId,
            messageId: null,
          );
        }
      } else if (update['chat_id'] == scope.chatId) {
        if (type == 'updateChatTitle' ||
            type == 'updateChatPermissions' ||
            type == 'updateChatMessageAutoDeleteTime') {
          yield (
            kind: StorageChangeKind.group,
            scope: scope,
            topicId: null,
            messageId: null,
          );
        } else if (type == 'updateMessageContent' ||
            type == 'updateMessageEdited') {
          final id = update['message_id'];
          if (id is int) {
            yield (
              kind: StorageChangeKind.document,
              scope: scope,
              topicId: null,
              messageId: id,
            );
          }
        } else if (type == 'updateDeleteMessages' &&
            update['from_cache'] == false &&
            update['is_permanent'] == true) {
          final ids = update['message_ids'];
          if (ids is List) {
            for (final id in ids.whereType<int>()) {
              yield (
                kind: StorageChangeKind.removed,
                scope: scope,
                topicId: null,
                messageId: id,
              );
            }
          }
        }
      }
    }
  }

  Future<TdlibJson> _request(
    String type,
    TdlibJson fields, {
    required String expects,
    Duration timeout = const Duration(seconds: 30),
    bool localCleanup = false,
  }) async {
    if (!localCleanup) {
      _requireReady();
      final remaining = _floodDeadline[_client]?.difference(DateTime.now());
      if (remaining != null && remaining > Duration.zero) {
        throw TdlibRequestError(429, retryAfter: remaining);
      }
    }
    try {
      final result = await _client.request({
        '@type': type,
        ...fields,
      }, timeout: localCleanup ? const Duration(seconds: 5) : timeout);
      if (!localCleanup) _requireReady();
      if (result['@type'] != expects) _malformed();
      return result;
    } on TdlibRequestError catch (error) {
      if (!localCleanup && error.code == 429) {
        final end = DateTime.now().add(
          error.retryAfter ?? const Duration(seconds: 30),
        );
        final existing = _floodDeadline[_client];
        if (existing == null || end.isAfter(existing))
          _floodDeadline[_client] = end;
      }
      rethrow;
    }
  }

  void _requireScope(StorageScope scope) {
    if (scope.accountId != accountId ||
        scope.accountId <= 0 ||
        scope.chatId >= 0) {
      throw const StorageTransportException(StorageTransportProblem.outOfScope);
    }
    _requireReady();
  }

  void _requireReady() {
    if (!_isAccountReady()) {
      throw const StorageTransportException(
        StorageTransportProblem.unavailable,
      );
    }
  }

  static void _permit(bool allowed) {
    if (!allowed)
      throw const StorageTransportException(StorageTransportProblem.forbidden);
  }

  static Future<({String name, int size})> _staged(File file) async {
    if (await FileSystemEntity.type(file.path, followLinks: false) !=
        FileSystemEntityType.file) {
      throw const StorageTransportException(
        StorageTransportProblem.invalidDocument,
      );
    }
    final input = await file.open();
    try {
      final size = await input.length();
      if (size < TvlHeader.length + 26 || size > TvlHeader.maxFragmentBytes) {
        throw const StorageTransportException(
          StorageTransportProblem.invalidDocument,
        );
      }
      final name = file.uri.pathSegments.last;
      final header = TvlHeader.decode(await input.read(TvlHeader.length));
      final canonicalName = header.fileName;
      final isFolderRecord =
          header.kind == TvlKind.backup &&
          size <= folderRecordMaxBytes &&
          folderRecordName.stringMatch(name) == name &&
          canonicalName.substring(0, 32) == name.substring(0, 32);
      if (canonicalName != name && !isFolderRecord) {
        throw const StorageTransportException(
          StorageTransportProblem.invalidDocument,
        );
      }
      return (name: name, size: size);
    } on TvlException {
      throw const StorageTransportException(
        StorageTransportProblem.invalidDocument,
      );
    } finally {
      await input.close();
    }
  }

  static Future<T> _mapped<T>(Future<T> Function() operation) async {
    try {
      return await operation();
    } on TdlibRequestError catch (error) {
      throw _failure(error);
    } on TdlibUnavailable {
      throw const StorageTransportException(
        StorageTransportProblem.unavailable,
      );
    } on TimeoutException {
      throw const StorageTransportException(
        StorageTransportProblem.outcomeUnknown,
      );
    } on FileSystemException {
      throw const StorageTransportException(
        StorageTransportProblem.invalidDocument,
      );
    }
  }

  static StorageTransportException _failure(TdlibRequestError error) =>
      StorageTransportException(switch (error.code) {
        401 => StorageTransportProblem.unavailable,
        403 => StorageTransportProblem.forbidden,
        404 => StorageTransportProblem.notFound,
        429 => StorageTransportProblem.rateLimited,
        _ => StorageTransportProblem.failed,
      }, retryAfter: error.retryAfter);

  static TdlibJson? _map(Object? value) => value is TdlibJson ? value : null;
  static List<Object?> _list(Object? value) =>
      value is List<Object?> ? value : _malformed();
  static int _integer(Object? value) => value is int ? value : _malformed();
  static String _string(Object? value) =>
      value is String ? value : _malformed();
  static Never _malformed() => throw const StorageTransportException(
    StorageTransportProblem.malformedResponse,
  );
}

StorageTransportException _sendFailure(TdlibJson? error, TdlibJson? state) {
  final diagnostic = error?['message'];
  final retry = state?['retry_after'];
  final seconds =
      retry is num && retry.isFinite && retry > 0 && retry <= 0x7fffffff
      ? retry.ceil()
      : null;
  final match = diagnostic is String
      ? RegExp(
          r'^(?:Too Many Requests: retry after |FLOOD_WAIT_)([0-9]{1,10})$',
        ).firstMatch(diagnostic)
      : null;
  final delay = seconds ?? (match == null ? null : int.parse(match.group(1)!));
  return StorageTransportException(switch ((error?['code'], diagnostic)) {
    (_, 'PREMIUM_ACCOUNT_REQUIRED') => StorageTransportProblem.premiumRequired,
    (429, _) => StorageTransportProblem.rateLimited,
    (403, _) => StorageTransportProblem.forbidden,
    _ =>
      delay != null
          ? StorageTransportProblem.rateLimited
          : StorageTransportProblem.failed,
  }, retryAfter: delay == null ? null : Duration(seconds: delay));
}

/// Receives final outcomes by old temporary ID even when an update arrives
/// before the sendMessage response. Entries live only for this submission.
final class _DownloadLease {
  _DownloadLease(this.owner);

  final Object owner;
  int? fileId;
  String? path;
  bool releasing = false;
  bool direct = false;
}

final class _SendWatch {
  _SendWatch(
    Stream<TdlibJson> updates,
    this.topic,
    this.name,
    this.size,
    this.timeout,
    this.isReady, {
    this.direct,
  }) {
    _subscription = updates.listen(_onUpdate, onDone: () => _finishUnknown());
    // This may resolve before the caller can journal the temporary ID.
    // Observe errors immediately while preserving the future for the caller.
    unawaited(_result.future.then<void>((_) {}, onError: (Object _) {}));
  }

  final StorageTopicRef topic;
  final String name;
  final int size;
  final Duration timeout;
  final bool Function() isReady;
  final StorageMediaKind? direct;
  final _result = Completer<StorageDocument>();
  final _early = <int, TdlibJson>{};
  late final StreamSubscription<TdlibJson> _subscription;
  Timer? _timer;
  int? _id;

  bool get hasOutcome => _result.isCompleted;

  StorageDocument requireMatch(TdlibJson message) {
    final document = TdlibStorageTransport._document(
      topic,
      message,
      allowPending: true,
      includeNonstandardName: direct != null,
    )?.document;
    if (message['is_outgoing'] != true ||
        document == null ||
        (direct == null && (document.name != name || document.size != size)) ||
        (direct != null &&
            (document.mediaKind != direct ||
                (message['sending_state'] == null && document.size != size)))) {
      throw const StorageTransportException(
        StorageTransportProblem.outcomeUnknown,
      );
    }
    return document;
  }

  Future<StorageDocument> forId(int id) {
    _id = id;
    final early = _early[id];
    _early.clear();
    if (early != null) {
      _onUpdate(early);
    } else if (!_result.isCompleted) {
      _timer = Timer(timeout, _finishUnknown);
    }
    return _result.future;
  }

  void _onUpdate(TdlibJson update) {
    if (_result.isCompleted) return;
    final kind = update['@type'];
    if (kind != 'updateMessageSendSucceeded' &&
        kind != 'updateMessageSendFailed')
      return;
    final old = update['old_message_id'];
    final message = TdlibStorageTransport._map(update['message']);
    if (old is! int ||
        message == null ||
        message['chat_id'] != topic.scope.chatId)
      return;
    final id = _id;
    if (id == null) {
      final content = TdlibStorageTransport._map(message['content']);
      final document = TdlibStorageTransport._map(content?['document']);
      if (_early.length < 32 &&
          message['is_outgoing'] == true &&
          TdlibStorageTransport._map(message['topic_id'])?['forum_topic_id'] ==
              topic.topicId &&
          (direct != null || document?['file_name'] == name)) {
        _early[old] = update;
      }
      return;
    }
    if (old != id) return;
    try {
      if (!isReady())
        throw const StorageTransportException(
          StorageTransportProblem.outcomeUnknown,
        );
      final result = requireMatch(message);
      final state = TdlibStorageTransport._map(message['sending_state']);
      if (kind == 'updateMessageSendFailed') {
        throw _sendFailure(TdlibStorageTransport._map(update['error']), state);
      }
      if (state != null || result.ref.messageId == old) {
        throw const StorageTransportException(
          StorageTransportProblem.outcomeUnknown,
        );
      }
      _result.complete(result);
    } on Exception catch (error) {
      _result.completeError(error);
    }
    unawaited(dispose());
  }

  void _finishUnknown() {
    if (!_result.isCompleted) {
      _result.completeError(
        const StorageTransportException(StorageTransportProblem.outcomeUnknown),
      );
    }
    unawaited(dispose());
  }

  Future<void> dispose() {
    _timer?.cancel();
    _early.clear();
    return _subscription.cancel();
  }
}
