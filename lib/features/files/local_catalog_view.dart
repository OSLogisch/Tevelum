import 'dart:async';

import 'package:flutter/material.dart';
import 'package:tvl_core/tvl_core.dart';

import '../../adapters/sqlite/catalog_repository.dart';
import '../../services/local_catalog.dart';
import '../../services/local_vault.dart';
import 'change_vault_password_dialog.dart';
import 'local_file_actions.dart';
import 'vault_password_dialog.dart';

enum _FolderAction { rename, move, delete }

class LocalCatalogView extends StatefulWidget {
  const LocalCatalogView({super.key, required this.vault});

  final LocalVault vault;

  @override
  State<LocalCatalogView> createState() => _LocalCatalogViewState();
}

class _LocalCatalogViewState extends State<LocalCatalogView> {
  LocalCatalog? _catalog;
  final _folders = <CatalogItem>[];
  final _search = TextEditingController();
  final _rows = <CatalogItem>[];
  Timer? _searchDebounce;
  var _busy = false;
  var _pageVersion = 0;
  var _hasMore = false;
  String? _problem;

  String? get _parent => _folders.lastOrNull?.id;

  @override
  void dispose() {
    _searchDebounce?.cancel();
    _search.dispose();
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
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _load({bool next = false}) async {
    final catalog = _catalog;
    if (catalog == null) return;
    final version = ++_pageVersion;
    final text = _search.text.trim();
    final parent = _parent;
    final List<CatalogItem> page;
    if (text.isNotEmpty) {
      final last = next ? _rows.lastOrNull : null;
      page = await catalog.search(
        text,
        after: last == null ? null : (kind: last.kind, id: last.id),
      );
    } else {
      // Folders sort before files. Continue each list using its own cursor.
      final lastFolder = next
          ? _rows.where((row) => row.kind == CatalogItemKind.folder).lastOrNull
          : null;
      final lastFile = next
          ? _rows.where((row) => row.kind == CatalogItemKind.file).lastOrNull
          : null;
      final folders = lastFile == null
          ? await catalog.children(
              CatalogItemKind.folder,
              parent: parent,
              after: lastFolder == null
                  ? null
                  : (order: lastFolder.order, id: lastFolder.id),
            )
          : const <CatalogItem>[];
      final files = folders.length < 50
          ? await catalog.children(
              CatalogItemKind.file,
              parent: parent,
              after: lastFile == null
                  ? null
                  : (order: lastFile.order, id: lastFile.id),
            )
          : const <CatalogItem>[];
      page = [...folders, ...files];
    }
    if (!mounted || version != _pageVersion) return;
    setState(() {
      if (!next) _rows.clear();
      _rows.addAll(page);
      _hasMore = page.length >= 50;
    });
  }

  void _navigate([CatalogItem? child]) {
    if (_busy) return;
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
    final target = await showDialog<({String? parent})>(
      context: context,
      builder: (_) => _FolderDestinationDialog(catalog: catalog, moving: item),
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
    final catalog = _catalog;
    final parent = _parent;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_problem case final problem?)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Semantics(liveRegion: true, child: Text(problem)),
          ),
        if (_busy) const LinearProgressIndicator(),
        if (catalog == null) ...[
          ListTile(
            leading: const Icon(Icons.lock_outline),
            title: const Text('Lokaler Tresor'),
            subtitle: const Text('Gesperrt'),
            onTap: _busy ? null : _unlock,
            trailing: IconButton(
              tooltip: 'Tresorpasswort ändern',
              icon: const Icon(Icons.password),
              onPressed: _busy ? null : _changePassword,
            ),
          ),
          LocalFileActions(vault: widget.vault),
        ] else ...[
          TextButton(
            onPressed: _busy ? null : _changePassword,
            child: const Text('Tresorpasswort ändern'),
          ),
          LocalFileActions(
            vault: widget.vault,
            onEncrypted: (manifest) => _register(manifest, parent),
          ),
          const Divider(),
          TextField(
            controller: _search,
            decoration: const InputDecoration(
              prefixIcon: Icon(Icons.search),
              labelText: 'Dateien und Ordner suchen',
            ),
            onChanged: (_) {
              _searchDebounce?.cancel();
              _searchDebounce = Timer(const Duration(milliseconds: 180), () {
                if (mounted) unawaited(_act(_load));
              });
            },
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              if (_folders.isNotEmpty)
                IconButton(
                  tooltip: 'Eine Ebene nach oben',
                  onPressed: _busy ? null : () => _navigate(),
                  icon: const Icon(Icons.arrow_upward),
                ),
              Expanded(
                child: Text(
                  _folders.isEmpty
                      ? 'Lokale Dateien'
                      : _folders.map((folder) => folder.name).join(' / '),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              IconButton(
                tooltip: 'Neuer Ordner',
                onPressed: _busy ? null : () => _edit(),
                icon: const Icon(Icons.create_new_folder_outlined),
              ),
            ],
          ),
          if (_rows.isEmpty && !_busy)
            const ListTile(title: Text('Keine Einträge')),
          for (final item in _rows)
            ListTile(
              key: ValueKey((item.kind, item.id)),
              leading: Icon(
                item.kind == CatalogItemKind.folder
                    ? Icons.folder_outlined
                    : Icons.insert_drive_file_outlined,
              ),
              title: Text(item.name),
              onTap: item.kind != CatalogItemKind.folder || _busy
                  ? null
                  : () => _navigate(item),
              trailing: item.kind == CatalogItemKind.file
                  ? IconButton(
                      tooltip: 'Dateidetails',
                      onPressed: _busy ? null : () => _showDetails(item),
                      icon: const Icon(Icons.info_outline),
                    )
                  : PopupMenuButton<_FolderAction>(
                      tooltip: 'Ordneraktionen',
                      enabled: !_busy,
                      onSelected: (action) => switch (action) {
                        _FolderAction.rename => _edit(item),
                        _FolderAction.move => _move(item),
                        _FolderAction.delete => _delete(item),
                      },
                      itemBuilder: (_) => const [
                        PopupMenuItem(
                          value: _FolderAction.rename,
                          child: Text('Umbenennen'),
                        ),
                        PopupMenuItem(
                          value: _FolderAction.move,
                          child: Text('Verschieben'),
                        ),
                        PopupMenuItem(
                          value: _FolderAction.delete,
                          child: Text('Löschen'),
                        ),
                      ],
                    ),
            ),
          if (_hasMore)
            TextButton(
              onPressed: _busy ? null : () => _act(() => _load(next: true)),
              child: const Text('Weitere Einträge'),
            ),
        ],
      ],
    );
  }
}

class _FolderDestinationDialog extends StatefulWidget {
  const _FolderDestinationDialog({required this.catalog, required this.moving});
  final LocalCatalog catalog;
  final CatalogItem moving;

  @override
  State<_FolderDestinationDialog> createState() => _FolderDestinationState();
}

class _FolderDestinationState extends State<_FolderDestinationDialog> {
  final _parents = <CatalogItem>[];
  final _children = <CatalogItem>[];
  bool _more = false;
  bool _busy = false;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load({bool more = false}) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _failed = false;
      if (!more) _children.clear();
    });
    try {
      final last = more ? _children.lastOrNull : null;
      final page = await widget.catalog.children(
        CatalogItemKind.folder,
        parent: _parents.lastOrNull?.id,
        after: last == null ? null : (order: last.order, id: last.id),
      );
      if (mounted)
        setState(() {
          _children.addAll(page);
          _more = page.length == 50;
        });
    } on Object {
      if (mounted) setState(() => _failed = true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    scrollable: true,
    title: const Text('Zielordner auswählen'),
    content: SizedBox(
      width: 440,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (_busy) const LinearProgressIndicator(),
          if (_failed) const Text('Ordner konnten nicht geladen werden.'),
          if (_parents.isNotEmpty)
            ListTile(
              leading: const Icon(Icons.arrow_upward),
              title: Text(_parents.last.name),
              onTap: _busy
                  ? null
                  : () {
                      _parents.removeLast();
                      _load();
                    },
            ),
          for (final item in _children)
            if (item.id != widget.moving.id)
              ListTile(
                leading: const Icon(Icons.folder_outlined),
                title: Text(item.name),
                onTap: _busy
                    ? null
                    : () {
                        _parents.add(item);
                        _load();
                      },
              ),
          if (_more)
            TextButton(
              onPressed: _busy ? null : () => _load(more: true),
              child: const Text('Weitere Ordner laden'),
            ),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Abbrechen'),
      ),
      FilledButton(
        onPressed: _busy || _failed
            ? null
            : () => Navigator.pop(context, (parent: _parents.lastOrNull?.id)),
        child: Text(
          _parents.isEmpty
              ? 'In die Wurzel verschieben'
              : 'Hierher verschieben',
        ),
      ),
    ],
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
