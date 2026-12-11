import 'dart:convert';
import 'dart:typed_data';

import 'package:sodium/sodium_sumo.dart';
import 'package:tvl_core/tvl_core.dart';

import 'cloud_tree.dart';

/// Authenticated, versioned envelope for a single batch in a vault's metadata
/// topic. Telegram filenames contain only a random operation ID.
final class CloudMetadataCodec {
  const CloudMetadataCodec(
    this._sodium, {
    required this.chatId,
    required this.topicId,
  });

  static const maxBytes = 1024 * 1024;
  static const minBytes = 45;
  static const _maxEdits = 4096;
  static final _idPattern = RegExp(r'^[a-f0-9]{32}$');
  static final _magic = ascii.encode('TVI1');

  final SodiumSumo _sodium;
  final int chatId;
  final int topicId;

  static bool isId(String value) =>
      value.length == 32 && _idPattern.hasMatch(value);

  static String? operationFromFilename(String filename) =>
      filename.length == 37 &&
          filename.endsWith('.tvli') &&
          isId(filename.substring(0, 32))
      ? filename.substring(0, 32)
      : null;

  static bool hasMagic(List<int> bytes) =>
      bytes.length >= _magic.length &&
      _magic.indexed.every((part) => bytes[part.$1] == part.$2);

  String newId() => _sodium.randombytes
      .buf(16)
      .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
      .join();

  String migrationId(SecureKey master, String legacyId) => _sodium.crypto
      .genericHash(
        message: utf8.encode('TVI1 vault migration:$chatId:$topicId:$legacyId'),
        outLen: 16,
        key: master,
      )
      .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
      .join();

  String stableId(SecureKey master, String identity) => _sodium.crypto
      .genericHash(
        message: utf8.encode('Tevelum cloud object:$chatId:$identity'),
        outLen: 16,
        key: master,
      )
      .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
      .join();

  Uint8List ciphertextDigest(Uint8List envelope) =>
      _sodium.crypto.genericHash(message: envelope, outLen: 32);

  Uint8List encode(
    SecureKey master,
    String operation,
    List<CloudEdit> edits, {
    CloudProfileEdit? profile,
    bool recovered = false,
    List<CloudPayloadRetirement> retiredPayloads = const [],
  }) {
    if (!isId(operation) ||
        edits.isEmpty && profile == null ||
        edits.length > _maxEdits ||
        retiredPayloads.length > _maxEdits) {
      throw _invalid;
    }
    final aead = _sodium.crypto.aeadXChaCha20Poly1305IETF;
    final plain = utf8.encode(
      jsonEncode({
        if (recovered) 'recovered': true,
        'edits': edits.map(_encodeEdit).toList(),
        if (retiredPayloads.isNotEmpty)
          'retired': [
            for (final ref in retiredPayloads)
              [ref.topicId, ref.manifestMessageId, ref.direct],
          ],
        'profile': profile == null ? null : _encodeProfile(profile),
      }),
    );
    try {
      if (plain.length >
          maxBytes - _magic.length - aead.nonceBytes - aead.aBytes) {
        throw _invalid;
      }
      final nonce = _sodium.randombytes.buf(aead.nonceBytes);
      final cipher = _withKey(
        master,
        (key) => aead.encrypt(
          message: plain,
          nonce: nonce,
          key: key,
          additionalData: _context(operation),
        ),
      );
      return Uint8List.fromList([..._magic, ...nonce, ...cipher]);
    } finally {
      plain.fillRange(0, plain.length, 0);
    }
  }

  CloudChange decode(
    SecureKey master,
    String operation,
    int messageId,
    Uint8List envelope,
  ) {
    final aead = _sodium.crypto.aeadXChaCha20Poly1305IETF;
    final nonceEnd = _magic.length + aead.nonceBytes;
    if (!isId(operation) ||
        messageId <= 0 ||
        envelope.length <= nonceEnd + aead.aBytes ||
        envelope.length > maxBytes ||
        !hasMagic(envelope)) {
      throw _invalid;
    }

    final Uint8List plain;
    try {
      plain = _withKey(
        master,
        (key) => aead.decrypt(
          cipherText: Uint8List.sublistView(envelope, nonceEnd),
          nonce: Uint8List.sublistView(envelope, _magic.length, nonceEnd),
          key: key,
          additionalData: _context(operation),
        ),
      );
    } on SodiumException {
      throw const TvlException(
        TvlErrorCode.authenticationFailed,
        'Could not authenticate cloud metadata',
      );
    }
    try {
      final data = jsonDecode(utf8.decode(plain));
      if (data case {'edits': List edits, 'profile': final profile}
          when edits.length <= _maxEdits &&
              (edits.isNotEmpty || profile != null)) {
        return CloudChange(
          messageId,
          operation,
          edits.map(_decodeEdit),
          profile: profile == null ? null : _decodeProfile(profile),
          recovered: data['recovered'] == true,
          retiredPayloads: _decodeRetirements(data['retired']),
        );
      }
      throw _invalid;
    } on FormatException {
      throw _invalid;
    } finally {
      plain.fillRange(0, plain.length, 0);
    }
  }

  Uint8List _context(String operation) =>
      ascii.encode('TVI1:$chatId:$topicId:$operation');

  T _withKey<T>(SecureKey master, T Function(SecureKey) use) {
    final bytes = _sodium.crypto.genericHash(
      message: ascii.encode('TVI1 vault metadata key'),
      outLen: 32,
      key: master,
    );
    SecureKey? key;
    try {
      key = _sodium.secureCopy(bytes);
      return use(key);
    } finally {
      bytes.fillRange(0, bytes.length, 0);
      key?.dispose();
    }
  }

  static List<CloudPayloadRetirement> _decodeRetirements(Object? value) {
    if (value == null) return const [];
    if (value is! List || value.length > _maxEdits) throw _invalid;
    return [
      for (final item in value)
        if (item case [
          int topic,
          int message,
          bool direct,
        ] when topic > 0 && message > 0)
          (topicId: topic, manifestMessageId: message, direct: direct)
        else
          throw _invalid,
    ];
  }

  static Map<String, Object?> _encodeEdit(CloudEdit edit) {
    final entry = edit.entry;
    final file = entry?.file;
    final value = <String, Object?>{
      'id': edit.id,
      'expected': edit.expected,
      'entry': entry == null
          ? null
          : {
              'name': entry.name,
              'parent': entry.parentId,
              'topic': entry.topicId,
              if (entry.trashed) 'trashed': true,
              if (entry.directKind case final kind?) 'direct': kind.name,
              'file': file == null
                  ? null
                  : {
                      'topic': file.topicId,
                      'manifest': file.manifestMessageId,
                      'thumbnail': file.thumbnailMessageId,
                      'size': file.size,
                      'mime': file.mimeType,
                      'added': file.addedAt.millisecondsSinceEpoch,
                    },
            },
    };
    _decodeEdit(value);
    return value;
  }

  static CloudEdit _decodeEdit(Object? value) {
    if (value case {
      'id': String id,
      'expected': final expected,
      'entry': final data,
    } when isId(id) && _optionalPositiveInt(expected)) {
      final revision = expected as int?;
      if (data == null && revision != null) {
        return CloudEdit.remove(id, expected: revision);
      }
      if (data
          case {
            'name': String name,
            'parent': final parent,
            'topic': final topic,
            'file': final file,
          }
          when name.isNotEmpty &&
              name.length <= 1024 &&
              (parent == null || parent is String && isId(parent)) &&
              _optionalPositiveInt(topic)) {
        final fields = data as Map;
        final trashed = fields['trashed'] ?? false;
        final direct = fields['direct'];
        if (trashed is! bool || direct != null && file == null) throw _invalid;
        final kind = CloudDirectKind.values
            .where((value) => value.name == direct)
            .firstOrNull;
        if (direct != null && kind == null) throw _invalid;
        return CloudEdit.put(
          CloudEntry(
            id: id,
            name: name,
            parentId: parent as String?,
            topicId: topic as int?,
            file: file == null ? null : _decodeFile(file),
            trashed: trashed,
            directKind: kind,
          ),
          expected: revision,
        );
      }
    }
    throw _invalid;
  }

  static CloudFile _decodeFile(Object value) {
    if (value
        case {
          'topic': int topic,
          'manifest': int manifest,
          'thumbnail': final thumbnail,
          'size': int size,
          'mime': String mime,
          'added': int added,
        }
        when topic > 0 &&
            manifest > 0 &&
            _optionalPositiveInt(thumbnail) &&
            size >= 0 &&
            mime.length <= 255 &&
            added.abs() <= 8640000000000000) {
      return (
        topicId: topic,
        manifestMessageId: manifest,
        thumbnailMessageId: thumbnail as int?,
        size: size,
        mimeType: mime,
        addedAt: DateTime.fromMillisecondsSinceEpoch(added, isUtc: true),
      );
    }
    throw _invalid;
  }

  static Map<String, Object?> _encodeProfile(CloudProfileEdit profile) {
    final value = {
      'expected': profile.expected,
      'name': profile.value.name,
      'icon': profile.value.icon,
      'color': profile.value.color,
      'galleries': [
        for (final gallery in profile.value.galleries)
          {
            'id': gallery.id,
            'name': gallery.name,
            'icon': gallery.icon,
            'color': gallery.color,
            'folder': gallery.folderId,
          },
      ],
    };
    _decodeProfile(value);
    return value;
  }

  static CloudProfileEdit _decodeProfile(Object input) {
    if (input
        case {
          'expected': final expected,
          'name': String name,
          'icon': int icon,
          'color': int color,
          'galleries': List entries,
        }
        when _optionalPositiveInt(expected) &&
            _validAppearance(name, icon, color)) {
      final galleries = <CloudGallery>[];
      final knownIds = <String>{};
      for (final entry in entries) {
        if (entry
            case {
              'id': String id,
              'name': String name,
              'icon': int icon,
              'color': int color,
              'folder': String folder,
            }
            when isId(id) &&
                isId(folder) &&
                knownIds.add(id) &&
                _validAppearance(name, icon, color)) {
          galleries.add((
            id: id,
            name: name,
            icon: icon,
            color: color,
            folderId: folder,
          ));
        } else {
          throw _invalid;
        }
      }
      return (
        expected: expected as int?,
        value: CloudVaultProfile(
          name: name,
          icon: icon,
          color: color,
          galleries: galleries,
        ),
      );
    }
    throw _invalid;
  }

  static bool _validAppearance(String name, int icon, int color) =>
      name.trim().isNotEmpty &&
      name.length <= 128 &&
      icon >= 0 &&
      icon < 256 &&
      color >= 0xff000000 &&
      color <= 0xffffffff;

  static bool _optionalPositiveInt(Object? value) =>
      value == null || value is int && value > 0;

  static const _invalid = TvlException(
    TvlErrorCode.invalidFormat,
    'Invalid cloud metadata',
  );
}
