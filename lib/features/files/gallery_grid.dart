import 'dart:async';
import 'dart:math';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../../adapters/sqlite/catalog_repository.dart';
import '../../adapters/sqlite/gallery_cache.dart';
import '../../services/local_catalog.dart';
import '../../services/storage_transport.dart';
import '../../services/telegram_workspace.dart';
import '../settings/telegram_group_dialog.dart';

Future<void> showGalleryPreview(
  BuildContext context,
  LocalCatalog catalog,
  CatalogItem file, {
  StorageScope? scope,
  TelegramWorkspace? workspace,
}) async {
  Widget build(BuildContext dialog) => AlertDialog(
    title: Text(file.name),
    content: SizedBox(
      width: 300,
      child: _Thumbnail(
        catalog: catalog,
        file: file,
        showName: false,
        scope: scope,
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(dialog),
        child: const Text('Schließen'),
      ),
    ],
  );
  final source = file.telegramSource;
  if (source != null && workspace != null) {
    await showTelegramGroupDialog<void>(
      context,
      workspace,
      source.topic.scope,
      build,
    );
  } else {
    await showDialog<void>(context: context, builder: build);
  }
}

class GalleryGrid extends StatelessWidget {
  const GalleryGrid({
    super.key,
    required this.catalog,
    required this.files,
    required this.onOpen,
    this.scope,
  });

  final LocalCatalog catalog;
  final List<CatalogItem> files;
  final ValueChanged<CatalogItem> onOpen;
  final StorageScope? scope;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      const gap = 8.0;
      final columns = max(1, ((constraints.maxWidth + gap) / 116).floor());
      final width = (constraints.maxWidth - (columns - 1) * gap) / columns;
      return Wrap(
        spacing: gap,
        runSpacing: gap,
        children: [
          for (final file in files)
            SizedBox(
              key: ValueKey(file.id),
              width: width,
              child: _Thumbnail(
                catalog: catalog,
                file: file,
                scope: scope,
                onOpen: () => onOpen(file),
              ),
            ),
        ],
      );
    },
  );
}

class _Thumbnail extends StatefulWidget {
  const _Thumbnail({
    required this.catalog,
    required this.file,
    this.onOpen,
    this.showName = true,
    this.scope,
  });

  final LocalCatalog catalog;
  final CatalogItem file;
  final VoidCallback? onOpen;
  final bool showName;
  final StorageScope? scope;

  @override
  State<_Thumbnail> createState() => _ThumbnailState();
}

class _ThumbnailState extends State<_Thumbnail> {
  ui.Image? _image;
  int _request = 0;

  @override
  void initState() {
    super.initState();
    galleryCacheRevision.addListener(_clearCachedImage);
    unawaited(_load());
  }

  @override
  void didUpdateWidget(covariant _Thumbnail oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.catalog != oldWidget.catalog ||
        widget.file != oldWidget.file ||
        widget.scope != oldWidget.scope) {
      _image?.dispose();
      _image = null;
      unawaited(_load());
    }
  }

  void _clearCachedImage() {
    setState(() {
      _image?.dispose();
      _image = null;
    });
    unawaited(_load());
  }

  Future<void> _load() async {
    final request = ++_request;
    try {
      final bytes = await widget.catalog.galleryThumbnail(
        widget.file.id,
        scope: widget.scope,
      );
      if (bytes == null) return;
      try {
        if (!mounted || request != _request) return;
        final codec = await ui.instantiateImageCodec(bytes);
        try {
          final image = (await codec.getNextFrame()).image;
          if (!mounted || request != _request) {
            image.dispose();
            return;
          }
          setState(() => _image = image);
        } finally {
          codec.dispose();
        }
      } finally {
        bytes.fillRange(0, bytes.length, 0);
      }
    } on Object {
      // A missing or unreadable preview leaves the image tile available.
    }
  }

  @override
  void dispose() {
    galleryCacheRevision.removeListener(_clearCachedImage);
    _image?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Material(
      color: colors.surfaceContainerLow,
      borderRadius: BorderRadius.circular(12),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: widget.onOpen,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            AspectRatio(
              aspectRatio: 1,
              child: _image == null
                  ? Icon(Icons.image_outlined, color: colors.onSurfaceVariant)
                  : RawImage(image: _image, fit: BoxFit.cover),
            ),
            if (widget.showName)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                child: Text(
                  widget.file.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
          ],
        ),
      ),
    );
  }
}
