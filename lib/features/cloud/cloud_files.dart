import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:tvl_core/tvl_core.dart';

import '../../adapters/platform/document_sources.dart';
import '../../adapters/platform/windows_disk_space.dart';
import '../../services/cloud_offline_queue.dart';
import '../../services/cloud_tree.dart';
import '../../services/cloud_vault_session.dart';
import '../../services/cloud_vault_store.dart';
import '../../services/local_vault.dart';
import '../../services/storage_transport.dart';
import '../../services/telegram_upload_jobs.dart';
import '../../services/windows_verified_export.dart';
import '../files/local_file_actions.dart';
import 'cloud_style.dart';
import 'cloud_thumbnail_image.dart';

enum _Action { rename, copy, move, trash, restore, purge, encrypt }

class CloudFiles extends StatefulWidget {
  const CloudFiles({
    super.key,
    required this.session,
    required this.record,
    required this.local,
    required this.onBack,
    required this.onLock,
    required this.onEdit,
    required this.connected,
  });

  final CloudVaultSession session;
  final CloudVaultRecord record;
  final LocalVault local;
  final VoidCallback onBack;
  final VoidCallback onLock;
  final VoidCallback onEdit;
  final bool connected;

  @override
  State<CloudFiles> createState() => _CloudFilesState();
}

class _CloudFilesState extends State<CloudFiles> {
  final _search = TextEditingController();
  final _dialogs = <Route<dynamic>>{};
  final _selected = <String>{};
  final _entries = <CloudEntry>[];
  String? _folder;
  CloudEntryOrder _order = CloudEntryOrder.name;
  CloudEntryCursor? _next;
  bool _grid = false;
  bool _busy = false;
  bool _trash = false;
  bool _selecting = false;
  String? _notice;
  late final StreamSubscription<void> _updates;

  CloudTree get _tree => widget.session.tree;

  @override
  void initState() {
    super.initState();
    _loadPage();
    _updates = widget.session.updates.listen((_) {
      if (!mounted) return;
      if (_folder != null && !_tree.isVisible(_folder!)) {
        _navigate(null);
      } else {
        setState(() {
          _selected.removeWhere(
            (id) => _trash
                ? _tree.entries[id]?.trashed != true
                : !_tree.isVisible(id),
          );
          _loadPage();
        });
      }
    });
  }

  @override
  void dispose() {
    unawaited(_updates.cancel());
    final routes = _dialogs.toList(growable: false);
    if (routes.isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        for (final route in routes.reversed) {
          if (route.isActive) route.navigator?.removeRoute(route);
        }
      });
    }
    _search.dispose();
    super.dispose();
  }

  Future<T?> _dialog<T>({required WidgetBuilder builder}) async {
    final navigator = Navigator.of(context, rootNavigator: true);
    final route = DialogRoute<T>(
      context: context,
      builder: builder,
      themes: InheritedTheme.capture(from: context, to: navigator.context),
    );
    _dialogs.add(route);
    try {
      return await navigator.push(route);
    } finally {
      _dialogs.remove(route);
    }
  }

  void _navigate(String? folder) => setState(() {
    _folder = folder;
    _search.clear();
    _selected.clear();
    _selecting = false;
    _loadPage();
  });

  void _showTrash(bool enabled) {
    _trash = enabled;
    _navigate(null);
  }

  void _loadPage({bool more = false}) {
    final page = _tree.page(
      parentId: _folder,
      query: _search.text.trim(),
      order: _order,
      trashOnly: _trash,
      after: more ? _next : null,
    );
    if (!more) _entries.clear();
    _entries.addAll(page.items);
    _next = page.next;
  }

  void _toggleSelection(String id) => setState(() {
    _selecting = true;
    if (!_selected.add(id)) _selected.remove(id);
  });

  void _stopSelecting() => setState(() {
    _selecting = false;
    _selected.clear();
  });

  Future<bool> _run(
    Future<void> Function() operation, {
    String? offlineError,
  }) async {
    if (_busy) return false;
    final pending = widget.session.pendingCount;
    final conflicts = widget.session.conflictCount;
    setState(() {
      _busy = true;
      _notice = null;
    });
    final ancestors = _folder == null
        ? <CloudEntry>[]
        : _tree.breadcrumbs(_folder!);
    try {
      await operation();
      if (!mounted) return false;
      if (widget.session.conflictCount > conflicts) {
        _notice =
            'Ein Vorgang braucht eine Entscheidung in „Wartende Vorgänge“.';
      } else if (widget.session.pendingCount > pending) {
        _notice = 'Vorgang für die nächste Synchronisierung gespeichert.';
      }
      if (_folder != null && !_tree.isVisible(_folder!)) {
        _navigate(
          ancestors.reversed
              .where((entry) => _tree.isVisible(entry.id))
              .firstOrNull
              ?.id,
        );
      }
      return true;
    } on TvlException catch (error) {
      if (mounted)
        setState(
          () => _notice = error.code == TvlErrorCode.conflict
              ? 'Die Ordnerstruktur wurde geändert. Aktualisiere die Ansicht.'
              : 'Die Dateioperation ist fehlgeschlagen.',
        );
    } on StorageTransportException catch (error) {
      if (mounted) {
        setState(
          () => _notice =
              !widget.connected &&
                  error.problem == StorageTransportProblem.unavailable &&
                  offlineError != null
              ? offlineError
              : 'Die Dateioperation konnte nicht bestätigt werden.',
        );
      }
    } on Object {
      if (mounted)
        setState(
          () => _notice = 'Die Dateioperation konnte nicht bestätigt werden.',
        );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
    return false;
  }

  Future<void> _refresh() async {
    await _run(widget.session.refresh);
  }

  Future<void> _snapshot() async {
    if (await _run(widget.session.createSnapshot) && mounted) {
      setState(() => _notice = 'Wiederherstellungspunkt erstellt.');
    }
  }

  Future<void> _compact() async {
    if (!await _confirm(
          'Metadaten bereinigen',
          'Ältere Metadaten werden erst nach Prüfung der Wiederherstellungspunkte entfernt.',
          'Bereinigen',
        ) ||
        !mounted)
      return;
    await _run(() async {
      final removed = await widget.session.compactMetadata();
      if (mounted) {
        setState(
          () => _notice = removed == 0
              ? 'Keine Metadaten zur Bereinigung vorhanden.'
              : '$removed Metadaten-Nachrichten entfernt.',
        );
      }
    });
  }

  Future<void> _showQueue() => _dialog<void>(
    builder: (dialog) => StreamBuilder<void>(
      stream: widget.session.updates,
      builder: (context, _) {
        final conflicts = widget.session.queuedConflicts;
        final pending = widget.session.pendingCount;
        return AlertDialog(
          title: const Text('Wartende Vorgänge'),
          scrollable: true,
          content: SizedBox(
            width: 350,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  pending == 1
                      ? '1 Vorgang wartet auf Synchronisierung.'
                      : '$pending Vorgänge warten auf Synchronisierung.',
                ),
                if (conflicts.isNotEmpty)
                  Text(
                    '${widget.session.conflictCount} benötigen eine Entscheidung.',
                  ),
                for (final action in conflicts) ...[
                  const Divider(),
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(_queuedTitle(action)),
                    subtitle: Text(_queuedDescription(action)),
                  ),
                  OverflowBar(
                    children: [
                      TextButton(
                        onPressed: () => _resolveQueued(
                          action,
                          retry: false,
                          dialog: dialog,
                        ),
                        child: const Text('Verwerfen'),
                      ),
                      TextButton(
                        onPressed: () =>
                            _resolveQueued(action, retry: true, dialog: dialog),
                        child: const Text('Erneut anwenden'),
                      ),
                    ],
                  ),
                ],
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialog),
              child: const Text('Schließen'),
            ),
          ],
        );
      },
    ),
  );

  String _queuedTitle(CloudOfflineAction action) => switch (action.kind) {
    CloudOfflineKind.copy => 'Kopieren',
    CloudOfflineKind.move => 'Verschieben',
    CloudOfflineKind.trash => 'In den Papierkorb',
    CloudOfflineKind.restore => 'Wiederherstellen',
    CloudOfflineKind.rename => 'Umbenennen',
    CloudOfflineKind.createFolder => 'Ordner erstellen',
    CloudOfflineKind.upload => 'Hochladen',
    CloudOfflineKind.encryptDirect ||
    CloudOfflineKind.encryptDirectAndRemove => 'Telegram-Datei verschlüsseln',
  };

  String _queuedDescription(CloudOfflineAction action) {
    final names = [
      if (action.name case final name?) name,
      for (final id in action.entries.take(3))
        _tree.entries[id]?.name ?? 'Entfernter Eintrag',
    ];
    final destination = _tree.entries[action.destinationId]?.name;
    final changed = action.revisions.entries
        .where((entry) => _tree.revisionOf(entry.key) != entry.value)
        .length;
    return [
      if (names.isNotEmpty) names.join(', '),
      if (action.entries.length > 3) 'und ${action.entries.length - 3} weitere',
      if (destination != null) '→ $destination',
      if (changed != 0) '· $changed seit dem Speichern geändert',
    ].join(' ');
  }

  Future<void> _resolveQueued(
    CloudOfflineAction action, {
    required bool retry,
    required BuildContext dialog,
  }) async {
    final title = retry ? 'Vorgang erneut anwenden' : 'Vorgang verwerfen';
    if (!await _confirm(
          title,
          retry
              ? 'Der Vorgang wird auf den aktuellen Tresorstand angewendet.'
              : 'Der vorgemerkte Vorgang wird aus der Warteschlange entfernt.',
          retry ? 'Erneut anwenden' : 'Verwerfen',
        ) ||
        !mounted ||
        !dialog.mounted)
      return;
    Navigator.pop(dialog);
    await _run(
      () => retry
          ? widget.session.retryQueued(action.id)
          : widget.session.discardQueued(action.id),
    );
  }

  Future<void> _showTransfers() async {
    var transfers = <CloudPendingUpload>[];
    if (!await _run(() async {
          transfers = await widget.session.pendingTransfers();
        }) ||
        !mounted)
      return;
    final transfer = await _dialog<CloudPendingUpload>(
      builder: (dialog) => SimpleDialog(
        title: const Text('Unterbrochene Uploads'),
        children: [
          if (transfers.isEmpty)
            const Padding(
              padding: EdgeInsets.all(18),
              child: Text('Keine Uploads zur Fortsetzung vorhanden.'),
            ),
          for (final transfer in transfers)
            ListTile(
              title: Text(transfer.name),
              subtitle: Text(
                transfer.manifestMessageId == null
                    ? '${transfer.confirmedParts} von ${transfer.fragmentCount} Teilen bestätigt'
                    : 'Bestätigt · Zum Tresor hinzufügen',
              ),
              trailing: const Icon(Icons.play_arrow_outlined),
              onTap: () => Navigator.pop(dialog, transfer),
            ),
        ],
      ),
    );
    if (!mounted || transfer == null) return;
    if (transfer.manifestMessageId != null) {
      await _run(() => widget.session.resumeTransfer(transfer));
    } else if (await _confirm(
          'Upload fortsetzen',
          'Wähle die ursprüngliche Datei „${transfer.name}“ aus.',
          'Datei auswählen',
        ) &&
        mounted) {
      await _run(
        () => _withFile(
          (path, document) => widget.session.resumeTransfer(
            transfer,
            path: path,
            document: document,
          ),
        ),
      );
    }
  }

  Future<String?> _askName(String title, {String? initial}) async {
    var name = initial ?? '';
    return _dialog<String>(
      builder: (dialog) => AlertDialog(
        title: Text(title),
        content: TextFormField(
          initialValue: initial,
          onChanged: (value) => name = value,
          autofocus: true,
          decoration: const InputDecoration(labelText: 'Name'),
          onFieldSubmitted: (_) => Navigator.pop(dialog, name.trim()),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog),
            child: const Text('Abbrechen'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialog, name.trim()),
            child: const Text('Speichern'),
          ),
        ],
      ),
    );
  }

  Future<void> _createFolder() async {
    final name = await _askName('Neuer Ordner');
    if (!mounted || name == null) return;
    await _run(() => widget.session.createFolder(name, parentId: _folder));
  }

  Future<void> _upload() async {
    await _run(() async {
      final folder = _folder ?? await _chooseDestination();
      if (!mounted || folder == null || folder.isEmpty) return;
      await _withFile((path, document) async {
        const picker = NativeDocumentSources();
        final mobile = Platform.isIOS || Platform.isAndroid;
        final free = mobile
            ? await picker.availableCacheBytes()
            : Platform.isWindows
            ? windowsAvailableBytes(await widget.local.directory())
            : TvlArchive.defaultFragmentBytes + 64 * 1024 * 1024;
        final capacity = min(
          TvlArchive.defaultFragmentBytes,
          free - 64 * 1024 * 1024,
        );
        if (capacity < 1024) {
          if (mounted)
            setState(
              () => _notice = 'Zu wenig Speicher für die Upload-Vorbereitung.',
            );
          return;
        }
        await widget.session.upload(
          parentId: folder,
          fragmentBytes: capacity,
          path: path,
          document: document,
        );
      });
    });
  }

  Future<void> _withFile(
    Future<void> Function(String?, DocumentSource?) use,
  ) async {
    if (Platform.isIOS || Platform.isAndroid) {
      final sources = await const NativeDocumentSources().pick(multiple: false);
      try {
        if (sources.singleOrNull case final source?) await use(null, source);
      } finally {
        for (final source in sources) {
          await source.close();
        }
      }
    } else {
      final selected = await openFile();
      if (selected != null) await use(selected.path, null);
    }
  }

  Future<void> _act(_Action action, List<CloudEntry> entries) async {
    if (entries.isEmpty) return;
    final ids = entries.map((entry) => entry.id).toList(growable: false);
    final first = entries.first;
    var success = false;
    switch (action) {
      case _Action.rename:
        final name = await _askName('Umbenennen', initial: first.name);
        if (mounted && name != null) {
          success = await _run(() => widget.session.rename(first.id, name));
        }
      case _Action.copy:
      case _Action.move:
        final target = await _chooseDestination(entries: entries);
        if (!mounted || target == null) return;
        final parent = target.isEmpty ? null : target;
        success = await _run(() async {
          if (action == _Action.copy) {
            await widget.session.copyMany(ids, parentId: parent);
          } else {
            await widget.session.moveMany(ids, parentId: parent);
          }
        });
      case _Action.trash:
        success = await _run(() => widget.session.trashMany(ids));
      case _Action.restore:
        success = await _run(() => widget.session.restoreTrash(ids));
      case _Action.purge:
        final subject = entries.length == 1
            ? '„${first.name}“'
            : '${entries.length} Einträge';
        if (!await _confirm(
              'Endgültig löschen',
              '$subject endgültig aus dem Tresor entfernen?',
              'Endgültig löschen',
            ) ||
            !mounted)
          return;
        success = await _run(() => widget.session.purgeTrash(ids));
      case _Action.encrypt:
        final remove = await _confirmEncryption(first);
        if (!mounted || remove == null) return;
        success = await _run(
          () => widget.session.encryptDirect(first.id, deleteOriginal: remove),
        );
    }
    if (success && mounted && _selecting) _stopSelecting();
  }

  Future<void> _emptyTrash() async {
    if (!await _confirm(
          'Papierkorb leeren',
          'Alle Einträge im Papierkorb endgültig aus dem Tresor entfernen?',
          'Papierkorb leeren',
        ) ||
        !mounted)
      return;
    if (await _run(widget.session.emptyTrash) && mounted) _stopSelecting();
  }

  Future<bool> _confirm(String title, String message, String action) async =>
      await _dialog<bool>(
        builder: (dialog) => AlertDialog(
          title: Text(title),
          content: Text(message),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialog),
              child: const Text('Abbrechen'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialog, true),
              child: Text(action),
            ),
          ],
        ),
      ) ==
      true;

  Future<bool?> _confirmEncryption(CloudEntry entry) {
    var remove = false;
    return _dialog<bool>(
      builder: (dialog) => StatefulBuilder(
        builder: (context, update) => AlertDialog(
          title: const Text('Telegram-Datei verschlüsseln'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '„${entry.name}“ verschlüsselt in diesen Tresor übernehmen?',
              ),
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text(
                  'Original nach erfolgreicher Prüfung löschen',
                ),
                value: remove,
                onChanged: (value) => update(() => remove = value == true),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialog),
              child: const Text('Abbrechen'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialog, remove),
              child: const Text('Verschlüsseln'),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _export(CloudEntry entry) async {
    await _run(() async {
      final connected = widget.connected;
      if (!await _confirm(
            connected ? 'Original exportieren' : 'Offline exportieren',
            connected
                ? '„${entry.name}“ herunterladen und exportieren?'
                : '„${entry.name}“ aus dem Offline-Speicher exportieren?',
            'Exportieren',
          ) ||
          !mounted)
        return;
      if (entry.directKind != null) {
        final file = await widget.session.exportDirect(entry);
        try {
          if (mounted) await _exportFile(file, entry.name);
        } finally {
          await widget.session.releaseDirect(entry);
        }
        return;
      }
      final result = await widget.session.restore(entry.file!);
      try {
        if (mounted) {
          if (Platform.isIOS || Platform.isAndroid) {
            await const NativeDocumentSources().export(
              result.files.map((file) => file.path).toList(),
            );
          } else if (result.files.isNotEmpty) {
            await _exportFile(result.files.single, entry.name);
          }
        }
      } finally {
        await result.directory.delete(recursive: true);
      }
    }, offlineError: 'Die Datei ist noch nicht vollständig offline verfügbar.');
  }

  Future<void> _exportFile(File file, String name) async {
    if (Platform.isIOS || Platform.isAndroid) {
      await const NativeDocumentSources().export([file.path]);
    } else if (Platform.isWindows) {
      final destination = await getDirectoryPath(
        confirmButtonText: 'Exportieren',
      );
      if (destination != null) {
        await exportVerifiedWindowsFile(
          source: file,
          destination: destination,
          name: name,
        );
      }
    }
  }

  Future<String?> _chooseDestination({List<CloudEntry> entries = const []}) {
    final selected = entries.map((entry) => entry.id).toSet();
    final allowVaultRoot =
        entries.isNotEmpty &&
        entries.every(
          (entry) =>
              entry.isFolder ||
              _tree
                  .breadcrumbs(entry.id)
                  .any(
                    (ancestor) =>
                        ancestor.id != entry.id &&
                        selected.contains(ancestor.id),
                  ),
        );
    return _dialog<String>(
      builder: (_) => _DestinationDialog(
        tree: _tree,
        vaultName: widget.record.name,
        excluded: selected,
        allowVaultRoot: allowVaultRoot,
      ),
    );
  }

  List<CloudEntry> _selection() => [
    for (final id in _selected)
      if (_tree.entries[id] case final entry?) entry,
  ];

  @override
  Widget build(BuildContext context) {
    final color = Color(widget.record.color);
    final path = _folder == null
        ? const <CloudEntry>[]
        : _tree.breadcrumbs(_folder!);
    return Column(
      children: [
        Expanded(
          child: RefreshIndicator(
            onRefresh: _refresh,
            child: CustomScrollView(
              physics: const AlwaysScrollableScrollPhysics(),
              slivers: [
                SliverPadding(
                  padding: const EdgeInsets.fromLTRB(18, 9, 18, 12),
                  sliver: SliverToBoxAdapter(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            TextButton.icon(
                              onPressed: () {
                                if (_trash) {
                                  _showTrash(false);
                                } else if (path.isEmpty) {
                                  widget.onBack();
                                } else {
                                  _navigate(path.last.parentId);
                                }
                              },
                              icon: const Icon(
                                Icons.chevron_left_rounded,
                                size: 27,
                              ),
                              label: Text(
                                _trash
                                    ? widget.record.name
                                    : path.isEmpty
                                    ? 'Tresore'
                                    : path.length == 1
                                    ? widget.record.name
                                    : path[path.length - 2].name,
                              ),
                              style: TextButton.styleFrom(
                                foregroundColor: color,
                                padding: EdgeInsets.zero,
                              ),
                            ),
                            const Spacer(),
                            Icon(
                              widget.connected
                                  ? Icons.cloud_done_outlined
                                  : Icons.cloud_off_outlined,
                              color: color,
                            ),
                            IconButton(
                              tooltip: 'Synchronisieren',
                              icon: const Icon(Icons.sync_rounded),
                              onPressed: _busy ? null : _refresh,
                            ),
                            PopupMenuButton<String>(
                              tooltip: 'Tresoroptionen',
                              icon: const Icon(Icons.more_horiz),
                              onSelected: (value) => switch (value) {
                                'folder' => _createFolder(),
                                'edit' => widget.onEdit(),
                                'trash' => _showTrash(!_trash),
                                'select' => setState(() => _selecting = true),
                                'queue' => _showQueue(),
                                'transfers' => _showTransfers(),
                                'snapshot' => _snapshot(),
                                'compact' => _compact(),
                                _ => widget.onLock(),
                              },
                              itemBuilder: (_) => [
                                if (!_trash)
                                  const PopupMenuItem(
                                    value: 'folder',
                                    child: Text('Neuer Ordner'),
                                  ),
                                if (!_trash)
                                  const PopupMenuItem(
                                    value: 'edit',
                                    child: Text('Tresor bearbeiten'),
                                  ),
                                PopupMenuItem(
                                  value: 'trash',
                                  child: Text(
                                    _trash
                                        ? 'Dateien und Ordner'
                                        : 'Papierkorb',
                                  ),
                                ),
                                const PopupMenuItem(
                                  value: 'select',
                                  child: Text('Einträge auswählen'),
                                ),
                                PopupMenuItem(
                                  value: 'queue',
                                  child: Text(
                                    widget.session.conflictCount == 0
                                        ? 'Wartende Vorgänge'
                                        : 'Wartende Vorgänge (${widget.session.conflictCount})',
                                  ),
                                ),
                                PopupMenuItem(
                                  value: 'transfers',
                                  enabled: widget.connected && !_busy,
                                  child: const Text('Unterbrochene Uploads'),
                                ),
                                PopupMenuItem(
                                  value: 'snapshot',
                                  enabled: widget.connected && !_busy,
                                  child: const Text(
                                    'Wiederherstellungspunkt erstellen',
                                  ),
                                ),
                                PopupMenuItem(
                                  value: 'compact',
                                  enabled: widget.connected && !_busy,
                                  child: const Text('Metadaten bereinigen'),
                                ),
                                const PopupMenuItem(
                                  value: 'lock',
                                  child: Text('Tresor sperren'),
                                ),
                              ],
                            ),
                          ],
                        ),
                        const SizedBox(height: 14),
                        Row(
                          children: [
                            CloudGlyph(
                              cloudIcon(widget.record.icon),
                              color,
                              size: 64,
                            ),
                            const SizedBox(width: 14),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    _trash
                                        ? 'Papierkorb'
                                        : path.lastOrNull?.name ??
                                              widget.record.name,
                                    style: const TextStyle(
                                      fontSize: 31,
                                      fontWeight: FontWeight.w800,
                                    ),
                                  ),
                                  Row(
                                    children: [
                                      const Icon(
                                        Icons.cloud_outlined,
                                        size: 17,
                                        color: cloudMuted,
                                      ),
                                      const SizedBox(width: 6),
                                      Expanded(
                                        child: Text(
                                          widget.connected
                                              ? 'Cloud verbunden · Verschlüsselt'
                                              : 'Offline · Verschlüsselt',
                                          style: const TextStyle(
                                            color: cloudMuted,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                        if (path.isNotEmpty)
                          SingleChildScrollView(
                            scrollDirection: Axis.horizontal,
                            child: Row(
                              children: [
                                TextButton(
                                  onPressed: () => _navigate(null),
                                  child: Text(widget.record.name),
                                ),
                                for (final entry in path) ...[
                                  const Icon(Icons.chevron_right, size: 16),
                                  TextButton(
                                    onPressed: () => _navigate(entry.id),
                                    child: Text(entry.name),
                                  ),
                                ],
                              ],
                            ),
                          )
                        else
                          const SizedBox(height: 20),
                        TextField(
                          controller: _search,
                          onChanged: (_) => setState(_loadPage),
                          decoration: const InputDecoration(
                            prefixIcon: Icon(Icons.search),
                            hintText: 'Dateien und Ordner suchen',
                          ),
                        ),
                        const SizedBox(height: 12),
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                _search.text.trim().isNotEmpty
                                    ? 'Suchergebnisse'
                                    : _trash
                                    ? 'Gelöschte Einträge'
                                    : path.isEmpty
                                    ? 'Ordner'
                                    : 'Dateien und Ordner',
                                style: const TextStyle(
                                  fontSize: 17,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ),
                            PopupMenuButton<CloudEntryOrder>(
                              tooltip: 'Sortierung',
                              initialValue: _order,
                              icon: const Icon(Icons.filter_alt_outlined),
                              onSelected: (order) => setState(() {
                                _order = order;
                                _loadPage();
                              }),
                              itemBuilder: (_) => const [
                                PopupMenuItem(
                                  value: CloudEntryOrder.name,
                                  child: Text('Name'),
                                ),
                                PopupMenuItem(
                                  value: CloudEntryOrder.newest,
                                  child: Text('Neueste zuerst'),
                                ),
                                PopupMenuItem(
                                  value: CloudEntryOrder.size,
                                  child: Text('Größe'),
                                ),
                              ],
                            ),
                            IconButton(
                              tooltip: 'Liste',
                              isSelected: !_grid,
                              selectedIcon: Icon(
                                Icons.view_headline_rounded,
                                color: color,
                              ),
                              icon: const Icon(Icons.view_headline_rounded),
                              onPressed: () => setState(() => _grid = false),
                            ),
                            IconButton(
                              tooltip: 'Raster',
                              isSelected: _grid,
                              selectedIcon: Icon(
                                Icons.grid_view_rounded,
                                color: color,
                              ),
                              icon: const Icon(Icons.grid_view_rounded),
                              onPressed: () => setState(() => _grid = true),
                            ),
                          ],
                        ),
                        if (_selecting) _selectionActions(),
                        if (_busy) const LinearProgressIndicator(),
                        if (_notice case final notice?)
                          Semantics(liveRegion: true, child: Text(notice)),
                      ],
                    ),
                  ),
                ),
                SliverPadding(
                  padding: const EdgeInsets.symmetric(horizontal: 18),
                  sliver: _grid
                      ? SliverGrid.builder(
                          gridDelegate:
                              const SliverGridDelegateWithMaxCrossAxisExtent(
                                maxCrossAxisExtent: 185,
                                mainAxisExtent: 116,
                                mainAxisSpacing: 8,
                                crossAxisSpacing: 8,
                              ),
                          itemCount: _entries.length,
                          itemBuilder: (_, index) =>
                              _fileTile(_entries[index], color, grid: true),
                        )
                      : SliverList.builder(
                          itemCount: _entries.length,
                          itemBuilder: (_, index) =>
                              _fileTile(_entries[index], color),
                        ),
                ),
                if (_entries.isEmpty)
                  const SliverToBoxAdapter(
                    child: Padding(
                      padding: EdgeInsets.all(22),
                      child: Text(
                        'Keine Einträge',
                        style: TextStyle(color: cloudMuted),
                      ),
                    ),
                  ),
                if (_next != null)
                  SliverToBoxAdapter(
                    child: TextButton(
                      onPressed: () => setState(() => _loadPage(more: true)),
                      child: const Text('Weitere anzeigen'),
                    ),
                  ),
              ],
            ),
          ),
        ),
        if (_trash)
          Padding(
            padding: const EdgeInsets.fromLTRB(18, 8, 18, 10),
            child: OutlinedButton.icon(
              onPressed:
                  _busy ||
                      !widget.connected ||
                      (_entries.isEmpty && _search.text.trim().isEmpty)
                  ? null
                  : _emptyTrash,
              icon: const Icon(Icons.delete_sweep_outlined),
              label: const Text('Papierkorb leeren'),
            ),
          )
        else
          Padding(
            padding: const EdgeInsets.fromLTRB(18, 8, 18, 10),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    LocalFileActions(vault: widget.local, compact: true),
                    const SizedBox(width: 14),
                    Expanded(
                      child: FilledButton.icon(
                        style: FilledButton.styleFrom(
                          backgroundColor: color,
                          foregroundColor: cloudInk(color),
                        ),
                        onPressed: _busy ? null : _upload,
                        icon: const Icon(Icons.add),
                        label: Text(
                          widget.connected ? 'Hochladen' : 'Upload vorbereiten',
                          style: const TextStyle(fontWeight: FontWeight.w700),
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
      ],
    );
  }

  Widget _selectionActions() {
    final inactive = _busy || _selected.isEmpty;
    return Row(
      children: [
        IconButton(
          tooltip: 'Auswahl aufheben',
          onPressed: _stopSelecting,
          icon: const Icon(Icons.close),
        ),
        Expanded(child: Text('${_selected.length} ausgewählt')),
        if (_trash) ...[
          IconButton(
            tooltip: 'Wiederherstellen',
            onPressed: inactive
                ? null
                : () => _act(_Action.restore, _selection()),
            icon: const Icon(Icons.restore_outlined),
          ),
          IconButton(
            tooltip: 'Endgültig löschen',
            onPressed: inactive || !widget.connected
                ? null
                : () => _act(_Action.purge, _selection()),
            icon: const Icon(Icons.delete_forever_outlined),
          ),
        ] else ...[
          IconButton(
            tooltip: 'Kopieren',
            onPressed: inactive ? null : () => _act(_Action.copy, _selection()),
            icon: const Icon(Icons.copy_outlined),
          ),
          IconButton(
            tooltip: 'Verschieben',
            onPressed: inactive ? null : () => _act(_Action.move, _selection()),
            icon: const Icon(Icons.drive_file_move_outlined),
          ),
          IconButton(
            tooltip: 'In den Papierkorb',
            onPressed: inactive
                ? null
                : () => _act(_Action.trash, _selection()),
            icon: const Icon(Icons.delete_outline),
          ),
        ],
      ],
    );
  }

  Widget _fileTile(CloudEntry entry, Color color, {bool grid = false}) {
    final file = entry.file;
    final icon = file == null
        ? Icons.folder_outlined
        : cloudFileIcon(file.mimeType);
    final totals = file == null ? _tree.folderTotals(entry.id) : null;
    final details = totals == null
        ? '${cloudSize(file!.size)} · ${cloudFileType(entry.name, file.mimeType)}'
        : '${totals.files} Dateien · ${cloudSize(totals.bytes)}';
    final direct = switch (entry.directKind) {
      CloudDirectKind.plain => 'Telegram · Unverschlüsselt',
      CloudDirectKind.foreignEncrypted => 'Telegram · Fremdverschlüsselt',
      CloudDirectKind.unreadable => 'Telegram · Nicht entschlüsselbar',
      null => null,
    };
    final subtitle = direct == null ? details : '$direct · $details';
    final menu = _selecting
        ? Checkbox(
            semanticLabel: '${entry.name} auswählen',
            value: _selected.contains(entry.id),
            onChanged: _busy ? null : (_) => _toggleSelection(entry.id),
          )
        : PopupMenuButton<_Action>(
            tooltip: 'Optionen für ${entry.name}',
            icon: const Icon(Icons.more_horiz),
            enabled: !_busy,
            onSelected: (action) => _act(action, [entry]),
            itemBuilder: (_) => _trash
                ? [
                    const PopupMenuItem(
                      value: _Action.restore,
                      child: Text('Wiederherstellen'),
                    ),
                    PopupMenuItem(
                      value: _Action.purge,
                      enabled: widget.connected,
                      child: const Text('Endgültig löschen'),
                    ),
                  ]
                : [
                    const PopupMenuItem(
                      value: _Action.rename,
                      child: Text('Umbenennen'),
                    ),
                    const PopupMenuItem(
                      value: _Action.copy,
                      child: Text('Kopieren'),
                    ),
                    const PopupMenuItem(
                      value: _Action.move,
                      child: Text('Verschieben'),
                    ),
                    if (entry.directKind == CloudDirectKind.plain)
                      PopupMenuItem(
                        value: _Action.encrypt,
                        enabled: widget.connected,
                        child: const Text('Verschlüsselt übernehmen'),
                      ),
                    const PopupMenuItem(
                      value: _Action.trash,
                      child: Text('In den Papierkorb'),
                    ),
                  ],
          );
    final title = Text(
      entry.name,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: const TextStyle(fontWeight: FontWeight.w700),
    );
    final VoidCallback? open = _busy
        ? null
        : _selecting
        ? () => _toggleSelection(entry.id)
        : _trash
        ? null
        : file == null
        ? () => _navigate(entry.id)
        : entry.directKind != null &&
              (!widget.connected || entry.directKind != CloudDirectKind.plain)
        ? null
        : () => _export(entry);
    final select = _busy ? null : () => _toggleSelection(entry.id);
    final thumbnail =
        file != null &&
            (file.thumbnailMessageId != null ||
                entry.directKind == CloudDirectKind.plain &&
                    file.mimeType.startsWith('image/'))
        ? ClipRRect(
            borderRadius: BorderRadius.circular(9),
            child: SizedBox.square(
              dimension: 47,
              child: CloudThumbnailImage(
                session: widget.session,
                file: file,
                directEntry: direct == null ? null : entry,
              ),
            ),
          )
        : null;
    if (grid) {
      return Material(
        color: cloudPanel,
        borderRadius: BorderRadius.circular(16),
        child: InkWell(
          borderRadius: BorderRadius.circular(16),
          onTap: open,
          onLongPress: select,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(10, 4, 4, 9),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    thumbnail ?? Icon(icon, size: 26, color: color),
                    const Spacer(),
                    menu,
                  ],
                ),
                title,
                Text(
                  subtitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: cloudMuted, fontSize: 12),
                ),
              ],
            ),
          ),
        ),
      );
    }
    return Column(
      children: [
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: thumbnail ?? CloudGlyph(icon, color, size: 47),
          title: title,
          subtitle: Text(subtitle, style: const TextStyle(color: cloudMuted)),
          trailing: menu,
          onTap: open,
          onLongPress: select,
        ),
        const Divider(height: 1, color: cloudLine),
      ],
    );
  }
}

class _DestinationDialog extends StatefulWidget {
  const _DestinationDialog({
    required this.tree,
    required this.vaultName,
    required this.excluded,
    required this.allowVaultRoot,
  });

  final CloudTree tree;
  final String vaultName;
  final Set<String> excluded;
  final bool allowVaultRoot;

  @override
  State<_DestinationDialog> createState() => _DestinationDialogState();
}

class _DestinationDialogState extends State<_DestinationDialog> {
  final _folders = <CloudEntry>[];
  CloudEntry? _parent;
  CloudEntryCursor? _next;

  @override
  void initState() {
    super.initState();
    _load();
  }

  void _load({bool more = false}) {
    final page = widget.tree.page(
      parentId: _parent?.id,
      foldersOnly: true,
      after: more ? _next : null,
      limit: 30,
    );
    if (!more) _folders.clear();
    _folders.addAll(
      page.items.where((folder) => !widget.excluded.contains(folder.id)),
    );
    _next = page.next;
  }

  void _navigate(CloudEntry? folder) => setState(() {
    _parent = folder;
    _load();
  });

  @override
  Widget build(BuildContext context) {
    final parent = _parent;
    return SimpleDialog(
      title: const Text('Zielordner wählen'),
      children: [
        if (parent != null)
          ListTile(
            title: Text(
              widget.tree
                  .breadcrumbs(parent.id)
                  .map((folder) => folder.name)
                  .join(' › '),
            ),
            leading: const Icon(Icons.chevron_left),
            onTap: () => _navigate(widget.tree.entries[parent.parentId]),
          ),
        if (parent == null && widget.allowVaultRoot)
          SimpleDialogOption(
            onPressed: () => Navigator.pop(context, ''),
            child: Text(widget.vaultName),
          ),
        for (final folder in _folders)
          ListTile(
            title: Text(folder.name),
            onTap: () => Navigator.pop(context, folder.id),
            trailing: IconButton(
              tooltip: 'Unterordner von ${folder.name} anzeigen',
              icon: const Icon(Icons.chevron_right),
              onPressed: () => _navigate(folder),
            ),
          ),
        if (_folders.isEmpty && _next == null)
          const Padding(
            padding: EdgeInsets.all(18),
            child: Text('Keine Zielordner vorhanden.'),
          ),
        if (_next != null)
          TextButton(
            onPressed: () => setState(() => _load(more: true)),
            child: const Text('Weitere anzeigen'),
          ),
      ],
    );
  }
}
