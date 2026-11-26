import 'dart:typed_data';

enum TvlErrorCode {
  unsupported,
  invalidFormat,
  authenticationFailed,
  missingPart,
  conflict,
  limitExceeded,
  ioFailure,
}

final class TvlException implements Exception {
  const TvlException(this.code, this.message);

  final TvlErrorCode code;
  final String message;

  @override
  String toString() => 'TVL ${code.name}: $message';
}

enum TvlKind {
  fragment(1, 'tvlf'),
  manifest(2, 'tvlm'),
  backup(3, 'tvlb');

  const TvlKind(this.wireValue, this.extension);

  final int wireValue;
  final String extension;
}

/// The v1 public header. Its fields become trusted only after authentication.
final class TvlHeader {
  TvlHeader({
    required this.kind,
    required Uint8List objectId,
    required this.fragmentNumber,
    required Uint8List streamHeader,
  }) : objectId = _copyField(objectId, 16),
       streamHeader = _copyField(streamHeader, 24) {
    final validNumber = switch (kind) {
      TvlKind.fragment => fragmentNumber >= 1 && fragmentNumber <= maxFragments,
      _ => fragmentNumber == 0,
    };
    if (!validNumber) {
      throw const TvlException(
        TvlErrorCode.invalidFormat,
        'Invalid fragment number',
      );
    }
  }

  static const int length = 56;
  static const int maxFragments = 999999;
  static const int maxFragmentBytes = 0xffffffff;
  static const int maxMetadataBytes = 64 * 1024 * 1024;
  static const _magic = [0x54, 0x56, 0x4c, 0];

  final TvlKind kind;
  final Uint8List objectId;
  final int fragmentNumber;
  final Uint8List streamHeader;

  factory TvlHeader.decode(Uint8List bytes) {
    if (bytes.length != length) {
      throw const TvlException(
        TvlErrorCode.invalidFormat,
        'Invalid public header size',
      );
    }
    for (var index = 0; index < _magic.length; index++) {
      if (bytes[index] != _magic[index]) {
        throw const TvlException(
          TvlErrorCode.invalidFormat,
          'Invalid TVL magic',
        );
      }
    }
    final data = ByteData.sublistView(bytes);
    if (bytes[4] != 1 ||
        data.getUint16(6, Endian.little) != length ||
        data.getUint16(8, Endian.little) != 0 ||
        bytes[10] != 1 ||
        bytes[11] != 0) {
      throw const TvlException(
        TvlErrorCode.unsupported,
        'Unsupported public header',
      );
    }
    final kind = switch (bytes[5]) {
      1 => TvlKind.fragment,
      2 => TvlKind.manifest,
      3 => TvlKind.backup,
      _ => throw const TvlException(
        TvlErrorCode.unsupported,
        'Unknown object type',
      ),
    };
    return TvlHeader(
      kind: kind,
      objectId: Uint8List.sublistView(bytes, 12, 28),
      fragmentNumber: data.getUint32(28, Endian.little),
      streamHeader: Uint8List.sublistView(bytes, 32, length),
    );
  }

  Uint8List encode() {
    final bytes = Uint8List(length)
      ..setRange(0, 4, _magic)
      ..[4] = 1
      ..[5] = kind.wireValue
      ..[10] = 1
      ..setRange(12, 28, objectId)
      ..setRange(32, length, streamHeader);
    ByteData.sublistView(bytes)
      ..setUint16(6, length, Endian.little)
      ..setUint32(28, fragmentNumber, Endian.little);
    return bytes;
  }

  Uint8List additionalData({
    required int index,
    required int ciphertextLength,
  }) {
    if (index < 0) {
      throw const TvlException(
        TvlErrorCode.invalidFormat,
        'Invalid record index',
      );
    }
    TvlRecords._validateCiphertextLength(ciphertextLength);
    final data = Uint8List(length + 12)..setRange(0, length, encode());
    ByteData.sublistView(data)
      ..setUint64(length, index, Endian.little)
      ..setUint32(length + 8, ciphertextLength, Endian.little);
    return data;
  }

  String get fileName {
    final id = objectId
        .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
        .join();
    if (kind == TvlKind.fragment) {
      return '${id}_${fragmentNumber.toString().padLeft(6, '0')}.${kind.extension}';
    }
    return '$id.${kind.extension}';
  }

  static Uint8List _copyField(Uint8List source, int length) {
    if (source.length != length) {
      throw const TvlException(
        TvlErrorCode.invalidFormat,
        'Invalid header field size',
      );
    }
    return Uint8List.fromList(source).asUnmodifiableView();
  }
}

enum TvlRecordCodec { raw, zstd }

final class TvlRecordPayload {
  const TvlRecordPayload._(this.codec, this.originalLength, this.body);

  final TvlRecordCodec codec;
  final int originalLength;
  final Uint8List body;
}

abstract final class TvlRecords {
  static const int maxPlaintextBytes = 1024 * 1024;
  static const int minCiphertextBytes = 22;
  static const int maxCiphertextBytes = maxPlaintextBytes + minCiphertextBytes;
  static const int messageTag = 0;
  static const int finalTag = 3;

  /// Validate the four-byte length prefix before allocating the ciphertext.
  static int decodeCiphertextLength(Uint8List prefix) {
    if (prefix.length != 4) {
      throw const TvlException(
        TvlErrorCode.invalidFormat,
        'Truncated record length',
      );
    }
    final length = ByteData.sublistView(prefix).getUint32(0, Endian.little);
    _validateCiphertextLength(length);
    return length;
  }

  static void _validateCiphertextLength(int length) {
    if (length < minCiphertextBytes || length > maxCiphertextBytes) {
      throw const TvlException(
        TvlErrorCode.invalidFormat,
        'Invalid ciphertext length',
      );
    }
  }

  /// Parse only after successful Secretstream authentication.
  ///
  /// For zstd, the caller still needs to validate the frame before decoding.
  static TvlRecordPayload decodePayload(
    Uint8List plaintext, {
    required TvlKind kind,
    required int remainingBudget,
  }) {
    const prefixLength = 5;
    if (plaintext.length < prefixLength ||
        plaintext.length > maxPlaintextBytes + prefixLength) {
      throw const TvlException(
        TvlErrorCode.invalidFormat,
        'Invalid record size',
      );
    }
    final codec = switch (plaintext[0]) {
      0 => TvlRecordCodec.raw,
      1 when kind == TvlKind.fragment => TvlRecordCodec.zstd,
      _ => throw const TvlException(
        TvlErrorCode.unsupported,
        'Unsupported record codec',
      ),
    };
    final originalLength = ByteData.sublistView(
      plaintext,
    ).getUint32(1, Endian.little);
    if (originalLength > maxPlaintextBytes) {
      throw const TvlException(
        TvlErrorCode.invalidFormat,
        'Invalid original record length',
      );
    }
    if (originalLength > remainingBudget) {
      throw const TvlException(
        TvlErrorCode.limitExceeded,
        'Plaintext budget exceeded',
      );
    }
    final body = Uint8List.sublistView(plaintext, prefixLength);
    if ((codec == TvlRecordCodec.raw && body.length != originalLength) ||
        (codec == TvlRecordCodec.zstd &&
            (body.isEmpty || originalLength == 0))) {
      throw const TvlException(
        TvlErrorCode.invalidFormat,
        'Invalid record body size',
      );
    }
    return TvlRecordPayload._(codec, originalLength, body.asUnmodifiableView());
  }

  /// Validate an authenticated tag and the special empty-file record.
  ///
  /// The stream reader must enforce EOF after FINAL and require a FINAL tag.
  /// Manifest validation must ensure an empty record represents the entire file.
  static void validateTag(
    int tag, {
    required TvlRecordPayload payload,
    required TvlHeader header,
    required int index,
  }) {
    if (tag != messageTag && tag != finalTag) {
      throw const TvlException(
        TvlErrorCode.unsupported,
        'Unsupported Secretstream tag',
      );
    }
    if (payload.originalLength == 0 &&
        (header.kind != TvlKind.fragment ||
            header.fragmentNumber != 1 ||
            index != 0 ||
            tag != finalTag)) {
      throw const TvlException(
        TvlErrorCode.invalidFormat,
        'Empty record outside an empty file',
      );
    }
  }
}
