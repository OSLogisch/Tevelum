import 'package:flutter/material.dart';
import 'package:tvl_core/tvl_core.dart';

import '../../services/local_vault.dart';
import '../../services/vault_quick_access.dart';
import 'vault_operation_dialog.dart';
import 'vault_password_dialog.dart';

Future<bool> showVaultProtectionSettings(
  BuildContext context,
  LocalVault vault,
) async {
  final access = VaultQuickAccess(vault);
  try {
    final enabled = await access.enabled();
    if (!context.mounted) return false;
    if (enabled) {
      final credential = await showVaultOperationCredential(
        context,
        vault,
        title: 'Tresorschutz deaktivieren',
      );
      if (!context.mounted || credential == null) return false;
      try {
        await vault.verifyCredential(credential);
        await access.disable();
      } finally {
        credential.dispose();
      }
    } else {
      final password = await showLocalVaultPassword(
        context,
        title: 'Face ID / Touch ID einrichten',
      );
      if (!context.mounted || password == null) return false;
      await access.enable(password);
    }
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            enabled ? 'Tresorschutz deaktiviert.' : 'Tresorschutz aktiviert.',
          ),
        ),
      );
    }
    return true;
  } on Object catch (error) {
    if (context.mounted) {
      final wrongPassword =
          error is TvlException &&
          error.code == TvlErrorCode.authenticationFailed;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            wrongPassword
                ? 'Das Tresorpasswort ist falsch.'
                : 'Der Tresorschutz konnte nicht geändert werden.',
          ),
        ),
      );
    }
    return false;
  }
}
