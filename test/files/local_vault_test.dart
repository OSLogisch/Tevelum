@TestOn('linux')
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tevelum/services/local_vault.dart';
import 'package:tvl_core/tvl_core.dart';

void main() {
  test(
    'rotates the wrapper atomically and preserves the recovery key',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'tevelum-vault-rotation-',
      );
      addTearDown(() => root.delete(recursive: true));
      final local = LocalVault(directory: () async => root);
      final setup = await local.prepare('fixture old password');
      await local.create(setup.wrapper);
      final previous = await local.readWrapper();
      await expectLater(
        local.changePassword('wrong old password', 'fixture new password'),
        throwsA(isA<TvlException>()),
      );
      expect(await local.readWrapper(), previous);
      await local.changePassword(
        'fixture old password',
        'fixture new password',
      );

      final wrapper = await local.readWrapper();
      expect(wrapper, isNot(previous));
      final vault = TvlVaultCrypto(await LocalVault.openSodium());
      expect(
        () => vault.unwrap(wrapper, 'fixture old password'),
        throwsA(isA<TvlException>()),
      );
      final master = vault.unwrap(wrapper, 'fixture new password');
      try {
        expect(vault.recoveryCode(master), setup.recoveryCode);
      } finally {
        master.dispose();
      }
      expect(await root.list().length, 2);
    },
  );
}
