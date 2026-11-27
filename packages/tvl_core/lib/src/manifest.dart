import 'dart:convert';
import 'dart:typed_data';

import 'format.dart';
import 'strict_json.dart';

enum TvlCompression { raw, zstd, mixed }

final class TvlManifestPart {
  const TvlManifestPart._({
    required this.number,
    required this.plainBytes,
    required this.storedBytes,
    required this.hash,
    this.messageId,
  });

  final int number;
  final int plainBytes;
  final int storedBytes;
  final String hash;
  final String? messageId;
}

final class TvlManifest {
  const TvlManifest._({
    required this.objectId,
    required this.name,
    required this.size,
    required this.mime,
    required this.created,
    required this.modified,
    required this.uploaded,
    required this.compression,
    required this.parts,
    required this.contentHash,
  });

  final String objectId;
  final String name;
  final int size;
  final String? mime;
  final DateTime? created;
  final DateTime? modified;
  final DateTime uploaded;
  final TvlCompression compression;
  final List<TvlManifestPart> parts;
  final String contentHash;

  static void checkName(String name) {
    if (!isTvlScalarText(name) || !_safeName(name)) throw _invalidManifest;
  }

  /// Decodes only authenticated manifest bytes. A caller must still verify
  /// the fragment envelopes, stored hashes and combined content hash.
  factory TvlManifest.decode(Uint8List bytes, TvlHeader authenticatedHeader) {
    if (bytes.length > TvlHeader.maxMetadataBytes) {
      throw const TvlException(
        TvlErrorCode.limitExceeded,
        'Manifest too large',
      );
    }
    if (authenticatedHeader.kind != TvlKind.manifest) {
      throw const TvlException(
        TvlErrorCode.conflict,
        'Expected manifest header',
      );
    }
    if (bytes.length >= 3 &&
        bytes[0] == 0xef &&
        bytes[1] == 0xbb &&
        bytes[2] == 0xbf) {
      throw _invalidManifest;
    }
    final Object? decoded;
    try {
      decoded = decodeTvlJson(utf8.decode(bytes));
    } on FormatException {
      throw _invalidManifest;
    }
    final root = _object(
      decoded,
      {
        'version',
        'id',
        'name',
        'size',
        'mime',
        'created',
        'modified',
        'uploaded',
        'compression',
        'count',
        'parts',
        'contentHash',
      },
      {'extensions'},
    );
    if (root['version'] is! int || root['version'] != 1) {
      throw _invalidManifest;
    }
    final id = _hex(root['id'], 32);
    if (id != _bytesToHex(authenticatedHeader.objectId)) {
      throw const TvlException(TvlErrorCode.conflict, 'Manifest ID mismatch');
    }
    final name = root['name'];
    if (name is! String) throw _invalidManifest;
    checkName(name);
    final size = _decimal(root['size']);
    final mime = root['mime'];
    if (mime != null && mime is! String) {
      throw _invalidManifest;
    }
    final created = root['created'];
    final modified = root['modified'];
    final compression = switch (root['compression']) {
      'raw' => TvlCompression.raw,
      'zstd' => TvlCompression.zstd,
      'mixed' => TvlCompression.mixed,
      _ => throw _invalidManifest,
    };
    final parts = root['parts'];
    final count = root['count'];
    if (count is! int ||
        count < 1 ||
        count > TvlHeader.maxFragments ||
        parts is! List<Object?> ||
        parts.length != count ||
        (size == 0 && count != 1)) {
      throw _invalidManifest;
    }
    var remaining = size;
    final checkedParts = <TvlManifestPart>[];
    for (var index = 0; index < count; index++) {
      final row = _object(
        parts[index],
        {'n', 'plain', 'stored', 'hash'},
        {'messageId'},
      );
      final number = index + 1;
      if (row['n'] is! int || row['n'] != number) {
        throw _invalidManifest;
      }
      final plain = _decimal(row['plain']);
      final stored = _decimal(row['stored']);
      if (plain > remaining ||
          (size > 0 && plain == 0) ||
          stored < TvlHeader.length + 4 + 22 ||
          stored > TvlHeader.maxFragmentBytes) {
        throw _invalidManifest;
      }
      remaining -= plain;
      final messageId = row['messageId'];
      if (row.containsKey('messageId')) {
        _decimal(messageId);
      }
      checkedParts.add(
        TvlManifestPart._(
          number: number,
          plainBytes: plain,
          storedBytes: stored,
          hash: _hex(row['hash'], 64),
          messageId: messageId as String?,
        ),
      );
    }
    if (remaining != 0) {
      throw _invalidManifest;
    }
    return TvlManifest._(
      objectId: id,
      name: name,
      size: size,
      mime: mime as String?,
      created: created == null ? null : _timestamp(created),
      modified: modified == null ? null : _timestamp(modified),
      uploaded: _timestamp(root['uploaded']),
      compression: compression,
      parts: List.unmodifiable(checkedParts),
      contentHash: _hex(root['contentHash'], 64),
    );
  }
}

const _invalidManifest = TvlException(
  TvlErrorCode.invalidFormat,
  'Invalid TVL manifest',
);

Map<String, Object?> _object(
  Object? value,
  Set<String> required,
  Set<String> optional,
) {
  if (value is! Map<String, Object?> ||
      !required.every(value.containsKey) ||
      value.keys.any(
        (key) => !required.contains(key) && !optional.contains(key),
      )) {
    throw _invalidManifest;
  }
  return value;
}

final _lowerHex = RegExp(r'^[0-9a-f]+$');
final _decimalShape = RegExp(r'^(?:0|[1-9][0-9]*)$');
final _timeShape = RegExp(r'^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z$');
final _forbiddenNameChars = RegExp(r'[\x00-\x1f<>:"/\\|?*]');
final _deviceName = RegExp(
  r'^(?:CON|PRN|AUX|NUL|CONIN\$|CONOUT\$|(?:COM|LPT)[1-9¹²³])$',
);

String _hex(Object? value, int length) {
  if (value is! String ||
      value.length != length ||
      _lowerHex.stringMatch(value) != value) {
    throw _invalidManifest;
  }
  return value;
}

String _bytesToHex(Uint8List value) =>
    value.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();

int _decimal(Object? value) {
  if (value is! String ||
      value.length > 19 ||
      _decimalShape.stringMatch(value) != value) {
    throw _invalidManifest;
  }
  final result = int.tryParse(value, radix: 10);
  if (result == null) {
    throw const TvlException(
      TvlErrorCode.limitExceeded,
      'Decimal size overflow',
    );
  }
  return result;
}

DateTime _timestamp(Object? value) {
  if (value is! String || value.length != 24 || !_timeShape.hasMatch(value)) {
    throw _invalidManifest;
  }
  final result = DateTime.tryParse(value);
  if (result == null || result.toIso8601String() != value) {
    throw _invalidManifest;
  }
  return result;
}

bool _safeName(String value) =>
    value.isNotEmpty &&
    !value.endsWith(' ') &&
    !value.endsWith('.') &&
    !_forbiddenNameChars.hasMatch(value) &&
    !_deviceName.hasMatch(value.split('.').first.trimRight().toUpperCase());
