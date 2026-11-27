@TestOn('linux')
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:tevelum/services/backup_snapshot.dart';
import 'package:tevelum/services/local_vault.dart';
import 'package:tevelum/services/storage_transport.dart';
import 'package:tevelum/services/telegram_backup_jobs.dart';
import 'package:tvl_core/tvl_core.dart';

const _group = (accountId: 7, chatId: -100123);
const _otherChat = (accountId: 7, chatId: -100456);
const _password = 'synthetic discovery passphrase';
const _otherVault = '11111111111111111111111111111111';
const _snapshotId = '22222222222222222222222222222222';
const _nextTopicPage = (date: 1, messageId: 2, topicId: 3);

void main() {
  late Directory root;
  late LocalVault vault;
  late _Storage storage;
  late TelegramBackupDiscovery discovery;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('tevelum-discovery-');
    addTearDown(() => root.delete(recursive: true));
    vault = LocalVault(directory: () async => root);
    await vault.create((await vault.prepare(_password)).wrapper);
    storage = _Storage();
    discovery = TelegramBackupDiscovery(vault, storage, scope: _group);
  });

  test('returns both matching topics including a renamed topic', () async {
    final renamed = _topic(2, 'Renamed backup');
    final foreign = _topic(3, '_backend');
    final wrongVault = _topic(4, 'Other vault');
    final second = _topic(5, 'Backup copy');
    final compatible = await _envelope(vault, root, 'valid');
    final otherChat = await _envelope(
      vault,
      root,
      'chat',
      chat: _otherChat.chatId,
    );
    final otherVault = await _envelope(
      vault,
      root,
      'vault',
      vaultId: _otherVault,
    );
    final corruptBytes = await compatible.readAsBytes();
    corruptBytes[corruptBytes.length - 1] ^= 1;
    final corrupt = await File(
      '${root.path}/corrupt',
    ).writeAsBytes(corruptBytes);
    storage.topicPages.addAll({
      null: StoragePage([renamed, foreign, wrongVault], _nextTopicPage),
      _nextTopicPage: StoragePage([second], null),
    });
    storage.add(renamed.ref, 12, corrupt);
    storage.add(renamed.ref, 11, compatible, cursor: 12);
    storage.add(foreign.ref, 11, otherChat);
    storage.add(wrongVault.ref, 11, otherVault);
    storage.add(second.ref, 11, compatible);

    final result = await discovery.discover(password: _password);

    expect(result.candidates.map((topic) => topic.ref), [
      renamed.ref,
      second.ref,
    ]);
    expect(result.incomplete, isFalse);
    expect(storage.downloaded, contains((topic: renamed.ref, messageId: 12)));
    expect(storage.opened, isEmpty);
    expect(File('${root.path}/catalog.sqlite3').existsSync(), isFalse);
  });

  test(
    'reports a partial search when unfiltered document paging reaches the limit',
    () async {
      final topic = _topic(2, '_backend');
      storage.topicPages[null] = StoragePage([topic], null);
      storage.endlessDocumentList = true;

      final result = await discovery.discover(password: _password);

      expect(result.candidates, isEmpty);
      expect(result.incomplete, isTrue);
      expect(storage.documentPagesRead, lessThan(50));
    },
  );

  test(
    'rejects a topic from outside the selected chat before reading it',
    () async {
      storage.topicPages[null] = StoragePage([
        _topic(3, '_backend', scope: _otherChat),
      ], null);

      await expectLater(
        discovery.discover(password: _password),
        throwsA(
          isA<StorageTransportException>().having(
            (error) => error.problem,
            'problem',
            StorageTransportProblem.outOfScope,
          ),
        ),
      );
      expect(storage.documentPagesRead, 0);
    },
  );

  test('wrong password stops discovery before Telegram reads', () async {
    await expectLater(
      discovery.discover(password: 'wrong password'),
      throwsA(
        isA<TvlException>().having(
          (error) => error.code,
          'code',
          TvlErrorCode.authenticationFailed,
        ),
      ),
    );
    expect(storage.topicPagesRead, 0);
  });
}

StorageTopic _topic(int id, String name, {StorageScope scope = _group}) =>
    StorageTopic(
      ref: (scope: scope, topicId: id),
      name: name,
      isGeneral: false,
      isClosed: false,
      isHidden: false,
      isOwned: false,
    );

Future<File> _envelope(
  LocalVault vault,
  Directory root,
  String fileName, {
  String? vaultId,
  int chat = -100123,
}) async {
  final sodium = await LocalVault.openSodium();
  final key = TvlVaultCrypto(
    sodium,
  ).unwrap(await vault.readWrapper(), _password);
  try {
    final hash = sodium.crypto.genericHash(
      message: TvlKeyDomains.vault(),
      key: key,
      outLen: 32,
    );
    final snapshot = BackupSnapshot(
      id: _snapshotId,
      vault:
          vaultId ??
          hash.take(16).map((b) => b.toRadixString(16).padLeft(2, '0')).join(),
      chat: '$chat',
      device: _otherVault,
      created: DateTime.utc(2026),
      generation: 1,
      parents: const [],
      folders: const [],
      topics: const [],
    );
    final codec = TvlCodec(sodium, LocalVault.sodiumLibrary());
    final output = File('${root.path}/$fileName').openWrite();
    try {
      await output.addStream(
        codec.encode(
          Stream.value(snapshot.encode()),
          masterKey: key,
          kind: TvlKind.backup,
          objectId: Uint8List.fromList(List.filled(16, 0x22)),
        ),
      );
    } finally {
      await output.close();
    }
    return File('${root.path}/$fileName');
  } finally {
    key.dispose();
  }
}

final class _Storage implements StorageTransport {
  final topicPages =
      <StorageTopicCursor?, StoragePage<StorageTopic, StorageTopicCursor>>{};
  final documents = <StorageDocumentRef, ({StorageDocument item, File file})>{};
  final pages = <(StorageTopicRef, int?), StoragePage<StorageDocument, int>>{};
  final opened = <StorageDocumentRef>{};
  final downloaded = <StorageDocumentRef>{};
  int topicPagesRead = 0;
  int documentPagesRead = 0;
  bool endlessDocumentList = false;

  void add(StorageTopicRef topic, int id, File file, {int? cursor}) {
    final ref = (topic: topic, messageId: id);
    final item = StorageDocument(
      ref: ref,
      name: '$_snapshotId.tvlb',
      size: file.lengthSync(),
      sentAt: DateTime.utc(2026),
    );
    documents[ref] = (item: item, file: file);
    pages[(topic, cursor)] = StoragePage([item], cursor == null ? id : null);
  }

  @override
  Future<StoragePage<StorageTopic, StorageTopicCursor>> listTopics(
    StorageScope scope, {
    StorageTopicCursor? cursor,
  }) async {
    if (scope != _group) throw StateError('Unexpected group');
    topicPagesRead++;
    return topicPages[cursor] ?? const StoragePage([], null);
  }

  @override
  Future<StoragePage<StorageDocument, int>> listDocuments(
    StorageTopicRef topic, {
    int? cursor,
    String? fileName,
    bool includeNonstandardNames = false,
  }) async {
    if (topic.scope != _group) throw StateError('Unexpected group');
    if (fileName != null) throw StateError('Unexpected filename filter');
    documentPagesRead++;
    if (endlessDocumentList) {
      if (documentPagesRead > 49)
        throw StateError('Document paging did not stop');
      return StoragePage([], (cursor ?? 0) + 1);
    }
    return pages[(topic, cursor)] ?? const StoragePage([], null);
  }

  @override
  Future<StorageDocument> inspectDocument(
    StorageDocumentRef ref, {
    bool includeNonstandardName = false,
  }) async => documents[ref]!.item;

  @override
  Future<File> downloadDocument(
    StorageDocumentRef ref, {
    bool includeNonstandardName = false,
  }) async {
    opened.add(ref);
    downloaded.add(ref);
    return documents[ref]!.file;
  }

  @override
  Future<void> releaseDownloadedDocument(StorageDocumentRef ref) async {
    opened.remove(ref);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
