import 'package:flutter/material.dart';

import '../../adapters/sqlite/catalog_repository.dart';
import '../../app/tevelum_design.dart';
import '../../adapters/telegram/telegram_auth_controller.dart';
import '../../services/local_catalog.dart';
import '../../services/local_vault.dart';
import '../../services/storage_transport.dart';
import '../../services/telegram_workspace.dart';
import '../settings/offline_remote_catalog_dialog.dart';
import '../settings/topic_files_dialog.dart';
import 'folder_destination_dialog.dart';
import 'gallery_thumbnail.dart';

/// Shows Telegram topic references where they are organized locally.
class VirtualTopics extends StatefulWidget {
  const VirtualTopics({
    super.key,
    required this.catalog,
    required this.vault,
    required this.workspace,
    required this.parent,
    this.onCatalogChanged,
  });

  final LocalCatalog catalog;
  final LocalVault vault;
  final TelegramWorkspace workspace;
  final String? parent;
  final Future<void> Function()? onCatalogChanged;

  @override
  State<VirtualTopics> createState() => _VirtualTopicsState();
}

class _VirtualTopicsState extends State<VirtualTopics> {
  static const _pageSize = 50;
  static const _selectionLimit = 500;
  final _ids = <String>{};
  final _names = <String, StorageTopic>{};
  final _selection = <String>{};
  StorageScope? _scope;
  CatalogCursor? _localCursor;
  StorageTopicCursor? _onlineCursor;
  var _localMore = false;
  var _onlineMore = false;
  var _loaded = false;
  var _expanded = false;
  var _busy = false;
  var _selecting = false;
  String? _message;

  StorageTransport? _storage(StorageScope scope) =>
      widget.workspace.auth.state.accountId == scope.accountId
      ? widget.workspace.storage
      : null;

  Future<void> _run(Future<void> Function() task) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _message = null;
    });
    try {
      await task();
    } on StorageTransportException catch (error) {
      if (!mounted) return;
      setState(
        () => _message = switch (error.problem) {
          StorageTransportProblem.notFound =>
            'Das Telegram-Thema ist nicht verfügbar.',
          _ => 'Telegram-Themen konnten nicht abgerufen werden.',
        },
      );
    } on Object {
      if (mounted) {
        setState(
          () => _message =
              'Die Themen konnten nicht geladen oder verschoben werden.',
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _reload() async {
    final scope = await widget.workspace.readGroup(vaultId: widget.vault.id);
    if (!mounted) return;
    setState(() {
      _scope = scope;
      _loaded = true;
      _ids.clear();
      _names.clear();
      _selection.clear();
      _selecting = false;
      _localCursor = null;
      _onlineCursor = null;
      _localMore = false;
      _onlineMore = false;
    });
    if (scope == null) return;
    await _loadLocal(scope);
    final storage = _storage(scope);
    if (mounted && widget.parent == null && storage != null) {
      await _loadOnline(scope, storage);
    }
  }

  Future<void> _loadLocal(StorageScope scope) async {
    final rows = await widget.catalog.topicsInFolder(
      accountId: scope.accountId,
      chat: '${scope.chatId}',
      parent: widget.parent,
      after: _localCursor,
    );
    if (!mounted) return;
    setState(() {
      _ids.addAll(rows.map((row) => row.id));
      _localCursor = rows.lastOrNull;
      _localMore = rows.length == _pageSize;
    });
  }

  Future<void> _loadOnline(StorageScope scope, StorageTransport storage) async {
    final page = await storage.listTopics(scope, cursor: _onlineCursor);
    if (page.items.length > _pageSize ||
        page.items.any(
          (topic) => topic.ref.scope != scope || topic.ref.topicId <= 0,
        )) {
      throw const StorageTransportException(
        StorageTransportProblem.malformedResponse,
      );
    }
    final placements = page.items.isEmpty
        ? const <String, TopicPlacement>{}
        : await widget.catalog.topicPlacements(
            accountId: scope.accountId,
            chat: '${scope.chatId}',
            topicIds: page.items
                .map((topic) => '${topic.ref.topicId}')
                .toList(),
          );
    if (!mounted) return;
    setState(() {
      for (final topic in page.items) {
        final id = '${topic.ref.topicId}';
        if (placements[id]?.parent == null) {
          _ids.add(id);
          _names[id] = topic;
        }
      }
      _onlineMore = page.next != null && page.next != _onlineCursor;
      _onlineCursor = page.next;
    });
  }

  Future<void> _open(String id) => _run(() async {
    final scope = _scope;
    final topicId = int.tryParse(id);
    if (scope == null ||
        !widget.workspace.canReadGroup(scope) ||
        topicId == null ||
        topicId <= 0)
      return;
    final storage = _storage(scope);
    if (storage == null) {
      await showOfflineRemoteCatalog(
        context,
        widget.vault,
        scope,
        workspace: widget.workspace,
        topicId: topicId,
      );
      return;
    }
    final ref = (scope: scope, topicId: topicId);
    final topic = storage is StorageTopicLookup
        ? await (storage as StorageTopicLookup).inspectTopic(ref)
        : _names[id];
    if (topic == null || topic.ref != ref) {
      throw const StorageTransportException(StorageTransportProblem.notFound);
    }
    final group = await storage.inspectGroup(scope);
    final backup = await widget.workspace.readBackupTopic(
      vaultId: widget.vault.id,
    );
    if (!mounted || !widget.workspace.canReadGroup(scope)) return;
    setState(() => _names[id] = topic);
    var catalogChanged = false;
    final catalog = widget.catalog;
    final vaultId = widget.vault.id;
    bool isCurrent() =>
        mounted &&
        widget.catalog == catalog &&
        widget.workspace.canReadGroup(scope);
    await showTopicFiles(
      context,
      storage,
      topic,
      widget.vault,
      workspace: widget.workspace,
      canSend: group.canSendDocuments,
      connectivity: widget.workspace.connectivityFor(storage),
      backupBound: backup == ref,
      canBindBackup: backup == null && topic.name == '_backend',
      bindBackup: (ref) =>
          widget.workspace.bindBackupTopic(ref, vaultId: widget.vault.id),
      recordCatalogFiles: (rows) async {
        if (!isCurrent() ||
            await widget.workspace.readGroup(vaultId: vaultId) != scope ||
            !isCurrent())
          return;
        if (await catalog.recordTelegramFiles(ref, rows) > 0)
          catalogChanged = true;
      },
      recordVerifiedFile: (documentRef, restored) async {
        if (documentRef.topic != ref || !isCurrent()) return false;
        final manifest = restored.manifest;
        final thumbnail = await galleryThumbnailFromFile(
          manifest,
          restored.files.single,
        );
        try {
          if (!isCurrent() ||
              await widget.workspace.readGroup(vaultId: vaultId) != scope) {
            return false;
          }
          final placements = await catalog.topicPlacements(
            accountId: scope.accountId,
            chat: scope.chatId.toString(),
            topicIds: [id],
          );
          if (!isCurrent()) return false;
          await catalog.putFile(
            manifest,
            parent: placements[id]?.parent,
            thumbnail: thumbnail,
            telegramSource: documentRef,
          );
          catalogChanged = true;
          return thumbnail != null;
        } finally {
          thumbnail?.fillRange(0, thumbnail.length, 0);
        }
      },
      forgetCatalogFile: (documentRef) async {
        if (documentRef.topic != ref) return;
        await catalog.removeTelegramFile(documentRef);
        catalogChanged = true;
      },
    );
    if (mounted && catalogChanged) await widget.onCatalogChanged?.call();
  });

  Future<void> _move() => _run(() async {
    final scope = _scope;
    if (scope == null ||
        !widget.workspace.canReadGroup(scope) ||
        _selection.isEmpty)
      return;
    final target = await showCatalogFolderDestination(context, widget.catalog);
    if (target == null || !mounted || !widget.workspace.canReadGroup(scope)) {
      return;
    }
    await widget.catalog.moveTopics(
      accountId: scope.accountId,
      chat: '${scope.chatId}',
      topicIds: _selection.toList(),
      parent: target.parent,
    );
    if (!mounted) return;
    setState(() {
      if (target.parent != widget.parent) {
        _ids.removeAll(_selection);
        for (final id in _selection) {
          _names.remove(id);
        }
      }
      _selecting = false;
      _selection.clear();
    });
  });

  @override
  Widget build(BuildContext context) => StreamBuilder<TelegramAuthState>(
    stream: widget.workspace.auth.states,
    builder: _buildTopics,
  );

  Widget _buildTopics(
    BuildContext context,
    AsyncSnapshot<TelegramAuthState> _,
  ) {
    final scope = _scope;
    if (scope != null && !widget.workspace.canReadGroup(scope)) {
      return Column(
        children: [
          const ListTile(
            title: Text(
              'Wähle eine Speichergruppe für das aktuelle Telegram-Konto.',
            ),
          ),
          TextButton(
            onPressed: _busy ? null : () => _run(_reload),
            child: const Text('Themen aktualisieren'),
          ),
        ],
      );
    }
    return TevelumPanel(
      child: Column(
        children: [
          Semantics(
            expanded: _expanded,
            child: ListTile(
              leading: const TevelumIconBadge(Icons.forum_outlined),
              title: const Text('Telegram-Themen'),
              trailing: Icon(_expanded ? Icons.expand_less : Icons.expand_more),
              onTap: () {
                setState(() => _expanded = !_expanded);
                if (_expanded && !_loaded) _run(_reload);
              },
            ),
          ),
          if (_expanded) ...[
            if (_busy && !_selecting) const LinearProgressIndicator(),
            if (_message case final message?)
              Semantics(liveRegion: true, child: Text(message)),
            if (!_busy && _message == null && _ids.isEmpty)
              ListTile(
                title: Text(
                  scope == null
                      ? 'Wähle in den Einstellungen eine Telegram-Speichergruppe.'
                      : 'Keine Themen in dieser Ansicht.',
                ),
              ),
            for (final id in _ids)
              if (_selecting)
                CheckboxListTile(
                  value: _selection.contains(id),
                  title: Text(_names[id]?.name ?? 'Thema #$id'),
                  onChanged:
                      _busy ||
                          (_selection.length == _selectionLimit &&
                              !_selection.contains(id))
                      ? null
                      : (value) => setState(() {
                          if (value == true) {
                            _selection.add(id);
                          } else {
                            _selection.remove(id);
                          }
                        }),
                )
              else
                ListTile(
                  leading: const TevelumIconBadge(Icons.forum_outlined),
                  title: Text(_names[id]?.name ?? 'Thema #$id'),
                  onTap: _busy || id == '0' ? null : () => _open(id),
                ),
            if (scope != null && _localMore)
              TextButton(
                onPressed: _busy ? null : () => _run(() => _loadLocal(scope)),
                child: const Text('Weitere gespeicherte Verweise'),
              ),
            if (scope != null && _onlineMore)
              TextButton(
                onPressed: _busy
                    ? null
                    : () => _run(() async {
                        final storage = _storage(scope);
                        if (storage == null) {
                          setState(() => _message = 'Telegram ist offline.');
                        } else {
                          await _loadOnline(scope, storage);
                        }
                      }),
                child: const Text('Weitere Telegram-Themen'),
              ),
            if (_loaded)
              TextButton(
                onPressed: _busy || _selecting ? null : () => _run(_reload),
                child: const Text('Themen aktualisieren'),
              ),
            if (_ids.isNotEmpty)
              Wrap(
                spacing: 8,
                children: [
                  TextButton(
                    onPressed: _busy
                        ? null
                        : () => setState(() {
                            _selecting = !_selecting;
                            _selection.clear();
                          }),
                    child: Text(
                      _selecting ? 'Auswahl beenden' : 'Themen auswählen',
                    ),
                  ),
                  if (_selecting)
                    FilledButton.icon(
                      onPressed: _busy || _selection.isEmpty ? null : _move,
                      icon: const Icon(Icons.drive_file_move_outlined),
                      label: Text('Verschieben (${_selection.length})'),
                    ),
                ],
              ),
          ],
        ],
      ),
    );
  }
}
