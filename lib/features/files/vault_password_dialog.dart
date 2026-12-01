import 'package:flutter/material.dart';

import 'vault_secret_field.dart';

Future<String?> showLocalVaultPassword(
  BuildContext context, {
  String title = 'Tresor entsperren',
}) => showVaultAuthenticationDialog(
  context,
  title: title,
  password: (value) => value,
);

Future<T?> showVaultAuthenticationDialog<T>(
  BuildContext context, {
  String title = 'Tresor entsperren',
  required T Function(String) password,
  Future<T?> Function()? biometric,
  void Function(T)? discard,
}) => showDialog<T>(
  context: context,
  builder: (_) => _PasswordDialog<T>(
    title: title,
    password: password,
    biometric: biometric,
    discard: discard,
  ),
);

class _PasswordDialog<T> extends StatefulWidget {
  const _PasswordDialog({
    required this.title,
    required this.password,
    this.biometric,
    this.discard,
  });

  final String title;
  final T Function(String) password;
  final Future<T?> Function()? biometric;
  final void Function(T)? discard;

  @override
  State<_PasswordDialog<T>> createState() => _PasswordDialogState<T>();
}

class _PasswordDialogState<T> extends State<_PasswordDialog<T>> {
  final _password = TextEditingController();
  bool _authenticating = false;
  bool _usePassword = false;

  @override
  void dispose() {
    _password.dispose();
    super.dispose();
  }

  void _submit(String value) {
    if (!_authenticating) Navigator.pop(context, widget.password(value));
  }

  Future<void> _authenticate() async {
    if (_authenticating) return;
    setState(() => _authenticating = true);
    final credential = await widget.biometric!();
    if (!mounted || ModalRoute.of(context)?.isCurrent != true) {
      if (credential != null) widget.discard?.call(credential);
      return;
    }
    if (credential != null) {
      Navigator.pop(context, credential);
    } else {
      setState(() {
        _authenticating = false;
        _usePassword = true;
      });
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.title),
    scrollable: true,
    content: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (widget.biometric != null) ...[
          OutlinedButton.icon(
            onPressed: _authenticating ? null : _authenticate,
            icon: const Icon(Icons.fingerprint),
            label: const Text('Face ID / Touch ID'),
          ),
          const SizedBox(height: 12),
        ],
        if (_authenticating) const LinearProgressIndicator(),
        if (_usePassword) ...[
          const Text('Du kannst den Tresor mit deinem Passwort entsperren.'),
          const SizedBox(height: 8),
        ],
        VaultSecretField(
          controller: _password,
          label: 'Tresorpasswort',
          enabled: !_authenticating,
          onSubmitted: _submit,
        ),
      ],
    ),
    actions: [
      TextButton(
        onPressed: Navigator.of(context).pop,
        child: const Text('Abbrechen'),
      ),
      FilledButton(
        onPressed: _authenticating ? null : () => _submit(_password.text),
        child: const Text('Entsperren'),
      ),
    ],
  );
}
