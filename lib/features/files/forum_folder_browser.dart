import 'dart:async';

import 'package:flutter/material.dart';

import '../../adapters/telegram/telegram_auth_controller.dart';
import '../../services/forum_folder_session.dart';
import '../../services/forum_folders.dart';
import '../../services/local_catalog.dart';
import '../../services/local_vault.dart';
import '../../services/storage_transport.dart';
import '../../services/telegram_workspace.dart';
import '../../services/telegram_restore_jobs.dart';
import '../settings/offline_remote_catalog_dialog.dart';
import '../settings/topic_files_dialog.dart';
import 'forum_folder_controls.dart';
import 'virtual_topics.dart';

class ForumFolderBrowser extends StatefulWidget {
  const ForumFolderBrowser({
    super.key,
    required this.catalog,
    required this.vault,
    required this.workspace,
  });

  final LocalCatalog catalog;
  final LocalVault vault;
  final TelegramWorkspace workspace;

  @override
  ForumFolderBrowserState createState() => ForumFolderBrowserState();
}

class ForumFolderBrowserState extends State<ForumFolderBrowser> {
  ForumFolderSession? _session;
  late final StreamSubscription<TelegramAuthState> _auth;
  bool _online = false;
  bool _busy = false;
  bool _refreshPending = false;
  Future<void>? _syncing;
  DateTime? _lastSync;
  DateTime? _retryAfter;
  String? _progress;
  Timer? _periodic;
  DateTime? _snapshotAttempt;
  bool _createUncertain = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _online = widget.workspace.auth.state.onlineReady;
    _auth = widget.workspace.auth.states.listen((state) {
      if (!mounted) return;
      final session = _session;
      final reset =
          session != null &&
          (state.step != TelegramAuthStep.ready ||
              state.accountId != session.folders.scope.accountId);
      if (_online == state.onlineReady && !reset) return;
      setState(() {
        _online = state.onlineReady;
        if (reset) _session = null;
      });
      if (_online) unawaited(sync());
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(sync());
    });
    _periodic = Timer.periodic(const Duration(minutes: 5), (_) {
      if (_online) unawaited(sync());
    });
  }

  @override
  void dispose() {
    _periodic?.cancel();
    unawaited(_auth.cancel());
    super.dispose();
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_busy || !mounted) return;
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
            StorageTransportProblem.forbidden =>
              'Telegram verweigert die Aktion wegen fehlender Rechte.',
            StorageTransportProblem.outcomeUnknown =>
              'Telegram hat die Änderung möglicherweise ausgeführt. Prüfe die Ordnerliste nach der Synchronisierung.',
            StorageTransportProblem.rateLimited =>
              'Telegram begrenzt Anfragen vorübergehend.',
            _ =>
              'Die Telegram-Ordner konnten nicht vollständig synchronisiert werden.',
          },
        );
    } on Object {
      if (mounted)
        setState(
          () => _error =
              'Die verschlüsselten Ordnerdaten konnten nicht synchronisiert werden.',
        );
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        if (_refreshPending) {
          _refreshPending = false;
          unawaited(sync());
        }
      }
    }
  }

  Future<void> sync() {
    final running = _syncing;
    if (running != null) return running;
    if (_busy) {
      _refreshPending = true;
      return Future<void>.value();
    }
    final run = _sync();
    return _syncing = run.whenComplete(() {
      _syncing = null;
      if (mounted) setState(() {});
    });
  }

  Future<void> _sync() async {
    final workspace = widget.workspace;
    try {
      final scope = await workspace.readGroup();
      if (!mounted) return;
      if (scope == null) {
        setState(() {
          _session = null;
          _lastSync = null;
        });
        return;
      }
      final storage = workspace.storage;
      final current = _session;
      final session = current?.folders.scope == scope
          ? current!
          : ForumFolderSession(storage, scope, widget.catalog, widget.vault);
      session.folders.updateTransport(storage);
      if (!identical(current, session)) await session.loadLocal();
      final previous = await widget.catalog.lastSync(scope);
      if (!mounted || await workspace.readGroup() != scope || !mounted) return;
      setState(() {
        _session = session;
        _lastSync = previous;
        _createUncertain = false;
        _progress = storage == null
            ? 'Telegram ist offline.'
            : 'Ordner werden abgeglichen …';
        _error = null;
      });
      if (storage == null) return;
      if (_retryAfter?.isAfter(DateTime.now()) == true) {
        setState(() => _progress = 'Telegram begrenzt Anfragen vorübergehend.');
        return;
      }
      bool cancelled() =>
          !mounted ||
          workspace.auth.state.accountId != scope.accountId ||
          !workspace.auth.state.onlineReady;
      final backup = await workspace.readBackupTopic();
      session.metadataReady = false;
      await session.refreshTopics(backup);
      await session.bootstrapSnapshot();
      await session.refreshMetadata(backup);
      if (cancelled() || await workspace.readGroup() != scope || cancelled())
        return;
      setState(() {});
      final jobs = TelegramRestoreJobs(widget.vault, storage);
      final topics = session.folders.topicIds
          .where((id) => !session.folders.isSystemTopic(id))
          .toList();
      for (var index = 0; index < topics.length; index++) {
        if (cancelled() || await workspace.readGroup() != scope || cancelled())
          return;
        setState(
          () => _progress = 'Dateikatalog ${index + 1} von ${topics.length}',
        );
        await jobs.syncTopic(
          catalog: widget.catalog,
          topic: (scope: scope, topicId: topics[index]),
          isCancelled: cancelled,
        );
      }
      if (cancelled() || await workspace.readGroup() != scope || cancelled())
        return;
      final snapshotAttempt = _snapshotAttempt;
      if (snapshotAttempt == null ||
          DateTime.now().difference(snapshotAttempt) >=
              const Duration(hours: 6)) {
        _snapshotAttempt = DateTime.now();
        await session.maintainSnapshots();
      }
      if (cancelled() || await workspace.readGroup() != scope || cancelled())
        return;
      final completed = DateTime.now();
      await widget.catalog.recordSync(scope, completed);
      if (mounted)
        setState(() {
          _lastSync = completed;
          _progress = 'Metadaten abgeglichen';
        });
    } on StorageTransportException catch (error) {
      final delay = error.retryAfter;
      if (delay != null) _retryAfter = DateTime.now().add(delay);
      if (mounted)
        setState(
          () => _progress = delay == null
              ? 'Synchronisierung unterbrochen.'
              : 'Telegram begrenzt Anfragen vorübergehend.',
        );
    } on Object {
      if (mounted) setState(() => _progress = 'Synchronisierung unterbrochen.');
    }
  }

  Future<void> _edit(ForumFolderSession session, [StorageTopic? topic]) =>
      _run(() async {
        final folders = session.folders;
        final edit = await showForumFolderEdit(
          context,
          title: topic == null ? 'Neuer Hauptordner' : 'Hauptordner anpassen',
          name: topic?.name ?? '',
          style: topic == null
              ? (icon: 0, color: 0)
              : folders.style(topic.ref.topicId),
          appearance: session.canWrite,
          rename:
              topic == null ||
              session.group?.canManageTopics == true ||
              topic.isOwned,
        );
        if (edit == null || !mounted || !_online) return;
        StorageTopic updated;
        if (topic == null) {
          try {
            updated = await folders.create(edit.name);
          } on StorageTransportException catch (error) {
            if (error.problem == StorageTransportProblem.unavailable ||
                error.problem == StorageTransportProblem.outcomeUnknown ||
                error.problem == StorageTransportProblem.failed ||
                error.problem == StorageTransportProblem.malformedResponse) {
              _createUncertain = true;
              throw const StorageTransportException(
                StorageTransportProblem.outcomeUnknown,
              );
            }
            rethrow;
          }
        } else {
          if (topic.name != edit.name) await folders.rename(topic, edit.name);
          updated = topic;
        }
        await session.saveLocal();
        final previous = folders.style(updated.ref.topicId);
        if (session.canWrite &&
            (previous.icon != edit.icon || previous.color != edit.color)) {
          await session.publish(
            ForumFolderRecord.appearance(
              updated.ref.topicId,
              edit.icon,
              edit.color,
            ),
          );
        }
      });

  Future<void> _open(ForumFolderSession session, StorageTopic topic) async {
    final workspace = widget.workspace;
    if (!_online) {
      await showOfflineRemoteCatalog(
        context,
        widget.vault,
        topic.ref.scope,
        workspace: workspace,
        topicId: topic.ref.topicId,
        syncVault: sync,
        catalog: widget.catalog,
        folders: session.folders,
      );
      return;
    }
    final storage = session.folders.storage;
    await showTopicFiles(
      context,
      storage,
      topic,
      widget.vault,
      workspace: workspace,
      canSend: session.group?.canSendDocuments == true,
      connectivity: workspace.connectivityFor(storage),
      backupBound: false,
      canBindBackup: false,
      bindBackup: workspace.bindBackupTopic,
      folderSession: session,
      catalog: widget.catalog,
      syncVault: sync,
    );
  }

  Future<void> _openTrash(ForumFolderSession session) async {
    final folders = session.folders;
    final names = <(int, String), String>{};
    final entries = folders.trash.toList()
      ..sort((a, b) => b.deletedAt!.compareTo(a.deletedAt!));
    final pending = <int, Set<String>>{};
    for (final item in entries) {
      if (item.action == ForumFolderAction.trashFile) {
        (pending[item.topic] ??= {}).add(item.id!);
      }
    }
    await _run(() async {
      for (final entry in pending.entries) {
        final topic = folders.topic(entry.key);
        if (topic == null) continue;
        var page = await session.catalog.cachedManifests(topic.ref);
        while (true) {
          for (final row in page.items) {
            if (entry.value.remove(row.objectId)) {
              names[(entry.key, row.objectId)] = row.metadata.name;
            }
          }
          if (entry.value.isEmpty || page.next == null || !mounted) break;
          page = await session.catalog.cachedManifests(
            topic.ref,
            after: page.next,
          );
        }
      }
    });
    if (!mounted || !identical(_session, session)) return;
    final restored = await showDialog<ForumFolderRecord>(
      context: context,
      builder: (dialog) {
        final local = MaterialLocalizations.of(dialog);
        return AlertDialog(
          title: const Text('Papierkorb'),
          scrollable: true,
          content: SizedBox(
            width: 460,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (entries.isEmpty) const Text('Der Papierkorb ist leer.'),
                for (final item in entries)
                  ListTile(
                    leading: Icon(
                      item.action == ForumFolderAction.trashFile
                          ? Icons.insert_drive_file_outlined
                          : Icons.folder_outlined,
                    ),
                    title: Text(switch (item.action) {
                      ForumFolderAction.trashTopic =>
                        folders.topic(item.topic)?.name ?? 'Ordner',
                      ForumFolderAction.trashFolder =>
                        folders.folder(item.topic, item.id!)?.name ?? 'Ordner',
                      _ => names[(item.topic, item.id!)] ?? item.id!,
                    }),
                    subtitle: Text(
                      [
                        if (item.action != ForumFolderAction.trashTopic)
                          folders.folder(item.topic, item.parent ?? '')?.name ??
                              folders.topic(item.topic)?.name ??
                              'Tresor',
                        local.formatMediumDate(item.deletedAt!.toLocal()),
                        if (item.action != ForumFolderAction.trashTopic &&
                            folders.isFolderHidden(item.topic, item.parent))
                          'Zuerst den übergeordneten Ordner wiederherstellen',
                      ].join(' · '),
                    ),
                    trailing: IconButton(
                      tooltip: 'Wiederherstellen',
                      icon: const Icon(Icons.restore),
                      onPressed:
                          !_online ||
                              !session.canWrite ||
                              (item.action != ForumFolderAction.trashTopic &&
                                  folders.isFolderHidden(
                                    item.topic,
                                    item.parent,
                                  ))
                          ? null
                          : () => Navigator.pop(dialog, item),
                    ),
                  ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialog),
              child: const Text('Schließen'),
            ),
          ],
        );
      },
    );
    if (mounted && restored != null && identical(_session, session)) {
      await _run(() => session.restoreTrash(restored));
    }
  }

  @override
  Widget build(BuildContext context) {
    final session = _session;
    if (session == null && !_online) {
      return VirtualTopics(
        catalog: widget.catalog,
        vault: widget.vault,
        workspace: widget.workspace,
        parent: null,
        legacyOnly: true,
        syncVault: sync,
      );
    }
    final visible =
        session != null && widget.workspace.canReadGroup(session.folders.scope);
    final folders = visible ? session.folders : null;
    return Column(
      children: [
        ListTile(
          leading: const Icon(Icons.cloud_outlined),
          title: Text(
            visible
                ? session.group?.title ?? 'Telegram-Tresor'
                : 'Telegram-Tresor',
          ),
          trailing: Wrap(
            children: [
              if (visible && session.group?.canCreateTopics == true)
                IconButton(
                  tooltip: 'Neuer Hauptordner',
                  icon: const Icon(Icons.create_new_folder_outlined),
                  onPressed:
                      _busy || _syncing != null || !_online || _createUncertain
                      ? null
                      : () => _edit(session),
                ),
              if (visible && session.canWrite)
                IconButton(
                  tooltip: folders!.compact
                      ? 'Ordneransicht vergrößern'
                      : 'Kompakte Ordneransicht',
                  icon: Icon(
                    folders.compact
                        ? Icons.density_medium
                        : Icons.density_small,
                  ),
                  onPressed: _busy || !_online
                      ? null
                      : () => _run(
                          () => session.publish(
                            ForumFolderRecord.layout(!folders.compact),
                          ),
                        ),
                ),
              IconButton(
                tooltip: 'Ordner synchronisieren',
                icon: const Icon(Icons.sync),
                onPressed: sync,
              ),
            ],
          ),
        ),
        if (_busy || _syncing != null) const LinearProgressIndicator(),
        if (_progress case final progress?)
          Semantics(liveRegion: true, child: Text(progress)),
        if (_lastSync case final time?)
          Text(
            'Zuletzt erfolgreich: ${MaterialLocalizations.of(context).formatShortDate(time.toLocal())} '
            '${MaterialLocalizations.of(context).formatTimeOfDay(TimeOfDay.fromDateTime(time.toLocal()))}',
          ),
        if (_error case final message?)
          Semantics(liveRegion: true, child: Text(message)),
        if (!visible && !_busy)
          const Text(
            'Wähle in den Einstellungen eine Telegram-Speichergruppe.',
          ),
        if (visible) ...[
          ListTile(
            leading: const Icon(Icons.delete_outline),
            title: const Text('Papierkorb'),
            onTap: _busy || _syncing != null ? null : () => _openTrash(session),
          ),
          if (folders!.root case final root?)
            if (!folders.isSystemTopic(root.ref.topicId))
              ListTile(
                leading: const Icon(Icons.insert_drive_file_outlined),
                title: const Text('Dateien im Tresor'),
                onTap: _busy ? null : () => _open(session, root),
              ),
          for (final topic in folders.mainFolders)
            ListTile(
              key: ValueKey(topic.ref),
              dense: folders.compact,
              leading: forumFolderIcon(
                context,
                folders.style(topic.ref.topicId),
              ),
              title: Text(topic.name),
              onTap: _busy ? null : () => _open(session, topic),
              trailing: PopupMenuButton<String>(
                tooltip: 'Hauptordneraktionen',
                enabled:
                    !_busy &&
                    _syncing == null &&
                    _online &&
                    (session.canWrite ||
                        session.group?.canManageTopics == true ||
                        topic.isOwned),
                onSelected: (action) {
                  if (action == 'edit') {
                    _edit(session, topic);
                  } else {
                    _run(
                      () => session.trashItems([
                        ForumFolderRecord.trash(
                          ForumFolderAction.trashTopic,
                          topic.ref.topicId,
                          null,
                          null,
                          null,
                        ),
                      ]),
                    );
                  }
                },
                itemBuilder: (_) => [
                  const PopupMenuItem(value: 'edit', child: Text('Anpassen')),
                  if (session.canWrite)
                    const PopupMenuItem(
                      value: 'trash',
                      child: Text('In den Papierkorb'),
                    ),
                ],
              ),
            ),
        ],
      ],
    );
  }
}
