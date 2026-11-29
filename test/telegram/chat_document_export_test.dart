import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tevelum/adapters/telegram/tdlib_client.dart';
import 'package:tevelum/adapters/telegram/tdlib_text_chats.dart';

const _chatId = -7;
const _messageId = 24;
const _fileId = 42;
const _bytes = [1, 2, 3, 4];

TdlibJson _message({String name = 'Dokument.pdf'}) => {
  '@type': 'message',
  'id': _messageId,
  'chat_id': _chatId,
  'content': {
    '@type': 'messageDocument',
    'caption': {'text': 'Ein Dokument'},
    'document': {
      'file_name': name,
      'document': {
        'id': _fileId,
        'size': _bytes.length,
        'local': {'can_be_downloaded': true},
      },
    },
  },
};

final class _MediaClient extends TdlibClient {
  _MediaClient(this.file) : super(() => throw UnimplementedError());

  final File file;
  bool protected = false;
  int downloads = 0;

  @override
  Future<TdlibJson> request(
    TdlibJson request, {
    Duration timeout = const Duration(seconds: 30),
  }) async => switch (request['@type']) {
    'getChat' => {
      '@type': 'chat',
      'id': _chatId,
      'type': {'@type': 'chatTypeBasicGroup'},
    },
    'getMessageProperties' => {
      '@type': 'messageProperties',
      'can_be_saved': !protected,
      'has_protected_content_by_current_user': false,
      'has_protected_content_by_other_user': protected,
    },
    'getMessage' => _message(),
    'downloadFile' => _download(),
    _ => throw StateError('Unexpected TDLib request'),
  };

  TdlibJson _download() {
    downloads++;
    return {
      '@type': 'file',
      'id': _fileId,
      'size': _bytes.length,
      'local': {'path': file.path, 'is_downloading_completed': true},
    };
  }
}

void main() {
  late Directory fixture;
  late Directory cache;
  late Directory staging;

  setUp(() async {
    fixture = await Directory.systemTemp.createTemp('tevelum-chat-media-');
    cache = await Directory('${fixture.path}/cache').create();
    staging = await Directory('${fixture.path}/stage').create();
    addTearDown(() => fixture.delete(recursive: true));
  });

  Future<File> stage(_MediaClient client) {
    final chats = TdlibTextChats(
      client,
      isReady: () => true,
      mediaCache: cache,
    );
    return chats.stageDocument(
      _chatId,
      _messageId,
      staging,
      isActive: () => true,
      availableBytes: () async => 64,
    );
  }

  test('protected documents are rejected before a network download', () async {
    final client = _MediaClient(File('${cache.path}/file'))..protected = true;
    await expectLater(stage(client), throwsStateError);
    expect(client.downloads, 0);
    expect(await staging.list().toList(), isEmpty);
  });

  test('a TDLib reply cannot stage a file outside the media cache', () async {
    final outside = await File('${fixture.path}/outside').writeAsBytes(_bytes);
    final client = _MediaClient(outside);
    await expectLater(stage(client), throwsStateError);
    expect(await staging.list().toList(), isEmpty);
  });

  test('a permitted document stages under its validated file name', () async {
    final downloaded = await File('${cache.path}/file').writeAsBytes(_bytes);
    final staged = await stage(_MediaClient(downloaded));
    expect(staged.path, '${staging.path}/Dokument.pdf');
    expect(await staged.readAsBytes(), _bytes);
    expect(TdlibTextChats.readMessage(_message(name: '../unsafe.pdf')), isNull);
  });
}
