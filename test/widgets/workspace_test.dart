import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tevelum/app/tevelum_app.dart';
import 'package:tevelum/services/local_vault.dart';

void main() {
  testWidgets('opens local actions without a Telegram profile', (tester) async {
    await tester.pumpWidget(const TevelumApp());

    expect(find.text('Lokalen Tresor erstellen'), findsOneWidget);
    expect(find.text('Tresor wiederherstellen'), findsOneWidget);
    expect(find.textContaining('Telegram-API'), findsOneWidget);

    await tester.tap(find.text('Telegram verbinden'));
    await tester.pumpAndSettle();
    expect(find.text('Kein Telegram-Profil eingerichtet'), findsOneWidget);

    await tester.tap(find.text('Über Tevelum'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Telegram-API'), findsOneWidget);
    expect(find.textContaining('unabhängige App'), findsOneWidget);
  });

  testWidgets('uses a rail at wider widths', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1024, 768));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(const TevelumApp());

    expect(find.byType(NavigationRail), findsOneWidget);
    expect(find.byType(NavigationBar), findsNothing);
  });

  testWidgets(
    'keeps the unlocked catalog and search across window widths',
    (tester) async {
      const password = 'synthetic passphrase';
      final vault = (await tester.runAsync(() async {
        final root = await Directory.systemTemp.createTemp(
          'tevelum-split-view-',
        );
        addTearDown(() async {
          try {
            await root.delete(recursive: true);
          } on PathNotFoundException {
            // The catalog worker can remove a SQLite sidecar during disposal.
            if (await root.exists()) await root.delete(recursive: true);
          }
        });
        final vault = LocalVault(directory: () async => root);
        await vault.create((await vault.prepare(password)).wrapper);
        return vault;
      }))!;
      await tester.binding.setSurfaceSize(const Size(540, 850));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.runAsync(() async {
        await tester.pumpWidget(TevelumApp(vault: vault));
        await _waitFor(tester, 'Lokaler Tresor');
      });
      await tester.tap(find.text('Lokaler Tresor'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), password);
      await tester.runAsync(() async {
        await tester.tap(find.text('Entsperren'));
        await _waitFor(tester, 'Keine Einträge');
      });
      await tester.pumpAndSettle();
      final search = find.widgetWithText(
        TextField,
        'Dateien und Ordner suchen',
      );
      await tester.enterText(search, 'Projekt');

      for (final width in [800.0, 1100.0, 540.0]) {
        await tester.binding.setSurfaceSize(Size(width, 850));
        await tester.pumpAndSettle();
        expect(find.text('Gesperrt'), findsNothing);
        expect(tester.widget<TextField>(search).controller!.text, 'Projekt');
        expect(
          find.byType(NavigationRail),
          width < 720 ? findsNothing : findsOneWidget,
        );
      }
      await tester.runAsync(() => tester.pumpWidget(const SizedBox.shrink()));
    },
    skip: !Platform.isLinux,
  );
}

Future<void> _waitFor(WidgetTester tester, String label) async {
  final timeout = Stopwatch()..start();
  final item = find.text(label);
  while (item.evaluate().isEmpty &&
      timeout.elapsed < const Duration(seconds: 10)) {
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await tester.pump();
  }
  expect(item, findsOneWidget);
}
