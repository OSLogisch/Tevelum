import 'dart:async';

import 'package:flutter/material.dart';

import '../../services/cloud_tree.dart';
import '../../services/cloud_vault_session.dart';
import '../../services/cloud_vault_store.dart';
import 'cloud_dialogs.dart';
import 'cloud_style.dart';
import 'cloud_thumbnail_image.dart';

class CloudGalleryPane extends StatefulWidget {
  const CloudGalleryPane({
    super.key,
    required this.session,
    required this.vault,
    required this.otherVaults,
    required this.selected,
    required this.onSelect,
    required this.onVault,
    this.sourceVaults = const {},
    this.onExternalGallery,
  });

  final CloudVaultSession session;
  final CloudVaultRecord vault;
  final List<CloudVaultRecord> otherVaults;
  final String? selected;
  final ValueChanged<String> onSelect;
  final ValueChanged<CloudVaultRecord> onVault;
  final Map<CloudVaultRecord, CloudVaultSession> sourceVaults;
  final void Function(CloudVaultRecord, String)? onExternalGallery;

  @override
  State<CloudGalleryPane> createState() => _CloudGalleryPaneState();
}

class _CloudGalleryPaneState extends State<CloudGalleryPane> {
  bool _newest = true;
  bool _busy = false;
  String? _notice;
  final _files = <CloudEntry>[];
  CloudEntryCursor? _next;
  late StreamSubscription<void> _updates;

  @override
  void initState() {
    super.initState();
    _loadPage();
    _listen();
  }

  void _listen() {
    _updates = widget.session.updates.listen((_) {
      if (mounted) setState(_loadPage);
    });
  }

  @override
  void didUpdateWidget(CloudGalleryPane oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.session != widget.session) {
      unawaited(_updates.cancel());
      _listen();
      _loadPage();
    } else if (oldWidget.selected != widget.selected) {
      _loadPage();
    }
  }

  @override
  void dispose() {
    unawaited(_updates.cancel());
    super.dispose();
  }

  CloudVaultProfile get _profile => widget.session.profile!;

  CloudGallery? get _active =>
      _profile.galleries
          .where((item) => item.id == widget.selected)
          .firstOrNull ??
      _profile.galleries.firstOrNull;

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _notice = null;
    });
    try {
      await action();
    } on Object {
      if (mounted)
        setState(
          () => _notice = 'Die Galerie konnte nicht aktualisiert werden.',
        );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _write(
    List<CloudGallery> galleries, {
    CloudVaultSession? target,
  }) => _run(() {
    final session = target ?? widget.session;
    final profile = session.profile!;
    return session.saveProfile(
      CloudVaultProfile(
        name: profile.name,
        icon: profile.icon,
        color: profile.color,
        galleries: galleries,
      ),
    );
  });

  Future<void> _edit(CloudGallery? previous) async {
    final sources = {
      if (previous == null) ...widget.sourceVaults,
      widget.vault: widget.session,
    };
    final result =
        await showDialog<({CloudAppearance appearance, _GalleryFolder folder})>(
          context: context,
          useRootNavigator: false,
          builder: (_) => _GalleryEditor(initial: previous, sources: sources),
        );
    if (!mounted || result == null) return;
    final appearance = result.appearance;
    final target = sources[result.folder.vault]!;
    final item = (
      id: previous?.id ?? target.newGalleryId(),
      name: appearance.name,
      icon: appearance.icon,
      color: appearance.color,
      folderId: result.folder.id,
    );
    await _write([
      for (final gallery in target.profile!.galleries)
        if (gallery.id == item.id) item else gallery,
      if (previous == null) item,
    ], target: target);
  }

  Future<void> _remove(CloudGallery active) async {
    final confirm = await showDialog<bool>(
      context: context,
      useRootNavigator: false,
      builder: (dialog) => AlertDialog(
        title: const Text('Galerie entfernen'),
        content: Text(
          '„${active.name}“ aus der Galerieansicht entfernen? Die Quelldateien bleiben erhalten.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog),
            child: const Text('Abbrechen'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialog, true),
            child: const Text('Entfernen'),
          ),
        ],
      ),
    );
    if (!mounted || confirm != true) return;
    await _write(
      _profile.galleries.where((item) => item.id != active.id).toList(),
    );
  }

  CloudEntryOrder get _order =>
      _newest ? CloudEntryOrder.newest : CloudEntryOrder.oldest;

  void _loadPage({bool more = false}) {
    final folder = _active?.folderId;
    if (!more) _files.clear();
    if (folder == null || !widget.session.tree.isVisible(folder)) {
      _next = null;
      return;
    }
    final page = widget.session.tree.page(
      parentId: folder,
      mediaOnly: true,
      order: _order,
      after: more ? _next : null,
    );
    _files.addAll(page.items);
    _next = page.next;
  }

  DateTime _day(DateTime utc) {
    final date = utc.toLocal();
    return DateTime(date.year, date.month, date.day);
  }

  @override
  Widget build(BuildContext context) {
    final active = _active;
    final galleryLinks = [
      for (final gallery in _profile.galleries)
        (vault: widget.vault, gallery: gallery),
      for (final entry in widget.sourceVaults.entries)
        if (entry.key.id != widget.vault.id)
          for (final gallery
              in entry.value.profile?.galleries ?? const <CloudGallery>[])
            (vault: entry.key, gallery: gallery),
    ];
    final accent = active == null ? cloudAccent : Color(active.color);
    final grouped = <DateTime, List<CloudEntry>>{};
    for (final item in _files) {
      (grouped[_day(item.file!.addedAt)] ??= []).add(item);
    }
    return RefreshIndicator(
      onRefresh: () => _run(widget.session.refresh),
      child: CustomScrollView(
        physics: const AlwaysScrollableScrollPhysics(),
        slivers: [
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(17, 14, 17, 15),
            sliver: SliverToBoxAdapter(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const CloudBrand(),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      const Expanded(
                        child: Text(
                          'Galerie',
                          style: TextStyle(
                            fontSize: 34,
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                      ),
                      OutlinedButton.icon(
                        onPressed: () => setState(() {
                          _newest = !_newest;
                          _loadPage();
                        }),
                        icon: const Icon(Icons.swap_vert, size: 17),
                        label: Text('Datum ${_newest ? '↓' : '↑'}'),
                      ),
                      const SizedBox(width: 8),
                      IconButton.filled(
                        tooltip: 'Neue Galerie',
                        onPressed: _busy ? null : () => _edit(null),
                        icon: const Icon(Icons.add, size: 25),
                      ),
                      if (active != null || widget.otherVaults.isNotEmpty)
                        PopupMenuButton<String>(
                          tooltip: 'Galerieoptionen',
                          onSelected: (value) {
                            if (value == 'edit') {
                              _edit(active);
                            } else if (value == 'remove' && active != null) {
                              _remove(active);
                            } else if (value == 'earlier' && active != null) {
                              final galleries = List.of(_profile.galleries);
                              final index = galleries.indexOf(active);
                              if (index > 0) {
                                galleries.removeAt(index);
                                galleries.insert(index - 1, active);
                                _write(galleries);
                              }
                            } else if (value == 'later' && active != null) {
                              final galleries = List.of(_profile.galleries);
                              final index = galleries.indexOf(active);
                              if (index >= 0 && index < galleries.length - 1) {
                                galleries.removeAt(index);
                                galleries.insert(index + 1, active);
                                _write(galleries);
                              }
                            } else {
                              final vault = widget.otherVaults
                                  .where((record) => record.id == value)
                                  .firstOrNull;
                              if (vault != null) widget.onVault(vault);
                            }
                          },
                          itemBuilder: (_) => [
                            if (active != null) ...[
                              const PopupMenuItem(
                                value: 'edit',
                                child: Text('Bearbeiten'),
                              ),
                              const PopupMenuItem(
                                value: 'earlier',
                                child: Text('Nach links verschieben'),
                              ),
                              const PopupMenuItem(
                                value: 'later',
                                child: Text('Nach rechts verschieben'),
                              ),
                              const PopupMenuItem(
                                value: 'remove',
                                child: Text('Entfernen'),
                              ),
                            ],
                            for (final vault in widget.otherVaults)
                              PopupMenuItem(
                                value: vault.id,
                                child: Text(vault.name),
                              ),
                          ],
                        ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  SizedBox(
                    height: 46,
                    child: ListView.separated(
                      scrollDirection: Axis.horizontal,
                      itemCount: galleryLinks.length,
                      separatorBuilder: (_, _) => const SizedBox(width: 8),
                      itemBuilder: (_, index) {
                        final link = galleryLinks[index];
                        final gallery = link.gallery;
                        final local = link.vault.id == widget.vault.id;
                        final color = Color(gallery.color);
                        final selected = local && gallery.id == active?.id;
                        final ink = selected ? cloudInk(color) : color;
                        return OutlinedButton.icon(
                          onPressed: selected
                              ? null
                              : () {
                                  if (local) {
                                    widget.onSelect(gallery.id);
                                  } else {
                                    widget.onExternalGallery?.call(
                                      link.vault,
                                      gallery.id,
                                    );
                                  }
                                },
                          icon: Icon(cloudIcon(gallery.icon), size: 18),
                          label: Text(
                            gallery.name,
                            style: const TextStyle(fontWeight: FontWeight.w700),
                          ),
                          style: OutlinedButton.styleFrom(
                            foregroundColor: ink,
                            disabledForegroundColor: ink,
                            backgroundColor: color.withValues(alpha: 0.10),
                            disabledBackgroundColor: color,
                            side: BorderSide(
                              color: color.withValues(alpha: 0.43),
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                  const SizedBox(height: 15),
                  DecoratedBox(
                    decoration: BoxDecoration(
                      color: cloudPanel,
                      borderRadius: BorderRadius.circular(17),
                      border: Border.all(color: accent.withValues(alpha: 0.48)),
                    ),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 13,
                        vertical: 11,
                      ),
                      child: Row(
                        children: [
                          Icon(Icons.lock_outline, size: 18, color: accent),
                          const SizedBox(width: 7),
                          const Text(
                            'Geschützt',
                            style: TextStyle(fontWeight: FontWeight.w700),
                          ),
                          const SizedBox(width: 9),
                          const Expanded(
                            child: Text(
                              'Geschützter Galeriezugriff',
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 11, color: cloudMuted),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  if (_busy) const LinearProgressIndicator(),
                  if (_notice case final notice?)
                    Semantics(liveRegion: true, child: Text(notice)),
                ],
              ),
            ),
          ),
          for (final date in grouped.entries) ...[
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(17, 8, 17, 10),
                child: Text(
                  _formatDate(date.key),
                  style: const TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ),
            SliverPadding(
              padding: const EdgeInsets.symmetric(horizontal: 9),
              sliver: SliverGrid.builder(
                gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: 3,
                  crossAxisSpacing: 6,
                  mainAxisSpacing: 6,
                  childAspectRatio: 0.9,
                ),
                itemCount: date.value.length,
                itemBuilder: (_, index) {
                  final item = date.value[index];
                  return _GalleryTile(
                    item: item,
                    session: widget.session,
                    open: () => _open(active!.folderId, _files.indexOf(item)),
                  );
                },
              ),
            ),
          ],
          if (_files.isEmpty)
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.all(18),
                child: Text(
                  active == null
                      ? 'Erstelle deine erste Galerie.'
                      : 'Dieser Ordner enthält keine Bilder oder Videos.',
                  style: const TextStyle(color: cloudMuted),
                ),
              ),
            ),
          if (_next != null)
            SliverToBoxAdapter(
              child: TextButton(
                onPressed: () => setState(() => _loadPage(more: true)),
                child: const Text('Weitere anzeigen'),
              ),
            ),
          const SliverToBoxAdapter(child: SizedBox(height: 18)),
        ],
      ),
    );
  }

  String _formatDate(DateTime date) {
    const months = [
      'Januar',
      'Februar',
      'März',
      'April',
      'Mai',
      'Juni',
      'Juli',
      'August',
      'September',
      'Oktober',
      'November',
      'Dezember',
    ];
    return '${date.day}. ${months[date.month - 1]} ${date.year}';
  }

  void _open(String folderId, int index) {
    final files = List<CloudEntry>.of(_files);
    final next = _next;
    final order = _order;
    showDialog<void>(
      context: context,
      useRootNavigator: false,
      useSafeArea: false,
      barrierColor: Colors.black,
      builder: (dialog) => _GalleryViewer(
        files: files,
        index: index,
        session: widget.session,
        folderId: folderId,
        order: order,
        next: next,
      ),
    );
  }
}

class _GalleryTile extends StatelessWidget {
  const _GalleryTile({
    required this.item,
    required this.session,
    required this.open,
  });
  final CloudEntry item;
  final CloudVaultSession session;
  final VoidCallback open;

  @override
  Widget build(BuildContext context) => Material(
    color: cloudPanel,
    clipBehavior: Clip.antiAlias,
    borderRadius: BorderRadius.circular(15),
    child: InkWell(
      onTap: open,
      child: Stack(
        fit: StackFit.expand,
        children: [
          CloudThumbnailImage(
            session: session,
            file: item.file!,
            directEntry: item.directKind == null ? null : item,
          ),
          const DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.center,
                end: Alignment.bottomCenter,
                colors: [Colors.transparent, Color(0xd9000000)],
              ),
            ),
          ),
          Positioned(
            bottom: 8,
            left: 8,
            right: 6,
            child: Row(
              children: [
                Icon(
                  item.directKind == null
                      ? Icons.lock_outline
                      : Icons.send_outlined,
                  size: 15,
                ),
                const SizedBox(width: 4),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        item.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      Text(
                        _directStatus(item.directKind) ??
                            '${cloudSize(item.file!.size)} · ${cloudFileType(item.name, item.file!.mimeType)}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 10, color: cloudMuted),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    ),
  );
}

class _GalleryViewer extends StatefulWidget {
  const _GalleryViewer({
    required this.files,
    required this.index,
    required this.session,
    required this.folderId,
    required this.order,
    required this.next,
  });
  final List<CloudEntry> files;
  final int index;
  final CloudVaultSession session;
  final String folderId;
  final CloudEntryOrder order;
  final CloudEntryCursor? next;

  @override
  State<_GalleryViewer> createState() => _GalleryViewerState();
}

class _GalleryViewerState extends State<_GalleryViewer> {
  late final _page = PageController(initialPage: widget.index);
  late int _index = widget.index;
  late final _files = widget.files;
  late CloudEntryCursor? _next = widget.next;
  late final StreamSubscription<void> _updates;

  @override
  void initState() {
    super.initState();
    _loadMore();
    _updates = widget.session.updates.listen((_) {
      if (!mounted) return;
      final tree = widget.session.tree;
      final item = _files[_index];
      final current = tree.entries[item.id];
      if (!tree.isVisible(item.id) ||
          current?.file != item.file ||
          current?.directKind != item.directKind) {
        Navigator.pop(context);
      } else {
        setState(() {});
      }
    });
  }

  void _loadMore() {
    final next = _next;
    if (next == null || _files.length - _index > 2) return;
    final page = widget.session.tree.page(
      parentId: widget.folderId,
      mediaOnly: true,
      order: widget.order,
      after: next,
    );
    final present = _files.map((entry) => entry.id).toSet();
    _files.addAll(page.items.where((entry) => present.add(entry.id)));
    _next = page.next;
  }

  @override
  void dispose() {
    unawaited(_updates.cancel());
    _page.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Material(
    color: Colors.black,
    child: SafeArea(
      child: Column(
        children: [
          Row(
            children: [
              IconButton(
                onPressed: () => Navigator.pop(context),
                icon: const Icon(Icons.close),
                tooltip: 'Vollbild schließen',
              ),
              Expanded(
                child: Text(
                  _files[_index].name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              Padding(
                padding: const EdgeInsets.all(10),
                child: Text('${_index + 1} / ${_files.length}'),
              ),
            ],
          ),
          Expanded(
            child: PageView.builder(
              controller: _page,
              itemCount: _files.length,
              onPageChanged: (index) => setState(() {
                _index = index;
                _loadMore();
              }),
              itemBuilder: (_, index) {
                final id = _files[index].id;
                final entry = widget.session.tree.entries[id];
                if (entry?.file == null || !widget.session.tree.isVisible(id)) {
                  return const Center(child: Text('Datei nicht verfügbar'));
                }
                return CloudThumbnailImage(
                  session: widget.session,
                  file: entry!.file!,
                  directEntry: entry.directKind == null ? null : entry,
                  fit: BoxFit.contain,
                );
              },
            ),
          ),
        ],
      ),
    ),
  );
}

class _GalleryEditor extends StatefulWidget {
  const _GalleryEditor({required this.initial, required this.sources});
  final CloudGallery? initial;
  final Map<CloudVaultRecord, CloudVaultSession> sources;

  @override
  State<_GalleryEditor> createState() => _GalleryEditorState();
}

class _GalleryEditorState extends State<_GalleryEditor> {
  late final _name = TextEditingController(text: widget.initial?.name);
  late int _icon = widget.initial?.icon ?? 3;
  late int _color = widget.initial?.color ?? cloudAccent.toARGB32();
  late _GalleryFolder? _folder = _initialFolder();

  _GalleryFolder? _initialFolder() {
    final folderId = widget.initial?.folderId;
    if (folderId == null) return null;
    for (final source in widget.sources.entries) {
      final tree = source.value.tree;
      if (tree.entries[folderId]?.isFolder == true &&
          tree.isVisible(folderId)) {
        return _galleryFolder(source.key, tree, folderId, showVault: false);
      }
    }
    return null;
  }

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final folder = _folder;
    final valid = folder != null && _name.text.trim().isNotEmpty;
    return AlertDialog(
      scrollable: true,
      insetPadding: const EdgeInsets.symmetric(horizontal: 18, vertical: 24),
      contentPadding: const EdgeInsets.fromLTRB(20, 16, 20, 12),
      title: Text(
        widget.initial == null ? 'Neue Galerie' : 'Galerie bearbeiten',
      ),
      content: SizedBox(
        width: 350,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TextField(
              controller: _name,
              decoration: const InputDecoration(
                labelText: 'Name',
                prefixIcon: Icon(Icons.image_outlined),
              ),
              maxLength: 128,
              onChanged: (_) => setState(() {}),
            ),
            CloudAppearanceControls(
              icon: _icon,
              color: _color,
              iconOptions: const [3, 1, 4, 5, 7, 6],
              onIcon: (icon) => setState(() => _icon = icon),
              onColor: (color) => setState(() => _color = color),
            ),
            const SizedBox(height: 16),
            const Text(
              'Quellordner',
              style: TextStyle(fontWeight: FontWeight.w700),
            ),
            ListTile(
              leading: const Icon(Icons.send_outlined),
              title: Text(folder?.path ?? 'Ordner auswählen'),
              trailing: const Icon(Icons.chevron_right),
              onTap: () async {
                final selected = await showDialog<_GalleryFolder>(
                  context: context,
                  useRootNavigator: false,
                  builder: (_) =>
                      _GalleryFoldersDialog(sources: widget.sources),
                );
                if (mounted && selected != null)
                  setState(() => _folder = selected);
              },
            ),
            const SizedBox(height: 12),
            const Text(
              'Vorschau',
              style: TextStyle(fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 6),
            DecoratedBox(
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(16),
                border: Border.all(color: Color(_color)),
                color: Color(_color).withValues(alpha: 0.10),
              ),
              child: ListTile(
                leading: Icon(cloudIcon(_icon), color: Color(_color)),
                title: Text(
                  _name.text,
                  style: const TextStyle(fontWeight: FontWeight.w700),
                ),
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Abbrechen'),
        ),
        FilledButton.icon(
          onPressed: valid
              ? () => Navigator.pop(context, (
                  appearance: (
                    name: _name.text.trim(),
                    icon: _icon,
                    color: _color,
                  ),
                  folder: folder,
                ))
              : null,
          icon: const Icon(Icons.check),
          label: const Text('Speichern'),
        ),
      ],
    );
  }
}

typedef _GalleryFolder = ({CloudVaultRecord vault, String id, String path});

_GalleryFolder _galleryFolder(
  CloudVaultRecord vault,
  CloudTree tree,
  String id, {
  required bool showVault,
}) => (
  vault: vault,
  id: id,
  path: [
    if (showVault) vault.name,
    ...tree.breadcrumbs(id).map((entry) => entry.name),
  ].join(' › '),
);

class _GalleryFoldersDialog extends StatefulWidget {
  const _GalleryFoldersDialog({required this.sources});

  final Map<CloudVaultRecord, CloudVaultSession> sources;

  @override
  State<_GalleryFoldersDialog> createState() => _GalleryFoldersDialogState();
}

class _GalleryFoldersDialogState extends State<_GalleryFoldersDialog> {
  final _folders = <CloudVaultRecord, List<_GalleryFolder>>{};
  final _next = <CloudVaultRecord, CloudEntryCursor?>{};

  @override
  void initState() {
    super.initState();
    for (final source in widget.sources.entries) {
      _load(source.key, source.value.tree);
    }
  }

  void _load(CloudVaultRecord vault, CloudTree tree) {
    final page = tree.page(
      allFolders: true,
      foldersOnly: true,
      after: _next[vault],
      limit: 30,
    );
    (_folders[vault] ??= []).addAll(
      page.items.map(
        (entry) => _galleryFolder(
          vault,
          tree,
          entry.id,
          showVault: widget.sources.length > 1,
        ),
      ),
    );
    _next[vault] = page.next;
  }

  @override
  Widget build(BuildContext context) => SimpleDialog(
    title: const Text('Quellordner auswählen'),
    children: [
      for (final source in widget.sources.entries) ...[
        for (final folder in _folders[source.key]!)
          SimpleDialogOption(
            onPressed: () => Navigator.pop(context, folder),
            child: Text(folder.path),
          ),
        if (_next[source.key] != null)
          TextButton(
            onPressed: () =>
                setState(() => _load(source.key, source.value.tree)),
            child: Text(
              widget.sources.length == 1
                  ? 'Weitere Ordner anzeigen'
                  : 'Weitere Ordner in ${source.key.name} anzeigen',
            ),
          ),
      ],
      if (_folders.values.every((folders) => folders.isEmpty))
        const Padding(
          padding: EdgeInsets.all(18),
          child: Text('Erstelle zuerst einen Ordner in diesem Tresor.'),
        ),
    ],
  );
}

String? _directStatus(CloudDirectKind? kind) => switch (kind) {
  CloudDirectKind.plain => 'Telegram · Unverschlüsselt',
  CloudDirectKind.foreignEncrypted => 'Telegram · Fremdverschlüsselt',
  CloudDirectKind.unreadable => 'Telegram · Nicht entschlüsselbar',
  null => null,
};
