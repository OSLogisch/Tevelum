import 'package:flutter/material.dart';

import '../../adapters/platform/native_telegram_storage.dart';
import '../../services/backup_service.dart';
import '../../services/backup_snapshot.dart';
import '../../services/local_vault.dart';
import '../../services/storage_transport.dart';
import '../../services/telegram_backup_jobs.dart';
import '../../services/telegram_vault_recovery.dart';
import '../files/vault_password_dialog.dart';
import '../files/vault_operation_dialog.dart';
import '../../services/vault_operation_credential.dart';
import '../../services/telegram_workspace.dart';
import 'telegram_group_dialog.dart';

Future<void> showTopicBackups(
  BuildContext context,
  StorageTransport storage,
  StorageTopic topic,
  LocalVault vault, {
  required TelegramWorkspace workspace,
  required bool alreadyBound,
  required Future<void> Function() bind,
}) => showTelegramGroupDialog(
  context,
  workspace,
  topic.ref.scope,
  (_) => _BackupDialog(
    storage: storage,
    topic: topic,
    vault: vault,
    workspace: workspace,
    alreadyBound: alreadyBound,
    bind: bind,
  ),
);

class _BackupDialog extends StatefulWidget {
  const _BackupDialog({
    required this.storage,
    required this.topic,
    required this.vault,
    required this.workspace,
    required this.alreadyBound,
    required this.bind,
  });

  final StorageTransport storage;
  final StorageTopic topic;
  final LocalVault vault;
  final TelegramWorkspace workspace;
  final bool alreadyBound;
  final Future<void> Function() bind;

  @override
  State<_BackupDialog> createState() => _BackupDialogState();
}

class _BackupDialogState extends State<_BackupDialog> {
  BackupHistory? _history;
  bool? _dirty;
  String? _baseline;
  String? _status;
  var _running = false;
  late var _accepted = widget.alreadyBound;
  late var _bound = widget.alreadyBound;

  Future<void> _run(
    Future<void> Function(TelegramBackupJobs, VaultOperationCredential) work,
  ) async {
    if (_running || !_accepted) return;
    final credential = await showVaultOperationCredential(
      context,
      widget.vault,
    );
    if (credential == null) return;
    try {
      if (mounted) await _runJob((jobs) => work(jobs, credential));
    } finally {
      credential.dispose();
    }
  }

  Future<void> _runJob(Future<void> Function(TelegramBackupJobs) work) async {
    if (_running || !_accepted) return;
    setState(() {
      _running = true;
      _status = null;
    });
    try {
      if (!_bound) {
        await widget.bind();
        _bound = true;
      }
      final directory = await nativeBackupDirectory();
      final jobs = TelegramBackupJobs(
        widget.vault,
        widget.storage,
        topic: widget.topic.ref,
        privateBackupDirectory: directory,
      );
      await work(jobs);
    } on BackupActionException catch (error) {
      if (mounted) {
        setState(
          () => _status = switch (error.code) {
            BackupActionError.remoteConflict =>
              'Die Telegram-Sicherungen haben sich geändert.',
            BackupActionError.localRevisionChanged =>
              'Der lokale Ordnerstand wurde inzwischen geändert.',
            BackupActionError.unknownSnapshot =>
              'Diese Sicherung ist nicht mehr vorhanden.',
            _ => 'Die Ordner-Sicherung konnte nicht abgeschlossen werden.',
          },
        );
      }
    } on Object {
      if (mounted)
        setState(() => _status = 'Die Ordner-Sicherung ist nicht verfügbar.');
    } finally {
      if (mounted) setState(() => _running = false);
    }
  }

  Future<void> _reload(
    TelegramBackupJobs jobs,
    VaultOperationCredential credential,
  ) async {
    final overview = await jobs.overview(credential: credential);
    if (mounted)
      setState(() {
        _history = overview.history;
        _dirty = overview.dirty;
        _baseline = overview.baseline;
      });
  }

  Future<void> _save(
    TelegramBackupJobs jobs,
    VaultOperationCredential credential,
  ) async {
    BackupSaveResult result;
    try {
      result = await jobs.save(credential: credential);
    } on BackupActionException catch (error) {
      final heads = error.history?.graph.heads;
      if (error.code != BackupActionError.remoteConflict ||
          heads == null ||
          !mounted) {
        rethrow;
      }
      final names = heads
          .map((snapshot) => snapshot.id.substring(0, 8))
          .join(', ');
      if (!await _confirm(
        'Ordnerstand als Nachfolger sichern',
        'Die vorhandenen Sicherungsstände ($names) bleiben erhalten. Soll dein aktueller Ordnerstand darauf aufbauen?',
      )) {
        return;
      }
      result = await jobs.save(
        credential: credential,
        acceptedHeads: heads.map((snapshot) => snapshot.id).toSet(),
      );
    }
    if (mounted)
      setState(
        () => _status = result.markedClean
            ? 'Ordnerstand gesichert.'
            : 'Sicherung gespeichert. Neuere lokale Änderungen bleiben ungesichert.',
      );
    try {
      await _reload(jobs, credential);
    } on Object {
      if (mounted) {
        setState(
          () => _status =
              'Sicherung gespeichert. Der Verlauf konnte nicht aktualisiert werden.',
        );
      }
    }
  }

  Future<void> _prepareRecovery(BackupSnapshot snapshot) async {
    if (!await _confirm(
      'Telegram-Recovery vorbereiten',
      'Tevelum speichert eine passwortverschlüsselte Kopie des Tresorschlüssels '
          'im gebundenen Backup-Thema.',
    )) {
      return;
    }
    if (!mounted) return;
    final password = await showLocalVaultPassword(context);
    if (!mounted || password == null) return;
    await _runJob((_) async {
      final recovery = TelegramVaultRecovery(widget.storage, widget.topic.ref);
      final directory = await nativeBackupDirectory();
      Future<void> publish({String? previous}) => recovery.publish(
        vault: widget.vault,
        password: password,
        snapshotId: snapshot.id,
        privateDirectory: directory,
        previousPassword: previous,
      );
      try {
        await publish();
      } on TelegramRecoveryPreviousPasswordRequired {
        if (!mounted) return;
        final previous = await showLocalVaultPassword(
          context,
          title: 'Bisherigen Telegram-Schlüssel entsperren',
        );
        if (previous == null || !mounted) return;
        await publish(previous: previous);
      }
      if (mounted) {
        setState(
          () => _status = 'Der Wiederherstellungsschlüssel wurde verifiziert.',
        );
      }
    });
  }

  Future<void> _load(BackupSnapshot snapshot) => _run((jobs, credential) async {
    if (!await _confirm(
      'Ordnerstand wiederherstellen',
      'Vor dem Austausch wird der aktuelle lokale Ordnerstand verschlüsselt gesichert.',
    )) {
      return;
    }
    try {
      await jobs.load(credential: credential, snapshotId: snapshot.id);
    } on BackupActionException catch (error) {
      final revision = error.revision;
      if (error.code != BackupActionError.dirtyTree ||
          revision == null ||
          !mounted)
        rethrow;
      if (!await _confirm(
        'Ungesicherte Änderungen',
        'Der aktuelle Ordnerstand enthält ungesicherte Änderungen. Soll er nach der lokalen Vorsicherung ersetzt werden?',
      )) {
        return;
      }
      await jobs.load(
        credential: credential,
        snapshotId: snapshot.id,
        confirmedDirtyRevision: revision,
      );
    }
    if (mounted)
      setState(() {
        _dirty = false;
        _baseline = snapshot.id;
        _status = 'Ordnerstand wiederhergestellt.';
      });
  });

  Future<bool> _confirm(String title, String message) async =>
      (await showTelegramGroupDialog<bool>(
        context,
        widget.workspace,
        widget.topic.ref.scope,
        (dialog) => AlertDialog(
          title: Text(title),
          content: Text(message),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialog, false),
              child: const Text('Abbrechen'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialog, true),
              child: const Text('Bestätigen'),
            ),
          ],
        ),
      )) ??
      false;

  @override
  Widget build(BuildContext context) {
    final history = _history;
    final localizations = MaterialLocalizations.of(context);
    final baseline = history?.versions
        .where((snapshot) => snapshot.id == _baseline)
        .firstOrNull;
    String describeDate(DateTime value) {
      final date = value.toLocal();
      return '${localizations.formatMediumDate(date)}, ${localizations.formatTimeOfDay(TimeOfDay.fromDateTime(date))}';
    }

    return PopScope(
      canPop: !_running,
      child: AlertDialog(
        scrollable: true,
        title: const Text('Ordner-Backups'),
        content: SizedBox(
          width: 480,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (_bound)
                Text('Backup-Thema „${widget.topic.name}“')
              else
                CheckboxListTile(
                  value: _accepted,
                  onChanged: _running
                      ? null
                      : (value) => setState(() => _accepted = value == true),
                  title: Text(
                    '„${widget.topic.name}“ als Backup-Thema verwenden',
                  ),
                ),
              if (_running) const LinearProgressIndicator(),
              if (_status case final status?)
                Semantics(liveRegion: true, child: Text(status)),
              if (history != null) ...[
                if (_dirty case final dirty?)
                  Text(
                    dirty
                        ? 'Ungesicherte lokale Änderungen'
                        : 'Lokaler Ordnerstand gesichert',
                  ),
                if (baseline != null)
                  Text(
                    'Lokaler Basisstand vom ${describeDate(baseline.created)}',
                  ),
                if (history.graph.heads.length == 1)
                  TextButton.icon(
                    onPressed: _running || !_accepted || widget.topic.isClosed
                        ? null
                        : () => _prepareRecovery(history.graph.heads.single),
                    icon: const Icon(Icons.key_outlined),
                    label: const Text('Telegram-Recovery vorbereiten'),
                  ),
                if (history.graph.hasConflict)
                  const Text('Mehrere unabhängige Sicherungsstände.'),
                if (history.skipped > 0)
                  Text('${history.skipped} beschädigte Einträge übersprungen.'),
                if (history.versions.isEmpty)
                  const Text('Keine gültigen Sicherungen.'),
                for (final snapshot in history.versions)
                  ListTile(
                    title: Text(
                      'Generation ${snapshot.generation} · ${snapshot.id.substring(0, 8)}',
                    ),
                    subtitle: Text(
                      '${describeDate(snapshot.created)} · Gerät ${snapshot.device.substring(0, 8)}',
                    ),
                    onTap: _running || !_accepted
                        ? null
                        : () => _load(snapshot),
                  ),
              ],
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: _running ? null : () => Navigator.pop(context),
            child: const Text('Schließen'),
          ),
          TextButton(
            onPressed: _running || !_accepted ? null : () => _run(_reload),
            child: const Text('Verlauf laden'),
          ),
          FilledButton(
            onPressed: _running || !_accepted || widget.topic.isClosed
                ? null
                : () => _run(_save),
            child: const Text('Änderungen sichern'),
          ),
        ],
      ),
    );
  }
}
