import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:sodium/sodium.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:tevelum/adapters/sqlite/native_sqlite.dart';
import 'package:tevelum/adapters/sqlite/catalog_repository.dart';
import 'package:tevelum/services/backup_snapshot.dart';

String _id(int value) => value.toRadixString(16).padLeft(32, '0');

void main() {
  late Sodium sodium;
  late SecureKey master;
  late Directory directory;
  late String path;
  late CatalogRepository repository;

  CatalogRepository open({int workspace = 1}) => CatalogRepository.open(
    path: path,
    sodium: sodium,
    masterKey: master,
    installationId: Uint8List(16),
    workspace: _id(workspace),
  );

  setUpAll(() async {
    if (Platform.isLinux) {
      configureNativeSqlite();
    }
    final library =
        Platform.environment['TEVELUM_SODIUM_LIBRARY'] ?? 'libsodium.so.23';
    sodium = await SodiumInit.init(() => DynamicLibrary.open(library));
  });

  setUp(() async {
    master = sodium.secureRandom(32);
    directory = await Directory.systemTemp.createTemp('tevelum-catalog-');
    path = '${directory.path}/catalog.sqlite';
    repository = open();
  });

  tearDown(() async {
    repository.close();
    master.dispose();
    await directory.delete(recursive: true);
  });

  test('tracks local tree revisions and rolls back invalid moves', () {
    final parent = _id(2);
    final child = _id(3);
    repository.createFolder(id: parent, name: 'Parent');
    repository.createFolder(id: child, parent: parent, name: 'Child');
    repository.putFile(id: _id(4), parent: child, name: 'Document.txt');
    expect(repository.revision, 2);

    expect(
      () => repository.moveFolder(parent, parent: child, order: 0),
      throwsA(
        isA<CatalogException>().having(
          (error) => error.code,
          'code',
          CatalogError.invalidTree,
        ),
      ),
    );
    expect(
      () => repository.deleteFolder(child),
      throwsA(isA<CatalogException>()),
    );
    expect(repository.revision, 2);
    expect(
      repository.listChildren(CatalogItemKind.folder, parent: parent).single.id,
      child,
    );
    repository.moveFolder(child, order: 2);
    expect(
      repository.listChildren(CatalogItemKind.folder).map((item) => item.id),
      [parent, child],
    );
    expect(repository.revision, 3);
  });

  test('moves topic placements atomically within one account and chat', () {
    final destination = _id(2);
    repository.createFolder(id: destination, name: 'Reports');
    final foreign = open(workspace: 9);
    addTearDown(foreign.close);
    foreign.createFolder(id: _id(3), name: 'Other workspace');
    expect(
      repository.topicPlacements(accountId: 7, chat: '-42', topicIds: ['0']),
      isEmpty,
    );
    expect(
      () => repository.moveTopics(
        accountId: 7,
        chat: '-42',
        topicIds: ['0', '2'],
        parent: _id(3),
      ),
      throwsA(
        isA<CatalogException>().having(
          (error) => error.code,
          'code',
          CatalogError.missingFolder,
        ),
      ),
    );
    expect(
      () => repository.moveTopics(
        accountId: 7,
        chat: '-42',
        topicIds: ['0', '-2'],
        parent: destination,
      ),
      throwsArgumentError,
    );
    expect(repository.revision, 1);
    expect(
      repository.topicsInFolder(accountId: 7, chat: '-42', parent: destination),
      isEmpty,
    );

    repository.moveTopics(
      accountId: 7,
      chat: '-42',
      topicIds: ['2', '0', '2'],
      parent: destination,
    );
    expect(
      repository.topicPlacements(
        accountId: 7,
        chat: '-42',
        topicIds: ['0', '1', '2'],
      ),
      {
        '0': (parent: destination, order: 1),
        '2': (parent: destination, order: 0),
      },
    );
    expect(
      repository.topicPlacements(accountId: 8, chat: '-42', topicIds: ['0']),
      isEmpty,
    );
    expect(
      repository.topicPlacements(accountId: 7, chat: '-43', topicIds: ['0']),
      isEmpty,
    );
    expect(
      foreign.topicPlacements(accountId: 7, chat: '-42', topicIds: ['0']),
      isEmpty,
    );
    expect(repository.revision, 2);

    repository.moveTopics(
      accountId: 7,
      chat: '-42',
      topicIds: ['0'],
      parent: destination,
    );
    expect(repository.revision, 2);
    repository.moveTopics(accountId: 7, chat: '-42', topicIds: ['0', '1']);
    expect(repository.revision, 3);
    expect(repository.topicsInFolder(accountId: 7, chat: '-42'), [
      (id: '0', order: 0),
    ]);
    expect(
      repository
          .readBackupTree(accountId: 7, chat: '-42')
          .topics
          .map((topic) => (topic.topic, topic.parent, topic.order)),
      [('0', null, 0), ('2', destination, 0)],
    );
  });

  test(
    'paginates restored refs in order and preserves refs outside the move',
    () {
      final folder = _id(2);
      final snapshot = BackupSnapshot(
        id: _id(3),
        vault: _id(1),
        chat: '-42',
        device: _id(4),
        created: DateTime.utc(2026, 1, 1),
        generation: 1,
        parents: const [],
        folders: [
          BackupFolder(id: folder, name: 'Reports', parent: null, order: 0),
        ],
        topics: [
          for (var i = 100; i < 152; i++)
            BackupTopic(topic: '$i', parent: folder, order: 9),
          const BackupTopic(topic: '50', parent: null, order: 80),
        ],
      );
      expect(
        repository.restoreBackupIfCurrent(
          0,
          snapshot,
          accountId: 7,
          chat: '-42',
        ),
        isTrue,
      );
      final first = repository.topicsInFolder(
        accountId: 7,
        chat: '-42',
        parent: folder,
      );
      expect(first, hasLength(50));
      expect(first.first, (id: '100', order: 9));
      expect(first.last, (id: '149', order: 9));
      expect(
        repository.topicsInFolder(
          accountId: 7,
          chat: '-42',
          parent: folder,
          after: first.last,
        ),
        [(id: '150', order: 9), (id: '151', order: 9)],
      );

      repository.moveTopics(accountId: 7, chat: '-42', topicIds: ['150']);
      final tree = repository.readBackupTree(accountId: 7, chat: '-42');
      expect(tree.revision, 2);
      expect(tree.savedRevision, 1);
      expect(tree.topics, hasLength(53));
      expect(
        repository.topicPlacements(
          accountId: 7,
          chat: '-42',
          topicIds: ['50', '150', '151'],
        ),
        {
          '50': (parent: null, order: 80),
          '150': (parent: null, order: 81),
          '151': (parent: folder, order: 9),
        },
      );
    },
  );

  test(
    'accounts for topic leaves when moving folders up to the depth limit',
    () {
      final parent = _id(2);
      final child = _id(3);
      repository.createFolder(id: parent, name: 'Parent');
      repository.createFolder(id: child, name: 'Child', parent: parent);
      repository.moveTopics(
        accountId: 7,
        chat: '-42',
        topicIds: ['22'],
        parent: child,
      );
      String? deepest;
      for (var i = 4; i < 258; i++) {
        final folder = _id(i);
        repository.createFolder(id: folder, name: 'Ancestor', parent: deepest);
        deepest = folder;
      }
      final revision = repository.revision;
      expect(
        () => repository.moveFolder(parent, parent: deepest, order: 0),
        throwsA(
          isA<CatalogException>().having(
            (error) => error.code,
            'code',
            CatalogError.limit,
          ),
        ),
      );
      expect(repository.revision, revision);
      expect(
        repository.topicsInFolder(accountId: 7, chat: '-42', parent: child),
        [(id: '22', order: 0)],
      );
    },
  );

  test('normalizes Unicode prefixes and checks words beyond 16 scalars', () {
    repository.createFolder(id: _id(2), name: 'Énergie 東京 Straße １２３');
    repository.putFile(id: _id(3), name: 'abcdefghijklmnop-Archive');
    repository.putFile(id: _id(4), name: 'abcdefghijklmnopOther Archive');
    repository.putFile(id: _id(5), name: 'abcdefghijklmnopTarget Archive');

    expect(repository.search('E\u0301NER 東 １２').single.id, _id(2));
    expect(repository.search('ABCDEFGHIJKLMNOP').map((item) => item.id), [
      _id(3),
      _id(4),
      _id(5),
    ]);
    expect(repository.search('abcdefghijklmnopTa Arch').single.id, _id(5));
    expect(repository.search('abcdefghijklmnopWrong'), isEmpty);

    repository.renameFolder(_id(2), 'Praxis');
    expect(repository.search('éner'), isEmpty);
    expect(repository.search('prax').single.id, _id(2));
  });

  test('reads encrypted file details alongside legacy metadata', () {
    const size = 123456789123;
    final uploaded = DateTime.utc(2025, 3, 9, 12);
    final modified = DateTime.utc(2024, 12, 2, 14);
    repository.putFile(id: _id(2), name: 'Legacy', mime: 'text/plain');
    repository.putFile(
      id: _id(3),
      name: 'Detailed',
      size: size,
      uploaded: uploaded,
      modified: modified,
    );
    repository.close();
    repository = open();

    final [legacy, detailed] = repository.listChildren(CatalogItemKind.file);
    expect(legacy.mime, 'text/plain');
    expect(legacy.size, isNull);
    expect(legacy.uploaded, isNull);
    expect(legacy.modified, isNull);
    expect(detailed.size, size);
    expect(detailed.uploaded, uploaded);
    expect(detailed.modified, modified);
    expect(repository.search('detail').single.size, size);
    for (final file in directory.listSync().whereType<File>()) {
      final contents = String.fromCharCodes(file.readAsBytesSync());
      expect(contents, isNot(contains(size.toString())));
      expect(contents, isNot(contains(uploaded.toIso8601String())));
      expect(contents, isNot(contains(modified.toIso8601String())));
    }
  });

  test('paginates children and search stably across equal sort values', () {
    for (var index = 2; index < 54; index++) {
      repository.putFile(id: _id(index), name: 'Shared $index');
    }
    final children = repository.listChildren(CatalogItemKind.file);
    expect(children, hasLength(50));
    final nextChildren = repository.listChildren(
      CatalogItemKind.file,
      after: (order: children.last.order, id: children.last.id),
    );
    expect(nextChildren.map((item) => item.id), [_id(52), _id(53)]);

    final matches = repository.search('shared');
    expect(matches, hasLength(50));
    final nextMatches = repository.search(
      'shared',
      after: (kind: matches.last.kind, id: matches.last.id),
    );
    expect(nextMatches.map((item) => item.id), [_id(52), _id(53)]);
  });

  test('authenticates encrypted rows against their scope and primary key', () {
    const marker = 'localPrivateName-synthetic-1629';
    const mime = 'application/synthetic-test';
    repository.putFile(id: _id(2), name: marker, mime: mime);
    repository.putFile(id: _id(3), name: marker, mime: mime);
    final other = open(workspace: 9);
    addTearDown(other.close);
    expect(other.search(marker), isEmpty);

    final inspection = openVaultDatabase(
      path,
      sodium: sodium,
      masterKey: master,
      installationId: Uint8List(16),
    );
    try {
      final blobs = inspection.select('SELECT metadata FROM files ORDER BY id');
      expect(blobs[0]['metadata'], isA<Uint8List>());
      expect(blobs[0]['metadata'], isNot(equals(blobs[1]['metadata'])));
      for (final file in directory.listSync().whereType<File>()) {
        final contents = String.fromCharCodes(file.readAsBytesSync());
        expect(contents, isNot(contains(marker)));
        expect(contents, isNot(contains(mime)));
      }
      inspection.execute('UPDATE files SET metadata = ? WHERE id = ?', [
        blobs[0]['metadata'],
        _id(3),
      ]);
      expect(
        () => repository.listChildren(CatalogItemKind.file),
        throwsA(
          isA<CatalogException>().having(
            (error) => error.code,
            'code',
            CatalogError.corrupt,
          ),
        ),
      );
    } finally {
      inspection.dispose();
    }
  });

  test('rejects another workspace key before any row can be written', () {
    final other = sodium.secureRandom(32);
    addTearDown(other.dispose);
    expect(
      () => CatalogRepository.open(
        path: path,
        sodium: sodium,
        masterKey: other,
        installationId: Uint8List(16),
        workspace: _id(1),
      ),
      throwsA(
        isA<CatalogException>().having(
          (error) => error.code,
          'code',
          CatalogError.corrupt,
        ),
      ),
    );
    repository.createFolder(id: _id(2), name: 'Existing workspace');
    expect(repository.search('existing').single.id, _id(2));
  });

  test(
    'persists a scoped encrypted sync time without changing tree revisions',
    () {
      const scope = (accountId: 5, chatId: -42);
      const other = (accountId: 6, chatId: -42);
      final time = DateTime.utc(2026, 12, 3, 16);
      final revision = repository.revision;
      expect(repository.lastSync(scope), isNull);
      repository.recordSync(scope, time);
      expect(repository.revision, revision);
      repository.close();

      final reopened = open();
      addTearDown(reopened.close);
      expect(reopened.lastSync(scope), time);
      expect(reopened.lastSync(other), isNull);
      final db = openVaultDatabase(
        path,
        sodium: sodium,
        masterKey: master,
        installationId: Uint8List(16),
      );
      try {
        expect(
          db.select('SELECT completed FROM vault_sync').single['completed'],
          isA<Uint8List>(),
        );
      } finally {
        db.dispose();
      }
    },
  );

  test('thumbnail cache keeps a bounded encrypted working set', () {
    final bytes = Uint8List(512 * 1024);
    final marker = 'SyntheticThumbnailContent';
    bytes.setAll(0, marker.codeUnits);
    final old = DateTime(2000).millisecondsSinceEpoch;
    for (var i = 100; i < 166; i++) {
      repository.writeThumbnail(_id(i), bytes);
    }
    final raw = openVaultDatabase(
      path,
      sodium: sodium,
      masterKey: master,
      installationId: Uint8List(16),
    );
    addTearDown(raw.dispose);
    expect(
      raw
          .select('SELECT sum(length(bytes)) FROM thumbnails')
          .single
          .values
          .single,
      32 * 1024 * 1024,
    );
    expect(repository.readThumbnail(_id(100)), isNull);
    expect(repository.readThumbnail(_id(165)), bytes);
    raw.execute('UPDATE thumbnails SET seen = ? WHERE id = ?', [old, _id(165)]);
    expect(repository.readThumbnail(_id(165)), isNull);
    repository.writeThumbnail(_id(166), bytes);
    expect(
      raw.select('SELECT id FROM thumbnails WHERE id = ?', [_id(165)]),
      isEmpty,
    );
    raw.execute('PRAGMA wal_checkpoint(TRUNCATE)');
    final onDisk = File(path).readAsBytesSync();
    expect(
      String.fromCharCodes(onDisk.take(16)),
      isNot(startsWith('SQLite format 3')),
    );
    final unkeyed = sqlite3.open(path, mode: OpenMode.readOnly);
    addTearDown(unkeyed.dispose);
    expect(
      () => unkeyed.select('SELECT name FROM sqlite_schema'),
      throwsA(isA<SqliteException>()),
    );
  });

  test('migrates version one and refuses an unknown schema version', () {
    repository.createFolder(id: _id(3), name: 'Persisted name');
    repository.close();
    final legacy = openVaultDatabase(
      path,
      sodium: sodium,
      masterKey: master,
      installationId: Uint8List(16),
    );
    legacy.execute('DROP TABLE thumbnails');
    legacy.execute('DROP TABLE topics');
    legacy.execute('DROP TABLE backup_state');
    legacy.execute('DROP TABLE vault_sync');
    legacy.execute('DROP TABLE forum_cache');
    legacy.execute('DROP TABLE forum_pending');
    legacy.execute('DROP TABLE forum_transfer_checkpoint');
    legacy.userVersion = 1;
    legacy.dispose();
    final reopened = open();
    expect(reopened.search('persist').single.id, _id(3));
    reopened.close();

    final inspection = openVaultDatabase(
      path,
      sodium: sodium,
      masterKey: master,
      installationId: Uint8List(16),
    );
    expect(inspection.userVersion, 5);
    inspection.userVersion = 999;
    inspection.dispose();
    expect(
      () => open(),
      throwsA(
        isA<CatalogException>().having(
          (error) => error.code,
          'code',
          CatalogError.unsupportedSchema,
        ),
      ),
    );
  });
}
