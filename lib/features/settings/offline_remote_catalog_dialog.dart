import 'package:flutter/material.dart';
import 'package:tvl_core/tvl_core.dart';

import '../../adapters/sqlite/remote_catalog.dart';
import '../../services/local_vault.dart';
import '../../services/offline_remote_catalog.dart';
import '../../services/storage_transport.dart';
import '../../services/telegram_workspace.dart';
import '../files/vault_operation_dialog.dart';
import 'telegram_group_dialog.dart';

Future<void> showOfflineRemoteCatalog(
  BuildContext context,
  LocalVault vault,
  StorageScope scope, {
  required TelegramWorkspace workspace,
  int? topicId,
}) async {
  if (!workspace.canReadGroup(scope)) return;
  final credential = await showVaultOperationCredential(context, vault);
  if (credential == null) return;
  Future<OfflineRemoteCatalog>? unlock;
  try {
    if (!context.mounted) return;
    await showTelegramGroupDialog(
      context,
      workspace,
      scope,
      (_) => _OfflineRemoteCatalogDialog(
        initialTopic: topicId,
        unlock: () {
          final pending = unlock ??= OfflineRemoteCatalog.unlockUsing(
            vault,
            credential,
            scope,
          );
          credential.dispose();
          return pending;
        },
      ),
    );
  } finally {
    credential.dispose();
  }
}

class _OfflineRemoteCatalogDialog extends StatefulWidget {
  const _OfflineRemoteCatalogDialog({required this.unlock, this.initialTopic});

  final Future<OfflineRemoteCatalog> Function() unlock;
  final int? initialTopic;

  @override
  State<_OfflineRemoteCatalogDialog> createState() =>
      _OfflineRemoteCatalogDialogState();
}

class _OfflineRemoteCatalogDialogState
    extends State<_OfflineRemoteCatalogDialog> {
  OfflineRemoteCatalog? _catalog;
  final _topics = <int>[];
  final _manifests = <CachedRemoteManifest>[];
  int? _topic;
  int? _topicCursor;
  RemoteCatalogCursor? _manifestCursor;
  var _busy = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _topic = widget.initialTopic;
    _initialize();
  }

  @override
  void dispose() {
    _catalog?.close();
    super.dispose();
  }

  Future<void> _initialize() async {
    try {
      final catalog = await widget.unlock();
      if (!mounted) {
        catalog.close();
        return;
      }
      _catalog = catalog;
      if (_topic case final topic?) {
        await _loadManifests(topic);
      } else {
        await _loadTopics();
      }
    } on TvlException catch (error) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = error.code == TvlErrorCode.authenticationFailed
            ? 'Das Tresorpasswort ist falsch.'
            : 'Der gespeicherte Katalog ist nicht verfügbar.';
      });
    } on Object {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = 'Der gespeicherte Katalog ist nicht verfügbar.';
      });
    }
  }

  Future<void> _loadTopics() => _load(() async {
    final page = await _catalog!.topics(after: _topicCursor);
    if (!mounted) return;
    setState(() {
      _topics.addAll(page.items);
      _topicCursor = page.next;
    });
  });

  Future<void> _loadManifests(int topic) => _load(() async {
    final page = await _catalog!.manifests(topic, after: _manifestCursor);
    if (!mounted) return;
    setState(() {
      _manifests.addAll(page.items);
      _manifestCursor = page.next;
    });
  });

  Future<void> _load(Future<void> Function() action) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await action();
    } on Object {
      if (mounted) {
        setState(
          () =>
              _error = 'Der gespeicherte Katalog konnte nicht gelesen werden.',
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _openTopic(int topic) {
    setState(() => _topic = topic);
    _loadManifests(topic);
  }

  void _back() {
    setState(() {
      _topic = null;
      _manifests.clear();
      _manifestCursor = null;
      _error = null;
    });
    if (_topics.isEmpty && _catalog != null) _loadTopics();
  }

  @override
  Widget build(BuildContext context) {
    final topic = _topic;
    final localizations = MaterialLocalizations.of(context);
    return AlertDialog(
      title: Text(topic == null ? 'Offline-Katalog' : 'Thema #$topic'),
      scrollable: true,
      content: SizedBox(
        width: 460,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text('Gespeicherter Stand · Telegram-Stand ungeprüft'),
            if (_busy) const LinearProgressIndicator(),
            if (_error case final error?)
              Semantics(liveRegion: true, child: Text(error)),
            if (topic == null) ...[
              if (_topics.isEmpty && !_busy && _error == null)
                const Text('Keine gespeicherten Themen.'),
              for (final id in _topics)
                ListTile(
                  leading: const Icon(Icons.forum_outlined),
                  title: Text('Thema #$id'),
                  onTap: _busy ? null : () => _openTopic(id),
                ),
              if (_topicCursor != null || (_error != null && _catalog != null))
                TextButton(
                  onPressed: _busy ? null : _loadTopics,
                  child: Text(
                    _error == null ? 'Weitere Themen laden' : 'Erneut laden',
                  ),
                ),
            ] else ...[
              if (_manifests.isEmpty && !_busy && _error == null)
                const Text('Keine gespeicherten Dateien.'),
              for (final row in _manifests)
                ListTile(
                  leading: const Icon(Icons.insert_drive_file_outlined),
                  title: Text(row.metadata.name),
                  subtitle: Text(
                    '${localizations.formatDecimal(row.metadata.size)} Bytes · '
                    '${localizations.formatMediumDate(row.metadata.uploaded.toLocal())}',
                  ),
                ),
              if (_manifestCursor != null || _error != null)
                TextButton(
                  onPressed: _busy ? null : () => _loadManifests(topic),
                  child: Text(
                    _error == null ? 'Weitere Dateien laden' : 'Erneut laden',
                  ),
                ),
            ],
          ],
        ),
      ),
      actions: [
        if (topic != null)
          TextButton(
            onPressed: _busy ? null : _back,
            child: const Text('Zu den Themen'),
          ),
        TextButton(
          onPressed: Navigator.of(context).pop,
          child: const Text('Schließen'),
        ),
      ],
    );
  }
}
