import 'package:flutter/material.dart';

import '../../adapters/sqlite/catalog_repository.dart';
import '../../services/local_catalog.dart';

Future<({String? parent})?> showCatalogFolderDestination(
  BuildContext context,
  LocalCatalog catalog, {
  String? excludedId,
  bool gallerySource = false,
}) => showDialog<({String? parent})>(
  context: context,
  builder: (_) => _FolderDestinationDialog(
    catalog: catalog,
    excludedId: excludedId,
    gallerySource: gallerySource,
  ),
);

class _FolderDestinationDialog extends StatefulWidget {
  const _FolderDestinationDialog({
    required this.catalog,
    this.excludedId,
    required this.gallerySource,
  });
  final LocalCatalog catalog;
  final String? excludedId;
  final bool gallerySource;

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
    title: Text(
      widget.gallerySource ? 'Quellordner wählen' : 'Zielordner auswählen',
    ),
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
            if (item.id != widget.excludedId)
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
          widget.gallerySource
              ? 'Als Quelle verwenden'
              : _parents.isEmpty
              ? 'In die Wurzel verschieben'
              : 'Hierher verschieben',
        ),
      ),
    ],
  );
}
