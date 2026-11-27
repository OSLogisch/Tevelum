import 'package:flutter/material.dart';

import '../../services/transfer_activity.dart';

class TransferList extends StatelessWidget {
  const TransferList({super.key});

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
    valueListenable: TransferActivity.instance.entries,
    builder: (context, entries, _) {
      if (entries.isEmpty) return const Text('Keine Übertragungen');
      return Column(
        children: [
          for (final entry in entries)
            ListTile(
              leading: Icon(_icon(entry.phase)),
              title: Text(_title(entry.kind)),
              subtitle: Text(_description(entry)),
              trailing: entry.phase == TransferPhase.transferring
                  ? SizedBox(
                      width: 36,
                      height: 36,
                      child: CircularProgressIndicator(
                        value: entry.totalBytes == null || entry.totalBytes == 0
                            ? null
                            : (entry.bytes / entry.totalBytes!).clamp(0.0, 1.0),
                      ),
                    )
                  : null,
            ),
        ],
      );
    },
  );

  static String _title(TransferKind kind) => switch (kind) {
    TransferKind.telegramUpload => 'Telegram-Upload',
    TransferKind.telegramRestore => 'Telegram-Wiederherstellung',
    TransferKind.localEncryption => 'Lokale Verschlüsselung',
    TransferKind.localRestore => 'Lokale Wiederherstellung',
  };

  static String _description(TransferEntry entry) {
    final phase = switch (entry.phase) {
      TransferPhase.preparing => 'Wird vorbereitet',
      TransferPhase.transferring => 'Läuft',
      TransferPhase.verified => 'Verifiziert und zum Export bereit',
      TransferPhase.done => 'Abgeschlossen',
      TransferPhase.paused => 'Pausiert',
      TransferPhase.waiting => 'Wartet auf Fortsetzung',
      TransferPhase.failed => 'Fehlgeschlagen',
      TransferPhase.cancelled => 'Abgebrochen',
    };
    final total = entry.totalBytes;
    return total == null
        ? phase
        : '$phase · ${entry.bytes} von $total Bytes bestätigt';
  }

  static IconData _icon(TransferPhase phase) => switch (phase) {
    TransferPhase.preparing => Icons.more_horiz,
    TransferPhase.transferring => Icons.sync,
    TransferPhase.done || TransferPhase.verified => Icons.check_circle_outline,
    TransferPhase.waiting => Icons.schedule_outlined,
    TransferPhase.paused => Icons.pause_circle_outline,
    TransferPhase.failed => Icons.error_outline,
    TransferPhase.cancelled => Icons.cancel_outlined,
  };
}
