import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:sqlite3/sqlite3.dart';

import '../../services/local_vault.dart';
import 'native_sqlite.dart';

final _galleryCacheRevision = ValueNotifier<int>(0);
ValueListenable<int> get galleryCacheRevision => _galleryCacheRevision;

/// Thumbnail ciphertext can be measured or deleted without opening a vault key.
Future<int> galleryCacheBytes(Iterable<LocalVault> vaults) async {
  final paths = await _catalogPaths(vaults);
  if (paths.isEmpty) return 0;
  return Isolate.run(() {
    configureNativeSqlite();
    var bytes = 0;
    for (final path in paths) {
      bytes +=
          _withCatalog(path, OpenMode.readOnly, (database) {
            if (!_hasCache(database)) return 0;
            return database
                    .select(
                      'SELECT COALESCE(SUM(length(data)), 0) AS bytes '
                      'FROM main.gallery_thumbnails',
                    )
                    .single['bytes']
                as int;
          }) ??
          0;
    }
    return bytes;
  });
}

Future<bool> clearGalleryCache(Iterable<LocalVault> vaults) async {
  final paths = await _catalogPaths(vaults);
  if (paths.isEmpty) return true;
  final complete = await Isolate.run(() {
    configureNativeSqlite();
    var complete = true;
    for (final path in paths) {
      try {
        _withCatalog(path, OpenMode.readWrite, (database) {
          database.execute('PRAGMA foreign_keys = OFF');
          database.execute('BEGIN IMMEDIATE');
          try {
            if (_hasCache(database)) {
              final triggers = database.select(
                "SELECT 1 FROM main.sqlite_schema WHERE type = 'trigger' "
                "AND tbl_name = 'gallery_thumbnails' LIMIT 1",
              );
              if (triggers.isNotEmpty)
                throw StateError('Unexpected cache trigger');
              database.execute('DELETE FROM main.gallery_thumbnails');
            }
            database.execute('COMMIT');
          } catch (_) {
            database.execute('ROLLBACK');
            rethrow;
          }
        });
      } on Object {
        complete = false;
      }
    }
    return complete;
  });
  _galleryCacheRevision.value++;
  return complete;
}

Future<Set<String>> _catalogPaths(Iterable<LocalVault> vaults) async => {
  for (final vault in vaults)
    '${(await vault.directory()).path}${Platform.pathSeparator}catalog.sqlite3',
};

T? _withCatalog<T>(String path, OpenMode mode, T Function(Database) action) {
  final type = FileSystemEntity.typeSync(path, followLinks: false);
  if (type == FileSystemEntityType.notFound) return null;
  if (type != FileSystemEntityType.file)
    throw StateError('Invalid catalog path');
  final database = sqlite3.open(path, mode: mode);
  try {
    database.execute('PRAGMA trusted_schema = OFF');
    database.execute('PRAGMA busy_timeout = 1500');
    return action(database);
  } finally {
    database.dispose();
  }
}

bool _hasCache(Database database) => database
    .select(
      "SELECT 1 FROM main.sqlite_schema WHERE type = 'table' "
      "AND name = 'gallery_thumbnails' AND SQL NOT LIKE 'CREATE VIRTUAL TABLE%'",
    )
    .isNotEmpty;
