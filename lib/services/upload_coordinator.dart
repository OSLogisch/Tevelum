import 'package:tvl_core/tvl_core.dart';

import 'storage_transport.dart';

final class UploadPlan {
  const UploadPlan({
    required this.fileId,
    required this.sourceRef,
    required this.sourceFingerprint,
    required this.target,
    required this.fragmentCount,
    required this.sourceBytes,
    required this.modifiedEpochMs,
    required this.fragmentBytes,
    required this.compressionMode,
    this.remoteJournal = false,
  });

  final String fileId;
  final String sourceRef;
  final String sourceFingerprint;
  final StorageTopicRef target;
  final int fragmentCount;
  final int sourceBytes;
  final int modifiedEpochMs;
  final int fragmentBytes;
  final TvlCompressionMode compressionMode;
  final bool remoteJournal;

  int get manifestOrdinal => fragmentCount + 1;

  String containerName(int ordinal) {
    if (ordinal == manifestOrdinal) return '$fileId.tvlm';
    if (ordinal < 1 || ordinal > fragmentCount) {
      throw RangeError('Invalid upload ordinal');
    }
    final number = ordinal.toString().padLeft(6, '0');
    return '${fileId}_$number.tvlf';
  }
}

typedef UploadArtifact = ({
  String path,
  int storedBytes,
  String containerHash,
  int plaintextBytes,
  String plaintextHash,
  TvlCompression compression,
});

final class UploadPart {
  const UploadPart(
    this.ordinal,
    this.artifact, {
    this.temporaryMessageId,
    this.confirmedMessageId,
    this.retryAt,
  });

  final int ordinal;
  final UploadArtifact artifact;
  final int? temporaryMessageId;
  final int? confirmedMessageId;
  final DateTime? retryAt;
}

typedef UploadCheckpoint = ({UploadPlan plan, int nextOrdinal});

abstract interface class UploadJournal {
  void create(UploadPlan plan);
  UploadCheckpoint checkpoint(String fileId);
  UploadPart? readPart(String fileId, int ordinal);

  /// Returns false if a concurrent worker has already reserved the slot.
  bool writeIntent(String fileId, int ordinal, UploadArtifact artifact);

  /// Records a deadline only after the current dispatch was definitively
  /// rejected before TDLib accepted a message.
  void deferRejectedDispatch(String fileId, int ordinal, DateTime retryAt);

  /// Clears an expired deadline in the same transaction that claims a resend.
  /// A crash after the claim leaves an ambiguous attempt, as for a new intent.
  bool claimRetry(String fileId, int ordinal, DateTime retryAt, DateTime now);

  void recordTemporary(String fileId, int ordinal, int messageId);
  void confirm(String fileId, int ordinal, int messageId);
  void advance(String fileId, int ordinal);
  Iterable<UploadPart> confirmedFragments(UploadCheckpoint checkpoint);
}

abstract interface class UploadStaging {
  /// Verify the original source and its processed sections before staging
  /// additional data. Stage must also guard the source version it actually reads.
  Future<bool> verifySource(
    UploadPlan plan,
    Iterable<UploadPart> confirmedFragments,
  );

  /// Returns an immutable, locally verified TVL container. Staging a manifest
  /// must consume all confirmed fragment metadata. A retry before the intent
  /// commit may reuse the same verified artifact or replace an unsent artifact.
  Future<UploadArtifact> stage(
    UploadPlan plan,
    int ordinal,
    Iterable<UploadPart> confirmedFragments,
  );

  /// Removes only the recorded local artifact. Idempotent across a crash
  /// between cleanup and the checkpoint commit.
  Future<void> release(UploadPlan plan, UploadPart part);
}

sealed class UploadEvidence {
  const UploadEvidence();
}

final class UploadUnknown extends UploadEvidence {
  const UploadUnknown();
}

final class UploadPending extends UploadEvidence {
  const UploadPending(this.ref);
  final StorageDocumentRef ref;
}

final class UploadConfirmed extends UploadEvidence {
  const UploadConfirmed(this.ref, this.containerHash);
  final StorageDocumentRef ref;
  final String containerHash;
}

final class UploadConflict extends UploadEvidence {
  const UploadConflict();
}

/// The first dispatch was rejected before TDLib accepted a message.
final class UploadDispatchRateLimited extends UploadEvidence {
  const UploadDispatchRateLimited(this.delay);
  final Duration delay;
}

abstract interface class UploadWire {
  /// Initiates one send, using exactly the artifact stored in the journal.
  Future<UploadEvidence> send(UploadPlan plan, UploadPart part);

  /// Observe an existing attempt without sending. A missing result in history
  /// is not proof of failure. Verify remote identity using scope, container
  /// identity and exact hash, or use an unambiguous final send acknowledgment
  /// tied to this exact artifact. Report ambiguous matches as conflicts.
  /// Confirmation also means the wire no longer needs the staged file.
  Future<UploadEvidence> reconcile(UploadPlan plan, UploadPart part);
}

enum UploadResult {
  done,
  cancelled,
  paused,
  uncertain,
  needsSource,
  conflict,
  busy,
  waitingRetry,
}

/// Claims each dispatch durably. Only a proven rejection before acceptance
/// allows another dispatch of the original immutable container.
final class UploadCoordinator {
  UploadCoordinator(
    this._journal,
    this._staging,
    this._wire, {
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  final UploadJournal _journal;
  final UploadStaging _staging;
  final UploadWire _wire;
  final DateTime Function() _now;
  bool _running = false;

  Future<UploadResult> resume(
    String fileId, {
    Future<bool> Function()? shouldPause,
    void Function(UploadCheckpoint)? onCheckpoint,
  }) async {
    if (_running) return UploadResult.busy;
    _running = true;
    try {
      return await _resume(fileId, shouldPause, onCheckpoint);
    } finally {
      _running = false;
    }
  }

  Future<UploadResult> _resume(
    String fileId,
    Future<bool> Function()? shouldPause,
    void Function(UploadCheckpoint)? onCheckpoint,
  ) async {
    var verifiedSource = false;
    while (true) {
      final checkpoint = _journal.checkpoint(fileId);
      onCheckpoint?.call(checkpoint);
      final plan = checkpoint.plan;
      final ordinal = checkpoint.nextOrdinal;
      if (ordinal > plan.manifestOrdinal) return UploadResult.done;
      if (shouldPause != null && await shouldPause()) {
        return UploadResult.paused;
      }

      var part = _journal.readPart(fileId, ordinal);
      var dispatch = false;
      if (part == null) {
        final fragments = _journal.confirmedFragments(checkpoint);
        if (!verifiedSource) {
          if (!await _staging.verifySource(plan, fragments)) {
            return UploadResult.needsSource;
          }
          if (shouldPause != null && await shouldPause()) {
            return UploadResult.paused;
          }
          verifiedSource = true;
        }
        final artifact = await _staging.stage(plan, ordinal, fragments);
        // Pause before reserving an unsent artifact. Staging can safely reuse
        // it on resume, whereas a reserved slot would require reconciliation.
        if (shouldPause != null && await shouldPause()) {
          return UploadResult.paused;
        }
        if (!_journal.writeIntent(fileId, ordinal, artifact)) {
          return UploadResult.busy;
        }
        part = UploadPart(ordinal, artifact);
        dispatch = true;
      } else if (part.retryAt case final DateTime retryAt) {
        final now = _now();
        if (now.isBefore(retryAt)) return UploadResult.waitingRetry;
        if (!_journal.claimRetry(fileId, ordinal, retryAt, now)) {
          return UploadResult.busy;
        }
        part = _journal.readPart(fileId, ordinal)!;
        dispatch = true;
      }

      if (dispatch) {
        final receipt = await _wire.send(plan, part);
        if (receipt case UploadDispatchRateLimited(:final delay)) {
          if (delay <= Duration.zero) return UploadResult.uncertain;
          // Round up because the journal stores UTC milliseconds.
          final retryAt = _now()
              .add(delay)
              .add(const Duration(microseconds: 999));
          _journal.deferRejectedDispatch(fileId, ordinal, retryAt);
          return UploadResult.waitingRetry;
        }
        final result = _recordEvidence(plan, part, receipt);
        if (result != null) return result;
        part = _journal.readPart(fileId, ordinal)!;
      }

      if (part.confirmedMessageId == null) {
        final evidence = await _wire.reconcile(plan, part);
        final result = _recordEvidence(plan, part, evidence);
        if (result != null) return result;
        if (evidence is UploadPending) return UploadResult.uncertain;
        part = _journal.readPart(fileId, ordinal)!;
      }

      await _staging.release(plan, part);
      _journal.advance(fileId, ordinal);
    }
  }

  UploadResult? _recordEvidence(
    UploadPlan plan,
    UploadPart part,
    UploadEvidence evidence,
  ) {
    switch (evidence) {
      case UploadUnknown():
      case UploadDispatchRateLimited():
        return UploadResult.uncertain;
      case UploadConflict():
        return UploadResult.conflict;
      case UploadPending(:final ref):
        if (ref.topic != plan.target || ref.messageId == 0) {
          return UploadResult.conflict;
        }
        _journal.recordTemporary(plan.fileId, part.ordinal, ref.messageId);
        return null;
      case UploadConfirmed(:final ref, :final containerHash):
        if (ref.topic != plan.target ||
            ref.messageId <= 0 ||
            containerHash != part.artifact.containerHash) {
          return UploadResult.conflict;
        }
        _journal.confirm(plan.fileId, part.ordinal, ref.messageId);
        return null;
    }
  }
}
