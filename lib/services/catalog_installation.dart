import 'dart:io';
import 'dart:typed_data';

import '../adapters/sqlite/catalog_repository.dart';

Future<Uint8List> catalogInstallationId(Directory root, Uint8List fresh) async {
  final target = File('${root.path}${Platform.pathSeparator}installation-id');
  final lock = await File('${target.path}.lock').open(mode: FileMode.append);
  try {
    await lock.lock(FileLock.blockingExclusive);
    if (await target.exists()) {
      final source = await target.open();
      try {
        final bytes = await source.read(17);
        if (bytes.length != 16) {
          throw const CatalogException(CatalogError.corrupt);
        }
        return bytes;
      } finally {
        await source.close();
      }
    }
    final stage = await root.createTemp('catalog-stage-');
    try {
      final file = File(
        '${stage.path}${Platform.pathSeparator}installation-id',
      );
      await file.writeAsBytes(fresh, flush: true);
      await file.rename(target.path);
      return fresh;
    } finally {
      await stage.delete(recursive: true);
    }
  } finally {
    await lock.close();
  }
}
