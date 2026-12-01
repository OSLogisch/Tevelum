import 'dart:async';

import 'package:flutter/material.dart';
import 'package:tvl_core/tvl_core.dart';

import '../../services/backup_snapshot.dart';
import '../../services/local_vault.dart';
import '../../services/storage_transport.dart';
import '../../services/telegram_vault_recovery.dart';
import '../../services/telegram_workspace.dart';
import '../../services/vault_library.dart';
import '../files/vault_password_dialog.dart';
import 'storage_group_dialog.dart';
import 'telegram_group_dialog.dart';

Future<LocalVault?> showTelegramVaultRecovery(
  BuildContext context,
  TelegramWorkspace workspace,
  VaultLibrary library,
) async {
  final storage = workspace.storage;
  final authorization = workspace.auth.readyAuthorization;
  if (storage == null || authorization == null) return null;
  final scope = await showStorageGroups(
    context,
    storage,
    workspace,
    authorization,
  );
  if (scope == null ||
      !context.mounted ||
      !identical(workspace.auth.readyAuthorization, authorization))
    return null;
  return showTelegramGroupDialog<LocalVault>(
    context,
    workspace,
    scope,
    (_) => _RecoveryDialog(workspace, storage, scope, authorization, library),
  );
}

class _RecoveryDialog extends StatefulWidget {
  const _RecoveryDialog(
    this.workspace,
    this.storage,
    this.scope,
    this.authorization,
    this.library,
  );

  final TelegramWorkspace workspace;
  final StorageTransport storage;
  final StorageScope scope;
  final Object authorization;
  final VaultLibrary library;

  @override
  State<_RecoveryDialog> createState() => _RecoveryDialogState();
}

class _RecoveryDialogState extends State<_RecoveryDialog> {
  final _topics = <StorageTopicRef, StorageTopic>{};
  StorageTopicCursor? _next;
  bool _busy = false;
  String? _error;

  bool get _authorized =>
      mounted &&
      widget.workspace.auth.state.onlineReady &&
      identical(widget.workspace.auth.readyAuthorization, widget.authorization);

  @override
  void initState() {
    super.initState();
    unawaited(_loadTopics());
  }

  Future<void> _loadTopics() => _run(() async {
    final result = await widget.storage.listTopics(widget.scope, cursor: _next);
    if (!_authorized) return;
    if (result.items.any((topic) => topic.ref.scope != widget.scope)) {
      throw const StorageTransportException(StorageTransportProblem.outOfScope);
    }
    setState(() {
      for (final topic in result.items) {
        if (topic.ref.topicId > 0) _topics[topic.ref] = topic;
      }
      _next = result.next == _next ? null : result.next;
    });
  });

  Future<void> _recover(StorageTopic topic) async {
    if (!_authorized || _busy) return;
    final password = await showLocalVaultPassword(context);
    if (password == null || !_authorized) return;
    await _run(() async {
      final service = TelegramVaultRecovery(widget.storage, topic.ref);
      final options = await service.recoveryOptions(password: password);
      if (!_authorized) return;
      final selected =
          options.automatic ?? await _chooseSnapshot(options.candidates);
      if (selected == null || !_authorized) return;
      final material = options.select(selected.id);
      final vault = await service.install(
        widget.library,
        material,
        password: password,
        bind: (vault) {
          if (!_authorized) {
            throw const StorageTransportException(
              StorageTransportProblem.outOfScope,
            );
          }
          return widget.workspace.bindRecoveredVault(
            topic.ref,
            vaultId: vault.id!,
            authorization: widget.authorization,
          );
        },
      );
      if (mounted) Navigator.pop(context, vault);
    });
  }

  Future<BackupSnapshot?> _chooseSnapshot(
    List<BackupSnapshot> candidates,
  ) => showTelegramGroupDialog<BackupSnapshot>(
    context,
    widget.workspace,
    widget.scope,
    (dialog) {
      final format = MaterialLocalizations.of(dialog);
      return AlertDialog(
        title: const Text('Sicherungsstand auswählen'),
        scrollable: true,
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final snapshot in candidates)
              ListTile(
                leading: const Icon(Icons.history),
                title: Text(
                  'Generation ${snapshot.generation} · ${snapshot.id.substring(0, 8)}',
                ),
                subtitle: Text(
                  format.formatMediumDate(snapshot.created.toLocal()),
                ),
                onTap: () => Navigator.pop(dialog, snapshot),
              ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog),
            child: const Text('Abbrechen'),
          ),
        ],
      );
    },
  );

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await action();
    } on StorageTransportException catch (error) {
      if (mounted)
        setState(
          () => _error = switch (error.problem) {
            StorageTransportProblem.notFound =>
              'In diesem Thema fehlt der Wiederherstellungsschlüssel oder das zugehörige Backup.',
            StorageTransportProblem.outOfScope =>
              'Die Anmeldung oder die Zuordnung der Speichergruppe hat sich geändert.',
            _ =>
              'Die Telegram-Wiederherstellung konnte nicht abgeschlossen werden.',
          },
        );
    } on TvlException catch (error) {
      if (mounted)
        setState(
          () => _error = error.code == TvlErrorCode.authenticationFailed
              ? 'Das Passwort passt nicht zum aktuellen Wiederherstellungsschlüssel.'
              : 'Die Integritätsprüfung der Tresorsicherung ist fehlgeschlagen.',
        );
    } on Object {
      if (mounted)
        setState(() => _error = 'Der Tresor konnte nicht eingerichtet werden.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_busy,
    child: AlertDialog(
      title: const Text('Aus Telegram wiederherstellen'),
      scrollable: true,
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Text(
            'Wähle das Thema mit dem vorbereiteten Wiederherstellungsschlüssel.',
          ),
          if (_busy) const LinearProgressIndicator(),
          if (_error case final error?)
            Semantics(liveRegion: true, child: Text(error)),
          if (!_busy && _topics.isEmpty && _error == null)
            const Text('Keine Themen gefunden.'),
          for (final topic in _topics.values)
            ListTile(
              leading: const Icon(Icons.key_outlined),
              title: Text(topic.name),
              onTap: _busy ? null : () => _recover(topic),
            ),
          if (_next != null || (_error != null && _topics.isEmpty))
            TextButton(
              onPressed: _busy ? null : _loadTopics,
              child: Text(_topics.isEmpty ? 'Erneut laden' : 'Weitere Themen'),
            ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.pop(context),
          child: const Text('Schließen'),
        ),
      ],
    ),
  );
}
