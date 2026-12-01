import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';

import '../../adapters/sqlite/gallery_cache.dart';
import '../../services/local_vault.dart';
import '../../services/storage_usage.dart';
import '../../services/telegram_restore_export_stage.dart';
import '../../services/telegram_restore_jobs.dart';
import '../../services/telegram_workspace.dart';

Future<void> showStorageUsage(
  BuildContext context, {
  LocalVault? vault,
  TelegramWorkspace? workspace,
  List<LocalVault> vaults = const [],
}) => showDialog<void>(
  context: context,
  builder: (_) =>
      _StorageUsageDialog(vault: vault, workspace: workspace, vaults: vaults),
);

class _StorageUsageDialog extends StatefulWidget {
  const _StorageUsageDialog({this.vault, this.workspace, required this.vaults});

  final LocalVault? vault;
  final TelegramWorkspace? workspace;
  final List<LocalVault> vaults;

  @override
  State<_StorageUsageDialog> createState() => _StorageUsageDialogState();
}

class _StorageUsageDialogState extends State<_StorageUsageDialog> {
  late final Future<Set<Directory>> _cacheRoots;
  late final Future<int?> _local;
  late final Future<int?> _cloud;
  late Future<int> _cache;
  late Future<int> _galleryCache;
  bool _clearing = false;

  @override
  void initState() {
    super.initState();
    _cacheRoots = _readCacheRoots();
    _cache = _cacheBytes();
    _galleryCache = galleryCacheBytes(widget.vaults);
    _local = _localBytes();
    _cloud = _cloudBytes();
  }

  Future<Set<Directory>> _readCacheRoots() async {
    final app = await getApplicationCacheDirectory();
    final restore = await TelegramRestoreJobs.restoreScratchDirectory();
    return {
      for (final path in {
        await app.resolveSymbolicLinks(),
        await restore.resolveSymbolicLinks(),
      })
        Directory(path),
    };
  }

  Future<int> _localBytes() async {
    final support = await getApplicationSupportDirectory();
    final cachePaths = {
      for (final directory in await _cacheRoots) directory.path,
    };
    final privateBytes = await storageDirectoryBytes(
      support,
      excludedPaths: cachePaths,
    );
    if (!Platform.isIOS) return privateBytes;
    final documents = await getApplicationDocumentsDirectory();
    return privateBytes + await storageDirectoryBytes(documents);
  }

  Future<int> _cacheBytes() async {
    var bytes = 0;
    final roots = await _cacheRoots;
    for (final directory in roots) {
      bytes += await storageDirectoryBytes(
        directory,
        excludedPaths: {
          for (final other in roots)
            if (other.path != directory.path) other.path,
        },
      );
    }
    return bytes;
  }

  Future<int?> _cloudBytes() async {
    final workspace = widget.workspace;
    final vault = widget.vault;
    if (workspace == null || vault == null) return null;
    final storage = workspace.storage;
    if (storage == null) return null;
    final scope = await workspace.readGroup(vaultId: vault.id);
    if (scope == null) return null;
    return telegramStorageBytes(storage, scope, cancelled: () => !mounted);
  }

  Future<void> _clear() async {
    setState(() => _clearing = true);
    var complete = true;
    try {
      try {
        for (final directory in await _cacheRoots) {
          await TelegramRestoreExportStage.clearAbandoned(
            directory,
            limit: null,
          );
        }
      } on Object {
        complete = false;
      }
      try {
        if (!await clearGalleryCache(widget.vaults)) complete = false;
      } on Object {
        complete = false;
      }
      if (!complete && mounted) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          const SnackBar(
            content: Text('Ein Teil des Caches konnte nicht geleert werden.'),
          ),
        );
      }
    } finally {
      if (mounted) {
        setState(() {
          _cache = _cacheBytes();
          _galleryCache = galleryCacheBytes(widget.vaults);
          _clearing = false;
        });
      }
    }
  }

  Widget _amount(String label, Future<int?> result) => FutureBuilder<int?>(
    future: result,
    builder: (context, snapshot) {
      final bytes = snapshot.data;
      final value = switch (snapshot.connectionState) {
        ConnectionState.done when bytes != null =>
          '${MaterialLocalizations.of(context).formatDecimal(bytes)} Bytes',
        ConnectionState.done => 'Nicht verfügbar',
        _ => 'Wird ermittelt …',
      };
      return ListTile(dense: true, title: Text(label), subtitle: Text(value));
    },
  );

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('Speicher'),
    content: SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          _amount('Telegram-Dokumente im Tresor (Schätzung)', _cloud),
          _amount('Lokale App-Daten', _local),
          _amount('App- und Wiederherstellungscache', _cache),
          _amount('Galerievorschauen in lokalen App-Daten', _galleryCache),
        ],
      ),
    ),
    actions: [
      TextButton.icon(
        onPressed: _clearing ? null : _clear,
        icon: const Icon(Icons.cleaning_services_outlined),
        label: const Text('Cache leeren'),
      ),
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Schließen'),
      ),
    ],
  );
}
