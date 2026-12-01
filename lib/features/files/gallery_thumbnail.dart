import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:tvl_core/tvl_core.dart';

import '../../services/local_vault.dart';

typedef RecordCatalogArchive = Future<void> Function(TvlManifest, Uint8List?);

const _maxSourceBytes = 12 * 1024 * 1024;
const _thumbnailSide = 192;

bool isGalleryImage(String name, String? mime) =>
    mime?.toLowerCase().startsWith('image/') == true ||
    const {
      'png',
      'jpg',
      'jpeg',
      'webp',
      'gif',
      'bmp',
      'heic',
      'heif',
      'avif',
    }.contains(name.split('.').last.toLowerCase());

bool canBuildGalleryThumbnail(String name, String? mime, int size) =>
    size > 0 && size <= _maxSourceBytes && isGalleryImage(name, mime);

Future<Uint8List?> galleryThumbnailFromFile(
  TvlManifest manifest,
  File source,
) => buildGalleryThumbnail(manifest, (bytes) async {
  final input = await source.open();
  try {
    var offset = 0;
    while (offset < bytes.length) {
      final count = await input.readInto(bytes, offset);
      if (count == 0) break;
      offset += count;
    }
    return offset;
  } finally {
    await input.close();
  }
});

/// Accepts a complete, bounded source and checks it against the authenticated
/// manifest before decoding. The encoded preview stays in memory until stored.
Future<Uint8List?> buildGalleryThumbnail(
  TvlManifest manifest,
  Future<int> Function(Uint8List bytes) read,
) async {
  if (!canBuildGalleryThumbnail(manifest.name, manifest.mime, manifest.size)) {
    return null;
  }
  final source = Uint8List(manifest.size);
  ui.ImmutableBuffer? buffer;
  ui.ImageDescriptor? descriptor;
  ui.Codec? codec;
  ui.Image? image;
  try {
    if (await read(source) != source.length) return null;
    final sodium = await LocalVault.openSodium();
    final hash = sodium.crypto.genericHash(message: source, outLen: 32);
    if (hash.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join() !=
        manifest.contentHash)
      return null;
    buffer = await ui.ImmutableBuffer.fromUint8List(source);
    descriptor = await ui.ImageDescriptor.encoded(buffer);
    final pixels = descriptor.width * descriptor.height;
    if (pixels > 40 * 1024 * 1024) return null;
    final scale = min(
      1.0,
      _thumbnailSide / max(descriptor.width, descriptor.height),
    );
    codec = await descriptor.instantiateCodec(
      targetWidth: max(1, (descriptor.width * scale).round()),
      targetHeight: max(1, (descriptor.height * scale).round()),
    );
    image = (await codec.getNextFrame()).image;
    final png = await image.toByteData(format: ui.ImageByteFormat.png);
    return png == null
        ? null
        : png.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes);
  } on Object {
    // A preview is optional for unsupported or unavailable original files.
    return null;
  } finally {
    source.fillRange(0, source.length, 0);
    image?.dispose();
    codec?.dispose();
    descriptor?.dispose();
    buffer?.dispose();
  }
}
