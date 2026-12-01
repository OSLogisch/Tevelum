import 'dart:async';

import 'local_catalog.dart';

/// Holds at most two inactive catalog workers while the workspace is foreground.
final class IdleVaultCatalogs {
  final _catalogs = <String?, LocalCatalog>{};
  bool _foreground = true;

  LocalCatalog? take(String? vaultId) => _catalogs.remove(vaultId);

  void keep(String? vaultId, LocalCatalog catalog) {
    if (!_foreground) {
      unawaited(_close(catalog));
      return;
    }
    discard(vaultId);
    _catalogs[vaultId] = catalog;
    if (_catalogs.length > 2) discard(_catalogs.keys.first);
  }

  void discard(String? vaultId) {
    final catalog = _catalogs.remove(vaultId);
    if (catalog != null) unawaited(_close(catalog));
  }

  void setForeground(bool foreground) {
    _foreground = foreground;
    if (!foreground) clear();
  }

  void clear() {
    for (final catalog in _catalogs.values) {
      unawaited(_close(catalog));
    }
    _catalogs.clear();
  }

  Future<void> _close(LocalCatalog catalog) async {
    try {
      await catalog.close();
    } on Object {
      // The worker closes its SQLite connection when it exits.
    }
  }
}
