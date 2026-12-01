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
      expect(
        (await second.folderPath(
          matches.single.id,
        )).map((folder) => folder.name),
        ['Berichte', 'Quartalsbericht'],
      );
      expect(await second.folderPath(null), isEmpty);
      await second.renameFolder(matches.single.id, 'Finanzen');
      expect((await second.search('fin')).single.name, 'Finanzen');
    } finally {
      await second.close();
    }
  }, skip: !Platform.isLinux);

  test('local worker persists scoped topic placements', () async {
    final root = await Directory.systemTemp.createTemp('tevelum-topics-');
    addTearDown(() => root.delete(recursive: true));
    const password = 'synthetic passphrase';
    final vault = LocalVault(directory: () async => root);
    final setup = await vault.prepare(password);
    await vault.create(setup.wrapper);

    final first = await LocalCatalog.unlock(vault, password);
    final String folder;
    try {
      await first.createFolder('Reports');
      folder = (await first.children(CatalogItemKind.folder)).single.id;
      await first.moveTopics(
        accountId: 7,
        chat: '-42',
        topicIds: ['22'],
        parent: folder,
      );
    } finally {
      await first.close();
    }

    final second = await LocalCatalog.unlock(vault, password);
    try {
      expect(
        await second.topicPlacements(
          accountId: 7,
          chat: '-42',
          topicIds: ['22', '23'],
        ),
        {'22': (parent: folder, order: 0)},
      );
      expect(
        await second.topicsInFolder(accountId: 7, chat: '-42', parent: folder),
        [(id: '22', order: 0)],
      );
    } finally {
      await second.close();
    }
  }, skip: !Platform.isLinux);
}
