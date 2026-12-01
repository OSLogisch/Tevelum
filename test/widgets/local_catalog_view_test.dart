import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/gestures.dart'
    show PointerDeviceKind, kSecondaryMouseButton;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_test/flutter_test.dart';
import 'package:tevelum/adapters/platform/device_secret_store.dart';
import 'package:tevelum/features/files/local_catalog_view.dart';
import 'package:tevelum/services/local_catalog.dart';
import 'package:tevelum/services/local_vault.dart';
import 'package:tevelum/services/telegram_workspace.dart';
import 'package:tvl_core/tvl_core.dart';

void main() {
  testWidgets('Ctrl+F focuses the unlocked catalog search', (tester) async {
    const password = 'synthetic passphrase';
    final vault = (await tester.runAsync(() async {
      final root = await Directory.systemTemp.createTemp('tevelum-search-');
      addTearDown(() => root.delete(recursive: true));
      final vault = LocalVault(directory: () async => root);
      final setup = await vault.prepare(password);
      await vault.create(setup.wrapper);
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

    final search = find.widgetWithText(TextField, 'Dateien und Ordner suchen');
    await tester.runAsync(() async {
      await tester.tap(find.text('Entsperren'));
      final timeout = Stopwatch()..start();
      while (find.text('Keine Einträge').evaluate().isEmpty &&
          timeout.elapsed < const Duration(seconds: 10)) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        await tester.pump();
      }
    });
    await tester.pumpAndSettle();

    final searchInput = find.descendant(
      of: search,
      matching: find.byType(EditableText),
    );
    final focus = tester.widget<EditableText>(searchInput).focusNode;
    expect(focus.hasFocus, isFalse);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
    expect(focus.hasPrimaryFocus, isTrue);

    await tester.runAsync(() async {
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }, skip: !Platform.isLinux);

  testWidgets('focused folder accepts F2 and confirms Delete', (tester) async {
    await _openFolderCatalog(tester);
    final search = find.widgetWithText(TextField, 'Dateien und Ordner suchen');
    await tester.tap(search);
    await tester.sendKeyEvent(LogicalKeyboardKey.f2);
    await tester.sendKeyEvent(LogicalKeyboardKey.delete);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);

    Future<void> focusFirstFolder() async {
      await tester.tap(search);
      for (var index = 0; index < 3; index++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pump();
      }
    }

    await focusFirstFolder();
    await tester.sendKeyEvent(LogicalKeyboardKey.f2);
    await tester.pumpAndSettle();
    expect(find.text('Ordner umbenennen'), findsOneWidget);
    final name = find.widgetWithText(TextField, 'Ordnername');
    expect(tester.widget<TextField>(name).controller?.text, 'Projekte');
    await tester.enterText(name, 'Archiv');
    await tester.runAsync(() => tester.tap(find.text('Speichern')));
    final renamedRow = find.widgetWithText(ListTile, 'Archiv');
    await _waitForCatalog(tester, renamedRow);
    await tester.pumpAndSettle();
    expect(find.text('Projekte'), findsNothing);

    await focusFirstFolder();
    await tester.sendKeyEvent(LogicalKeyboardKey.delete);
    await tester.pumpAndSettle();
    expect(find.text('Soll „Archiv“ gelöscht werden?'), findsOneWidget);
    await tester.tap(find.text('Abbrechen'));
    await tester.pumpAndSettle();
    expect(find.text('Archiv'), findsOneWidget);

    await tester.sendKeyEvent(LogicalKeyboardKey.delete);
    await tester.pumpAndSettle();
    expect(find.text('Soll „Archiv“ gelöscht werden?'), findsOneWidget);
    await tester.runAsync(() => tester.tap(find.text('Löschen')));
    await _waitForCatalog(tester, renamedRow, present: false);
    await tester.pumpAndSettle();

    await tester.runAsync(() async {
      await focusFirstFolder();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    });
    await _waitForCatalog(tester, find.text('Keine Einträge'));
    expect(find.byTooltip('Eine Ebene nach oben'), findsOneWidget);
    await _disposeCatalog(tester);
  }, skip: !Platform.isLinux);

  testWidgets('secondary click opens actions for that folder', (tester) async {
    await _openFolderCatalog(tester);
    await tester.tap(
      find.text('Privat'),
      buttons: kSecondaryMouseButton,
      kind: PointerDeviceKind.mouse,
    );
    await tester.pumpAndSettle();
    expect(find.text('Umbenennen'), findsOneWidget);
    expect(find.text('Verschieben'), findsOneWidget);
    expect(find.text('Löschen'), findsOneWidget);
    await tester.tap(find.text('Umbenennen'));
    await tester.pumpAndSettle();
    final name = find.widgetWithText(TextField, 'Ordnername');
    expect(tester.widget<TextField>(name).controller?.text, 'Privat');
    await tester.tap(find.text('Abbrechen'));
    await tester.pumpAndSettle();
    expect(find.text('Projekte'), findsOneWidget);
    expect(find.text('Privat'), findsOneWidget);
    await _disposeCatalog(tester);
  }, skip: !Platform.isLinux);

  testWidgets('marks a folder as favorite and changes its icon', (
    tester,
  ) async {
    await _openFolderCatalog(tester);
    final row = find.widgetWithText(ListTile, 'Projekte');
    final menu = find.descendant(
      of: row,
      matching: find.byTooltip('Ordneraktionen'),
    );
    final star = find.descendant(of: row, matching: find.byIcon(Icons.star));
    final archive = find.descendant(
      of: row,
      matching: find.byIcon(Icons.archive_outlined),
    );

    await tester.tap(menu);
    await tester.pumpAndSettle();
    await tester.runAsync(() => tester.tap(find.text('Als Favorit markieren')));
    await _waitForCatalog(tester, star);
    await tester.pumpAndSettle();

    await tester.tap(menu);
    await tester.pumpAndSettle();
    expect(find.text('Favorit entfernen'), findsOneWidget);
    await tester.tap(find.text('Ordnersymbol ändern'));
    await tester.pumpAndSettle();
    await tester.runAsync(() => tester.tap(find.text('Archiv')));
    await _waitForCatalog(tester, archive);
    await tester.pumpAndSettle();
    expect(star, findsOneWidget);
    await _disposeCatalog(tester);
  }, skip: !Platform.isLinux);

  testWidgets(
    'sorts folders across pages and keeps the order in search',
    (tester) async {
      const password = 'synthetic passphrase';
      final vault = (await tester.runAsync(() async {
        final root = await Directory.systemTemp.createTemp('tevelum-sort-');
        addTearDown(() => root.delete(recursive: true));
        final vault = LocalVault(directory: () async => root);
        final setup = await vault.prepare(password);
        await vault.create(setup.wrapper);
        final catalog = await LocalCatalog.unlock(vault, password);
        try {
          for (var index = 0; index < 50; index++) {
            await catalog.createFolder(
              'Projekt Z${index.toString().padLeft(2, '0')}',
            );
          }
          await catalog.createFolder('projekt Alpha');
          await catalog.createFolder('Ablage');
          for (final query in ['Alpha', 'Ablage']) {
            final folder = (await catalog.search(query)).single;
            await catalog.moveFolder(folder.id, order: 1);
          }
        } finally {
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

      Future<void> waitFor(Finder finder) => tester.runAsync(() async {
        final timeout = Stopwatch()..start();
        while (finder.evaluate().isEmpty &&
            timeout.elapsed < const Duration(seconds: 10)) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
          await tester.pump();
        }
        expect(finder, findsOneWidget);
      });

      await tester.runAsync(() async => tester.tap(find.text('Entsperren')));
      await waitFor(find.text('Projekt Z00'));
      await tester.pumpAndSettle();
      expect(find.text('projekt Alpha'), findsNothing);

      final search = find.widgetWithText(
        TextField,
        'Dateien und Ordner suchen',
      );
      await tester.tap(search);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      final ascending = find.text('Name A–Z');
      expect(ascending, findsOneWidget);
      final ascendingItem = find.ancestor(
        of: ascending,
        matching: find.byWidgetPredicate(
          (widget) => widget is CheckedPopupMenuItem<Object>,
        ),
      );
      await tester.runAsync(() async => tester.tap(ascendingItem));
      await waitFor(find.text('projekt Alpha'));
      await tester.pumpAndSettle();
      expect(
        tester.getTopLeft(find.text('Ablage')).dy,
        lessThan(tester.getTopLeft(find.text('projekt Alpha')).dy),
      );
      expect(
        tester.getTopLeft(find.text('projekt Alpha')).dy,
        lessThan(tester.getTopLeft(find.text('Projekt Z00')).dy),
      );
      expect(find.text('Projekt Z49'), findsNothing);

      await tester.runAsync(() async {
        await tester.enterText(search, 'projekt');
        await tester.pump();
        final more = find.widgetWithText(TextButton, 'Weitere Einträge');
        expect(tester.widget<TextButton>(more).onPressed, isNull);
        await tester.pump(const Duration(milliseconds: 181));
      });
      final timeout = Stopwatch()..start();
      await tester.runAsync(() async {
        while (find.text('Ablage').evaluate().isNotEmpty &&
            timeout.elapsed < const Duration(seconds: 10)) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
          await tester.pump();
        }
      });
      await tester.pumpAndSettle();
      expect(find.text('Ablage'), findsNothing);
      expect(
        tester.getTopLeft(find.text('projekt Alpha')).dy,
        lessThan(tester.getTopLeft(find.text('Projekt Z00')).dy),
      );

      await tester.runAsync(() async {
        await tester.pumpWidget(const SizedBox.shrink());
      });
    },
    skip: !Platform.isLinux,
  );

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

      final workspace = TelegramWorkspace(
        liveApproved: true,
        secrets: _StoredGroup(),
      );
      addTearDown(workspace.auth.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ListView(
              children: [LocalCatalogView(vault: vault, telegram: workspace)],
            ),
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
      await tester.tap(
        find.text('Bericht.txt'),
        buttons: kSecondaryMouseButton,
        kind: PointerDeviceKind.mouse,
      );
      await tester.pumpAndSettle();
      expect(find.text('Umbenennen'), findsNothing);
      await tester.tap(
        find.widgetWithText(TextField, 'Dateien und Ordner suchen'),
      );
      final reportY = tester.getTopLeft(actionFor('Bericht.txt')).dy;
      final unknownY = tester.getTopLeft(actionFor('Unbekannt.bin')).dy;
      final tabsToReport = reportY < unknownY ? 6 : 7;
      for (var index = 0; index < tabsToReport; index++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pump();
      }
      await tester.sendKeyEvent(LogicalKeyboardKey.f2);
      await tester.sendKeyEvent(LogicalKeyboardKey.delete);
      await tester.pumpAndSettle();
      expect(dialog, findsNothing);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(inDialog('Bericht.txt'), findsOneWidget);
      expect(inDialog('Speicherort'), findsOneWidget);
      expect(inDialog('Lokale Dateien'), findsOneWidget);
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
      await tester.runAsync(() => tester.tap(actionFor('Unbekannt.bin')));
      await tester.pumpAndSettle();
      expect(inDialog('Unbekannt.bin'), findsOneWidget);
      expect(inDialog('MIME-Typ'), findsNothing);
      expect(inDialog('Geändert'), findsNothing);
      await tester.runAsync(() => tester.tap(inDialog('Lokal ausblenden')));
      await tester.pump(const Duration(milliseconds: 250));
      await _waitForCatalog(tester, actionFor('Unbekannt.bin'), present: false);
      await tester.pumpAndSettle();
      final hidden = find.byTooltip('Ausgeblendete Dateien');
      await tester.ensureVisible(hidden);
      await tester.runAsync(() => tester.tap(hidden));
      await _waitForCatalog(tester, inDialog('Unbekannt.bin'));
      await tester.pumpAndSettle();
      await tester.runAsync(() => tester.tap(find.byTooltip('Einblenden')));
      await _waitForCatalog(tester, actionFor('Unbekannt.bin'));
      await tester.pumpAndSettle();

      await tester.tap(find.byTooltip('Dateien auswählen'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(CheckboxListTile, 'Bericht.txt'));
      await tester.tap(find.widgetWithText(CheckboxListTile, 'Unbekannt.bin'));
      await tester.pumpAndSettle();
      expect(find.text('2 ausgewählt'), findsOneWidget);
      await tester.runAsync(
        () => tester.tap(find.byTooltip('Ausgewählte Dateien verschieben')),
      );
      final destination = find.descendant(
        of: dialog,
        matching: find.text('Projekte'),
      );
      await _waitForCatalog(tester, destination);
      await tester.pumpAndSettle();
      await tester.runAsync(() => tester.tap(destination));
      final confirm = find.byWidgetPredicate(
        (widget) =>
            widget is FilledButton &&
            widget.onPressed != null &&
            widget.child is Text &&
            (widget.child! as Text).data == 'Hierher verschieben',
      );
      await _waitForCatalog(tester, confirm);
      await tester.pumpAndSettle();
      await tester.runAsync(() => tester.tap(confirm));
      await _waitForCatalog(tester, find.text('Unbekannt.bin'), present: false);
      await tester.pumpAndSettle();
      await tester.runAsync(() => tester.tap(find.text('Projekte')));
      await _waitForCatalog(tester, find.text('Unbekannt.bin'));
      expect(find.text('Bericht.txt'), findsOneWidget);
      await tester.pumpAndSettle();
      await tester.runAsync(() => tester.tap(actionFor('Unbekannt.bin')));
      await _waitForCatalog(tester, inDialog('In den Papierkorb'));
      await tester.pumpAndSettle();
      await tester.runAsync(() => tester.tap(inDialog('In den Papierkorb')));
      await tester.pump(const Duration(milliseconds: 250));
      await _waitForCatalog(tester, actionFor('Unbekannt.bin'), present: false);
      await tester.pumpAndSettle();
      await tester.runAsync(
        () => tester.tap(find.byTooltip('Eine Ebene nach oben')),
      );
      final trashButton = find.byWidgetPredicate(
        (widget) =>
            widget is IconButton &&
            widget.tooltip == 'Papierkorb' &&
            widget.onPressed != null,
      );
      await _waitForCatalog(tester, trashButton);
      await tester.pumpAndSettle();
      await tester.ensureVisible(trashButton);
      await tester.runAsync(() => tester.tap(trashButton));
      await _waitForCatalog(tester, inDialog('Unbekannt.bin'));
      await tester.pumpAndSettle();
      await tester.runAsync(
        () => tester.tap(find.byTooltip('Wiederherstellen')),
      );
      await tester.pump(const Duration(milliseconds: 250));
      await _waitForCatalog(tester, trashButton);
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Projekte'));
      await tester.runAsync(() => tester.tap(find.text('Projekte')));
      await _waitForCatalog(tester, actionFor('Unbekannt.bin'));

      await tester.runAsync(() async {
        await tester.pumpWidget(const SizedBox.shrink());
      });
    },
    skip: !Platform.isLinux,
  );
}

Future<void> _openFolderCatalog(WidgetTester tester) async {
  const password = 'synthetic passphrase';
  final vault = (await tester.runAsync(() async {
    final root = await Directory.systemTemp.createTemp('tevelum-folder-row-');
    addTearDown(() => root.delete(recursive: true));
    final vault = LocalVault(directory: () async => root);
    final setup = await vault.prepare(password);
    await vault.create(setup.wrapper);
    final catalog = await LocalCatalog.unlock(vault, password);
    try {
      await catalog.createFolder('Projekte');
      await catalog.createFolder('Privat');
      final privat = (await catalog.search('Privat')).single;
      await catalog.moveFolder(privat.id, order: 1);
    } finally {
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
  await tester.runAsync(() => tester.tap(find.text('Entsperren')));
  await _waitForCatalog(tester, find.text('Projekte'));
  await tester.pumpAndSettle();
}

Future<void> _waitForCatalog(
  WidgetTester tester,
  Finder finder, {
  bool present = true,
}) => tester.runAsync(() async {
  final timeout = Stopwatch()..start();
  while (finder.evaluate().isNotEmpty != present &&
      timeout.elapsed < const Duration(seconds: 10)) {
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await tester.pump();
  }
  expect(finder, present ? findsOneWidget : findsNothing);
});

Future<void> _disposeCatalog(WidgetTester tester) =>
    tester.runAsync(() => tester.pumpWidget(const SizedBox.shrink()));

final class _StoredGroup implements DeviceSecretStore {
  @override
  Future<Uint8List?> read(DeviceSecretId id) async {
    if (id.scope != 'ffffffffffffffffffffffffffffffff') return null;
    return (ByteData(16)
          ..setInt64(0, 42, Endian.little)
          ..setInt64(8, -12, Endian.little))
        .buffer
        .asUint8List();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
