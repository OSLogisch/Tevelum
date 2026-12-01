import 'package:flutter/material.dart';

import 'vault_secret_field.dart';

Future<String?> showLocalVaultPassword(
  BuildContext context, {
  String title = 'Tresor entsperren',
}) => showDialog<String>(
  context: context,
  builder: (_) => _PasswordDialog(title),
);

class _PasswordDialog extends StatefulWidget {
  const _PasswordDialog(this.title);

  final String title;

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
    title: Text(widget.title),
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
