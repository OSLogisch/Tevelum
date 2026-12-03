import 'package:flutter/material.dart';

import '../../services/cloud_tree.dart';
import '../files/vault_secret_field.dart';
import 'cloud_style.dart';

enum CloudVaultAction {
  create('Neuen Cloud-Tresor erstellen', Icons.add_rounded),
  recover('Cloud-Tresor wiederherstellen', Icons.cloud_download_outlined),
  legacy('Bisherigen Tresorschlüssel übernehmen', Icons.key_outlined);

  const CloudVaultAction(this.label, this.icon);
  final String label;
  final IconData icon;
}

Future<CloudVaultAction?> showCloudVaultActions(
  BuildContext context, {
  required bool hasLegacy,
}) => showDialog<CloudVaultAction>(
  context: context,
  builder: (dialog) => AlertDialog(
    title: const Text('Tresor hinzufügen'),
    scrollable: true,
    content: SizedBox(
      width: 350,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final action in CloudVaultAction.values)
            if (action != CloudVaultAction.legacy || hasLegacy)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: CloudActionButton(
                  icon: action.icon,
                  label: action.label,
                  primary: action == CloudVaultAction.create,
                  onPressed: () => Navigator.pop(dialog, action),
                ),
              ),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(dialog),
        child: const Text('Abbrechen'),
      ),
    ],
  ),
);

typedef CloudAppearance = ({String name, int icon, int color});

Future<CloudAppearance?> showCloudAppearance(
  BuildContext context, {
  required String title,
  required CloudAppearance initial,
}) => showDialog<CloudAppearance>(
  context: context,
  builder: (_) => CloudAppearanceDialog(title: title, initial: initial),
);

class CloudAppearanceDialog extends StatefulWidget {
  const CloudAppearanceDialog({
    super.key,
    required this.title,
    required this.initial,
  });

  final String title;
  final CloudAppearance initial;

  @override
  State<CloudAppearanceDialog> createState() => _CloudAppearanceDialogState();
}

class _CloudAppearanceDialogState extends State<CloudAppearanceDialog> {
  late final _name = TextEditingController(text: widget.initial.name);
  late int _icon = widget.initial.icon;
  late int _color = widget.initial.color;

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.title),
    scrollable: true,
    content: SizedBox(
      width: 350,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(
            controller: _name,
            onChanged: (_) => setState(() {}),
            maxLength: 128,
            decoration: const InputDecoration(labelText: 'Name'),
          ),
          CloudAppearanceControls(
            icon: _icon,
            color: _color,
            onIcon: (icon) => setState(() => _icon = icon),
            onColor: (color) => setState(() => _color = color),
          ),
          const SizedBox(height: 14),
          const Text('Vorschau', style: TextStyle(fontWeight: FontWeight.w700)),
          const SizedBox(height: 8),
          Row(
            children: [
              CloudGlyph(cloudIcon(_icon), Color(_color), size: 44),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  _name.text,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Abbrechen'),
      ),
      FilledButton(
        onPressed: _name.text.trim().isEmpty
            ? null
            : () => Navigator.pop(context, (
                name: _name.text.trim(),
                icon: _icon,
                color: _color,
              )),
        child: const Text('Speichern'),
      ),
    ],
  );
}

class CloudAppearanceControls extends StatelessWidget {
  const CloudAppearanceControls({
    super.key,
    required this.icon,
    required this.color,
    required this.onIcon,
    required this.onColor,
    this.iconOptions,
  });

  final int icon;
  final int color;
  final ValueChanged<int> onIcon;
  final ValueChanged<int> onColor;
  final List<int>? iconOptions;

  static const _icons = [
    'Schild',
    'Globus',
    'Speicher',
    'Bild',
    'Flugzeug',
    'Personen',
    'Ordner',
    'Kamera',
  ];
  static const _colors = [
    'Limette',
    'Blau',
    'Violett',
    'Rosa',
    'Orange',
    'Rot',
    'Türkis',
  ];

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      const Text('Icon', style: TextStyle(fontWeight: FontWeight.w700)),
      const SizedBox(height: 6),
      Wrap(
        spacing: 5,
        runSpacing: 5,
        children: [
          for (final index
              in iconOptions ??
                  List.generate(cloudIcons.length, (index) => index))
            IconButton.outlined(
              tooltip: _icons[index],
              onPressed: () => onIcon(index),
              style: IconButton.styleFrom(
                side: BorderSide(
                  color: index == icon ? Color(color) : cloudLine,
                ),
                foregroundColor: index == icon ? Color(color) : Colors.white,
              ),
              icon: Icon(cloudIcons[index]),
            ),
        ],
      ),
      const SizedBox(height: 15),
      const Text('Farbe', style: TextStyle(fontWeight: FontWeight.w700)),
      Wrap(
        spacing: 3,
        children: [
          for (final (index, paint) in cloudColors.indexed)
            IconButton(
              tooltip: _colors[index],
              onPressed: () => onColor(paint.toARGB32()),
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints.tightFor(width: 39, height: 44),
              icon: CircleAvatar(
                radius: 12,
                backgroundColor: paint,
                child: paint.toARGB32() == color
                    ? const Icon(Icons.check, size: 16, color: Colors.black)
                    : null,
              ),
            ),
        ],
      ),
    ],
  );
}

typedef CloudCredentials = ({String password, String? recovery});

Future<CloudCredentials?> showCloudCredentials(
  BuildContext context, {
  required bool recover,
}) => showDialog<CloudCredentials>(
  context: context,
  builder: (_) => _CredentialDialog(recover: recover),
);

class _CredentialDialog extends StatefulWidget {
  const _CredentialDialog({required this.recover});

  final bool recover;

  @override
  State<_CredentialDialog> createState() => _CredentialDialogState();
}

class _CredentialDialogState extends State<_CredentialDialog> {
  final _password = TextEditingController();
  final _repeat = TextEditingController();
  final _recovery = TextEditingController();
  String? _error;

  @override
  void dispose() {
    _password.dispose();
    _repeat.dispose();
    _recovery.dispose();
    super.dispose();
  }

  void _submit() {
    if (_password.text.isEmpty || _password.text != _repeat.text) {
      setState(() => _error = 'Gib dasselbe Tresorpasswort zweimal ein.');
      return;
    }
    if (widget.recover && _recovery.text.trim().isEmpty) {
      setState(() => _error = 'Gib deinen Wiederherstellungscode ein.');
      return;
    }
    Navigator.pop(context, (
      password: _password.text,
      recovery: widget.recover ? _recovery.text.trim() : null,
    ));
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.recover ? 'Tresor wiederherstellen' : 'Tresorpasswort'),
    scrollable: true,
    content: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (widget.recover) ...[
          VaultSecretField(
            controller: _recovery,
            label: 'Wiederherstellungscode',
          ),
          const SizedBox(height: 10),
        ],
        VaultSecretField(controller: _password, label: 'Neues Tresorpasswort'),
        const SizedBox(height: 10),
        VaultSecretField(
          controller: _repeat,
          label: 'Passwort wiederholen',
          onSubmitted: (_) => _submit(),
        ),
        if (_error case final error?)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Semantics(
              liveRegion: true,
              child: Text(
                error,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ),
          ),
      ],
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Abbrechen'),
      ),
      FilledButton(onPressed: _submit, child: const Text('Weiter')),
    ],
  );
}

CloudAppearance profileAppearance(CloudVaultProfile profile) =>
    (name: profile.name, icon: profile.icon, color: profile.color);
