import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart'
    show
        HapticFeedback,
        HardwareKeyboard,
        KeyDownEvent,
        KeyEvent,
        LogicalKeyboardKey;
import 'package:tvl_core/tvl_core.dart';

import '../../adapters/platform/native_telegram_storage.dart';
import '../../adapters/sqlite/catalog_repository.dart';
import '../../app/tevelum_design.dart';
import '../../services/idle_vault_catalogs.dart';
import '../../services/local_catalog.dart';
import '../../services/local_vault.dart';
import '../../services/storage_transport.dart';
import '../../services/telegram_workspace.dart';
import '../../services/vault_quick_access.dart';
import '../settings/storage_topics_dialog.dart';
import 'change_vault_password_dialog.dart';
import 'folder_destination_dialog.dart';
import 'gallery_grid.dart';
import 'gallery_thumbnail.dart';
import 'file_visibility_dialog.dart';
import 'local_file_actions.dart';
import 'vault_operation_dialog.dart';
import 'vault_protection_dialog.dart';
import 'virtual_topics.dart';

enum _FileAction { favorite, hide, trash }

enum _FolderAction {
  rename('Umbenennen', Icons.drive_file_rename_outline),
  move('Verschieben', Icons.drive_file_move_outline),
  iconChoice('Ordnersymbol ändern', Icons.folder_special_outlined),
  gallery('Galerie', Icons.photo_library_outlined),
  favorite('Favorit', Icons.star_outline),
  delete('Löschen', Icons.delete_outline);

  const _FolderAction(this.label, this.icon);

  final String label;
  final IconData icon;
}

extension on CatalogFolderIcon {
  (String, IconData) get presentation => switch (this) {
    CatalogFolderIcon.work => ('Arbeit', Icons.work_outline),
    CatalogFolderIcon.travel => ('Reisen', Icons.flight_outlined),
    CatalogFolderIcon.photos => ('Fotos', Icons.photo_library_outlined),
    CatalogFolderIcon.music => ('Musik', Icons.library_music_outlined),
    CatalogFolderIcon.archive => ('Archiv', Icons.archive_outlined),
  };
}

enum _CatalogSort {
  catalog('Katalogreihenfolge'),
  ascending('Name A–Z'),
  descending('Name Z–A'),
  newest('Zuletzt hochgeladen');

  const _CatalogSort(this.label);

  final String label;

  int compare(CatalogItem left, CatalogItem right) {
    final kind = left.kind.index.compareTo(right.kind.index);
    if (kind != 0) return kind;
    if (this == newest) {
      final uploaded = left.uploaded;
      final other = right.uploaded;
      if (uploaded == null && other != null) return 1;
      if (uploaded != null && other == null) return -1;
      if (uploaded != null && other != null) {
        final date = other.compareTo(uploaded);
        if (date != 0) return date;
      }
    }
    final name = left.name.toLowerCase().compareTo(right.name.toLowerCase());
    if (name != 0) return this == descending ? -name : name;
    return left.id.compareTo(right.id);
  }
}

class LocalCatalogView extends StatefulWidget {
  const LocalCatalogView({
    super.key,
    required this.vault,
    this.telegram,
    this.active = true,
    this.idleCatalogs,
  });

  final LocalVault vault;
  final TelegramWorkspace? telegram;
  final bool active;
  final IdleVaultCatalogs? idleCatalogs;

  @override
  State<LocalCatalogView> createState() => _LocalCatalogViewState();
}

class _LocalCatalogViewState extends State<LocalCatalogView> {
  static const _pageSize = 50;
  static const _sortLimit = 1000;
  LocalCatalog? _catalog;
  final _folders = <CatalogItem>[];
  final _search = TextEditingController();
  final _searchFocus = FocusNode();
  final _rows = <CatalogItem>[];
  final _selectedFiles = <String>{};
  bool _selectingFiles = false;
  Timer? _searchDebounce;
  var _searchPending = false;
  var _busy = false;
  var _cloudDialogOpen = false;
  var _pageVersion = 0;
  var _hasMore = false;
  var _sort = _CatalogSort.catalog;
  var _sortOverflow = false;
  var _visibleRows = _pageSize;
  (String, String?)? _loadedScope;
  String? _problem;
  var _quickAccessEnabled = false;
  var _protectionKnown = !Platform.isIOS;
  Future<StorageScope?>? _cloudGroup;
  StorageScope? _trashScope;
  Timer? _trashSyncTimer;
  bool _syncingTrash = false;
  bool _trashSyncPending = false;
  int _trashBindingGeneration = 0;
  StorageTopicRef? _watchedBackup;
  StreamSubscription<({bool online, int? account})>? _trashConnection;
  StreamSubscription<String?>? _trashBindings;
  StreamSubscription<StorageChange>? _trashDocuments;

  VaultQuickAccess get _quickAccess => VaultQuickAccess(widget.vault);

  String? get _parent => _folders.lastOrNull?.id;
  (String, String?) get _scope => (_search.text.trim(), _parent);

  @override
  void initState() {
    super.initState();
    if (Platform.isIOS) unawaited(_readQuickAccess());
    if (widget.idleCatalogs != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_resumeIdleCatalog());
      });
    }
    if (widget.telegram case final workspace?) {
      if (workspace.liveApproved && workspace.auth.state.onlineReady) {
        _refreshCloudGroup();
      }
      _trashConnection = workspace.auth.states
          .map((state) => (online: state.onlineReady, account: state.accountId))
          .distinct()
          .listen((state) {
            if (!mounted) return;
            setState(_refreshCloudGroup);
            if (!state.online) _invalidateTrashBinding();
            final bound = _trashScope;
            if (state.account != null && bound?.accountId != state.account) {
              _reloadGroupVisibility();
            }
            _queueTrashSync();
          });
      _trashBindings = workspace.bindingChanges.listen((id) {
        if (!mounted || id != widget.vault.id) return;
        setState(_refreshCloudGroup);
        _invalidateTrashBinding();
        _queueTrashSync();
        _reloadGroupVisibility();
      });
    }
  }

  @override
  void didUpdateWidget(covariant LocalCatalogView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (Platform.isIOS && widget.active && !oldWidget.active) {
      unawaited(_readQuickAccess());
    }
  }

  void _refreshCloudGroup() {
    final workspace = widget.telegram;
    _cloudGroup = workspace != null && workspace.auth.state.onlineReady
        ? _readCloudGroup(workspace)
        : null;
  }

  Future<StorageScope?> _readCloudGroup(TelegramWorkspace workspace) async {
    try {
      return await workspace.readGroup(vaultId: widget.vault.id);
    } on Object {
      return null;
    }
  }

  void _reloadGroupVisibility() {
    if (!mounted || _catalog == null) return;
    _pageVersion++;
    setState(() {
      _trashScope = null;
      _rows.clear();
      _loadedScope = null;
      _stopFileSelection();
    });
    if (_busy) {
      _searchPending = true;
    } else {
      unawaited(_act(_load));
    }
  }

  Future<void> _resumeIdleCatalog() async {
    final idle = widget.idleCatalogs;
    if (idle == null || !widget.active || _catalog != null || _busy) return;
    if (Platform.isIOS && !_protectionKnown) await _readQuickAccess();
    if (!mounted || !widget.active || _busy || _catalog != null) return;
    if (!_protectionKnown || _quickAccessEnabled) {
      idle.discard(widget.vault.id);
      return;
    }
    final catalog = idle.take(widget.vault.id);
    if (catalog != null) await _openCatalog(() async => catalog);
  }

  Future<void> _readQuickAccess() async {
    try {
      final enabled = await _quickAccess.enabled();
      if (mounted) {
        setState(() {
          _quickAccessEnabled = enabled;
          _protectionKnown = true;
        });
      }
    } on FileSystemException {
      // The password remains available when the display preference fails.
    }
  }

  @override
  void dispose() {
    _searchDebounce?.cancel();
    _trashSyncTimer?.cancel();
    _invalidateTrashBinding();
    unawaited(_trashConnection?.cancel());
    unawaited(_trashBindings?.cancel());
    _search.dispose();
    _searchFocus.dispose();
    final catalog = _catalog;
    if (catalog != null) {
      final idle = widget.idleCatalogs;
      if (idle != null &&
          _protectionKnown &&
          !_quickAccessEnabled &&
          !_busy &&
          !_syncingTrash) {
        idle.keep(widget.vault.id, catalog);
      } else {
        unawaited(_closeCatalog(catalog));
      }
    }
    super.dispose();
  }

  static Future<void> _closeCatalog(LocalCatalog catalog) async {
    try {
      await catalog.close();
    } on Object {
      // The worker closes its SQLite connection when it exits.
    }
  }

  Future<void> _unlock() async {
    if (_busy) return;
    await withVaultOperationCredential(
      context,
      widget.vault,
      (credential) => _openCatalog(
        () => LocalCatalog.unlockWithCredential(widget.vault, credential),
      ),
    );
  }

  Future<void> _openWithDeviceProtection() => _openCatalog(
    () => LocalCatalog.unlockWithDeviceProtection(widget.vault, _quickAccess),
  );

  Future<void> _openCatalog(Future<LocalCatalog> Function() open) =>
      _act(() async {
        final catalog = await open();
        if (!mounted) {
          await _closeCatalog(catalog);
          return;
        }
        setState(() => _catalog = catalog);
        await _load();
        _queueTrashSync();
      });

  Future<void> _configureQuickAccess() async {
    if (_busy) return;
    final changed = await showVaultProtectionSettings(context, widget.vault);
    if (changed && mounted) await _readQuickAccess();
  }

  Future<void> _act(Future<void> Function() run) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _problem = null;
    });
    try {
      await run();
    } on TvlException catch (error) {
      if (!mounted) return;
      setState(
        () => _problem = error.code == TvlErrorCode.authenticationFailed
            ? 'Das Tresorpasswort ist falsch.'
            : 'Der lokale Katalog ist nicht zugänglich.',
      );
    } on CatalogException catch (error) {
      if (!mounted) return;
      setState(
        () => _problem = switch (error.code) {
          CatalogError.conflict =>
            'Der Ordner enthält Einträge oder wurde geändert.',
          CatalogError.invalidTree =>
            'Der Ordner kann hier nicht abgelegt werden.',
          CatalogError.limit => 'Die Eingabe überschreitet ein Kataloglimit.',
          _ => 'Der lokale Katalog konnte nicht geändert werden.',
        },
      );
    } on Object {
      if (mounted)
        setState(() => _problem = 'Der lokale Katalog ist nicht zugänglich.');
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        if (_searchPending) {
          _searchPending = false;
          unawaited(_act(_load));
        }
      }
    }
  }

  Future<void> _load({bool next = false}) async {
    final catalog = _catalog;
    final scope = _scope;
    if (catalog == null || (next && _loadedScope != scope)) return;
    final sorted = _sort != _CatalogSort.catalog && !_sortOverflow;
    if (next && sorted) {
      setState(() => _visibleRows += _pageSize);
      return;
    }
    final version = ++_pageVersion;
    final (text, parent) = scope;
    bool isCurrent() => mounted && version == _pageVersion && scope == _scope;

    StorageScope? trashScope = _trashScope;
    try {
      trashScope = await widget.telegram?.readGroup(vaultId: widget.vault.id);
    } on Object {
      // A temporarily inaccessible binding must leave local files usable.
    }
    if (!isCurrent()) return;
    if (next && trashScope != _trashScope) {
      await _load();
      return;
    }
    final page = await _readPage(
      catalog,
      text,
      parent,
      next ? _rows : const [],
      trashScope,
    );
    if (!isCurrent()) return;
    var rows = page;
    var overflow = next && _sortOverflow;
    if (!next && _sort != _CatalogSort.catalog) {
      final matches = [...page];
      var batch = page;
      while (batch.length >= _pageSize) {
        batch = await _readPage(catalog, text, parent, matches, trashScope);
        if (!isCurrent()) return;
        if (matches.length + batch.length > _sortLimit) {
          overflow = true;
          break;
        }
        matches.addAll(batch);
      }
      if (!overflow) rows = matches..sort(_sort.compare);
    }
    setState(() {
      if (!next) {
        _rows.clear();
        _visibleRows = _pageSize;
      }
      _rows.addAll(rows);
      _loadedScope = scope;
      _trashScope = trashScope;
      _sortOverflow = overflow;
      _hasMore = page.length >= _pageSize;
    });
  }

  Future<List<CatalogItem>> _readPage(
    LocalCatalog catalog,
    String text,
    String? parent,
    List<CatalogItem> previous,
    StorageScope? trashScope,
  ) async {
    if (text.isNotEmpty) {
      final last = previous.lastOrNull;
      return catalog.search(
        text,
        after: last == null ? null : (kind: last.kind, id: last.id),
        trashScope: trashScope,
      );
    }
    // Folders sort before files. Continue each list using its own cursor.
    final lastFolder = previous
        .where((row) => row.kind == CatalogItemKind.folder)
        .lastOrNull;
    final lastFile = previous
        .where((row) => row.kind == CatalogItemKind.file)
        .lastOrNull;
    final folders = lastFile == null
        ? await catalog.children(
            CatalogItemKind.folder,
            parent: parent,
            after: lastFolder == null
                ? null
                : (order: lastFolder.order, id: lastFolder.id),
          )
        : const <CatalogItem>[];
    final files = folders.length < _pageSize
        ? await catalog.children(
            CatalogItemKind.file,
            parent: parent,
            trashScope: trashScope,
            after: lastFile == null
                ? null
                : (order: lastFile.order, id: lastFile.id),
          )
        : const <CatalogItem>[];
    return [...folders, ...files];
  }

  void _selectSort(_CatalogSort sort) {
    if (_busy || sort == _sort) return;
    setState(() {
      _sort = sort;
      _rows.clear();
      _hasMore = false;
      _sortOverflow = false;
    });
    unawaited(_act(_load));
  }

  void _navigate([CatalogItem? child]) {
    if (_busy) return;
    if (Theme.of(context).platform == TargetPlatform.iOS) {
      unawaited(HapticFeedback.selectionClick());
    }
    _searchDebounce?.cancel();
    unawaited(
      _act(() async {
        final path = child != null && _search.text.trim().isNotEmpty
            ? await _catalog?.folderPath(child.id)
            : null;
        if (!mounted) return;
        setState(() {
          _search.clear();
          _stopFileSelection();
          if (path != null) {
            _folders
              ..clear()
              ..addAll(path);
          } else if (child != null) {
            _folders.add(child);
          } else if (_folders.isNotEmpty) {
            _folders.removeLast();
          }
        });
        await _load();
      }),
    );
  }

  Future<void> _register(
    TvlManifest manifest,
    String? parent,
    Uint8List? thumbnail,
  ) async {
    final catalog = _catalog;
    if (catalog == null) return;
    await catalog.putFile(manifest, parent: parent, thumbnail: thumbnail);
    await _load();
  }

  Future<void> _edit([CatalogItem? item]) async {
    final catalog = _catalog;
    if (_busy || catalog == null) return;
    final name = await showDialog<String>(
      context: context,
      builder: (_) => _FolderNameDialog(initial: item?.name),
    );
    if (name == null || !mounted) return;
    await _act(() async {
      if (item == null) {
        await catalog.createFolder(name, parent: _parent);
      } else {
        await catalog.renameFolder(item.id, name);
      }
      await _load();
    });
  }

  Future<void> _move(CatalogItem item) async {
    final catalog = _catalog;
    if (_busy || catalog == null) return;
    final target = await showCatalogFolderDestination(
      context,
      catalog,
      excludedId: item.id,
    );
    if (target == null || !mounted || target.parent == item.parent) return;
    await _act(() async {
      await catalog.moveFolder(
        item.id,
        parent: target.parent,
        order: item.order,
      );
      await _load();
    });
  }

  void _stopFileSelection() {
    _selectingFiles = false;
    _selectedFiles.clear();
  }

  Future<void> _moveSelectedFiles() async {
    final catalog = _catalog;
    if (_busy || catalog == null || _selectedFiles.isEmpty) return;
    final target = await showCatalogFolderDestination(context, catalog);
    if (target == null || !mounted) return;
    await _act(() async {
      await catalog.moveFiles(_selectedFiles.toList(), parent: target.parent);
      if (!mounted) return;
      setState(_stopFileSelection);
      await _load();
    });
  }

  Future<void> _hideFiles(List<String> ids) => _act(() async {
    await _catalog?.setFilesHidden(ids, true);
    if (!mounted) return;
    setState(_stopFileSelection);
    await _load();
  });

  Future<void> _showHiddenFiles() async {
    final catalog = _catalog;
    if (_busy || catalog == null) return;
    final id = await showFileVisibilityDialog(
      context,
      load: (after) async => [
        for (final file in await catalog.hiddenFiles(
          after: after,
          scope: _trashScope,
        ))
          (id: file.id, name: file.name, deletedAt: null),
      ],
    );
    if (id == null || !mounted) return;
    await _act(() async {
      await catalog.setFilesHidden([id], false);
      await _load();
    });
  }

  void _invalidateTrashBinding() {
    _trashBindingGeneration++;
    _watchedBackup = null;
    unawaited(_trashDocuments?.cancel());
    _trashDocuments = null;
  }

  void _queueTrashSync([Duration delay = const Duration(milliseconds: 750)]) {
    if (!mounted ||
        _catalog == null ||
        widget.telegram?.auth.state.onlineReady != true)
      return;
    if (_syncingTrash) {
      _trashSyncPending = true;
      return;
    }
    _trashSyncTimer?.cancel();
    _trashSyncTimer = Timer(delay, () => unawaited(_syncTrash()));
  }

  Future<void> _syncTrash() async {
    final catalog = _catalog;
    final workspace = widget.telegram;
    final storage = workspace?.storage;
    if (_syncingTrash ||
        catalog == null ||
        workspace == null ||
        storage == null ||
        !mounted)
      return;
    _syncingTrash = true;
    final generation = _trashBindingGeneration;
    bool valid() =>
        mounted &&
        generation == _trashBindingGeneration &&
        workspace.auth.state.onlineReady;
    bool retry = false;
    try {
      final topic = await workspace.readBackupTopic(vaultId: widget.vault.id);
      if (!valid() || topic == null) return;
      if (_watchedBackup != topic) {
        await _trashDocuments?.cancel();
        if (!valid()) return;
        _watchedBackup = topic;
        _trashDocuments = storage
            .changes(topic.scope)
            .listen(
              (event) {
                if (event.topicId == topic.topicId &&
                    event.kind == StorageChangeKind.document)
                  _queueTrashSync();
              },
              onError: (Object _) {
                if (valid()) {
                  _watchedBackup = null;
                  _queueTrashSync(const Duration(seconds: 30));
                }
              },
            );
      }
      final directory = await nativeBackupDirectory();
      if (!valid()) return;
      final changed = await catalog.syncTrash(
        storage,
        topic,
        directory,
        isActive: valid,
      );
      if (changed && valid()) {
        if (_busy) {
          _searchPending = true;
        } else {
          await _act(_load);
        }
      }
    } on Object {
      retry = valid();
    } finally {
      _syncingTrash = false;
      if (_trashSyncPending) {
        _trashSyncPending = false;
        _queueTrashSync();
      } else if (retry) {
        _queueTrashSync(const Duration(seconds: 30));
      }
    }
  }

  Future<void> _setTrashed(
    StorageScope scope,
    List<String> ids, {
    required bool trashed,
  }) => _act(() async {
    final current = await widget.telegram?.readGroup(vaultId: widget.vault.id);
    if (current != scope) {
      await _load();
      return;
    }
    await _catalog?.setFilesTrashed(scope, ids, trashed);
    _queueTrashSync();
    if (!mounted) return;
    setState(_stopFileSelection);
    await _load();
  });

  Future<void> _showTrash() async {
    final catalog = _catalog;
    final scope = _trashScope;
    if (_busy || catalog == null || scope == null) return;
    final id = await showFileVisibilityDialog(
      context,
      trash: true,
      load: (after) async => [
        for (final file in await catalog.trashedFiles(scope, after: after))
          (id: file.id, name: file.name, deletedAt: file.deletedAt),
      ],
    );
    if (id == null || !mounted) return;
    await _setTrashed(scope, [id], trashed: false);
  }

  Future<void> _delete(CatalogItem item) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: const Text('Ordner löschen'),
        content: Text('Soll „${item.name}“ gelöscht werden?'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog, false),
            child: const Text('Abbrechen'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialog, true),
            child: const Text('Löschen'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await _act(() async {
      await _catalog?.deleteFolder(item.id);
      await _load();
    });
  }

  void _folderAction(CatalogItem item, _FolderAction action) {
    if (_busy) return;
    unawaited(switch (action) {
      _FolderAction.rename => _edit(item),
      _FolderAction.move => _move(item),
      _FolderAction.iconChoice => _chooseFolderIcon(item),
      _FolderAction.favorite => _toggleFavorite(item),
      _FolderAction.gallery => _toggleGallery(item),
      _FolderAction.delete => _delete(item),
    });
  }

  Future<void> _toggleGallery(CatalogItem item) => _act(() async {
    await _catalog?.setFolderGallery(item.id, !item.gallery);
    await _load();
  });

  Future<void> _toggleFavorite(CatalogItem item) => _act(() async {
    await _catalog?.setFavorite(item, !item.favorite);
    await _load();
  });

  Future<void> _chooseFolderIcon(CatalogItem item) async {
    final selection = await showDialog<({CatalogFolderIcon? icon})>(
      context: context,
      builder: (dialog) => SimpleDialog(
        title: const Text('Ordnersymbol ändern'),
        children: [
          for (final icon in <CatalogFolderIcon?>[
            null,
            ...CatalogFolderIcon.values,
          ])
            ListTile(
              leading: Icon(icon?.presentation.$2 ?? Icons.folder_outlined),
              title: Text(icon?.presentation.$1 ?? 'Standard'),
              selected: icon == item.folderIcon,
              onTap: () => Navigator.pop(dialog, (icon: icon)),
            ),
        ],
      ),
    );
    if (!mounted || selection == null) return;
    await _act(() async {
      await _catalog?.setFolderIcon(item.id, selection.icon);
      await _load();
    });
  }

  Future<void> _openCloudFolders(
    TelegramWorkspace workspace, {
    bool upload = false,
  }) async {
    if (_cloudDialogOpen) return;
    _cloudDialogOpen = true;
    try {
      if (Platform.isIOS && _catalog == null && await _quickAccess.enabled()) {
        if (!mounted || !widget.active) return;
        await _unlock();
        if (!mounted || !widget.active || _catalog == null) return;
      }
      final scope = await workspace.readGroup(vaultId: widget.vault.id);
      final storage = workspace.storage;
      if (!mounted || !widget.active) return;
      if (scope != null && storage != null) {
        await showStorageTopics(
          context,
          storage,
          scope,
          widget.vault,
          workspace,
          upload: upload,
        );
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Telegram-Speichergruppe auswählen.')),
      );
    } on Object {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Cloud-Speicher ist nicht verfügbar.')),
      );
    } finally {
      _cloudDialogOpen = false;
    }
  }

  Future<void> _changePassword() async {
    if (await showChangeVaultPassword(context, widget.vault) && mounted) {
      if (Platform.isIOS) await _readQuickAccess();
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('Tresorpasswort geändert.')));
    }
  }

  Future<void> _showDetails(CatalogItem item) async {
    final catalog = _catalog;
    if (_busy || catalog == null) return;
    List<CatalogItem>? path = const [];
    if (item.parent != null) {
      path = null;
      await _act(() async {
        path = await catalog.folderPath(item.parent);
      });
    }
    final folders = path;
    if (!mounted || folders == null) return;
    final location = [
      'Lokale Dateien',
      ...folders.map((folder) => folder.name),
    ].join(' / ');
    final trashScope = _trashScope;
    final action = await showDialog<_FileAction>(
      context: context,
      builder: (dialog) {
        final labelStyle = Theme.of(dialog).textTheme.labelLarge;
        final localizations = MaterialLocalizations.of(dialog);
        final mime = item.mime?.trim();
        final size = item.size;
        final uploaded = item.uploaded;
        final modified = item.modified;
        final source = item.telegramSource;
        final details = [
          ('Dateiname', item.name),
          ('Speicherort', location),
          if (source != null) ('Telegram', 'Thema #${source.topic.topicId}'),
          if (mime != null && mime.isNotEmpty) ('MIME-Typ', mime),
          if (size != null)
            ('Dateigröße', '${localizations.formatDecimal(size)} Bytes'),
          if (uploaded != null)
            ('Hochgeladen', localizations.formatMediumDate(uploaded.toLocal())),
          if (modified != null)
            ('Geändert', localizations.formatMediumDate(modified.toLocal())),
        ];
        return AlertDialog(
          scrollable: true,
          title: const Text('Dateidetails'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (final (index, (label, value)) in details.indexed) ...[
                if (index > 0) const SizedBox(height: 16),
                Text(label, style: labelStyle),
                Text(value),
              ],
            ],
          ),
          actions: [
            TextButton.icon(
              onPressed: () => Navigator.pop(dialog, _FileAction.favorite),
              icon: Icon(item.favorite ? Icons.star : Icons.star_outline),
              label: Text(
                item.favorite ? 'Favorit entfernen' : 'Als Favorit markieren',
              ),
            ),
            TextButton.icon(
              onPressed: () => Navigator.pop(dialog, _FileAction.hide),
              icon: const Icon(Icons.visibility_off_outlined),
              label: const Text('Lokal ausblenden'),
            ),
            if (trashScope != null)
              TextButton.icon(
                onPressed: () => Navigator.pop(dialog, _FileAction.trash),
                icon: const Icon(Icons.delete_outline),
                label: const Text('In den Papierkorb'),
              ),
            TextButton(
              onPressed: () => Navigator.pop(dialog),
              child: const Text('Schließen'),
            ),
          ],
        );
      },
    );
    if (!mounted) return;
    switch (action) {
      case _FileAction.favorite:
        await _toggleFavorite(item);
      case _FileAction.hide:
        await _hideFiles([item.id]);
      case _FileAction.trash:
        if (trashScope case final scope?) {
          await _setTrashed(scope, [item.id], trashed: true);
        }
      case null:
        break;
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final ios = theme.platform == TargetPlatform.iOS;
    final catalog = _catalog;
    final parent = _parent;
    final folder = _folders.lastOrNull;
    final sorted = _sort != _CatalogSort.catalog && !_sortOverflow;
    final visible = sorted ? _rows.take(_visibleRows) : _rows;
    final images =
        folder?.gallery == true &&
            !_selectingFiles &&
            _search.text.trim().isEmpty
        ? visible
              .where(
                (item) =>
                    item.kind == CatalogItemKind.file &&
                    isGalleryImage(item.name, item.mime),
              )
              .toList()
        : const <CatalogItem>[];
    final imageIds = images.map((item) => item.id).toSet();
    final listRows = visible
        .where(
          (item) =>
              item.kind == CatalogItemKind.folder ||
              !imageIds.contains(item.id),
        )
        .toList();

    final breadcrumbs = [
      'Lokale Dateien',
      ..._folders
          .take(_folders.isEmpty ? 0 : _folders.length - 1)
          .map((folder) => folder.name),
    ].join(' / ');
    final search = TextField(
      controller: _search,
      focusNode: _searchFocus,
      decoration: InputDecoration(
        prefixIcon: const Icon(Icons.search),
        labelText: 'Dateien und Ordner suchen',
        suffixIcon: ios && _search.text.isNotEmpty
            ? IconButton(
                tooltip: 'Suche leeren',
                icon: const Icon(Icons.cancel_rounded),
                onPressed: _busy
                    ? null
                    : () {
                        setState(() {
                          _search.clear();
                          _stopFileSelection();
                        });
                        _searchDebounce?.cancel();
                        unawaited(_act(_load));
                      },
              )
            : null,
      ),
      onChanged: (_) {
        _searchDebounce?.cancel();
        setState(() {
          _searchPending = false;
          _stopFileSelection();
        });
        _searchDebounce = Timer(const Duration(milliseconds: 180), () {
          if (!mounted) return;
          if (_busy) {
            _searchPending = true;
          } else {
            unawaited(_act(_load));
          }
        });
      },
    );
    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_problem case final problem?)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Semantics(liveRegion: true, child: Text(problem)),
          ),
        if (_busy) const LinearProgressIndicator(),
        if (widget.telegram case final workspace? when workspace.liveApproved)
          StreamBuilder(
            stream: workspace.auth.states,
            initialData: workspace.auth.state,
            builder: (context, snapshot) {
              if (snapshot.data?.onlineReady != true) {
                return const SizedBox.shrink();
              }
              return Padding(
                padding: const EdgeInsets.only(bottom: 12),
                child: Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    if (Platform.isIOS ||
                        Platform.isAndroid ||
                        Platform.isWindows)
                      FilledButton.icon(
                        icon: const Icon(Icons.upload_outlined),
                        label: const Text('Hochladen'),
                        onPressed: _busy
                            ? null
                            : () => _openCloudFolders(workspace, upload: true),
                      ),
                    OutlinedButton.icon(
                      icon: const Icon(Icons.cloud_outlined),
                      label: const Text('Cloud-Ordner öffnen'),
                      onPressed: _busy
                          ? null
                          : () => _openCloudFolders(workspace),
                    ),
                  ],
                ),
              );
            },
          ),
        if (widget.active &&
            _protectionKnown &&
            (!_quickAccessEnabled || catalog != null) &&
            _cloudGroup != null)
          FutureBuilder<StorageScope?>(
            future: _cloudGroup,
            builder: (context, snapshot) {
              final scope = snapshot.connectionState == ConnectionState.done
                  ? snapshot.data
                  : null;
              final workspace = widget.telegram;
              final storage = workspace?.storage;
              if (scope == null ||
                  storage == null ||
                  workspace == null ||
                  !workspace.canReadGroup(scope)) {
                return const SizedBox.shrink();
              }
              return StorageTopicsView(
                key: ValueKey(scope),
                storage: storage,
                group: scope,
                vault: widget.vault,
                workspace: workspace,
                embedded: true,
              );
            },
          ),
        if (catalog == null) _vaultLockTile(context, ios),
        if (catalog != null && !ios)
          TextButton(
            onPressed: _busy ? null : _changePassword,
            child: const Text('Tresorpasswort ändern'),
          ),
        if (ios && catalog == null) const SizedBox(height: 16),
        if (ios && catalog != null) ...[search, const SizedBox(height: 12)],
        if (catalog != null) ...[
          if (ios) const SizedBox(height: 6) else const Divider(),
          if (!ios) search,
          const SizedBox(height: 8),
          Row(
            children: [
              if (_folders.isNotEmpty)
                IconButton(
                  tooltip: 'Eine Ebene nach oben',
                  onPressed: _busy ? null : () => _navigate(),
                  icon: Icon(ios ? Icons.chevron_left : Icons.arrow_upward),
                ),
              Expanded(
                child: ios
                    ? Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          if (folder != null)
                            Text(
                              breadcrumbs,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.bodySmall,
                            ),
                          Text(
                            folder?.name ?? 'Lokale Dateien',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.titleMedium?.copyWith(
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ],
                      )
                    : Text(
                        _folders.isEmpty
                            ? 'Lokale Dateien'
                            : _folders.map((folder) => folder.name).join(' / '),
                        overflow: TextOverflow.ellipsis,
                      ),
              ),
              PopupMenuButton<_CatalogSort>(
                tooltip: 'Sortieren: ${_sort.label}',
                icon: const Icon(Icons.sort),
                enabled: !_busy,
                initialValue: _sort,
                onSelected: _selectSort,
                itemBuilder: (_) => [
                  for (final option in _CatalogSort.values)
                    CheckedPopupMenuItem(
                      value: option,
                      checked: _sort == option,
                      child: Text(option.label),
                    ),
                ],
              ),
              IconButton(
                tooltip: 'Neuer Ordner',
                onPressed: _busy ? null : () => _edit(),
                icon: const Icon(Icons.create_new_folder_outlined),
              ),
              if (_selectingFiles)
                IconButton(
                  tooltip: 'Auswahl beenden',
                  onPressed: _busy ? null : () => setState(_stopFileSelection),
                  icon: const Icon(Icons.close),
                )
              else if (_rows.any((item) => item.kind == CatalogItemKind.file))
                IconButton(
                  tooltip: 'Dateien auswählen',
                  onPressed: _busy
                      ? null
                      : () => setState(() => _selectingFiles = true),
                  icon: const Icon(Icons.checklist),
                ),
              if (ios) _vaultMenu(),
            ],
          ),
          if (_selectingFiles)
            ListTile(
              dense: true,
              title: Text('${_selectedFiles.length} ausgewählt'),
              trailing: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  IconButton(
                    tooltip: 'Ausgewählte Dateien verschieben',
                    onPressed: _busy || _selectedFiles.isEmpty
                        ? null
                        : _moveSelectedFiles,
                    icon: const Icon(Icons.drive_file_move_outline),
                  ),
                  IconButton(
                    tooltip: 'Ausgewählte Dateien lokal ausblenden',
                    onPressed: _busy || _selectedFiles.isEmpty
                        ? null
                        : () => _hideFiles(_selectedFiles.toList()),
                    icon: const Icon(Icons.visibility_off_outlined),
                  ),
                  if (_trashScope case final scope?)
                    IconButton(
                      tooltip: 'Ausgewählte Dateien in den Papierkorb',
                      onPressed: _busy || _selectedFiles.isEmpty
                          ? null
                          : () => _setTrashed(
                              scope,
                              _selectedFiles.toList(),
                              trashed: true,
                            ),
                      icon: const Icon(Icons.delete_outline),
                    ),
                ],
              ),
            ),
          if (_sortOverflow)
            ListTile(
              title: Semantics(
                liveRegion: true,
                child: const Text(
                  'Mehr als $_sortLimit Einträge. Die Katalogreihenfolge wird angezeigt. '
                  'Grenze die Suche ein, um die Ergebnisse zu sortieren.',
                ),
              ),
            ),
          if (_rows.isEmpty && !_busy)
            if (ios)
              TevelumPanel(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Column(
                    children: [
                      Icon(
                        _search.text.trim().isEmpty
                            ? Icons.folder_open_rounded
                            : Icons.search_off_rounded,
                        size: 32,
                        color: theme.colorScheme.primary,
                      ),
                      const SizedBox(height: 10),
                      Text(
                        _search.text.trim().isEmpty
                            ? 'Keine Einträge'
                            : 'Keine Suchergebnisse',
                        style: theme.textTheme.titleMedium,
                      ),
                      const SizedBox(height: 6),
                      Text(
                        _search.text.trim().isEmpty
                            ? 'Verschlüssele eine Datei oder importiere vorhandene Dateien.'
                            : 'Versuche es mit einem anderen Suchbegriff.',
                        textAlign: TextAlign.center,
                        style: theme.textTheme.bodyMedium,
                      ),
                    ],
                  ),
                ),
              )
            else
              const ListTile(title: Text('Keine Einträge')),
          if (listRows.isNotEmpty)
            TevelumPanel(
              child: Column(
                children: [
                  for (final (index, item) in listRows.indexed) ...[
                    if (ios && index > 0) const Divider(height: 1, indent: 56),
                    if (item.kind == CatalogItemKind.folder)
                      _LocalFolderRow(
                        key: ValueKey((item.kind, item.id)),
                        item: item,
                        enabled: !_busy,
                        onOpen: () => _navigate(item),
                        onAction: (action) => _folderAction(item, action),
                      )
                    else if (_selectingFiles)
                      CheckboxListTile(
                        key: ValueKey((item.kind, item.id)),
                        title: _CatalogItemTitle(item),
                        value: _selectedFiles.contains(item.id),
                        onChanged: _busy
                            ? null
                            : (selected) => setState(() {
                                if (selected == true) {
                                  _selectedFiles.add(item.id);
                                } else {
                                  _selectedFiles.remove(item.id);
                                }
                              }),
                      )
                    else
                      ListTile(
                        key: ValueKey((item.kind, item.id)),
                        leading: const TevelumIconBadge(
                          Icons.description_outlined,
                        ),
                        title: _CatalogItemTitle(item),
                        subtitle: ios && item.size != null
                            ? Text(_fileSize(context, item.size!))
                            : null,
                        onTap: ios && !_busy ? () => _showDetails(item) : null,
                        trailing: IconButton(
                          tooltip: 'Dateidetails',
                          onPressed: _busy ? null : () => _showDetails(item),
                          icon: Icon(
                            ios ? Icons.chevron_right : Icons.info_outline,
                          ),
                        ),
                      ),
                  ],
                ],
              ),
            ),
          if (images.isNotEmpty)
            GalleryGrid(
              catalog: catalog,
              files: images,
              scope: _trashScope,
              onOpen: (item) {
                if (!_busy) unawaited(_showDetails(item));
              },
            ),
          if (sorted ? _rows.length > _visibleRows : _hasMore)
            TextButton(
              onPressed: _busy || _loadedScope != _scope
                  ? null
                  : () => _act(() => _load(next: true)),
              child: const Text('Weitere Einträge'),
            ),
          if (_search.text.trim().isEmpty &&
              widget.telegram?.liveApproved == true) ...[
            const SizedBox(height: 12),
            VirtualTopics(
              key: ValueKey(parent),
              catalog: catalog,
              vault: widget.vault,
              workspace: widget.telegram!,
              parent: parent,
              onCatalogChanged: () => _act(_load),
            ),
          ],
          if (parent == null)
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                IconButton(
                  tooltip: 'Papierkorb',
                  onPressed: _busy || _trashScope == null ? null : _showTrash,
                  icon: const Icon(Icons.delete_outline, size: 20),
                ),
                IconButton(
                  tooltip: 'Ausgeblendete Dateien',
                  onPressed: _busy ? null : _showHiddenFiles,
                  icon: const Icon(Icons.visibility_off_outlined, size: 20),
                ),
              ],
            ),
        ],
        _fileActions(parent),
      ],
    );
    if (catalog == null) return content;
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.keyF, control: true):
            _searchFocus.requestFocus,
      },
      child: Focus(autofocus: true, skipTraversal: true, child: content),
    );
  }

  Widget _vaultLockTile(BuildContext context, bool ios) {
    if (!ios) {
      return ListTile(
        leading: const Icon(Icons.lock_outline),
        title: const Text('Lokaler Tresor'),
        subtitle: const Text('Gesperrt'),
        onTap: _busy ? null : _unlock,
        trailing: IconButton(
          tooltip: 'Tresorpasswort ändern',
          icon: const Icon(Icons.password),
          onPressed: _busy ? null : _changePassword,
        ),
      );
    }
    final theme = Theme.of(context);
    return TevelumPanel(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                const TevelumIconBadge(Icons.lock_rounded),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    'Lokaler Tresor',
                    style: theme.textTheme.titleMedium,
                  ),
                ),
                _vaultMenu(),
              ],
            ),
            const SizedBox(height: 8),
            FilledButton.icon(
              icon: Icon(
                _quickAccessEnabled
                    ? Icons.fingerprint
                    : Icons.lock_open_rounded,
              ),
              onPressed: _busy
                  ? null
                  : (_quickAccessEnabled ? _openWithDeviceProtection : _unlock),
              label: Text(
                _quickAccessEnabled
                    ? 'Mit Face ID / Touch ID öffnen'
                    : 'Tresor entsperren',
              ),
            ),
            if (_quickAccessEnabled)
              TextButton(
                onPressed: _busy ? null : _unlock,
                child: const Text('Mit Tresorpasswort öffnen'),
              ),
          ],
        ),
      ),
    );
  }

  PopupMenuButton<String> _vaultMenu() => PopupMenuButton<String>(
    tooltip: 'Tresoroptionen',
    enabled: !_busy,
    onSelected: (choice) =>
        choice == 'password' ? _changePassword() : _configureQuickAccess(),
    itemBuilder: (_) => [
      const PopupMenuItem(
        value: 'password',
        child: Row(
          children: [
            Icon(Icons.password_outlined, size: 20),
            SizedBox(width: 12),
            Flexible(child: Text('Tresorpasswort ändern')),
          ],
        ),
      ),
      if (Platform.isIOS)
        PopupMenuItem(
          value: 'quick-access',
          child: Row(
            children: [
              const Icon(Icons.fingerprint, size: 20),
              const SizedBox(width: 12),
              Flexible(
                child: Text(
                  _quickAccessEnabled
                      ? 'Geräteschutz deaktivieren'
                      : 'Geräteschutz einrichten',
                ),
              ),
            ],
          ),
        ),
    ],
  );

  Widget _fileActions(String? parent) => LocalFileActions(
    key: const ValueKey('local-archive-actions'),
    vault: widget.vault,
    onEncrypted: _catalog == null
        ? null
        : (manifest, thumbnail) => _register(manifest, parent, thumbnail),
  );

  static String _fileSize(BuildContext context, int bytes) {
    final format = MaterialLocalizations.of(context).formatDecimal;
    const kib = 1024;
    const mib = kib * 1024;
    const gib = mib * 1024;
    return switch (bytes) {
      >= gib => '${format((bytes / gib).round())} GiB',
      >= mib => '${format((bytes / mib).round())} MiB',
      >= kib => '${format((bytes / kib).round())} KiB',
      _ => '${format(bytes)} Bytes',
    };
  }
}

class _CatalogItemTitle extends StatelessWidget {
  const _CatalogItemTitle(this.item);

  final CatalogItem item;

  @override
  Widget build(BuildContext context) => item.favorite
      ? Row(
          children: [
            Flexible(child: Text(item.name)),
            const SizedBox(width: 8),
            Icon(
              Icons.star,
              semanticLabel: 'Favorit',
              size: 16,
              color: Theme.of(context).colorScheme.primary,
            ),
          ],
        )
      : Text(item.name);
}

class _LocalFolderRow extends StatefulWidget {
  const _LocalFolderRow({
    super.key,
    required this.item,
    required this.enabled,
    required this.onOpen,
    required this.onAction,
  });

  final CatalogItem item;
  final bool enabled;
  final VoidCallback onOpen;
  final ValueChanged<_FolderAction> onAction;

  @override
  State<_LocalFolderRow> createState() => _LocalFolderRowState();
}

class _LocalFolderRowState extends State<_LocalFolderRow> {
  List<PopupMenuEntry<_FolderAction>> get _items => [
    for (final action in _FolderAction.values)
      PopupMenuItem(
        value: action,
        child: Row(
          children: [
            Icon(action.icon, size: 20),
            const SizedBox(width: 12),
            Flexible(
              child: Text(
                action == _FolderAction.favorite
                    ? widget.item.favorite
                          ? 'Favorit entfernen'
                          : 'Als Favorit markieren'
                    : action == _FolderAction.gallery
                    ? (widget.item.gallery
                          ? 'Galerie deaktivieren'
                          : 'Galerie aktivieren')
                    : action.label,
              ),
            ),
          ],
        ),
      ),
  ];

  final _rowFocus = FocusNode();

  @override
  void dispose() {
    _rowFocus.dispose();
    super.dispose();
  }

  KeyEventResult _onKeyEvent(FocusNode node, KeyEvent event) {
    if (!widget.enabled ||
        !_rowFocus.hasPrimaryFocus ||
        event is! KeyDownEvent) {
      return KeyEventResult.ignored;
    }
    final keyboard = HardwareKeyboard.instance;
    if (keyboard.isAltPressed ||
        keyboard.isControlPressed ||
        keyboard.isMetaPressed ||
        keyboard.isShiftPressed) {
      return KeyEventResult.ignored;
    }
    final action = switch (event.logicalKey) {
      LogicalKeyboardKey.f2 => _FolderAction.rename,
      LogicalKeyboardKey.delete => _FolderAction.delete,
      _ => null,
    };
    if (action == null) return KeyEventResult.ignored;
    widget.onAction(action);
    return KeyEventResult.handled;
  }

  Future<void> _showContextMenu(TapUpDetails details) async {
    final overlay =
        Navigator.of(context).overlay!.context.findRenderObject() as RenderBox;
    final point = overlay.globalToLocal(details.globalPosition);
    final action = await showMenu<_FolderAction>(
      context: context,
      position: RelativeRect.fromRect(
        Rect.fromLTWH(point.dx, point.dy, 0, 0),
        Offset.zero & overlay.size,
      ),
      items: _items,
    );
    if (mounted && action != null && widget.enabled) widget.onAction(action);
  }

  @override
  Widget build(BuildContext context) => Focus(
    canRequestFocus: false,
    onKeyEvent: _onKeyEvent,
    child: GestureDetector(
      onSecondaryTapUp: widget.enabled ? _showContextMenu : null,
      child: ListTile(
        leading: TevelumIconBadge(
          widget.item.folderIcon?.presentation.$2 ?? Icons.folder_rounded,
        ),
        title: _CatalogItemTitle(widget.item),
        focusNode: _rowFocus,
        onTap: widget.enabled ? widget.onOpen : null,
        trailing: PopupMenuButton<_FolderAction>(
          tooltip: 'Ordneraktionen',
          enabled: widget.enabled,
          onSelected: widget.onAction,
          itemBuilder: (_) => _items,
        ),
      ),
    ),
  );
}

class _FolderNameDialog extends StatefulWidget {
  const _FolderNameDialog({this.initial});
  final String? initial;

  @override
  State<_FolderNameDialog> createState() => _FolderNameDialogState();
}

class _FolderNameDialogState extends State<_FolderNameDialog> {
  late final _name = TextEditingController(text: widget.initial);

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  void _submit() {
    if (_name.text.trim().isNotEmpty) Navigator.pop(context, _name.text.trim());
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.initial == null ? 'Neuer Ordner' : 'Ordner umbenennen'),
    content: TextField(
      autofocus: true,
      controller: _name,
      decoration: const InputDecoration(labelText: 'Ordnername'),
      onSubmitted: (_) => _submit(),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Abbrechen'),
      ),
      FilledButton(onPressed: _submit, child: const Text('Speichern')),
    ],
  );
}
