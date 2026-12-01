import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import '../../adapters/sqlite/catalog_repository.dart';
import '../../app/tevelum_design.dart';
import '../../services/local_catalog.dart';
import '../../services/storage_transport.dart';
import '../../services/telegram_workspace.dart';
import '../../services/vault_library.dart';
import '../../services/vault_quick_access.dart';
import 'folder_destination_dialog.dart';
import 'gallery_grid.dart';
import 'gallery_thumbnail.dart';
import 'vault_operation_dialog.dart';

class VaultGalleryView extends StatefulWidget {
  const VaultGalleryView({
    super.key,
    required this.vaults,
    this.initialVault,
    this.telegram,
    this.active = true,
  });

  final List<VaultEntry> vaults;
  final VaultEntry? initialVault;
  final TelegramWorkspace? telegram;
  final bool active;

  @override
  State<VaultGalleryView> createState() => _VaultGalleryState();
}

class _VaultGalleryState extends State<VaultGalleryView> {
  late String? _vaultChoice = _initialChoice;
  LocalCatalog? _catalog;
  StorageScope? _scope;
  String? _folder;
  String _path = 'Hauptordner';
  final _files = <CatalogItem>[];
  CatalogCursor? _next;
  bool _busy = false;
  String? _error;
  Future<bool>? _quickAccess;
  StreamSubscription<int?>? _accounts;
  StreamSubscription<String?>? _bindings;
  int _scopeVersion = 0;
  bool _reloadPending = false;

  String? get _initialChoice {
    final entry = widget.initialVault ?? widget.vaults.firstOrNull;
    return entry == null ? null : _id(entry);
  }

  static String _id(VaultEntry entry) => entry.vault.id ?? '';

  VaultEntry? get _entry =>
      widget.vaults.where((entry) => _id(entry) == _vaultChoice).firstOrNull;

  @override
  void initState() {
    super.initState();
    _readQuickAccess();
    final telegram = widget.telegram;
    _accounts = telegram?.auth.states
        .map((state) => state.accountId)
        .distinct()
        .listen((account) {
          final scope = _scope;
          if (account != null && scope?.accountId != account) {
            _recheckScope();
          }
        });
    _bindings = telegram?.bindingChanges.listen((id) {
      if (_entry?.vault.id == id) _recheckScope();
    });
  }

  void _recheckScope() {
    if (!mounted || _catalog == null) return;
    _scopeVersion++;
    setState(() {
      _scope = null;
      _files.clear();
      _next = null;
    });
    if (_busy) {
      _reloadPending = true;
    } else {
      unawaited(_run(_load));
    }
  }

  void _readQuickAccess() {
    final vault = _entry?.vault;
    _quickAccess = Platform.isIOS && vault != null
        ? VaultQuickAccess(vault).enabled()
        : null;
  }

  @override
  void didUpdateWidget(covariant VaultGalleryView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_entry == null) _switchVault(_initialChoice);
    if (widget.active && !oldWidget.active) {
      _readQuickAccess();
      if (_catalog != null && !_busy) unawaited(_run(_load));
    }
  }

  @override
  void dispose() {
    unawaited(_accounts?.cancel());
    unawaited(_bindings?.cancel());
    unawaited(_close(_catalog));
    super.dispose();
  }

  static Future<void> _close(LocalCatalog? catalog) async {
    try {
      await catalog?.close();
    } on Object {
      // A disposed gallery no longer uses this catalog.
    }
  }

  void _switchVault(String? choice) {
    if (choice == _vaultChoice) return;
    unawaited(_close(_catalog));
    _vaultChoice = choice;
    _readQuickAccess();
    _catalog = null;
    _scope = null;
    _folder = null;
    _path = 'Hauptordner';
    _files.clear();
    _next = null;
    _error = null;
  }

  Future<void> _open({bool device = false}) async {
    final entry = _entry;
    if (entry == null || _busy) return;
    final vault = entry.vault;
    Future<void> open(Future<LocalCatalog> Function() unlock) => _run(() async {
      if (_vaultChoice != _id(entry)) return;
      final catalog = await unlock();
      if (!mounted || _vaultChoice != _id(entry)) {
        await _close(catalog);
        return;
      }
      setState(() => _catalog = catalog);
      await _load();
    });
    if (device) {
      await open(
        () => LocalCatalog.unlockWithDeviceProtection(
          vault,
          VaultQuickAccess(vault),
        ),
      );
    } else {
      await withVaultOperationCredential(
        context,
        vault,
        (credential) =>
            open(() => LocalCatalog.unlockWithCredential(vault, credential)),
      );
    }
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await action();
    } on Object {
      if (mounted)
        setState(() => _error = 'Galerie konnte nicht geladen werden.');
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        if (_reloadPending) {
          _reloadPending = false;
          unawaited(_run(_load));
        }
      }
    }
  }

  Future<void> _chooseFolder() async {
    final catalog = _catalog;
    if (catalog == null || _busy) return;
    final result = await showCatalogFolderDestination(
      context,
      catalog,
      gallerySource: true,
    );
    if (result == null || !mounted || catalog != _catalog) return;
    await _run(() async {
      final folders = await catalog.folderPath(result.parent);
      if (!mounted || catalog != _catalog) return;
      setState(() {
        _folder = result.parent;
        _path = folders.isEmpty
            ? 'Hauptordner'
            : folders.map((folder) => folder.name).join(' / ');
        _files.clear();
        _next = null;
      });
      await _load();
    });
  }

  Future<void> _load({bool append = false}) async {
    final catalog = _catalog;
    final entry = _entry;
    if (catalog == null || entry == null) return;
    final version = _scopeVersion;
    final scope = await widget.telegram?.readGroup(vaultId: entry.vault.id);
    final rows = await catalog.children(
      CatalogItemKind.file,
      parent: _folder,
      after: append ? _next : null,
      trashScope: scope,
    );
    if (!mounted || catalog != _catalog || version != _scopeVersion) return;
    setState(() {
      if (!append) _files.clear();
      _scope = scope;
      _files.addAll(rows.where((row) => isGalleryImage(row.name, row.mime)));
      _next = rows.length < 50
          ? null
          : (order: rows.last.order, id: rows.last.id);
    });
  }

  @override
  Widget build(BuildContext context) {
    if (widget.vaults.isEmpty) return const Text('Kein Tresor verfügbar.');
    final catalog = _catalog;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        DropdownButtonFormField<String>(
          key: ValueKey(_vaultChoice),
          initialValue: _vaultChoice,
          isExpanded: true,
          decoration: const InputDecoration(
            labelText: 'Tresor',
            prefixIcon: Icon(Icons.lock_outline),
          ),
          items: [
            for (final entry in widget.vaults)
              DropdownMenuItem(value: _id(entry), child: Text(entry.name)),
          ],
          onChanged: _busy ? null : (id) => setState(() => _switchVault(id)),
        ),
        if (_busy) const LinearProgressIndicator(),
        if (_error case final message?) Text(message),
        if (catalog == null) ...[
          TextButton.icon(
            onPressed: _busy ? null : _open,
            icon: const Icon(Icons.lock_open_outlined),
            label: const Text('Tresor für Galerie öffnen'),
          ),
          if (_quickAccess case final quickAccess?)
            FutureBuilder<bool>(
              future: quickAccess,
              builder: (_, snapshot) => snapshot.data != true
                  ? const SizedBox.shrink()
                  : TextButton.icon(
                      onPressed: _busy ? null : () => _open(device: true),
                      icon: const Icon(Icons.fingerprint),
                      label: const Text('Mit Face ID / Touch ID öffnen'),
                    ),
            ),
        ] else ...[
          ListTile(
            leading: const TevelumIconBadge(Icons.folder_outlined),
            title: const Text('Quellordner'),
            subtitle: Text(_path),
            trailing: const Icon(Icons.chevron_right),
            onTap: _busy ? null : _chooseFolder,
          ),
          if (!_busy && _files.isEmpty && _next == null && _error == null)
            const Text('Keine Bilder in diesem Ordner.'),
          GalleryGrid(
            catalog: catalog,
            files: _files,
            scope: _scope,
            onOpen: (file) => unawaited(
              showGalleryPreview(
                context,
                catalog,
                file,
                scope: _scope,
                workspace: widget.telegram,
              ),
            ),
          ),
          if (_next != null)
            TextButton(
              onPressed: _busy ? null : () => _run(() => _load(append: true)),
              child: const Text('Weitere Dateien laden'),
            ),
        ],
      ],
    );
  }
}
