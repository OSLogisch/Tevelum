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
  });

  final CloudVaultSession session;
  final CloudVaultRecord vault;
  final List<CloudVaultRecord> otherVaults;
  final String? selected;
  final ValueChanged<String> onSelect;
  final ValueChanged<CloudVaultRecord> onVault;

  @override
  State<CloudGalleryPane> createState() => _CloudGalleryPaneState();
}

class _CloudGalleryPaneState extends State<CloudGalleryPane> {
  bool _newest = true;
  bool _busy = false;
  String? _notice;
  int _limit = 60;

  CloudVaultProfile get _profile => widget.session.tree.profile!;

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

  Future<void> _write(List<CloudGallery> galleries) => _run(
    () => widget.session.saveProfile(
      CloudVaultProfile(
        name: _profile.name,
        icon: _profile.icon,
        color: _profile.color,
        galleries: galleries,
      ),
    ),
  );

  Future<void> _edit(CloudGallery? previous) async {
    final folders = widget.session.tree.entries.values
        .where((entry) => entry.isFolder)
        .toList();
    final result =
        await showDialog<({CloudAppearance appearance, String folderId})>(
          context: context,
          useRootNavigator: false,
          builder: (_) => _GalleryEditor(
            initial: previous,
            folders: folders,
            path: (id) => widget.session.tree
                .breadcrumbs(id)
                .map((entry) => entry.name)
                .join(' › '),
          ),
        );
    if (!mounted || result == null) return;
    final appearance = result.appearance;
    final item = (
      id: previous?.id ?? widget.session.newGalleryId(),
      name: appearance.name,
      icon: appearance.icon,
      color: appearance.color,
      folderId: result.folderId,
    );
    await _write([
      for (final gallery in _profile.galleries)
        if (gallery.id == item.id) item else gallery,
      if (previous == null) item,
    ]);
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

  List<CloudEntry> _files(CloudGallery? active) {
    if (active == null) return const [];
    final files = widget.session.tree
        .childrenOf(active.folderId)
        .where(
          (entry) =>
              entry.file?.mimeType.startsWith('image/') == true ||
              entry.file?.mimeType.startsWith('video/') == true,
        )
        .toList();
    return files..sort((left, right) {
      final byDate = left.file!.addedAt.compareTo(right.file!.addedAt);
      if (byDate == 0) return left.id.compareTo(right.id);
      return _newest ? -byDate : byDate;
    });
  }

  DateTime _day(DateTime utc) {
    final date = utc.toLocal();
    return DateTime(date.year, date.month, date.day);
  }

  @override
  Widget build(BuildContext context) {
    final active = _active;
    final accent = active == null ? cloudAccent : Color(active.color);
    final files = _files(active);
    final grouped = <DateTime, List<CloudEntry>>{};
    for (final item in files.take(_limit)) {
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
                        onPressed: () => setState(() => _newest = !_newest),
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
                      itemCount: _profile.galleries.length,
                      separatorBuilder: (_, _) => const SizedBox(width: 8),
                      itemBuilder: (_, index) {
                        final gallery = _profile.galleries[index];
                        final color = Color(gallery.color);
                        final selected = gallery.id == active?.id;
                        final ink = selected ? cloudInk(color) : color;
                        return OutlinedButton.icon(
                          onPressed: selected
                              ? null
                              : () => widget.onSelect(gallery.id),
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
                              'Ende-zu-Ende verschlüsselte Galerie',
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
                    open: () => _open(files, files.indexOf(item)),
                  );
                },
              ),
            ),
          ],
          if (files.isEmpty)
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
          if (files.length > _limit)
            SliverToBoxAdapter(
              child: TextButton(
                onPressed: () => setState(() => _limit += 60),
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

  void _open(List<CloudEntry> files, int index) {
    showDialog<void>(
      context: context,
      useRootNavigator: false,
      useSafeArea: false,
      barrierColor: Colors.black,
      builder: (dialog) =>
          _GalleryViewer(files: files, index: index, session: widget.session),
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
          CloudThumbnailImage(session: session, file: item.file!),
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
                const Icon(Icons.lock_outline, size: 15),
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
                        cloudSize(item.file!.size),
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
  });
  final List<CloudEntry> files;
  final int index;
  final CloudVaultSession session;

  @override
  State<_GalleryViewer> createState() => _GalleryViewerState();
}

class _GalleryViewerState extends State<_GalleryViewer> {
  late final _page = PageController(initialPage: widget.index);
  late int _index = widget.index;

  @override
  void dispose() {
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
                  widget.files[_index].name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              Padding(
                padding: const EdgeInsets.all(10),
                child: Text('${_index + 1} / ${widget.files.length}'),
              ),
            ],
          ),
          Expanded(
            child: PageView.builder(
              controller: _page,
              itemCount: widget.files.length,
              onPageChanged: (index) => setState(() => _index = index),
              itemBuilder: (_, index) => CloudThumbnailImage(
                session: widget.session,
                file: widget.files[index].file!,
                fit: BoxFit.contain,
              ),
            ),
          ),
        ],
      ),
    ),
  );
}

class _GalleryEditor extends StatefulWidget {
  const _GalleryEditor({
    required this.initial,
    required this.folders,
    required this.path,
  });
  final CloudGallery? initial;
  final List<CloudEntry> folders;
  final String Function(String) path;

  @override
  State<_GalleryEditor> createState() => _GalleryEditorState();
}

class _GalleryEditorState extends State<_GalleryEditor> {
  late final _name = TextEditingController(text: widget.initial?.name);
  late int _icon = widget.initial?.icon ?? 3;
  late int _color = widget.initial?.color ?? cloudAccent.toARGB32();
  late String? _folder = widget.initial?.folderId;

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final folder = _folder;
    final valid =
        folder != null &&
        widget.folders.any((entry) => entry.id == folder) &&
        _name.text.trim().isNotEmpty;
    return AlertDialog(
      scrollable: true,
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
              title: Text(
                folder == null ? 'Ordner auswählen' : widget.path(folder),
              ),
              trailing: const Icon(Icons.chevron_right),
              onTap: () async {
                final selected = await showDialog<String>(
                  context: context,
                  useRootNavigator: false,
                  builder: (dialog) => SimpleDialog(
                    title: const Text('Quellordner auswählen'),
                    children: [
                      for (final folder in widget.folders)
                        SimpleDialogOption(
                          onPressed: () => Navigator.pop(dialog, folder.id),
                          child: Text(widget.path(folder.id)),
                        ),
                      if (widget.folders.isEmpty)
                        const Padding(
                          padding: EdgeInsets.all(18),
                          child: Text(
                            'Erstelle zuerst einen Ordner in diesem Tresor.',
                          ),
                        ),
                    ],
                  ),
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
                  folderId: folder,
                ))
              : null,
          icon: const Icon(Icons.check),
          label: const Text('Speichern'),
        ),
      ],
    );
  }
}
