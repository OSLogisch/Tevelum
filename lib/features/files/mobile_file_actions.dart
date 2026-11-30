import 'dart:async';

import 'package:flutter/material.dart';
import 'package:tvl_core/tvl_core.dart';

import '../../adapters/platform/document_sources.dart';
import '../../services/local_vault.dart';
import '../../services/provider_archive.dart';
import '../../services/provider_archive_jobs.dart';
import '../../services/transfer_activity.dart';
import 'vault_password_dialog.dart';

typedef _PendingExport = ({
  ProviderArchiveArtifacts artifacts,
  Future<void> Function(TvlManifest)? record,
});

/// Mobile providers receive only a completed, verified local result after an
/// explicit export. A cancelled picker leaves that result available to retry.
class MobileFileActions extends StatefulWidget {
  const MobileFileActions({
    super.key,
    required this.vault,
    this.onEncrypted,
    this.onImported,
  });

  final LocalVault vault;
  final Future<void> Function(ProviderArchiveArtifacts)? onImported;
  final Future<void> Function(TvlManifest)? onEncrypted;

  @override
  State<MobileFileActions> createState() => _MobileFileActionsState();
}

class _MobileFileActionsState extends State<MobileFileActions> {
  static const _picker = NativeDocumentSources();
  _PendingExport? _pending;
  String? _notice;
  bool _busy = false;

  @override
  void dispose() {
    final pending = _pending;
    if (!_busy && pending != null) unawaited(_delete(pending.artifacts));
    super.dispose();
  }

  Future<void> _prepare(bool restore) => _run(() async {
    final onEncrypted = widget.onEncrypted;
    final onImported = widget.onImported;
    final leases = await _picker.pick(multiple: restore);
    try {
      if (!mounted || leases.isEmpty) return;
      final manifests = leases.where(
        (file) => file.name.toLowerCase().endsWith('.tvlm'),
      );
      if (restore && manifests.length != 1) {
        setState(() => _notice = 'Wähle ein TVL-Manifest und seine Fragmente.');
        return;
      }
      final password = await showLocalVaultPassword(context);
      if (!mounted || password == null) return;
      final jobs = ProviderArchiveJobs(widget.vault);
      final result = restore
          ? await jobs.restore(
              password: password,
              manifest: manifests.single,
              fragments: leases
                  .where((file) => file != manifests.single)
                  .toList(),
            )
          : await jobs.encrypt(
              password: password,
              source: leases.single,
              fragmentBytes: TvlArchive.defaultFragmentBytes,
            );
      if (!mounted) {
        await _delete(result);
        return;
      }
      if (!restore && onImported != null) {
        var imported = false;
        try {
          await onImported(result);
          imported = true;
          if (mounted) setState(() => _notice = 'Datei hinzugefügt.');
        } finally {
          TransferActivity.instance.finishExport(
            result.directory,
            exported: imported,
          );
          if (!imported) await _delete(result);
        }
        return;
      }
      setState(() {
        _pending = (artifacts: result, record: restore ? null : onEncrypted);
        _notice = restore
            ? 'Datei verifiziert. Wähle einen Zielordner für den Export.'
            : 'TVL-Dokumente vorbereitet. Wähle einen Zielordner für den Export.';
      });
    } finally {
      for (final lease in leases) {
        try {
          await lease.close();
        } on Object {
          // A detached native picker has already released its source handles.
        }
      }
    }
  });

  Future<void> _export(_PendingExport pending) => _run(() async {
    var exported = false;
    try {
      exported = await _picker.export(
        pending.artifacts.files.map((file) => file.path).toList(),
      );
      if (!exported) return;
      TransferActivity.instance.finishExport(
        pending.artifacts.directory,
        exported: true,
      );
      if (mounted) {
        setState(() {
          _pending = null;
          _notice = 'Export abgeschlossen.';
        });
      }
      try {
        await pending.record?.call(pending.artifacts.manifest);
      } on Object {
        if (mounted) {
          setState(
            () => _notice =
                'Export abgeschlossen. Der lokale Katalog konnte nicht aktualisiert werden.',
          );
        }
      }
    } finally {
      if (exported || !mounted) await _delete(pending.artifacts);
    }
  });

  Future<void> _discard(_PendingExport pending) => _run(() async {
    await _delete(pending.artifacts);
    if (mounted) setState(() => _pending = null);
  });

  Future<void> _run(Future<void> Function() operation) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _notice = null;
    });
    try {
      await operation();
    } on ProviderSpaceException {
      if (mounted)
        setState(
          () => _notice = 'Zu wenig Gerätespeicher für die Vorbereitung.',
        );
    } on TvlException catch (error) {
      if (!mounted) return;
      setState(
        () => _notice = switch (error.code) {
          TvlErrorCode.authenticationFailed =>
            'Passwort oder Integritätsprüfung fehlgeschlagen.',
          TvlErrorCode.missingPart => 'Mindestens ein TVL-Fragment fehlt.',
          TvlErrorCode.conflict =>
            'Die Quelle hat sich während der Verarbeitung geändert.',
          _ => 'Die TVL-Datei konnte nicht verarbeitet werden.',
        },
      );
    } on Object {
      if (mounted)
        setState(() => _notice = 'Die Dateioperation ist fehlgeschlagen.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  static Future<void> _delete(ProviderArchiveArtifacts result) async {
    TransferActivity.instance.finishExport(result.directory, exported: false);
    try {
      await result.directory.delete(recursive: true);
    } on Object {
      // The app-private cache remains eligible for OS cleanup.
    }
  }

  @override
  Widget build(BuildContext context) {
    final pending = _pending;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (pending == null) ...[
          ListTile(
            leading: const Icon(Icons.add_rounded),
            title: Text(
              widget.onImported == null
                  ? 'Lokale Datei verschlüsseln'
                  : 'Datei hinzufügen',
            ),
            onTap: _busy ? null : () => _prepare(false),
          ),
          ExpansionTile(
            leading: const Icon(Icons.more_horiz_rounded),
            title: const Text('Weitere Optionen'),
            children: [
              ListTile(
                leading: const Icon(Icons.restore),
                title: const Text('TVL-Datei wiederherstellen'),
                onTap: _busy ? null : () => _prepare(true),
              ),
            ],
          ),
        ] else ...[
          FilledButton(
            onPressed: _busy ? null : () => _export(pending),
            child: const Text('Exportieren'),
          ),
          TextButton(
            onPressed: _busy ? null : () => _discard(pending),
            child: const Text('Vorbereitung verwerfen'),
          ),
        ],
        if (_busy) const LinearProgressIndicator(),
        if (_notice case final notice?)
          Padding(
            padding: const EdgeInsets.all(16),
            child: Semantics(liveRegion: true, child: Text(notice)),
          ),
      ],
    );
  }
}
