import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:tvl_core/tvl_core.dart';

import '../../adapters/platform/document_sources.dart';
import '../../adapters/platform/windows_disk_space.dart';
import '../../adapters/sqlite/remote_catalog.dart';
import '../../services/encrypted_local_payload.dart';
import '../../services/local_vault.dart';
import '../../services/forum_folder_session.dart';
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

enum _PreviewAction { export, original }

Future<void> showTopicFiles(
  BuildContext context,
  StorageTransport? storage,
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
  (dialog) => FutureBuilder<void>(
    future: catalog?.whenClosed,
    builder: (_, _) {
      if (catalog?.isOpen == false) {
        return AlertDialog(
          content: const Text('Der Tresor ist gesperrt.'),
          actions: [
            TextButton(
              onPressed: Navigator.of(dialog).pop,
              child: const Text('Schließen'),
            ),
          ],
        );
      }
      return _TopicFilesDialog(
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
      );
    },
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
  final StorageTransport? storage;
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
  static const _viewPageSize = 50;
  int _viewPage = 0;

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
  RemoteManifestUpdates? _updates;
  StreamSubscription<void>? _folderChanges;
  StorageTransport get _storage =>
      widget.storage ?? widget.folderSession!.folders.storage;
  late final StreamSubscription<bool> _connection;
  var _changeSequence = 0;
  var _recheckAll = false;
  late bool _connected = widget.storage != null;
  bool get _online => _connected && _topicId > 0;
  VerifiedTelegramRestore? _verified;
  String? _verifiedFingerprint;
  final _retained = <String, EncryptedLocalPayload>{};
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
  int get _topicId =>
      widget.folderSession?.resolveTopic(widget.topic.ref.topicId) ??
      widget.topic.ref.topicId;
  StorageTopicRef get _topicRef =>
      (scope: widget.topic.ref.scope, topicId: _topicId);
  String? get _folderParent => _folderPath.lastOrNull;
  bool get _canEditFolders => widget.folderSession?.canQueue == true;

  final _selectedFiles = <String>{};
  bool _selecting = false;

  String _fileLabel(String id, String? revision, String fallback) =>
      widget.folderSession?.view.fileLabel(_topicId, id, revision, fallback) ??
      fallback;

  Future<void> _queueRename(String id, String revision, String fallback) =>
      _run(() async {
        final session = widget.folderSession;
        if (session == null || !_canEditFolders) return;
        final current = _fileLabel(id, revision, fallback);
        var value = current;
        final form = GlobalKey<FormState>();
        final selected = await showDialog<String>(
          context: context,
          builder: (dialog) => AlertDialog(
            title: const Text('Datei umbenennen'),
            content: Form(
              key: form,
              child: TextFormField(
                initialValue: current,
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
                onPressed: Navigator.of(dialog).pop,
                child: const Text('Abbrechen'),
              ),
              FilledButton(
                onPressed: () {
                  if (form.currentState!.validate())
                    Navigator.pop(dialog, value);
                },
                child: const Text('Speichern'),
              ),
            ],
          ),
        );
        if (selected == null || selected == current || !mounted) return;
        await session.queue([
          ForumFolderRecord.fileName(_topicId, id, selected, revision),
        ]);
        if (_online) unawaited(widget.syncVault?.call());
      });

  bool _shownInFolder(String id) {
    final folders = widget.folderSession?.view;
    return folders?.isFileHidden(_topicId, id) != true &&
        folders?.fileParent(_topicId, id) == _folderParent;
  }

  Future<void> _trashFiles(Iterable<String> ids) => _run(() async {
    final session = widget.folderSession;
    if (session == null || !_canEditFolders) return;
    final entries = ids.where(_shownInFolder).toList();
    await session.trashItems([
      for (final id in entries)
        ForumFolderRecord.trash(
          ForumFolderAction.trashFile,
          _topicId,
          id,
          _folderParent,
          null,
        ),
    ], defer: true);
    _selectedFiles.removeAll(entries);
    if (_online) unawaited(widget.syncVault?.call());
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
    await session.queue([
      ForumFolderRecord.folder(
        _topicId,
        id,
        record == null ? _folderParent : record.parent,
        edit.name,
        edit.icon,
        edit.color,
      ),
    ]);
    if (_online) unawaited(widget.syncVault?.call());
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
      session.view,
      sourceTopic: _topicId,
      kind: kind,
      sourceFolder: folder?.id,
      copy: copy,
    );
    if (target == null || !mounted || !_canEditFolders) return;
    final moving = ids.where(_shownInFolder).toList();
    if (copy || target.topic != _topicId) {
      await session.queueTransfers(
        sourceTopic: _topicId,
        kind: kind,
        sources: folder == null ? moving : [folder.id],
        target: target,
        copy: copy,
      );
      if (!mounted) return;
      _selectedFiles.clear();
      _selecting = false;
      setState(() => _status = 'Transfer vorgemerkt.');
      if (_online) unawaited(widget.syncVault?.call());
      return;
    }
    final folders = session.view;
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
      await session.queue([
        ForumFolderRecord.folder(
          _topicId,
          folder.id!,
          target.parent,
          folder.name!,
          folder.icon,
          folder.color,
        ),
      ]);
      if (_online) unawaited(widget.syncVault?.call());
      return;
    }
    await session.queue([
      for (final id in moving)
        if (target.parent != folders.fileParent(_topicId, id))
          ForumFolderRecord.file(_topicId, id, target.parent),
    ]);
    _selectedFiles.removeAll(moving);
    if (_online) unawaited(widget.syncVault?.call());
    if (_selectedFiles.isEmpty) _selecting = false;
  });

  Widget _folderNavigation(
    ForumFolderSession session,
    Iterable<ForumFolderRecord> children,
  ) {
    final folders = session.view;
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
                        _viewPage = 0;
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
        for (final folder in children)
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
                    _viewPage = 0;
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
                    _run(() async {
                      await session.trashItems([
                        ForumFolderRecord.trash(
                          ForumFolderAction.trashFolder,
                          _topicId,
                          folder.id,
                          folder.parent,
                          null,
                        ),
                      ], defer: true);
                      if (_online) unawaited(widget.syncVault?.call());
                    });
                }
              },
              itemBuilder: (_) => [
                const PopupMenuItem(value: 'edit', child: Text('Anpassen')),
                const PopupMenuItem(value: 'move', child: Text('Verschieben')),
                const PopupMenuItem(value: 'copy', child: Text('Kopieren')),
                const PopupMenuItem(
                  value: 'trash',
                  child: Text('In den Papierkorb'),
                ),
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
    unawaited(_folderChanges?.cancel());
    unawaited(_updates?.dispose());
    unawaited(_connection.cancel());
    final verified = _verified;
    if (verified != null && !_exporting) _discard(verified);
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    if (widget.storage case final storage?) {
      _updates = RemoteManifestUpdates(
        storage,
        _topicRef,
        isVisible: _hasVisibleMessage,
        onInvalidated: _receiveChanges,
      );
    }
    _connection = widget.connectivity.listen(_setOnline);
    _folderChanges = widget.folderSession?.changes.listen((_) {
      if (!mounted) return;
      final folders = widget.folderSession!.view;
      setState(() {
        while (_folderPath.isNotEmpty &&
            folders.isFolderHidden(_topicId, _folderPath.last)) {
          _folderPath.removeLast();
          _viewPage = 0;
        }
      });
    });
    unawaited(_openFiles());
  }

  Future<void> _openFiles() async {
    if (widget.catalog != null) await _readCache();
    if (mounted && _online) await _run(_page);
  }

  bool _hasVisibleMessage(int id) =>
      _files.containsKey((topic: _topicRef, messageId: id)) ||
      _directFiles.containsKey((topic: _topicRef, messageId: id)) ||
      _cachedDirect.containsKey((topic: _topicRef, messageId: id)) ||
      _indexedMessages.contains(id);

  void _setOnline(bool online) {
    if (!mounted || _connected == online) return;
    setState(() {
      _connected = online;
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
          _rechecked.remove((topic: _topicRef, messageId: id));
        }
      }
      for (final id in update.messageIds) {
        final ref = (topic: _topicRef, messageId: id);
        _fileIssues.remove(ref);
        _directStatus.remove(ref);
        _contentVerified.remove(ref);
      }
    });
    if (_storage is StorageDirectFiles && _online) {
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
      final ref = (topic: _topicRef, messageId: id);
      StorageDocument? document;
      try {
        final item = await _storage.inspectDocument(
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
      await widget.catalog?.putDirectFiles(_topicRef, [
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
    final storage = _storage;
    final page = storage is StorageDirectFiles && storage is StorageTopicHistory
        ? await (storage as StorageTopicHistory).listTopicHistory(
            _topicRef,
            cursor: _cursor,
          )
        : await storage.listDocuments(_topicRef, cursor: _cursor);
    if (!mounted) return;
    final direct = [
      for (final item in page.items)
        if (TelegramDirectFiles.visible(item))
          (document: item, status: DirectFileStatus.unknown),
    ];
    if (direct.isNotEmpty)
      await widget.catalog?.putDirectFiles(_topicRef, direct);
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

  String _directKey(StorageDocument document) =>
      'direct/${document.ref.messageId}/${document.revision}';

  Future<EncryptedLocalPayload> _payload(String revision, int size) async {
    final id = await widget.catalog!.deriveTransferId(
      'offline-retained-v1',
      '${_topicRef.scope.accountId}/${_topicRef.scope.chatId}/$_topicId/$revision',
    );
    final root = await widget.vault!.directory();
    final separator = Platform.pathSeparator;
    return EncryptedLocalPayload(
      File('${root.path}${separator}offline-content-v1$separator$id.tvlf'),
      id,
      size,
    );
  }

  Future<void> _retain(
    File file,
    String name,
    String revision,
    int size,
  ) async {
    if (size > EncryptedLocalPayload.maxBytes ||
        await _freeBytes() < size + _cacheReserve) {
      throw const ProviderSpaceException();
    }
    final payload = await _payload(revision, size);
    final source = FileDocumentSource(file, name, size);
    try {
      await widget.catalog!.retainPayload(payload, source);
    } finally {
      await source.close();
    }
    if (mounted)
      setState(() {
        _retained[revision] = payload;
        _status = 'Verschlüsselt für die Offline-Nutzung gespeichert.';
      });
  }

  Future<void> _openRetained(String revision, String name, String? mime) =>
      _run(() async {
        final catalog = widget.catalog;
        final payload = _retained[revision];
        if (catalog == null || payload == null) return;
        final type = mime ?? '';
        final image =
            type.startsWith('image/') ||
            RegExp(
              r'\.(jpg|jpeg|png|gif|webp)$',
              caseSensitive: false,
            ).hasMatch(name);
        final text =
            type.startsWith('text/') ||
            RegExp(
              r'\.(txt|md|csv|json)$',
              caseSensitive: false,
            ).hasMatch(name);
        if ((!image && !text) || payload.size > 16 * 1024 * 1024) {
          await _exportOfflinePayload(payload, name);
          return;
        }
        Future<void> export() => _exportOfflinePayload(payload, name);
        if (image && await _showThumbnail(revision, name, export: export)) {
          return;
        }
        final bytes = await catalog.previewPayload(payload);
        try {
          if (image) await _cacheThumbnail(revision, bytes);
          if (mounted && catalog.isOpen)
            await _showPreviewBytes(bytes, name, image: image, export: export);
        } finally {
          bytes.fillRange(0, bytes.length, 0);
        }
      });

  Future<void> _exportOfflinePayload(
    EncryptedLocalPayload payload,
    String name,
  ) async {
    final catalog = widget.catalog!;
    TvlManifest.checkName(name);
    final approved = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: const Text('Offline-Datei exportieren'),
        content: Text(name),
        actions: [
          TextButton(
            onPressed: Navigator.of(dialog).pop,
            child: const Text('Abbrechen'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialog, true),
            child: const Text('Speichern'),
          ),
        ],
      ),
    );
    if (approved != true || !mounted || !catalog.isOpen) return;
    final target = Platform.isWindows
        ? await getDirectoryPath(confirmButtonText: 'Zielordner auswählen')
        : null;
    if (!mounted || !catalog.isOpen || Platform.isWindows && target == null)
      return;
    if (await _freeBytes() < payload.size + _cacheReserve)
      throw const ProviderSpaceException();
    final stage = await TelegramRestoreExportStage.create(
      await TelegramRestoreJobs.restoreScratchDirectory(),
    );
    try {
      final file = File(
        '${stage.directory.path}${Platform.pathSeparator}$name',
      );
      await catalog.exportPayload(payload, file);
      if (!mounted || !catalog.isOpen) return;
      if (Platform.isWindows) {
        await exportVerifiedWindowsFile(
          source: file,
          destination: target!,
          name: name,
        );
      } else if (!await const NativeDocumentSources().export([file.path])) {
        return;
      }
      if (mounted) setState(() => _status = 'Offline-Datei exportiert.');
    } finally {
      await stage.discard();
    }
  }

  Future<void> _directFileAction(
    StorageDocument document, {
    required bool export,
    bool retain = false,
  }) => _run(() async {
    final direct = TelegramDirectFiles(_storage, availableBytes: _freeBytes);
    final mime = document.mimeType ?? '';
    final video =
        document.mediaKind == StorageMediaKind.video ||
        mime.startsWith('video/');
    final image =
        document.mediaKind == StorageMediaKind.photo ||
        const {
          'image/jpeg',
          'image/png',
          'image/gif',
          'image/webp',
        }.contains(mime);
    final revision = image && document.revision != null
        ? _directKey(document)
        : null;
    if (!export &&
        !retain &&
        !video &&
        revision != null &&
        await _showThumbnail(revision, document.name)) {
      return;
    }
    try {
      await direct.use(document, (file) async {
        if (!mounted) return;
        await _rememberDirectStatus(document, DirectFileStatus.plaintext);
        if (!mounted) return;
        if (retain) {
          await _retain(
            file,
            document.name,
            _directKey(document),
            document.size!,
          );
          return;
        }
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
        final text = mime.startsWith('text/');
        if (!image && !text) {
          setState(
            () => _status = 'Für diesen Dateityp ist der Export verfügbar.',
          );
          return;
        }
        await _showFilePreview(
          file,
          document.name,
          image: image,
          revision: revision,
        );
      }, maximum: retain || export || video && _mobile ? null : 16 * 1024 * 1024);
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

  Future<String> _thumbnailId(
    LocalCatalog catalog,
    String revision,
  ) => catalog.deriveTransferId(
    'image-thumbnail-v1',
    '${_topicRef.scope.accountId}/${_topicRef.scope.chatId}/$_topicId/$revision',
  );

  Future<bool> _showThumbnail(
    String revision,
    String name, {
    Future<void> Function()? export,
  }) async {
    final catalog = widget.catalog;
    if (catalog == null || !catalog.isOpen) return false;
    final Uint8List? bytes;
    try {
      bytes = await catalog.readThumbnail(
        await _thumbnailId(catalog, revision),
      );
    } on Exception {
      return false;
    } on StateError {
      return false;
    }
    if (bytes == null) return false;
    try {
      if (mounted && catalog.isOpen) {
        final original = await _showPreviewBytes(
          bytes,
          name,
          image: true,
          export: export,
          thumbnail: true,
        );
        return !original || !mounted || !catalog.isOpen;
      }
      return true;
    } finally {
      bytes.fillRange(0, bytes.length, 0);
    }
  }

  Future<void> _cacheThumbnail(String revision, Uint8List bytes) async {
    final catalog = widget.catalog;
    if (catalog == null || !catalog.isOpen) return;
    ui.ImmutableBuffer? buffer;
    ui.ImageDescriptor? descriptor;
    ui.Codec? codec;
    ui.Image? image;
    try {
      buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
      descriptor = await ui.ImageDescriptor.encoded(buffer);
      if (descriptor.width * descriptor.height > 32 * 1024 * 1024) return;
      final longest = max(descriptor.width, descriptor.height);
      final scale = min(1.0, 384 / longest);
      codec = await descriptor.instantiateCodec(
        targetWidth: max(1, (descriptor.width * scale).round()),
        targetHeight: max(1, (descriptor.height * scale).round()),
      );
      image = (await codec.getNextFrame()).image;
      final png = await image.toByteData(format: ui.ImageByteFormat.png);
      if (png != null && catalog.isOpen) {
        final data = png.buffer.asUint8List(
          png.offsetInBytes,
          png.lengthInBytes,
        );
        try {
          await catalog.writeThumbnail(
            await _thumbnailId(catalog, revision),
            data,
          );
        } finally {
          data.fillRange(0, data.length, 0);
        }
      }
    } on Exception {
      // Cache I/O or an unsupported image must not prevent normal preview.
    } on StateError {
      // The vault can lock while an image is being decoded.
    } finally {
      image?.dispose();
      codec?.dispose();
      descriptor?.dispose();
      buffer?.dispose();
    }
  }

  Future<void> _showFilePreview(
    File file,
    String name, {
    required bool image,
    String? revision,
  }) async {
    final bytes = await file.readAsBytes();
    try {
      if (revision != null) await _cacheThumbnail(revision, bytes);
      if (mounted) await _showPreviewBytes(bytes, name, image: image);
    } finally {
      bytes.fillRange(0, bytes.length, 0);
    }
  }

  Future<bool> _showPreviewBytes(
    Uint8List bytes,
    String name, {
    required bool image,
    Future<void> Function()? export,
    bool thumbnail = false,
  }) async {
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
      final action = await showDialog<_PreviewAction>(
        context: context,
        builder: (dialog) => FutureBuilder<void>(
          future: widget.catalog?.whenClosed,
          builder: (_, _) {
            if (widget.catalog?.isOpen == false) {
              bytes.fillRange(0, bytes.length, 0);
              return AlertDialog(
                content: const Text('Der Tresor ist gesperrt.'),
                actions: [
                  TextButton(
                    onPressed: Navigator.of(dialog).pop,
                    child: const Text('Schließen'),
                  ),
                ],
              );
            }
            return AlertDialog(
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
                if (thumbnail)
                  TextButton(
                    onPressed: () =>
                        Navigator.pop(dialog, _PreviewAction.original),
                    child: const Text('Original anzeigen'),
                  ),
                if (export != null)
                  TextButton(
                    onPressed: () =>
                        Navigator.pop(dialog, _PreviewAction.export),
                    child: const Text('Exportieren'),
                  ),
                TextButton(
                  onPressed: () => Navigator.pop(dialog),
                  child: const Text('Schließen'),
                ),
              ],
            );
          },
        ),
      );
      if (action == _PreviewAction.export && mounted) await export?.call();
      return action == _PreviewAction.original;
    } finally {
      await provider?.evict();
    }
  }

  Future<void> _rememberDirectStatus(
    StorageDocument document,
    DirectFileStatus status,
  ) async {
    await widget.catalog?.putDirectFiles(_topicRef, [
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
    final canOrganize = !_busy && _canEditFolders && document.revision != null;
    final id = TelegramDirectFiles.id(document);
    final offlineKey = _directKey(document);
    final label = _fileLabel(id, document.revision, document.name);
    final retained = _retained.containsKey(offlineKey);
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
      title: Text(label),
      subtitle: Text(
        [
          if (document.size case final size?)
            '${MaterialLocalizations.of(context).formatDecimal(size)} Bytes',
          if (document.mimeType case final mime? when mime.isNotEmpty) mime,
          if (retained)
            'Offline gespeichert'
          else if (!online)
            'Inhalt offline nicht verfügbar',
          known.label,
        ].join(' · '),
      ),
      selected: _selectedDirect.contains(document.ref),
      onTap: canUse
          ? () => _directFileAction(document, export: false)
          : retained && !_busy
          ? () => _openRetained(offlineKey, document.name, document.mimeType)
          : null,
      trailing: canUse || canOrganize
          ? PopupMenuButton<String>(
              tooltip: 'Dateiaktionen',
              onSelected: (action) {
                switch (action) {
                  case 'rename':
                    _queueRename(id, document.revision!, document.name);
                  case 'retain':
                    _directFileAction(document, export: false, retain: true);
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
                if (canUse &&
                    widget.catalog != null &&
                    document.size != null &&
                    document.revision != null)
                  const PopupMenuItem(
                    value: 'retain',
                    child: Text('Offline behalten'),
                  ),
                if (canOrganize) ...[
                  const PopupMenuItem(
                    value: 'rename',
                    child: Text('Umbenennen'),
                  ),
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
    final direct = TelegramDirectFiles(_storage, availableBytes: _freeBytes);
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
        _topicRef,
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

  Future<void> _queueUpload() => _run(() async {
    final session = widget.folderSession;
    if (session == null || !session.canQueue) return;
    final free = await _freeBytes();
    if (!mounted || free < _cacheReserve + 1024)
      throw const ProviderSpaceException();
    final List<DocumentSource> documents;
    if (_mobile) {
      documents = await const NativeDocumentSources().pick(multiple: false);
    } else {
      final selected = await openFile();
      documents = selected == null
          ? []
          : [
              FileDocumentSource(
                File(selected.path),
                selected.name,
                await selected.length(),
              ),
            ];
    }
    try {
      for (final source in documents) {
        if (!mounted) return;
        if (source.size + _cacheReserve > free)
          throw const ProviderSpaceException();
        final capacity = min(
          TvlArchive.defaultFragmentBytes,
          free - source.size - _cacheReserve,
        );
        if (capacity < 1024) throw const ProviderSpaceException();
        await session.queueUpload(
          topic: _topicId,
          parent: _folderParent,
          source: source,
          fragmentBytes: capacity,
        );
        if (mounted)
          setState(() => _status = 'Upload verschlüsselt vorgemerkt.');
      }
    } finally {
      await _closeDocuments(documents);
    }
    if (documents.isNotEmpty) unawaited(widget.syncVault?.call());
  });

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
      final service = TelegramUploadJobs(
        vault,
        _storage,
        catalog: widget.catalog,
      );
      final document = documents.singleOrNull;
      if (loadPending) {
        final jobs = await service.pending(
          password: password,
          topic: _topicRef,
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
              topic: _topicRef,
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
              final original = await _storage.inspectDocument(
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
            topic: _topicRef,
            fileId: choice.id,
            placeFolder: placeFolder,
          );
          if (mounted) setState(() => _job = choice.id);
        } else {
          _markUploadStarted();
          final pending = await service.resumePending(
            password: password,
            topic: _topicRef,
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
          topic: _topicRef,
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
          topic: _topicRef,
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
    _storage,
    availableBytes: Platform.isWindows
        ? () async => windowsAvailableBytes(
            await TelegramRestoreJobs.restoreScratchDirectory(),
          )
        : const NativeDocumentSources().availableCacheBytes,
  );

  Future<void> _readCache() => _run(() async {
    if (_topicId < 0) return;
    final catalog = widget.catalog;
    final StoragePage<CachedRemoteManifest, RemoteCatalogCursor> result;
    if (_cacheEnd) {
      result = const StoragePage([], null);
    } else if (catalog != null) {
      result = await catalog.cachedManifests(_topicRef, after: _cacheCursor);
    } else {
      final vault = widget.vault;
      if (vault == null || !await vault.exists() || !mounted) return;
      final password = await showLocalVaultPassword(context);
      if (!mounted || password == null) return;
      result = await _restoreWorker(vault).cachedPage(
        password: password,
        topic: _topicRef,
        after: _cacheCursor,
        isCancelled: () => !mounted,
      );
    }
    final direct = _directCacheEnd
        ? null
        : await widget.catalog?.cachedDirectFiles(
            _topicRef,
            after: _directCacheCursor,
          );
    if (catalog != null && widget.vault != null) {
      final candidates = {
        for (final item in result.items) item.fingerprint: item.metadata.size,
        for (final item in direct?.items ?? const <CachedDirectFile>[])
          if (item.document.size case final size?
              when item.document.revision != null)
            _directKey(item.document): size,
      };
      for (final candidate in candidates.entries) {
        if (!mounted || !catalog.isOpen) return;
        final payload = await _payload(candidate.key, candidate.value);
        if (await payload.file.exists()) _retained[candidate.key] = payload;
      }
    }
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
        topic: _topicRef,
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
    final retained = _retained.containsKey(row.fingerprint);
    final subtitle = retained
        ? 'Offline gespeichert'
        : !_online || checked == null
        ? (_online
              ? 'Gespeichert · Telegram-Stand ungeprüft'
              : 'Inhalt offline nicht verfügbar')
        : revision == null
        ? 'Aktuelles Manifest konnte nicht verifiziert werden'
        : 'Manifest geprüft · Fragmente noch ungeprüft';
    return ListTile(
      leading: const Icon(Icons.history),
      title: Text(_fileLabel(row.objectId, row.fingerprint, row.metadata.name)),
      subtitle: Text(subtitle),
      trailing: !_online
          ? _canEditFolders && !_busy
                ? PopupMenuButton<String>(
                    tooltip: 'Dateiaktionen',
                    onSelected: (action) {
                      if (action == 'move') {
                        _transferItems([row.objectId], copy: false);
                      } else {
                        _trashFiles([row.objectId]);
                      }
                    },
                    itemBuilder: (_) => const [
                      PopupMenuItem(value: 'move', child: Text('Verschieben')),
                      PopupMenuItem(
                        value: 'trash',
                        child: Text('In den Papierkorb'),
                      ),
                    ],
                  )
                : null
          : IconButton(
              onPressed: _busy ? null : () => _recheckCached(row),
              tooltip: 'Telegram-Stand prüfen',
              icon: const Icon(Icons.refresh),
            ),
      onTap: _busy
          ? null
          : !_online && retained
          ? () => _openRetained(
              row.fingerprint,
              row.metadata.name,
              row.metadata.mime,
            )
          : !_online || revision == null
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
      topic: _topicRef,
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
    final fingerprint = await RemoteManifestIndex.fingerprint(
      await LocalVault.openSodium(),
      verified.manifest,
    );
    if (!mounted) {
      await _discard(verified);
      return;
    }
    setState(() {
      _verified = verified;
      _verifiedFingerprint = fingerprint;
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
      _topicRef.scope,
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
    _viewPage = 0;
    await _readCache();
  }

  static bool _mediaMime(String? mime) =>
      mime?.startsWith('image/') == true || mime?.startsWith('video/') == true;

  Iterable<CachedDirectFile> _directRows() sync* {
    for (final entry in _cachedDirect.entries) {
      final live = _directFiles[entry.key];
      yield live == null ? entry.value : _directRow(live);
    }
    for (final live in _directFiles.values) {
      if (!_cachedDirect.containsKey(live.ref)) yield _directRow(live);
    }
  }

  CachedDirectFile _directRow(StorageDocument document) {
    final cached = _cachedDirect[document.ref];
    return (
      document: document,
      status:
          _directStatus[document.ref] ??
          (cached?.document.revision == document.revision
              ? cached?.status
              : null) ??
          DirectFileStatus.unknown,
    );
  }

  @override
  Widget build(BuildContext context) {
    final localizations = MaterialLocalizations.of(context);
    const extraGiB =
        TelegramRestore.defaultMaxDeepScanExtraBytes ~/ (1024 * 1024 * 1024);
    var hasNext = false;
    List<T> page<T>(Iterable<T> rows) {
      final items = rows
          .skip(_viewPage * _viewPageSize)
          .take(_viewPageSize + 1)
          .toList();
      if (items.length > _viewPageSize) {
        hasNext = true;
        items.removeLast();
      }
      return items;
    }

    final session = widget.folderSession;
    final children = session == null
        ? const <ForumFolderRecord>[]
        : page(session.view.children(_topicId, _folderParent));
    final showCached = _showCache && (_logicalFiles.isEmpty || !_online);
    final cached = showCached
        ? page(
            _cached.values.where(
              (row) =>
                  _shownInFolder(row.objectId) &&
                  (!_gallery || _mediaMime(row.metadata.mime)),
            ),
          )
        : const <CachedRemoteManifest>[];
    final showLogical = _logicalFiles.isNotEmpty && (_online || !_showCache);
    final logical = showLogical
        ? page(
            _logicalFiles.values.where(
              (row) =>
                  _shownInFolder(row.objectId) &&
                  (!_gallery ||
                      row.revisions.any(
                        (revision) => _mediaMime(revision.manifest.mime),
                      )),
            ),
          )
        : const <RemoteManifestFile>[];
    final documents = _logicalFiles.isEmpty && !_gallery
        ? page(
            _files.values.where(
              (document) => _shownInFolder(document.name.substring(0, 32)),
            ),
          )
        : const <StorageDocument>[];
    final direct = _directRows().where(
      (row) =>
          _shownInFolder(TelegramDirectFiles.id(row.document)) &&
          (!_gallery || TelegramDirectFiles.isMedia(row.document)),
    );
    final directPage = page(direct);
    final dialog = PopScope(
      canPop: !_busy,
      child: AlertDialog(
        scrollable: true,
        title: Text(
          _folderParent == null
              ? widget.folderSession?.view.topic(_topicId)?.name ??
                    widget.topic.name
              : widget.folderSession?.view
                        .folder(_topicId, _folderParent!)
                        ?.name ??
                    widget.folderSession?.view.topic(_topicId)?.name ??
                    widget.topic.name,
        ),
        content: SizedBox(
          width: 460,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (_busy) const LinearProgressIndicator(),
              if (session != null) _folderNavigation(session, children),
              if (_online
                  ? _storage is StorageDirectFiles
                  : _cachedDirect.isNotEmpty)
                FilterChip(
                  selected: _gallery,
                  avatar: const Icon(Icons.photo_library_outlined),
                  label: const Text('Galerie'),
                  onSelected: _busy
                      ? null
                      : (value) => setState(() {
                          _gallery = value;
                          _viewPage = 0;
                        }),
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
                if (_verifiedFingerprint case final fingerprint?
                    when widget.catalog != null)
                  TextButton.icon(
                    onPressed: _busy
                        ? null
                        : () => _run(
                            () => _retain(
                              verified.files.single,
                              verified.manifest.name,
                              fingerprint,
                              verified.manifest.size,
                            ),
                          ),
                    icon: const Icon(Icons.offline_pin_outlined),
                    label: const Text('Offline behalten'),
                  ),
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
                            } else if (_verifiedFingerprint case final revision?
                                when await _showThumbnail(
                                  revision,
                                  verified.manifest.name,
                                )) {
                              return;
                            } else if (await file.length() <=
                                16 * 1024 * 1024) {
                              await _showFilePreview(
                                file,
                                verified.manifest.name,
                                image: true,
                                revision: _verifiedFingerprint,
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
                          _storage,
                          widget.topic,
                          widget.vault!,
                          workspace: widget.workspace,
                          alreadyBound: widget.backupBound,
                          bind: () => widget.bindBackup(_topicRef),
                        ),
                  child: const Text('Ordner-Backups öffnen'),
                ),
              if (widget.folderSession?.canQueue == true &&
                  (Platform.isWindows || _mobile) &&
                  !widget.topic.isClosed)
                FilledButton.icon(
                  onPressed: _busy ? null : _queueUpload,
                  icon: const Icon(Icons.upload_outlined),
                  label: Text(_online ? 'Datei hochladen' : 'Upload vormerken'),
                ),
              if (_canUpload && (widget.folderSession == null || _job != null))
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
              if (showCached) ...[
                if (cached.isEmpty && _viewPage == 0)
                  const Text('Keine gespeicherten Namen.'),
                for (final row in cached) _cachedEntry(row),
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
              for (final row in logical)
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
                      title: Text(
                        _fileLabel(
                          row.objectId,
                          revision.fingerprint,
                          revision.manifest.name,
                        ),
                      ),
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
                          _selecting && _selectedFiles.contains(row.objectId),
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
                                  !_busy && _online && !widget.topic.isClosed,
                              tooltip: 'Dateiaktionen',
                              onSelected: (action) {
                                switch (action) {
                                  case 'folder':
                                    _transferItems([row.objectId], copy: false);
                                  case 'copy':
                                    _transferItems([row.objectId], copy: true);
                                  case 'trash':
                                    _trashFiles([row.objectId]);
                                  case 'select':
                                    setState(() {
                                      _selecting = true;
                                      _selectedFiles.add(row.objectId);
                                    });
                                  case 'rename'
                                      when widget.folderSession != null:
                                    _queueRename(
                                      row.objectId,
                                      revision.fingerprint,
                                      revision.manifest.name,
                                    );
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
              for (final row in directPage) _directTile(row, online: _online),
              if (_logicalFiles.isEmpty &&
                  _files.isEmpty &&
                  directPage.isEmpty &&
                  _viewPage == 0 &&
                  _finished &&
                  !_busy)
                const Text('Keine Dateien gefunden.'),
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
              if (_viewPage > 0 || hasNext)
                Wrap(
                  children: [
                    TextButton(
                      onPressed: _busy || _viewPage == 0
                          ? null
                          : () => setState(() => _viewPage--),
                      child: const Text('Vorherige Seite'),
                    ),
                    TextButton(
                      onPressed: _busy || !hasNext
                          ? null
                          : () => setState(() => _viewPage++),
                      child: const Text('Nächste Seite'),
                    ),
                  ],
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
