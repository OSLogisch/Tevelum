import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:tevelum/adapters/telegram/tdlib_client.dart';
import 'package:tevelum/adapters/telegram/tdlib_storage_transport.dart';
import 'package:tevelum/services/storage_transport.dart';
import 'package:tvl_core/tvl_core.dart';

const _scope = (accountId: 7, chatId: -100123);
const _topic = (scope: _scope, topicId: 1);
const _name = '00000000000000000000000000000000.tvlm';
const _size = TvlHeader.length + 26;
const _pending = (
  topic: _topic,
  temporaryMessageId: 301,
  fileName: _name,
  size: _size,
);

class _Wire implements TdlibWire {
  final _messages = StreamController<TdlibJson>.broadcast(sync: true);
  final calls = <TdlibJson>[];
  final responders = <String, TdlibJson Function(TdlibJson)>{};

  @override
  Stream<TdlibJson> get messages => _messages.stream;

  @override
  Future<void> start() async {}

  void update(TdlibJson update) => _messages.add(update);

  @override
  void send(TdlibJson request) {
    calls.add(request);
    if (request['@type'] == 'close') {
      update({
        '@type': 'updateAuthorizationState',
        'authorization_state': {'@type': 'authorizationStateClosed'},
      });
      unawaited(_messages.close());
      return;
    }
    final responder = responders[request['@type']];
    if (responder == null) {
      throw StateError('Unexpected request: ${request['@type']}');
    }
    update({...responder(request), '@extra': request['@extra']});
  }
}

TdlibJson _chat(int id, int supergroup) => {
  '@type': 'chat',
  'id': id,
  'type': {
    '@type': 'chatTypeSupergroup',
    'supergroup_id': supergroup,
    'is_channel': false,
  },
  'title': 'Private forum',
  'permissions': {'can_send_documents': true, 'can_create_topics': true},
  'message_auto_delete_time': 300,
};

TdlibJson _group(int id, {bool public = false, bool moderator = true}) => {
  '@type': 'supergroup',
  'id': id,
  'is_forum': true,
  'is_channel': false,
  'is_direct_messages_group': false,
  'has_location': false,
  'paid_message_star_count': 0,
  'usernames': public
      ? {
          'active_usernames': ['fixture-public'],
        }
      : null,
  'status': moderator
      ? {
          '@type': 'chatMemberStatusAdministrator',
          'rights': {'can_manage_topics': true, 'can_delete_messages': true},
        }
      : {'@type': 'chatMemberStatusMember'},
  'member_count': 4,
};

TdlibJson _topicInfo({int id = 1, bool closed = false}) => {
  '@type': 'forumTopicInfo',
  'chat_id': _scope.chatId,
  'forum_topic_id': id,
  'name': id == 1 ? 'General' : 'Documents',
  'is_general': id == 1,
  'is_closed': closed,
};

TdlibJson _message(
  int id, {
  int chatId = -100123,
  int topicId = 1,
  String name = _name,
  bool pending = false,
  int fileId = 9,
  int size = _size,
}) => {
  '@type': 'message',
  'id': id,
  'chat_id': chatId,
  'is_outgoing': true,
  'topic_id': {'@type': 'messageTopicForum', 'forum_topic_id': topicId},
  'date': 1700000000,
  'sending_state': pending ? {'@type': 'messageSendingStatePending'} : null,
  'content': {
    '@type': 'messageDocument',
    'document': {
      '@type': 'document',
      'file_name': name,
      'document': {'@type': 'file', 'id': fileId, 'size': size},
    },
  },
};

TypeMatcher<StorageTransportException> _problem(
  StorageTransportProblem problem,
) => isA<StorageTransportException>().having(
  (e) => e.problem,
  'problem',
  problem,
);

Future<File> _staged() async {
  final directory = await Directory.systemTemp.createTemp('tvl-transport-');
  addTearDown(() => directory.delete(recursive: true));
  final header = TvlHeader(
    kind: TvlKind.manifest,
    objectId: Uint8List(16),
    fragmentNumber: 0,
    streamHeader: Uint8List(24),
  );
  return File(
    '${directory.path}/$_name',
  ).writeAsBytes([...header.encode(), ...Uint8List(26)]);
}

void main() {
  late _Wire wire;
  late TdlibClient client;
  late TdlibStorageTransport transport;
  late bool ready;

  setUp(() async {
    ready = true;
    wire = _Wire();
    wire.responders.addAll({
      'getChat': (request) {
        final id = request['chat_id']! as int;
        return _chat(id, -id);
      },
      'getSupergroup': (request) => _group(request['supergroup_id']! as int),
      'getForumTopic': (request) => {
        '@type': 'forumTopic',
        'info': _topicInfo(id: request['forum_topic_id']! as int),
      },
    });
    client = TdlibClient(() => wire);
    await client.start();
    transport = TdlibStorageTransport(
      client,
      accountId: _scope.accountId,
      isAccountReady: () => ready,
      confirmationTimeout: const Duration(milliseconds: 100),
    );
    addTearDown(client.close);
  });

  test(
    'lists directly sent documents, photos and videos without downloading',
    () async {
      final photo = _message(101)
        ..['content'] = {
          '@type': 'messagePhoto',
          'photo': {
            'sizes': [
              {
                'width': 20,
                'height': 20,
                'photo': {'id': 21, 'size': 110},
              },
              {
                'width': 200,
                'height': 200,
                'photo': {'id': 22, 'size': 911},
              },
            ],
          },
        };
      final video = _message(102)
        ..['content'] = {
          '@type': 'messageVideo',
          'video': {
            'file_name': 'Sonnenaufgang.mp4',
            'mime_type': 'video/mp4',
            'video': {'id': 23, 'size': 1240},
          },
        };
      wire.responders['getForumTopicHistory'] = (_) => {
        '@type': 'messages',
        'messages': [
          video,
          photo,
          _message(100, name: 'Notizen.txt', size: 15),
        ],
      };
      final result = await transport.listTopicHistory(_topic);
      expect(
        result.items.map(
          (document) => (document.mediaKind, document.name, document.size),
        ),
        [
          (StorageMediaKind.video, 'Sonnenaufgang.mp4', 1240),
          (StorageMediaKind.photo, 'Bild-101.jpg', 911),
          (StorageMediaKind.document, 'Notizen.txt', 15),
        ],
      );
      expect(
        wire.calls.where((call) => call['@type'] == 'downloadFile'),
        isEmpty,
      );
    },
  );

  test(
    'reuses the verified Telegram file ID without uploading local bytes',
    () async {
      const from = (scope: _scope, topicId: 11);
      const target = (scope: _scope, topicId: 12);
      TdlibJson shared(int id, int topic) {
        final message = _message(id, topicId: topic);
        final content = message['content'] as TdlibJson;
        final document = content['document'] as TdlibJson;
        final file = document['document'] as TdlibJson;
        file['remote'] = {'unique_id': 'verified-fixture'};
        return {...message, 'edit_date': 0};
      }

      wire.responders['getChat'] = (_) => {
        ..._chat(_scope.chatId, -_scope.chatId),
        'has_protected_content': false,
      };
      wire.responders['getMessage'] = (_) => shared(29, 11);
      wire.responders['getMessageProperties'] = (_) => {
        '@type': 'messageProperties',
        'can_be_forwarded': true,
        'has_protected_content_by_current_user': false,
        'has_protected_content_by_other_user': false,
      };
      wire.responders['sendMessage'] = (request) {
        final content = request['input_message_content'] as TdlibJson;
        final document = content['document'] as TdlibJson;
        expect(document['@type'], 'inputDocument');
        expect(document['document'], {'@type': 'inputFileId', 'id': 9});
        return shared(30, 12);
      };
      final source = await transport.inspectDocument((
        topic: from,
        messageId: 29,
      ));
      final confirmed = await (await transport.reuseDocument(
        source,
        target,
      )).confirmed;
      expect(confirmed.ref, (topic: target, messageId: 30));
      expect(confirmed.revision, source.revision);
      wire.responders['getMessageProperties'] = (_) => {
        '@type': 'messageProperties',
        'can_be_forwarded': false,
      };
      await expectLater(
        transport.reuseDocument(source, target),
        throwsA(_problem(StorageTransportProblem.forbidden)),
      );
      expect(
        wire.calls.where((call) => call['@type'] == 'sendMessage'),
        hasLength(1),
      );
    },
  );

  test(
    'copies a direct photo on Telegram and correlates its pending send',
    () async {
      const sourceTopic = (scope: _scope, topicId: 11);
      const target = (scope: _scope, topicId: 12);
      TdlibJson photo(int id, int topic, {bool pending = false}) => {
        ..._message(id, topicId: topic, pending: pending),
        'edit_date': 0,
        'content': {
          '@type': 'messagePhoto',
          'photo': {
            'sizes': [
              {
                'width': 50,
                'height': 60,
                'photo': {
                  '@type': 'file',
                  'id': 12,
                  'size': 89,
                  'remote': {'unique_id': 'same-media'},
                },
              },
            ],
          },
        },
      };
      wire.responders['getChat'] = (_) => {
        ..._chat(_scope.chatId, -_scope.chatId),
        'has_protected_content': false,
      };
      wire.responders['getMessage'] = (_) => photo(78, 11);
      wire.responders['getMessageProperties'] = (_) => {
        '@type': 'messageProperties',
        'can_be_forwarded': true,
        'has_protected_content_by_current_user': false,
        'has_protected_content_by_other_user': false,
      };
      wire.responders['sendMessage'] = (request) {
        final content = request['input_message_content'] as TdlibJson;
        expect(content['@type'], 'inputMessageForwarded');
        expect(content['message_id'], 78);
        expect((content['copy_options'] as TdlibJson)['send_copy'], isTrue);
        wire.update({
          '@type': 'updateMessageSendSucceeded',
          'old_message_id': 79,
          'message': photo(80, 12),
        });
        return photo(79, 12, pending: true);
      };
      final photoSource = await transport.inspectDocument((
        topic: sourceTopic,
        messageId: 78,
      ), includeNonstandardName: true);
      final receipt = await transport.copyDirectFile(photoSource, target);
      expect(receipt.pending?.temporaryMessageId, 79);
      final result = await receipt.confirmed;
      expect(result.ref, (topic: target, messageId: 80));
      expect(result.name, 'Bild-80.jpg');
      expect(result.revision, photoSource.revision);
    },
  );

  test('an unrelated topic message prevents final topic deletion', () async {
    const target = (scope: _scope, topicId: 12);
    wire.responders['getForumTopic'] = (_) => {
      '@type': 'forumTopic',
      'info': _topicInfo(id: 12, closed: true),
    };
    wire.responders['getForumTopicHistory'] = (_) => {
      '@type': 'messages',
      'messages': [
        {
          ..._message(31, topicId: 12),
          'content': {'@type': 'messageText'},
        },
      ],
    };
    await expectLater(
      transport.deleteEmptyTopic(target),
      throwsA(_problem(StorageTransportProblem.forbidden)),
    );
    expect(
      wire.calls.where((call) => call['@type'] == 'deleteForumTopic'),
      isEmpty,
    );
  });

  test('lists private forums only and shows retention and rights', () async {
    wire.responders['getChats'] = (_) => {
      '@type': 'chats',
      'chat_ids': [_scope.chatId, -100124, 12],
    };
    wire.responders['loadChats'] = (_) => {'@type': 'error', 'code': 404};
    wire.responders['getSupergroup'] = (request) {
      final id = request['supergroup_id']! as int;
      return _group(id, public: id == 100124);
    };
    wire.responders['getSupergroupFullInfo'] = (_) => {
      '@type': 'supergroupFullInfo',
      'member_count': 9,
    };

    final page = await transport.listGroups();
    expect(page.items.map((group) => group.scope), [_scope]);
    expect(page.next, (archived: true, scanned: 0));
    final inspected = await transport.inspectGroup(_scope);
    expect(inspected.memberCount, 9);
    expect(inspected.autoDelete, const Duration(minutes: 5));
    expect(inspected.canManageTopics, isTrue);
  });

  test('offline and foreign-account requests do not call TDLib', () async {
    ready = false;
    await expectLater(
      transport.inspectGroup(_scope),
      throwsA(_problem(StorageTransportProblem.unavailable)),
    );
    ready = true;
    await expectLater(
      transport.listTopics((accountId: 999, chatId: _scope.chatId)),
      throwsA(_problem(StorageTransportProblem.outOfScope)),
    );
    expect(wire.calls, isEmpty);
  });

  test('topics use server cursors and identify General by schema', () async {
    wire.responders['getForumTopics'] = (request) {
      expect(request['offset_date'], 123);
      expect(request['offset_message_id'], 400);
      expect(request['offset_forum_topic_id'], 3);
      return {
        '@type': 'forumTopics',
        'topics': [
          {'@type': 'forumTopic', 'info': _topicInfo()},
        ],
        'next_offset_date': 0,
        'next_offset_message_id': 0,
        'next_offset_forum_topic_id': 0,
      };
    };
    final page = await transport.listTopics(
      _scope,
      cursor: (date: 123, messageId: 400, topicId: 3),
    );
    expect(page.items.single.ref, _topic);
    expect(page.items.single.isGeneral, isTrue);
    expect(page.next, isNull);
  });

  test('resolves a renamed bound topic by its exact scoped ID', () async {
    const ref = (scope: _scope, topicId: 5);
    final topic = await transport.inspectTopic(ref);
    expect(topic.ref, ref);
    expect(topic.name, 'Documents');
    wire.responders['getForumTopic'] = (_) => {
      '@type': 'forumTopic',
      'info': _topicInfo(id: 6),
    };
    await expectLater(
      transport.inspectTopic(ref),
      throwsA(
        isA<StorageTransportException>().having(
          (error) => error.problem,
          'problem',
          StorageTransportProblem.malformedResponse,
        ),
      ),
    );
  });

  test('document inspection separates absence from invalid identity', () async {
    const ref = (topic: _topic, messageId: 44);
    wire.responders['getMessage'] = (_) => _message(44, topicId: 2);
    await expectLater(
      transport.inspectDocument(ref),
      throwsA(_problem(StorageTransportProblem.invalidDocument)),
    );
    wire.responders['getMessage'] = (_) => _message(44, name: 'changed.bin');
    await expectLater(
      transport.inspectDocument(ref),
      throwsA(_problem(StorageTransportProblem.invalidDocument)),
    );
    wire.responders['getMessage'] = (_) => {'@type': 'error', 'code': 404};
    await expectLater(
      transport.inspectDocument(ref),
      throwsA(_problem(StorageTransportProblem.notFound)),
    );
    wire.responders['getChat'] = (_) => {'@type': 'error', 'code': 404};
    await expectLater(
      transport.inspectDocument(ref),
      throwsA(_problem(StorageTransportProblem.outOfScope)),
    );
  });

  test(
    'document pages discard cross-topic, foreign and pending messages',
    () async {
      wire.responders['searchChatMessages'] = (request) {
        expect(request['topic_id'], {
          '@type': 'messageTopicForum',
          'forum_topic_id': 1,
        });
        expect(request['from_message_id'], 1200);
        expect(request['limit'], 50);
        return {
          '@type': 'foundChatMessages',
          'next_from_message_id': 599,
          'messages': [
            _message(610, topicId: 2),
            _message(609, chatId: -100999),
            _message(608, pending: true),
            _message(607, name: 'unrelated.bin'),
            _message(600),
          ],
        };
      };
      final page = await transport.listDocuments(_topic, cursor: 1200);
      expect(page.next, 599);
      expect(page.items.single.ref, (topic: _topic, messageId: 600));
    },
  );

  test(
    'journals temporary ID even when its successful update arrives first',
    () async {
      wire.responders['sendMessage'] = (request) {
        final content = request['input_message_content']! as TdlibJson;
        expect(content['caption'], isNull);
        final input = content['document']! as TdlibJson;
        expect(input['thumbnail'], isNull);
        expect(input['disable_content_type_detection'], isTrue);
        wire.update({
          '@type': 'updateMessageSendSucceeded',
          'old_message_id': 999,
          'message': _message(9999),
        });
        wire.update({
          '@type': 'updateMessageSendSucceeded',
          'old_message_id': 301,
          'message': _message(400),
        });
        return _message(301, pending: true);
      };
      final receipt = await transport.sendDocument(_topic, await _staged());
      expect(receipt.pending, _pending);
      expect((await receipt.confirmed).ref.messageId, 400);
    },
  );

  test('marks a correlated sendMessage rate limit as a rejection', () async {
    wire.responders['sendMessage'] = (_) => {
      '@type': 'error',
      'code': 429,
      'message': 'FLOOD_WAIT_44',
    };
    await expectLater(
      transport.sendDocument(_topic, await _staged()),
      throwsA(
        isA<StorageTransportException>()
            .having((e) => e.rejectedBeforeAcceptance, 'rejected', isTrue)
            .having((e) => e.retryAfter, 'wait', const Duration(seconds: 44)),
      ),
    );
  });

  test(
    'shares a flood deadline across transports before issuing another request',
    () async {
      wire.responders['getChat'] = (_) => {
        '@type': 'error',
        'code': 429,
        'message': 'FLOOD_WAIT_44',
      };
      await expectLater(
        transport.inspectDocument((topic: _topic, messageId: 400)),
        throwsA(
          isA<StorageTransportException>().having(
            (error) => error.problem,
            'problem',
            StorageTransportProblem.rateLimited,
          ),
        ),
      );
      final calls = wire.calls.length;
      await expectLater(
        transport.listDocuments(_topic),
        throwsA(
          isA<StorageTransportException>().having(
            (error) => error.problem,
            'problem',
            StorageTransportProblem.rateLimited,
          ),
        ),
      );
      expect(wire.calls, hasLength(calls));
    },
  );

  test(
    'reconnects to a temporary ID and sanitizes an asynchronous rate limit',
    () async {
      wire.responders['getMessageLocally'] = (request) {
        expect(request['message_id'], _pending.temporaryMessageId);
        wire.update({
          '@type': 'updateMessageSendFailed',
          'old_message_id': 301,
          'message': _message(301, pending: true),
          'error': {'@type': 'error', 'code': 429, 'message': 'FLOOD_WAIT_44'},
        });
        return _message(301, pending: true);
      };
      await expectLater(
        transport.confirmSend(_pending),
        throwsA(
          isA<StorageTransportException>()
              .having(
                (error) => error.problem,
                'problem',
                StorageTransportProblem.rateLimited,
              )
              .having(
                (error) => error.retryAfter,
                'retry',
                const Duration(seconds: 44),
              )
              .having(
                (error) => error.rejectedBeforeAcceptance,
                'rejected',
                isFalse,
              ),
        ),
      );
      expect(
        wire.calls.where((call) => call['@type'] == 'sendMessage'),
        isEmpty,
      );
    },
  );

  test(
    'deletion rechecks topic and permission before sending a revoke',
    () async {
      wire.responders['getMessage'] = (_) => _message(600, topicId: 2);
      final document = (topic: _topic, messageId: 600);
      await expectLater(
        transport.deleteDocument(document, confirmed: false),
        throwsA(_problem(StorageTransportProblem.forbidden)),
      );
      expect(wire.calls, isEmpty);
      await expectLater(
        transport.deleteDocument(document, confirmed: true),
        throwsA(_problem(StorageTransportProblem.notFound)),
      );
      wire.responders['getMessage'] = (_) => _message(600);
      wire.responders['getMessageProperties'] = (_) => {
        '@type': 'messageProperties',
        'can_be_deleted_for_all_users': true,
      };
      wire.responders['deleteMessages'] = (_) => {'@type': 'ok'};
      await transport.deleteDocument(document, confirmed: true);
      expect(wire.calls.last['revoke'], isTrue);
      expect(wire.calls.last['message_ids'], [600]);
    },
  );

  test(
    'member pages return names and roles with no other user fields',
    () async {
      wire.responders['getSupergroupMembers'] = (request) {
        expect(request['offset'], 50);
        return {
          '@type': 'chatMembers',
          'total_count': 300,
          'members': [
            {
              'member_id': {'@type': 'messageSenderUser', 'user_id': 17},
              'status': {'@type': 'chatMemberStatusCreator'},
            },
          ],
        };
      };
      wire.responders['getUser'] = (_) => {
        '@type': 'user',
        'id': 17,
        'first_name': 'Example',
        'last_name': 'Person',
        'phone_number': 'synthetic private field',
      };
      final page = await transport.listGroupMembers(_scope, cursor: 50);
      expect(page.next, 51);
      expect(page.items.single, (
        userId: 17,
        displayName: 'Example Person',
        role: StorageMemberRole.owner,
      ));
    },
  );

  test(
    'download and cache release accept only the private cache path',
    () async {
      final root = await Directory.systemTemp.createTemp('transport-cache-');
      addTearDown(() => root.delete(recursive: true));
      final cache = await Directory('${root.path}/private').create();
      final external = await Directory('${root.path}/private-other').create();
      final local = await File(
        '${cache.path}/cached',
      ).writeAsBytes(Uint8List(_size));
      final outside = await File(
        '${external.path}/cached',
      ).writeAsBytes(Uint8List(_size));
      final scoped = TdlibStorageTransport(
        client,
        accountId: _scope.accountId,
        isAccountReady: () => ready,
        downloadCache: cache,
      );
      const ref = (topic: _topic, messageId: 600);
      wire.responders['getMessage'] = (_) => _message(600);
      File file = outside;
      TdlibJson nativeFile(TdlibJson _) => {
        '@type': 'file',
        'id': 9,
        'local': {
          'is_downloading_completed': true,
          'can_be_deleted': true,
          'path': file.path,
        },
      };
      wire.responders['downloadFile'] = nativeFile;
      wire.responders['getFile'] = nativeFile;
      wire.responders['deleteFile'] = (_) => {'@type': 'ok'};
      await expectLater(
        scoped.downloadDocument(ref),
        throwsA(_problem(StorageTransportProblem.invalidDocument)),
      );
      await scoped.releaseDownloadedDocument(ref);
      expect(
        wire.calls.where((call) => call['@type'] == 'deleteFile'),
        isEmpty,
      );
      file = local;
      expect(
        (await scoped.downloadDocument(ref)).path,
        await local.resolveSymbolicLinks(),
      );
      await scoped.releaseDownloadedDocument(ref);
      expect(wire.calls.last['@type'], 'deleteFile');
    },
  );

  test(
    'bounds the freshly resolved size before asking TDLib to download',
    () async {
      final cache = await Directory.systemTemp.createTemp('transport-bound-');
      addTearDown(() => cache.delete(recursive: true));
      final file = await File(
        '${cache.path}/cached',
      ).writeAsBytes(Uint8List(_size));
      final scoped = TdlibStorageTransport(
        client,
        accountId: _scope.accountId,
        isAccountReady: () => ready,
        downloadCache: cache,
      );
      const ref = (topic: _topic, messageId: 600);
      var size = _size;
      wire.responders['getMessage'] = (_) => _message(600, size: size);
      expect((await scoped.inspectDocument(ref)).size, _size);
      size = _size * 2;
      await expectLater(
        downloadStorageDocument(scoped, ref, maxBytes: _size),
        throwsA(_problem(StorageTransportProblem.invalidDocument)),
      );
      size = 0;
      await expectLater(
        downloadStorageDocument(scoped, ref, maxBytes: _size),
        throwsA(_problem(StorageTransportProblem.invalidDocument)),
      );
      expect(
        wire.calls.where((call) => call['@type'] == 'downloadFile'),
        isEmpty,
      );

      size = _size;
      wire.responders['downloadFile'] = (request) {
        expect(request['file_id'], 9);
        expect(request['limit'], _size);
        expect(request['offset'], 0);
        return _completedFile(9, file.path);
      };
      wire.responders['getFile'] = (_) => _completedFile(9, file.path);
      wire.responders['deleteFile'] = (_) => {'@type': 'ok'};
      expect(
        await downloadStorageDocument(scoped, ref, maxBytes: _size),
        isA<File>(),
      );
      await scoped.releaseDownloadedDocument(ref);
    },
  );

  test(
    'releases the leased native file after the message is replaced',
    () async {
      final cache = await Directory.systemTemp.createTemp(
        'transport-replacement-',
      );
      addTearDown(() => cache.delete(recursive: true));
      final old = await File(
        '${cache.path}/old',
      ).writeAsBytes(Uint8List(_size));
      final replacement = await File(
        '${cache.path}/replacement',
      ).writeAsBytes(Uint8List(_size));
      TdlibStorageTransport adapter() => TdlibStorageTransport(
        client,
        accountId: _scope.accountId,
        isAccountReady: () => ready,
        downloadCache: cache,
      );
      final scoped = adapter();
      final other = adapter();
      const ref = (topic: _topic, messageId: 600);
      const alias = (topic: _topic, messageId: 601);
      var activeFileId = 9;
      wire.responders['getMessage'] = (request) {
        final messageId = request['message_id']! as int;
        return _message(messageId, fileId: messageId == 601 ? 9 : activeFileId);
      };
      wire.responders['downloadFile'] = (request) {
        expect(request['file_id'], 9);
        return _completedFile(9, old.path);
      };
      wire.responders['getFile'] = (request) {
        expect(request['file_id'], 9);
        return _completedFile(9, old.path);
      };
      wire.responders['deleteFile'] = (request) {
        expect(request['file_id'], 9);
        return {'@type': 'ok'};
      };
      await scoped.downloadDocument(ref);
      await other.releaseDownloadedDocument(ref);
      await expectLater(
        other.downloadDocument(ref),
        throwsA(_problem(StorageTransportProblem.unavailable)),
      );
      await expectLater(
        other.downloadDocument(alias),
        throwsA(
          _problem(
            StorageTransportProblem.unavailable,
          ).having((error) => error.downloadInUse, 'active lease', isTrue),
        ),
      );
      activeFileId = 11;
      final requestsBeforeRelease = wire.calls.length;
      await scoped.releaseDownloadedDocument(ref);
      expect(
        wire.calls.skip(requestsBeforeRelease).map((call) => call['@type']),
        ['getFile', 'deleteFile'],
      );
      expect(await replacement.exists(), isTrue);
    },
  );

  test(
    'does not delete even a matching file ID if its local path changed',
    () async {
      final cache = await Directory.systemTemp.createTemp(
        'transport-reassigned-cache-',
      );
      addTearDown(() => cache.delete(recursive: true));
      final old = await File(
        '${cache.path}/old',
      ).writeAsBytes(Uint8List(_size));
      final changed = await File(
        '${cache.path}/changed',
      ).writeAsBytes(Uint8List(_size));
      final scoped = TdlibStorageTransport(
        client,
        accountId: _scope.accountId,
        isAccountReady: () => ready,
        downloadCache: cache,
      );
      const ref = (topic: _topic, messageId: 600);
      wire.responders['getMessage'] = (_) => _message(600);
      wire.responders['downloadFile'] = (_) => _completedFile(9, old.path);
      wire.responders['getFile'] = (_) => _completedFile(9, changed.path);
      await scoped.downloadDocument(ref);
      await scoped.releaseDownloadedDocument(ref);
      expect(
        wire.calls.where((call) => call['@type'] == 'deleteFile'),
        isEmpty,
      );
    },
  );

  test(
    'legacy download helper rejects oversize and releases its lease',
    () async {
      final cache = await Directory.systemTemp.createTemp(
        'transport-legacy-bound-',
      );
      addTearDown(() => cache.delete(recursive: true));
      final file = await File(
        '${cache.path}/cached',
      ).writeAsBytes(Uint8List(2));
      final legacy = _LegacyDownload(file);
      const ref = (topic: _topic, messageId: 600);
      await expectLater(
        downloadStorageDocument(legacy, ref, maxBytes: 1),
        throwsA(_problem(StorageTransportProblem.invalidDocument)),
      );
      expect(legacy.released, [ref]);
    },
  );

  test(
    'an absent temporary ID requires reconciliation without resending',
    () async {
      wire.responders['getMessageLocally'] = (_) => {
        '@type': 'error',
        'code': 404,
      };
      await expectLater(
        transport.confirmSend(_pending),
        throwsA(_problem(StorageTransportProblem.notFound)),
      );
      expect(
        wire.calls.where((call) => call['@type'] == 'sendMessage'),
        isEmpty,
      );
    },
  );

  test(
    'manifest edits require media permission and return the same message',
    () async {
      final staged = await _staged();
      const ref = (topic: _topic, messageId: 600);
      wire.responders['getMessage'] = (_) => _message(600);
      var canEdit = false;
      wire.responders['getMessageProperties'] = (_) => {
        '@type': 'messageProperties',
        'can_edit_media': canEdit,
      };
      wire.responders['editMessageMedia'] = (request) {
        expect(request['chat_id'], _scope.chatId);
        expect(request['message_id'], 600);
        return _message(600);
      };
      await expectLater(
        transport.replaceManifest(ref, staged),
        throwsA(_problem(StorageTransportProblem.forbidden)),
      );
      expect(
        wire.calls.where((call) => call['@type'] == 'editMessageMedia'),
        isEmpty,
      );
      canEdit = true;
      expect((await transport.replaceManifest(ref, staged)).ref, ref);
    },
  );
}

TdlibJson _completedFile(int id, String path) => {
  '@type': 'file',
  'id': id,
  'local': {
    'is_downloading_completed': true,
    'can_be_deleted': true,
    'path': path,
  },
};

final class _LegacyDownload implements StorageTransport {
  _LegacyDownload(this.file);

  final File file;
  final released = <StorageDocumentRef>[];

  @override
  Future<File> downloadDocument(
    StorageDocumentRef ref, {
    bool includeNonstandardName = false,
  }) async => file;

  @override
  Future<void> releaseDownloadedDocument(StorageDocumentRef ref) async {
    released.add(ref);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
