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
  verified,
  done,
  paused,
  waiting,
  failed,
  cancelled,
}

final class TransferEntry {
  const TransferEntry({
    required this.id,
    required this.kind,
    required this.phase,
    this.bytes = 0,
    this.totalBytes,
  });

  final int id;
  final TransferKind kind;
  final TransferPhase phase;
  final int bytes;
  final int? totalBytes;
}

/// In-process UI activity. Durable transfer state is owned by the job ledger.
final class TransferActivity {
  TransferActivity._();

  static final instance = TransferActivity._();

  final _entries = ValueNotifier<List<TransferEntry>>(const []);
  int _counter = 0;
  final _clock = Stopwatch()..start();
  final _lastReport = <int, int>{};
  final _exports = Expando<int>();
  final _pending = <int, ({Timer timer, TransferEntry update})>{};
  static const _intervalMs = 250;

  ValueListenable<List<TransferEntry>> get entries => _entries;

  int begin(TransferKind kind) {
    final id = ++_counter;
    final entries = _entries.value;
    for (final removed in entries.skip(29)) {
      _lastReport.remove(removed.id);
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

  void report(int id, TransferPhase phase, {int? bytes, int? totalBytes}) {
    final current = _entries.value.where((entry) => entry.id == id).firstOrNull;
    if (current == null) return;
    final previous = _pending[id]?.update ?? current;
    final update = TransferEntry(
      id: id,
      kind: current.kind,
      phase: phase,
      bytes: bytes ?? previous.bytes,
      totalBytes: totalBytes ?? previous.totalBytes,
    );
    final now = _clock.elapsedMilliseconds;
    final last = _lastReport[id];
    if (phase == TransferPhase.transferring &&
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
    if (phase != TransferPhase.transferring) _lastReport.remove(id);
  }

  void _publish(TransferEntry update) {
    _lastReport[update.id] = _clock.elapsedMilliseconds;
    _entries.value = [
      for (final entry in _entries.value)
        if (entry.id == update.id) update else entry,
    ];
  }
}
