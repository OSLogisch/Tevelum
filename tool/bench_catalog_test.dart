/// Run on Linux with flutter test tool/bench_catalog_test.dart --reporter expanded.
@TestOn('linux')
library;

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:tevelum/adapters/sqlite/catalog_repository.dart';
import 'package:tevelum/adapters/sqlite/native_sqlite.dart';
import 'package:tevelum/services/local_catalog.dart';
import 'package:tevelum/services/local_vault.dart';
import 'package:tvl_core/tvl_core.dart';

const _folders = 10;
const _entries = int.fromEnvironment(
  'TEVELUM_BENCH_ENTRIES',
  defaultValue: 10000,
);
const _files = _entries - _folders;
const _password = 'synthetic benchmark vault password';

void main() {
  test(
    'measure local catalog navigation and search with $_entries entries',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'tevelum-catalog-bench-',
      );
      addTearDown(() => root.delete(recursive: true));
      final vault = LocalVault(directory: () async => root);
      final setup = await vault.prepare(_password);
      await vault.create(setup.wrapper);

      final sodium = await LocalVault.openSodium();
      final key = TvlVaultCrypto(sodium).recover(setup.recoveryCode);
      addTearDown(key.dispose);
      final archive = TvlArchive(
        sodium,
        TvlCodec(sodium, LocalVault.sodiumLibrary()),
      );
      final seed = await LocalCatalog.unlock(vault, _password);
      try {
        for (var index = 0; index < _folders; index++) {
          await seed.createFolder('Folder $index');
        }
        for (var index = 0; index < _files; index++) {
          final manifest = await archive.encrypt(
            masterKey: key,
            name: 'Document $index.txt',
            mime: 'text/plain',
            size: 0,
            read: (_) async => Uint8List(0),
            write: (_, chunks) => chunks.drain<void>(),
          );
          await seed.putFile(manifest);
        }
      } finally {
        await seed.close();
      }

      configureNativeSqlite();
      final database = File('${root.path}/catalog.sqlite3');
      stdout.writeln(
        jsonEncode({
          'abi': Abi.current().toString(),
          'osVersion': Platform.operatingSystemVersion,
          'dart': Platform.version,
          'sqlite': sqlite3.version.libVersion,
          'rootFolders': _folders,
          'rootFiles': _files,
          'databaseBytes': database.lengthSync(),
        }),
      );

      for (var run = 1; run <= 3; run++) {
        final watch = Stopwatch()..start();
        final catalog = await LocalCatalog.unlock(vault, _password);
        final unlock = watch.elapsedMicroseconds;
        try {
          final first = await _measurePage(catalog);
          final searchWatch = Stopwatch()..start();
          final matches = await catalog.search('Document 99');
          searchWatch.stop();
          expect(matches, isNotEmpty);
          expect(
            matches.every((row) => row.name.startsWith('Document 99')),
            isTrue,
          );
          final warm = [
            for (var sample = 0; sample < 10; sample++)
              await _measurePage(catalog),
          ];
          stdout.writeln(
            jsonEncode({
              'run': run,
              'unlockUs': unlock,
              'firstPageUs': first,
              'searchUs': searchWatch.elapsedMicroseconds,
              'processRssBytes': ProcessInfo.currentRss,
              'warmPageUs': warm,
            }),
          );
        } finally {
          await catalog.close();
        }
      }

      final db = openVaultDatabase(
        database.path,
        sodium: sodium,
        masterKey: key,
        installationId: File('${root.path}/installation-id').readAsBytesSync(),
        readOnly: true,
      );
      try {
        expect(
          db.select('SELECT count(*) FROM folders').single.values.single,
          _folders,
        );
        expect(
          db.select('SELECT count(*) FROM files').single.values.single,
          _files,
        );
      } finally {
        db.dispose();
      }
    },
    timeout: const Timeout(Duration(minutes: 20)),
  );
}

Future<int> _measurePage(LocalCatalog catalog) async {
  final watch = Stopwatch()..start();
  // Match the file view's first root page, which loads files if fewer than
  // 50 folders are returned.
  final folders = await catalog.children(CatalogItemKind.folder);
  final files = folders.length < 50
      ? await catalog.children(CatalogItemKind.file)
      : const <CatalogItem>[];
  final page = [...folders, ...files];
  watch.stop();
  expect(page, hasLength(_folders + 50));
  expect(page.first.name, startsWith('Folder '));
  expect(page.last.name, startsWith('Document '));
  expect(page.last.mime, 'text/plain');
  return watch.elapsedMicroseconds;
}
