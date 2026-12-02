import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:sodium/sodium_sumo.dart';

import '../adapters/platform/document_sources.dart';
import 'cloud_metadata.dart';
import 'storage_transport.dart';

/// Media thumbnails have their own key domain and never contain source names.
final class CloudThumbnail {
  CloudThumbnail(this._sodium, this._storage, this._directory);

  static const _cacheBytes = 8 * 1024 * 1024;
  final _cache = LinkedHashMap<StorageDocumentRef, _EncryptedThumbnail>();
  final _loading = <StorageDocumentRef, Future<_EncryptedThumbnail?>>{};
  int _cachedBytes = 0;
  bool _closed = false;

  static const maxBytes = 1024 * 1024;
  static const _edge = 448;
  static const _magic = [0x54, 0x56, 0x54, 0x31]; // TVT1
  static const _decodeLimit = 26 * 1024 * 1024;

  final SodiumSumo _sodium;
  final StorageTransport _storage;
  final Future<Directory> Function() _directory;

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
    if (!mime.startsWith('image/') && !mime.startsWith('video/')) return null;
    Uint8List? preview;
    try {
      if (source is DocumentPreviewSource) {
        preview = await (source as DocumentPreviewSource).thumbnail();
        if (preview != null && preview.isEmpty) preview = null;
      }
      if (preview == null && mime.startsWith('image/') && path != null) {
        preview = await _thumbnailFromPath(path);
      }
      if (preview == null || preview.length + 44 > maxBytes) return null;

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
      final staging = await (await _directory()).createTemp('tevelum-preview-');
      try {
        final target = File.fromUri(staging.uri.resolve('$fileId.tvlt'));
        await target.writeAsBytes([..._magic, ...nonce, ...bytes], flush: true);
        final receipt = await _storage.sendDocument(topic, target);
        final document = await receipt.confirmed;
        if (document.ref.topic != topic ||
            document.ref.messageId <= 0 ||
            document.name != '$fileId.tvlt') {
          return null;
        }
        return document.ref.messageId;
      } finally {
        await staging.delete(recursive: true);
      }
    } on Exception {
      // A media provider can omit or fail to decode thumbnails. The verified
      // original still remains usable and gets its file-type icon.
      return null;
    } finally {
      preview?.fillRange(0, preview.length, 0);
    }
  }

  Future<ui.Image?> load(StorageDocumentRef ref, SecureKey master) async {
    if (_closed) return null;
    final thumbnail = await _encrypted(ref);
    if (thumbnail == null || _closed) return null;
    final (id, bytes) = thumbnail;
    final aead = _sodium.crypto.aeadXChaCha20Poly1305IETF;
    final nonceEnd = _magic.length + aead.nonceBytes;
    if (bytes.length <= nonceEnd + aead.aBytes ||
        bytes.length > maxBytes ||
        !hasMagic(bytes)) {
      return null;
    }
    final plain = _withKey(
      master,
      (key) => aead.decrypt(
        cipherText: Uint8List.sublistView(bytes, nonceEnd),
        nonce: Uint8List.sublistView(bytes, _magic.length, nonceEnd),
        key: key,
        additionalData: _context(ref.topic, id),
      ),
    );
    try {
      final image = await _decode(plain);
      if (!_closed) return image;
      image?.dispose();
      return null;
    } finally {
      plain.fillRange(0, plain.length, 0);
    }
  }

  Future<_EncryptedThumbnail?> _encrypted(StorageDocumentRef ref) async {
    final cached = _cache.remove(ref);
    if (cached != null) {
      _cache[ref] = cached;
      return cached;
    }
    final outstanding = _loading[ref];
    if (outstanding != null) return outstanding;
    final download = _download(ref);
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

  Future<_EncryptedThumbnail?> _download(StorageDocumentRef ref) async {
    final info = await _storage.inspectDocument(ref);
    final id = objectId(info.name);
    if (info.ref != ref || id == null) return null;
    final envelope = await downloadStorageDocument(
      _storage,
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
      await _storage.releaseDownloadedDocument(ref);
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
