import 'package:flutter/material.dart';

import '../../services/storage_transport.dart';
import '../../services/telegram_workspace.dart';

Future<T?> showTelegramGroupDialog<T>(
  BuildContext context,
  TelegramWorkspace workspace,
  StorageScope scope,
  WidgetBuilder builder,
) async {
  if (!workspace.canReadGroup(scope)) return null;
  var blocked = false;
  final visibility = workspace.groupVisibility(scope).map((visible) {
    if (!visible) blocked = true;
    return !blocked;
  });
  return showDialog<T>(
    context: context,
    builder: (_) => StreamBuilder<bool>(
      stream: visibility,
      builder: (context, state) {
        blocked |= state.data == false || !workspace.canReadGroup(scope);
        return blocked
            ? AlertDialog(
                content: const Text(
                  'Diese Speichergruppe gehört zu einem anderen Telegram-Konto.',
                ),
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
