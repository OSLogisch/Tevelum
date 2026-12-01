import 'dart:async';

import 'package:flutter/foundation.dart';

enum TransferKind {
  telegramUpload,
  telegramRestore,
  localEncryption,
  localRestore,
}

enum TransferPhase {
  preparing,
  transferring,
  confirming,
  verified,
  done,
  paused,
  waiting,
  needsSource,
  needsSpace,
  failed,
  cancelled;

  bool get measuresProgress => this == transferring || this == confirming;
}

final class TransferEntry {
  const TransferEntry({
    required this.id,
    required this.kind,
    required this.phase,
    this.bytes = 0,
    this.totalBytes,
    this.bytesPerSecond,
    this.retryAt,
  });

  final int id;
  final TransferKind kind;
  final TransferPhase phase;
  final int bytes;
  final int? totalBytes;
  final double? bytesPerSecond;
  final DateTime? retryAt;
}

typedef _RateStart = ({int at, int bytes, int increments});

/// In-process UI activity. Durable transfer state is owned by the job ledger.
final class TransferActivity {
  TransferActivity._();

  static final instance = TransferActivity._();

  final _entries = ValueNotifier<List<TransferEntry>>(const []);
  int _counter = 0;
  final _clock = Stopwatch()..start();
  final _lastReport = <int, int>{};
  final _rateStarts = <int, _RateStart>{};
  final _exports = Expando<int>();
  final _pending = <int, ({Timer timer, TransferEntry update})>{};
  static const _intervalMs = 250;

  ValueListenable<List<TransferEntry>> get entries => _entries;

  int begin(TransferKind kind, {int? resumeId}) {
    final entries = _entries.value;
    final paused = entries
        .where(
          (entry) =>
              entry.id == resumeId &&
              entry.kind == kind &&
              entry.phase == TransferPhase.paused,
        )
        .firstOrNull;
    if (paused != null) {
      _publish(
        TransferEntry(
          id: paused.id,
          kind: kind,
          phase: TransferPhase.preparing,
        ),
      );
      return paused.id;
    }
    final id = ++_counter;
    for (final removed in entries.skip(29)) {
      _lastReport.remove(removed.id);
      _rateStarts.remove(removed.id);
      _pending.remove(removed.id)?.timer.cancel();
    }
    _entries.value = [
      TransferEntry(id: id, kind: kind, phase: TransferPhase.preparing),
      ...entries.take(29),
    ];
    return id;
  }

  void readyForExport(Object artifact, int id, int bytes) {
    _exports[artifact] = id;
    report(id, TransferPhase.verified, bytes: bytes, totalBytes: bytes);
  }

  void finishExport(Object artifact, {required bool exported}) {
    final id = _exports[artifact];
    if (id == null) return;
    _exports[artifact] = null;
    report(id, exported ? TransferPhase.done : TransferPhase.cancelled);
  }

  void report(
    int id,
    TransferPhase phase, {
    int? bytes,
    int? totalBytes,
    DateTime? retryAt,
  }) {
    final current = _entries.value.where((entry) => entry.id == id).firstOrNull;
    if (current == null) return;
    final previous = _pending[id]?.update ?? current;
    final confirmedBytes = bytes ?? previous.bytes;
    final now = _clock.elapsedMilliseconds;
    final update = TransferEntry(
      id: id,
      kind: current.kind,
      phase: phase,
      bytes: confirmedBytes,
      totalBytes: totalBytes ?? previous.totalBytes,
      retryAt: retryAt,
      bytesPerSecond: _confirmedRate(
        id,
        phase,
        now,
        previous.bytes,
        confirmedBytes,
      ),
    );
    final last = _lastReport[id];
    if (phase.measuresProgress &&
        current.phase == phase &&
        last != null &&
        now - last < _intervalMs) {
      final timer =
          _pending[id]?.timer ??
          Timer(Duration(milliseconds: _intervalMs - (now - last)), () {
            final pending = _pending.remove(id);
            if (pending != null) _publish(pending.update);
          });
      _pending[id] = (timer: timer, update: update);
      return;
    }
    _pending.remove(id)?.timer.cancel();
    _publish(update);
    if (!phase.measuresProgress) _lastReport.remove(id);
  }

  double? _confirmedRate(
    int id,
    TransferPhase phase,
    int now,
    int previous,
    int current,
  ) {
    if (!phase.measuresProgress) {
      _rateStarts.remove(id);
      return null;
    }
    var start = _rateStarts[id] ?? (at: now, bytes: current, increments: 0);
    if (_rateStarts.containsKey(id) && current > previous) {
      start = (
        at: start.at,
        bytes: start.bytes,
        increments: start.increments + 1,
      );
    }
    _rateStarts[id] = start;
    final elapsed = now - start.at;
    if (start.increments < 2 || elapsed < 3000 || current <= start.bytes)
      return null;
    return (current - start.bytes) * 1000 / elapsed;
  }

  void _publish(TransferEntry update) {
    _lastReport[update.id] = _clock.elapsedMilliseconds;
    _entries.value = [
      for (final entry in _entries.value)
        if (entry.id == update.id) update else entry,
    ];
  }
}
