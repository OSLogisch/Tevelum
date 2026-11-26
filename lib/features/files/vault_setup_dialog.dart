import 'package:flutter/material.dart';
import 'package:tvl_core/tvl_core.dart';

import '../../services/local_vault.dart';

enum VaultSetupMode { create, recover }

Future<bool> showVaultSetup(
  BuildContext context,
  LocalVault vault,
  VaultSetupMode mode,
) async =>
    (await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (_) => _VaultSetupDialog(vault: vault, mode: mode),
    )) ??
    false;

class _VaultSetupDialog extends StatefulWidget {
  const _VaultSetupDialog({required this.vault, required this.mode});

  final LocalVault vault;
  final VaultSetupMode mode;

  @override
  State<_VaultSetupDialog> createState() => _VaultSetupDialogState();
}

class _VaultSetupDialogState extends State<_VaultSetupDialog> {
  final _password = TextEditingController();
  final _confirmation = TextEditingController();
  final _recovery = TextEditingController();
  VaultSetup? _prepared;
  String? _error;
  var _working = false;

  bool get _recover => widget.mode == VaultSetupMode.recover;

  @override
  void dispose() {
    _password.dispose();
    _confirmation.dispose();
    _recovery.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_working) return;
    final prepared = _prepared;
    if (prepared == null) {
      if (_password.text.isEmpty || _password.text != _confirmation.text) {
        setState(() => _error = 'Gib dasselbe Tresorpasswort zweimal ein.');
        return;
      }
    } else if (!_recover && _recovery.text != prepared.recoveryCode) {
      setState(
        () => _error = 'Der Wiederherstellungscode stimmt nicht überein.',
      );
      return;
    }
    setState(() {
      _working = true;
      _error = null;
    });
    try {
      if (prepared != null) {
        await widget.vault.create(prepared.wrapper);
        if (mounted) Navigator.pop(context, true);
        return;
      }
      final setup = await widget.vault.prepare(
        _password.text,
        recoveryCode: _recover ? _recovery.text : null,
      );
      if (!mounted) return;
      _password.clear();
      _confirmation.clear();
      _recovery.clear();
      if (_recover) {
        await widget.vault.create(setup.wrapper);
        if (mounted) Navigator.pop(context, true);
      } else {
        setState(() => _prepared = setup);
      }
    } on TvlException catch (error) {
      if (!mounted) return;
      setState(() {
        _error = switch (error.code) {
          TvlErrorCode.invalidFormat || TvlErrorCode.authenticationFailed =>
            'Der Wiederherstellungscode ist ungültig.',
          TvlErrorCode.conflict => 'Ein lokaler Tresor ist bereits vorhanden.',
          _ => 'Der Tresor konnte nicht gespeichert werden.',
        };
      });
    } on Object {
      if (mounted) {
        setState(
          () => _error = 'Der lokale Tresor konnte nicht geöffnet werden.',
        );
      }
    } finally {
      if (mounted) setState(() => _working = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final prepared = _prepared;
    final theme = Theme.of(context);
    return PopScope(
      canPop: !_working,
      child: AlertDialog(
        scrollable: true,
        title: Text(
          _recover ? 'Tresor wiederherstellen' : 'Lokalen Tresor erstellen',
        ),
        content: SizedBox(
          width: 460,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (prepared == null) ...[
                if (_recover) ...[
                  _field(_recovery, 'Wiederherstellungscode'),
                  const SizedBox(height: 12),
                ],
                _field(_password, 'Neues Tresorpasswort'),
                const SizedBox(height: 12),
                _field(_confirmation, 'Passwort wiederholen'),
              ] else ...[
                const Text(
                  'Bewahre diesen Code offline auf. Er ermöglicht die '
                  'Wiederherstellung deiner TVL-Dateien.',
                ),
                const SizedBox(height: 12),
                SelectableText(prepared.recoveryCode),
                const SizedBox(height: 12),
                _field(_recovery, 'Wiederherstellungscode bestätigen'),
              ],
              if (_working) ...[
                const SizedBox(height: 16),
                const LinearProgressIndicator(),
              ],
              if (_error case final error?) ...[
                const SizedBox(height: 12),
                Semantics(
                  liveRegion: true,
                  child: Text(
                    error,
                    style: TextStyle(color: theme.colorScheme.error),
                  ),
                ),
              ],
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: _working ? null : () => Navigator.pop(context),
            child: const Text('Abbrechen'),
          ),
          FilledButton(
            onPressed: _working ? null : _submit,
            child: Text(prepared != null || _recover ? 'Speichern' : 'Weiter'),
          ),
        ],
      ),
    );
  }

  Widget _field(TextEditingController controller, String label) => TextField(
    controller: controller,
    enabled: !_working,
    obscureText: true,
    enableSuggestions: false,
    autocorrect: false,
    decoration: InputDecoration(labelText: label),
  );
}
