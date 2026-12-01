import 'dart:io';

import 'package:flutter/material.dart';
import 'package:tvl_core/tvl_core.dart';

import '../../services/local_vault.dart';
import '../../services/vault_quick_access.dart';
import 'vault_secret_field.dart';

Future<bool> showChangeVaultPassword(
  BuildContext context,
  LocalVault vault,
) async =>
    (await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (_) => _ChangePasswordDialog(vault: vault),
    )) ??
    false;

class _ChangePasswordDialog extends StatefulWidget {
  const _ChangePasswordDialog({required this.vault});
  final LocalVault vault;

  @override
  State<_ChangePasswordDialog> createState() => _ChangePasswordState();
}

class _ChangePasswordState extends State<_ChangePasswordDialog> {
  final _current = TextEditingController();
  final _next = TextEditingController();
  final _repeat = TextEditingController();
  String? _error;
  var _saving = false;

  @override
  void dispose() {
    _current.dispose();
    _next.dispose();
    _repeat.dispose();
    super.dispose();
  }

  Future<void> _change() async {
    if (_saving) return;
    if (_next.text.isEmpty || _next.text != _repeat.text) {
      setState(() => _error = 'Gib das neue Tresorpasswort zweimal ein.');
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await widget.vault.changePassword(_current.text, _next.text);
      if (Platform.isIOS) {
        try {
          final quickAccess = VaultQuickAccess(widget.vault);
          if (await quickAccess.enabled()) {
            await quickAccess.enable(_next.text);
          }
        } on Object {
          // The new wrapper rejects the old device record even if deletion fails.
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(
                content: Text(
                  'Face ID konnte nicht aktualisiert werden. Entsperre mit dem neuen Passwort.',
                ),
              ),
            );
          }
        }
      }
      if (mounted) Navigator.pop(context, true);
    } on TvlException catch (error) {
      if (mounted)
        setState(
          () => _error = error.code == TvlErrorCode.authenticationFailed
              ? 'Das bisherige Tresorpasswort ist falsch.'
              : 'Das Tresorpasswort konnte nicht geändert werden.',
        );
    } on Object {
      if (mounted)
        setState(
          () => _error = 'Das Tresorpasswort konnte nicht geändert werden.',
        );
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Widget _input(TextEditingController text, String label) =>
      VaultSecretField(controller: text, enabled: !_saving, label: label);

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_saving,
    child: AlertDialog(
      title: const Text('Tresorpasswort ändern'),
      scrollable: true,
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          _input(_current, 'Bisheriges Tresorpasswort'),
          const SizedBox(height: 8),
          _input(_next, 'Neues Tresorpasswort'),
          const SizedBox(height: 8),
          _input(_repeat, 'Neues Tresorpasswort wiederholen'),
          if (_saving) const LinearProgressIndicator(),
          if (_error case final message?)
            Semantics(liveRegion: true, child: Text(message)),
        ],
      ),
      actions: [
        TextButton(
          onPressed: _saving ? null : () => Navigator.pop(context),
          child: const Text('Abbrechen'),
        ),
        FilledButton(
          onPressed: _saving ? null : _change,
          child: const Text('Ändern'),
        ),
      ],
    ),
  );
}
