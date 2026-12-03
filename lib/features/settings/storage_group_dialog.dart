import 'package:flutter/material.dart';

import '../../services/storage_transport.dart';
import '../../services/telegram_workspace.dart';
import 'telegram_group_dialog.dart';

typedef StorageGroupChoice = ({StorageScope? existing});

Future<StorageGroupChoice?> showStorageGroups(
  BuildContext context,
  StorageTransport storage,
  TelegramWorkspace workspace,
  Object authorization, {
  bool offerNewGroup = false,
  Set<StorageScope> excluded = const {},
}) => showTelegramAuthorizationDialog<StorageGroupChoice>(
  context,
  workspace,
  authorization,
  (_) => StorageGroupDialog(
    storage: storage,
    offerNewGroup: offerNewGroup,
    excluded: excluded,
    canConfirm: () =>
        workspace.auth.state.onlineReady &&
        identical(workspace.auth.readyAuthorization, authorization),
  ),
);

class StorageGroupDialog extends StatefulWidget {
  const StorageGroupDialog({
    super.key,
    required this.storage,
    required this.canConfirm,
    this.offerNewGroup = false,
    this.excluded = const {},
  });

  final StorageTransport storage;
  final bool Function() canConfirm;
  final bool offerNewGroup;
  final Set<StorageScope> excluded;

  @override
  State<StorageGroupDialog> createState() => _StorageGroupDialogState();
}

class _StorageGroupDialogState extends State<StorageGroupDialog> {
  final _groups = <StorageGroup>[];
  StorageGroupCursor? _cursor;
  StorageGroup? _detail;
  var _loading = false;
  var _finished = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _next();
  }

  Future<void> _next() async {
    if (_loading || _finished) return;
    await _run(() async {
      final page = await widget.storage.listGroups(cursor: _cursor);
      if (!mounted) return;
      setState(() {
        final known = _groups.map((group) => group.scope).toSet();
        _groups.addAll(
          page.items.where(
            (item) =>
                !widget.excluded.contains(item.scope) && known.add(item.scope),
          ),
        );
        if (page.next != null && page.next == _cursor) {
          _finished = true;
          _error = 'Die Gruppenliste konnte nicht weiter geladen werden.';
        } else {
          _cursor = page.next;
          _finished = _cursor == null;
        }
      });
    });
  }

  Future<void> _inspect(StorageGroup group) => _run(() async {
    final details = await widget.storage.inspectGroup(group.scope);
    if (mounted) setState(() => _detail = details);
  });

  Future<void> _run(Future<void> Function() action) async {
    if (_loading) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      await action();
    } on Object {
      if (mounted)
        setState(
          () => _error = 'Die Gruppeninformationen sind nicht verfügbar.',
        );
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final detail = _detail;
    return AlertDialog(
      scrollable: true,
      title: Text(detail?.title ?? 'Private Telegram-Speichergruppe'),
      content: SizedBox(
        width: 480,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (_loading) const LinearProgressIndicator(),
            if (_error case final error?)
              Padding(
                padding: const EdgeInsets.all(8),
                child: Semantics(liveRegion: true, child: Text(error)),
              ),
            if (detail != null) ...[
              Text(
                'Mitglieder · ${detail.memberCount?.toString() ?? 'Unbekannt'}',
              ),
              Text(
                detail.autoDelete == Duration.zero
                    ? 'Automatisches Löschen deaktiviert'
                    : 'Automatisches Löschen nach ${detail.autoDelete.inHours} Std.',
              ),
              Text(
                detail.canSendDocuments
                    ? 'Dokumente dürfen gesendet werden'
                    : 'Dokumente dürfen nur gelesen werden',
              ),
              Text(
                detail.canManageTopics
                    ? 'Themen dürfen verwaltet werden'
                    : 'Themenverwaltung eingeschränkt',
              ),
              Text(
                detail.canDeleteMessages
                    ? 'Nachrichten dürfen gelöscht werden'
                    : 'Löschen von Nachrichten eingeschränkt',
              ),
            ] else ...[
              if (_groups.isEmpty && _finished)
                const Text('Keine privaten Forengruppen gefunden.'),
              for (final group in _groups)
                ListTile(
                  title: Text(group.title),
                  leading: const Icon(Icons.forum_outlined),
                  onTap: _loading ? null : () => _inspect(group),
                ),
              if (!_finished)
                TextButton(
                  onPressed: _loading ? null : _next,
                  child: const Text('Weitere Gruppen laden'),
                ),
              if (widget.offerNewGroup) ...[
                const SizedBox(height: 12),
                OutlinedButton.icon(
                  onPressed: widget.canConfirm()
                      ? () => Navigator.pop<StorageGroupChoice>(context, (
                          existing: null,
                        ))
                      : null,
                  icon: const Icon(Icons.add_rounded),
                  label: const Text('Neue private Gruppe erstellen'),
                ),
              ],
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Schließen'),
        ),
        if (detail != null)
          TextButton(
            onPressed: () => setState(() => _detail = null),
            child: const Text('Zurück'),
          ),
        if (detail != null)
          FilledButton(
            onPressed: !widget.canConfirm()
                ? null
                : () {
                    if (widget.canConfirm())
                      Navigator.pop<StorageGroupChoice>(context, (
                        existing: detail.scope,
                      ));
                  },
            child: const Text('Auswählen'),
          ),
      ],
    );
  }
}
