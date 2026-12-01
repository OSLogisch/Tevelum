@TestOn('linux')
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tevelum/adapters/platform/device_secret_store.dart';
import 'package:tevelum/adapters/sqlite/catalog_repository.dart';
import 'package:tevelum/features/files/virtual_topics.dart';
import 'package:tevelum/services/local_catalog.dart';
import 'package:tevelum/services/local_vault.dart';
import 'package:tevelum/services/telegram_workspace.dart';

void main() {
  testWidgets('moves selected topic links between folders while offline', (
    tester,
  ) async {
    const password = 'synthetic virtual folder passphrase';
    final setup = (await tester.runAsync(() async {
      final root = await Directory.systemTemp.createTemp(
        'tevelum-topic-links-',
      );
      final vault = LocalVault(directory: () async => root);
      await vault.create((await vault.prepare(password)).wrapper);
      final catalog = await LocalCatalog.unlock(vault, password);
      addTearDown(() async {
        await catalog.close();
        await root.delete(recursive: true);
      });
      await catalog.createFolder('Quelle');
      await catalog.createFolder('Archiv');
      final folders = await catalog.children(CatalogItemKind.folder);
      final source = folders.singleWhere((folder) => folder.name == 'Quelle');
      final destination = folders.singleWhere(
        (folder) => folder.name == 'Archiv',
      );
      await catalog.moveTopics(
        accountId: 42,
        chat: '-12',
        topicIds: ['7', '8'],
        parent: source.id,
      );
      return (
        vault: vault,
        catalog: catalog,
        source: source.id,
        destination: destination.id,
      );
    }))!;
    var clientStarts = 0;
    final workspace = TelegramWorkspace(
      liveApproved: true,
      secrets: _StoredGroup(),
      createClient: () {
        clientStarts++;
        throw StateError('Unexpected TDLib initialization');
      },
    );
    addTearDown(workspace.auth.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ListView(
            children: [
              VirtualTopics(
                catalog: setup.catalog,
                vault: setup.vault,
                workspace: workspace,
                parent: setup.source,
              ),
            ],
          ),
        ),
      ),
    );

    expect(find.text('Telegram-Themen'), findsOneWidget);
    expect(
      find.text(
        'Wähle in den Einstellungen eine Telegram-Speichergruppe.',
        skipOffstage: false,
      ),
      findsNothing,
    );
    expect(tester.getSize(find.byType(VirtualTopics)).height, lessThan(80));

    Future<void> until(bool Function() ready) async {
      final wait = Stopwatch()..start();
      while (!ready() && wait.elapsed < const Duration(seconds: 5)) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        await tester.pump(const Duration(milliseconds: 40));
      }
      expect(ready(), isTrue);
    }

    await tester.runAsync(() async {
      await tester.tap(find.text('Telegram-Themen'));
      await until(() => find.text('Thema #7').evaluate().isNotEmpty);
      await tester.pump(const Duration(milliseconds: 250));
      await tester.tap(find.text('Themen auswählen'));
      await tester.pump();
      await tester.tap(find.text('Thema #7'));
      await tester.tap(find.text('Thema #8'));
      await tester.pump();
      await tester.tap(find.text('Verschieben (2)'));
      await until(() => find.text('Archiv').evaluate().isNotEmpty);
      await tester.pump(const Duration(milliseconds: 250));
      await tester.tap(find.text('Archiv'));
      final confirm = find.widgetWithText(FilledButton, 'Hierher verschieben');
      await until(
        () =>
            confirm.evaluate().isNotEmpty &&
            tester.widget<FilledButton>(confirm).onPressed != null,
      );
      await tester.tap(confirm);
      await until(
        () =>
            find.text('Keine Themen in dieser Ansicht.').evaluate().isNotEmpty,
      );
      final rows = await setup.catalog.topicsInFolder(
        accountId: 42,
        chat: '-12',
        parent: setup.destination,
      );
      expect(rows.map((row) => row.id), ['7', '8']);
    });
    expect(clientStarts, 0);
  });
}

final class _StoredGroup implements DeviceSecretStore {
  @override
  Future<Uint8List?> read(DeviceSecretId id) async {
    if (id !=
        const DeviceSecretId(
          DeviceSecretNamespace.telegramProfile,
          'ffffffffffffffffffffffffffffffff',
        ))
      return null;
    return (ByteData(16)
          ..setInt64(0, 42, Endian.little)
          ..setInt64(8, -12, Endian.little))
        .buffer
        .asUint8List();
  }

  @override
  Future<void> delete(DeviceSecretId id) async =>
      throw UnsupportedError('Fixture is read-only');

  @override
  Future<void> write(
    DeviceSecretId id,
    Uint8List value, {
    required DeviceSecretAccess access,
  }) async => throw UnsupportedError('Fixture is read-only');
}
