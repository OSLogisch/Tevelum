import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tevelum/app/tevelum_app.dart';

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
}
