import 'package:flutter/material.dart';

import 'app/tevelum_app.dart';
import 'services/local_vault.dart';
import 'services/telegram_workspace.dart';

void main(List<String> arguments) => runApp(
  TevelumApp(
    vault: const LocalVault(),
    telegram: TelegramWorkspace(
      liveApproved: const bool.fromEnvironment(
        'TEVELUM_TELEGRAM_LIVE_APPROVED',
      ),
    ),
    offline: arguments.contains('--offline'),
  ),
);
