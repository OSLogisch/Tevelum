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
import '../../services/vault_operation_credential.dart';
import '../../services/upload_coordinator.dart';
import '../files/gallery_thumbnail.dart';
import '../files/vault_operation_dialog.dart';
import '../transfers/transfer_list.dart';
import 'backup_dialog.dart';
import 'telegram_group_dialog.dart';

enum _ManifestAction { rename, gallery, delete }

typedef RecordVerifiedFile =
    Future<bool> Function(
      StorageDocumentRef ref,
      VerifiedTelegramRestore restored,
    );

Future<void> showTopicFiles(
  BuildContext context,
  StorageTransport storage,
  StorageTopic topic,
  LocalVault? vault, {
  required TelegramWorkspace workspace,
  required bool canSend,
  bool startUpload = false,
  required Stream<bool> connectivity,
  required bool backupBound,
  required bool canBindBackup,
  required Future<void> Function(StorageTopicRef) bindBackup,
  RecordVerifiedFile? recordVerifiedFile,
  Future<void> Function(List<RemoteManifestFile>)? recordCatalogFiles,
  Future<void> Function(StorageDocumentRef)? forgetCatalogFile,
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
    startUpload: startUpload,
    connectivity: connectivity,
    backupBound: backupBound,
    canBindBackup: canBindBackup,
    bindBackup: bindBackup,
    recordVerifiedFile: recordVerifiedFile,
    recordCatalogFiles: recordCatalogFiles,
    forgetCatalogFile: forgetCatalogFile,
  ),
);

class _TopicFilesDialog extends StatefulWidget {
  const _TopicFilesDialog({
    required this.storage,
    required this.topic,
    required this.vault,
    required this.workspace,
    required this.canSend,
    required this.startUpload,
    required this.connectivity,
    required this.backupBound,
    required this.canBindBackup,
    required this.bindBackup,
    this.recordVerifiedFile,
    this.recordCatalogFiles,
    this.forgetCatalogFile,
  });

  final StorageTransport storage;
  final StorageTopic topic;
  final LocalVault? vault;
  final TelegramWorkspace workspace;
  final bool canSend;
  final bool startUpload;
  final Stream<bool> connectivity;
  final bool backupBound;
  final bool canBindBackup;
  final Future<void> Function(StorageTopicRef) bindBackup;
  final RecordVerifiedFile? recordVerifiedFile;
  final Future<void> Function(List<RemoteManifestFile>)? recordCatalogFiles;
  final Future<void> Function(StorageDocumentRef)? forgetCatalogFile;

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
  final _verified = <VerifiedTelegramRestore>[];
  final _selected = <StorageDocumentRef, RemoteManifestRevision>{};
  bool _selecting = false;

  bool get _selectionCurrent =>
      _selected.isNotEmpty &&
      !_recheckAll &&
      _selected.values.every((revision) {
        final document = revision.document;
        final current =
            _logicalFiles[document.name.substring(0, 32)]?.revisions;
        return !_invalidated.contains(document.ref.messageId) &&
            current?.length == 1 &&
            current!.single.envelopeFingerprint ==
                revision.envelopeFingerprint &&
            current.single.document.ref == document.ref;
      });
  var _exporting = false;
  String? _job;
  String? _status;
  var _busy = false;
  var _finished = false;
  var _uploadInProgress = false;
  var _fileQuery = '';
  var _descendingNames = false;
  var _pauseRequested = false;
  var _restoreInProgress = false;
  var _restoreCancelled = false;
  var _restorePauseRequested = false;
  ({StorageDocument document, int? transferId, bool galleryOnly})?
  _pausedRestore;
  var _deepScan = false;
  var _rebuilding = false;
  var _pauseRebuild = false;
  var _rebuildStarted = false;
  TelegramCatalogRebuildStep? _rebuildStep;

  bool get _mobile => Platform.isAndroid || Platform.isIOS;

  bool _canOfferGallery(
    RemoteManifestFile row,
    RemoteManifestRevision revision,
  ) =>
      widget.recordVerifiedFile != null &&
      row.revisions.length == 1 &&
      !_recheckAll &&
      !_invalidated.contains(revision.document.ref.messageId) &&
      canBuildGalleryThumbnail(
        revision.manifest.name,
        revision.manifest.mime,
        revision.manifest.size,
      );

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
    unawaited(_updates.dispose());
    unawaited(_connection.cancel());
    if (!_exporting) {
      for (final file in _verified) {
        unawaited(_discard(file));
      }
    }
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
    if (widget.startUpload && _canUpload) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_upload());
      });
    } else {
      unawaited(_run(_page));
    }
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

  Future<List<DocumentSource>> _pickUploadSources() async {
    const sources = NativeDocumentSources();
    if (!Platform.isIOS || !await sources.photoPickerAvailable()) {
      return mounted ? sources.pick(multiple: false) : const [];
    }
    if (!mounted) return const [];
    final photos = await showDialog<bool>(
      context: context,
      builder: (dialog) => SimpleDialog(
        title: const Text('Upload-Quelle auswählen'),
        children: [
          ListTile(
            leading: const Icon(Icons.folder_outlined),
            title: const Text('Dateien'),
            onTap: () => Navigator.pop(dialog, false),
          ),
          ListTile(
            leading: const Icon(Icons.photo_library_outlined),
            title: const Text('Fotomediathek'),
            onTap: () => Navigator.pop(dialog, true),
          ),
        ],
      ),
    );
    if (!mounted || photos == null) return const [];
    if (!photos) return sources.pick(multiple: false);
    final photo = await sources.pickPhoto();
    return [if (photo != null) photo];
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
        ? await _pickUploadSources()
        : const <DocumentSource>[];
    if (!mounted ||
        (_mobile ? documents.isEmpty : newUpload && selected == null)) {
      await _closeDocuments(documents);
      return;
    }
    final TelegramUploadResult result;
    VaultOperationCredential? credential;
    try {
      credential = await showVaultOperationCredential(context, vault);
      if (!mounted || credential == null) return;
      final service = TelegramUploadJobs(vault, widget.storage);
      final document = documents.singleOrNull;
      if (loadPending) {
        _markUploadStarted();
        final pending = await service.resumePending(
          credential: credential,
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
          credential: credential,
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
                credential: credential,
                source: selected!.path,
                topic: widget.topic.ref,
                effectiveFragmentBytes: capacity,
                onCreated: created,
              )
            : await service.startDocument(
                credential: credential,
                document: document,
                topic: widget.topic.ref,
                effectiveFragmentBytes: capacity,
                onCreated: created,
              );
      }
    } finally {
      credential?.dispose();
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
      await _page();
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
    await withVaultOperationCredential(context, vault, (credential) async {
      final result = await _restoreWorker(vault).cachedPage(
        credential: credential,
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
  });

  Future<void> _rebuildCache() => _run(() async {
    final vault = widget.vault;
    if (!_online || vault == null) return;
    await withVaultOperationCredential(context, vault, (credential) async {
      setState(() {
        _rebuilding = true;
        _pauseRebuild = false;
      });
      final restart = _rebuildStep?.completed == true;
      try {
        final result = await _restoreWorker(vault).rebuildCatalog(
          credential: credential,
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
  });

  Future<void> _recheckCached(CachedRemoteManifest cached) => _run(() async {
    final vault = widget.vault;
    if (!_online || vault == null) return;
    await withVaultOperationCredential(context, vault, (credential) async {
      final requestedAt = _changeSequence;
      final file = await _restoreWorker(vault).recheckCachedManifest(
        credential: credential,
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
      if (mounted && requestedAt == _changeSequence) {
        if (file.status == RemoteManifestStatus.missing) {
          await _forgetCatalogFile(cached.ref);
        } else {
          await _recordCatalogFiles([file]);
        }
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
    await withVaultOperationCredential(context, vault, (credential) async {
      final requestedAt = _changeSequence;
      final page = await _restoreWorker(vault).inspectPage(
        credential: credential,
        topic: widget.topic.ref,
        cursor: refresh ? null : _manifestCursor,
        isCancelled: () => !mounted,
      );
      if (mounted)
        setState(() {
          if (refresh) {
            _selected.clear();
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
            _status = 'Keine TVL-Manifeste gefunden.';
          }
        });
      if (mounted && requestedAt == _changeSequence) {
        final rows = [
          for (final id in page.items.map((row) => row.objectId).toSet())
            if (_logicalFiles[id] case final row?) row,
        ];
        await _recordCatalogFiles(rows);
      }
    });
  });

  Future<void> _restore(StorageDocument document, {bool galleryOnly = false}) =>
      _restoreMany(
        [document],
        append: _selected.containsKey(document.ref),
        galleryOnly: galleryOnly,
      );

  Future<void> _restoreSelection() => _restoreMany(
    _selected.values.map((revision) => revision.document).toList(),
    append: true,
  );

  Future<void> _restoreMany(
    List<StorageDocument> documents, {
    required bool append,
    bool galleryOnly = false,
  }) => _run(() async {
    final vault = widget.vault;
    if (!_canRestore || !_online || vault == null || documents.isEmpty) return;
    if (!await vault.exists()) {
      if (mounted)
        setState(() => _status = 'Richte zuerst den lokalen Tresor ein.');
      return;
    }
    if (!mounted) return;
    await withVaultOperationCredential(context, vault, (credential) async {
      final service = _restoreWorker(vault);
      setState(() {
        _restoreInProgress = true;
        _restoreCancelled = false;
        _restorePauseRequested = false;
      });
      try {
        for (final document in documents) {
          if (!mounted || _restoreCancelled) return;
          final paused = _pausedRestore;
          final resuming = paused?.document.ref == document.ref;
          if (resuming) setState(() => _pausedRestore = null);
          final VerifiedTelegramRestore verified;
          try {
            verified = await service.restore(
              credential: credential,
              manifestRef: document.ref,
              deepScan: _deepScan,
              isCancelled: () => !mounted || _restoreCancelled,
              isPauseRequested: () => _restorePauseRequested,
              resumeTransferId: resuming ? paused?.transferId : null,
            );
          } on TelegramRestorePaused catch (paused) {
            if (mounted) {
              setState(() {
                _pausedRestore = (
                  document: document,
                  transferId: paused.transferId,
                  galleryOnly: galleryOnly,
                );
                _status = 'Download pausiert.';
              });
            }
            return;
          }
          if (!mounted) {
            await _discard(verified);
            return;
          }
          var added = false;
          try {
            added =
                await widget.recordVerifiedFile?.call(document.ref, verified) ??
                false;
          } on Object {
            // A catalogue entry must not prevent export of verified bytes.
          }
          if (!mounted || galleryOnly) {
            if (added && galleryOnly) {
              TransferActivity.instance.finishExport(
                verified.directory,
                exported: true,
              );
            }
            await _discard(verified);
            if (mounted) {
              setState(
                () => _status = added
                    ? 'Bildvorschau wurde in der Tresorgalerie gespeichert.'
                    : 'Für dieses Bild ist keine Vorschau verfügbar.',
              );
            }
            if (!mounted) return;
            continue;
          }
          final previous = append
              ? const <VerifiedTelegramRestore>[]
              : _verified.toList();
          setState(() {
            if (!append) _verified.clear();
            _verified.add(verified);
            _selected.remove(document.ref);
            _status = _verified.length == 1
                ? '„${verified.manifest.name}“ ist verifiziert und bereit zum Export.'
                : '${_verified.length} Dateien sind verifiziert und bereit zum Export.';
          });
          for (final file in previous) {
            await _discard(file);
          }
        }
      } on TelegramRestoreCancelled {
        if (mounted) setState(() => _status = 'Download abgebrochen.');
      } on StorageTransportException catch (error) {
        if (error.problem != StorageTransportProblem.unavailable &&
            error.problem != StorageTransportProblem.outcomeUnknown)
          rethrow;
        if (mounted) {
          setState(
            () => _status =
                'Download unterbrochen. Beim Fortsetzen werden gespeicherte Fragmente geprüft.',
          );
        }
      } finally {
        if (mounted) setState(() => _restoreInProgress = false);
      }
    });
  });

  Future<void> _deleteSelection() async {
    if (_busy ||
        !_canRestore ||
        !_online ||
        !_selectionCurrent ||
        widget.topic.isClosed)
      return;
    final vault = widget.vault;
    final revisions = _selected.values.toList();
    if (vault == null || revisions.isEmpty) return;
    final confirmed = await showTelegramGroupDialog<bool>(
      context,
      widget.workspace,
      widget.topic.ref.scope,
      (dialog) => AlertDialog(
        title: Text('${revisions.length} Dateien endgültig löschen'),
        content: const Text(
          'Die ausgewählten Dateien und ihre referenzierten Fragmente werden '
          'dauerhaft aus Telegram gelöscht.',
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
    if (confirmed != true || !mounted) return;
    await _run(() async {
      await withVaultOperationCredential(context, vault, (credential) async {
        final jobs = _restoreWorker(vault);
        var deleted = 0;
        for (final revision in revisions) {
          if (!mounted) return;
          await jobs.deleteManifest(
            credential: credential,
            revision: revision,
            confirmed: true,
            includeFragments: true,
            isCancelled: () => !mounted,
          );
          await _forgetCatalogFile(revision.document.ref);
          if (!mounted) return;
          deleted++;
          final document = revision.document;
          setState(() {
            _selected.remove(document.ref);
            _files.remove(document.ref);
            _indexedMessages.remove(document.ref.messageId);
            _logicalFiles.remove(document.name.substring(0, 32));
            _rechecked.remove(document.ref);
            _cached.removeWhere((_, cached) => cached.ref == document.ref);
          });
        }
        if (mounted)
          setState(() => _status = '$deleted Dateien endgültig gelöscht.');
      });
    });
  }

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
                'Diese Datei und ihre referenzierten Fragmente werden dauerhaft '
                'aus Telegram gelöscht. Die Aktion kann nicht rückgängig gemacht werden.',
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
            child: Text(remove ? 'Endgültig löschen' : 'Speichern'),
          ),
        ],
      ),
    );
    if (!mounted || selected == null) return;
    if (!remove && selected == revision.manifest.name) return;
    await _run(() async {
      final credential = await showVaultOperationCredential(context, vault);
      try {
        if (!mounted || credential == null) return;
        final jobs = _restoreWorker(vault);
        final String status;
        if (remove) {
          await jobs.deleteManifest(
            credential: credential,
            revision: revision,
            confirmed: true,
            includeFragments: true,
            isCancelled: () => !mounted,
          );
          await _forgetCatalogFile(revision.document.ref);
          status = 'Datei und referenzierte Fragmente in Telegram gelöscht.';
        } else {
          await jobs.renameManifest(
            credential: credential,
            revision: revision,
            name: selected,
            isCancelled: () => !mounted,
          );
          status = 'Datei umbenannt und Manifest verifiziert.';
        }
        if (mounted) {
          setState(() {
            _selected.clear();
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
        }
      } finally {
        credential?.dispose();
      }
    });
  }

  Future<void> _recordCatalogFiles(List<RemoteManifestFile> files) async {
    try {
      if (files.isNotEmpty) await widget.recordCatalogFiles?.call(files);
    } on Object {
      if (mounted) {
        setState(
          () => _status =
              'Telegram-Dateien geprüft. Der Tresorkatalog konnte nicht aktualisiert werden.',
        );
      }
    }
  }

  Future<void> _forgetCatalogFile(StorageDocumentRef ref) async {
    try {
      await widget.forgetCatalogFile?.call(ref);
    } on Object {
      // The authenticated Telegram result is already committed.
    }
  }

  Future<void> _export() => _run(() async {
    final files = _verified.toList();
    if (files.isEmpty) return;
    _exporting = true;
    try {
      if (Platform.isWindows) {
        final destination = await getDirectoryPath(
          confirmButtonText: 'Zielordner auswählen',
        );
        if (!mounted || destination == null) return;
        for (final file in files) {
          if (!mounted) return;
          await exportVerifiedWindowsFile(
            source: file.files.single,
            destination: destination,
            name: file.manifest.name,
          );
          await _finishExport(file);
        }
      } else {
        final exported = await const NativeDocumentSources().export([
          for (final file in files) ...file.files.map((entry) => entry.path),
        ], restoredBatch: files.length > 1);
        if (!exported) return;
        for (final file in files) {
          await _finishExport(file);
        }
      }
      if (mounted)
        setState(() => _status = 'Wiederhergestellte Dateien exportiert.');
    } finally {
      _exporting = false;
      if (!mounted) {
        for (final file in _verified) {
          await _discard(file);
        }
      }
    }
  });

  Future<void> _finishExport(VerifiedTelegramRestore result) async {
    TransferActivity.instance.finishExport(result.directory, exported: true);
    if (mounted) {
      setState(() => _verified.remove(result));
    } else {
      _verified.remove(result);
    }
    await _discard(result);
  }

  static Future<void> _discard(VerifiedTelegramRestore result) async {
    TransferActivity.instance.finishExport(result.directory, exported: false);
    try {
      await result.discard();
    } on Object {
      // The private cache can be reclaimed by the platform.
    }
  }

  List<T> _filterNames<T>(Iterable<T> rows, String Function(T) name) {
    final visible = rows
        .where((row) => name(row).toLowerCase().contains(_fileQuery))
        .toList();
    visible.sort((left, right) {
      final order = name(
        left,
      ).toLowerCase().compareTo(name(right).toLowerCase());
      return _descendingNames ? -order : order;
    });
    return visible;
  }

  @override
  Widget build(BuildContext context) {
    final localizations = MaterialLocalizations.of(context);
    final cachedRows = _filterNames(_cached.values, (row) => row.metadata.name);
    final logicalRows = _filterNames(
      _logicalFiles.values,
      (row) =>
          row.revisions.firstOrNull?.manifest.name ?? row.latestCandidate.name,
    );
    const extraGiB =
        TelegramRestore.defaultMaxDeepScanExtraBytes ~/ (1024 * 1024 * 1024);
    return PopScope(
      canPop: !_busy,
      child: AlertDialog(
        scrollable: true,
        title: Text(widget.topic.name),
        content: SizedBox(
          width: 460,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (_busy) const LinearProgressIndicator(),
              if (_verified.isNotEmpty)
                FilledButton.icon(
                  onPressed: _busy ? null : _export,
                  icon: const Icon(Icons.download_outlined),
                  label: Text(
                    _verified.length == 1
                        ? 'Wiederhergestellte Datei exportieren'
                        : '${_verified.length} wiederhergestellte Dateien exportieren',
                  ),
                ),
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
                  onPressed: _restorePauseRequested || _restoreCancelled
                      ? null
                      : () => setState(() => _restorePauseRequested = true),
                  icon: const Icon(Icons.pause),
                  label: Text(
                    _restorePauseRequested
                        ? 'Laufender Schritt wird abgeschlossen …'
                        : 'Download pausieren',
                  ),
                ),
              if (_pausedRestore case (
                document: final document,
                transferId: _,
                galleryOnly: final galleryOnly,
              ))
                TextButton.icon(
                  onPressed: _busy || !_online
                      ? null
                      : !galleryOnly &&
                            _selectionCurrent &&
                            _selected.containsKey(document.ref)
                      ? _restoreSelection
                      : () => _restore(document, galleryOnly: galleryOnly),
                  icon: const Icon(Icons.play_arrow),
                  label: const Text('Download fortsetzen'),
                ),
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
                  label: Text(
                    _job == null
                        ? 'Datei verschlüsselt hochladen'
                        : 'Upload fortsetzen',
                  ),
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
              if (_cached.isNotEmpty || _logicalFiles.isNotEmpty)
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        decoration: const InputDecoration(
                          prefixIcon: Icon(Icons.search),
                          labelText: 'Geladene Dateien suchen',
                        ),
                        onChanged: _selecting
                            ? null
                            : (value) => setState(
                                () => _fileQuery = value.trim().toLowerCase(),
                              ),
                        enabled: !_selecting,
                      ),
                    ),
                    IconButton(
                      tooltip: _descendingNames ? 'Name A–Z' : 'Name Z–A',
                      icon: const Icon(Icons.sort),
                      onPressed: () =>
                          setState(() => _descendingNames = !_descendingNames),
                    ),
                  ],
                ),
              if (_showCache && (_logicalFiles.isEmpty || !_online)) ...[
                if (_cached.isEmpty) const Text('Keine gespeicherten Namen.'),
                for (final row in cachedRows) _cachedEntry(row),
              ],
              if (_canRestore && _online && !_manifestEnd && !_recheckAll)
                TextButton(
                  onPressed: _busy ? null : _inspectPage,
                  child: Text(
                    _logicalFiles.isEmpty
                        ? 'Originalnamen entschlüsseln'
                        : 'Weitere Originalnamen entschlüsseln',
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
                  child: const Text('Manifeste neu laden'),
                ),
              if (_canRestore &&
                  _online &&
                  _logicalFiles.values.any((row) => row.revisions.length == 1))
                Wrap(
                  spacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    TextButton.icon(
                      onPressed: _busy
                          ? null
                          : () => setState(() {
                              _selecting = !_selecting;
                              _selected.clear();
                            }),
                      icon: Icon(_selecting ? Icons.close : Icons.checklist),
                      label: Text(
                        _selecting
                            ? '${_selected.length} ausgewählt'
                            : 'Dateien auswählen',
                      ),
                    ),
                    if (_selecting) ...[
                      IconButton(
                        tooltip: 'Auswahl herunterladen',
                        onPressed: _busy || !_selectionCurrent
                            ? null
                            : _restoreSelection,
                        icon: const Icon(Icons.download_outlined),
                      ),
                      IconButton(
                        tooltip: 'Auswahl endgültig löschen',
                        onPressed:
                            _busy || !_selectionCurrent || widget.topic.isClosed
                            ? null
                            : _deleteSelection,
                        icon: const Icon(Icons.delete_outline),
                      ),
                    ],
                  ],
                ),
              if (_logicalFiles.isNotEmpty && (_online || !_showCache))
                for (final row in logicalRows)
                  if (row.revisions.isEmpty)
                    ListTile(
                      title: const Text('Verschlüsseltes Manifest'),
                      subtitle: Text(
                        row.status == RemoteManifestStatus.missing
                            ? 'Nachricht fehlt'
                            : 'Manifest nicht verifiziert',
                      ),
                    )
                  else
                    for (final revision in row.revisions)
                      if (_selecting)
                        CheckboxListTile(
                          value: _selected.containsKey(revision.document.ref),
                          title: Text(revision.manifest.name),
                          onChanged:
                              _busy ||
                                  !_online ||
                                  _recheckAll ||
                                  _invalidated.contains(
                                    revision.document.ref.messageId,
                                  ) ||
                                  row.revisions.length != 1
                              ? null
                              : (selected) => setState(() {
                                  if (selected == true) {
                                    _selected[revision.document.ref] = revision;
                                  } else {
                                    _selected.remove(revision.document.ref);
                                  }
                                }),
                        )
                      else
                        ListTile(
                          leading: const TevelumIconBadge(
                            Icons.description_outlined,
                          ),
                          title: Text(revision.manifest.name),
                          subtitle: Text(
                            _recheckAll ||
                                    _invalidated.contains(
                                      revision.document.ref.messageId,
                                    )
                                ? 'Neuprüfung erforderlich'
                                : row.status == RemoteManifestStatus.conflict
                                ? 'Konkurrierende Version · ${localizations.formatMediumDate(revision.manifest.uploaded.toLocal())}'
                                : '${revision.manifest.size} Bytes · Fragmente noch ungeprüft',
                          ),
                          onTap: _busy || !_online
                              ? null
                              : () => _restore(revision.document),
                          trailing: _canRestore
                              ? PopupMenuButton<_ManifestAction>(
                                  enabled:
                                      !_busy &&
                                      _online &&
                                      (!widget.topic.isClosed ||
                                          _canOfferGallery(row, revision)),
                                  tooltip: 'Dateiaktionen',
                                  onSelected: (action) {
                                    switch (action) {
                                      case _ManifestAction.rename:
                                        unawaited(
                                          _changeManifest(
                                            revision,
                                            remove: false,
                                          ),
                                        );
                                      case _ManifestAction.gallery:
                                        unawaited(
                                          _restore(
                                            revision.document,
                                            galleryOnly: true,
                                          ),
                                        );
                                      case _ManifestAction.delete:
                                        unawaited(
                                          _changeManifest(
                                            revision,
                                            remove: true,
                                          ),
                                        );
                                    }
                                  },
                                  itemBuilder: (_) => [
                                    if (_canOfferGallery(row, revision))
                                      const PopupMenuItem(
                                        value: _ManifestAction.gallery,
                                        child: Text(
                                          'Vorschau zur Tresorgalerie hinzufügen',
                                        ),
                                      ),
                                    if (!widget.topic.isClosed) ...[
                                      const PopupMenuItem(
                                        value: _ManifestAction.rename,
                                        child: Text('Umbenennen'),
                                      ),
                                      const PopupMenuItem(
                                        value: _ManifestAction.delete,
                                        child: Text(
                                          'Endgültig aus Telegram löschen',
                                        ),
                                      ),
                                    ],
                                  ],
                                )
                              : null,
                        ),
              if (_logicalFiles.isEmpty &&
                  _files.isEmpty &&
                  _finished &&
                  !_busy)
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
          ),
        ),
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
