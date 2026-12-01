import 'package:flutter/material.dart';

import '../../services/local_vault.dart';
import '../../services/storage_transport.dart';
import '../../services/telegram_backup_jobs.dart';
import '../../services/telegram_workspace.dart';
import '../files/vault_operation_dialog.dart';
import 'backup_dialog.dart';
import 'telegram_group_dialog.dart';
import 'topic_files_dialog.dart';

Future<void> showStorageTopics(
  BuildContext context,
  StorageTransport storage,
  StorageScope group,
  LocalVault? vault,
  TelegramWorkspace workspace, {
  bool upload = false,
}) => showTelegramGroupDialog(
  context,
  workspace,
  group,
  (_) => StorageTopicsView(
    storage: storage,
    group: group,
    vault: vault,
    workspace: workspace,
    upload: upload,
  ),
);

class StorageTopicsView extends StatefulWidget {
  const StorageTopicsView({
    required this.storage,
    required this.group,
    required this.vault,
    required this.workspace,
    super.key,
    this.upload = false,
    this.embedded = false,
  });

  final StorageTransport storage;
  final StorageScope group;
  final LocalVault? vault;
  final TelegramWorkspace workspace;
  final bool upload;
  final bool embedded;

  @override
  State<StorageTopicsView> createState() => _StorageTopicsState();
}

class _StorageTopicsState extends State<StorageTopicsView> {
  final _topics = <StorageTopicRef, StorageTopic>{};
  StorageTopicCursor? _cursor;
  StorageGroup? _group;
  StorageTopicRef? _backupTopic;
  String? _error;
  var _loading = false;
  var _topicDialogOpen = false;
  var _end = false;
  var _query = '';
  var _descending = false;

  List<StorageTopic> get _visibleTopics {
    final topics = _topics.values
        .where(
          (topic) =>
              (!widget.upload ||
                  (!topic.isClosed &&
                      !topic.isHidden &&
                      topic.name != '_backend' &&
                      topic.ref != _backupTopic)) &&
              topic.name.toLowerCase().contains(_query),
        )
        .toList();
    topics.sort((left, right) {
      final order = left.name.toLowerCase().compareTo(right.name.toLowerCase());
      return _descending ? -order : order;
    });
    return topics;
  }

  @override
  void initState() {
    super.initState();
    _reload();
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_loading) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      await action();
    } on StorageTransportException catch (error) {
      if (mounted) {
        setState(
          () => _error = error.problem == StorageTransportProblem.forbidden
              ? 'Telegram hat diese Aktion wegen fehlender Rechte abgewiesen.'
              : 'Themen konnten nicht geladen oder geändert werden.',
        );
      }
    } on Object {
      if (mounted)
        setState(
          () => _error = 'Die Aktion konnte nicht abgeschlossen werden.',
        );
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _reload() => _run(_reset);

  Future<void> _reset() async {
    final group = await widget.storage.inspectGroup(widget.group);
    final backup = await widget.workspace.readBackupTopic(
      vaultId: widget.vault?.id,
    );
    if (!mounted) return;
    setState(() {
      _group = group;
      _backupTopic = backup;
      _topics.clear();
      _cursor = null;
      _end = false;
    });
    await _page();
  }

  Future<void> _page() async {
    final page = await widget.storage.listTopics(widget.group, cursor: _cursor);
    if (!mounted) return;
    setState(() {
      for (final topic in page.items) {
        _topics[topic.ref] = topic;
      }
      _end = page.next == null || page.next == _cursor;
      _cursor = page.next;
    });
  }

  Future<void> _name([StorageTopic? topic]) async {
    var name = topic?.name ?? '';
    final selected = await showTelegramGroupDialog<String>(
      context,
      widget.workspace,
      widget.group,
      (dialog) => AlertDialog(
        title: Text(topic == null ? 'Neues Thema' : 'Thema umbenennen'),
        content: TextFormField(
          initialValue: name,
          autofocus: true,
          maxLength: 128,
          decoration: const InputDecoration(labelText: 'Themenname'),
          onChanged: (text) => name = text,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog),
            child: const Text('Abbrechen'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialog, name.trim()),
            child: const Text('Speichern'),
          ),
        ],
      ),
    );
    if (!mounted || selected == null || selected.isEmpty) return;
    await _run(() async {
      if (topic == null) {
        await widget.storage.createTopic(widget.group, selected);
      } else {
        await widget.storage.renameTopic(topic.ref, selected);
      }
      await _reset();
    });
  }

  Future<void> _toggle(StorageTopic topic) => _run(() async {
    await widget.storage.setTopicClosed(topic.ref, !topic.isClosed);
    await _reset();
  });

  Future<void> _delete(StorageTopic topic) async {
    final confirmed = await showTelegramGroupDialog<bool>(
      context,
      widget.workspace,
      widget.group,
      (dialog) => AlertDialog(
        title: Text('„${topic.name}“ löschen'),
        content: const Text(
          'Telegram löscht das Thema mit den darin gespeicherten Dokumenten.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog, false),
            child: const Text('Abbrechen'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialog, true),
            child: const Text('Löschen'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await _run(() async {
      await widget.storage.deleteTopic(topic.ref, confirmed: true);
      await _reset();
    });
  }

  Future<void> _openTopic(StorageTopic topic) async {
    if (_topicDialogOpen ||
        (widget.upload && _group?.canSendDocuments != true)) {
      return;
    }
    _topicDialogOpen = true;
    try {
      final backup = await widget.workspace.readBackupTopic(
        vaultId: widget.vault?.id,
      );
      if (!mounted) return;
      await showTopicFiles(
        context,
        widget.storage,
        topic,
        widget.vault,
        workspace: widget.workspace,
        canSend: _group?.canSendDocuments == true,
        startUpload: widget.upload,
        connectivity: widget.workspace.connectivityFor(widget.storage),
        backupBound: backup == topic.ref,
        canBindBackup: backup == null && topic.name == '_backend',
        bindBackup: (ref) =>
            widget.workspace.bindBackupTopic(ref, vaultId: widget.vault?.id),
      );
      if (!mounted) return;
      final updated = await widget.workspace.readBackupTopic(
        vaultId: widget.vault?.id,
      );
      if (mounted) setState(() => _backupTopic = updated);
    } on Object {
      if (mounted)
        setState(() => _error = 'Das Thema konnte nicht geöffnet werden.');
    } finally {
      _topicDialogOpen = false;
    }
  }

  Future<void> _openBoundBackup(StorageTopicRef ref) => _run(() async {
    final storage = widget.storage;
    final vault = widget.vault;
    if (vault == null) return;
    final topic = storage is StorageTopicLookup
        ? await (storage as StorageTopicLookup).inspectTopic(ref)
        : _topics[ref];
    if (topic == null || topic.ref != ref) {
      if (mounted)
        setState(
          () => _error = 'Das gespeicherte Backup-Thema ist nicht verfügbar.',
        );
      return;
    }
    if (!mounted) return;
    await showTopicBackups(
      context,
      storage,
      topic,
      vault,
      workspace: widget.workspace,
      alreadyBound: true,
      bind: () =>
          widget.workspace.bindBackupTopic(ref, vaultId: widget.vault?.id),
    );
  });

  Future<void> _discoverBackups() => _run(() async {
    final vault = widget.vault;
    if (vault == null) return;
    final credential = await showVaultOperationCredential(context, vault);
    if (credential == null) return;
    final BackupDiscoveryResult result;
    try {
      if (!mounted) return;
      result = await TelegramBackupDiscovery(
        vault,
        widget.storage,
        scope: widget.group,
      ).discover(credential: credential);
    } finally {
      credential.dispose();
    }
    if (!mounted) return;
    if (result.candidates.isEmpty) {
      setState(
        () => _error = result.incomplete
            ? 'In den geprüften Themen wurde keine gültige Sicherung gefunden. Die Suche ist unvollständig.'
            : 'Für diesen Tresor wurden keine gültigen Sicherungen gefunden.',
      );
      return;
    }
    final chosen = await showTelegramGroupDialog<StorageTopic>(
      context,
      widget.workspace,
      widget.group,
      (dialog) => AlertDialog(
        title: const Text('Backup-Thema auswählen'),
        scrollable: true,
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (result.incomplete)
              const Text(
                'Weitere Sicherungen können in ungeprüften Themen liegen.',
              ),
            for (final topic in result.candidates)
              ListTile(
                leading: const Icon(Icons.folder_outlined),
                title: Text(topic.name),
                subtitle: Text('Thema #${topic.ref.topicId}'),
                onTap: () => Navigator.pop(dialog, topic),
              ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog),
            child: const Text('Abbrechen'),
          ),
        ],
      ),
    );
    if (chosen == null || !mounted) return;
    await widget.workspace.bindBackupTopic(
      chosen.ref,
      vaultId: widget.vault?.id,
    );
    if (mounted) setState(() => _backupTopic = chosen.ref);
  });

  Future<void> _createBackupTopic() => _run(() async {
    final confirmed = await _confirmBackupAction(
      'Backup-Thema anlegen',
      'Ein neues Thema namens „_backend“ wird in dieser Speichergruppe angelegt und für künftige Ordner-Backups verwendet.',
    );
    if (!confirmed || !mounted) return;
    if (await widget.workspace.readBackupTopic(vaultId: widget.vault?.id) !=
        null) {
      await _reset();
      return;
    }
    final topic = await widget.storage.createTopic(widget.group, '_backend');
    await widget.workspace.bindBackupTopic(
      topic.ref,
      vaultId: widget.vault?.id,
    );
    await _reset();
  });

  Future<void> _forgetBackupTopic(StorageTopicRef ref) => _run(() async {
    final confirmed = await _confirmBackupAction(
      'Backup-Themenbindung lösen',
      'Dieses Gerät gibt die Verknüpfung zum bisherigen Backup-Thema frei. Danach kannst du ein vorhandenes Thema auswählen oder ein neues anlegen.',
    );
    if (!confirmed || !mounted) return;
    await widget.workspace.forgetBackupTopic(ref, vaultId: widget.vault?.id);
    if (mounted) setState(() => _backupTopic = null);
  });

  Future<bool> _confirmBackupAction(String title, String message) async =>
      await showTelegramGroupDialog<bool>(
        context,
        widget.workspace,
        widget.group,
        (dialog) => AlertDialog(
          title: Text(title),
          content: Text(message),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialog),
              child: const Text('Abbrechen'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialog, true),
              child: const Text('Bestätigen'),
            ),
          ],
        ),
      ) ??
      false;

  @override
  Widget build(BuildContext context) {
    final visibleTopics = _visibleTopics;
    final folders = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_group case final group? when widget.embedded)
          Semantics(
            header: true,
            child: Text(
              group.title,
              style: Theme.of(context).textTheme.titleMedium,
            ),
          ),
        if (_loading) const LinearProgressIndicator(),
        if (_error case final error?)
          Semantics(liveRegion: true, child: Text(error)),
        if (widget.upload && _group?.canSendDocuments == false)
          const Text('Dieses Konto darf keine Dateien in die Gruppe senden.'),
        if (!widget.embedded &&
            !widget.upload &&
            widget.vault != null &&
            _group != null) ...[
          if (_backupTopic case final backup?) ...[
            OutlinedButton.icon(
              onPressed: _loading ? null : () => _openBoundBackup(backup),
              icon: const Icon(Icons.settings_backup_restore_outlined),
              label: const Text('Ordner-Backups öffnen'),
            ),
            TextButton(
              onPressed: _loading ? null : () => _forgetBackupTopic(backup),
              child: const Text('Backup-Themenbindung lösen'),
            ),
          ] else ...[
            OutlinedButton.icon(
              onPressed: _loading ? null : _discoverBackups,
              icon: const Icon(Icons.search),
              label: const Text('Vorhandene Backup-Themen suchen'),
            ),
            if (_group?.canCreateTopics == true)
              TextButton(
                onPressed: _loading ? null : _createBackupTopic,
                child: const Text('Backup-Thema anlegen'),
              ),
          ],
        ],
        if (_topics.isNotEmpty)
          Row(
            children: [
              Expanded(
                child: TextField(
                  decoration: const InputDecoration(
                    labelText: 'Geladene Cloud-Ordner suchen',
                    prefixIcon: Icon(Icons.search),
                  ),
                  onChanged: (value) =>
                      setState(() => _query = value.trim().toLowerCase()),
                ),
              ),
              IconButton(
                tooltip: _descending ? 'Name A–Z' : 'Name Z–A',
                icon: const Icon(Icons.sort),
                onPressed: () => setState(() => _descending = !_descending),
              ),
            ],
          ),
        if (!_loading && _end && visibleTopics.isEmpty)
          Text(
            widget.upload
                ? 'Keine verfügbaren Upload-Ziele.'
                : 'Keine Themen gefunden.',
          ),
        for (final topic in visibleTopics)
          ListTile(
            title: Text(topic.name),
            onTap:
                _loading || (widget.upload && _group?.canSendDocuments != true)
                ? null
                : () => _openTopic(topic),
            subtitle: topic.isClosed ? const Text('Geschlossen') : null,
            trailing:
                !widget.upload &&
                    (_group?.canManageTopics == true || topic.isOwned)
                ? PopupMenuButton<String>(
                    enabled: !_loading,
                    tooltip: 'Themenaktionen',
                    onSelected: (action) {
                      switch (action) {
                        case 'rename':
                          _name(topic);
                        case 'toggle':
                          _toggle(topic);
                        case 'delete':
                          _delete(topic);
                      }
                    },
                    itemBuilder: (_) => [
                      const PopupMenuItem(
                        value: 'rename',
                        child: Text('Umbenennen'),
                      ),
                      PopupMenuItem(
                        value: 'toggle',
                        child: Text(topic.isClosed ? 'Öffnen' : 'Schließen'),
                      ),
                      if (!topic.isGeneral)
                        const PopupMenuItem(
                          value: 'delete',
                          child: Text('Löschen'),
                        ),
                    ],
                  )
                : null,
          ),
        if (!_end)
          TextButton(
            onPressed: _loading ? null : () => _run(_page),
            child: const Text('Weitere Themen laden'),
          ),
      ],
    );
    final addFolder = _group?.canCreateTopics == true
        ? TextButton.icon(
            onPressed: _loading ? null : () => _name(),
            icon: const Icon(Icons.create_new_folder_outlined),
            label: const Text('Neues Thema'),
          )
        : null;
    if (widget.embedded) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [folders, ?addFolder],
      );
    }
    return AlertDialog(
      scrollable: true,
      title: Text(
        widget.upload ? 'Upload-Ziel wählen' : _group?.title ?? 'Themen',
      ),
      content: SizedBox(width: 480, child: folders),
      actions: [
        ?addFolder,
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Fertig'),
        ),
      ],
    );
  }
}
