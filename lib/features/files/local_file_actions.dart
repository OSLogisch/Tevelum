import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:tvl_core/tvl_core.dart';

import '../../services/local_archive_jobs.dart';
import '../../services/local_vault.dart';

class LocalFileActions extends StatefulWidget {
  const LocalFileActions({super.key, required this.vault, this.onEncrypted});

  final LocalVault vault;
  final Future<void> Function(TvlManifest)? onEncrypted;

  @override
  State<LocalFileActions> createState() => _LocalFileActionsState();
}

class _LocalFileActionsState extends State<LocalFileActions> {
  final _jobs = const LocalArchiveJobs();
  var _working = false;
  String? _status;

  Future<void> _run({required bool restore}) async {
    if (_working) return;
    final onEncrypted = widget.onEncrypted;
    setState(() {
      _status = null;
      _working = true;
    });
    try {
      final sources = restore
          ? await openFiles(
              acceptedTypeGroups: const [
                XTypeGroup(
                  label: 'TVL-Dokumente',
                  extensions: ['tvlm', 'tvlf'],
                ),
              ],
            )
          : [if (await openFile() case final XFile source) source];
      if (sources.isEmpty || !mounted) return;
      final manifests = sources.where(
        (file) => file.name.toLowerCase().endsWith('.tvlm'),
      );
      if (restore && manifests.length != 1) {
        setState(() => _status = 'Wähle ein TVL-Manifest und seine Fragmente.');
        return;
      }
      final destination = await getDirectoryPath(
        confirmButtonText: 'Ziel auswählen',
      );
      if (destination == null || !mounted) return;
      final password = await showLocalVaultPassword(context);
      if (password == null || !mounted) return;
      final wrapper = await widget.vault.readWrapper();
      if (restore) {
        final manifest = manifests.single;
        await _jobs.recover(
          password: password,
          wrapper: wrapper,
          manifest: manifest.path,
          fragments: sources
              .where((file) => file != manifest)
              .map((file) => file.path)
              .toList(),
          destination: destination,
        );
      } else {
        final manifest = await _jobs.encrypt(
          password: password,
          wrapper: wrapper,
          source: sources.single.path,
          destination: destination,
        );
        try {
          await onEncrypted?.call(manifest);
        } on Object {
          if (mounted) {
            setState(
              () => _status =
                  'TVL-Dokumente wurden gespeichert. Der Katalog konnte nicht aktualisiert werden.',
            );
          }
          return;
        }
      }
      if (mounted) {
        setState(
          () => _status = restore
              ? 'Datei verifiziert und wiederhergestellt.'
              : 'TVL-Dokumente wurden gespeichert.',
        );
      }
    } on TvlException catch (error) {
      if (mounted) {
        setState(
          () => _status = switch (error.code) {
            TvlErrorCode.authenticationFailed =>
              'Passwort oder Integritätsprüfung fehlgeschlagen.',
            TvlErrorCode.missingPart => 'Mindestens ein TVL-Fragment fehlt.',
            TvlErrorCode.conflict =>
              'Die Quelle wurde geändert oder das Ziel existiert.',
            TvlErrorCode.unsupported =>
              'Format oder Dateisystem wird nicht unterstützt.',
            _ => 'Die TVL-Datei konnte nicht verarbeitet werden.',
          },
        );
      }
    } on Object {
      if (mounted)
        setState(() => _status = 'Die Dateioperation ist fehlgeschlagen.');
    } finally {
      if (mounted) setState(() => _working = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!LocalArchiveJobs.supportsNativePaths) return const SizedBox.shrink();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ListTile(
          leading: const Icon(Icons.lock_outline),
          title: const Text('Lokale Datei verschlüsseln'),
          onTap: _working ? null : () => _run(restore: false),
        ),
        ListTile(
          leading: const Icon(Icons.restore),
          title: const Text('TVL-Datei wiederherstellen'),
          onTap: _working ? null : () => _run(restore: true),
        ),
        if (_working) const LinearProgressIndicator(),
        if (_status case final status?)
          Padding(
            padding: const EdgeInsets.all(16),
            child: Semantics(liveRegion: true, child: Text(status)),
          ),
      ],
    );
  }
}

Future<String?> showLocalVaultPassword(BuildContext context) =>
    showDialog<String>(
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
    content: TextField(
      controller: _password,
      obscureText: true,
      enableSuggestions: false,
      autocorrect: false,
      decoration: const InputDecoration(labelText: 'Tresorpasswort'),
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
