import 'package:flutter/material.dart';

import '../../services/storage_transport.dart';
import '../../services/telegram_workspace.dart';

Future<T?> showTelegramGroupDialog<T>(
  BuildContext context,
  TelegramWorkspace workspace,
  StorageScope scope,
  WidgetBuilder builder,
) => _showGuardedTelegramDialog(
  context,
  () => workspace.canReadGroup(scope),
  workspace.groupVisibility(scope),
  'Diese Speichergruppe gehört zu einem anderen Telegram-Konto.',
  builder,
);

Future<T?> showTelegramAuthorizationDialog<T>(
  BuildContext context,
  TelegramWorkspace workspace,
  Object authorization,
  WidgetBuilder builder,
) {
  bool isCurrent() =>
      identical(workspace.auth.readyAuthorization, authorization);
  return _showGuardedTelegramDialog(
    context,
    isCurrent,
    workspace.auth.states.map((_) => isCurrent()),
    'Die Telegram-Anmeldung hat sich geändert. Öffne die Gruppenliste erneut.',
    builder,
  );
}

Future<T?> _showGuardedTelegramDialog<T>(
  BuildContext context,
  bool Function() isCurrent,
  Stream<bool> visibilityUpdates,
  String message,
  WidgetBuilder builder,
) async {
  if (!isCurrent()) return null;
  var blocked = false;
  final visibility = visibilityUpdates.map((visible) {
    if (!visible) blocked = true;
    return !blocked;
  });
  return showDialog<T>(
    context: context,
    builder: (_) => StreamBuilder<bool>(
      stream: visibility,
      builder: (context, state) {
        blocked |= state.data == false || !isCurrent();
        return blocked
            ? AlertDialog(
                content: Text(message),
                actions: [
                  TextButton(
                    onPressed: Navigator.of(context).pop,
                    child: const Text('Schließen'),
                  ),
                ],
              )
            : builder(context);
      },
    ),
  );
}
