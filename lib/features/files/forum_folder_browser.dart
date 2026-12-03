import 'dart:async';

import 'package:flutter/material.dart';

import '../../adapters/telegram/telegram_auth_controller.dart';
import '../../services/forum_folder_session.dart';
import '../../services/forum_folders.dart';
import '../../services/local_catalog.dart';
import '../../services/local_vault.dart';
import '../../services/storage_transport.dart';
import '../../services/telegram_workspace.dart';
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
  State<ForumFolderBrowser> createState() => _ForumFolderBrowserState();
}

class _ForumFolderBrowserState extends State<ForumFolderBrowser> {
  ForumFolderSession? _session;
  late final StreamSubscription<TelegramAuthState> _auth;
  bool _online = false;
  bool _busy = false;
  bool _refreshPending = false;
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
      if (_online) unawaited(_sync());
    });
    if (_online)
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_sync());
      });
  }

  @override
  void dispose() {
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
          unawaited(_sync());
        }
      }
    }
  }

  Future<void> _sync() async {
    if (_busy) {
      _refreshPending = true;
      return;
    }
    await _run(() async {
      final workspace = widget.workspace;
      final scope = await workspace.readGroup();
      final storage = workspace.storage;
      if (!mounted) return;
      if (scope == null || storage == null) {
        if (scope == null) setState(() => _session = null);
        return;
      }
      final current = _session;
      final session = current?.folders.scope == scope
          ? current!
          : ForumFolderSession(storage, scope, widget.catalog, widget.vault);
      final backup = await workspace.readBackupTopic();
      await session.refreshTopics(backup);
      if (!mounted ||
          workspace.auth.state.accountId != scope.accountId ||
          await workspace.readGroup() != scope ||
          !mounted)
        return;
      setState(() {
        _session = session;
        _createUncertain = false;
      });
      await session.refreshMetadata(backup);
    });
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

  Future<void> _open(ForumFolderSession session, StorageTopic topic) =>
      _run(() async {
        final workspace = widget.workspace;
        final storage = session.folders.storage;
        if (!_online) {
          await showOfflineRemoteCatalog(
            context,
            widget.vault,
            topic.ref.scope,
            workspace: workspace,
            topicId: topic.ref.topicId,
          );
          return;
        }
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
        );
      });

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
                  onPressed: _busy || !_online || _createUncertain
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
                onPressed: _busy || !_online ? null : _sync,
              ),
            ],
          ),
        ),
        if (_busy) const LinearProgressIndicator(),
        if (_error case final message?)
          Semantics(liveRegion: true, child: Text(message)),
        if (!visible && !_busy)
          const Text(
            'Wähle in den Einstellungen eine Telegram-Speichergruppe.',
          ),
        if (visible) ...[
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
              trailing: IconButton(
                tooltip: 'Hauptordner anpassen',
                icon: const Icon(Icons.more_horiz),
                onPressed:
                    _busy ||
                        !_online ||
                        !(session.canWrite ||
                            session.group?.canManageTopics == true ||
                            topic.isOwned)
                    ? null
                    : () => _edit(session, topic),
              ),
            ),
        ],
      ],
    );
  }
}
