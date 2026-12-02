import 'dart:async';
import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:tvl_core/tvl_core.dart';

import '../../adapters/platform/windows_archive_files.dart';
import '../../services/local_archive_jobs.dart';
import '../../services/local_vault.dart';
import 'mobile_file_actions.dart';
import 'vault_password_dialog.dart';

class LocalFileActions extends StatefulWidget {
  const LocalFileActions({
    super.key,
    required this.vault,
    this.onEncrypted,
    this.compact = false,
  });

  final LocalVault vault;
  final Future<void> Function(TvlManifest)? onEncrypted;
  final bool compact;

  @override
  State<LocalFileActions> createState() => _LocalFileActionsState();
}

class _LocalFileActionsState extends State<LocalFileActions> {
  static final _windowsDrops = _readWindowsDrops();
  final _jobs = const LocalArchiveJobs();
  StreamSubscription<List<String>>? _drops;
  var _working = false;
  String? _status;

  @override
  void initState() {
    super.initState();
    if (defaultTargetPlatform == TargetPlatform.windows &&
        LocalArchiveJobs.supportsNativePaths) {
      _drops = _windowsDrops.listen((paths) => unawaited(_confirmDrop(paths)));
    }
  }

  @override
  void dispose() {
    unawaited(_drops?.cancel());
    super.dispose();
  }

  static Stream<List<String>> _readWindowsDrops() {
    const channel = MethodChannel('app.tevelum/windows_file_drop');
    final events = StreamController<List<String>>.broadcast();
    channel.setMethodCallHandler((call) async {
      final paths = call.arguments;
      if (call.method == 'filesDropped' &&
          paths is List<Object?> &&
          paths.isNotEmpty &&
          paths.length <= 1024 &&
          paths.every((path) => path is String && path.length <= 32767)) {
        events.add(paths.cast<String>());
      }
    });
    return events.stream;
  }

  Future<void> _confirmDrop(List<String> paths) async {
    if (!mounted || _working || ModalRoute.of(context)?.isCurrent != true) {
      return;
    }
    const invalidPath =
        'Nur Dateien auf einem lokalen Windows-Laufwerk werden unterstützt.';
    final sources = <_LocalSource>[];
    try {
      for (final path in paths) {
        sources.add((name: WindowsArchiveFiles.basename(path), path: path));
      }
    } on TvlException {
      setState(() => _status = invalidPath);
      return;
    } on StateError {
      setState(() => _status = invalidPath);
      return;
    }
    final manifests = sources.where(
      (file) => file.name.toLowerCase().endsWith('.tvlm'),
    );
    final fragments = sources.where(
      (file) => file.name.toLowerCase().endsWith('.tvlf'),
    );
    final restore =
        manifests.length == 1 && sources.length == fragments.length + 1;
    if (!restore &&
        (sources.length != 1 || fragments.isNotEmpty || manifests.isNotEmpty)) {
      setState(
        () => _status =
            'Ziehe eine einzelne Datei oder ein TVL-Manifest mit seinen Fragmenten in das Fenster.',
      );
      return;
    }
    final name = restore ? manifests.single.name : sources.single.name;
    final action = restore
        ? 'TVL-Datei wiederherstellen'
        : 'Lokale Datei verschlüsseln';
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        scrollable: true,
        title: Text(action),
        content: Text(
          restore
              ? '$name\n${fragments.length} ${fragments.length == 1 ? 'Fragment' : 'Fragmente'}'
              : name,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog),
            child: const Text('Abbrechen'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialog, true),
            child: const Text('Weiter'),
          ),
        ],
      ),
    );
    if (mounted && confirmed == true) {
      await _run(restore: restore, droppedSources: sources);
    }
  }

  Future<void> _run({
    required bool restore,
    List<_LocalSource>? droppedSources,
  }) async {
    if (_working) return;
    final onEncrypted = widget.onEncrypted;
    setState(() {
      _status = null;
      _working = true;
    });
    try {
      final sources =
          droppedSources ??
          (restore
                  ? await openFiles(
                      acceptedTypeGroups: const [
                        XTypeGroup(
                          label: 'TVL-Dokumente',
                          extensions: ['tvlm', 'tvlf'],
                        ),
                      ],
                    )
                  : [if (await openFile() case final XFile source) source])
              .map((file) => (path: file.path, name: file.name))
              .toList();
      if (sources.isEmpty || !mounted) return;
      final manifests = sources.where(
        (file) => file.name.toLowerCase().endsWith('.tvlm'),
      );
      if (restore && manifests.length != 1) {
        setState(() => _status = 'Wähle ein TVL-Manifest und seine Fragmente.');
        return;
      }
      final destination = await getDirectoryPath(
        confirmButtonText: 'Ziel auswählen',
      );
      if (destination == null || !mounted) return;
      final password = await showLocalVaultPassword(context);
      if (password == null || !mounted) return;
      final wrapper = await widget.vault.readWrapper();
      if (restore) {
        final manifest = manifests.single;
        await _jobs.recover(
          password: password,
          wrapper: wrapper,
          manifest: manifest.path,
          fragments: sources
              .where((file) => file != manifest)
              .map((file) => file.path)
              .toList(),
          destination: destination,
        );
      } else {
        final manifest = await _jobs.encrypt(
          password: password,
          wrapper: wrapper,
          source: sources.single.path,
          destination: destination,
        );
        try {
          await onEncrypted?.call(manifest);
        } on Object {
          if (mounted) {
            setState(
              () => _status =
                  'TVL-Dokumente wurden gespeichert. Der Katalog konnte nicht aktualisiert werden.',
            );
          }
          return;
        }
      }
      if (mounted) {
        setState(
          () => _status = restore
              ? 'Datei verifiziert und wiederhergestellt.'
              : 'TVL-Dokumente wurden gespeichert.',
        );
      }
    } on TvlException catch (error) {
      if (mounted) {
        setState(
          () => _status = switch (error.code) {
            TvlErrorCode.authenticationFailed =>
              'Passwort oder Integritätsprüfung fehlgeschlagen.',
            TvlErrorCode.missingPart => 'Mindestens ein TVL-Fragment fehlt.',
            TvlErrorCode.conflict =>
              'Die Quelle wurde geändert oder das Ziel existiert.',
            TvlErrorCode.unsupported =>
              'Format oder Dateisystem wird nicht unterstützt.',
            _ => 'Die TVL-Datei konnte nicht verarbeitet werden.',
          },
        );
      }
    } on Object {
      if (mounted)
        setState(() => _status = 'Die Dateioperation ist fehlgeschlagen.');
    } finally {
      if (mounted) {
        setState(() => _working = false);
        if (widget.compact && _status != null) {
          ScaffoldMessenger.maybeOf(
            context,
          )?.showSnackBar(SnackBar(content: Text(_status!)));
        }
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    if (Platform.isAndroid || Platform.isIOS) {
      return MobileFileActions(
        vault: widget.vault,
        onEncrypted: widget.onEncrypted,
        compact: widget.compact,
      );
    }
    if (!LocalArchiveJobs.supportsNativePaths) return const SizedBox.shrink();
    if (widget.compact) {
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          IconButton.outlined(
            tooltip: 'Lokale Datei verschlüsseln',
            onPressed: _working ? null : () => _run(restore: false),
            icon: const Icon(Icons.lock_outline),
          ),
          IconButton.outlined(
            tooltip: 'TVL-Datei wiederherstellen',
            onPressed: _working ? null : () => _run(restore: true),
            icon: const Icon(Icons.lock_open_outlined),
          ),
        ],
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ListTile(
          leading: const Icon(Icons.lock_outline),
          title: const Text('Lokale Datei verschlüsseln'),
          onTap: _working ? null : () => _run(restore: false),
        ),
        ListTile(
          leading: const Icon(Icons.restore),
          title: const Text('TVL-Datei wiederherstellen'),
          onTap: _working ? null : () => _run(restore: true),
        ),
        if (_drops != null)
          const Padding(
            padding: EdgeInsets.symmetric(horizontal: 16),
            child: Text('Dateien aus dem Explorer in dieses Fenster ziehen'),
          ),
        if (_working) const LinearProgressIndicator(),
        if (_status case final status?)
          Padding(
            padding: const EdgeInsets.all(16),
            child: Semantics(liveRegion: true, child: Text(status)),
          ),
      ],
    );
  }
}

typedef _LocalSource = ({String path, String name});
