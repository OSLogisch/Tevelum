import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tevelum/services/storage_transport.dart';
import 'package:tevelum/services/telegram_direct_files.dart';
import 'package:tvl_core/tvl_core.dart';

const _topic = (scope: (accountId: 7, chatId: -100123), topicId: 3);
StorageDocument _doc(String name) => StorageDocument(
  ref: (topic: _topic, messageId: 21),
  name: name,
  size: 4,
  sentAt: DateTime.utc(2026),
  revision: '0:synthetic',
);

void main() {
  test(
    'a new Telegram media revision cannot inherit a destructive selection',
    () {
      final original = _doc('plain.pdf');
      final modified = StorageDocument(
        ref: original.ref,
        name: original.name,
        size: original.size,
        sentAt: original.sentAt,
        revision: '1:other',
      );
      final id = TelegramDirectFiles.id(original);
      expect(id.length, 32);
      expect(TelegramDirectFiles.messageId(id), original.ref.messageId);
      expect(TelegramDirectFiles.id(modified), isNot(id));
      expect(TelegramDirectFiles.messageId('0' * 32), isNull);
    },
  );

  test('never exposes a renamed TVL container as plaintext', () async {
    final root = await Directory.systemTemp.createTemp('direct-file-');
    addTearDown(() => root.delete(recursive: true));
    final fixture = await File(
      '${root.path}/file',
    ).writeAsBytes([84, 86, 76, 0]);
    final storage = _DirectStorage(fixture);
    final service = TelegramDirectFiles(storage);
    await expectLater(
      service.use(_doc('renamed.pdf'), (_) async => fail('TVL bytes escaped')),
      throwsA(
        isA<TvlException>().having(
          (error) => error.code,
          'code',
          TvlErrorCode.authenticationFailed,
        ),
      ),
    );
    expect(storage.downloads, 1);
    expect(storage.releases, 1);
  });

  test('does not download internal artifacts or protected messages', () async {
    final storage = _DirectStorage(File('unused'))..protected = true;
    final service = TelegramDirectFiles(storage);
    await expectLater(
      service.use(_doc('0' * 32 + '_000001.tvlf'), (_) async {}),
      throwsA(isA<StorageTransportException>()),
    );
    await expectLater(
      service.use(_doc('file.txt'), (_) async {}),
      throwsA(isA<StorageTransportException>()),
    );
    expect(storage.downloads, 0);
  });
}

final class _DirectStorage implements StorageTransport, StorageDirectFiles {
  _DirectStorage(this.file);
  final File file;
  var downloads = 0;
  var releases = 0;
  var protected = false;

  @override
  Future<void> requireDirectFileAccess(StorageDocument document) async {
    if (protected)
      throw const StorageTransportException(StorageTransportProblem.forbidden);
  }

  @override
  Future<File> downloadDocument(
    StorageDocumentRef ref, {
    bool includeNonstandardName = false,
  }) async {
    downloads++;
    return file;
  }

  @override
  Future<void> releaseDownloadedDocument(StorageDocumentRef ref) async {
    releases++;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
