import 'dart:io';

import 'package:flutter/material.dart';
import 'package:tvl_core/tvl_core.dart';

import '../../adapters/platform/device_secret_store.dart';
import '../../services/local_vault.dart';
import '../../services/vault_operation_credential.dart';
import '../../services/vault_quick_access.dart';
import 'vault_password_dialog.dart';

Future<VaultOperationCredential?> showVaultOperationCredential(
  BuildContext context,
  LocalVault vault, {
  String title = 'Tresor entsperren',
}) async {
  final access = VaultQuickAccess(vault);
  var enabled = false;
  if (Platform.isIOS) {
    try {
      enabled = await access.enabled();
    } on FileSystemException {
      // Keep password authentication available when the flag cannot be read.
    }
  }
  if (!context.mounted) return null;
  final credential = await showVaultAuthenticationDialog(
    context,
    title: title,
    password: VaultOperationCredential.password,
    biometric: enabled
        ? () async {
            try {
              return await VaultOperationCredential.device(access);
            } on DeviceSecretStoreException {
              return null;
            } on FileSystemException {
              return null;
            } on TvlException {
              return null;
            }
          }
        : null,
    discard: (credential) => credential.dispose(),
  );
  if (!context.mounted) {
    credential?.dispose();
    return null;
  }
  return credential;
}

Future<bool> authorizeProtectedVault(
  BuildContext context,
  LocalVault? vault,
) async {
  if (!Platform.isIOS || vault == null) return true;
  try {
    if (!await VaultQuickAccess(vault).enabled()) return true;
    if (!context.mounted) return false;
    final credential = await showVaultOperationCredential(context, vault);
    if (credential == null) return false;
    try {
      await vault.verifyCredential(credential);
      return context.mounted;
    } finally {
      credential.dispose();
    }
  } on Object {
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Der Tresor konnte nicht entsperrt werden.'),
        ),
      );
    }
    return false;
  }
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
