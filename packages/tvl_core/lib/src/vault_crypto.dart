import 'dart:convert';
import 'dart:typed_data';

import 'package:sodium/sodium_sumo.dart';

import 'format.dart';

/// TVL v1 key material and portable wrappers. Invoke password operations on
/// a worker isolate. The caller owns and must dispose returned key handles.
final class TvlVaultCrypto {
  TvlVaultCrypto(this._sodium);

  static const _keyLength = 32;
  static const _wrapperHeaderLength = 44;
  static const _wrapperLength = 92;
  static const _recoveryPrefix = 'TVR1-';
  static final _wrapperMagic = ascii.encode('TVK1');
  static final _checksumDomain = ascii.encode('TVR1');
  static final _recoveryShape = RegExp(r'^TVR1-[A-Za-z0-9_-]{48}$');

  final SodiumSumo _sodium;

  SecureKey createMasterKey() => _sodium.secureRandom(_keyLength);

  Uint8List wrap(SecureKey masterKey, String password) {
    _validateMasterKey(masterKey);
    final salt = _sodium.randombytes.buf(16);
    final nonce = _sodium.randombytes.buf(24);
    final header = Uint8List(_wrapperHeaderLength)
      ..setRange(0, 4, _wrapperMagic)
      ..setRange(4, 20, salt)
      ..setRange(20, _wrapperHeaderLength, nonce);
    final wrappingKey = _derive(password, salt);
    try {
      final ciphertext = masterKey.runUnlockedSync(
        (master) => _sodium.crypto.aeadXChaCha20Poly1305IETF.encrypt(
          message: master,
          nonce: nonce,
          key: wrappingKey,
          additionalData: header,
        ),
      );
      return Uint8List(_wrapperLength)
        ..setRange(0, _wrapperHeaderLength, header)
        ..setRange(_wrapperHeaderLength, _wrapperLength, ciphertext);
    } finally {
      wrappingKey.dispose();
    }
  }

  SecureKey unwrap(Uint8List wrapper, String password) {
    if (wrapper.length != _wrapperLength || !_matches(wrapper, _wrapperMagic)) {
      throw const TvlException(
        TvlErrorCode.invalidFormat,
        'Invalid password wrapper',
      );
    }
    final wrappingKey = _derive(
      password,
      Uint8List.sublistView(wrapper, 4, 20),
    );
    try {
      final master = _sodium.crypto.aeadXChaCha20Poly1305IETF.decrypt(
        cipherText: Uint8List.sublistView(wrapper, _wrapperHeaderLength),
        nonce: Uint8List.sublistView(wrapper, 20, _wrapperHeaderLength),
        key: wrappingKey,
        additionalData: Uint8List.sublistView(wrapper, 0, _wrapperHeaderLength),
      );
      try {
        return _sodium.secureCopy(master);
      } finally {
        master.fillRange(0, master.length, 0);
      }
    } on SodiumException {
      throw const TvlException(
        TvlErrorCode.authenticationFailed,
        'Could not unlock password wrapper',
      );
    } finally {
      wrappingKey.dispose();
    }
  }

  String recoveryCode(SecureKey masterKey) {
    _validateMasterKey(masterKey);
    final payload = Uint8List(_keyLength + 4);
    try {
      masterKey.runUnlockedSync((master) {
        payload
          ..setRange(0, _keyLength, master)
          ..setRange(_keyLength, payload.length, _checksum(master));
      });
      return '$_recoveryPrefix${base64Url.encode(payload)}';
    } finally {
      payload.fillRange(0, payload.length, 0);
    }
  }

  SecureKey recover(String code) {
    if (code.length != 53 || !_recoveryShape.hasMatch(code)) {
      throw const TvlException(
        TvlErrorCode.invalidFormat,
        'Invalid recovery code',
      );
    }
    final payload = base64Url.decode(code.substring(_recoveryPrefix.length));
    try {
      final master = Uint8List.sublistView(payload, 0, _keyLength);
      if (!_matches(
        Uint8List.sublistView(payload, _keyLength),
        _checksum(master),
      )) {
        throw const TvlException(
          TvlErrorCode.authenticationFailed,
          'Invalid recovery checksum',
        );
      }
      return _sodium.secureCopy(master);
    } finally {
      payload.fillRange(0, payload.length, 0);
    }
  }

  SecureKey _derive(String password, Uint8List salt) {
    final encoded = utf8.encode(password);
    try {
      return _sodium.crypto.pwhash(
        outLen: _keyLength,
        password: Int8List.sublistView(encoded),
        salt: salt,
        opsLimit: 3,
        memLimit: 67108864,
        alg: CryptoPwhashAlgorithm.argon2id13,
      );
    } finally {
      encoded.fillRange(0, encoded.length, 0);
    }
  }

  Uint8List _checksum(Uint8List master) {
    final input = Uint8List(_checksumDomain.length + _keyLength)
      ..setRange(0, _checksumDomain.length, _checksumDomain)
      ..setRange(
        _checksumDomain.length,
        _checksumDomain.length + _keyLength,
        master,
      );
    try {
      return Uint8List.sublistView(
        _sodium.crypto.genericHash(message: input, outLen: 32),
        0,
        4,
      );
    } finally {
      input.fillRange(0, input.length, 0);
    }
  }

  void _validateMasterKey(SecureKey masterKey) {
    if (masterKey.length != _keyLength) {
      throw ArgumentError('A TVL master key must contain 32 bytes');
    }
  }

  static bool _matches(Uint8List actual, List<int> expected) {
    var difference = 0;
    for (var i = 0; i < expected.length; i++) {
      difference |= actual[i] ^ expected[i];
    }
    return difference == 0;
  }
}
