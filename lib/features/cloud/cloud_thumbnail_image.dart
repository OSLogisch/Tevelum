import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../../services/cloud_tree.dart';
import '../../services/cloud_vault_session.dart';
import 'cloud_style.dart';

/// Owns one decoded preview. It never enters Flutter's global image cache.
class CloudThumbnailImage extends StatefulWidget {
  const CloudThumbnailImage({
    super.key,
    required this.session,
    required this.file,
    this.directEntry,
    this.fit = BoxFit.cover,
  });

  final CloudVaultSession session;
  final CloudFile file;
  final CloudEntry? directEntry;
  final BoxFit fit;

  @override
  State<CloudThumbnailImage> createState() => _CloudThumbnailImageState();
}

class _CloudThumbnailImageState extends State<CloudThumbnailImage> {
  ui.Image? _image;
  int _request = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void didUpdateWidget(CloudThumbnailImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.file != widget.file ||
        oldWidget.session != widget.session ||
        oldWidget.directEntry?.directKind != widget.directEntry?.directKind) {
      _release();
      unawaited(_load());
    }
  }

  Future<void> _load() async {
    final direct = widget.directEntry;
    if (widget.file.thumbnailMessageId == null &&
        (direct?.directKind != CloudDirectKind.plain ||
            !widget.file.mimeType.startsWith('image/'))) {
      return;
    }
    final token = ++_request;
    final ui.Image? result;
    try {
      result = direct == null
          ? await widget.session.thumbnail(widget.file)
          : await widget.session.thumbnailDirect(direct);
    } on Exception {
      return;
    }
    if (!mounted || token != _request) {
      result?.dispose();
      return;
    }
    setState(() => _image = result);
  }

  void _release() {
    _request++;
    _image?.dispose();
    _image = null;
  }

  @override
  void dispose() {
    _release();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => _image == null
      ? Center(
          child: Icon(cloudFileIcon(widget.file.mimeType), color: cloudMuted),
        )
      : RawImage(image: _image, fit: widget.fit);
}
