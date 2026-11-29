import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tevelum/features/transfers/transfer_list.dart';
import 'package:tevelum/services/transfer_activity.dart';

void main() {
  testWidgets('shows coalesced bytes and the verified export lifecycle', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(home: Scaffold(body: TransferList())),
    );
    expect(find.text('Keine Übertragungen'), findsOneWidget);
    final activity = TransferActivity.instance;
    final id = activity.begin(TransferKind.telegramRestore);
    activity.report(id, TransferPhase.transferring, bytes: 2, totalBytes: 8);
    activity.report(id, TransferPhase.transferring, bytes: 4, totalBytes: 8);
    await tester.pump();
    expect(find.text('Läuft · 2 von 8 Bytes bestätigt'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.text('Läuft · 4 von 8 Bytes bestätigt'), findsOneWidget);

    final artifact = Object();
    activity.readyForExport(artifact, id, 8);
    await tester.pump();
    expect(find.textContaining('Verifiziert'), findsOneWidget);
    activity.finishExport(artifact, exported: true);
    await tester.pump();
    expect(
      find.text('Abgeschlossen · 8 von 8 Bytes bestätigt'),
      findsOneWidget,
    );

    final upload = activity.begin(TransferKind.telegramUpload);
    activity.report(upload, TransferPhase.confirming, bytes: 3, totalBytes: 10);
    await tester.pump();
    expect(
      find.textContaining('Telegram bestätigt die Übertragung'),
      findsOneWidget,
    );
    activity.report(
      upload,
      TransferPhase.waiting,
      retryAt: DateTime.utc(2026, 12, 1, 12),
    );
    await tester.pump();
    expect(find.textContaining('Fortsetzen ab'), findsOneWidget);
  });
}
