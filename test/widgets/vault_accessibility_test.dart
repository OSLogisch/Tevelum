import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter_test/flutter_test.dart';
import 'package:tevelum/features/files/vault_setup_dialog.dart';
import 'package:tevelum/services/local_vault.dart';

void main() {
  testWidgets(
    'vault recovery keeps full field labels at 200 percent text size',
    (tester) async {
      tester.platformDispatcher.textScaleFactorTestValue = 2;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await tester.binding.setSurfaceSize(const Size(320, 568));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () => showVaultSetup(
                  context,
                  const LocalVault(),
                  VaultSetupMode.recover,
                ),
                child: const Text('Öffnen'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Öffnen'));
      await tester.pumpAndSettle();
      for (final label in [
        'Wiederherstellungscode',
        'Neues Tresorpasswort',
        'Passwort wiederholen',
      ]) {
        final paragraph = tester.renderObject<RenderParagraph>(
          find.text(label),
        );
        expect(
          paragraph.getBoxesForSelection(
            TextSelection(
              baseOffset: label.length - 1,
              extentOffset: label.length,
            ),
          ),
          isNotEmpty,
          reason: 'The end of "$label" must be visible.',
        );
        final namedField = find.bySemanticsLabel(label);
        expect(namedField, findsOneWidget);
        final flags = tester.getSemantics(namedField).flagsCollection;
        expect(flags.isTextField, isTrue);
        expect(flags.isObscured, isTrue);
      }
      await tester.tap(find.text('Abbrechen'));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
    },
  );
}
