import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:sodium/sodium_sumo.dart';
import 'package:test/test.dart';
import 'package:tvl_core/tvl_core.dart';

void main() {
  late SodiumSumo sodium;
  late TvlVaultCrypto vault;

  setUpAll(() async {
    final library =
        Platform.environment['TEVELUM_TEST_SODIUM'] ?? 'libsodium.so.23';
    sodium = await SodiumSumoInit.init(() => DynamicLibrary.open(library));
    vault = TvlVaultCrypto(sodium);
  });

  test('portable TVR1 code matches the reference format', () {
    final master = sodium.secureCopy(
      Uint8List.fromList(List.generate(32, (index) => index)),
    );
    addTearDown(master.dispose);
    final code = vault.recoveryCode(master);
    expect(code, 'TVR1-AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh9EvOCA');
    final recovered = vault.recover(code);
    addTearDown(recovered.dispose);
    expect(recovered.extractBytes(), master.extractBytes());
  });

  test('rejects malformed and modified recovery codes', () {
    final master = vault.createMasterKey();
    addTearDown(master.dispose);
    final code = vault.recoveryCode(master);
    expect(() => vault.recover('$code='), throwsA(isA<TvlException>()));
    final replacement = code.endsWith('A') ? 'B' : 'A';
    final corrupted = code.substring(0, code.length - 1) + replacement;
    expect(
      () => vault.recover(corrupted),
      throwsA(
        isA<TvlException>().having(
          (error) => error.code,
          'code',
          TvlErrorCode.authenticationFailed,
        ),
      ),
    );
  });

  test('authenticated password wrapper uses exact password bytes', () {
    final master = vault.createMasterKey();
    addTearDown(master.dispose);
    final first = vault.wrap(master, 'sicher e\u0301');
    final second = vault.wrap(master, 'sicher e\u0301');
    expect(first, hasLength(92));
    expect(first.sublist(0, 4), [0x54, 0x56, 0x4b, 0x31]);
    expect(first, isNot(second));
    final unlocked = vault.unwrap(first, 'sicher e\u0301');
    addTearDown(unlocked.dispose);
    expect(unlocked.extractBytes(), master.extractBytes());
    expect(
      () => vault.unwrap(first, 'sicher é'),
      throwsA(
        isA<TvlException>().having(
          (error) => error.code,
          'code',
          TvlErrorCode.authenticationFailed,
        ),
      ),
    );
    first[20] ^= 1;
    expect(
      () => vault.unwrap(first, 'sicher e\u0301'),
      throwsA(isA<TvlException>()),
    );
  });
}
