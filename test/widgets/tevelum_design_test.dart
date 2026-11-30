import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tevelum/app/tevelum_app.dart';

void main() {
  testWidgets(
    'uses graphite and lime across the iOS workspace and its dialogs',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(390, 844));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(const TevelumApp());
      await tester.pumpAndSettle();

      void expectPalette(Finder surface) {
        final theme = Theme.of(tester.element(surface));
        expect(theme.scaffoldBackgroundColor, const Color(0xff202020));
        expect(theme.colorScheme.primary, const Color(0xffb6d80b));
        expect(theme.brightness, Brightness.dark);
        expect(tester.takeException(), isNull);
      }

      expectPalette(find.text('Dein verschlüsselter Speicher.'));
      await tester.tap(find.text('Transfers'));
      await tester.pumpAndSettle();
      expectPalette(find.text('Keine Übertragungen'));

      await tester.tap(
        find.widgetWithText(NavigationDestination, 'Einstellungen'),
      );
      await tester.pumpAndSettle();
      expectPalette(find.text('Telegram-Verbindung'));

      await tester.tap(find.text('Über Tevelum'));
      await tester.pumpAndSettle();
      expectPalette(find.byType(AboutDialog));
    },
    variant: const TargetPlatformVariant({TargetPlatform.iOS}),
  );
}
