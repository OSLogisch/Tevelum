import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:tvl_core/tvl_core.dart';

import '../../adapters/platform/document_sources.dart';
import '../../adapters/platform/windows_disk_space.dart';
import '../../adapters/sqlite/remote_catalog.dart';
import '../../services/local_vault.dart';
import '../../services/forum_folder_session.dart';
import '../../services/forum_archive_operations.dart';
import '../files/forum_transfer_dialog.dart';
import '../../services/forum_folders.dart';
import '../../services/local_catalog.dart';
import '../../services/provider_archive.dart';
import '../../services/remote_manifest_index.dart';
import '../../services/remote_manifest_updates.dart';
import '../../services/telegram_direct_files.dart';
import '../../services/telegram_restore.dart';
import '../../services/telegram_restore_export_stage.dart';
import '../../services/telegram_restore_jobs.dart';
import '../../services/telegram_workspace.dart';
import '../../services/windows_verified_export.dart';
import '../../services/storage_transport.dart';
import '../../services/telegram_upload_jobs.dart';
import '../../services/transfer_activity.dart';
import '../../services/upload_coordinator.dart';
import '../files/vault_password_dialog.dart';
import '../files/forum_folder_controls.dart';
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
  required Stream<bool> connectivity,
  required bool backupBound,
  required bool canBindBackup,
  required Future<void> Function(StorageTopicRef) bindBackup,
  ForumFolderSession? folderSession,
  Future<void> Function()? syncVault,
  LocalCatalog? catalog,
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
    connectivity: connectivity,
    backupBound: backupBound,
    canBindBackup: canBindBackup,
    bindBackup: bindBackup,
    folderSession: folderSession,
    syncVault: syncVault,
    catalog: catalog,
  ),
);

class _TopicFilesDialog extends StatefulWidget {
  const _TopicFilesDialog({
    required this.storage,
    required this.topic,
    required this.vault,
    required this.workspace,
    required this.canSend,
    required this.connectivity,
    required this.backupBound,
    required this.canBindBackup,
    required this.bindBackup,
    required this.folderSession,
    this.syncVault,
    this.catalog,
  });

  final Future<void> Function()? syncVault;
  final LocalCatalog? catalog;
  final StorageTransport storage;
  final StorageTopic topic;
  final LocalVault? vault;
  final TelegramWorkspace workspace;
  final bool canSend;
  final Stream<bool> connectivity;
  final bool backupBound;
  final bool canBindBackup;
  final Future<void> Function(StorageTopicRef) bindBackup;
  final ForumFolderSession? folderSession;

  @override
  State<_TopicFilesDialog> createState() => _TopicFilesState();
}

class _TopicFilesState extends State<_TopicFilesDialog> {
  static final _manifestName = RegExp(r'^[0-9a-f]{32}\.tvlm$');
  static const _cacheReserve = 16 * 1024 * 1024;

  final _files = <StorageDocumentRef, StorageDocument>{};
  final _directFiles = <StorageDocumentRef, StorageDocument>{};
  final _selectedDirect = <StorageDocumentRef>{};
  final _directStatus = <StorageDocumentRef, DirectFileStatus>{};
  final _cachedDirect = <StorageDocumentRef, CachedDirectFile>{};
  int? _directCacheCursor;
  bool _directCacheEnd = false;
  bool _gallery = false;
  final _fileIssues = <StorageDocumentRef, String>{};
  final _contentVerified = <StorageDocumentRef>{};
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

  final _folderPath = <String>[];
  int get _topicId => widget.topic.ref.topicId;
  String? get _folderParent => _folderPath.lastOrNull;
  bool get _canEditFolders => _online && widget.folderSession?.canWrite == true;

  final _selectedFiles = <String>{};
  bool _selecting = false;

  bool _shownInFolder(String id) {
    final folders = widget.folderSession?.folders;
    return folders?.isFileHidden(_topicId, id) != true &&
        folders?.fileParent(_topicId, id) == _folderParent;
  }

  Future<void> _trashFiles(Iterable<String> ids) => _run(() async {
    final session = widget.folderSession;
    if (session == null || !_canEditFolders) return;
    final entries = ids.where(_shownInFolder).toList();
    for (final (index, id) in entries.indexed) {
      if (!mounted || !_canEditFolders) break;
      setState(
        () => _status = 'Papierkorb · ${index + 1} von ${entries.length}',
      );
      await session.trashItems([
        ForumFolderRecord.trash(
          ForumFolderAction.trashFile,
          _topicId,
          id,
          _folderParent,
          null,
        ),
      ]);
      _selectedFiles.remove(id);
    }
    if (_selectedFiles.isEmpty) _selecting = false;
  });

  Future<void> _editSubfolder([ForumFolderRecord? record]) => _run(() async {
    final session = widget.folderSession;
    if (session == null || !_canEditFolders) return;
    final edit = await showForumFolderEdit(
      context,
      title: record == null ? 'Neuer Unterordner' : 'Unterordner anpassen',
      name: record?.name ?? '',
      style: (icon: record?.icon ?? 0, color: record?.color ?? 0),
    );
    if (edit == null || !mounted) return;
    final id = record?.id ?? await session.catalog.newFolderId();
    await session.publish(
      ForumFolderRecord.folder(
        _topicId,
        id,
        record == null ? _folderParent : record.parent,
        edit.name,
        edit.icon,
        edit.color,
      ),
    );
  });

  Future<void> _transferItems(
    Iterable<String> ids, {
    ForumFolderRecord? folder,
    required bool copy,
  }) => _run(() async {
    final session = widget.folderSession;
    if (session == null || !_canEditFolders) return;
    final kind = folder == null
        ? ForumTransferKind.file
        : ForumTransferKind.folder;
    final target = await showForumTransferDestination(
      context,
      session.folders,
      sourceTopic: _topicId,
      kind: kind,
      sourceFolder: folder?.id,
      copy: copy,
    );
    if (target == null || !mounted || !_canEditFolders) return;
    final moving = ids.where(_shownInFolder).toList();
    if (copy || target.topic != _topicId) {
      final password = await showLocalVaultPassword(context);
      if (!mounted || password == null || !_canEditFolders) return;
      await ForumArchiveOperations(
        session,
        password,
        availableBytes: _mobile
            ? const NativeDocumentSources().availableCacheBytes
            : Platform.isWindows
            ? () async => windowsAvailableBytes(await session.vault.directory())
            : null,
      ).transfer(
        sourceTopic: _topicId,
        kind: kind,
        sources: folder == null ? moving : [folder.id],
        target: target,
        copy: copy,
        progress: (done, total) {
          if (mounted)
            setState(
              () => _status =
                  '${copy ? "Kopieren" : "Verschieben"} · ${done + 1} von $total',
            );
        },
      );
      if (!mounted) return;
      _selectedFiles.clear();
      _selecting = false;
      _logicalFiles.clear();
      _indexedMessages.clear();
      _files.clear();
      _cached.clear();
      _directFiles.clear();
      _cachedDirect.clear();
      _directCacheEnd = false;
      _directCacheCursor = null;
      _selectedDirect.clear();
      _rechecked.clear();
      _cursor = null;
      _cacheCursor = null;
      _manifestCursor = null;
      _manifestEnd = false;
      _cacheEnd = false;
      await _page();
      return;
    }
    final folders = session.folders;
    if (folders.isFolderHidden(
      _topicId,
      target.parent,
      excluding: folder?.id,
    )) {
      throw const TvlException(TvlErrorCode.conflict, 'Invalid destination');
    }
    if (folder != null) {
      if (folder.parent == target.parent) return;
      if (folders
          .children(_topicId, target.parent)
          .any(
            (child) => child.name!.toLowerCase() == folder.name!.toLowerCase(),
          )) {
        throw const TvlException(TvlErrorCode.conflict, 'Folder name exists');
      }
      await session.publish(
        ForumFolderRecord.folder(
          _topicId,
          folder.id!,
          target.parent,
          folder.name!,
          folder.icon,
          folder.color,
        ),
      );
      return;
    }
    for (final (index, id) in moving.indexed) {
      if (!mounted || !_canEditFolders) break;
      if (target.parent != folders.fileParent(_topicId, id)) {
        setState(
          () => _status = 'Verschieben · ${index + 1} von ${moving.length}',
        );
        await session.publish(
          ForumFolderRecord.file(_topicId, id, target.parent),
        );
      }
      _selectedFiles.remove(id);
    }
    if (_selectedFiles.isEmpty) _selecting = false;
  });

  Widget _folderNavigation(ForumFolderSession session) {
    final folders = session.folders;
    return Column(
      children: [
        Row(
          children: [
            if (_folderPath.isNotEmpty)
              IconButton(
                tooltip: 'Eine Ebene nach oben',
                onPressed: _busy
                    ? null
                    : () => setState(() {
                        _folderPath.removeLast();
                        _selectedFiles.clear();
                        _selecting = false;
                      }),
                icon: const Icon(Icons.chevron_left),
              ),
            Expanded(
              child: Text(
                _folderPath
                    .map((id) => folders.folder(_topicId, id)?.name ?? '')
                    .join(' / '),
                overflow: TextOverflow.ellipsis,
              ),
            ),
            if (!widget.topic.isGeneral)
              IconButton(
                tooltip: 'Neuer Unterordner',
                onPressed: _busy || !_canEditFolders
                    ? null
                    : () => _editSubfolder(),
                icon: const Icon(Icons.create_new_folder_outlined),
              ),
          ],
        ),
        for (final folder in folders.children(_topicId, _folderParent))
          ListTile(
            dense: folders.compact,
            leading: forumFolderIcon(context, (
              icon: folder.icon,
              color: folder.color,
            )),
            title: Text(folder.name!),
            onTap: _busy
                ? null
                : () => setState(() {
                    _folderPath.add(folder.id!);
                    _selectedFiles.clear();
                    _selecting = false;
                  }),
            trailing: PopupMenuButton<String>(
              enabled: !_busy && _canEditFolders,
              tooltip: 'Ordneraktionen',
              onSelected: (action) {
                switch (action) {
                  case 'edit':
                    _editSubfolder(folder);
                  case 'move':
                    _transferItems(const [], folder: folder, copy: false);
                  case 'copy':
                    _transferItems(const [], folder: folder, copy: true);
                  case 'trash':
                    _run(
                      () => session.trashItems([
                        ForumFolderRecord.trash(
                          ForumFolderAction.trashFolder,
                          _topicId,
                          folder.id,
                          folder.parent,
                          null,
                        ),
                      ]),
                    );
                }
              },
              itemBuilder: (_) => const [
                PopupMenuItem(value: 'edit', child: Text('Anpassen')),
                PopupMenuItem(value: 'move', child: Text('Verschieben')),
                PopupMenuItem(value: 'copy', child: Text('Kopieren')),
                PopupMenuItem(value: 'trash', child: Text('In den Papierkorb')),
              ],
            ),
          ),
      ],
    );
  }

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
    unawaited(_openFiles());
  }

  Future<void> _openFiles() async {
    if (widget.catalog != null) await _readCache();
    if (mounted && _online) await _run(_page);
  }

  bool _hasVisibleMessage(int id) =>
      _files.containsKey((topic: widget.topic.ref, messageId: id)) ||
      _directFiles.containsKey((topic: widget.topic.ref, messageId: id)) ||
      _cachedDirect.containsKey((topic: widget.topic.ref, messageId: id)) ||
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
      for (final id in update.messageIds) {
        final ref = (topic: widget.topic.ref, messageId: id);
        _fileIssues.remove(ref);
        _directStatus.remove(ref);
        _contentVerified.remove(ref);
      }
    });
    if (widget.storage is StorageDirectFiles && _online) {
      unawaited(
        _updateDirectFiles(update, _changeSequence).catchError((Object _) {
          // Keep the last known metadata when Telegram or the catalog is busy.
        }),
      );
    }
  }

  Future<void> _updateDirectFiles(
    RemoteManifestInvalidation update,
    int sequence,
  ) async {
    if (update.reloadRequired || update.messageIds.length > 8) return;
    for (final id in update.messageIds) {
      final ref = (topic: widget.topic.ref, messageId: id);
      StorageDocument? document;
      try {
        final item = await widget.storage.inspectDocument(
          ref,
          includeNonstandardName: true,
        );
        if (item.ref == ref) document = item;
      } on StorageTransportException catch (error) {
        if (error.problem != StorageTransportProblem.notFound &&
            error.problem != StorageTransportProblem.invalidDocument)
          return;
      }
      if (!mounted || !_online || sequence != _changeSequence) return;
      final isDirect =
          document != null && TelegramDirectFiles.visible(document);
      await widget.catalog?.putDirectFiles(widget.topic.ref, [
        if (isDirect) (document: document, status: DirectFileStatus.unknown),
      ], removed: isDirect ? const [] : [id]);
      if (!mounted || !_online || sequence != _changeSequence) return;
      setState(() {
        _cachedDirect.remove(ref);
        if (isDirect) {
          _directFiles[ref] = document!;
        } else {
          _directFiles.remove(ref);
          _selectedDirect.remove(ref);
        }
      });
    }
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
              'Telegram hat den Transfer nicht eindeutig bestätigt. Die App sendet ihn nicht erneut.',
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
    final storage = widget.storage;
    final page = storage is StorageDirectFiles && storage is StorageTopicHistory
        ? await (storage as StorageTopicHistory).listTopicHistory(
            widget.topic.ref,
            cursor: _cursor,
          )
        : await storage.listDocuments(widget.topic.ref, cursor: _cursor);
    if (!mounted) return;
    final direct = [
      for (final item in page.items)
        if (TelegramDirectFiles.visible(item))
          (document: item, status: DirectFileStatus.unknown),
    ];
    if (direct.isNotEmpty)
      await widget.catalog?.putDirectFiles(widget.topic.ref, direct);
    if (!mounted) return;
    setState(() {
      for (final item in page.items) {
        if (_manifestName.stringMatch(item.name) == item.name)
          _files[item.ref] = item;
        else if (TelegramDirectFiles.visible(item))
          _directFiles[item.ref] = item;
      }
      _finished = page.next == null || page.next == _cursor;
      _cursor = page.next;
    });
  }

  Future<int> _freeBytes() async => _mobile
      ? const NativeDocumentSources().availableCacheBytes()
      : windowsAvailableBytes(await widget.vault!.directory());

  Future<void> _directFileAction(
    StorageDocument document, {
    required bool export,
  }) => _run(() async {
    final direct = TelegramDirectFiles(
      widget.storage,
      availableBytes: _freeBytes,
    );
    final mime = document.mimeType ?? '';
    final video =
        document.mediaKind == StorageMediaKind.video ||
        mime.startsWith('video/');
    try {
      await direct.use(document, (file) async {
        if (!mounted) return;
        await _rememberDirectStatus(document, DirectFileStatus.plaintext);
        if (!mounted) return;
        if (export) {
          TvlManifest.checkName(document.name);
          if (Platform.isWindows) {
            final target = await getDirectoryPath(
              confirmButtonText: 'Zielordner auswählen',
            );
            if (target == null || !mounted) return;
            await exportVerifiedWindowsFile(
              source: file,
              destination: target,
              name: document.name,
            );
          } else {
            final stage = await TelegramRestoreExportStage.create(
              await TelegramRestoreJobs.restoreScratchDirectory(),
            );
            try {
              final copy = await file.copy(
                '${stage.directory.path}${Platform.pathSeparator}${document.name}',
              );
              if (!await const NativeDocumentSources().export([copy.path]))
                return;
            } finally {
              await stage.discard();
            }
          }
          if (mounted) setState(() => _status = 'Datei exportiert.');
          return;
        }
        if (video && _mobile) {
          if (await _freeBytes() < (document.size ?? 0) + _cacheReserve)
            throw const ProviderSpaceException();
          TvlManifest.checkName(document.name);
          final stage = await TelegramRestoreExportStage.create(
            await TelegramRestoreJobs.restoreScratchDirectory(),
          );
          try {
            final copy = await file.copy(
              '${stage.directory.path}${Platform.pathSeparator}${document.name}',
            );
            if (mounted &&
                !await const NativeDocumentSources().previewVideo(copy.path) &&
                mounted) {
              setState(
                () => _status = 'Für dieses Video ist der Export verfügbar.',
              );
            }
          } finally {
            await stage.discard();
          }
          return;
        }
        final image =
            document.mediaKind == StorageMediaKind.photo ||
            const {
              'image/jpeg',
              'image/png',
              'image/gif',
              'image/webp',
            }.contains(mime);
        final text = mime.startsWith('text/');
        if (!image && !text) {
          setState(
            () => _status = 'Für diesen Dateityp ist der Export verfügbar.',
          );
          return;
        }
        await _showFilePreview(file, document.name, image: image);
      }, maximum: export || video && _mobile ? null : 16 * 1024 * 1024);
    } on TvlException catch (error) {
      final status = _directProblem(error);
      if (status == null) rethrow;
      await _rememberDirectStatus(document, status);
      if (mounted) setState(() => _status = status.label);
    }
  });

  static DirectFileStatus? _directProblem(TvlException error) =>
      switch (error.code) {
        TvlErrorCode.authenticationFailed => DirectFileStatus.locked,
        TvlErrorCode.invalidFormat ||
        TvlErrorCode.missingPart => DirectFileStatus.damaged,
        _ => null,
      };

  Future<void> _showFilePreview(
    File file,
    String name, {
    required bool image,
  }) async {
    final bytes = await file.readAsBytes();
    if (!mounted) return;
    final provider = image
        ? ResizeImage(
            MemoryImage(bytes),
            width: 1024,
            height: 1024,
            policy: ResizeImagePolicy.fit,
            allowUpscaling: false,
          )
        : null;
    try {
      await showDialog<void>(
        context: context,
        builder: (dialog) => AlertDialog(
          title: Text(name),
          scrollable: true,
          content: provider == null
              ? SelectableText(utf8.decode(bytes, allowMalformed: true))
              : Image(
                  image: provider,
                  errorBuilder: (_, _, _) => const Text(
                    'Diese Vorschau konnte nicht geöffnet werden.',
                  ),
                ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialog),
              child: const Text('Schließen'),
            ),
          ],
        ),
      );
    } finally {
      await provider?.evict();
    }
  }

  Future<void> _rememberDirectStatus(
    StorageDocument document,
    DirectFileStatus status,
  ) async {
    await widget.catalog?.putDirectFiles(widget.topic.ref, [
      (document: document, status: status),
    ]);
    if (mounted) setState(() => _directStatus[document.ref] = status);
  }

  Widget _directTile(CachedDirectFile row, {required bool online}) {
    final (:document, :status) = row;
    final known = _directStatus[document.ref] ?? status;
    final canUse =
        online &&
        !_busy &&
        _canRestore &&
        known != DirectFileStatus.locked &&
        known != DirectFileStatus.damaged;
    final canOrganize =
        online && !_busy && _canEditFolders && document.revision != null;
    final id = TelegramDirectFiles.id(document);
    return ListTile(
      leading: Icon(switch (known) {
        DirectFileStatus.locked => Icons.lock_outline,
        DirectFileStatus.damaged => Icons.warning_amber_outlined,
        _ => switch (document.mediaKind) {
          StorageMediaKind.photo => Icons.image_outlined,
          StorageMediaKind.video => Icons.movie_outlined,
          StorageMediaKind.document => Icons.insert_drive_file_outlined,
        },
      }),
      title: Text(document.name),
      subtitle: Text(
        [
          if (document.size case final size?)
            '${MaterialLocalizations.of(context).formatDecimal(size)} Bytes',
          if (document.mimeType case final mime? when mime.isNotEmpty) mime,
          known.label,
        ].join(' · '),
      ),
      selected: _selectedDirect.contains(document.ref),
      onTap: canUse ? () => _directFileAction(document, export: false) : null,
      trailing: canUse || canOrganize
          ? PopupMenuButton<String>(
              tooltip: 'Dateiaktionen',
              onSelected: (action) {
                switch (action) {
                  case 'export':
                    _directFileAction(document, export: true);
                  case 'encrypt':
                    _encryptDirect([document]);
                  case 'copy':
                  case 'move':
                    _transferItems([id], copy: action == 'copy');
                  case 'trash':
                    _trashFiles([id]);
                  case 'select':
                    setState(() {
                      if (!_selectedDirect.remove(document.ref))
                        _selectedDirect.add(document.ref);
                    });
                }
              },
              itemBuilder: (_) => [
                if (canUse)
                  const PopupMenuItem(
                    value: 'export',
                    child: Text('Herunterladen und exportieren'),
                  ),
                if (canOrganize) ...[
                  const PopupMenuItem(
                    value: 'move',
                    child: Text('Verschieben'),
                  ),
                  const PopupMenuItem(value: 'copy', child: Text('Kopieren')),
                  const PopupMenuItem(
                    value: 'trash',
                    child: Text('In den Papierkorb'),
                  ),
                ],
                if (canUse && _canUpload && widget.catalog != null) ...[
                  const PopupMenuItem(
                    value: 'encrypt',
                    child: Text('Nachträglich verschlüsseln'),
                  ),
                  PopupMenuItem(
                    value: 'select',
                    child: Text(
                      _selectedDirect.contains(document.ref)
                          ? 'Auswahl entfernen'
                          : 'Auswählen',
                    ),
                  ),
                ],
              ],
            )
          : null,
    );
  }

  Future<void> _encryptDirect(List<StorageDocument> originals) =>
      _run(() => _encryptSelected(originals));

  Future<void> _encryptSelected(
    List<StorageDocument> originals, {
    String? unlocked,
  }) async {
    final vault = widget.vault;
    final catalog = widget.catalog;
    if (vault == null || catalog == null || !_canUpload || originals.isEmpty)
      return;
    final password = unlocked ?? await showLocalVaultPassword(context);
    if (password == null || !mounted) return;
    final direct = TelegramDirectFiles(
      widget.storage,
      availableBytes: _freeBytes,
    );
    final completed = <(StorageDocument, StorageDocument)>[];
    _markUploadStarted();
    try {
      for (final original in originals) {
        final free = await _freeBytes();
        final capacity = min(
          TvlArchive.defaultFragmentBytes,
          free - _cacheReserve - (original.size ?? free),
        );
        if (capacity < 1024) throw const ProviderSpaceException();
        final StorageDocument? encrypted;
        try {
          encrypted = await direct.encrypt(
            original: original,
            vault: vault,
            catalog: catalog,
            password: password,
            fragmentBytes: capacity,
          );
        } on TvlException catch (error) {
          final problem = _directProblem(error);
          if (problem == null) rethrow;
          await _rememberDirectStatus(original, problem);
          if (mounted) setState(() => _status = problem.label);
          return;
        }
        if (encrypted == null) break;
        await _rememberDirectStatus(original, DirectFileStatus.plaintext);
        if (widget.folderSession case final session? when session.canWrite) {
          final parent = session.folders.fileParent(
            _topicId,
            TelegramDirectFiles.id(original),
          );
          final id = encrypted.name.substring(0, 32);
          if (parent != session.folders.fileParent(_topicId, id)) {
            await session.publish(ForumFolderRecord.file(_topicId, id, parent));
          }
        }
        completed.add((original, encrypted));
        if (!mounted || _pauseRequested) return;
      }
    } finally {
      if (mounted) setState(() => _uploadInProgress = false);
    }
    if (!mounted) return;
    if (completed.length != originals.length) {
      setState(
        () => _status =
            'Der Transfer ist unterbrochen. Wähle dieselbe Datei erneut, um ihn fortzusetzen. Die Originale bleiben erhalten.',
      );
      return;
    }
    final remove = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: const Text('Originale in Telegram entfernen?'),
        content: Text(
          '${completed.length} verschlüsselte Dateien wurden vollständig geprüft. Sollen die ursprünglichen Telegram-Nachrichten für alle gelöscht werden?',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog, false),
            child: const Text('Originale behalten'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialog, true),
            child: const Text('Originale entfernen'),
          ),
        ],
      ),
    );
    if (!mounted) return;
    if (remove == true) {
      await direct.removeOriginals(
        verified: completed,
        vault: vault,
        password: password,
        confirmed: true,
      );
      await catalog.putDirectFiles(
        widget.topic.ref,
        [],
        removed: completed.map((pair) => pair.$1.ref.messageId).toList(),
      );
      if (mounted)
        setState(() {
          for (final (original, _) in completed) {
            _directFiles.remove(original.ref);
            _cachedDirect.remove(original.ref);
            _directStatus.remove(original.ref);
          }
        });
    }
    if (!mounted) return;
    setState(() {
      _selectedDirect.clear();
      _logicalFiles.clear();
      _indexedMessages.clear();
      _manifestCursor = null;
      _manifestEnd = false;
      _files.clear();
      _cursor = null;
      _finished = false;
      _status = remove == true
          ? 'Verschlüsselte Dateien bestätigt. Originale entfernt.'
          : 'Verschlüsselte Dateien bestätigt. Originale bleiben erhalten.';
    });
    await _page();
  }

  Future<void> _upload({
    String? resume,
    bool loadPending = false,
    bool chooseSource = false,
  }) => _run(() async {
    final vault = widget.vault;
    if (!_canUpload || vault == null) return;
    if (!await vault.exists()) {
      if (mounted)
        setState(() => _status = 'Richte zuerst den lokalen Tresor ein.');
      return;
    }
    final newUpload = resume == null && !loadPending;
    final folder = newUpload ? _folderParent : null;
    final folderSession = widget.folderSession;
    Future<void> placeFolder(String id, String folder) async {
      if (folderSession == null)
        throw const TvlException(
          TvlErrorCode.conflict,
          'Folder metadata unavailable',
        );
      await folderSession.recheckWritable();
      if (folderSession.folders.isFolderHidden(_topicId, folder)) {
        throw const TvlException(
          TvlErrorCode.conflict,
          'Upload folder unavailable',
        );
      }
      if (folderSession.folders.fileParent(_topicId, id) != folder) {
        await folderSession.publish(
          ForumFolderRecord.file(_topicId, id, folder),
        );
      }
    }

    if (newUpload && folder != null && !_canEditFolders) {
      setState(
        () =>
            _status = 'Die Ordnerzuordnung ist vorübergehend nicht verfügbar.',
      );
      return;
    }
    final picking = newUpload || chooseSource;
    final selected = picking && !_mobile ? await openFile() : null;
    final documents = !picking
        ? const <DocumentSource>[]
        : _mobile
        ? await const NativeDocumentSources().pick(multiple: false)
        : [
            if (selected != null)
              FileDocumentSource(
                File(selected.path),
                selected.name,
                await selected.length(),
              ),
          ];
    if (!mounted || (picking && documents.isEmpty)) {
      await _closeDocuments(documents);
      return;
    }
    final TelegramUploadResult result;
    String? password;
    try {
      password = await showLocalVaultPassword(context);
      if (!mounted || password == null) return;
      final service = TelegramUploadJobs(vault, widget.storage);
      final document = documents.singleOrNull;
      if (loadPending) {
        final jobs = await service.pending(
          password: password,
          topic: widget.topic.ref,
        );
        if (!mounted) return;
        if (jobs.isNotEmpty) {
          final choice = await showDialog<({String id, bool cancel})>(
            context: context,
            builder: (dialog) => SimpleDialog(
              title: const Text('Gespeicherte Uploads'),
              children: [
                for (final job in jobs)
                  ListTile(
                    title: Text(job.name),
                    subtitle: Text(
                      '${job.confirmed} von ${job.fragments} Fragmenten bestätigt'
                      '${job.legacy ? ' · Älteres Upload-Journal' : ''}',
                    ),
                    onTap: job.cancelled
                        ? null
                        : () => Navigator.pop(dialog, (
                            id: job.id,
                            cancel: false,
                          )),
                    trailing: job.legacy
                        ? null
                        : IconButton(
                            tooltip: job.cancelled
                                ? 'Bereinigung wiederholen'
                                : 'Upload abbrechen',
                            icon: const Icon(Icons.delete_outline),
                            onPressed: () => Navigator.pop(dialog, (
                              id: job.id,
                              cancel: true,
                            )),
                          ),
                  ),
              ],
            ),
          );
          if (!mounted || choice == null) return;
          if (choice.cancel) {
            final confirmed = await showDialog<bool>(
              context: context,
              builder: (dialog) => AlertDialog(
                title: const Text('Upload abbrechen?'),
                content: const Text(
                  'Nur eindeutig bestätigte Fragmente dieses Uploads werden aus Telegram entfernt. Die Quelldatei bleibt erhalten.',
                ),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.pop(dialog, false),
                    child: const Text('Zurück'),
                  ),
                  FilledButton(
                    onPressed: () => Navigator.pop(dialog, true),
                    child: const Text('Upload abbrechen'),
                  ),
                ],
              ),
            );
            if (confirmed != true || !mounted) return;
            final cancelled = await service.cancel(
              password: password,
              topic: widget.topic.ref,
              fileId: choice.id,
            );
            if (mounted)
              setState(() {
                if (cancelled.status == UploadResult.cancelled &&
                    _job == choice.id)
                  _job = null;
                _status = cancelled.status == UploadResult.cancelled
                    ? 'Upload abgebrochen und bestätigte Fragmente bereinigt.'
                    : 'Der Upload ist abgeschlossen oder enthält einen ungeklärten Sendeversuch. Es wurde nichts entfernt.';
              });
            return;
          }
          final job = jobs.firstWhere((job) => job.id == choice.id);
          if (job.directSource case final ref?) {
            try {
              final original = await widget.storage.inspectDocument(
                ref,
                includeNonstandardName: true,
              );
              if (original.revision != job.sourceRevision) {
                if (mounted)
                  setState(
                    () => _status =
                        'Die ursprüngliche Telegram-Datei wurde geändert.',
                  );
                return;
              }
              if (mounted)
                await _encryptSelected([original], unlocked: password);
            } on StorageTransportException catch (error) {
              if (error.problem != StorageTransportProblem.notFound &&
                  error.problem != StorageTransportProblem.invalidDocument)
                rethrow;
              if (mounted)
                setState(
                  () => _status =
                      'Die ursprüngliche Telegram-Datei ist nicht mehr verfügbar.',
                );
            }
            return;
          }
          _markUploadStarted();
          result = await service.resume(
            password: password,
            topic: widget.topic.ref,
            fileId: choice.id,
            placeFolder: placeFolder,
          );
          if (mounted) setState(() => _job = choice.id);
        } else {
          _markUploadStarted();
          final pending = await service.resumePending(
            password: password,
            topic: widget.topic.ref,
            document: document,
            placeFolder: placeFolder,
          );
          if (pending == null) {
            if (mounted)
              setState(() => _status = 'Für dieses Thema wartet kein Upload.');
            return;
          }
          result = pending;
          if (mounted) setState(() => _job = pending.fileId);
        }
      } else if (resume != null) {
        _markUploadStarted();
        result = await service.resume(
          password: password,
          topic: widget.topic.ref,
          fileId: resume,
          document: document,
          placeFolder: placeFolder,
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
        result = await service.startDocument(
          password: password,
          document: document!,
          topic: widget.topic.ref,
          effectiveFragmentBytes: capacity,
          onCreated: created,
          folder: folder,
          placeFolder: placeFolder,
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
          UploadResult.cancelled => 'Upload abgebrochen.',
          UploadResult.needsSource =>
            'Wähle die unveränderte Quelldatei, um auf diesem Gerät fortzusetzen.',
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
    final catalog = widget.catalog;
    final StoragePage<CachedRemoteManifest, RemoteCatalogCursor> result;
    if (_cacheEnd) {
      result = const StoragePage([], null);
    } else if (catalog != null) {
      result = await catalog.cachedManifests(
        widget.topic.ref,
        after: _cacheCursor,
      );
    } else {
      final vault = widget.vault;
      if (vault == null || !await vault.exists() || !mounted) return;
      final password = await showLocalVaultPassword(context);
      if (!mounted || password == null) return;
      result = await _restoreWorker(vault).cachedPage(
        password: password,
        topic: widget.topic.ref,
        after: _cacheCursor,
        isCancelled: () => !mounted,
      );
    }
    final direct = _directCacheEnd
        ? null
        : await widget.catalog?.cachedDirectFiles(
            widget.topic.ref,
            after: _directCacheCursor,
          );
    if (mounted)
      setState(() {
        for (final row in result.items) {
          _cached[(row.objectId, row.fingerprint)] = row;
        }
        _cacheCursor = result.next;
        _cacheEnd = result.next == null;
        if (direct != null) {
          for (final row in direct.items) {
            _cachedDirect[row.document.ref] = row;
          }
          _directCacheCursor = direct.next;
        }
        _directCacheEnd = direct?.next == null;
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
          _status = 'Keine TVL-Manifeste gefunden.';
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
    } on TvlException catch (error) {
      final issue = switch (error.code) {
        TvlErrorCode.missingPart => 'Mindestens ein Fragment fehlt',
        TvlErrorCode.invalidFormat => 'Beschädigt oder unvollständig',
        TvlErrorCode.authenticationFailed => 'Entschlüsselung fehlgeschlagen',
        _ => null,
      };
      if (mounted && issue != null)
        setState(() {
          _fileIssues[document.ref] = issue;
          _contentVerified.remove(document.ref);
        });
      rethrow;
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
      _fileIssues.remove(document.ref);
      _contentVerified.add(document.ref);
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
            child: Text(remove ? 'Manifest löschen' : 'Speichern'),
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
    TransferActivity.instance.finishExport(result.directory, exported: false);
    try {
      await result.discard();
    } on Object {
      // The private cache can be reclaimed by the platform.
    }
  }

  Future<void> _refreshVault() async {
    await widget.syncVault?.call();
    if (!mounted || _busy || widget.catalog == null) return;
    _cacheCursor = null;
    _cacheEnd = false;
    _directCacheCursor = null;
    _directCacheEnd = false;
    _cached.clear();
    _cachedDirect.clear();
    await _readCache();
  }

  static bool _mediaMime(String? mime) =>
      mime?.startsWith('image/') == true || mime?.startsWith('video/') == true;

  @override
  Widget build(BuildContext context) {
    final localizations = MaterialLocalizations.of(context);
    const extraGiB =
        TelegramRestore.defaultMaxDeepScanExtraBytes ~/ (1024 * 1024 * 1024);
    final cached = _cached.values.where((row) => _shownInFolder(row.objectId));
    final logical = _logicalFiles.entries
        .where((entry) => _shownInFolder(entry.key))
        .map((entry) => entry.value);
    final documents = _files.values.where(
      (document) => _shownInFolder(document.name.substring(0, 32)),
    );
    final direct =
        <StorageDocumentRef, CachedDirectFile>{
          ..._cachedDirect,
          for (final document in _directFiles.values)
            document.ref: (
              document: document,
              status:
                  _directStatus[document.ref] ??
                  (_cachedDirect[document.ref]?.document.revision ==
                          document.revision
                      ? _cachedDirect[document.ref]?.status
                      : null) ??
                  DirectFileStatus.unknown,
            ),
        }.values.where(
          (row) =>
              _shownInFolder(TelegramDirectFiles.id(row.document)) &&
              (!_gallery || TelegramDirectFiles.isMedia(row.document)),
        );
    final dialog = PopScope(
      canPop: !_busy,
      child: AlertDialog(
        scrollable: true,
        title: Text(
          _folderParent == null
              ? widget.topic.name
              : widget.folderSession?.folders
                        .folder(_topicId, _folderParent!)
                        ?.name ??
                    widget.topic.name,
        ),
        content: SizedBox(
          width: 460,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (_busy) const LinearProgressIndicator(),
              if (widget.folderSession case final session?)
                _folderNavigation(session),
              if (widget.storage is StorageDirectFiles)
                FilterChip(
                  selected: _gallery,
                  avatar: const Icon(Icons.photo_library_outlined),
                  label: const Text('Galerie'),
                  onSelected: _busy
                      ? null
                      : (value) => setState(() => _gallery = value),
                ),
              if (_selecting)
                Wrap(
                  children: [
                    TextButton(
                      onPressed: _busy
                          ? null
                          : () => setState(() {
                              _selecting = false;
                              _selectedFiles.clear();
                            }),
                      child: const Text('Auswahl beenden'),
                    ),
                    TextButton(
                      onPressed:
                          _busy || !_canEditFolders || _selectedFiles.isEmpty
                          ? null
                          : () => _transferItems(_selectedFiles, copy: false),
                      child: const Text('Auswahl verschieben'),
                    ),
                    TextButton(
                      onPressed:
                          _busy || !_canEditFolders || _selectedFiles.isEmpty
                          ? null
                          : () => _transferItems(_selectedFiles, copy: true),
                      child: const Text('Auswahl kopieren'),
                    ),
                    TextButton(
                      onPressed:
                          _busy || !_canEditFolders || _selectedFiles.isEmpty
                          ? null
                          : () => _trashFiles(_selectedFiles),
                      child: const Text('Auswahl in den Papierkorb'),
                    ),
                  ],
                ),
              if (_verified case final verified?) ...[
                if (_mediaMime(verified.manifest.mime) ||
                    RegExp(
                      r'\.(?:jpg|jpeg|png|gif|webp|mp4|mov|m4v)$',
                      caseSensitive: false,
                    ).hasMatch(verified.manifest.name))
                  TextButton.icon(
                    onPressed: _busy
                        ? null
                        : () => _run(() async {
                            final mime = verified.manifest.mime ?? '';
                            final file = verified.files.single;
                            if (mime.startsWith('video/') ||
                                RegExp(
                                  r'\.(?:mp4|mov|m4v)$',
                                  caseSensitive: false,
                                ).hasMatch(verified.manifest.name)) {
                              if (_mobile &&
                                  await const NativeDocumentSources()
                                      .previewVideo(file.path))
                                return;
                            } else if (await file.length() <=
                                16 * 1024 * 1024) {
                              await _showFilePreview(
                                file,
                                verified.manifest.name,
                                image: true,
                              );
                              return;
                            }
                            if (mounted)
                              setState(
                                () => _status =
                                    'Für dieses Format oder diese Dateigröße ist der Export verfügbar.',
                              );
                          }),
                    icon: const Icon(Icons.preview_outlined),
                    label: const Text('Vorschau'),
                  ),
                FilledButton.icon(
                  onPressed: _busy ? null : () => _export(verified),
                  icon: const Icon(Icons.download_outlined),
                  label: const Text('Wiederhergestellte Datei exportieren'),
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
              if (_canUpload && _job != null)
                TextButton(
                  onPressed: _busy
                      ? null
                      : () => _upload(resume: _job, chooseSource: true),
                  child: const Text('Quelldatei erneut wählen'),
                ),
              if (_canUpload)
                TextButton(
                  onPressed: _busy ? null : () => _upload(loadPending: true),
                  child: const Text('Gespeicherte Uploads'),
                ),
              if (_canRestore && (!_cacheEnd || !_directCacheEnd))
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
              if (_showCache && (_logicalFiles.isEmpty || !_online)) ...[
                if (cached.isEmpty) const Text('Keine gespeicherten Namen.'),
                for (final row in cached)
                  if (!_gallery || _mediaMime(row.metadata.mime))
                    _cachedEntry(row),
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
              if (_logicalFiles.isNotEmpty && (_online || !_showCache))
                for (final row in logical)
                  if (!_gallery ||
                      row.revisions.any(
                        (revision) => _mediaMime(revision.manifest.mime),
                      ))
                    if (row.revisions.isEmpty)
                      ListTile(
                        leading: const Icon(Icons.lock_outline),
                        title: const Text('Verschlüsseltes Manifest'),
                        subtitle: Text(
                          row.status == RemoteManifestStatus.missing
                              ? 'Manifest fehlt'
                              : switch (row.failure) {
                                  RemoteManifestFailure.malformed =>
                                    'Beschädigt oder unvollständig',
                                  RemoteManifestFailure.authentication =>
                                    'Entschlüsselung fehlgeschlagen',
                                  _ => 'Dateistatus ungeprüft',
                                },
                        ),
                      )
                    else
                      for (final revision in row.revisions)
                        ListTile(
                          leading: const Icon(Icons.lock_outline),
                          title: Text(revision.manifest.name),
                          subtitle: Text(
                            _recheckAll ||
                                    _invalidated.contains(
                                      revision.document.ref.messageId,
                                    )
                                ? 'Neuprüfung erforderlich'
                                : row.status == RemoteManifestStatus.conflict
                                ? 'Konkurrierende Version · ${localizations.formatMediumDate(revision.manifest.uploaded.toLocal())}'
                                : _fileIssues[revision.document.ref] ??
                                      '${revision.manifest.size} Bytes · ${_contentVerified.contains(revision.document.ref) ? 'Entschlüsselbar' : 'Manifest entschlüsselt'}',
                          ),
                          selected:
                              _selecting &&
                              _selectedFiles.contains(row.objectId),
                          onTap: _busy || !_online
                              ? null
                              : _selecting
                              ? () => setState(() {
                                  if (!_selectedFiles.remove(row.objectId)) {
                                    _selectedFiles.add(row.objectId);
                                  }
                                })
                              : () => _restore(revision.document),
                          trailing: _canRestore
                              ? PopupMenuButton<String>(
                                  enabled:
                                      !_busy &&
                                      _online &&
                                      !widget.topic.isClosed,
                                  tooltip: 'Dateiaktionen',
                                  onSelected: (action) {
                                    switch (action) {
                                      case 'folder':
                                        _transferItems([
                                          row.objectId,
                                        ], copy: false);
                                      case 'copy':
                                        _transferItems([
                                          row.objectId,
                                        ], copy: true);
                                      case 'trash':
                                        _trashFiles([row.objectId]);
                                      case 'select':
                                        setState(() {
                                          _selecting = true;
                                          _selectedFiles.add(row.objectId);
                                        });
                                      default:
                                        _changeManifest(
                                          revision,
                                          remove: action == 'delete',
                                        );
                                    }
                                  },
                                  itemBuilder: (_) => [
                                    if (_canEditFolders)
                                      const PopupMenuItem(
                                        value: 'folder',
                                        child: Text('In Ordner verschieben'),
                                      ),
                                    const PopupMenuItem(
                                      value: 'rename',
                                      child: Text('Umbenennen'),
                                    ),
                                    if (widget.folderSession == null)
                                      const PopupMenuItem(
                                        value: 'delete',
                                        child: Text('Manifest löschen'),
                                      ),
                                    if (_canEditFolders) ...[
                                      const PopupMenuItem(
                                        value: 'copy',
                                        child: Text('Kopieren'),
                                      ),
                                      const PopupMenuItem(
                                        value: 'select',
                                        child: Text('Auswählen'),
                                      ),
                                      const PopupMenuItem(
                                        value: 'trash',
                                        child: Text('In den Papierkorb'),
                                      ),
                                    ],
                                  ],
                                )
                              : null,
                        ),
              if (_selectedDirect.isNotEmpty &&
                  _canUpload &&
                  widget.catalog != null)
                TextButton.icon(
                  onPressed: _busy
                      ? null
                      : () => _encryptDirect([
                          for (final row in direct)
                            if (_selectedDirect.contains(row.document.ref))
                              row.document,
                        ]),
                  icon: const Icon(Icons.lock_outline),
                  label: Text(
                    '${_selectedDirect.length} Dateien verschlüsseln',
                  ),
                ),
              for (final row in direct) _directTile(row, online: _online),
              if (_logicalFiles.isEmpty &&
                  _files.isEmpty &&
                  direct.isEmpty &&
                  _finished &&
                  !_busy)
                const Text('Keine Dateien gefunden.'),
              if (_logicalFiles.isEmpty && !_gallery)
                for (final document in documents)
                  ListTile(
                    leading: const Icon(Icons.insert_drive_file_outlined),
                    title: const Text('Verschlüsselte Datei'),
                    onTap: _busy || !_online || !_canRestore
                        ? null
                        : () => _restore(document),
                    subtitle: Text(
                      localizations.formatMediumDate(document.sentAt.toLocal()),
                    ),
                  ),
              if (_online && !_finished)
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
    if (widget.syncVault == null) return dialog;
    return RefreshIndicator(
      onRefresh: _refreshVault,
      child: ScrollConfiguration(
        behavior: ScrollConfiguration.of(
          context,
        ).copyWith(physics: const AlwaysScrollableScrollPhysics()),
        child: dialog,
      ),
    );
  }
}
