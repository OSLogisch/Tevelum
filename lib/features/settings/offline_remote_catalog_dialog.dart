import 'package:flutter/material.dart';
import 'package:tvl_core/tvl_core.dart';

import '../../adapters/sqlite/remote_catalog.dart';
import '../../services/local_vault.dart';
import '../../services/forum_folders.dart';
import '../../services/local_catalog.dart';
import '../../services/storage_transport.dart';
import '../../services/telegram_workspace.dart';
import '../../services/telegram_direct_files.dart';
import '../files/vault_password_dialog.dart';
import 'telegram_group_dialog.dart';

Future<void> showOfflineRemoteCatalog(
  BuildContext context,
  LocalVault vault,
  StorageScope scope, {
  required TelegramWorkspace workspace,
  int? topicId,
  Future<void> Function()? syncVault,
  LocalCatalog? catalog,
  ForumFolders? folders,
}) async {
  if (!workspace.canReadGroup(scope)) return;
  var password = catalog == null ? await showLocalVaultPassword(context) : null;
  if (!context.mounted || (catalog == null && password == null)) return;
  Future<LocalCatalog>? unlock;
  await showTelegramGroupDialog(
    context,
    workspace,
    scope,
    (_) => _OfflineRemoteCatalogDialog(
      initialTopic: topicId,
      catalog: catalog,
      folders: folders,
      scope: scope,
      syncVault: syncVault,
      unlock: catalog == null
          ? () {
              final pending = unlock ??= LocalCatalog.unlock(vault, password!);
              password = null;
              return pending;
            }
          : null,
    ),
  );
}

class _OfflineRemoteCatalogDialog extends StatefulWidget {
  const _OfflineRemoteCatalogDialog({
    required this.unlock,
    required this.scope,
    this.initialTopic,
    this.syncVault,
    this.catalog,
    this.folders,
  });

  final Future<LocalCatalog> Function()? unlock;
  final StorageScope scope;
  final Future<void> Function()? syncVault;
  final LocalCatalog? catalog;
  final ForumFolders? folders;
  final int? initialTopic;

  @override
  State<_OfflineRemoteCatalogDialog> createState() =>
      _OfflineRemoteCatalogDialogState();
}

class _OfflineRemoteCatalogDialogState
    extends State<_OfflineRemoteCatalogDialog> {
  LocalCatalog? _ownedCatalog;
  LocalCatalog get _catalog => widget.catalog ?? _ownedCatalog!;
  ForumFolders? _folders;
  final _topics = <int>[];
  final _manifests = <CachedRemoteManifest>[];
  final _direct = <CachedDirectFile>[];
  int? _directCursor;
  bool _directFinished = false;
  bool _manifestsFinished = false;
  int? _topic;
  final _folderPath = <ForumFolderRecord>[];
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
    _ownedCatalog?.close();
    super.dispose();
  }

  Future<void> _initialize() async {
    try {
      final catalog = await widget.unlock?.call();
      if (!mounted) {
        catalog?.close();
        return;
      }
      _ownedCatalog = catalog;
      _folders = widget.folders;
      if (_folders == null) {
        final state = await _catalog.readForumState(widget.scope);
        if (!mounted) return;
        if (state != null) {
          _folders = ForumFolders(null, widget.scope)..loadState(state);
        }
      }
      if (_topic case final topic?
          when _folders?.isTopicTrashed(topic) != true) {
        await _loadManifests(topic);
      } else {
        _topic = null;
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
    final page = await _catalog.cachedTopics(widget.scope, after: _topicCursor);
    if (!mounted) return;
    setState(() {
      _topics.addAll(page.items);
      _topicCursor = page.next;
    });
  });

  Future<void> _loadManifests(int topic) => _load(() async {
    final ref = (scope: widget.scope, topicId: topic);
    final page = _manifestsFinished
        ? null
        : await _catalog.cachedManifests(ref, after: _manifestCursor);
    final direct = _directFinished
        ? null
        : await _catalog.cachedDirectFiles(ref, after: _directCursor);
    if (!mounted) return;
    setState(() {
      if (page != null) {
        _manifests.addAll(page.items);
        _manifestCursor = page.next;
        _manifestsFinished = page.next == null;
      }
      if (direct != null) {
        _direct.addAll(direct.items);
        _directCursor = direct.next;
        _directFinished = direct.next == null;
      }
    });
  });

  void _resetFiles() {
    _manifests.clear();
    _direct.clear();
    _manifestCursor = null;
    _directCursor = null;
    _directFinished = false;
    _manifestsFinished = false;
  }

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
      _resetFiles();
      _error = null;
    });
    if (_topics.isEmpty && (_ownedCatalog != null || widget.catalog != null))
      _loadTopics();
  }

  @override
  Widget build(BuildContext context) {
    final topic = _topic;
    final folders = _folders;
    final folder = _folderPath.lastOrNull;
    final localizations = MaterialLocalizations.of(context);
    final dialog = AlertDialog(
      title: Text(
        folder?.name ?? (topic == null ? 'Offline-Katalog' : 'Thema #$topic'),
      ),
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
              for (final id in _topics.where(
                (id) => folders?.isTopicTrashed(id) != true,
              ))
                ListTile(
                  leading: const Icon(Icons.forum_outlined),
                  title: Text('Thema #$id'),
                  onTap: _busy ? null : () => _openTopic(id),
                ),
              if (_topicCursor != null ||
                  (_error != null &&
                      (_ownedCatalog != null || widget.catalog != null)))
                TextButton(
                  onPressed: _busy ? null : _loadTopics,
                  child: Text(
                    _error == null ? 'Weitere Themen laden' : 'Erneut laden',
                  ),
                ),
            ] else ...[
              if (_manifests.isEmpty &&
                  _direct.isEmpty &&
                  !_busy &&
                  _error == null)
                const Text('Keine gespeicherten Dateien.'),
              if (folders != null)
                for (final child in folders.children(topic, folder?.id))
                  if (!_folderPath.any((parent) => parent.id == child.id))
                    ListTile(
                      leading: const Icon(Icons.folder_outlined),
                      title: Text(child.name!),
                      onTap: () => setState(() => _folderPath.add(child)),
                    ),
              for (final row in _manifests.where(
                (row) =>
                    folders == null ||
                    (!folders.isFileHidden(topic, row.objectId) &&
                        folders.fileParent(topic, row.objectId) == folder?.id),
              ))
                ListTile(
                  leading: const Icon(Icons.insert_drive_file_outlined),
                  title: Text(row.metadata.name),
                  subtitle: Text(
                    '${localizations.formatDecimal(row.metadata.size)} Bytes · '
                    '${localizations.formatMediumDate(row.metadata.uploaded.toLocal())}',
                  ),
                ),
              for (final row in _direct)
                if (folders == null ||
                    (!folders.isFileHidden(
                          topic,
                          TelegramDirectFiles.id(row.document),
                        ) &&
                        folders.fileParent(
                              topic,
                              TelegramDirectFiles.id(row.document),
                            ) ==
                            folder?.id))
                  ListTile(
                    leading: Icon(switch (row.status) {
                      DirectFileStatus.locked => Icons.lock_outline,
                      DirectFileStatus.damaged => Icons.warning_amber_outlined,
                      _ => switch (row.document.mediaKind) {
                        StorageMediaKind.photo => Icons.image_outlined,
                        StorageMediaKind.video => Icons.movie_outlined,
                        StorageMediaKind.document =>
                          Icons.insert_drive_file_outlined,
                      },
                    }),
                    title: Text(row.document.name),
                    subtitle: Text(
                      [
                        if (row.document.size case final size?)
                          '${localizations.formatDecimal(size)} Bytes',
                        if (row.document.mimeType case final mime?
                            when mime.isNotEmpty)
                          mime,
                        row.status.label,
                      ].join(' · '),
                    ),
                  ),
              if (!_manifestsFinished || !_directFinished || _error != null)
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
        if (_folderPath.isNotEmpty)
          TextButton(
            onPressed: () => setState(_folderPath.removeLast),
            child: const Text('Eine Ebene nach oben'),
          )
        else if (topic != null && widget.initialTopic == null)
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
    if (widget.syncVault == null) return dialog;
    return RefreshIndicator(
      onRefresh: () async {
        await widget.syncVault?.call();
        if (!mounted || _busy) return;
        if (_topic case final topic?) {
          _resetFiles();
          await _loadManifests(topic);
        } else {
          _topics.clear();
          _topicCursor = null;
          await _loadTopics();
        }
      },
      child: ScrollConfiguration(
        behavior: ScrollConfiguration.of(
          context,
        ).copyWith(physics: const AlwaysScrollableScrollPhysics()),
        child: dialog,
      ),
    );
  }
}
