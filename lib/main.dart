import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import 'app/tevelum_app.dart';
import 'services/local_vault.dart';
import 'services/telegram_workspace.dart';

final _telegramTestDc =
    defaultTargetPlatform == TargetPlatform.iOS &&
    const bool.fromEnvironment('TEVELUM_TELEGRAM_TEST_DC');

void main(List<String> arguments) {
  WidgetsFlutterBinding.ensureInitialized();
  LicenseRegistry.addLicense(() async* {
    final license = await rootBundle.loadString('assets/fonts/OFL.txt');
    yield LicenseEntryWithLineBreaks(const ['Inter'], license);
  });
  runApp(
    TevelumApp(
      vault: _telegramTestDc
          ? const LocalVault(directory: _testVaultDirectory)
          : const LocalVault(),
      telegram: TelegramWorkspace(
        useTestDc: _telegramTestDc,
        liveApproved:
            _telegramTestDc ||
            const bool.fromEnvironment('TEVELUM_TELEGRAM_LIVE_APPROVED'),
      ),
      offline: arguments.contains('--offline'),
    ),
  );
}

Future<Directory> _testVaultDirectory() async {
  final root = await getApplicationSupportDirectory();
  return Directory('${root.path}/telegram-test-vault');
}
