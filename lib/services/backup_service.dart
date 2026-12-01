import 'dart:convert';
import 'dart:typed_data';

import 'package:sodium/sodium.dart';
import 'package:tvl_core/tvl_core.dart';

import 'backup_snapshot.dart';

final class BackupTreeRevision {
  BackupTreeRevision({
    required this.revision,
    required this.savedRevision,
    required this.remoteBaselineId,
    required List<BackupFolder> folders,
    required List<BackupTopic> topics,
    List<BackupFile> files = const [],
    List<BackupTrashEntry> trash = const [],
  }) : folders = List.unmodifiable(folders),
       topics = List.unmodifiable(topics),
       files = List.unmodifiable(files),
       trash = List.unmodifiable(trash);

  final int revision;
  final int? savedRevision;
  final String? remoteBaselineId;
  final List<BackupFolder> folders;
  final List<BackupTopic> topics;
  final List<BackupFile> files;
  final List<BackupTrashEntry> trash;

  bool get dirty => savedRevision != revision;
}

abstract interface class BackupCatalog {
  /// Reads the organization, revision and saved state in one transaction.
  Future<BackupTreeRevision> readTree();

  Future<List<BackupTrashEntry>> readTrash();

  /// Records the verified remote ID and marks [revision] clean only if it is
  /// still the active revision. Atomically compares and updates catalog state.
  Future<bool> markSavedIfCurrent(int revision, BackupSnapshot snapshot);

  /// Atomically compares [revision] and replaces the tree and saved baseline.
  /// A version mismatch leaves the tree and dirty state intact.
  Future<bool> restoreIfCurrent(int revision, BackupSnapshot snapshot);

  /// Applies authenticated trash revisions without replacing folder state.
  Future<bool> mergeTrash(List<BackupTrashEntry> entries);
}

final class BackupDocument {
  const BackupDocument({required this.id, required this.name});

  final String id;
  final String name;
}

abstract interface class BackupTransport {
  /// Lists the explicitly bound backup topic in descending server message
  /// order, including older versions. Repeated pagination IDs are allowed.
  Stream<BackupDocument> listNewestFirst();

  Stream<List<int>> open(BackupDocument document);

  /// Consumes the ciphertext before resolving with a confirmed final identity.
  Future<BackupDocument> sendConfirmed(
    String name,
    Stream<List<int>> ciphertext,
  );
}

typedef BackupReader = Stream<List<int>> Function();

abstract interface class BackupLocalCopies {
  /// Publishes a uniquely named, encrypted pre-restore snapshot atomically,
  /// then returns a reader that reopens the published bytes.
  Future<BackupReader> writeAtomically(
    String filename,
    Stream<List<int>> ciphertext,
  );
}

enum BackupActionError {
  operationInProgress,
  remoteConflict,
  unknownSnapshot,
  dirtyTree,
  localRevisionChanged,
  verificationFailed,
  generationLimit,
}

final class BackupActionException implements Exception {
  const BackupActionException(this.code, {this.history, this.revision});

  final BackupActionError code;
  final BackupHistory? history;
  final int? revision;

  @override
  String toString() => 'BackupActionException(${code.name})';
}

final class BackupHistory {
  BackupHistory._(
    List<BackupSnapshot> versions,
    this.graph,
    this.skipped,
    List<BackupTrashEntry> trash,
  ) : versions = List.unmodifiable(versions),
      trash = List.unmodifiable(trash);

  /// Authenticated, schema-valid snapshots in descending server order.
  final List<BackupSnapshot> versions;
  final BackupGraph graph;
  final int skipped;
  final List<BackupTrashEntry> trash;
}

typedef BackupSaveResult = ({BackupSnapshot snapshot, bool markedClean});
typedef BackupLoadResult = ({BackupSnapshot snapshot, int skipped});

/// Manual operations over one bound chat and a caller-owned unlocked vault.
/// The keyed codec must run off the UI isolate. The transport and local copy
/// adapters own document staging, durable publication and provider permissions.
final class BackupService {
  BackupService({
    required BackupCatalog catalog,
    required BackupTransport transport,
    required BackupLocalCopies localCopies,
    required Sodium sodium,
    required TvlCodec codec,
    required SecureKey masterKey,
    required this.vault,
    required this.chat,
    required this.device,
    this.vaultDisplay,
    DateTime Function()? now,
  }) : _catalog = catalog,
       _transport = transport,
       _localCopies = localCopies,
       _sodium = sodium,
       _codec = codec,
       _masterKey = masterKey,
       _now = now ?? DateTime.now;

  static const _maxGeneration = 0x7fffffffffffffff;

  final BackupCatalog _catalog;
  final BackupTransport _transport;
  final BackupLocalCopies _localCopies;
  final Sodium _sodium;
  final TvlCodec _codec;
  final SecureKey _masterKey;
  final DateTime Function() _now;
  final String vault;
  final String chat;
  final String device;
  final ({String name, String icon})? vaultDisplay;
  bool _mutating = false;

  /// Checks a single envelope without opening a catalog or exposing plaintext.
  static Future<bool> isCompatibleSnapshot(
    Stream<List<int>> source, {
    required TvlCodec codec,
    required SecureKey masterKey,
    required String vault,
    required String chat,
  }) async {
    try {
      await readAuthenticatedSnapshot(
        source,
        codec: codec,
        masterKey: masterKey,
        vault: vault,
        chat: chat,
      );
      return true;
    } on TvlException catch (error) {
      if (error.code == TvlErrorCode.ioFailure) rethrow;
      return false;
    }
  }

  Future<BackupHistory> history() => readHistory(
    transport: _transport,
    codec: _codec,
    sodium: _sodium,
    masterKey: _masterKey,
    vault: vault,
    chat: chat,
  );

  static Future<BackupHistory> readHistory({
    required BackupTransport transport,
    required TvlCodec codec,
    required Sodium sodium,
    required SecureKey masterKey,
    required String vault,
    required String chat,
  }) async {
    final (snapshots, skipped) = await _readSnapshots(
      transport,
      (source) => _decodeSnapshot(
        source,
        codec: codec,
        sodium: sodium,
        masterKey: masterKey,
        vault: vault,
        chat: chat,
      ),
    );
    final versions = snapshots
        .where((snapshot) => !snapshot.trashOnly)
        .toList();
    return BackupHistory._(
      versions,
      BackupGraph(versions, vault: vault, chat: chat),
      skipped,
      BackupTrashEntry.merge(snapshots.expand((snapshot) => snapshot.trash)),
    );
  }

  static Future<(List<BackupSnapshot>, int)> _readSnapshots(
    BackupTransport transport,
    Future<_DecodedBackup> Function(Stream<List<int>>) decode,
  ) async {
    final seenDocuments = <String>{};
    final snapshots = <String, _DecodedBackup>{};
    var skipped = 0;
    await for (final document in transport.listNewestFirst()) {
      if (!document.name.toLowerCase().endsWith('.tvlb') ||
          !seenDocuments.add(document.id)) {
        continue;
      }
      final _DecodedBackup decoded;
      try {
        decoded = await decode(transport.open(document));
      } on TvlException catch (error) {
        if (error.code == TvlErrorCode.ioFailure) rethrow;
        skipped++;
        continue;
      }
      final earlier = snapshots[decoded.snapshot.id];
      if (earlier == null) {
        snapshots[decoded.snapshot.id] = decoded;
      } else if (earlier.fingerprint != decoded.fingerprint) {
        throw const BackupActionException(BackupActionError.remoteConflict);
      }
    }
    return (
      snapshots.values.map((decoded) => decoded.snapshot).toList(),
      skipped,
    );
  }

  /// Publishes only locally known winning revisions absent from Telegram.
  /// Remote folder versions remain subject to the manual conflict workflow.
  Future<bool> syncTrash() => _mutate(() async {
    final (snapshots, _) = await _readSnapshots(_transport, _decode);
    final remote = {
      for (final entry in BackupTrashEntry.merge(
        snapshots.expand((snapshot) => snapshot.trash),
      ))
        entry.fileId: entry,
    };
    final local = await _catalog.readTrash();
    final merged = BackupTrashEntry.merge([...remote.values, ...local]);
    final pending = merged.where((entry) {
      final existing = remote[entry.fileId];
      return existing == null || !existing.sameState(entry);
    }).toList();
    if (pending.isNotEmpty) {
      final update = _snapshot(null, 1, const [], trashDelta: pending);
      await _publish(update);
    }
    return _catalog.mergeTrash(remote.values.toList());
  });

  /// Tests explicit conflict consent against the current set of heads. The
  /// caller may retry after displaying the latest heads to obtain a decision.
  Future<BackupSaveResult> save({Set<String>? acceptedHeads}) => _mutate(
    () async {
      final tree = await _catalog.readTree();
      final remote = await history();
      final heads = remote.graph.heads;
      final headIds = heads.map((snapshot) => snapshot.id).toSet();
      final matchesBaseline = heads.isEmpty
          ? tree.remoteBaselineId == null
          : heads.length == 1 && heads.single.id == tree.remoteBaselineId;
      if (!matchesBaseline && !_matchesHeads(acceptedHeads, headIds)) {
        throw BackupActionException(
          BackupActionError.remoteConflict,
          history: remote,
        );
      }
      final maxGeneration = heads.isEmpty ? 0 : heads.first.generation;
      if (maxGeneration == _maxGeneration) {
        throw const BackupActionException(BackupActionError.generationLimit);
      }
      final snapshot = _snapshot(tree, maxGeneration + 1, heads);
      await _publish(snapshot);
      final marked = await _catalog.markSavedIfCurrent(tree.revision, snapshot);
      return (snapshot: snapshot, markedClean: marked);
    },
  );

  Future<void> _publish(BackupSnapshot snapshot) async {
    final expected = snapshot.encode();
    try {
      final confirmed = await _transport.sendConfirmed(
        '${snapshot.id}.tvlb',
        _encrypt(snapshot, expected),
      );
      await _verify(_transport.open(confirmed), expected);
    } finally {
      expected.fillRange(0, expected.length, 0);
    }
  }

  /// Uses the newest verified server document by default. When heads diverge,
  /// the caller must identify the exact snapshot chosen by the user.
  /// Confirmation of dirty changes is scoped to the revision shown to them.
  Future<BackupLoadResult> load({
    String? snapshotId,
    int? confirmedDirtyRevision,
  }) => _mutate(() async {
    final remote = await history();
    if (snapshotId == null && remote.graph.hasConflict) {
      throw BackupActionException(
        BackupActionError.remoteConflict,
        history: remote,
      );
    }
    final matching = remote.versions.where(
      (snapshot) => snapshotId == null || snapshot.id == snapshotId,
    );
    if (matching.isEmpty) {
      throw BackupActionException(
        BackupActionError.unknownSnapshot,
        history: remote,
      );
    }
    final selected = matching.first;
    final current = await _catalog.readTree();
    if (current.dirty && current.revision != confirmedDirtyRevision) {
      throw BackupActionException(
        BackupActionError.dirtyTree,
        revision: current.revision,
      );
    }
    final precaution = _snapshot(current, 1, const []);
    final expected = precaution.encode();
    try {
      final read = await _localCopies.writeAtomically(
        '${precaution.id}.tvlb',
        _encrypt(precaution, expected),
      );
      await _verify(read(), expected);
    } finally {
      expected.fillRange(0, expected.length, 0);
    }
    if (!await _catalog.restoreIfCurrent(current.revision, selected)) {
      throw const BackupActionException(BackupActionError.localRevisionChanged);
    }
    return (snapshot: selected, skipped: remote.skipped);
  });

  Future<T> _mutate<T>(Future<T> Function() work) async {
    if (_mutating) {
      throw const BackupActionException(BackupActionError.operationInProgress);
    }
    _mutating = true;
    try {
      return await work();
    } finally {
      _mutating = false;
    }
  }

  BackupSnapshot _snapshot(
    BackupTreeRevision? tree,
    int generation,
    List<BackupSnapshot> parents, {
    List<BackupTrashEntry>? trashDelta,
  }) {
    final id = _sodium.randombytes
        .buf(16)
        .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
        .join();
    final time = DateTime.fromMillisecondsSinceEpoch(
      _now().millisecondsSinceEpoch,
      isUtc: true,
    );
    return BackupSnapshot(
      id: id,
      vault: vault,
      chat: chat,
      device: device,
      created: time,
      generation: generation,
      parents: parents.map((snapshot) => snapshot.id).toList(),
      folders: tree?.folders ?? const [],
      topics: tree?.topics ?? const [],
      files: tree?.files ?? const [],
      vaultDisplay: tree == null ? null : vaultDisplay,
      trashOnly: trashDelta != null,
      trash:
          trashDelta ??
          BackupTrashEntry.merge([
            ...tree!.trash,
            for (final parent in parents) ...parent.trash,
          ]),
    );
  }

  Stream<Uint8List> _encrypt(BackupSnapshot snapshot, Uint8List clear) =>
      _codec.encode(
        Stream.value(clear),
        masterKey: _masterKey,
        kind: TvlKind.backup,
        objectId: Uint8List.fromList([
          for (var offset = 0; offset < 32; offset += 2)
            int.parse(snapshot.id.substring(offset, offset + 2), radix: 16),
        ]),
      );

  Future<void> _verify(Stream<List<int>> source, Uint8List expected) async {
    try {
      final verified = await _decode(source);
      if (verified.fingerprint == _fingerprint(_sodium, expected)) return;
    } on TvlException catch (error) {
      if (error.code == TvlErrorCode.ioFailure) rethrow;
    }
    throw const BackupActionException(BackupActionError.verificationFailed);
  }

  Future<_DecodedBackup> _decode(Stream<List<int>> source) => _decodeSnapshot(
    source,
    codec: _codec,
    sodium: _sodium,
    masterKey: _masterKey,
    vault: vault,
    chat: chat,
  );

  static Future<_DecodedBackup> _decodeSnapshot(
    Stream<List<int>> source, {
    required TvlCodec codec,
    required Sodium sodium,
    required SecureKey masterKey,
    required String vault,
    required String chat,
  }) async {
    late final String fingerprint;
    final snapshot = await readAuthenticatedSnapshot(
      source,
      codec: codec,
      masterKey: masterKey,
      vault: vault,
      chat: chat,
      onVerified: (clear) => fingerprint = _fingerprint(sodium, clear),
    );
    return (snapshot: snapshot, fingerprint: fingerprint);
  }

  static Future<BackupSnapshot> readAuthenticatedSnapshot(
    Stream<List<int>> source, {
    required TvlCodec codec,
    required SecureKey masterKey,
    required String vault,
    required String chat,
    void Function(Uint8List)? onVerified,
  }) async {
    TvlHeader? header;
    final chunks = BytesBuilder();
    try {
      await for (final chunk in codec.decode(
        source,
        masterKey: masterKey,
        expectedKind: TvlKind.backup,
        onAuthenticatedHeader: (value) => header = value,
      )) {
        chunks.add(chunk);
      }
      final clear = chunks.takeBytes();
      try {
        if (header == null) {
          throw const TvlException(
            TvlErrorCode.invalidFormat,
            'Missing snapshot header',
          );
        }
        final snapshot = BackupSnapshot.decode(
          clear,
          header!,
          expectedVault: vault,
          expectedChat: chat,
        );
        onVerified?.call(clear);
        return snapshot;
      } finally {
        clear.fillRange(0, clear.length, 0);
      }
    } finally {
      if (chunks.isNotEmpty) {
        final partial = chunks.takeBytes();
        partial.fillRange(0, partial.length, 0);
      }
    }
  }

  static String _fingerprint(Sodium sodium, Uint8List bytes) =>
      base64Encode(sodium.crypto.genericHash(message: bytes, outLen: 32));

  static bool _matchesHeads(Set<String>? accepted, Set<String> observed) =>
      accepted != null &&
      accepted.length == observed.length &&
      accepted.containsAll(observed);
}

typedef _DecodedBackup = ({BackupSnapshot snapshot, String fingerprint});
