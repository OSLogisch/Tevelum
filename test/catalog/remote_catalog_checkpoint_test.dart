@TestOn('linux')
library;

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:sodium/sodium.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:tevelum/adapters/sqlite/catalog_repository.dart';
import 'package:tevelum/adapters/sqlite/native_sqlite.dart';
import 'package:tevelum/adapters/sqlite/remote_catalog.dart';
import 'package:tevelum/services/storage_transport.dart';
import 'package:tevelum/services/telegram_direct_files.dart';
import 'package:tvl_core/tvl_core.dart';

const _workspace = 'ffffffffffffffffffffffffffffffff';
const _topic = (scope: (accountId: 3, chatId: -100123), topicId: 11);

void main() {
  late Sodium sodium;
  late SecureKey master;
  late Directory root;
  late String path;
  final installationId = Uint8List(16);

  setUpAll(() async {
    configureNativeSqlite();
    sodium = await SodiumInit.init(
      () => DynamicLibrary.open('libsodium.so.23'),
    );
  });

  setUp(() async {
    root = await Directory.systemTemp.createTemp('tvl-remote-checkpoints-');
    addTearDown(() => root.delete(recursive: true));
    path = '${root.path}/remote.sqlite3';
    master = sodium.secureRandom(32);
    addTearDown(master.dispose);
  });

  SqliteRemoteCatalog open({
    String workspace = _workspace,
    StorageTopicRef topic = _topic,
    SecureKey? key,
    bool readOnly = false,
  }) {
    final catalog = SqliteRemoteCatalog.open(
      path: path,
      sodium: sodium,
      masterKey: key ?? master,
      installationId: installationId,
      workspace: workspace,
      topic: topic,
      readOnly: readOnly,
    );
    addTearDown(catalog.close);
    return catalog;
  }

  final corrupt = throwsA(
    isA<CatalogException>().having(
      (error) => error.code,
      'code',
      CatalogError.corrupt,
    ),
  );

  test(
    'direct metadata is paged, scoped and invalidated on a new revision',
    () {
      final catalog = open();
      StorageDocument doc({String revision = '0:file'}) => StorageDocument(
        ref: (topic: _topic, messageId: 42),
        name: 'private.jpg',
        size: 500,
        sentAt: DateTime.utc(2026),
        revision: revision,
        mediaKind: StorageMediaKind.photo,
      );
      catalog.putDirectFiles([
        (document: doc(), status: DirectFileStatus.locked),
      ]);
      catalog.putDirectFiles([
        (document: doc(), status: DirectFileStatus.unknown),
      ]);
      expect(
        catalog.readDirectFiles().items.single.status,
        DirectFileStatus.locked,
      );
      expect(
        SqliteRemoteCatalog.readTopics(
          path: path,
          sodium: sodium,
          masterKey: master,
          installationId: installationId,
          workspace: _workspace,
          scope: _topic.scope,
        ).items,
        [11],
      );
      expect(
        open(readOnly: true).readDirectFile(42)?.document.name,
        'private.jpg',
      );
      expect(
        open(topic: (scope: _topic.scope, topicId: 12)).readDirectFile(42),
        isNull,
      );
      final wrongKey = sodium.secureRandom(32);
      addTearDown(wrongKey.dispose);
      expect(
        () => open(key: wrongKey, readOnly: true).readDirectFile(42),
        corrupt,
      );
      expect(catalog.readDirectFiles(after: 42).items, isEmpty);
      catalog.putDirectFiles([
        (document: doc(revision: '0:other'), status: DirectFileStatus.unknown),
      ]);
      expect(catalog.readDirectFile(42)?.status, DirectFileStatus.unknown);
      catalog.putDirectFiles([], removed: [42]);
      expect(catalog.readDirectFile(42), isNull);
    },
  );

  test('persists the next cursor and distinguishes a completed rebuild', () {
    final catalog = open();
    expect(catalog.readRebuildCheckpoint(), isNull);
    catalog.writeRebuildCheckpoint((cursor: null, completed: false));
    expect(catalog.readRebuildCheckpoint(), (cursor: null, completed: false));
    catalog.writeRebuildCheckpoint((cursor: 273, completed: false));
    catalog.close();

    final reopened = open();
    expect(reopened.readRebuildCheckpoint(), (cursor: 273, completed: false));
    expect(
      () => reopened.writeRebuildCheckpoint((cursor: 0, completed: false)),
      throwsArgumentError,
    );
    expect(
      () => reopened.writeRebuildCheckpoint((cursor: 273, completed: true)),
      throwsArgumentError,
    );
    expect(reopened.readRebuildCheckpoint(), (cursor: 273, completed: false));
    reopened.writeRebuildCheckpoint((cursor: null, completed: true));
    reopened.close();

    final offline = open(readOnly: true);
    expect(offline.readRebuildCheckpoint(), (cursor: null, completed: true));
  });

  test('authenticates rebuild cursor against the entire catalog scope', () {
    final catalog = open();
    catalog.writeRebuildCheckpoint((cursor: 273, completed: false));
    final wrongKey = sodium.secureRandom(32);
    addTearDown(wrongKey.dispose);
    expect(() => open(key: wrongKey), corrupt);

    final raw = openVaultDatabase(
      path,
      sodium: sodium,
      masterKey: master,
      installationId: Uint8List(16),
    );
    addTearDown(raw.dispose);
    final checkpoint = raw
        .select('SELECT payload FROM remote_rebuild_checkpoints')
        .single['payload'];
    for (final (workspace, accountId, chatId, topicId) in [
      ('0' * 32, 3, -100123, 11),
      (_workspace, 4, -100123, 11),
      (_workspace, 3, -100124, 11),
      (_workspace, 3, -100123, 12),
    ]) {
      final other = open(
        workspace: workspace,
        topic: (
          scope: (accountId: accountId, chatId: chatId),
          topicId: topicId,
        ),
      );
      expect(other.readRebuildCheckpoint(), isNull);
      raw.execute(
        'INSERT INTO remote_rebuild_checkpoints VALUES (?, ?, ?, ?, ?)',
        [workspace, accountId, chatId, topicId, checkpoint],
      );
      expect(other.readRebuildCheckpoint, corrupt);
    }
    raw.execute('UPDATE remote_rebuild_checkpoints SET payload = zeroblob(40)');
    expect(catalog.readRebuildCheckpoint, corrupt);
  });

  test(
    'retains v1 manifest evidence from WAL on offline open and migration',
    () {
      const objectId = '00000000000000000000000000000000';
      final digest = 'a' * 64;
      final key = sodium.secureCopy(
        sodium.crypto.genericHash(
          message: TvlKeyDomains.local(installationId, TvlLocalKey.row),
          key: master,
          outLen: 32,
        ),
      );
      addTearDown(key.dispose);
      final nonce = Uint8List(24);
      final ciphertext = sodium.crypto.aeadXChaCha20Poly1305IETF.encrypt(
        message: utf8.encode(
          jsonEncode([digest, 'legacy.txt', 100, null, 0, null, 1]),
        ),
        nonce: nonce,
        key: key,
        additionalData: utf8.encode(
          '[1,"remote_manifests","payload",'
          '["$_workspace","3","-100123","11","17","$objectId"]]',
        ),
      );
      final raw = sqlite3.open(path);
      // Keep the v1 connection open so its newest committed pages stay in WAL.
      raw.execute('''
        PRAGMA journal_mode = WAL;
        PRAGMA wal_autocheckpoint = 0;
        PRAGMA application_id = 0x54564c52;
        PRAGMA user_version = 1;
        CREATE TABLE remote_manifests (
          workspace TEXT, account_id INTEGER, chat_id INTEGER, topic_id INTEGER,
          message_id INTEGER, object_id TEXT, deleted INTEGER, payload BLOB,
          PRIMARY KEY (workspace, account_id, chat_id, topic_id, message_id)
        ) WITHOUT ROWID;
      ''');
      raw.execute(
        'INSERT INTO remote_manifests VALUES (?, 3, -100123, 11, 17, ?, 0, ?)',
        [
          _workspace,
          objectId,
          Uint8List.fromList([...nonce, ...ciphertext]),
        ],
      );

      // A live legacy connection prevents atomic replacement. Simulate
      // restart after a process crash by restoring its uncheckpointed WAL.
      expect(() => open(readOnly: true), throwsA(isA<SqliteException>()));
      final source = File(path).readAsBytesSync();
      final wal = File('$path-wal').readAsBytesSync();
      raw.dispose();
      File(path).writeAsBytesSync(source);
      File('$path-wal').writeAsBytesSync(wal);
      File('$path.cipher-stage').writeAsStringSync('interrupted export');
      final offline = open(readOnly: true);
      expect(offline.readRebuildCheckpoint(), isNull);
      expect(offline.readPage().items.single.metadata.name, 'legacy.txt');
      expect(File('$path.cipher-stage').existsSync(), isFalse);
      expect(
        String.fromCharCodes(File(path).readAsBytesSync().take(16)),
        isNot(startsWith('SQLite format 3')),
      );
      offline.close();

      final migrated = open();
      expect(migrated.readRebuildCheckpoint(), isNull);
      migrated.writeRebuildCheckpoint((cursor: null, completed: true));
      expect(migrated.readPage().items.single.fingerprint, digest);
      migrated.close();

      final backupDir = root.listSync().whereType<Directory>().single;
      final backup = openVaultDatabase(
        backupDir.listSync().whereType<File>().single.path,
        sodium: sodium,
        masterKey: master,
        installationId: installationId,
        readOnly: true,
      );
      addTearDown(backup.dispose);
      expect(backup.userVersion, 1);
      expect(
        backup
            .select('SELECT message_id FROM remote_manifests')
            .single['message_id'],
        17,
      );
    },
  );
}
