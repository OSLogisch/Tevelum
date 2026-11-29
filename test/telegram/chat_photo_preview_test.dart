import 'package:flutter_test/flutter_test.dart';
import 'package:tevelum/adapters/telegram/tdlib_client.dart';
import 'package:tevelum/adapters/telegram/tdlib_text_chats.dart';

TdlibJson _photoMessage({
  bool secret = false,
  bool spoiler = false,
  int width = 800,
  int size = 4096,
}) => {
  'id': 4,
  'is_outgoing': false,
  'content': {
    '@type': 'messagePhoto',
    'is_secret': secret,
    'has_spoiler': spoiler,
    'caption': {'text': 'Ein Foto'},
    'photo': {
      'sizes': [
        {
          'width': width,
          'height': 600,
          'photo': {
            'id': 50,
            'size': size,
            'local': {'can_be_downloaded': true},
          },
        },
      ],
    },
  },
};

void main() {
  test('ordinary bounded photos are offered as an explicit preview', () {
    expect(TdlibTextChats.readMessage(_photoMessage()), (
      id: 4,
      text: 'Ein Foto',
      outgoing: false,
      hasPhoto: true,
      documentName: null,
      replyTo: null,
    ));
  });

  test('protected, expiring and oversized photos do not offer previews', () {
    for (final message in [
      _photoMessage(secret: true),
      _photoMessage(spoiler: true),
      _photoMessage(width: 2000),
      _photoMessage(size: 10 * 1024 * 1024),
      {..._photoMessage(), 'auto_delete_in': 5.0},
      {..._photoMessage(), 'self_destruct_type': {}},
      {..._photoMessage(), 'ephemeral_content': {}},
      {..._photoMessage(), 'restriction_info': {}},
      {..._photoMessage(), 'topic_id': {}},
    ]) {
      expect(TdlibTextChats.readMessage(message), isNull);
    }
  });
}
