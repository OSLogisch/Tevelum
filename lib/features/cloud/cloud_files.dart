import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:tvl_core/tvl_core.dart';

import '../../adapters/platform/document_sources.dart';
import '../../adapters/platform/windows_disk_space.dart';
import '../../services/cloud_tree.dart';
import '../../services/cloud_vault_session.dart';
import '../../services/cloud_vault_store.dart';
import '../../services/local_vault.dart';
import '../../services/windows_verified_export.dart';
import '../files/local_file_actions.dart';
import 'cloud_style.dart';
import 'cloud_thumbnail_image.dart';

enum _Order { name, newest, size }

enum _Action { rename, copy, move, delete }

class CloudFiles extends StatefulWidget {
  const CloudFiles({
    super.key,
    required this.session,
    required this.record,
    required this.local,
    required this.onBack,
    required this.onLock,
    required this.onEdit,
    required this.connected,
  });

  final CloudVaultSession session;
  final CloudVaultRecord record;
  final LocalVault local;
  final VoidCallback onBack;
  final VoidCallback onLock;
  final VoidCallback onEdit;
  final bool connected;

  @override
  State<CloudFiles> createState() => _CloudFilesState();
}

class _CloudFilesState extends State<CloudFiles> {
  final _search = TextEditingController();
  String? _folder;
  _Order _order = _Order.name;
  bool _grid = false;
  bool _busy = false;
  String? _notice;
  int _limit = 60;
  late final StreamSubscription<void> _updates;

  CloudTree get _tree => widget.session.tree;

  @override
  void initState() {
    super.initState();
    _updates = widget.session.updates.listen((_) {
      if (!mounted) return;
      if (_folder != null && !_tree.entries.containsKey(_folder)) {
        _navigate(null);
      } else {
        setState(() {});
      }
    });
  }

  @override
  void dispose() {
    unawaited(_updates.cancel());
    _search.dispose();
    super.dispose();
  }

  void _navigate(String? folder) => setState(() {
    _folder = folder;
    _search.clear();
    _limit = 60;
  });

  Future<void> _run(Future<void> Function() operation) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _notice = null;
    });
    final ancestors = _folder == null
        ? <CloudEntry>[]
        : _tree.breadcrumbs(_folder!);
    try {
      await operation();
      if (!mounted) return;
      if (_folder != null && !_tree.entries.containsKey(_folder)) {
        _navigate(
          ancestors.reversed
              .where((entry) => _tree.entries.containsKey(entry.id))
              .firstOrNull
              ?.id,
        );
      }
    } on TvlException catch (error) {
      if (mounted)
        setState(
          () => _notice = error.code == TvlErrorCode.conflict
              ? 'Die Ordnerstruktur wurde geändert. Aktualisiere die Ansicht.'
              : 'Die Dateioperation ist fehlgeschlagen.',
        );
    } on Object {
      if (mounted)
        setState(
          () => _notice = 'Die Dateioperation konnte nicht bestätigt werden.',
        );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _createFolder() async {
    final name = await _askName(context, 'Neuer Ordner');
    if (!mounted || name == null) return;
    await _run(() => widget.session.createFolder(name, parentId: _folder));
  }

  Future<void> _upload() => _run(() async {
    final folder = _folder ?? await _chooseDestination();
    if (!mounted || folder == null || folder.isEmpty) return;
    List<DocumentSource> sources = const [];
    try {
      const picker = NativeDocumentSources();
      final mobile = Platform.isIOS || Platform.isAndroid;
      final selected = mobile ? null : await openFile();
      if (mobile) sources = await picker.pick(multiple: false);
      if (selected == null && sources.isEmpty) return;
      final free = mobile
          ? await picker.availableCacheBytes()
          : Platform.isWindows
          ? windowsAvailableBytes(await widget.local.directory())
          : TvlArchive.defaultFragmentBytes + 64 * 1024 * 1024;
      final capacity = min(
        TvlArchive.defaultFragmentBytes,
        free - 64 * 1024 * 1024,
      );
      if (capacity < 1024) {
        if (mounted)
          setState(
            () => _notice = 'Zu wenig Speicher für die Upload-Vorbereitung.',
          );
        return;
      }
      await widget.session.upload(
        parentId: folder,
        fragmentBytes: capacity,
        path: selected?.path,
        document: sources.singleOrNull,
      );
    } finally {
      for (final source in sources) {
        await source.close();
      }
    }
  });

  Future<void> _act(_Action action, CloudEntry entry) async {
    switch (action) {
      case _Action.rename:
        final name = await _askName(context, 'Umbenennen', initial: entry.name);
        if (mounted && name != null)
          await _run(() => widget.session.rename(entry.id, name));
      case _Action.copy:
      case _Action.move:
        final target = await _chooseDestination(entry: entry);
        if (!mounted || target == null) return;
        final parent = target.isEmpty ? null : target;
        await _run(() async {
          if (action == _Action.copy) {
            await widget.session.copy(entry.id, parentId: parent);
          } else {
            await widget.session.move(entry.id, parentId: parent);
          }
        });
      case _Action.delete:
        final confirmed = await showDialog<bool>(
          context: context,
          builder: (dialog) => AlertDialog(
            title: const Text('Eintrag löschen'),
            content: Text('„${entry.name}“ aus dem Tresor entfernen?'),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialog),
                child: const Text('Abbrechen'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(dialog, true),
                child: const Text('Löschen'),
              ),
            ],
          ),
        );
        if (mounted && confirmed == true)
          await _run(() => widget.session.delete(entry.id));
    }
  }

  Future<void> _export(CloudEntry entry) => _run(() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: const Text('Original exportieren'),
        content: Text('„${entry.name}“ herunterladen und exportieren?'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog),
            child: const Text('Abbrechen'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialog, true),
            child: const Text('Exportieren'),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true) return;
    final result = await widget.session.restore(entry.file!);
    try {
      if (!mounted) return;
      if (Platform.isIOS || Platform.isAndroid) {
        await const NativeDocumentSources().export(
          result.files.map((file) => file.path).toList(),
        );
      } else if (Platform.isWindows) {
        final destination = await getDirectoryPath(
          confirmButtonText: 'Exportieren',
        );
        if (destination == null) return;
        await exportVerifiedWindowsFile(
          source: result.files.single,
          destination: destination,
          name: entry.name,
        );
      }
    } finally {
      await result.directory.delete(recursive: true);
    }
  });

  Future<String?> _chooseDestination({CloudEntry? entry}) {
    final folders = _tree.entries.values.where(
      (folder) =>
          folder.isFolder &&
          (entry == null ||
              !_tree.breadcrumbs(folder.id).any((node) => node.id == entry.id)),
    );
    return showDialog<String>(
      context: context,
      builder: (_) => SimpleDialog(
        title: const Text('Zielordner wählen'),
        children: [
          if (entry?.isFolder == true)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(context, ''),
              child: const Text('Tresor'),
            ),
          for (final folder in folders)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(context, folder.id),
              child: Text(
                _tree
                    .breadcrumbs(folder.id)
                    .map((node) => node.name)
                    .join(' › '),
              ),
            ),
          if (folders.isEmpty && entry == null)
            const Padding(
              padding: EdgeInsets.all(18),
              child: Text('Erstelle zuerst einen Ordner.'),
            ),
        ],
      ),
    );
  }

  List<CloudEntry> _entries() {
    final query = _search.text.trim().toLowerCase();
    final list = query.isEmpty
        ? _tree.childrenOf(_folder).toList()
        : _tree.entries.values
              .where(
                (entry) =>
                    entry.name.toLowerCase().contains(query) &&
                    (_folder == null ||
                        _tree
                            .breadcrumbs(entry.id)
                            .any(
                              (ancestor) =>
                                  ancestor.id == _folder &&
                                  ancestor.id != entry.id,
                            )),
              )
              .toList();
    int name(CloudEntry a, CloudEntry b) =>
        a.name.toLowerCase().compareTo(b.name.toLowerCase());
    return list..sort((a, b) {
      if (a.isFolder != b.isFolder) return a.isFolder ? -1 : 1;
      final order = switch (_order) {
        _Order.name => name(a, b),
        _Order.newest =>
          (b.file?.addedAt.millisecondsSinceEpoch ?? 0).compareTo(
            a.file?.addedAt.millisecondsSinceEpoch ?? 0,
          ),
        _Order.size => (b.file?.size ?? 0).compareTo(a.file?.size ?? 0),
      };
      if (order != 0) return order;
      final fallback = name(a, b);
      return fallback == 0 ? a.id.compareTo(b.id) : fallback;
    });
  }

  @override
  Widget build(BuildContext context) {
    final color = Color(widget.record.color);
    final path = _folder == null
        ? const <CloudEntry>[]
        : _tree.breadcrumbs(_folder!);
    final entries = _entries();
    final visible = entries.take(_limit).toList();
    return Column(
      children: [
        Expanded(
          child: RefreshIndicator(
            onRefresh: () => _run(widget.session.refresh),
            child: CustomScrollView(
              physics: const AlwaysScrollableScrollPhysics(),
              slivers: [
                SliverPadding(
                  padding: const EdgeInsets.fromLTRB(18, 9, 18, 12),
                  sliver: SliverToBoxAdapter(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            TextButton.icon(
                              onPressed: () {
                                if (path.isEmpty) {
                                  widget.onBack();
                                } else {
                                  _navigate(path.last.parentId);
                                }
                              },
                              icon: const Icon(
                                Icons.chevron_left_rounded,
                                size: 27,
                              ),
                              label: Text(
                                path.isEmpty
                                    ? 'Tresore'
                                    : path.length == 1
                                    ? widget.record.name
                                    : path[path.length - 2].name,
                              ),
                              style: TextButton.styleFrom(
                                foregroundColor: color,
                                padding: EdgeInsets.zero,
                              ),
                            ),
                            const Spacer(),
                            Icon(
                              widget.connected
                                  ? Icons.cloud_done_outlined
                                  : Icons.cloud_off_outlined,
                              color: color,
                            ),
                            const SizedBox(width: 12),
                            PopupMenuButton<String>(
                              tooltip: 'Tresoroptionen',
                              icon: const Icon(Icons.more_horiz),
                              onSelected: (value) => switch (value) {
                                'folder' => _createFolder(),
                                'edit' => widget.onEdit(),
                                _ => widget.onLock(),
                              },
                              itemBuilder: (_) => const [
                                PopupMenuItem(
                                  value: 'folder',
                                  child: Text('Neuer Ordner'),
                                ),
                                PopupMenuItem(
                                  value: 'edit',
                                  child: Text('Tresor bearbeiten'),
                                ),
                                PopupMenuItem(
                                  value: 'lock',
                                  child: Text('Tresor sperren'),
                                ),
                              ],
                            ),
                          ],
                        ),
                        const SizedBox(height: 14),
                        Row(
                          children: [
                            CloudGlyph(
                              cloudIcon(widget.record.icon),
                              color,
                              size: 64,
                            ),
                            const SizedBox(width: 14),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    path.lastOrNull?.name ?? widget.record.name,
                                    style: const TextStyle(
                                      fontSize: 31,
                                      fontWeight: FontWeight.w800,
                                    ),
                                  ),
                                  Row(
                                    children: [
                                      const Icon(
                                        Icons.cloud_outlined,
                                        size: 17,
                                        color: cloudMuted,
                                      ),
                                      const SizedBox(width: 6),
                                      Expanded(
                                        child: Text(
                                          widget.connected
                                              ? 'Cloud verbunden · Verschlüsselt'
                                              : 'Offline · Verschlüsselt',
                                          style: const TextStyle(
                                            color: cloudMuted,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                        if (path.isNotEmpty)
                          SingleChildScrollView(
                            scrollDirection: Axis.horizontal,
                            child: Row(
                              children: [
                                TextButton(
                                  onPressed: () => _navigate(null),
                                  child: Text(widget.record.name),
                                ),
                                for (final entry in path) ...[
                                  const Icon(Icons.chevron_right, size: 16),
                                  TextButton(
                                    onPressed: () => _navigate(entry.id),
                                    child: Text(entry.name),
                                  ),
                                ],
                              ],
                            ),
                          )
                        else
                          const SizedBox(height: 20),
                        TextField(
                          controller: _search,
                          onChanged: (_) => setState(() => _limit = 60),
                          decoration: const InputDecoration(
                            prefixIcon: Icon(Icons.search),
                            hintText: 'Dateien und Ordner suchen',
                          ),
                        ),
                        const SizedBox(height: 12),
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                _search.text.trim().isNotEmpty
                                    ? 'Suchergebnisse'
                                    : path.isEmpty
                                    ? 'Ordner'
                                    : 'Dateien und Ordner',
                                style: const TextStyle(
                                  fontSize: 17,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ),
                            PopupMenuButton<_Order>(
                              tooltip: 'Sortierung',
                              initialValue: _order,
                              icon: const Icon(Icons.filter_alt_outlined),
                              onSelected: (order) =>
                                  setState(() => _order = order),
                              itemBuilder: (_) => const [
                                PopupMenuItem(
                                  value: _Order.name,
                                  child: Text('Name'),
                                ),
                                PopupMenuItem(
                                  value: _Order.newest,
                                  child: Text('Neueste zuerst'),
                                ),
                                PopupMenuItem(
                                  value: _Order.size,
                                  child: Text('Größe'),
                                ),
                              ],
                            ),
                            IconButton(
                              tooltip: 'Liste',
                              isSelected: !_grid,
                              selectedIcon: Icon(
                                Icons.view_headline_rounded,
                                color: color,
                              ),
                              icon: const Icon(Icons.view_headline_rounded),
                              onPressed: () => setState(() => _grid = false),
                            ),
                            IconButton(
                              tooltip: 'Raster',
                              isSelected: _grid,
                              selectedIcon: Icon(
                                Icons.grid_view_rounded,
                                color: color,
                              ),
                              icon: const Icon(Icons.grid_view_rounded),
                              onPressed: () => setState(() => _grid = true),
                            ),
                          ],
                        ),
                        if (_busy) const LinearProgressIndicator(),
                        if (_notice case final notice?)
                          Semantics(liveRegion: true, child: Text(notice)),
                      ],
                    ),
                  ),
                ),
                SliverPadding(
                  padding: const EdgeInsets.symmetric(horizontal: 18),
                  sliver: _grid
                      ? SliverGrid.builder(
                          gridDelegate:
                              const SliverGridDelegateWithMaxCrossAxisExtent(
                                maxCrossAxisExtent: 185,
                                mainAxisExtent: 116,
                                mainAxisSpacing: 8,
                                crossAxisSpacing: 8,
                              ),
                          itemCount: visible.length,
                          itemBuilder: (_, index) =>
                              _fileTile(visible[index], color, grid: true),
                        )
                      : SliverList.builder(
                          itemCount: visible.length,
                          itemBuilder: (_, index) =>
                              _fileTile(visible[index], color),
                        ),
                ),
                if (entries.isEmpty)
                  const SliverToBoxAdapter(
                    child: Padding(
                      padding: EdgeInsets.all(22),
                      child: Text(
                        'Keine Einträge',
                        style: TextStyle(color: cloudMuted),
                      ),
                    ),
                  ),
                if (visible.length < entries.length)
                  SliverToBoxAdapter(
                    child: TextButton(
                      onPressed: () => setState(() => _limit += 60),
                      child: const Text('Weitere anzeigen'),
                    ),
                  ),
              ],
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(18, 8, 18, 10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  LocalFileActions(vault: widget.local, compact: true),
                  const SizedBox(width: 14),
                  Expanded(
                    child: FilledButton.icon(
                      style: FilledButton.styleFrom(
                        backgroundColor: color,
                        foregroundColor: cloudInk(color),
                        minimumSize: const Size(0, 46),
                      ),
                      onPressed: _busy || !widget.connected ? null : _upload,
                      icon: const Icon(Icons.add),
                      label: const Text(
                        'Hochladen',
                        style: TextStyle(fontWeight: FontWeight.w700),
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _fileTile(CloudEntry entry, Color color, {bool grid = false}) {
    final file = entry.file;
    final icon = file == null
        ? Icons.folder_outlined
        : cloudFileIcon(file.mimeType);
    final totals = file == null ? _tree.folderTotals(entry.id) : null;
    final subtitle = totals == null
        ? '${cloudSize(file!.size)} · ${cloudFileType(entry.name, file.mimeType)}'
        : '${totals.files} Dateien · ${cloudSize(totals.bytes)}';
    final menu = PopupMenuButton<_Action>(
      tooltip: 'Optionen für ${entry.name}',
      icon: const Icon(Icons.more_horiz),
      enabled: !_busy && widget.connected,
      onSelected: (action) => _act(action, entry),
      itemBuilder: (_) => const [
        PopupMenuItem(value: _Action.rename, child: Text('Umbenennen')),
        PopupMenuItem(value: _Action.copy, child: Text('Kopieren')),
        PopupMenuItem(value: _Action.move, child: Text('Verschieben')),
        PopupMenuItem(value: _Action.delete, child: Text('Löschen')),
      ],
    );
    final title = Text(
      entry.name,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: const TextStyle(fontWeight: FontWeight.w700),
    );
    final open = file == null
        ? () => _navigate(entry.id)
        : _busy || !widget.connected
        ? null
        : () => _export(entry);
    final thumbnail = file != null && file.thumbnailMessageId != null
        ? ClipRRect(
            borderRadius: BorderRadius.circular(9),
            child: SizedBox.square(
              dimension: 47,
              child: CloudThumbnailImage(session: widget.session, file: file),
            ),
          )
        : null;
    if (grid) {
      return Material(
        color: cloudPanel,
        borderRadius: BorderRadius.circular(16),
        child: InkWell(
          borderRadius: BorderRadius.circular(16),
          onTap: open,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(10, 4, 4, 9),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    thumbnail ?? Icon(icon, size: 26, color: color),
                    const Spacer(),
                    menu,
                  ],
                ),
                title,
                Text(
                  subtitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: cloudMuted, fontSize: 12),
                ),
              ],
            ),
          ),
        ),
      );
    }
    return Column(
      children: [
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: thumbnail ?? CloudGlyph(icon, color, size: 47),
          title: title,
          subtitle: Text(subtitle, style: const TextStyle(color: cloudMuted)),
          trailing: menu,
          onTap: open,
        ),
        const Divider(height: 1, color: cloudLine),
      ],
    );
  }
}

Future<String?> _askName(
  BuildContext context,
  String title, {
  String? initial,
}) async {
  var name = initial ?? '';
  return showDialog<String>(
    context: context,
    builder: (dialog) => AlertDialog(
      title: Text(title),
      content: TextFormField(
        initialValue: initial,
        onChanged: (value) => name = value,
        autofocus: true,
        decoration: const InputDecoration(labelText: 'Name'),
        onFieldSubmitted: (_) => Navigator.pop(dialog, name.trim()),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(dialog),
          child: const Text('Abbrechen'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(dialog, name.trim()),
          child: const Text('Speichern'),
        ),
      ],
    ),
  );
}
