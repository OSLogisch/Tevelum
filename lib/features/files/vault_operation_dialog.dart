import 'dart:io';

import 'package:flutter/material.dart';

import '../../adapters/platform/device_secret_store.dart';
import '../../services/local_vault.dart';
import '../../services/vault_operation_credential.dart';
import '../../services/vault_quick_access.dart';
import 'vault_password_dialog.dart';

Future<VaultOperationCredential?> showVaultOperationCredential(
  BuildContext context,
  LocalVault vault,
) async {
  if (Platform.isIOS) {
    try {
      final credential = await VaultOperationCredential.device(
        VaultQuickAccess(vault),
      );
      if (!context.mounted) {
        credential?.dispose();
        return null;
      }
      if (credential != null) return credential;
    } on DeviceSecretStoreException catch (error) {
      if (error.code == DeviceSecretStoreError.unlockCancelled) return null;
    } on FileSystemException {
      // The password remains available if the local quick-access flag fails.
    }
  }
  if (!context.mounted) return null;
  final password = await showLocalVaultPassword(context);
  return password == null ? null : VaultOperationCredential.password(password);
}

Future<void> withVaultOperationCredential(
  BuildContext context,
  LocalVault vault,
  Future<void> Function(VaultOperationCredential) action,
) async {
  final credential = await showVaultOperationCredential(context, vault);
  if (credential == null) return;
  try {
    if (context.mounted) await action(credential);
  } finally {
    credential.dispose();
  }
}
