import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tevelum/features/files/local_file_actions.dart';
import 'package:tevelum/services/local_vault.dart';

void main() {
  testWidgets(
    'confirms a Windows file drop before reading or exporting it',
    (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(body: LocalFileActions(vault: LocalVault())),
        ),
      );
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      Future<void> drop(List<String> paths) async {
        const codec = StandardMethodCodec();
        await messenger.handlePlatformMessage(
          'app.tevelum/windows_file_drop',
          codec.encodeMethodCall(MethodCall('filesDropped', paths)),
          (_) {},
        );
        await tester.pumpAndSettle();
      }

      await drop([r'C:\Synthetic\report.pdf']);
      final dialog = find.byType(AlertDialog);
      expect(dialog, findsOneWidget);
      expect(find.text('report.pdf'), findsOneWidget);
      expect(find.textContaining(r'C:\Synthetic'), findsNothing);
      await drop([r'C:\Synthetic\another.pdf']);
      expect(dialog, findsOneWidget);
      expect(find.text('another.pdf'), findsNothing);
      await tester.tap(find.text('Abbrechen'));
      await tester.pumpAndSettle();

      await drop([r'C:\Synthetic\archive.TvLm', r'C:\Synthetic\chunk.tvlf']);
      expect(
        find.descendant(
          of: dialog,
          matching: find.text('TVL-Datei wiederherstellen'),
        ),
        findsOneWidget,
      );
      expect(find.textContaining('1 Fragment'), findsOneWidget);
      await tester.tap(find.text('Abbrechen'));
      await tester.pumpAndSettle();

      await drop([r'\\server\share\report.pdf']);
      expect(dialog, findsNothing);
      expect(find.textContaining('lokalen Windows-Laufwerk'), findsOneWidget);
    },
    variant: TargetPlatformVariant({TargetPlatform.windows}),
    skip: !Platform.isLinux,
  );
}
