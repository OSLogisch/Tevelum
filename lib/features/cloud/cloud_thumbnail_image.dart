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
    this.fit = BoxFit.cover,
  });

  final CloudVaultSession session;
  final CloudFile file;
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
    if (oldWidget.file != widget.file || oldWidget.session != widget.session) {
      _release();
      unawaited(_load());
    }
  }

  Future<void> _load() async {
    if (widget.file.thumbnailMessageId == null) return;
    final token = ++_request;
    final result = await widget.session.thumbnail(widget.file);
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
