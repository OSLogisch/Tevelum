import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tevelum/features/files/vault_password_dialog.dart';

void main() {
  testWidgets('authenticates without a typed password', (tester) async {
    String? result;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () async => result = await showVaultAuthenticationDialog(
              context,
              password: (value) => value,
              biometric: () async => 'device credential',
            ),
            child: const Text('Öffnen'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Öffnen'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Face ID / Touch ID'));
    await tester.pumpAndSettle();
    expect(result, 'device credential');
  });

  testWidgets('keeps the password fallback after biometric cancellation', (
    tester,
  ) async {
    String? result;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () async => result = await showVaultAuthenticationDialog(
              context,
              password: (value) => value,
              biometric: () async => null,
            ),
            child: const Text('Öffnen'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Öffnen'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Face ID / Touch ID'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'test passphrase');
    await tester.tap(find.text('Entsperren'));
    await tester.pumpAndSettle();
    expect(result, 'test passphrase');
  });
}
