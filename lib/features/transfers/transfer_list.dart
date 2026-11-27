import 'package:flutter/material.dart';

import '../../services/transfer_activity.dart';

class TransferList extends StatelessWidget {
  const TransferList({super.key, this.activeKind});

  final TransferKind? activeKind;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
    valueListenable: TransferActivity.instance.entries,
    builder: (context, allTransfers, _) {
      final kind = activeKind;
      final entries = kind == null
          ? allTransfers
          : allTransfers
                .where(
                  (entry) =>
                      entry.kind == kind &&
                      (entry.phase == TransferPhase.preparing ||
                          entry.phase == TransferPhase.transferring),
                )
                .take(1)
                .toList();
      if (entries.isEmpty && kind != null) return const SizedBox.shrink();
      if (entries.isEmpty) return const Text('Keine Übertragungen');
      return Column(
        children: [
          for (final entry in entries)
            ListTile(
              leading: Icon(_icon(entry.phase)),
              title: Text(_title(entry.kind)),
              subtitle: Text(_description(context, entry)),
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

  static String _description(BuildContext context, TransferEntry entry) {
    final phase = switch (entry.phase) {
      TransferPhase.preparing => 'Wird vorbereitet',
      TransferPhase.transferring => 'Läuft',
      TransferPhase.verified => 'Verifiziert und zum Export bereit',
      TransferPhase.done => 'Abgeschlossen',
      TransferPhase.paused => 'Pausiert',
      TransferPhase.waiting => 'Wartet auf Fortsetzung',
      TransferPhase.needsSource => 'Quelldatei erneut auswählen',
      TransferPhase.failed => 'Fehlgeschlagen',
      TransferPhase.cancelled => 'Abgebrochen',
    };
    final total = entry.totalBytes;
    if (total == null) return phase;
    final format = MaterialLocalizations.of(context).formatDecimal;
    final confirmed =
        '$phase · ${format(entry.bytes)} von ${format(total)} Bytes bestätigt';
    final rate = entry.bytesPerSecond;
    if (rate == null || entry.bytes >= total) return confirmed;
    final speed = rate >= 1024
        ? '${format((rate / 1024).round())} KiB/s'
        : '${format(rate.ceil())} B/s';
    final seconds = ((total - entry.bytes) / rate).ceil();
    final remaining = seconds < 60
        ? '$seconds s'
        : '${format((seconds / 60).ceil())} min';
    return '$confirmed · $speed · ca. $remaining';
  }

  static IconData _icon(TransferPhase phase) => switch (phase) {
    TransferPhase.preparing => Icons.more_horiz,
    TransferPhase.transferring => Icons.sync,
    TransferPhase.done || TransferPhase.verified => Icons.check_circle_outline,
    TransferPhase.waiting => Icons.schedule_outlined,
    TransferPhase.needsSource => Icons.find_in_page_outlined,
    TransferPhase.paused => Icons.pause_circle_outline,
    TransferPhase.failed => Icons.error_outline,
    TransferPhase.cancelled => Icons.cancel_outlined,
  };
}
