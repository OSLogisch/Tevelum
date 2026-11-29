import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:sodium/sodium.dart';
import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:tevelum/adapters/sqlite/upload_journal.dart';
import 'package:tevelum/services/upload_coordinator.dart';
import 'package:tvl_core/tvl_core.dart';

const _id = '0123456789abcdef0123456789abcdef';
const _workspace = '0123456789abcdef0123456789abcdee';
const _source = 'private-source-ref';
const _topic = (scope: (accountId: 1, chatId: -2), topicId: 3);

void main() {
  late Sodium sodium;
  late SecureKey master;
  late Directory directory;
  late SqliteUploadJournal journal;

  SqliteUploadJournal openJournal() => SqliteUploadJournal.open(
    path: '${directory.path}/journal.sqlite',
    sodium: sodium,
    masterKey: master,
    installationId: Uint8List(16),
    workspace: _workspace,
  );

  setUpAll(() async {
    if (Platform.isLinux) {
      open.overrideFor(
        OperatingSystem.linux,
        () => DynamicLibrary.open('libsqlite3.so.0'),
      );
    }
    sodium = await SodiumInit.init(
      () => DynamicLibrary.open(
        Platform.environment['TEVELUM_SODIUM_LIBRARY'] ?? 'libsodium.so.23',
      ),
    );
  });

  setUp(() async {
    master = sodium.secureRandom(32);
    directory = await Directory.systemTemp.createTemp('tevelum-upload-');
    journal = openJournal();
    journal.create(
      UploadPlan(
        fileId: _id,
        sourceRef: _source,
        sourceFingerprint: 'a' * 64,
        target: _topic,
        fragmentCount: 2,
        fragmentBytes: 1081,
        sourceBytes: 1998,
        modifiedEpochMs: 0,
        compressionMode: TvlCompressionMode.off,
      ),
    );
  });

  tearDown(() async {
    journal.close();
    master.dispose();
    await directory.delete(recursive: true);
  });

  void reopen() {
    journal.close();
    journal = openJournal();
  }

  test('pauses after staging without journaling an unsent intent', () async {
    final staging = _Staging();
    final wire = _Wire(() => journal);
    final coordinator = UploadCoordinator(journal, staging, wire);

    final result = await coordinator.resume(
      _id,
      shouldPause: () async => staging.built.isNotEmpty,
    );

    expect(result, UploadResult.paused);
    expect(journal.checkpoint(_id).nextOrdinal, 1);
    expect(journal.readPart(_id, 1), isNull);
    expect(wire.sends, isEmpty);
    expect(staging.released, isEmpty);
  });

  test(
    'reconciles a lost receipt after restart and sends the manifest last',
    () async {
      final staging = _Staging();
      final wire = _Wire(() => journal)..loseReceipt = 1;

      await expectLater(
        UploadCoordinator(journal, staging, wire).resume(_id),
        throwsStateError,
      );
      expect(journal.readPart(_id, 1)!.temporaryMessageId, isNull);
      expect(wire.sends, [1]);
      expect(staging.released, isEmpty);

      reopen();
      expect(
        await UploadCoordinator(journal, staging, wire).resume(_id),
        UploadResult.done,
      );
      expect(wire.sends, [1, 2, 3]);
      expect(staging.built, [1, 2, 3]);
      expect(staging.released, [1, 2, 3]);
      expect(journal.readPart(_id, 1)!.confirmedMessageId, 101);
      expect(journal.readPart(_id, 3)!.confirmedMessageId, 103);
    },
  );

  test(
    'waits across restart and reuses the original artifact after rejection',
    () async {
      final staging = _Staging();
      final wire = _Wire(() => journal)..rejectDispatch = true;
      var now = DateTime.utc(2026, 11, 27);
      Future<UploadResult> resume() =>
          UploadCoordinator(journal, staging, wire, now: () => now).resume(_id);

      expect(await resume(), UploadResult.waitingRetry);
      final deadline = now.add(const Duration(seconds: 42));
      expect(journal.readPart(_id, 1)!.retryAt, deadline);
      final original = journal.readPart(_id, 1)!.artifact;

      reopen();
      now = deadline.subtract(const Duration(milliseconds: 1));
      expect(await resume(), UploadResult.waitingRetry);
      expect(wire.sends, [1]);
      expect(staging.released, isEmpty);

      now = deadline;
      expect(await resume(), UploadResult.done);
      expect(wire.sends, [1, 1, 2, 3]);
      expect(wire.sentArtifacts.take(2), [original, original]);
      expect(staging.built, [1, 2, 3]);
      expect(journal.readPart(_id, 1)!.retryAt, isNull);
    },
  );

  test(
    'a claimed retry is ambiguous after a crash and cannot be claimed twice',
    () async {
      final staging = _Staging();
      final wire = _Wire(() => journal)..rejectDispatch = true;
      var now = DateTime.utc(2026, 11, 27);
      Future<UploadResult> resume() =>
          UploadCoordinator(journal, staging, wire, now: () => now).resume(_id);
      expect(await resume(), UploadResult.waitingRetry);
      final deadline = journal.readPart(_id, 1)!.retryAt!;
      now = deadline;
      expect(journal.claimRetry(_id, 1, deadline, now), isTrue);
      expect(journal.claimRetry(_id, 1, deadline, now), isFalse);
      reopen();
      expect(await resume(), UploadResult.uncertain);
      expect(wire.sends, [1]);
      expect(wire.reconciledTemporaryIds, [null]);
    },
  );

  test(
    'persists a temporary ID before confirmation and reuses it after restart',
    () async {
      final staging = _Staging();
      final wire = _Wire(() => journal)
        ..usePending = 1
        ..loseReconciliation = true;

      await expectLater(
        UploadCoordinator(journal, staging, wire).resume(_id),
        throwsStateError,
      );
      expect(journal.readPart(_id, 1)!.temporaryMessageId, -1);
      reopen();
      expect(
        await UploadCoordinator(journal, staging, wire).resume(_id),
        UploadResult.done,
      );
      expect(wire.sends, [1, 2, 3]);
      expect(wire.reconciledTemporaryIds, [-1, -1]);
    },
  );

  test(
    'keeps an uncertain manifest paused without creating another remote file',
    () async {
      final staging = _Staging();
      final wire = _Wire(() => journal)..loseReceipt = 3;
      await expectLater(
        UploadCoordinator(journal, staging, wire).resume(_id),
        throwsStateError,
      );
      expect(journal.readPart(_id, 3)!.confirmedMessageId, isNull);
      reopen();
      wire.hideRemoteEvidence = true;
      final coordinator = UploadCoordinator(journal, staging, wire);
      expect(await coordinator.resume(_id), UploadResult.uncertain);
      expect(await coordinator.resume(_id), UploadResult.uncertain);
      expect(wire.sends, [1, 2, 3]);
      wire.hideRemoteEvidence = false;
      expect(await coordinator.resume(_id), UploadResult.done);
      expect(wire.sends, [1, 2, 3]);
    },
  );

  test(
    'does not mix changed source data after reopening the journal',
    () async {
      final staging = _Staging();
      final wire = _Wire(() => journal)..loseReceipt = 1;
      await expectLater(
        UploadCoordinator(journal, staging, wire).resume(_id),
        throwsStateError,
      );
      reopen();
      staging.sourceChanged = true;
      expect(
        await UploadCoordinator(journal, staging, wire).resume(_id),
        UploadResult.needsSource,
      );
      expect(journal.readPart(_id, 1)!.confirmedMessageId, 101);
      expect(wire.sends, [1]);
      expect(staging.built, [1]);
      expect(staging.released, [1]);
    },
  );
  test('an intent left before dispatch is never blindly resent', () async {
    journal.writeIntent(_id, 1, _artifact(1));
    reopen();

    final staging = _Staging();
    final wire = _Wire(() => journal);
    expect(
      await UploadCoordinator(journal, staging, wire).resume(_id),
      UploadResult.uncertain,
    );
    expect(wire.sends, isEmpty);
    expect(staging.built, isEmpty);
  });

  test(
    'rejects reconciled references from another target or container',
    () async {
      journal.writeIntent(_id, 1, _artifact(1));
      final staging = _Staging();
      final wire = _Wire(() => journal);
      final coordinator = UploadCoordinator(journal, staging, wire);
      wire.remote[1] = UploadConfirmed((
        topic: (scope: _topic.scope, topicId: 31),
        messageId: 101,
      ), _artifact(1).containerHash);
      expect(await coordinator.resume(_id), UploadResult.conflict);
      wire.remote[1] = UploadConfirmed((
        topic: _topic,
        messageId: 101,
      ), 'd' * 64);
      expect(await coordinator.resume(_id), UploadResult.conflict);
      expect(journal.readPart(_id, 1)!.confirmedMessageId, isNull);
      expect(staging.released, isEmpty);
      expect(wire.sends, isEmpty);
    },
  );

  test(
    'recovers after confirmation commits before cleanup completes',
    () async {
      final staging = _Staging()..abortCleanup = true;
      final wire = _Wire(() => journal);
      await expectLater(
        UploadCoordinator(journal, staging, wire).resume(_id),
        throwsStateError,
      );
      expect(journal.readPart(_id, 1)!.confirmedMessageId, 101);
      expect(journal.checkpoint(_id).nextOrdinal, 1);
      reopen();
      expect(
        await UploadCoordinator(journal, staging, wire).resume(_id),
        UploadResult.done,
      );
      expect(wire.sends, [1, 2, 3]);
      expect(wire.reconciledTemporaryIds, isEmpty);
      expect(staging.released, [1, 2, 3]);
    },
  );

  test(
    'encrypts references and rejects a part row copied to another slot',
    () async {
      journal.writeIntent(_id, 1, _artifact(1));
      journal.recordTemporary(_id, 1, -984521346521);
      journal.confirm(_id, 1, 746353394113);
      for (final file
          in await directory.list().where((item) => item is File).toList()) {
        final bytes = await (file as File).readAsBytes();
        final printable = latin1.decode(bytes);
        expect(printable, isNot(contains(_source)));
        expect(printable, isNot(contains(_artifact(1).path)));
        expect(printable, isNot(contains('746353394113')));
        expect(printable, isNot(contains('-984521346521')));
      }

      final db = sqlite3.open('${directory.path}/journal.sqlite');
      try {
        db.execute(
          'INSERT INTO job_parts (workspace, job, ordinal, payload) '
          'SELECT workspace, job, 2, payload FROM job_parts WHERE ordinal = 1',
        );
      } finally {
        db.dispose();
      }
      expect(
        () => journal.readPart(_id, 2),
        throwsA(
          isA<UploadJournalException>().having(
            (error) => error.code,
            'code',
            UploadJournalError.corrupt,
          ),
        ),
      );
    },
  );
}

UploadArtifact _artifact(int ordinal) => (
  path: 'private-stage-path-$ordinal',
  storedBytes: 1024,
  containerHash: 'b' * 64,
  plaintextBytes: ordinal <= 2 ? 999 : 12,
  plaintextHash: 'c' * 64,
  compression: TvlCompression.raw,
);

final class _Staging implements UploadStaging {
  final built = <int>[];
  final released = <int>[];
  bool sourceChanged = false;
  bool abortCleanup = false;

  @override
  Future<bool> verifySource(
    UploadPlan plan,
    Iterable<UploadPart> confirmedFragments,
  ) async => !sourceChanged;

  @override
  Future<UploadArtifact> stage(
    UploadPlan plan,
    int ordinal,
    Iterable<UploadPart> confirmedFragments,
  ) async {
    if (ordinal == plan.fragmentCount + 1) {
      expect(confirmedFragments.map((item) => item.confirmedMessageId), [
        101,
        102,
      ]);
    }
    built.add(ordinal);
    return _artifact(ordinal);
  }

  @override
  Future<void> release(UploadPlan plan, UploadPart part) async {
    expect(part.confirmedMessageId, isNotNull);
    if (abortCleanup) {
      abortCleanup = false;
      throw StateError('simulated process exit');
    }
    released.add(part.ordinal);
  }
}

final class _Wire implements UploadWire {
  _Wire(this.journal);

  final SqliteUploadJournal Function() journal;
  final sends = <int>[];
  final sentArtifacts = <UploadArtifact>[];
  bool rejectDispatch = false;
  final reconciledTemporaryIds = <int?>[];
  final remote = <int, UploadConfirmed>{};
  int? loseReceipt;
  int? usePending;
  bool loseReconciliation = false;
  bool hideRemoteEvidence = false;

  @override
  Future<UploadEvidence> send(UploadPlan plan, UploadPart part) async {
    expect(
      journal().readPart(plan.fileId, part.ordinal)?.artifact,
      part.artifact,
    );
    sends.add(part.ordinal);
    sentArtifacts.add(part.artifact);
    if (rejectDispatch) {
      rejectDispatch = false;
      return const UploadDispatchRateLimited(Duration(seconds: 42));
    }
    final evidence = UploadConfirmed((
      topic: plan.target,
      messageId: 100 + part.ordinal,
    ), part.artifact.containerHash);
    remote[part.ordinal] = evidence;
    if (loseReceipt == part.ordinal) throw StateError('simulated process exit');
    if (usePending == part.ordinal) {
      return UploadPending((topic: plan.target, messageId: -part.ordinal));
    }
    return evidence;
  }

  @override
  Future<UploadEvidence> reconcile(UploadPlan plan, UploadPart part) async {
    reconciledTemporaryIds.add(part.temporaryMessageId);
    if (loseReconciliation) {
      loseReconciliation = false;
      throw StateError('simulated process exit');
    }
    return hideRemoteEvidence
        ? const UploadUnknown()
        : remote[part.ordinal] ?? const UploadUnknown();
  }
}
