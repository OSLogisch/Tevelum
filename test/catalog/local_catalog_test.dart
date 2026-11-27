import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tevelum/adapters/sqlite/catalog_repository.dart';
import 'package:tevelum/services/local_catalog.dart';
import 'package:tevelum/services/local_vault.dart';
import 'package:tvl_core/tvl_core.dart';

void main() {
  test('vault and catalog survive a worker restart', () async {
    final root = await Directory.systemTemp.createTemp('tevelum-workspace-');
    addTearDown(() => root.delete(recursive: true));
    final vault = LocalVault(directory: () async => root);
    expect(await vault.exists(), isFalse);
    final setup = await vault.prepare('synthetic passphrase');
    await vault.create(setup.wrapper);
    expect(await vault.exists(), isTrue);
    await expectLater(
      LocalCatalog.unlock(vault, 'incorrect'),
      throwsA(
        isA<TvlException>().having(
          (error) => error.code,
          'code',
          TvlErrorCode.authenticationFailed,
        ),
      ),
    );

    final first = await LocalCatalog.unlock(vault, 'synthetic passphrase');
    try {
      await first.createFolder('Berichte');
      final folders = await first.children(CatalogItemKind.folder);
      await first.createFolder('Quartalsbericht', parent: folders.single.id);
    } finally {
      await first.close();
    }

    final second = await LocalCatalog.unlock(vault, 'synthetic passphrase');
    try {
      final matches = await second.search('quart');
      expect(matches.single.name, 'Quartalsbericht');
      await second.renameFolder(matches.single.id, 'Finanzen');
      expect((await second.search('fin')).single.name, 'Finanzen');
    } finally {
      await second.close();
    }
  }, skip: !Platform.isLinux);
}
