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
                          entry.phase.measuresProgress),
                )
                .take(1)
                .toList();
      if (kind == null && Theme.of(context).platform == TargetPlatform.iOS) {
        return _iosActivity(context, entries);
      }
      if (entries.isEmpty && kind != null) return const SizedBox.shrink();
      if (entries.isEmpty) return const Text('Keine Übertragungen');
      return Column(
        children: [
          for (final entry in entries)
            ListTile(
              leading: Icon(_icon(entry.phase)),
              title: Text(_title(entry.kind)),
              subtitle: Text(_description(context, entry)),
              trailing: entry.phase.measuresProgress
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

  Widget _iosActivity(BuildContext context, List<TransferEntry> entries) {
    final theme = Theme.of(context);
    if (entries.isEmpty) {
      return Card(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            children: [
              Icon(
                Icons.swap_vert_rounded,
                color: theme.colorScheme.primary,
                size: 36,
              ),
              const SizedBox(height: 12),
              Text('Keine Übertragungen', style: theme.textTheme.titleMedium),
              const SizedBox(height: 4),
              const Text(
                'Dateiaktionen erscheinen hier, sobald du sie startest.',
                textAlign: TextAlign.center,
              ),
            ],
          ),
        ),
      );
    }
    final open = <TransferEntry>[];
    final history = <TransferEntry>[];
    for (final entry in entries) {
      switch (entry.phase) {
        case TransferPhase.done:
        case TransferPhase.failed:
        case TransferPhase.cancelled:
          history.add(entry);
        default:
          open.add(entry);
      }
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (open.isNotEmpty) _activityGroup(context, 'Laufend und offen', open),
        if (open.isNotEmpty && history.isNotEmpty) const SizedBox(height: 24),
        if (history.isNotEmpty) _activityGroup(context, 'Verlauf', history),
      ],
    );
  }

  Widget _activityGroup(
    BuildContext context,
    String title,
    List<TransferEntry> entries,
  ) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.only(left: 4, bottom: 8),
          child: Text(title, style: theme.textTheme.titleMedium),
        ),
        Card(
          child: Column(
            children: [
              for (final (index, entry) in entries.indexed) ...[
                if (index > 0) const Divider(height: 1, indent: 64),
                ListTile(
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 8,
                  ),
                  leading: Icon(
                    _icon(entry.phase),
                    color: entry.phase == TransferPhase.failed
                        ? colors.error
                        : colors.primary,
                  ),
                  title: Text(_title(entry.kind)),
                  subtitle: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Text(_description(context, entry)),
                      if (entry.phase.measuresProgress) ...[
                        const SizedBox(height: 8),
                        LinearProgressIndicator(
                          value:
                              entry.totalBytes == null || entry.totalBytes == 0
                              ? null
                              : (entry.bytes / entry.totalBytes!).clamp(
                                  0.0,
                                  1.0,
                                ),
                          borderRadius: BorderRadius.circular(4),
                        ),
                      ],
                    ],
                  ),
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }

  static String _title(TransferKind kind) => switch (kind) {
    TransferKind.telegramUpload => 'Telegram-Upload',
    TransferKind.telegramRestore => 'Telegram-Wiederherstellung',
    TransferKind.localEncryption => 'Lokale Verschlüsselung',
    TransferKind.localRestore => 'Lokale Wiederherstellung',
  };

  static String _description(BuildContext context, TransferEntry entry) {
    final localizations = MaterialLocalizations.of(context);
    final retry = entry.retryAt?.toLocal();
    final phase = switch (entry.phase) {
      TransferPhase.preparing => 'Wird vorbereitet',
      TransferPhase.transferring => 'Läuft',
      TransferPhase.confirming => 'Telegram bestätigt die Übertragung',
      TransferPhase.verified => 'Verifiziert und zum Export bereit',
      TransferPhase.done => 'Abgeschlossen',
      TransferPhase.paused => 'Pausiert',
      TransferPhase.waiting =>
        retry == null
            ? 'Wartet auf Fortsetzung'
            : 'Fortsetzen ab ${localizations.formatMediumDate(retry)}, ${localizations.formatTimeOfDay(TimeOfDay.fromDateTime(retry))}',
      TransferPhase.needsSource => 'Quelldatei erneut auswählen',
      TransferPhase.needsSpace =>
        'Platz im privaten Zwischenspeicher freigeben',
      TransferPhase.failed => 'Fehlgeschlagen',
      TransferPhase.cancelled => 'Abgebrochen',
    };
    final total = entry.totalBytes;
    if (total == null) return phase;
    final format = localizations.formatDecimal;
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
    TransferPhase.confirming => Icons.pending_actions,
    TransferPhase.done || TransferPhase.verified => Icons.check_circle_outline,
    TransferPhase.waiting => Icons.schedule_outlined,
    TransferPhase.needsSource => Icons.find_in_page_outlined,
    TransferPhase.needsSpace => Icons.storage_outlined,
    TransferPhase.paused => Icons.pause_circle_outline,
    TransferPhase.failed => Icons.error_outline,
    TransferPhase.cancelled => Icons.cancel_outlined,
  };
}
