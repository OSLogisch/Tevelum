import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:sodium/sodium.dart';
import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:tvl_core/tvl_core.dart';

typedef _NativeKey = Int32 Function(Pointer<Void>, Pointer<Uint8>, Int32);
typedef _DartKey = int Function(Pointer<Void>, Pointer<Uint8>, int);

final class VaultDatabaseException implements Exception {
  const VaultDatabaseException();
}

late final DynamicLibrary _library = _loadLibrary();
late final _DartKey _setKey = _library.lookupFunction<_NativeKey, _DartKey>(
  'sqlite3_key',
);

DynamicLibrary _loadLibrary() {
  if (Platform.isIOS) return DynamicLibrary.process();
  if (Platform.isAndroid) return DynamicLibrary.open('libsqlite3.so');
  if (Platform.isWindows) {
    final bundle = File(Platform.resolvedExecutable).parent.path;
    return DynamicLibrary.open('$bundle\\sqlite3.dll');
  }
  if (Platform.isLinux) {
    return DynamicLibrary.open(
      Platform.environment['TEVELUM_SQLCIPHER_LIBRARY'] ?? 'libsqlcipher.so',
    );
  }
  throw UnsupportedError('SQLCipher unavailable');
}

/// Resolve the bundled SQLCipher before opening a connection on this isolate.
void configureNativeSqlite() {
  open.overrideForAll(() => _library);
}

final _sqliteHeader = ascii.encode('SQLite format 3\x00');
const _hex = '0123456789abcdef';

Uint8List _rawKey(
  Sodium sodium,
  SecureKey masterKey,
  Uint8List installationId,
) {
  final domain = TvlKeyDomains.local(installationId, TvlLocalKey.database);
  final key = sodium.crypto.genericHash(
    message: domain,
    key: masterKey,
    outLen: 32,
  );
  try {
    final raw = Uint8List(67);
    raw[0] = 0x78;
    raw[1] = raw.last = 0x27;
    for (var i = 0; i < key.length; i++) {
      raw[2 + 2 * i] = _hex.codeUnitAt(key[i] >> 4);
      raw[3 + 2 * i] = _hex.codeUnitAt(key[i] & 15);
    }
    return raw;
  } finally {
    key.fillRange(0, key.length, 0);
  }
}

/// Opens an authenticated, page-encrypted database. Opening an existing catalog
/// read-only may perform a one-time conversion before returning the reader.
Database openVaultDatabase(
  String path, {
  required Sodium sodium,
  required SecureKey masterKey,
  required Uint8List installationId,
  bool readOnly = false,
  void Function(Database source)? verifyLegacy,
  String? legacyBackupPrefix,
}) {
  configureNativeSqlite();
  final raw = _rawKey(sodium, masterKey, installationId);
  try {
    final file = File(path).absolute;
    if (_isPlaintext(file)) _migrate(file, raw, verifyLegacy);
    if (legacyBackupPrefix != null) {
      for (final entry in file.parent.listSync(followLinks: false)) {
        if (entry is! Directory ||
            !entry.uri.pathSegments
                .where((part) => part.isNotEmpty)
                .last
                .startsWith(legacyBackupPrefix)) {
          continue;
        }
        final backup = File.fromUri(
          entry.absolute.uri.resolve(file.uri.pathSegments.last),
        );
        if (_isPlaintext(backup)) _migrate(backup, raw, verifyLegacy);
      }
    }
    return _openKeyed(file.path, raw, readOnly: readOnly);
  } finally {
    raw.fillRange(0, raw.length, 0);
  }
}

Database _openKeyed(String path, Uint8List raw, {required bool readOnly}) {
  final db = sqlite3.open(
    path,
    mode: readOnly ? OpenMode.readOnly : OpenMode.readWriteCreate,
  );
  final nativeKey = calloc<Uint8>(raw.length);
  final key = nativeKey.asTypedList(raw.length);
  try {
    key.setAll(0, raw);
    if (_setKey(db.handle.cast<Void>(), nativeKey, raw.length) != 0 ||
        db.select('PRAGMA cipher_version').isEmpty) {
      throw const VaultDatabaseException();
    }
    db.execute('PRAGMA busy_timeout = 5000');
    db.execute('PRAGMA temp_store = MEMORY');
    db.execute('PRAGMA trusted_schema = OFF');
    db.execute('PRAGMA cipher_memory_security = ON');
    db.select('SELECT count(*) FROM sqlite_schema');
    return db;
  } on SqliteException catch (error) {
    db.dispose();
    if (error.resultCode == 26) throw const VaultDatabaseException();
    rethrow;
  } catch (_) {
    db.dispose();
    rethrow;
  } finally {
    key.fillRange(0, key.length, 0);
    calloc.free(nativeKey);
  }
}

bool _isPlaintext(File file) {
  final type = FileSystemEntity.typeSync(file.path, followLinks: false);
  if (type == FileSystemEntityType.notFound) return false;
  if (type != FileSystemEntityType.file) throw const VaultDatabaseException();
  final handle = file.openSync();
  try {
    final header = handle.readSync(_sqliteHeader.length);
    if (header.length != _sqliteHeader.length) return false;
    for (var i = 0; i < header.length; i++) {
      if (header[i] != _sqliteHeader[i]) return false;
    }
    return true;
  } finally {
    handle.closeSync();
  }
}

void _migrate(
  File file,
  Uint8List raw,
  void Function(Database source)? verifyLegacy,
) {
  // A separate SQLite lock serializes competing workers, including across
  // isolates and processes. This file has no tables or vault information.
  final gate = sqlite3.open('${file.path}.migration-lock');
  try {
    gate.execute('PRAGMA busy_timeout = 5000');
    gate.execute('BEGIN EXCLUSIVE');
    if (!_isPlaintext(file)) return;
    final stage = File('${file.path}.cipher-stage');
    // An interrupted export can always be discarded while the source exists.
    for (final suffix in ['', '-journal', '-wal', '-shm']) {
      final leftover = File('${stage.path}$suffix');
      if (leftover.existsSync()) leftover.deleteSync();
    }

    final source = sqlite3.open(file.path);
    try {
      source.execute('PRAGMA busy_timeout = 5000');
      source.execute('PRAGMA temp_store = MEMORY');
      source.execute('PRAGMA trusted_schema = OFF');
      source.execute('PRAGMA locking_mode = EXCLUSIVE');
      // SQLite folds all committed legacy WAL pages into the source before we
      // replace it. A busy legacy client aborts conversion without replacing it.
      final mode = source.select('PRAGMA journal_mode = DELETE');
      if (mode.single.values.single != 'delete') {
        throw const VaultDatabaseException();
      }
      source.execute('BEGIN EXCLUSIVE');
      source.execute('COMMIT');
      verifyLegacy?.call(source);
      _checkDatabase(source);
      final version = source.userVersion;
      final application = source
          .select('PRAGMA application_id')
          .single
          .values
          .single;
      final tables = _tableCounts(source);
      final schema = _schemaObjects(source);
      source.execute('ATTACH DATABASE ? AS encrypted KEY ?', [stage.path, raw]);
      source.execute('PRAGMA encrypted.synchronous = EXTRA');
      source.execute('PRAGMA encrypted.fullfsync = ON');
      source.select("SELECT sqlcipher_export('encrypted')");
      source.execute('PRAGMA encrypted.user_version = $version');
      source.execute('PRAGMA encrypted.application_id = $application');
      source.execute('DETACH DATABASE encrypted');
      final verified = _openKeyed(stage.path, raw, readOnly: true);
      try {
        _checkDatabase(verified);
        final copied = _tableCounts(verified);
        if (_isPlaintext(stage) ||
            verified.userVersion != version ||
            verified.select('PRAGMA application_id').single.values.single !=
                application ||
            schema != _schemaObjects(verified) ||
            tables.length != copied.length ||
            tables.entries.any((entry) => copied[entry.key] != entry.value)) {
          throw const VaultDatabaseException();
        }
      } finally {
        verified.dispose();
      }
    } finally {
      source.dispose();
    }

    final handle = stage.openSync(mode: FileMode.append);
    try {
      handle.flushSync();
    } finally {
      handle.closeSync();
    }
    _replaceDatabase(stage, file);
  } finally {
    // No writes are made to the lock database. Closing releases the lock.
    gate.dispose();
  }
}

void _checkDatabase(Database db) {
  final integrity = db.select('PRAGMA integrity_check');
  if (integrity.length != 1 || integrity.single.values.single != 'ok') {
    throw const VaultDatabaseException();
  }
}

String _schemaObjects(Database db) => jsonEncode(
  db
      .select(
        "SELECT type, name, tbl_name FROM sqlite_schema ORDER BY type, name",
      )
      .map((row) => row.values.toList())
      .toList(),
);

Map<String, Object?> _tableCounts(Database db) => {
  for (final row in db.select(
    "SELECT name FROM sqlite_schema WHERE type = 'table' AND name NOT LIKE 'sqlite_%'",
  ))
    row['name'] as String: db
        .select(
          'SELECT count(*) FROM "${(row['name'] as String).replaceAll('"', '""')}"',
        )
        .single
        .values
        .single,
};

void _replaceDatabase(File stage, File target) {
  if (Platform.isWindows) {
    final move = DynamicLibrary.open('kernel32.dll')
        .lookupFunction<
          Int32 Function(Pointer<Utf16>, Pointer<Utf16>, Uint32),
          int Function(Pointer<Utf16>, Pointer<Utf16>, int)
        >('MoveFileExW');
    final source = stage.path.toNativeUtf16();
    final destination = target.path.toNativeUtf16();
    try {
      const replaceExisting = 1;
      const writeThrough = 8;
      if (move(source, destination, replaceExisting | writeThrough) == 0) {
        throw const VaultDatabaseException();
      }
    } finally {
      malloc.free(source);
      malloc.free(destination);
    }
    return;
  }
  final process = DynamicLibrary.process();
  final openDirectory = process
      .lookupFunction<
        Pointer<Void> Function(Pointer<Utf8>),
        Pointer<Void> Function(Pointer<Utf8>)
      >('opendir');
  final dirFd = process
      .lookupFunction<
        Int32 Function(Pointer<Void>),
        int Function(Pointer<Void>)
      >('dirfd');
  final sync = process.lookupFunction<Int32 Function(Int32), int Function(int)>(
    'fsync',
  );
  final close = process
      .lookupFunction<
        Int32 Function(Pointer<Void>),
        int Function(Pointer<Void>)
      >('closedir');
  final path = target.parent.path.toNativeUtf8();
  try {
    final directory = openDirectory(path);
    if (directory == nullptr) throw const VaultDatabaseException();
    try {
      final fd = dirFd(directory);
      if (fd < 0) throw const VaultDatabaseException();
      stage.renameSync(target.path);
      if (sync(fd) != 0) throw const VaultDatabaseException();
    } finally {
      close(directory);
    }
  } finally {
    malloc.free(path);
  }
}
