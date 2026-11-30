import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tevelum/features/files/vault_password_dialog.dart';

void main() {
  testWidgets('reuses the unlocked vault session until locked', (tester) async {
    final session = VaultSession()..password = 'synthetic session credential';
    String? password;
    await tester.pumpWidget(
      MaterialApp(
        builder: (_, child) =>
            VaultSessionScope(session: session, child: child!),
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () async =>
                  password = await showLocalVaultPassword(context),
              child: const Text('Datei öffnen'),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Datei öffnen'));
    await tester.pumpAndSettle();
    expect(password, session.password);
    expect(find.byType(AlertDialog), findsNothing);

    session.lock();
    await tester.tap(find.text('Datei öffnen'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    await tester.tap(find.text('Abbrechen'));
    await tester.pumpAndSettle();
    expect(password, isNull);
  });
}
