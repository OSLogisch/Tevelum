import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:tvl_core/tvl_core.dart';

import '../../app/tevelum_design.dart';
import '../../adapters/platform/document_sources.dart';
import '../../services/local_vault.dart';
import '../../services/vault_operation_credential.dart';
import '../../services/provider_archive.dart';
import '../../services/provider_archive_jobs.dart';
import '../../services/transfer_activity.dart';
import 'gallery_thumbnail.dart';
import 'vault_operation_dialog.dart';

typedef _PendingExport = ({
  ProviderArchiveArtifacts artifacts,
  RecordCatalogArchive? record,
  Uint8List? thumbnail,
});

/// Mobile providers receive only a completed, verified local result after an
/// explicit export. A cancelled picker leaves that result available to retry.
class MobileFileActions extends StatefulWidget {
  const MobileFileActions({super.key, required this.vault, this.onEncrypted});

  final LocalVault vault;
  final RecordCatalogArchive? onEncrypted;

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
    if (!_busy && pending != null) unawaited(_deletePending(pending));
    super.dispose();
  }

  Future<void> _prepare(bool restore) => _run(() async {
    final onEncrypted = widget.onEncrypted;
    final leases = await _picker.pick(multiple: restore);
    VaultOperationCredential? credential;
    try {
      if (!mounted || leases.isEmpty) return;
      final manifests = leases.where(
        (file) => file.name.toLowerCase().endsWith('.tvlm'),
      );
      if (restore && manifests.length != 1) {
        setState(() => _notice = 'Wähle ein TVL-Manifest und seine Fragmente.');
        return;
      }
      credential = await showVaultOperationCredential(context, widget.vault);
      if (!mounted || credential == null) return;
      final jobs = ProviderArchiveJobs(widget.vault);
      final result = restore
          ? await jobs.restore(
              credential: credential,
              manifest: manifests.single,
              fragments: leases
                  .where((file) => file != manifests.single)
                  .toList(),
            )
          : await jobs.encrypt(
              credential: credential,
              source: leases.single,
              fragmentBytes: TvlArchive.defaultFragmentBytes,
            );
      final thumbnail = !restore && onEncrypted != null && mounted
          ? await buildGalleryThumbnail(result.manifest, (bytes) async {
              final source = leases.single;
              await source.rewind();
              var offset = 0;
              while (offset < bytes.length) {
                final chunk = await source.read(
                  min(TvlRecords.maxPlaintextBytes, bytes.length - offset),
                );
                if (chunk.isEmpty) break;
                bytes.setRange(offset, offset + chunk.length, chunk);
                offset += chunk.length;
                chunk.fillRange(0, chunk.length, 0);
              }
              return offset;
            })
          : null;
      if (!mounted) {
        thumbnail?.fillRange(0, thumbnail.length, 0);
        await _delete(result);
        return;
      }
      setState(() {
        _pending = (
          artifacts: result,
          record: restore ? null : onEncrypted,
          thumbnail: thumbnail,
        );
        _notice = restore
            ? 'Datei verifiziert. Wähle einen Zielordner für den Export.'
            : 'TVL-Dokumente vorbereitet. Wähle einen Zielordner für den Export.';
      });
    } finally {
      credential?.dispose();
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
        await pending.record?.call(
          pending.artifacts.manifest,
          pending.thumbnail,
        );
      } on Object {
        if (mounted) {
          setState(
            () => _notice =
                'Export abgeschlossen. Der lokale Katalog konnte nicht aktualisiert werden.',
          );
        }
      }
    } finally {
      if (exported || !mounted) await _deletePending(pending);
    }
  });

  Future<void> _discard(_PendingExport pending) => _run(() async {
    await _deletePending(pending);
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

  static Future<void> _deletePending(_PendingExport pending) async {
    final thumbnail = pending.thumbnail;
    thumbnail?.fillRange(0, thumbnail.length, 0);
    await _delete(pending.artifacts);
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
          TevelumPanel(
            child: ListTile(
              leading: const TevelumIconBadge(Icons.lock_outline),
              title: const Text('Lokale Datei verschlüsseln'),
              subtitle: const Text(
                'Benötigt zusätzlichen Speicher für den Export.',
              ),
              trailing: const Icon(Icons.chevron_right),
              onTap: _busy ? null : () => _prepare(false),
            ),
          ),
          const SizedBox(height: 8),
          TevelumPanel(
            child: ListTile(
              leading: const TevelumIconBadge(Icons.restore),
              title: const Text('TVL-Datei wiederherstellen'),
              trailing: const Icon(Icons.chevron_right),
              onTap: _busy ? null : () => _prepare(true),
            ),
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
