import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tevelum/features/files/local_catalog_view.dart';
import 'package:tevelum/services/local_catalog.dart';
import 'package:tevelum/services/local_vault.dart';
import 'package:tvl_core/tvl_core.dart';

void main() {
  testWidgets(
    'opens details for local files without archive documents',
    (tester) async {
      const password = 'synthetic passphrase';
      final uploaded = DateTime.utc(2025, 3, 9, 12);
      final modified = DateTime.utc(2024, 12, 2, 14);
      final vault = (await tester.runAsync(() async {
        final root = await Directory.systemTemp.createTemp('tevelum-details-');
        addTearDown(() => root.delete(recursive: true));
        final vault = LocalVault(directory: () async => root);
        final setup = await vault.prepare(password);
        await vault.create(setup.wrapper);
        final sodium = await LocalVault.openSodium();
        final master = TvlVaultCrypto(sodium).unwrap(setup.wrapper, password);
        final catalog = await LocalCatalog.unlock(vault, password);
        try {
          final archive = TvlArchive(
            sodium,
            TvlCodec(sodium, LocalVault.sodiumLibrary()),
          );
          const documents = {
            'Bericht.txt': 'text/plain',
            'Unbekannt.bin': null,
          };
          for (final entry in documents.entries) {
            final manifest = await archive.encrypt(
              masterKey: master,
              name: entry.key,
              mime: entry.value,
              size: 0,
              uploaded: uploaded,
              modified: entry.value == null ? null : modified,
              read: (_) async => Uint8List(0),
              write: (_, bytes) => bytes.drain<void>(),
            );
            await catalog.putFile(manifest);
          }
          await catalog.createFolder('Projekte');
        } finally {
          master.dispose();
          await catalog.close();
        }
        return vault;
      }))!;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ListView(children: [LocalCatalogView(vault: vault)]),
          ),
        ),
      );
      await tester.tap(find.text('Lokaler Tresor'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), password);

      await tester.runAsync(() async {
        await tester.tap(find.text('Entsperren'));
        final timeout = Stopwatch()..start();
        while (find.text('Unbekannt.bin').evaluate().isEmpty &&
            timeout.elapsed < const Duration(seconds: 10)) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
          await tester.pump();
        }
      });
      await tester.pumpAndSettle();

      final detailsAction = find.byTooltip('Dateidetails');
      final dialog = find.byType(AlertDialog);
      final localizations = MaterialLocalizations.of(
        tester.element(find.byType(LocalCatalogView)),
      );
      Finder inDialog(String text) =>
          find.descendant(of: dialog, matching: find.text(text));
      Finder actionFor(String name) => find.descendant(
        of: find.ancestor(of: find.text(name), matching: find.byType(ListTile)),
        matching: detailsAction,
      );

      expect(actionFor('Projekte'), findsNothing);
      expect(actionFor('Bericht.txt'), findsOneWidget);
      await tester.tap(actionFor('Bericht.txt'));
      await tester.pumpAndSettle();
      expect(inDialog('Bericht.txt'), findsOneWidget);
      expect(inDialog('text/plain'), findsOneWidget);
      expect(inDialog('Dateigröße'), findsOneWidget);
      expect(inDialog('0 Bytes'), findsOneWidget);
      expect(inDialog('Hochgeladen'), findsOneWidget);
      expect(
        inDialog(localizations.formatMediumDate(uploaded.toLocal())),
        findsOneWidget,
      );
      expect(inDialog('Geändert'), findsOneWidget);
      expect(
        inDialog(localizations.formatMediumDate(modified.toLocal())),
        findsOneWidget,
      );

      await tester.tap(inDialog('Schließen'));
      await tester.pumpAndSettle();
      expect(dialog, findsNothing);
      await tester.tap(actionFor('Unbekannt.bin'));
      await tester.pumpAndSettle();
      expect(inDialog('Unbekannt.bin'), findsOneWidget);
      expect(inDialog('MIME-Typ'), findsNothing);
      expect(inDialog('Geändert'), findsNothing);

      await tester.runAsync(() async {
        await tester.pumpWidget(const SizedBox.shrink());
      });
    },
    skip: !Platform.isLinux,
  );
}
