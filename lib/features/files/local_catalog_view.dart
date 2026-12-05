import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart'
    show HardwareKeyboard, KeyDownEvent, KeyEvent, LogicalKeyboardKey;
import 'package:tvl_core/tvl_core.dart';

import '../../adapters/sqlite/catalog_repository.dart';
import '../../services/local_catalog.dart';
import '../../services/local_vault.dart';
import '../../services/telegram_workspace.dart';
import 'change_vault_password_dialog.dart';
import 'folder_destination_dialog.dart';
import 'forum_folder_browser.dart';
import 'local_file_actions.dart';
import 'vault_password_dialog.dart';
import 'virtual_topics.dart';

enum _FolderAction { rename, move, delete }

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
  const LocalCatalogView({super.key, required this.vault, this.telegram});

  final LocalVault vault;
  final TelegramWorkspace? telegram;

  @override
  LocalCatalogViewState createState() => LocalCatalogViewState();
}

class LocalCatalogViewState extends State<LocalCatalogView> {
  static const _pageSize = 50;
  static const _sortLimit = 1000;
  LocalCatalog? _catalog;
  final _folders = <CatalogItem>[];
  final _search = TextEditingController();
  final _searchFocus = FocusNode();
  final _rows = <CatalogItem>[];
  Timer? _searchDebounce;
  final _forumBrowser = GlobalKey<ForumFolderBrowserState>();
  var _searchPending = false;
  var _busy = false;
  var _pageVersion = 0;
  var _hasMore = false;
  var _sort = _CatalogSort.catalog;
  var _sortOverflow = false;
  var _visibleRows = _pageSize;
  (String, String?)? _loadedScope;
  String? _problem;

  String? get _parent => _folders.lastOrNull?.id;
  (String, String?) get _scope => (_search.text.trim(), _parent);

  @override
  void dispose() {
    _searchDebounce?.cancel();
    _search.dispose();
    _searchFocus.dispose();
    final catalog = _catalog;
    if (catalog != null) unawaited(_closeCatalog(catalog));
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
    final password = await showLocalVaultPassword(context);
    if (password == null || !mounted) return;
    await _act(() async {
      final catalog = await LocalCatalog.unlock(widget.vault, password);
      if (!mounted) {
        await _closeCatalog(catalog);
        return;
      }
      setState(() => _catalog = catalog);
      await _load();
    });
  }

  Future<void> _lock() async {
    final catalog = _catalog;
    if (catalog == null) return;
    _searchDebounce?.cancel();
    _search.clear();
    _searchFocus.unfocus();
    setState(() {
      _catalog = null;
      _folders.clear();
      _rows.clear();
      _loadedScope = null;
      _problem = null;
      _pageVersion++;
    });
    await _closeCatalog(catalog);
  }

  Future<void> startSync() => _catalog == null ? _unlock() : sync();

  Future<void> sync() async =>
      _forumBrowser.currentState?.sync(reconcile: true);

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

    final page = await _readPage(
      catalog,
      text,
      parent,
      next ? _rows : const [],
    );
    if (!isCurrent()) return;
    var rows = page;
    var overflow = next && _sortOverflow;
    if (!next && _sort != _CatalogSort.catalog) {
      final matches = [...page];
      var batch = page;
      while (batch.length >= _pageSize) {
        batch = await _readPage(catalog, text, parent, matches);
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
      _sortOverflow = overflow;
      _hasMore = page.length >= _pageSize;
    });
  }

  Future<List<CatalogItem>> _readPage(
    LocalCatalog catalog,
    String text,
    String? parent,
    List<CatalogItem> previous,
  ) async {
    if (text.isNotEmpty) {
      final last = previous.lastOrNull;
      return catalog.search(
        text,
        after: last == null ? null : (kind: last.kind, id: last.id),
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
    _searchDebounce?.cancel();
    setState(() {
      if (child != null && _search.text.trim().isNotEmpty) _folders.clear();
      _search.clear();
      if (child != null) {
        if (!_folders.any((folder) => folder.id == child.id)) {
          _folders.add(child);
        }
      } else if (_folders.isNotEmpty) {
        _folders.removeLast();
      }
    });
    unawaited(_act(_load));
  }

  Future<void> _register(TvlManifest manifest, String? parent) async {
    final catalog = _catalog;
    if (catalog == null) return;
    await catalog.putFile(manifest, parent: parent);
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
      _FolderAction.delete => _delete(item),
    });
  }

  Future<void> _changePassword() async {
    if (await showChangeVaultPassword(context, widget.vault) && mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('Tresorpasswort geändert.')));
    }
  }

  Future<void> _showDetails(CatalogItem item) => showDialog<void>(
    context: context,
    builder: (dialog) {
      final labelStyle = Theme.of(dialog).textTheme.labelLarge;
      final localizations = MaterialLocalizations.of(dialog);
      final mime = item.mime?.trim();
      final size = item.size;
      final uploaded = item.uploaded;
      final modified = item.modified;
      final details = [
        ('Dateiname', item.name),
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
          TextButton(
            onPressed: () => Navigator.pop(dialog),
            child: const Text('Schließen'),
          ),
        ],
      );
    },
  );

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final ios = theme.platform == TargetPlatform.iOS;
    final catalog = _catalog;
    final parent = _parent;
    final sorted = _sort != _CatalogSort.catalog && !_sortOverflow;
    final folder = _folders.lastOrNull;
    final breadcrumbs = [
      'Lokale Dateien',
      ..._folders
          .take(_folders.isEmpty ? 0 : _folders.length - 1)
          .map((folder) => folder.name),
    ].join(' / ');
    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_problem case final problem?)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Semantics(liveRegion: true, child: Text(problem)),
          ),
        if (_busy) const LinearProgressIndicator(),
        if (catalog == null) _vaultLockTile(context, ios),
        if (catalog != null && !ios)
          Align(alignment: Alignment.centerRight, child: _vaultMenu()),
        if (ios && catalog == null) const SizedBox(height: 16),
        _fileActions(ios, parent),
        if (catalog != null) ...[
          if (ios) const SizedBox(height: 20) else const Divider(),
          TextField(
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
                              _search.clear();
                              _searchDebounce?.cancel();
                              unawaited(_act(_load));
                            },
                    )
                  : null,
            ),
            onChanged: (_) {
              _searchDebounce?.cancel();
              setState(() => _searchPending = false);
              _searchDebounce = Timer(const Duration(milliseconds: 180), () {
                if (!mounted) return;
                if (_busy) {
                  _searchPending = true;
                } else {
                  unawaited(_act(_load));
                }
              });
            },
          ),
          const SizedBox(height: 8),
          if (widget.telegram?.liveApproved == true)
            Offstage(
              offstage: parent != null || _search.text.trim().isNotEmpty,
              child: ForumFolderBrowser(
                key: _forumBrowser,
                catalog: catalog,
                vault: widget.vault,
                workspace: widget.telegram!,
              ),
            ),
          if (parent != null &&
              _search.text.trim().isEmpty &&
              widget.telegram?.liveApproved == true)
            VirtualTopics(
              key: ValueKey(parent),
              catalog: catalog,
              vault: widget.vault,
              workspace: widget.telegram!,
              parent: parent,
              legacyOnly: true,
              syncVault: sync,
            ),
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
              if (ios) _vaultMenu(),
            ],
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
              Card(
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
                      ),
                    ],
                  ),
                ),
              )
            else
              const ListTile(title: Text('Keine Einträge')),
          if (_rows.isNotEmpty)
            Material(
              color: ios ? theme.colorScheme.surface : Colors.transparent,
              borderRadius: ios ? BorderRadius.circular(16) : null,
              clipBehavior: ios ? Clip.antiAlias : Clip.none,
              child: Column(
                children: [
                  for (final (index, item)
                      in (sorted ? _rows.take(_visibleRows) : _rows)
                          .indexed) ...[
                    if (ios && index > 0) const Divider(height: 1, indent: 56),
                    if (item.kind == CatalogItemKind.folder)
                      _LocalFolderRow(
                        key: ValueKey((item.kind, item.id)),
                        name: item.name,
                        enabled: !_busy,
                        onOpen: () => _navigate(item),
                        onAction: (action) => _folderAction(item, action),
                      )
                    else
                      ListTile(
                        key: ValueKey((item.kind, item.id)),
                        leading: Icon(
                          ios
                              ? Icons.description_outlined
                              : Icons.insert_drive_file_outlined,
                          color: ios ? theme.colorScheme.primary : null,
                        ),
                        title: Text(item.name),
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
          if (sorted ? _rows.length > _visibleRows : _hasMore)
            TextButton(
              onPressed: _busy || _loadedScope != _scope
                  ? null
                  : () => _act(() => _load(next: true)),
              child: const Text('Weitere Einträge'),
            ),
        ],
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
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(Icons.lock_rounded, color: theme.colorScheme.primary),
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
            FilledButton(
              onPressed: _busy ? null : _unlock,
              child: const Text('Tresor entsperren'),
            ),
          ],
        ),
      ),
    );
  }

  PopupMenuButton<String> _vaultMenu() => PopupMenuButton<String>(
    tooltip: 'Tresoroptionen',
    enabled: !_busy,
    onSelected: (action) => action == 'lock' ? _lock() : _changePassword(),
    itemBuilder: (_) => [
      if (_catalog != null)
        const PopupMenuItem(value: 'lock', child: Text('Tresor sperren')),
      const PopupMenuItem(
        value: 'password',
        child: Text('Tresorpasswort ändern'),
      ),
    ],
  );

  Widget _fileActions(bool ios, String? parent) {
    final actions = LocalFileActions(
      key: const ValueKey('local-archive-actions'),
      vault: widget.vault,
      onEncrypted: _catalog == null
          ? null
          : (manifest) => _register(manifest, parent),
    );
    return ios
        ? Card(
            key: actions.key,
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: actions,
            ),
          )
        : actions;
  }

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

class _LocalFolderRow extends StatefulWidget {
  const _LocalFolderRow({
    super.key,
    required this.name,
    required this.enabled,
    required this.onOpen,
    required this.onAction,
  });

  final String name;
  final bool enabled;
  final VoidCallback onOpen;
  final ValueChanged<_FolderAction> onAction;

  @override
  State<_LocalFolderRow> createState() => _LocalFolderRowState();
}

class _LocalFolderRowState extends State<_LocalFolderRow> {
  static const _items = [
    PopupMenuItem(value: _FolderAction.rename, child: Text('Umbenennen')),
    PopupMenuItem(value: _FolderAction.move, child: Text('Verschieben')),
    PopupMenuItem(value: _FolderAction.delete, child: Text('Löschen')),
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
        leading: Theme.of(context).platform == TargetPlatform.iOS
            ? Icon(
                Icons.folder_rounded,
                color: Theme.of(context).colorScheme.primary,
              )
            : const Icon(Icons.folder_outlined),
        title: Text(widget.name),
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
