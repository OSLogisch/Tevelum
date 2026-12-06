import 'dart:async';
import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:tvl_core/tvl_core.dart';

import '../../adapters/telegram/telegram_auth_controller.dart';
import '../../services/forum_folder_session.dart';
import '../../services/forum_archive_operations.dart';
import 'vault_password_dialog.dart';
import '../../services/forum_folders.dart';
import '../../services/local_catalog.dart';
import '../../services/local_vault.dart';
import '../../services/storage_transport.dart';
import '../../services/telegram_workspace.dart';
import '../../services/telegram_restore_jobs.dart';
import '../../services/upload_coordinator.dart';
import '../../services/provider_archive.dart';
import '../settings/topic_files_dialog.dart';
import 'forum_folder_controls.dart';
import 'forum_transfer_dialog.dart';
import '../../adapters/platform/document_sources.dart';
import '../../adapters/platform/windows_disk_space.dart';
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
  bool _reconcilePending = false;
  bool _reconciling = false;
  Future<void>? _syncing;
  DateTime? _lastSync;
  String? _progress;
  Timer? _periodic;
  DateTime? _snapshotAttempt;
  String? _error;
  final _transferProblems = <String, String>{};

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
        if (reset) {
          session.dispose();
          _session = null;
        }
      });
      if (_online) unawaited(sync(reconcile: false));
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(sync(reconcile: false));
    });
    _periodic = Timer.periodic(const Duration(minutes: 5), (_) {
      if (_online) unawaited(sync(reconcile: false));
    });
  }

  @override
  void dispose() {
    _periodic?.cancel();
    _session?.dispose();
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

  Future<void> sync({bool reconcile = false}) {
    if (!mounted) return Future<void>.value();
    final running = _syncing;
    if (running != null) {
      if (reconcile && !_reconciling) _reconcilePending = true;
      return running;
    }
    if (_busy) {
      _refreshPending = true;
      _reconcilePending = _reconcilePending || reconcile;
      return Future<void>.value();
    }
    _reconciling = reconcile || _reconcilePending;
    _reconcilePending = false;
    final run = _sync(reconcile: _reconciling);
    return _syncing = run.whenComplete(() {
      _syncing = null;
      _reconciling = false;
      if (!mounted) return;
      setState(() {});
      if (_reconcilePending) unawaited(sync(reconcile: true));
    });
  }

  Future<void> _sync({required bool reconcile}) async {
    final workspace = widget.workspace;
    ForumFolderSession? runningSession;
    try {
      final scope = await workspace.readGroup();
      if (!mounted) return;
      if (scope == null) {
        setState(() {
          _session?.dispose();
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
      if (!mounted || await workspace.readGroup() != scope || !mounted) {
        if (!identical(current, session)) session.dispose();
        return;
      }
      setState(() {
        if (!identical(current, session)) current?.dispose();
        _session = session;
        _lastSync = previous;
        _progress = storage == null
            ? 'Telegram ist offline.'
            : 'Ordner werden abgeglichen …';
        _error = null;
      });
      if (storage == null) return;
      runningSession = session;
      if (session.rateLimited) {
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
      final restored = await session.bootstrapSnapshot();
      await session.refreshMetadata(backup);
      await session.drainTopics(cancelled: cancelled);
      await session.drainPending(cancelled: cancelled);
      final operations = ForumArchiveOperations(
        session,
        null,
        shouldPause: cancelled,
        availableBytes: Platform.isIOS || Platform.isAndroid
            ? const NativeDocumentSources().availableCacheBytes
            : Platform.isWindows
            ? () async => windowsAvailableBytes(await session.vault.directory())
            : null,
      );
      for (final intent
          in session.folders.pendingTransfers
              .where(session.folders.isQueuedTransfer)
              .toList()) {
        if (cancelled()) return;
        try {
          await operations.resume(
            intent,
            progress: (done, total) {
              if (mounted)
                setState(() => _progress = 'Transfer · ${done + 1} von $total');
            },
          );
          _transferProblems.remove(intent.id);
        } on TvlException catch (error) {
          if (error.code != TvlErrorCode.conflict) rethrow;
          _transferProblems[intent.id!] =
              'Quelle oder Ziel hat sich geändert. Transfer prüfen.';
        } on ProviderSpaceException {
          _transferProblems[intent.id!] = 'Zu wenig Speicher für den Transfer.';
        } on StorageTransportException catch (error) {
          if (error.problem != StorageTransportProblem.outcomeUnknown &&
              error.problem != StorageTransportProblem.forbidden)
            rethrow;
          _transferProblems[intent.id!] =
              error.problem == StorageTransportProblem.forbidden
              ? 'Telegram verweigert den Transfer wegen fehlender Rechte.'
              : 'Telegram-Bestätigung ausstehend. Der Transfer wird geprüft.';
        }
      }
      if (session.pendingUploads.isNotEmpty && !cancelled()) {
        setState(() => _progress = 'Ausstehende Uploads werden abgeglichen …');
        await session.drainUploads(cancelled: cancelled);
      }
      if (cancelled() || await workspace.readGroup() != scope || cancelled())
        return;
      setState(() {});
      final full =
          reconcile ||
          (!restored && previous == null) ||
          (previous != null &&
              DateTime.now().difference(previous) >= const Duration(hours: 6));
      const parallelTopics = 2;
      final jobs = List.generate(
        parallelTopics,
        (_) => TelegramRestoreJobs(widget.vault, storage),
      );
      final topics = session.folders.topicIds
          .where((id) => !session.folders.isSystemTopic(id))
          .toList();
      for (var index = 0; index < topics.length; index += parallelTopics) {
        if (cancelled() || await workspace.readGroup() != scope || cancelled())
          return;
        final end = (index + parallelTopics).clamp(0, topics.length);
        setState(
          () =>
              _progress = 'Dateikatalog ${index + 1}–$end von ${topics.length}',
        );
        var stopped = false;
        Future<void> sync(int i) async {
          try {
            await jobs[i - index].syncTopic(
              catalog: widget.catalog,
              topic: (scope: scope, topicId: topics[i]),
              isCancelled: () => stopped || cancelled(),
              reconcile: full,
            );
          } catch (_) {
            stopped = true;
            rethrow;
          }
        }

        try {
          await Future.wait([for (var i = index; i < end; i++) sync(i)]);
        } on StorageTransportException catch (error) {
          if (!error.downloadInUse) rethrow;
          if (cancelled() ||
              await workspace.readGroup() != scope ||
              cancelled()) {
            return;
          }
          stopped = false;
          // Different topics can reference the same underlying TDLib file.
          for (var i = index; i < end; i++) {
            await sync(i);
          }
        }
      }
      if (cancelled() || await workspace.readGroup() != scope || cancelled())
        return;
      final snapshotAttempt = _snapshotAttempt;
      if (full &&
          (snapshotAttempt == null ||
              DateTime.now().difference(snapshotAttempt) >=
                  const Duration(hours: 6))) {
        await session.maintainSnapshots();
        _snapshotAttempt = DateTime.now();
      }
      if (cancelled() || await workspace.readGroup() != scope || cancelled())
        return;
      final completed = DateTime.now();
      if (full || restored) await widget.catalog.recordSync(scope, completed);
      if (mounted)
        setState(() {
          _lastSync = completed;
          _progress = 'Metadaten abgeglichen';
        });
    } on StorageTransportException catch (error) {
      final delay =
          error.retryAfter ??
          (error.problem == StorageTransportProblem.rateLimited
              ? const Duration(seconds: 30)
              : null);
      if (delay != null && runningSession != null && widget.catalog.isOpen) {
        try {
          await runningSession.delaySync(delay);
        } on Object {
          // Keep the transport error visible even if local storage fails.
        }
      }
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
      _queueEdit(() async {
        final folders = session.view;
        final edit = await showForumFolderEdit(
          context,
          title: topic == null ? 'Neuer Hauptordner' : 'Hauptordner anpassen',
          name: topic?.name ?? '',
          style: topic == null
              ? (icon: 0, color: 0)
              : folders.style(topic.ref.topicId),
          appearance: session.canQueue,
          rename:
              !_online ||
              topic == null ||
              session.group?.canManageTopics == true ||
              topic.isOwned,
        );
        if (edit == null || !mounted || !identical(_session, session)) return;
        if (topic?.name != edit.name) {
          await session.queueTopic(id: topic?.ref.topicId, name: edit.name);
        }
        final id =
            topic?.ref.topicId ??
            session.view.mainFolders
                .singleWhere((entry) => entry.name == edit.name)
                .ref
                .topicId;
        final previous = session.view.style(id);
        if (previous.icon != edit.icon || previous.color != edit.color) {
          await session.queue([
            ForumFolderRecord.appearance(id, edit.icon, edit.color),
          ]);
        }
      });

  Future<void> _open(ForumFolderSession session, StorageTopic topic) async {
    final workspace = widget.workspace;
    final storage = topic.ref.topicId < 0 ? null : workspace.storage;
    await showTopicFiles(
      context,
      storage,
      topic,
      widget.vault,
      workspace: workspace,
      canSend: session.group?.canSendDocuments == true,
      connectivity: storage == null
          ? workspace.auth.states.map((state) => state.onlineReady).distinct()
          : workspace.connectivityFor(storage),
      backupBound: false,
      canBindBackup: false,
      bindBackup: workspace.bindBackupTopic,
      folderSession: session,
      catalog: widget.catalog,
      syncVault: sync,
    );
    if (mounted) setState(() {});
  }

  Future<void> _openTrash(ForumFolderSession session) async {
    final folders = session.view;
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
        final items = await session.catalog.trashFiles(topic.ref, entry.value);
        for (final item in items.entries) {
          if (item.value.name case final name?) {
            names[(entry.key, item.key)] = name;
          }
        }
        entries.removeWhere(
          (item) =>
              item.action == ForumFolderAction.trashFile &&
              item.topic == entry.key &&
              item.purgePhase == 0 &&
              items[item.id]?.deleted == true,
        );
      }
    });
    if (!mounted || !identical(_session, session)) return;
    final selected = await showDialog<({ForumFolderRecord? item, bool purge})>(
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
                    trailing: Wrap(
                      children: [
                        IconButton(
                          tooltip: 'Wiederherstellen',
                          icon: const Icon(Icons.restore),
                          onPressed:
                              !session.canQueue ||
                                  item.purgePhase != 0 ||
                                  (item.action !=
                                          ForumFolderAction.trashTopic &&
                                      folders.isFolderHidden(
                                        item.topic,
                                        item.parent,
                                      ))
                              ? null
                              : () => Navigator.pop(dialog, (
                                  item: item,
                                  purge: false,
                                )),
                        ),
                        IconButton(
                          tooltip: item.purgePhase == 1
                              ? 'Löschung fortsetzen'
                              : 'Endgültig löschen',
                          icon: const Icon(Icons.delete_forever_outlined),
                          onPressed: !_online || !session.canWrite
                              ? null
                              : () => Navigator.pop(dialog, (
                                  item: item,
                                  purge: true,
                                )),
                        ),
                      ],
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
            TextButton(
              onPressed: !_online || !session.canWrite || entries.isEmpty
                  ? null
                  : () => Navigator.pop(dialog, (item: null, purge: true)),
              child: const Text('Papierkorb leeren'),
            ),
          ],
        );
      },
    );
    if (!mounted || selected == null || !identical(_session, session)) return;
    if (!selected.purge) {
      await _queueEdit(() => session.restoreTrash(selected.item!, defer: true));
      return;
    }
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: Text(
          selected.item == null ? 'Papierkorb leeren?' : 'Endgültig löschen?',
        ),
        content: const Text(
          'Die ausgewählten Dateien werden aus Telegram entfernt. Eine Wiederherstellung ist danach nicht möglich.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog, false),
            child: const Text('Abbrechen'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialog, true),
            child: const Text('Endgültig löschen'),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true || !identical(_session, session)) return;
    await _run(() async {
      final password = await showLocalVaultPassword(context);
      if (!mounted || password == null || !identical(_session, session)) return;
      try {
        await ForumArchiveOperations(session, password).purge(
          selected.item == null ? entries : [selected.item!],
          progress: (done, total) {
            if (mounted)
              setState(() => _progress = 'Löschen · ${done + 1} von $total');
          },
        );
      } finally {
        if (mounted) setState(() => _progress = null);
      }
    });
  }

  Future<void> _transferTopic(
    ForumFolderSession session,
    StorageTopic topic,
    bool copy,
  ) async {
    final target = await showForumTransferDestination(
      context,
      session.folders,
      sourceTopic: topic.ref.topicId,
      kind: ForumTransferKind.topic,
      copy: copy,
    );
    if (!mounted || target == null || !identical(_session, session)) return;
    await _queueEdit(
      () => session.queueTransfers(
        sourceTopic: topic.ref.topicId,
        kind: ForumTransferKind.topic,
        sources: const [null],
        target: target,
        copy: copy,
      ),
    );
  }

  Future<void> _operate(
    ForumFolderSession session,
    bool copy,
    Future<void> Function(ForumArchiveOperations, void Function(int, int)) run,
  ) => _run(() async {
    final password = await showLocalVaultPassword(context);
    if (!mounted || password == null || !identical(_session, session)) return;
    try {
      await run(
        ForumArchiveOperations(
          session,
          password,
          availableBytes: Platform.isIOS || Platform.isAndroid
              ? const NativeDocumentSources().availableCacheBytes
              : Platform.isWindows
              ? () async =>
                    windowsAvailableBytes(await session.vault.directory())
              : null,
        ),
        (done, total) {
          if (mounted)
            setState(
              () => _progress =
                  '${copy ? "Kopieren" : "Verschieben"} · ${done + 1} von $total',
            );
        },
      );
      _refreshPending = true;
    } finally {
      if (mounted) setState(() => _progress = null);
    }
  });

  Future<void> _queueEdit(Future<void> Function() edit) => _run(() async {
    await edit();
    if (_online) _refreshPending = true;
  });

  Future<void> _showPending(ForumFolderSession session) async {
    final entries = session.pending;
    final discard = await showDialog<String>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: const Text('Ausstehende Änderungen'),
        scrollable: true,
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final upload in session.pendingUploads)
              ListTile(
                title: Text(upload.name),
                subtitle: Text(switch (upload.status) {
                  UploadResult.needsSource => 'Verschlüsselte Quelle fehlt',
                  UploadResult.conflict =>
                    'Ziel oder Transferstatus hat sich geändert',
                  UploadResult.waitingRetry =>
                    'Telegram verlangt eine Wartezeit',
                  UploadResult.uncertain =>
                    'Sendeausgang ungeklärt. Fragmente werden geprüft.',
                  _ =>
                    upload.cancel ? 'Abbruch vorgemerkt' : 'Upload vorgemerkt',
                }),
                trailing: Wrap(
                  children: [
                    if (upload.status == UploadResult.needsSource)
                      IconButton(
                        tooltip: 'Originalquelle erneut auswählen',
                        icon: const Icon(Icons.file_open_outlined),
                        onPressed: () =>
                            Navigator.pop(dialog, 'source:${upload.id}'),
                      )
                    else if (upload.status != null || upload.cancel)
                      IconButton(
                        tooltip: 'Upload erneut prüfen',
                        icon: const Icon(Icons.refresh),
                        onPressed: () =>
                            Navigator.pop(dialog, 'retry:${upload.id}'),
                      ),
                    IconButton(
                      tooltip: 'Upload sicher abbrechen',
                      icon: const Icon(Icons.cancel_outlined),
                      onPressed: () =>
                          Navigator.pop(dialog, 'upload:${upload.id}'),
                    ),
                  ],
                ),
              ),
            for (final topic in session.pendingTopics)
              ListTile(
                title: Text(topic.name),
                subtitle: Text(switch (topic.status) {
                  ForumChangeStatus.queued =>
                    'Hauptordner wartet auf Synchronisierung',
                  ForumChangeStatus.awaitingConfirmation ||
                  ForumChangeStatus.awaitingRename =>
                    'Telegram-Bestätigung für Hauptordner ausstehend',
                  ForumChangeStatus.conflict =>
                    'Hauptordner wurde in Telegram geändert',
                }),
                trailing:
                    topic.status == ForumChangeStatus.queued ||
                        topic.status == ForumChangeStatus.conflict &&
                            topic.confirmed == null
                    ? IconButton(
                        tooltip: 'Änderung und abhängige Änderungen verwerfen',
                        icon: const Icon(Icons.cancel_outlined),
                        onPressed: () =>
                            Navigator.pop(dialog, 'topic:${topic.id}'),
                      )
                    : null,
              ),
            for (final entry in entries)
              ListTile(
                title: Text(
                  entry.batch.changes
                      .map((change) {
                        final record = change.record;
                        final target = session.view.topic(record.topic)?.name;
                        return switch (record.action) {
                              ForumFolderAction.folder => record.name!,
                              ForumFolderAction.file => 'Datei verschieben',
                              ForumFolderAction.fileName =>
                                'Umbenennen · ${record.fileName.label}',
                              ForumFolderAction.appearance =>
                                'Ordnerdarstellung',
                              ForumFolderAction.transfer =>
                                record.transfer.copy
                                    ? 'Kopieren'
                                    : 'Verschieben',
                              ForumFolderAction.layout => 'Tresoransicht',
                              _ =>
                                record.name == null
                                    ? 'Wiederherstellen'
                                    : 'Papierkorb',
                            } +
                            (target == null ? '' : ' · $target');
                      })
                      .join('\n'),
                ),
                subtitle: Text(switch (entry.status) {
                  ForumChangeStatus.queued => 'Wartet auf Synchronisierung',
                  ForumChangeStatus.awaitingConfirmation ||
                  ForumChangeStatus.awaitingRename =>
                    'Telegram-Bestätigung ausstehend. Kein erneuter Versand.',
                  ForumChangeStatus.conflict =>
                    'Ziel oder Papierkorbstand hat sich geändert. Telegram-Stand behalten oder Änderung nach dem Abgleich neu vornehmen.',
                }),
                trailing: entry.status == ForumChangeStatus.awaitingConfirmation
                    ? null
                    : IconButton(
                        tooltip: 'Diese und nachfolgende Änderungen verwerfen',
                        icon: const Icon(Icons.cancel_outlined),
                        onPressed: () => Navigator.pop(dialog, entry.batch.id),
                      ),
              ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: Navigator.of(dialog).pop,
            child: const Text('Schließen'),
          ),
          if (_online)
            TextButton(
              onPressed: () => Navigator.pop(dialog, ''),
              child: const Text('Abgleichen'),
            ),
        ],
      ),
    );
    if (!mounted || discard == null || !identical(session, _session)) return;
    if (discard.isEmpty) {
      await sync(reconcile: false);
      return;
    }
    await _queueEdit(() async {
      if (discard.startsWith('upload:')) {
        await session.updatePendingUpload(discard.substring(7), cancel: true);
      } else if (discard.startsWith('retry:')) {
        await session.updatePendingUpload(discard.substring(6), cancel: false);
      } else if (discard.startsWith('source:')) {
        final List<DocumentSource> sources;
        if (Platform.isIOS || Platform.isAndroid) {
          sources = await const NativeDocumentSources().pick(multiple: false);
        } else {
          final selected = await openFile();
          sources = selected == null
              ? []
              : [
                  FileDocumentSource(
                    File(selected.path),
                    selected.name,
                    await selected.length(),
                  ),
                ];
        }
        for (final source in sources) {
          try {
            await session.replaceUploadSource(discard.substring(7), source);
          } finally {
            await source.close();
          }
        }
      } else if (discard.startsWith('topic:')) {
        await session.cancelPendingTopic(int.parse(discard.substring(6)));
      } else {
        await session.cancelPending(discard);
      }
    });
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
    final folders = visible ? session.view : null;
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
              if (visible &&
                  session.canQueue &&
                  (!_online || session.group?.canCreateTopics == true))
                IconButton(
                  tooltip: 'Neuer Hauptordner',
                  icon: const Icon(Icons.create_new_folder_outlined),
                  onPressed: _busy || _syncing != null
                      ? null
                      : () => _edit(session),
                ),
              if (visible && session.canQueue)
                IconButton(
                  tooltip: folders!.compact
                      ? 'Ordneransicht vergrößern'
                      : 'Kompakte Ordneransicht',
                  icon: Icon(
                    folders.compact
                        ? Icons.density_medium
                        : Icons.density_small,
                  ),
                  onPressed: _busy || _syncing != null
                      ? null
                      : () => _queueEdit(
                          () => session.queue([
                            ForumFolderRecord.layout(!folders.compact),
                          ]),
                        ),
                ),
              IconButton(
                tooltip: 'Ordner synchronisieren',
                icon: const Icon(Icons.sync),
                onPressed: () => sync(reconcile: true),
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
          if (session.pending.isNotEmpty ||
              session.pendingTopics.isNotEmpty ||
              session.pendingUploads.isNotEmpty)
            ListTile(
              leading: const Icon(Icons.pending_actions_outlined),
              title: Text(
                'Ausstehende Änderungen: ${session.pending.length + session.pendingTopics.length + session.pendingUploads.length}',
              ),
              onTap: () => _showPending(session),
            ),
          ListTile(
            leading: const Icon(Icons.delete_outline),
            title: const Text('Papierkorb'),
            onTap: _busy || _syncing != null ? null : () => _openTrash(session),
          ),
          for (final operation in session.folders.pendingTransfers)
            ListTile(
              leading: const Icon(Icons.sync),
              title: Text(
                operation.transfer.copy
                    ? 'Kopie fortsetzen'
                    : 'Verschieben fortsetzen',
              ),
              subtitle: Text(
                _transferProblems[operation.id] ??
                    folders!.topic(operation.topic)?.name ??
                    'Tresor',
              ),
              onTap: _busy || _syncing != null || !_online || !session.canWrite
                  ? null
                  : () => _operate(
                      session,
                      operation.transfer.copy,
                      (jobs, progress) =>
                          jobs.resume(operation, progress: progress),
                    ),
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
                    (session.canQueue ||
                        session.group?.canManageTopics == true ||
                        topic.isOwned),
                onSelected: (action) {
                  if (action == 'edit') {
                    _edit(session, topic);
                  } else if (action == 'copy' || action == 'move') {
                    _transferTopic(session, topic, action == 'copy');
                  } else {
                    _queueEdit(
                      () => session.trashItems([
                        ForumFolderRecord.trash(
                          ForumFolderAction.trashTopic,
                          topic.ref.topicId,
                          null,
                          null,
                          null,
                        ),
                      ], defer: true),
                    );
                  }
                },
                itemBuilder: (_) => [
                  const PopupMenuItem(value: 'edit', child: Text('Anpassen')),
                  if (session.canQueue) ...[
                    const PopupMenuItem(value: 'copy', child: Text('Kopieren')),
                    const PopupMenuItem(
                      value: 'move',
                      child: Text('Verschieben'),
                    ),
                  ],
                  if (session.canQueue)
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
