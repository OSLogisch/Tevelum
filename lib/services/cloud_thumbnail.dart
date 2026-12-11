import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:sodium/sodium_sumo.dart';
import 'package:sqlite3/sqlite3.dart';

import '../adapters/platform/document_sources.dart';
import 'cloud_metadata.dart';
import 'storage_transport.dart';

/// Media thumbnails have their own key domain and never contain source names.
final class CloudThumbnail {
  CloudThumbnail(
    this._sodium,
    this._initialStorage,
    this._directory, {
    StorageTransport? Function()? currentStorage,
    Database? cache,
  }) : _currentStorage = currentStorage,
       _database = _prepareCache(cache);

  static const _cacheBytes = 8 * 1024 * 1024;
  static const _diskBytes = 32 * 1024 * 1024;
  static const _diskEntries = 256;
  static const _diskAge = Duration(days: 30);
  static const _touchInterval = Duration(hours: 1);
  static const _parallelDownloads = 2;
  final _cache = LinkedHashMap<StorageDocumentRef, _EncryptedThumbnail>();
  final _loading = <StorageDocumentRef, Future<_EncryptedThumbnail?>>{};
  final _queuedDownloads = Queue<Completer<void>>();
  int _activeDownloads = 0;
  int _cachedBytes = 0;
  bool _closed = false;

  static const maxBytes = 1024 * 1024;
  static const _edge = 448;
  static const _magic = [0x54, 0x56, 0x54, 0x31]; // TVT1
  static const _decodeLimit = 26 * 1024 * 1024;

  final SodiumSumo _sodium;
  final StorageTransport? _initialStorage;
  final StorageTransport? Function()? _currentStorage;
  final Future<Directory> Function() _directory;
  final Database? _database;

  StorageTransport? get _storage {
    final current = _currentStorage;
    return current == null ? _initialStorage : current();
  }

  static String? objectId(String name) =>
      name.length == 37 &&
          name.endsWith('.tvlt') &&
          CloudMetadataCodec.isId(name.substring(0, 32))
      ? name.substring(0, 32)
      : null;

  static bool hasMagic(List<int> bytes) =>
      bytes.length >= _magic.length &&
      _magic.indexed.every((part) => bytes[part.$1] == part.$2);

  Future<int?> publish({
    required StorageTopicRef topic,
    required String fileId,
    required SecureKey master,
    required String mime,
    String? path,
    DocumentSource? source,
  }) async {
    final staging = await (await _directory()).createTemp('tevelum-preview-');
    try {
      final target = File.fromUri(staging.uri.resolve('$fileId.tvlt'));
      await prepare(
        target,
        topic: topic,
        master: master,
        mime: mime,
        path: path,
        source: source,
      );
      return await publishPrepared(target, topic);
    } on Exception {
      return null;
    } finally {
      await staging.delete(recursive: true);
    }
  }

  Future<void> prepare(
    File target, {
    required StorageTopicRef topic,
    required SecureKey master,
    required String mime,
    String? path,
    DocumentSource? source,
  }) async {
    final fileId = objectId(target.uri.pathSegments.last);
    if (fileId == null ||
        _closed ||
        (!mime.startsWith('image/') && !mime.startsWith('video/')))
      return;
    Uint8List? preview;
    try {
      if (source is DocumentPreviewSource) {
        preview = await (source as DocumentPreviewSource).thumbnail();
        if (preview != null && preview.isEmpty) preview = null;
      }
      if (preview == null && mime.startsWith('image/') && path != null) {
        preview = await _thumbnailFromPath(path);
      }
      if (preview == null || preview.length + 44 > maxBytes) return;
      final aead = _sodium.crypto.aeadXChaCha20Poly1305IETF;
      final nonce = _sodium.randombytes.buf(aead.nonceBytes);
      final bytes = _withKey(
        master,
        (key) => aead.encrypt(
          message: preview!,
          nonce: nonce,
          key: key,
          additionalData: _context(topic, fileId),
        ),
      );
      await target.writeAsBytes([..._magic, ...nonce, ...bytes], flush: true);
    } on Exception {
      if (await target.exists()) await target.delete();
    } finally {
      preview?.fillRange(0, preview.length, 0);
    }
  }

  Future<int?> publishPrepared(File target, StorageTopicRef topic) async {
    final storage = _storage;
    final fileId = objectId(target.uri.pathSegments.last);
    if (_closed || storage == null || fileId == null) return null;
    try {
      if (!await target.exists() || await target.length() > maxBytes)
        return null;
      final envelope = await target.readAsBytes();
      if (!hasMagic(envelope)) return null;
      final receipt = await storage.sendDocument(topic, target);
      final document = await receipt.confirmed;
      if (document.ref.topic != topic ||
          document.ref.messageId <= 0 ||
          document.name != '$fileId.tvlt' ||
          document.size != envelope.length)
        return null;
      if (!_closed) _writeDisk(document.ref, (fileId, envelope));
      return document.ref.messageId;
    } on Exception {
      // A preview is optional. The verified source remains usable on failure.
      return null;
    }
  }

  Future<ui.Image?> load(StorageDocumentRef ref, SecureKey master) async {
    if (_closed) return null;
    final thumbnail = await _encrypted(ref, master);
    if (thumbnail == null || _closed) return null;
    final plain = _decrypt(ref, master, thumbnail);
    if (plain == null) return null;
    try {
      final image = await _decode(plain);
      if (!_closed) return image;
      image?.dispose();
      return null;
    } finally {
      plain.fillRange(0, plain.length, 0);
    }
  }

  Uint8List? _decrypt(
    StorageDocumentRef ref,
    SecureKey master,
    _EncryptedThumbnail thumbnail,
  ) {
    final (id, bytes) = thumbnail;
    final aead = _sodium.crypto.aeadXChaCha20Poly1305IETF;
    final nonceEnd = _magic.length + aead.nonceBytes;
    if (bytes.length <= nonceEnd + aead.aBytes ||
        bytes.length > maxBytes ||
        !hasMagic(bytes)) {
      return null;
    }
    return _withKey(
      master,
      (key) => aead.decrypt(
        cipherText: Uint8List.sublistView(bytes, nonceEnd),
        nonce: Uint8List.sublistView(bytes, _magic.length, nonceEnd),
        key: key,
        additionalData: _context(ref.topic, id),
      ),
    );
  }

  Future<_EncryptedThumbnail?> _encrypted(
    StorageDocumentRef ref,
    SecureKey master,
  ) async {
    final cached = _cache.remove(ref);
    if (cached != null) {
      _cache[ref] = cached;
      return cached;
    }
    final outstanding = _loading[ref];
    if (outstanding != null) return outstanding;
    final download = _readOrDownload(ref, master);
    _loading[ref] = download;
    try {
      final result = await download;
      if (result != null && !_closed) {
        _cache[ref] = result;
        _cachedBytes += result.$2.length;
        while (_cachedBytes > _cacheBytes) {
          _cachedBytes -= _cache.remove(_cache.keys.first)!.$2.length;
        }
      }
      return result;
    } finally {
      _loading.remove(ref);
    }
  }

  Future<_EncryptedThumbnail?> _readOrDownload(
    StorageDocumentRef ref,
    SecureKey master,
  ) async {
    final cached = _readDisk(ref);
    if (cached != null) return cached;
    if (_storage == null) return null;
    final thumbnail = await _downloadQueued(ref);
    if (thumbnail == null || _closed) return null;
    final verified = _decrypt(ref, master, thumbnail);
    if (verified == null) return null;
    verified.fillRange(0, verified.length, 0);
    _writeDisk(ref, thumbnail);
    return thumbnail;
  }

  Future<_EncryptedThumbnail?> _downloadQueued(StorageDocumentRef ref) async {
    if (_activeDownloads < _parallelDownloads) {
      _activeDownloads++;
    } else {
      final waiting = Completer<void>();
      _queuedDownloads.add(waiting);
      await waiting.future;
    }
    try {
      final storage = _storage;
      if (_closed || storage == null) return null;
      return await _download(ref, storage);
    } finally {
      if (_queuedDownloads.isEmpty) {
        _activeDownloads--;
      } else {
        _queuedDownloads.removeFirst().complete();
      }
    }
  }

  Future<_EncryptedThumbnail?> _download(
    StorageDocumentRef ref,
    StorageTransport storage,
  ) async {
    final info = await storage.inspectDocument(ref);
    final id = objectId(info.name);
    if (info.ref != ref || id == null) return null;
    final envelope = await downloadStorageDocument(
      storage,
      ref,
      maxBytes: maxBytes,
    );
    try {
      final input = await envelope.open();
      try {
        final bytes = await input.read(maxBytes + 1);
        return bytes.length <= maxBytes && hasMagic(bytes) ? (id, bytes) : null;
      } finally {
        await input.close();
      }
    } finally {
      await storage.releaseDownloadedDocument(ref);
    }
  }

  static List<int> _cacheKey(StorageDocumentRef ref) => [
    ref.topic.scope.accountId,
    ref.topic.scope.chatId,
    ref.topic.topicId,
    ref.messageId,
  ];

  static const _cacheWhere =
      'account_id = ? AND chat_id = ? AND topic_id = ? AND message_id = ?';

  static const _cacheSchema =
      """
    CREATE TABLE IF NOT EXISTS cloud_thumbnail_cache (
      account_id INTEGER NOT NULL,
      chat_id INTEGER NOT NULL,
      topic_id INTEGER NOT NULL,
      message_id INTEGER NOT NULL,
      object_id TEXT NOT NULL CHECK(length(object_id) = 32),
      envelope BLOB NOT NULL CHECK(length(envelope) BETWEEN 45 AND $maxBytes),
      accessed INTEGER NOT NULL,
      PRIMARY KEY (account_id, chat_id, topic_id, message_id)
    ) WITHOUT ROWID;
    CREATE INDEX IF NOT EXISTS cloud_thumbnail_cache_access
      ON cloud_thumbnail_cache(accessed DESC, account_id, chat_id, topic_id, message_id);
  """;

  static Database? _prepareCache(Database? database) {
    try {
      database?.execute(_cacheSchema);
      return database;
    } on SqliteException {
      return null;
    } on StateError {
      return null;
    }
  }

  _EncryptedThumbnail? _readDisk(StorageDocumentRef ref) {
    final database = _database;
    if (database == null || _closed) return null;
    final now = DateTime.now().millisecondsSinceEpoch;
    final key = _cacheKey(ref);
    try {
      final rows = database.select(
        'SELECT object_id, envelope, accessed FROM cloud_thumbnail_cache '
        'WHERE $_cacheWhere AND accessed >= ?',
        [...key, now - _diskAge.inMilliseconds],
      );
      if (rows.isEmpty) return null;
      final row = rows.single;
      final id = row['object_id'] as String;
      final bytes = row['envelope'] as Uint8List;
      if (!CloudMetadataCodec.isId(id) || !hasMagic(bytes)) return null;
      if ((row['accessed'] as int) < now - _touchInterval.inMilliseconds) {
        database.execute(
          'UPDATE cloud_thumbnail_cache SET accessed = ? WHERE $_cacheWhere',
          [now, ...key],
        );
      }
      return (id, bytes);
    } on SqliteException {
      return null;
    } on StateError {
      return null;
    }
  }

  void _writeDisk(StorageDocumentRef ref, _EncryptedThumbnail thumbnail) {
    final database = _database;
    if (database == null || _closed) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    final (id, bytes) = thumbnail;
    try {
      database.execute('SAVEPOINT cloud_thumbnail_write');
      try {
        database.execute(
          'INSERT OR REPLACE INTO cloud_thumbnail_cache VALUES (?, ?, ?, ?, ?, ?, ?)',
          [..._cacheKey(ref), id, bytes, now],
        );
        database.execute(
          'DELETE FROM cloud_thumbnail_cache WHERE accessed < ?',
          [now - _diskAge.inMilliseconds],
        );
        database.execute('''
          DELETE FROM cloud_thumbnail_cache
          WHERE (account_id, chat_id, topic_id, message_id) IN (
            SELECT account_id, chat_id, topic_id, message_id FROM (
              SELECT account_id, chat_id, topic_id, message_id,
                row_number() OVER recent AS count,
                sum(length(envelope)) OVER recent AS bytes
              FROM cloud_thumbnail_cache
              WINDOW recent AS (
                ORDER BY accessed DESC, account_id, chat_id, topic_id, message_id
              )
            ) WHERE count > $_diskEntries OR bytes > $_diskBytes
          )
          ''');
        database.execute('RELEASE cloud_thumbnail_write');
      } on Object {
        database.execute('ROLLBACK TO cloud_thumbnail_write');
        database.execute('RELEASE cloud_thumbnail_write');
        rethrow;
      }
    } on SqliteException {
      // Preview caching is optional when the database is busy or full.
    } on StateError {
      // The vault may have locked during a download.
    }
  }

  void close() {
    _closed = true;
    _cache.clear();
    _cachedBytes = 0;
  }

  static Future<Uint8List?> _thumbnailFromPath(String path) async {
    final file = await File(path).open();
    try {
      if (await file.length() > _decodeLimit) return null;
      final bytes = await file.read(_decodeLimit + 1);
      try {
        if (bytes.length > _decodeLimit) return null;
        final image = await _decode(bytes);
        try {
          final encoded = await image?.toByteData(
            format: ui.ImageByteFormat.png,
          );
          return encoded?.buffer.asUint8List(
            encoded.offsetInBytes,
            encoded.lengthInBytes,
          );
        } finally {
          image?.dispose();
        }
      } finally {
        bytes.fillRange(0, bytes.length, 0);
      }
    } finally {
      await file.close();
    }
  }

  static Future<ui.Image?> _decode(Uint8List bytes) async {
    final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
    ui.ImageDescriptor? image;
    ui.Codec? codec;
    try {
      image = await ui.ImageDescriptor.encoded(buffer);
      if (image.width < 1 ||
          image.height < 1 ||
          image.width * image.height > 80 * 1000 * 1000) {
        return null;
      }
      final scale = min(1.0, _edge / max(image.width, image.height));
      codec = await image.instantiateCodec(
        targetWidth: max(1, (image.width * scale).round()),
        targetHeight: max(1, (image.height * scale).round()),
      );
      return (await codec.getNextFrame()).image;
    } finally {
      codec?.dispose();
      image?.dispose();
      buffer.dispose();
    }
  }

  static Uint8List _context(StorageTopicRef topic, String id) =>
      ascii.encode('TVT1:${topic.scope.chatId}:${topic.topicId}:$id');

  T _withKey<T>(SecureKey master, T Function(SecureKey) operation) {
    final bytes = _sodium.crypto.genericHash(
      message: ascii.encode('TVT1 vault thumbnail key'),
      outLen: 32,
      key: master,
    );
    SecureKey? key;
    try {
      key = _sodium.secureCopy(bytes);
      return operation(key);
    } finally {
      bytes.fillRange(0, bytes.length, 0);
      key?.dispose();
    }
  }
}

String cloudMimeType(String name) =>
    switch (name.split('.').last.toLowerCase()) {
      'jpg' || 'jpeg' => 'image/jpeg',
      'png' => 'image/png',
      'gif' => 'image/gif',
      'webp' => 'image/webp',
      'heic' || 'heif' => 'image/heif',
      'bmp' => 'image/bmp',
      'tif' || 'tiff' => 'image/tiff',
      'avif' => 'image/avif',
      'mov' => 'video/quicktime',
      'mp4' || 'm4v' => 'video/mp4',
      'webm' => 'video/webm',
      'mkv' => 'video/x-matroska',
      'pdf' => 'application/pdf',
      'mp3' => 'audio/mpeg',
      'wav' => 'audio/wav',
      'zip' => 'application/zip',
      'txt' => 'text/plain',
      _ => 'application/octet-stream',
    };

typedef _EncryptedThumbnail = (String id, Uint8List bytes);
