import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:sodium/sodium.dart';
import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:tevelum/adapters/sqlite/catalog_repository.dart';
import 'package:tevelum/adapters/sqlite/gallery_cache.dart';
import 'package:tevelum/services/backup_snapshot.dart';
import 'package:tevelum/services/local_vault.dart';
import 'package:tvl_core/tvl_core.dart';

void _openSqliteForLinux() => open.overrideFor(
  OperatingSystem.linux,
  () => DynamicLibrary.open('libsqlite3.so.0'),
);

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
      _openSqliteForLinux();
    }
    final library =
        Platform.environment['TEVELUM_SODIUM_LIBRARY'] ?? 'libsodium.so.23';
    sodium = await SodiumInit.init(() => DynamicLibrary.open(library));
  });

  setUp(() async {
    master = sodium.secureRandom(32);
    directory = await Directory.systemTemp.createTemp('tevelum-catalog-');
    path = '${directory.path}/catalog.sqlite3';
    repository = open();
  });

  tearDown(() async {
    repository.close();
    master.dispose();
    await directory.delete(recursive: true);
  });

  test('retains newer trash state when loading an older snapshot', () {
    BackupTrashEntry entry(int revision, bool trashed) => BackupTrashEntry(
      fileId: _id(2),
      originalFolder: _id(3),
      deletedAt: DateTime.utc(2026, 12, 1),
      revision: revision,
      operationId: _id(revision + 4),
      trashed: trashed,
    );
    const account = 7;
    const chat = '-42';
    expect(
      repository.markBackupSavedIfCurrent(
        0,
        _id(8),
        accountId: account,
        chat: chat,
        trash: [entry(2, false)],
      ),
      isTrue,
    );
    final older = BackupSnapshot(
      id: _id(9),
      vault: _id(1),
      chat: chat,
      device: _id(6),
      created: DateTime.utc(2026, 12, 1),
      generation: 1,
      parents: [],
      folders: [],
      topics: [],
      trash: [entry(1, true)],
    );
    expect(
      repository.restoreBackupIfCurrent(
        0,
        older,
        accountId: account,
        chat: chat,
      ),
      isTrue,
    );
    repository.close();
    repository = open();
    final tree = repository.readBackupTree(accountId: account, chat: chat);
    expect(tree.trash.single.toJson(), entry(2, false).toJson());
    expect(tree.dirty, isTrue);
    expect(repository.readBackupTree(accountId: 8, chat: chat).trash, isEmpty);
  });

  test(
    'hidden files survive reopening and disappear from search and folders',
    () {
      final ids = [_id(2), _id(3)];
      for (final id in ids) {
        repository.putFile(id: id, name: 'Vertrag.pdf');
      }
      repository.setFilesHidden(ids, true);
      expect(repository.listChildren(CatalogItemKind.file), isEmpty);
      expect(repository.search('Vertrag'), isEmpty);
      repository.close();
      repository = open();
      expect(repository.listHiddenFiles().map((file) => file.id), ids);
      repository.setFilesHidden([ids.first], false);
      expect(repository.search('Vertrag').single.id, ids.first);
      expect(repository.listHiddenFiles(after: ids.first).single.id, ids.last);
      repository.deleteFile(ids.last);
      repository.putFile(id: ids.last, name: 'Vertrag.pdf');
      expect(repository.listHiddenFiles(), isEmpty);
    },
  );

  test('trash records original placement and restores it atomically', () {
    const scope = (accountId: 7, chatId: -42);
    final folder = _id(2);
    final file = _id(3);
    repository.createFolder(id: folder, name: 'Ablage');
    repository.putFile(id: file, name: 'Protokoll.pdf', parent: folder);
    expect(
      () => repository.setFilesTrashed(scope, [file, _id(4)], true),
      throwsA(isA<CatalogException>()),
    );
    expect(repository.listTrashedFiles(scope), isEmpty);
    repository.setFilesTrashed(scope, [file], true);
    final trash = repository.listTrashedFiles(scope).single;
    expect(trash.name, 'Protokoll.pdf');
    expect(trash.deletedAt.isUtc, isTrue);
    expect(repository.search('Protokoll', trashScope: scope), isEmpty);
    expect(
      repository.listChildren(
        CatalogItemKind.file,
        parent: folder,
        trashScope: scope,
      ),
      isEmpty,
    );
    repository.moveFiles([file]);
    repository.setFilesTrashed(scope, [file], false);
    expect(repository.listTrashedFiles(scope), isEmpty);
    expect(
      repository.search('Protokoll', trashScope: scope).single.parent,
      folder,
    );
    final restore = repository
        .readBackupTree(accountId: 7, chat: '-42')
        .trash
        .single;
    expect(restore.revision, 2);
    expect(restore.deletedAt, trash.deletedAt);
    expect(restore.trashed, isFalse);

    repository.setFilesTrashed(scope, [file], true);
    repository.moveFiles([file]);
    repository.deleteFolder(folder);
    repository.setFilesTrashed(scope, [file], false);
    expect(
      repository.search('Protokoll', trashScope: scope).single.parent,
      isNull,
    );
  });

  test('clears encrypted thumbnails without changing vault data', () async {
    final folder = _id(2);
    final photo = _id(3);
    final thumbnail = Uint8List.fromList(List.filled(300, 17));
    repository.createFolder(id: folder, name: 'Fotos');
    repository.setFolderGallery(folder, true);
    repository.putFile(
      id: photo,
      name: 'Foto.png',
      parent: folder,
      thumbnail: thumbnail,
    );
    final inspection = sqlite3.open(path, mode: OpenMode.readOnly);
    try {
      final raw = inspection
          .select('SELECT data FROM gallery_thumbnails')
          .single;
      expect(raw['data'], isNot(thumbnail));
    } finally {
      inspection.dispose();
    }
    repository.close();
    repository = open();
    expect(repository.folderPath(folder).single.gallery, isTrue);
    expect(repository.galleryThumbnail(photo), thumbnail);
    final vault = LocalVault(directory: () async => directory);
    final wrapper = await File(
      '${directory.path}/vault.tvk',
    ).writeAsBytes([1, 2, 3]);
    expect(await galleryCacheBytes([vault, vault]), 340);
    expect(await clearGalleryCache([vault]), isTrue);
    expect(await galleryCacheBytes([vault]), 0);
    expect(await wrapper.readAsBytes(), [1, 2, 3]);
    expect(repository.galleryThumbnail(photo), isNull);
    expect(repository.folderPath(folder).single.gallery, isTrue);
    expect(repository.search('Foto').any((item) => item.id == photo), isTrue);
  });

  test(
    'scopes Telegram previews and preserves a separately registered local copy',
    () {
      const scope = (accountId: 7, chatId: -42);
      const other = (accountId: 8, chatId: -42);
      const source = (topic: (scope: scope, topicId: 3), messageId: 10);
      const localSource = (topic: (scope: scope, topicId: 3), messageId: 11);
      final photo = _id(2);
      final folder = _id(3);
      final local = _id(4);
      final thumbnail = Uint8List.fromList([5, 6, 7]);
      repository.createFolder(id: folder, name: 'Reise');
      repository.putFile(
        id: photo,
        name: 'Reise.png',
        thumbnail: thumbnail,
        telegramSource: source,
      );
      expect(
        repository.search('Reise').where((item) => item.id == photo),
        isEmpty,
      );
      expect(repository.galleryThumbnail(photo, scope: other), isNull);
      expect(repository.galleryThumbnail(photo, scope: scope), thumbnail);
      expect(
        repository
            .listChildren(CatalogItemKind.file, trashScope: scope)
            .single
            .telegramSource,
        source,
      );

      repository.moveFiles([photo], parent: folder);
      repository.putFile(id: photo, name: 'See.png', telegramSource: source);
      expect(repository.search('See', trashScope: scope).single.parent, folder);
      repository.putFile(id: local, name: 'Lokale Kopie.png');
      repository.putFile(
        id: local,
        name: 'Telegram.png',
        telegramSource: localSource,
        thumbnail: thumbnail,
      );
      repository.removeTelegramFile(source);
      repository.removeTelegramFile(localSource);
      expect(repository.search('See', trashScope: scope), isEmpty);
      expect(repository.galleryThumbnail(photo, scope: scope), isNull);
      expect(repository.search('Lokale').single.telegramSource, isNull);
      expect(repository.galleryThumbnail(local), thumbnail);
    },
  );

  test('file batch move rolls back if any file is missing', () {
    final file = _id(2);
    final folder = _id(3);
    repository.createFolder(id: folder, name: 'Ziel');
    repository.putFile(id: file, name: 'Bericht.pdf');
    repository.setFavorite(CatalogItemKind.file, file, true);
    expect(
      () => repository.moveFiles([file, _id(4)], parent: folder),
      throwsA(isA<CatalogException>()),
    );
    expect(repository.search('Bericht').single.parent, isNull);
    repository.moveFiles([file], parent: folder);
    final moved = repository.search('Bericht').single;
    expect(moved.parent, folder);
    expect(moved.favorite, isTrue);
  });

  test('keeps encrypted item preferences across reopen and rename', () {
    final id = _id(2);
    repository.createFolder(id: id, name: 'Reisen');
    repository.putFile(id: id, name: 'Reisekarte.jpg');
    repository.setFavorite(CatalogItemKind.folder, id, true);
    repository.setFolderIcon(id, CatalogFolderIcon.travel);
    repository.setFavorite(CatalogItemKind.file, id, true);
    repository.renameFolder(id, 'Reiseunterlagen');
    repository.close();
    repository = open();

    final folder = repository.listChildren(CatalogItemKind.folder).single;
    expect(folder.favorite, isTrue);
    expect(folder.folderIcon, CatalogFolderIcon.travel);
    expect(repository.search('reisekarte').single.favorite, isTrue);

    repository.deleteFolder(id);
    repository.createFolder(id: id, name: 'Neu');
    expect(
      repository.listChildren(CatalogItemKind.folder).single.favorite,
      isFalse,
    );
    expect(
      repository.listChildren(CatalogItemKind.folder).single.folderIcon,
      isNull,
    );
    expect(
      repository.listChildren(CatalogItemKind.file).single.favorite,
      isTrue,
    );
  });

  test('recovers folder preferences and Telegram file placement', () {
    const accountId = 7;
    const chat = '-42';
    final folder = _id(2);
    final fileId = _id(5);
    const source = (
      topic: (scope: (accountId: accountId, chatId: -42), topicId: 17),
      messageId: 40,
    );
    repository.createFolder(id: folder, name: 'Reisen');
    repository.setFavorite(CatalogItemKind.folder, folder, true);
    repository.setFolderIcon(folder, CatalogFolderIcon.travel);
    repository.setFolderGallery(folder, true);
    expect(repository.revision, 4);
    repository.putFile(id: fileId, name: 'Reise.png', telegramSource: source);
    repository.moveFiles([fileId], parent: folder);
    repository.setFavorite(CatalogItemKind.file, fileId, true);
    final tree = repository.readBackupTree(accountId: accountId, chat: chat);
    final snapshot = BackupSnapshot(
      id: _id(3),
      vault: _id(1),
      chat: chat,
      device: _id(4),
      created: DateTime.utc(2026),
      generation: 1,
      parents: const [],
      folders: tree.folders,
      topics: tree.topics,
      files: tree.files,
    );
    final decoded = BackupSnapshot.decode(
      snapshot.encode(),
      TvlHeader(
        kind: TvlKind.backup,
        objectId: Uint8List(16)..[15] = 3,
        fragmentNumber: 0,
        streamHeader: Uint8List(24),
      ),
      expectedVault: _id(1),
      expectedChat: chat,
    );
    repository.deleteFile(fileId);
    repository.deleteFolder(folder);
    expect(
      repository.restoreBackupIfCurrent(
        repository.revision,
        decoded,
        accountId: accountId,
        chat: chat,
      ),
      isTrue,
    );
    final restored = repository.listChildren(CatalogItemKind.folder).single;
    expect(restored.folderIcon, CatalogFolderIcon.travel);
    expect(restored.favorite, isTrue);
    expect(restored.gallery, isTrue);
    final file = repository
        .search('Reise.png', trashScope: source.topic.scope)
        .single;
    expect(file.telegramSource, source);
    expect(file.parent, folder);
    expect(file.favorite, isTrue);
    expect(tree.revision, 7);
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

    final inspection = sqlite3.open(path);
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

  test('migrates version one and refuses an unknown schema version', () {
    repository.createFolder(id: _id(3), name: 'Persisted name');
    repository.close();
    final legacy = sqlite3.open(path);
    legacy.execute('DROP TABLE item_preferences');
    legacy.execute('DROP TABLE file_trash');
    legacy.execute('DROP TABLE hidden_files');
    legacy.execute('DROP TABLE folder_gallery');
    legacy.execute('DROP TABLE gallery_thumbnails');
    legacy.execute('DROP TABLE telegram_file_sources');
    legacy.execute('DROP TABLE topics');
    legacy.execute('DROP TABLE backup_state');
    legacy.userVersion = 1;
    legacy.dispose();
    final reopened = open();
    expect(reopened.search('persist').single.id, _id(3));
    reopened.close();

    final inspection = sqlite3.open(path);
    expect(inspection.userVersion, 7);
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
