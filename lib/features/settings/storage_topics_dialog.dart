import 'package:flutter/material.dart';

import '../../services/local_vault.dart';
import '../../services/storage_transport.dart';
import '../../services/telegram_workspace.dart';
import 'topic_files_dialog.dart';

Future<void> showStorageTopics(
  BuildContext context,
  StorageTransport storage,
  StorageScope group,
  LocalVault? vault,
  TelegramWorkspace workspace,
) => showDialog<void>(
  context: context,
  builder: (_) => _StorageTopicsDialog(
    storage: storage,
    group: group,
    vault: vault,
    workspace: workspace,
  ),
);

class _StorageTopicsDialog extends StatefulWidget {
  const _StorageTopicsDialog({
    required this.storage,
    required this.group,
    required this.vault,
    required this.workspace,
  });

  final StorageTransport storage;
  final StorageScope group;
  final LocalVault? vault;
  final TelegramWorkspace workspace;

  @override
  State<_StorageTopicsDialog> createState() => _StorageTopicsState();
}

class _StorageTopicsState extends State<_StorageTopicsDialog> {
  final _topics = <StorageTopicRef, StorageTopic>{};
  StorageTopicCursor? _cursor;
  StorageGroup? _group;
  String? _error;
  var _loading = false;
  var _end = false;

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
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _reload() => _run(_reset);

  Future<void> _reset() async {
    final group = await widget.storage.inspectGroup(widget.group);
    if (!mounted) return;
    setState(() {
      _group = group;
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
    final selected = await showDialog<String>(
      context: context,
      builder: (dialog) => AlertDialog(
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
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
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
    try {
      final backup = await widget.workspace.readBackupTopic();
      if (!mounted) return;
      await showTopicFiles(
        context,
        widget.storage,
        topic,
        widget.vault,
        canSend: _group?.canSendDocuments == true,
        backupBound: backup == topic.ref,
        canBindBackup: backup == null && topic.name == '_backend',
        bindBackup: widget.workspace.bindBackupTopic,
      );
    } on Object {
      if (mounted)
        setState(() => _error = 'Das Thema konnte nicht geöffnet werden.');
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    scrollable: true,
    title: Text(_group?.title ?? 'Themen'),
    content: SizedBox(
      width: 480,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (_loading) const LinearProgressIndicator(),
          if (_error case final error?)
            Semantics(liveRegion: true, child: Text(error)),
          if (!_loading && _topics.isEmpty && _end)
            const Text('Keine Themen gefunden.'),
          for (final topic in _topics.values)
            ListTile(
              title: Text(topic.name),
              onTap: _loading ? null : () => _openTopic(topic),
              subtitle: topic.isClosed ? const Text('Geschlossen') : null,
              trailing: _group?.canManageTopics == true || topic.isOwned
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
      ),
    ),
    actions: [
      if (_group?.canCreateTopics == true)
        TextButton(
          onPressed: _loading ? null : () => _name(),
          child: const Text('Neues Thema'),
        ),
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Fertig'),
      ),
    ],
  );
}
