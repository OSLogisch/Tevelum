import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:tvl_core/tvl_core.dart';

import '../../adapters/platform/document_sources.dart';
import '../../app/tevelum_design.dart';
import '../../adapters/platform/windows_disk_space.dart';
import '../../adapters/sqlite/remote_catalog.dart';
import '../../services/local_vault.dart';
import '../../services/provider_archive.dart';
import '../../services/remote_manifest_index.dart';
import '../../services/remote_manifest_updates.dart';
import '../../services/telegram_restore.dart';
import '../../services/telegram_restore_jobs.dart';
import '../../services/telegram_workspace.dart';
import '../../services/windows_verified_export.dart';
import '../../services/storage_transport.dart';
import '../../services/telegram_upload_jobs.dart';
import '../../services/transfer_activity.dart';
import '../../services/upload_coordinator.dart';
import '../files/vault_password_dialog.dart';
import '../transfers/transfer_list.dart';
import 'backup_dialog.dart';
import 'telegram_group_dialog.dart';

Future<void> showTopicFiles(
  BuildContext context,
  StorageTransport storage,
  StorageTopic topic,
  LocalVault? vault, {
  required TelegramWorkspace workspace,
  required bool canSend,
  bool folderView = false,
  required Stream<bool> connectivity,
  required bool backupBound,
  required bool canBindBackup,
  required Future<void> Function(StorageTopicRef) bindBackup,
}) => showTelegramGroupDialog(
  context,
  workspace,
  topic.ref.scope,
  (_) => _TopicFilesDialog(
    storage: storage,
    topic: topic,
    vault: vault,
    workspace: workspace,
    canSend: canSend,
    folderView: folderView,
    connectivity: connectivity,
    backupBound: backupBound,
    canBindBackup: canBindBackup,
    bindBackup: bindBackup,
  ),
);

enum _RemoteFileAction { rename, copy, move, delete }

class _TopicFilesDialog extends StatefulWidget {
  const _TopicFilesDialog({
    required this.storage,
    required this.topic,
    required this.vault,
    required this.workspace,
    required this.canSend,
    required this.folderView,
    required this.connectivity,
    required this.backupBound,
    required this.canBindBackup,
    required this.bindBackup,
  });

  final StorageTransport storage;
  final StorageTopic topic;
  final LocalVault? vault;
  final TelegramWorkspace workspace;
  final bool canSend;
  final bool folderView;
  final Stream<bool> connectivity;
  final bool backupBound;
  final bool canBindBackup;
  final Future<void> Function(StorageTopicRef) bindBackup;

  @override
  State<_TopicFilesDialog> createState() => _TopicFilesState();
}

class _TopicFilesState extends State<_TopicFilesDialog> {
  static final _manifestName = RegExp(r'^[0-9a-f]{32}\.tvlm$');
  static const _cacheReserve = 16 * 1024 * 1024;

  final _files = <StorageDocumentRef, StorageDocument>{};
  int? _cursor;
  RemoteCatalogCursor? _cacheCursor;
  bool _cacheEnd = false;
  bool _showCache = false;
  final _cached = <(String, String), CachedRemoteManifest>{};
  final _rechecked = <StorageDocumentRef, RemoteManifestFile>{};
  int? _manifestCursor;
  var _manifestEnd = false;
  final _logicalFiles = <String, RemoteManifestFile>{};
  final _indexedMessages = <int>{};
  final _invalidated = <int>{};
  late final RemoteManifestUpdates _updates;
  late final StreamSubscription<bool> _connection;
  var _changeSequence = 0;
  var _recheckAll = false;
  var _online = true;
  var _grid = false;
  var _newestFirst = false;
  var _query = '';
  Timer? _refreshTimer;
  VerifiedTelegramRestore? _verified;
  var _exporting = false;
  String? _job;
  String? _status;
  var _busy = false;
  var _finished = false;
  var _uploadInProgress = false;
  var _pauseRequested = false;
  var _restoreInProgress = false;
  var _restoreCancelled = false;
  var _deepScan = false;
  var _rebuilding = false;
  var _pauseRebuild = false;
  var _rebuildStarted = false;
  TelegramCatalogRebuildStep? _rebuildStep;

  bool get _mobile => Platform.isAndroid || Platform.isIOS;

  bool get _canUpload =>
      (Platform.isWindows || _mobile) &&
      _online &&
      widget.canSend &&
      !widget.topic.isClosed &&
      widget.vault != null;

  bool get _canRestore =>
      widget.vault != null &&
      (Platform.isWindows || Platform.isIOS || Platform.isAndroid);

  @override
  void dispose() {
    _refreshTimer?.cancel();
    unawaited(_updates.dispose());
    unawaited(_connection.cancel());
    final verified = _verified;
    if (verified != null && !_exporting) _discard(verified);
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    _updates = RemoteManifestUpdates(
      widget.storage,
      widget.topic.ref,
      isVisible: _hasVisibleMessage,
      onInvalidated: _receiveChanges,
    );
    _connection = widget.connectivity.listen(_setOnline);
    if (widget.folderView) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_loadFolder());
      });
    } else {
      unawaited(_run(_page));
    }
  }

  Future<void> _loadFolder() async {
    if (VaultSessionScope.read(context)?.password == null || !_canRestore) {
      return _run(_page);
    }
    if (!_online) {
      if (!_showCache) await _readCache();
      return;
    }
    final refresh = _recheckAll || _invalidated.isNotEmpty;
    await _inspectPage(refresh: refresh);
  }

  bool _hasVisibleMessage(int id) =>
      _files.containsKey((topic: widget.topic.ref, messageId: id)) ||
      _indexedMessages.contains(id);

  void _setOnline(bool online) {
    if (!mounted || _online == online) return;
    setState(() {
      _online = online;
      _changeSequence++;
      _recheckAll = true;
      _invalidated.clear();
      _rechecked.clear();
    });
    _scheduleRefresh();
  }

  void _receiveChanges(RemoteManifestInvalidation update) {
    if (!mounted) return;
    setState(() {
      _changeSequence++;
      if (!_recheckAll) _invalidated.addAll(update.messageIds);
      if (update.reloadRequired || _invalidated.length > 64) {
        _recheckAll = true;
        _invalidated.clear();
        _rechecked.clear();
      } else {
        for (final id in update.messageIds) {
          _rechecked.remove((topic: widget.topic.ref, messageId: id));
        }
      }
    });
    _scheduleRefresh();
  }

  void _scheduleRefresh() {
    if (!widget.folderView) return;
    _refreshTimer?.cancel();
    _refreshTimer = Timer(const Duration(milliseconds: 500), () {
      if (!mounted) return;
      if (_busy) {
        _scheduleRefresh();
      } else {
        unawaited(_loadFolder());
      }
    });
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _status = null;
    });
    try {
      await action();
    } on ProviderSpaceException {
      if (mounted)
        setState(
          () => _status = 'Im privaten Zwischenspeicher ist zu wenig Platz.',
        );
    } on StorageTransportException catch (error) {
      if (mounted)
        setState(
          () => _status = switch (error.problem) {
            StorageTransportProblem.unavailable =>
              'Telegram ist vorübergehend nicht erreichbar. Versuche es erneut, sobald die Verbindung verfügbar ist.',
            StorageTransportProblem.rateLimited =>
              'Telegram begrenzt die Übertragungen vorübergehend.',
            StorageTransportProblem.forbidden =>
              'Telegram hat die Aktion wegen fehlender Rechte abgewiesen.',
            StorageTransportProblem.outcomeUnknown =>
              'Der Telegram-Stand ist unklar. Lade die Manifeste erneut.',
            _ => 'Die Telegram-Aktion konnte nicht abgeschlossen werden.',
          },
        );
    } on TvlException catch (error) {
      if (mounted) {
        setState(
          () => _status = switch (error.code) {
            TvlErrorCode.authenticationFailed =>
              'Das Tresorpasswort ist falsch oder das Manifest ist beschädigt.',
            TvlErrorCode.conflict =>
              'Der Telegram-Stand hat sich geändert. Lade die Manifeste erneut.',
            TvlErrorCode.missingPart =>
              _deepScan
                  ? 'Mindestens ein benötigtes Fragment wurde in Telegram nicht gefunden.'
                  : 'Mindestens ein Fragment fehlt. Die erweiterte Suche prüft auch umbenannte Dokumente.',
            TvlErrorCode.limitExceeded =>
              'Ein Such- oder Dateilimit wurde erreicht.',
            _ => 'Die Datei konnte nicht vorbereitet werden.',
          },
        );
      }
    } on Object {
      if (mounted)
        setState(() => _status = 'Die Dateioperation ist fehlgeschlagen.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _page() async {
    final page = await widget.storage.listDocuments(
      widget.topic.ref,
      cursor: _cursor,
    );
    if (!mounted) return;
    setState(() {
      for (final item in page.items) {
        if (_manifestName.stringMatch(item.name) == item.name)
          _files[item.ref] = item;
      }
      _finished = page.next == null || page.next == _cursor;
      _cursor = page.next;
    });
  }

  Future<void> _upload({
    String? resume,
    bool loadPending = false,
  }) => _run(() async {
    final vault = widget.vault;
    if (!_canUpload || vault == null) return;
    if (!await vault.exists()) {
      if (mounted)
        setState(() => _status = 'Richte zuerst den lokalen Tresor ein.');
      return;
    }
    final newUpload = resume == null && !loadPending;
    final selected = newUpload && !_mobile ? await openFile() : null;
    final documents = _mobile
        ? await const NativeDocumentSources().pick(multiple: false)
        : const <DocumentSource>[];
    if (!mounted ||
        (_mobile ? documents.isEmpty : newUpload && selected == null)) {
      await _closeDocuments(documents);
      return;
    }
    final TelegramUploadResult result;
    try {
      final password = await showLocalVaultPassword(context);
      if (!mounted || password == null) return;
      final service = TelegramUploadJobs(vault, widget.storage);
      final document = documents.singleOrNull;
      if (loadPending) {
        _markUploadStarted();
        final pending = await service.resumePending(
          password: password,
          topic: widget.topic.ref,
          document: document,
        );
        if (pending == null) {
          if (mounted)
            setState(() => _status = 'Für dieses Thema wartet kein Upload.');
          return;
        }
        result = pending;
        if (mounted) setState(() => _job = pending.fileId);
      } else if (resume != null) {
        _markUploadStarted();
        result = await service.resume(
          password: password,
          topic: widget.topic.ref,
          fileId: resume,
          document: document,
        );
      } else {
        final free = _mobile
            ? await const NativeDocumentSources().availableCacheBytes()
            : windowsAvailableBytes(await vault.directory());
        if (!mounted) return;
        final capacity = min(
          TvlArchive.defaultFragmentBytes,
          free - _cacheReserve,
        );
        if (capacity < 1024) {
          if (mounted)
            setState(
              () => _status = 'Zu wenig Speicher für die Upload-Vorbereitung.',
            );
          return;
        }
        void created(String id) {
          if (mounted) setState(() => _job = id);
        }

        _markUploadStarted();
        result = document == null
            ? await service.start(
                password: password,
                source: selected!.path,
                topic: widget.topic.ref,
                effectiveFragmentBytes: capacity,
                onCreated: created,
              )
            : await service.startDocument(
                password: password,
                document: document,
                topic: widget.topic.ref,
                effectiveFragmentBytes: capacity,
                onCreated: created,
              );
      }
    } finally {
      if (mounted) setState(() => _uploadInProgress = false);
      await _closeDocuments(documents);
    }
    if (!mounted) return;
    if (result.status == UploadResult.done) {
      setState(() {
        _job = null;
        _files.clear();
        _logicalFiles.clear();
        _indexedMessages.clear();
        _manifestCursor = null;
        _manifestEnd = false;
        _cursor = null;
        _finished = false;
      });
      if (widget.folderView) {
        _scheduleRefresh();
      } else {
        await _page();
      }
    }
    if (mounted)
      setState(
        () => _status = switch (result.status) {
          UploadResult.done =>
            'Alle TVL-Dokumente wurden von Telegram bestätigt.',
          UploadResult.waitingRetry =>
            'Telegram verlangt eine Wartezeit. Der Upload bleibt gespeichert.',
          UploadResult.paused => 'Upload pausiert. Du kannst ihn fortsetzen.',
          UploadResult.needsSource =>
            'Die ursprüngliche Quelldatei ist nicht mehr unverändert verfügbar.',
          UploadResult.uncertain =>
            'Die Sendebestätigung fehlt. Beim Fortsetzen wird der Status abgeglichen.',
          UploadResult.conflict =>
            'Ein widersprüchlicher TVL-Stand wurde gefunden.',
          UploadResult.busy => 'Ein Upload ist bereits aktiv.',
        },
      );
  });

  void _markUploadStarted() {
    setState(() {
      _uploadInProgress = true;
      _pauseRequested = false;
    });
  }

  static Future<void> _closeDocuments(List<DocumentSource> sources) async {
    for (final source in sources) {
      try {
        await source.close();
      } on Object {
        // A detached provider already invalidated its process-local lease.
      }
    }
  }

  TelegramRestoreJobs _restoreWorker(LocalVault vault) => TelegramRestoreJobs(
    vault,
    widget.storage,
    availableBytes: Platform.isWindows
        ? () async => windowsAvailableBytes(
            await TelegramRestoreJobs.restoreScratchDirectory(),
          )
        : const NativeDocumentSources().availableCacheBytes,
  );

  Future<void> _readCache() => _run(() async {
    final vault = widget.vault;
    if (vault == null || !await vault.exists() || !mounted) return;
    final password = await showLocalVaultPassword(context);
    if (!mounted || password == null) return;
    final result = await _restoreWorker(vault).cachedPage(
      password: password,
      topic: widget.topic.ref,
      after: _cacheCursor,
      isCancelled: () => !mounted,
    );
    if (mounted)
      setState(() {
        for (final row in result.items) {
          _cached[(row.objectId, row.fingerprint)] = row;
        }
        _cacheCursor = result.next;
        _cacheEnd = result.next == null;
        _showCache = true;
      });
  });

  Future<void> _rebuildCache() => _run(() async {
    final vault = widget.vault;
    if (!_online || vault == null) return;
    final password = await showLocalVaultPassword(context);
    if (!mounted || password == null) return;
    setState(() {
      _rebuilding = true;
      _pauseRebuild = false;
    });
    final restart = _rebuildStep?.completed == true;
    try {
      final result = await _restoreWorker(vault).rebuildCatalog(
        password: password,
        topic: widget.topic.ref,
        restart: restart,
        isCancelled: () => !mounted || _pauseRebuild,
      );
      if (!mounted) return;
      setState(() {
        _rebuildStep = result;
        _rebuildStarted = true;
        _status = result.completed
            ? 'Der Katalogscan ist abgeschlossen.'
            : '${result.scannedPages} Seiten geprüft. Der Scan kann fortgesetzt werden.';
      });
    } on TelegramRestoreCancelled {
      if (mounted)
        setState(() {
          _rebuildStep = null;
          _rebuildStarted = true;
          _status = 'Katalogscan pausiert. Geprüfte Seiten sind gespeichert.';
        });
    } finally {
      if (mounted)
        setState(() {
          _rebuilding = false;
          _cached.clear();
          _rechecked.clear();
          _cacheCursor = null;
          _cacheEnd = false;
          _showCache = false;
        });
    }
  });

  Future<void> _recheckCached(CachedRemoteManifest cached) => _run(() async {
    final vault = widget.vault;
    if (!_online || vault == null) return;
    final password = await showLocalVaultPassword(context);
    if (!mounted || password == null) return;
    final requestedAt = _changeSequence;
    final file = await _restoreWorker(vault).recheckCachedManifest(
      password: password,
      cached: cached,
      isCancelled: () => !mounted,
    );
    if (!mounted) return;
    setState(() {
      if (requestedAt == _changeSequence) _rechecked[cached.ref] = file;
      final key = (cached.objectId, cached.fingerprint);
      if (file.status == RemoteManifestStatus.missing) {
        _cached.remove(key);
        _rechecked.remove(cached.ref);
        _status =
            'Die gespeicherte Nachricht wurde in Telegram nicht gefunden.';
      } else if (file.revisions.singleOrNull case final revision?) {
        _cached.remove(key);
        _cached[(cached.objectId, revision.fingerprint)] = (
          objectId: cached.objectId,
          ref: cached.ref,
          metadata: revision.manifest,
          fingerprint: revision.fingerprint,
        );
      }
    });
  });

  Widget _cachedEntry(CachedRemoteManifest row) {
    final checked = _rechecked[row.ref];
    final revision = checked?.revisions.singleOrNull;
    final subtitle = !_online || checked == null
        ? 'Gespeichert · Telegram-Stand ungeprüft'
        : revision == null
        ? 'Aktuelles Manifest konnte nicht verifiziert werden'
        : 'Manifest geprüft · Fragmente noch ungeprüft';
    return ListTile(
      leading: const Icon(Icons.history),
      title: Text(row.metadata.name),
      subtitle: Text(subtitle),
      trailing: !_online
          ? null
          : IconButton(
              onPressed: _busy ? null : () => _recheckCached(row),
              tooltip: 'Telegram-Stand prüfen',
              icon: const Icon(Icons.refresh),
            ),
      onTap: !_online || _busy || revision == null
          ? null
          : () => _restore(revision.document),
    );
  }

  Future<void> _inspectPage({bool refresh = false}) => _run(() async {
    final vault = widget.vault;
    if (!_canRestore || !_online || vault == null) return;
    if (!await vault.exists()) {
      if (mounted)
        setState(() => _status = 'Richte zuerst den lokalen Tresor ein.');
      return;
    }
    if (!mounted) return;
    final password = await showLocalVaultPassword(context);
    if (!mounted || password == null) return;
    final requestedAt = _changeSequence;
    final page = await _restoreWorker(vault).inspectPage(
      password: password,
      topic: widget.topic.ref,
      cursor: refresh ? null : _manifestCursor,
      isCancelled: () => !mounted,
    );
    if (mounted)
      setState(() {
        if (refresh) {
          _logicalFiles.clear();
          _indexedMessages.clear();
          _files.clear();
          _cursor = null;
          _finished = false;
          if (_changeSequence == requestedAt) {
            _invalidated.clear();
            _recheckAll = false;
          }
        }
        for (final row in page.items) {
          _indexedMessages.add(row.latestCandidate.ref.messageId);
          for (final revision in row.revisions) {
            _indexedMessages.add(revision.document.ref.messageId);
          }
          _logicalFiles.update(
            row.objectId,
            (older) => older.merge(row),
            ifAbsent: () => row,
          );
        }
        _manifestCursor = page.next;
        _manifestEnd = page.next == null;
        if (_logicalFiles.isEmpty && _manifestEnd) {
          _status = 'Dieser Ordner ist leer.';
        }
      });
  });

  Future<void> _restore(StorageDocument document) => _run(() async {
    final vault = widget.vault;
    if (!_canRestore || !_online || vault == null) return;
    if (!await vault.exists()) {
      if (mounted)
        setState(() => _status = 'Richte zuerst den lokalen Tresor ein.');
      return;
    }
    if (!mounted) return;
    final password = await showLocalVaultPassword(context);
    if (!mounted || password == null) return;
    final service = _restoreWorker(vault);
    setState(() {
      _restoreInProgress = true;
      _restoreCancelled = false;
    });
    final VerifiedTelegramRestore verified;
    try {
      verified = await service.restore(
        password: password,
        manifestRef: document.ref,
        deepScan: _deepScan,
        isCancelled: () => !mounted || _restoreCancelled,
      );
    } on TelegramRestoreCancelled {
      if (mounted) setState(() => _status = 'Wiederherstellung abgebrochen.');
      return;
    } on StorageTransportException catch (error) {
      if (error.problem != StorageTransportProblem.unavailable &&
          error.problem != StorageTransportProblem.outcomeUnknown)
        rethrow;
      if (mounted)
        setState(
          () => _status =
              'Die Übertragung wurde unterbrochen. Öffne dieselbe Datei erneut, sobald Telegram erreichbar ist. Gespeicherte Fragmente werden vorher geprüft.',
        );
      return;
    } finally {
      if (mounted) setState(() => _restoreInProgress = false);
    }
    if (!mounted) {
      await _discard(verified);
      return;
    }
    final previous = _verified;
    setState(() {
      _verified = verified;
      _status =
          '„${verified.manifest.name}“ ist verifiziert und bereit zum Export.';
    });
    if (previous != null) await _discard(previous);
  });

  Future<void> _changeManifest(
    RemoteManifestRevision revision, {
    required bool remove,
  }) async {
    final vault = widget.vault;
    if (!_canRestore || !_online || vault == null || _busy) return;
    final name = revision.manifest.name;
    final form = GlobalKey<FormState>();
    String value = name;
    final selected = await showTelegramGroupDialog<String>(
      context,
      widget.workspace,
      widget.topic.ref.scope,
      (dialog) => AlertDialog(
        title: Text(remove ? '„$name“ löschen' : 'Datei umbenennen'),
        content: remove
            ? const Text(
                'Das ausgewählte Manifest wird in Telegram gelöscht. '
                'Die verschlüsselten Fragmente bleiben vorerst vorhanden.',
              )
            : Form(
                key: form,
                child: TextFormField(
                  initialValue: value,
                  autofocus: true,
                  decoration: const InputDecoration(labelText: 'Dateiname'),
                  onChanged: (text) => value = text,
                  validator: (text) {
                    try {
                      TvlManifest.checkName(text ?? '');
                      return null;
                    } on TvlException {
                      return 'Gib einen gültigen Dateinamen ein.';
                    }
                  },
                ),
              ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog),
            child: const Text('Abbrechen'),
          ),
          FilledButton(
            onPressed: () {
              if (remove || form.currentState!.validate()) {
                Navigator.pop(dialog, value);
              }
            },
            child: Text(remove ? 'Löschen' : 'Speichern'),
          ),
        ],
      ),
    );
    if (!mounted || selected == null) return;
    if (!remove && selected == revision.manifest.name) return;
    await _run(() async {
      final password = await showLocalVaultPassword(context);
      if (!mounted || password == null) return;
      final jobs = _restoreWorker(vault);
      final String status;
      if (remove) {
        final result = await jobs.deleteManifest(
          password: password,
          revision: revision,
          confirmed: true,
          isCancelled: () => !mounted,
        );
        status =
            'Manifest gelöscht. Die ${result.retainedFragments} referenzierten Fragmente wurden nicht gelöscht.';
      } else {
        await jobs.renameManifest(
          password: password,
          revision: revision,
          name: selected,
          isCancelled: () => !mounted,
        );
        status = 'Datei umbenannt und Manifest verifiziert.';
      }
      if (mounted) {
        setState(() {
          _logicalFiles.clear();
          _indexedMessages.clear();
          _files.clear();
          _cached.clear();
          _rechecked.clear();
          _showCache = false;
          _cacheCursor = null;
          _cacheEnd = false;
          _manifestCursor = null;
          _manifestEnd = false;
          _cursor = null;
          _finished = false;
          _status = status;
        });
        _scheduleRefresh();
      }
    });
  }

  Future<void> _transferToFolder(
    RemoteManifestRevision revision, {
    required bool move,
  }) async {
    final vault = widget.vault;
    if (vault == null || !_canUpload || _busy) return;
    final destination = await showDialog<StorageTopic>(
      context: context,
      builder: (_) => _CloudDestination(
        storage: widget.storage,
        source: widget.topic.ref,
        move: move,
      ),
    );
    if (!mounted || destination == null) return;
    await _run(() async {
      final password = await showLocalVaultPassword(context);
      if (!mounted || password == null) return;
      final free = _mobile
          ? await const NativeDocumentSources().availableCacheBytes()
          : windowsAvailableBytes(await vault.directory());
      if (!mounted) return;
      final fragmentBytes = min(
        TvlArchive.defaultFragmentBytes,
        free - revision.manifest.size - _cacheReserve,
      );
      if (fragmentBytes < 1024) throw const ProviderSpaceException();
      final jobs = _restoreWorker(vault);
      final verified = await jobs.restore(
        password: password,
        manifestRef: revision.document.ref,
        isCancelled: () => !mounted,
      );
      try {
        if (!mounted) return;
        final result = await TelegramUploadJobs(vault, widget.storage).start(
          password: password,
          source: verified.files.single.path,
          topic: destination.ref,
          effectiveFragmentBytes: fragmentBytes,
        );
        if (!mounted) return;
        if (result.status != UploadResult.done) {
          setState(
            () => _status =
                'Übertragung unterbrochen. Die Quelldatei bleibt erhalten.',
          );
          return;
        }
        if (move) {
          try {
            await jobs.deleteManifest(
              password: password,
              revision: revision,
              confirmed: true,
              isCancelled: () => !mounted,
            );
          } on StorageTransportException {
            if (mounted) {
              setState(
                () => _status =
                    'Kopie erstellt. Die Quelldatei konnte nicht entfernt werden.',
              );
            }
            return;
          }
          if (!mounted) return;
          setState(() => _recheckAll = true);
          _scheduleRefresh();
        }
        setState(() => _status = move ? 'Datei verschoben.' : 'Datei kopiert.');
      } finally {
        await _discard(verified);
      }
    });
  }

  Future<void> _export(VerifiedTelegramRestore verified) => _run(() async {
    _exporting = true;
    try {
      if (Platform.isWindows) {
        final destination = await getDirectoryPath(
          confirmButtonText: 'Zielordner auswählen',
        );
        if (!mounted || destination == null) return;
        await exportVerifiedWindowsFile(
          source: verified.files.single,
          destination: destination,
          name: verified.manifest.name,
        );
      } else if (!await const NativeDocumentSources().export(
        verified.files.map((file) => file.path).toList(),
      )) {
        return;
      }
      TransferActivity.instance.finishExport(
        verified.directory,
        exported: true,
      );
      if (mounted)
        setState(() {
          _verified = null;
          _status = 'Wiederhergestellte Datei exportiert.';
        });
      await _discard(verified);
    } finally {
      _exporting = false;
      if (!mounted) await _discard(verified);
    }
  });

  static Future<void> _discard(VerifiedTelegramRestore result) async {
    if (_canPreview(result)) await _previewImage(result).evict();
    TransferActivity.instance.finishExport(result.directory, exported: false);
    try {
      await result.discard();
    } on Object {
      // The private cache can be reclaimed by the platform.
    }
  }

  static bool _canPreview(VerifiedTelegramRestore result) =>
      result.files.length == 1 &&
      result.manifest.size <= 8 * 1024 * 1024 &&
      (const {
            'image/png',
            'image/jpeg',
            'image/webp',
          }.contains(result.manifest.mime) ||
          RegExp(
            r'\.(png|jpe?g|webp)$',
            caseSensitive: false,
          ).hasMatch(result.manifest.name));

  static ImageProvider _previewImage(VerifiedTelegramRestore result) =>
      ResizeImage(FileImage(result.files.single), width: 900);

  @override
  Widget build(BuildContext context) {
    final localizations = MaterialLocalizations.of(context);
    const extraGiB =
        TelegramRestore.defaultMaxDeepScanExtraBytes ~/ (1024 * 1024 * 1024);
    final files =
        _logicalFiles.values
            .expand((row) => row.revisions.map((revision) => (row, revision)))
            .where(
              (entry) => entry.$2.manifest.name.toLowerCase().contains(_query),
            )
            .toList()
          ..sort(
            (a, b) => _newestFirst
                ? b.$2.manifest.uploaded.compareTo(a.$2.manifest.uploaded)
                : a.$2.manifest.name.toLowerCase().compareTo(
                    b.$2.manifest.name.toLowerCase(),
                  ),
          );
    final fileRows = [
      for (final (row, revision) in files)
        ListTile(
          leading: const TevelumIconBadge(Icons.description_outlined),
          title: Text(
            revision.manifest.name,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
          subtitle: Text(
            _recheckAll ||
                    _invalidated.contains(revision.document.ref.messageId)
                ? 'Neuprüfung erforderlich'
                : row.status == RemoteManifestStatus.conflict
                ? 'Konkurrierende Version · ${localizations.formatMediumDate(revision.manifest.uploaded.toLocal())}'
                : '${revision.manifest.size} Bytes',
          ),
          onTap: _busy || !_online ? null : () => _restore(revision.document),
          trailing: _canRestore && !widget.topic.isClosed
              ? PopupMenuButton<_RemoteFileAction>(
                  enabled: !_busy && _online,
                  tooltip: 'Dateiaktionen',
                  onSelected: (action) => switch (action) {
                    _RemoteFileAction.rename => _changeManifest(
                      revision,
                      remove: false,
                    ),
                    _RemoteFileAction.delete => _changeManifest(
                      revision,
                      remove: true,
                    ),
                    _RemoteFileAction.copy => _transferToFolder(
                      revision,
                      move: false,
                    ),
                    _RemoteFileAction.move => _transferToFolder(
                      revision,
                      move: true,
                    ),
                  },
                  itemBuilder: (_) => [
                    if (!widget.topic.isClosed)
                      const PopupMenuItem(
                        value: _RemoteFileAction.rename,
                        child: Text('Umbenennen'),
                      ),
                    if (_canUpload && widget.folderView) ...[
                      const PopupMenuItem(
                        value: _RemoteFileAction.copy,
                        child: Text('Kopieren'),
                      ),
                      if (row.status != RemoteManifestStatus.conflict)
                        const PopupMenuItem(
                          value: _RemoteFileAction.move,
                          child: Text('Verschieben'),
                        ),
                    ],
                    if (!widget.topic.isClosed)
                      const PopupMenuItem(
                        value: _RemoteFileAction.delete,
                        child: Text('Löschen'),
                      ),
                  ],
                )
              : null,
        ),
    ];
    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (widget.folderView) ...[
          TextField(
            decoration: const InputDecoration(
              prefixIcon: Icon(Icons.search),
              hintText: 'Dateien suchen',
            ),
            onChanged: (value) =>
                setState(() => _query = value.trim().toLowerCase()),
          ),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              IconButton(
                tooltip: _newestFirst
                    ? 'Nach Namen sortieren'
                    : 'Neueste zuerst',
                icon: const Icon(Icons.sort),
                onPressed: () => setState(() => _newestFirst = !_newestFirst),
              ),
              IconButton(
                tooltip: _grid ? 'Listenansicht' : 'Rasteransicht',
                icon: Icon(
                  _grid ? Icons.view_list_outlined : Icons.grid_view_rounded,
                ),
                onPressed: () => setState(() => _grid = !_grid),
              ),
            ],
          ),
        ],
        if (_busy) const LinearProgressIndicator(),
        if (_verified case final verified?) ...[
          if (widget.folderView && _canPreview(verified))
            ClipRRect(
              borderRadius: BorderRadius.circular(16),
              child: Image(
                image: _previewImage(verified),
                height: 200,
                fit: BoxFit.contain,
                excludeFromSemantics: true,
                errorBuilder: (_, _, _) =>
                    const Text('Vorschau nicht verfügbar'),
              ),
            ),
          FilledButton.icon(
            onPressed: _busy ? null : () => _export(verified),
            icon: const Icon(Icons.download_outlined),
            label: const Text('In Dateien sichern'),
          ),
        ],
        if (_status case final status?)
          Semantics(liveRegion: true, child: Text(status)),
        if (!_online)
          Semantics(
            liveRegion: true,
            child: const Text(
              'Telegram ist offline. Gespeicherte Namen sind verfügbar.',
            ),
          )
        else if (_recheckAll || _invalidated.isNotEmpty)
          Semantics(
            liveRegion: true,
            child: const Text('Telegram-Stand erneut prüfen.'),
          ),
        if (_restoreInProgress)
          const TransferList(activeKind: TransferKind.telegramRestore),
        if (_restoreInProgress)
          TextButton.icon(
            onPressed: _restoreCancelled
                ? null
                : () => setState(() => _restoreCancelled = true),
            icon: const Icon(Icons.close),
            label: Text(
              _restoreCancelled
                  ? 'Wiederherstellung wird beendet …'
                  : 'Wiederherstellung abbrechen',
            ),
          ),
        if ((widget.canBindBackup || widget.backupBound) &&
            widget.vault != null)
          OutlinedButton(
            onPressed: _busy || !_online
                ? null
                : () => showTopicBackups(
                    context,
                    widget.storage,
                    widget.topic,
                    widget.vault!,
                    workspace: widget.workspace,
                    alreadyBound: widget.backupBound,
                    bind: () => widget.bindBackup(widget.topic.ref),
                  ),
            child: const Text('Ordner-Backups öffnen'),
          ),
        if (_canUpload)
          FilledButton.icon(
            onPressed: _busy ? null : () => _upload(resume: _job),
            icon: const Icon(Icons.upload_outlined),
            label: Text(_job == null ? 'Hochladen' : 'Upload fortsetzen'),
          ),
        if (_uploadInProgress)
          const TransferList(activeKind: TransferKind.telegramUpload),
        if (_uploadInProgress)
          TextButton.icon(
            onPressed: _pauseRequested
                ? null
                : () {
                    TelegramUploadJobs.requestPause();
                    setState(() => _pauseRequested = true);
                  },
            icon: const Icon(Icons.pause),
            label: Text(
              _pauseRequested
                  ? 'Laufender Schritt wird abgeschlossen …'
                  : 'Upload pausieren',
            ),
          ),
        ExpansionTile(
          tilePadding: EdgeInsets.zero,
          title: const Text('Erweiterte Optionen'),
          children: [
            if (_canUpload && _job == null)
              TextButton(
                onPressed: _busy ? null : () => _upload(loadPending: true),
                child: Text(
                  _mobile
                      ? 'Quelldatei für gespeicherten Upload erneut wählen'
                      : 'Gespeicherten Upload fortsetzen',
                ),
              ),
            if (_canRestore && !_cacheEnd)
              TextButton(
                onPressed: _busy ? null : _readCache,
                child: Text(
                  _showCache
                      ? 'Weitere gespeicherte Namen laden'
                      : 'Gespeicherte Namen öffnen',
                ),
              ),
            if (_canRestore && _online && !_rebuilding)
              TextButton.icon(
                onPressed: _busy ? null : _rebuildCache,
                icon: const Icon(Icons.manage_search),
                label: Text(
                  _rebuildStep?.completed == true
                      ? 'Neuen Katalogscan starten'
                      : _rebuildStarted
                      ? 'Katalogscan fortsetzen'
                      : 'Katalog aufbauen oder fortsetzen',
                ),
              ),
            if (_rebuilding)
              TextButton.icon(
                onPressed: _pauseRebuild
                    ? null
                    : () => setState(() => _pauseRebuild = true),
                icon: const Icon(Icons.pause),
                label: Text(
                  _pauseRebuild
                      ? 'Katalogscan wird beendet …'
                      : 'Katalogscan pausieren',
                ),
              ),
            if (_canRestore && _online)
              CheckboxListTile(
                value: _deepScan,
                onChanged: _busy
                    ? null
                    : (value) => setState(() => _deepScan = value == true),
                contentPadding: EdgeInsets.zero,
                title: const Text('Umbenannte Fragmente mitprüfen'),
                subtitle: const Text(
                  'Die Suche kann bis zu $extraGiB GiB zusätzlich für nicht passende Dokumente herunterladen.',
                ),
              ),
          ],
        ),
        if (_showCache && (_logicalFiles.isEmpty || !_online)) ...[
          if (_cached.isEmpty) const Text('Keine gespeicherten Namen.'),
          for (final row in _cached.values)
            if (row.metadata.name.toLowerCase().contains(_query))
              _cachedEntry(row),
        ],
        if (_canRestore && _online && !_manifestEnd && !_recheckAll)
          TextButton(
            onPressed: _busy ? null : _inspectPage,
            child: Text(
              _logicalFiles.isEmpty ? 'Dateien laden' : 'Weitere Dateien laden',
            ),
          ),
        if (_canRestore &&
            _online &&
            (_logicalFiles.isNotEmpty ||
                _manifestEnd ||
                _recheckAll ||
                _invalidated.isNotEmpty))
          TextButton(
            onPressed: _busy ? null : () => _inspectPage(refresh: true),
            child: const Text('Dateien aktualisieren'),
          ),
        if (_logicalFiles.isNotEmpty && (_online || !_showCache)) ...[
          for (final row in _logicalFiles.values)
            if (row.revisions.isEmpty && _query.isEmpty)
              ListTile(
                title: const Text('Verschlüsseltes Manifest'),
                subtitle: Text(
                  row.status == RemoteManifestStatus.missing
                      ? 'Nachricht fehlt'
                      : 'Manifest nicht verifiziert',
                ),
              ),
          if (_grid)
            LayoutBuilder(
              builder: (context, constraints) {
                final width = (constraints.maxWidth - 8) / 2;
                return Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final row in fileRows)
                      SizedBox(
                        width: width,
                        child: Card(child: row),
                      ),
                  ],
                );
              },
            )
          else
            ...fileRows,
          if (files.isEmpty && _query.isNotEmpty)
            const ListTile(title: Text('Keine Suchergebnisse')),
        ],
        if (_logicalFiles.isEmpty && _files.isEmpty && _finished && !_busy)
          const Text('Keine TVL-Dateien gefunden.'),
        if (_logicalFiles.isEmpty)
          for (final document in _files.values)
            ListTile(
              leading: const TevelumIconBadge(Icons.description_outlined),
              title: const Text('Verschlüsselte Datei'),
              onTap: _busy || !_online || !_canRestore
                  ? null
                  : () => _restore(document),
              subtitle: Text(
                localizations.formatMediumDate(document.sentAt.toLocal()),
              ),
            ),
        if (_online && !_finished && _logicalFiles.isEmpty)
          TextButton(
            onPressed: _busy ? null : () => _run(_page),
            child: const Text('Weitere Dateien laden'),
          ),
      ],
    );
    return PopScope(
      canPop: !_busy,
      child: widget.folderView
          ? Dialog.fullscreen(
              child: Scaffold(
                appBar: AppBar(
                  title: Text(widget.topic.name),
                  leading: IconButton(
                    tooltip: MaterialLocalizations.of(
                      context,
                    ).backButtonTooltip,
                    icon: const BackButtonIcon(),
                    onPressed: _busy ? null : () => Navigator.pop(context),
                  ),
                ),
                body: SafeArea(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.fromLTRB(20, 8, 20, 20),
                    child: content,
                  ),
                ),
              ),
            )
          : AlertDialog(
              scrollable: true,
              title: Text(widget.topic.name),
              content: SizedBox(width: 460, child: content),
              actions: [
                TextButton(
                  onPressed: _busy ? null : () => Navigator.pop(context),
                  child: const Text('Schließen'),
                ),
              ],
            ),
    );
  }
}

class _CloudDestination extends StatefulWidget {
  const _CloudDestination({
    required this.storage,
    required this.source,
    required this.move,
  });

  final StorageTransport storage;
  final StorageTopicRef source;
  final bool move;

  @override
  State<_CloudDestination> createState() => _CloudDestinationState();
}

class _CloudDestinationState extends State<_CloudDestination> {
  final _topics = <StorageTopicRef, StorageTopic>{};
  StorageTopicCursor? _cursor;
  var _more = true;
  var _busy = false;
  var _failed = false;
  StorageTopic? _selected;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    setState(() {
      _busy = true;
      _failed = false;
    });
    try {
      final page = await widget.storage.listTopics(
        widget.source.scope,
        cursor: _cursor,
      );
      if (!mounted) return;
      setState(() {
        for (final topic in page.items) {
          if (topic.ref.scope == widget.source.scope &&
              topic.ref != widget.source &&
              !topic.isClosed &&
              !topic.isHidden) {
            _topics[topic.ref] = topic;
          }
        }
        _more = page.next != null && page.next != _cursor;
        _cursor = page.next;
      });
    } on StorageTransportException {
      if (mounted) setState(() => _failed = true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    scrollable: true,
    title: Text(widget.move ? 'Verschieben nach' : 'Kopieren nach'),
    content: SizedBox(
      width: 360,
      child: Column(
        children: [
          if (_busy) const LinearProgressIndicator(),
          if (_failed) const Text('Cloud-Ordner konnten nicht geladen werden.'),
          if (!_busy && !_failed && !_more && _topics.isEmpty)
            const Text('Keine weiteren Cloud-Ordner verfügbar.'),
          for (final topic in _topics.values)
            ListTile(
              leading: const Icon(Icons.folder_outlined),
              title: Text(topic.name),
              trailing: _selected == topic
                  ? const Icon(Icons.check_rounded)
                  : null,
              selected: _selected == topic,
              onTap: () => setState(() => _selected = topic),
            ),
          if (_more || _failed)
            TextButton(
              onPressed: _busy ? null : _load,
              child: Text(
                _failed ? 'Erneut versuchen' : 'Weitere Ordner laden',
              ),
            ),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: Navigator.of(context).pop,
        child: const Text('Abbrechen'),
      ),
      FilledButton(
        onPressed: _selected == null
            ? null
            : () => Navigator.pop(context, _selected),
        child: Text(widget.move ? 'Verschieben' : 'Kopieren'),
      ),
    ],
  );
}
