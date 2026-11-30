import 'package:flutter/material.dart';

import 'vault_secret_field.dart';

/// In-memory credential for worker APIs that still unwrap the vault themselves.
class VaultSession {
  String? password;

  void lock() => password = null;
}

class VaultSessionScope extends InheritedWidget {
  const VaultSessionScope({
    super.key,
    required this.session,
    required super.child,
  });

  final VaultSession session;

  static VaultSession? read(BuildContext context) =>
      context.getInheritedWidgetOfExactType<VaultSessionScope>()?.session;

  @override
  bool updateShouldNotify(VaultSessionScope oldWidget) =>
      !identical(session, oldWidget.session);
}

Future<String?> showLocalVaultPassword(BuildContext context) async =>
    VaultSessionScope.read(context)?.password ??
    await showDialog<String>(
      context: context,
      builder: (_) => const _PasswordDialog(),
    );

class _PasswordDialog extends StatefulWidget {
  const _PasswordDialog();

  @override
  State<_PasswordDialog> createState() => _PasswordDialogState();
}

class _PasswordDialogState extends State<_PasswordDialog> {
  final _password = TextEditingController();

  @override
  void dispose() {
    _password.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('Tresor entsperren'),
    scrollable: true,
    content: VaultSecretField(
      controller: _password,
      label: 'Tresorpasswort',
      onSubmitted: Navigator.of(context).pop,
    ),
    actions: [
      TextButton(
        onPressed: Navigator.of(context).pop,
        child: const Text('Abbrechen'),
      ),
      FilledButton(
        onPressed: () => Navigator.pop(context, _password.text),
        child: const Text('Entsperren'),
      ),
    ],
  );
}
