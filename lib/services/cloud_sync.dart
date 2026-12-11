import 'dart:io';
import 'dart:typed_data';

import 'package:path_provider/path_provider.dart';
import 'package:sodium/sodium_sumo.dart';
import 'package:tvl_core/tvl_core.dart';

import 'cloud_metadata.dart';
import 'cloud_tree.dart';
import 'storage_transport.dart';

/// Synchronizes one unlocked vault. The encrypted topic remains authoritative,
/// and recovery runs the same refresh starting with an empty tree.
final class CloudSync {
  CloudSync(
    StorageTransport? storage,
    this.topic,
    this._codec, {
    Future<Directory> Function() directory = getTemporaryDirectory,
    this.catalog,
  }) : _directory = directory,
       _storage = storage,
       tree = catalog?.tree ?? CloudTree() {
    if (storage != null && storage is! CloudMetadataHistory ||
        topic.scope.chatId != _codec.chatId ||
        topic.topicId != _codec.topicId) {
      throw ArgumentError('Invalid cloud metadata source');
    }
  }

  StorageTransport? _storage;

  void bindStorage(StorageTransport? storage) {
    if (storage != null && storage is! CloudMetadataHistory) {
      throw ArgumentError('Invalid cloud metadata source');
    }
    _storage = storage;
  }

  StorageTransport get storage =>
      _storage ??
      (throw const StorageTransportException(
        StorageTransportProblem.unavailable,
      ));
  final StorageTopicRef topic;
  final CloudMetadataCodec _codec;
  final Future<Directory> Function() _directory;
  final CloudCatalog? catalog;
  final CloudTree tree;
  final _messageIds = <int>{};
  final _requiredMessages = <int>{};
  CloudVaultProfile? _lastAuthenticatedProfile;

  Iterable<int> get messageIds => catalog?.metadataMessageIds ?? _messageIds;
  bool containsMessage(int id) =>
      catalog?.containsMetadataMessage(id) ?? _messageIds.contains(id);
  CloudVaultProfile? get lastAuthenticatedProfile =>
      catalog?.lastAuthenticatedProfile ?? _lastAuthenticatedProfile;
  Future<Set<int>> Function(SecureKey, Set<int>)? archiveCoverage;
  bool Function(int)? isArchived;

  Iterable<int> get missingDependencies =>
      catalog?.missingMetadataDependencies ??
      _requiredMessages.where((id) => !_messageIds.contains(id));
  Future<void> _current = Future<void>.value();

  Future<void> refresh(SecureKey master, {bool rebuild = false}) =>
      _serialize(() => _refresh(master, rebuild: rebuild));

  /// The caller retains [operationId] when retrying an unconfirmed publish.
  Future<void> publish(
    SecureKey master,
    String operationId,
    List<CloudEdit> edits, {
    CloudProfileEdit? profile,
    bool recovered = false,
    List<CloudPayloadRetirement> retiredPayloads = const [],
  }) => _serialize(() async {
    await _refresh(master);
    final db = catalog?.database;
    db?.execute(
      'CREATE TABLE IF NOT EXISTS cloud_metadata_sends ('
      'operation TEXT PRIMARY KEY, size INTEGER NOT NULL, pending INTEGER)',
    );
    final prior = db?.select(
      'SELECT size, pending FROM cloud_metadata_sends WHERE operation = ?',
      [operationId],
    ).firstOrNull;
    if (!tree.hasOperation(operationId) && prior != null) {
      if (prior['pending'] case final int id) {
        try {
          await storage.confirmSend((
            topic: topic,
            temporaryMessageId: id,
            fileName: '$operationId.tvli',
            size: prior['size'] as int,
          ));
        } on StorageTransportException catch (error) {
          if (error.problem != StorageTransportProblem.notFound &&
              error.problem != StorageTransportProblem.outcomeUnknown)
            rethrow;
        }
        await _refresh(master);
      }
      // An incomplete history cannot authorize redispatch.
      if (!tree.hasOperation(operationId)) throw _unconfirmed;
    }
    if (!tree.hasOperation(operationId)) {
      final bytes = _codec.encode(
        master,
        operationId,
        edits,
        profile: profile,
        recovered: recovered,
        retiredPayloads: retiredPayloads,
      );
      final root = await _directory();
      await root.create(recursive: true);
      final staging = db == null
          ? await root.createTemp('tevelum-cloud-')
          : _outgoingDirectory(root);
      var keepForConfirmation = false;
      final file = File.fromUri(staging.uri.resolve('$operationId.tvli'));
      try {
        await staging.create(recursive: true);
        await file.writeAsBytes(bytes, flush: true);
        db?.execute(
          'INSERT INTO cloud_metadata_sends(operation, size) VALUES(?, ?)',
          [operationId, bytes.length],
        );
        keepForConfirmation = db != null;
        StorageSendReceipt? receipt;
        try {
          receipt = await storage.sendDocument(topic, file);
          final pending = receipt.pending;
          if (pending != null) {
            db?.execute(
              'UPDATE cloud_metadata_sends SET pending = ? WHERE operation = ?',
              [pending.temporaryMessageId, operationId],
            );
          }
          final sent = await receipt.confirmed;
          if (sent.ref.topic != topic ||
              sent.ref.messageId <= 0 ||
              sent.name != file.uri.pathSegments.last ||
              sent.size != bytes.length)
            throw _unconfirmed;
        } on StorageTransportException catch (error) {
          if (error.rejectedBeforeAcceptance ||
              receipt == null &&
                  (error.problem == StorageTransportProblem.forbidden ||
                      error.problem == StorageTransportProblem.outOfScope ||
                      error.problem ==
                          StorageTransportProblem.invalidDocument ||
                      error.problem ==
                          StorageTransportProblem.premiumRequired)) {
            keepForConfirmation = false;
            db?.execute(
              'DELETE FROM cloud_metadata_sends WHERE operation = ?',
              [operationId],
            );
          }
          rethrow;
        }
      } finally {
        if (db == null) {
          await staging.delete(recursive: true);
        } else if (!keepForConfirmation && await file.exists()) {
          await file.delete();
        }
      }
      await _refresh(master);
    }

    if (!tree.hasOperation(operationId)) throw _unconfirmed;
    if (db != null) {
      await _clearConfirmedSends();
    }
    if (tree.hasConflict(operationId)) {
      throw const TvlException(TvlErrorCode.conflict, 'Cloud entries changed');
    }
  });

  Directory _outgoingDirectory(Directory root) => Directory.fromUri(
    root.uri.resolve(
      'tevelum-cloud-pending/${topic.scope.accountId}-${topic.scope.chatId}-${topic.topicId}/',
    ),
  );

  Future<void> _clearConfirmedSends() async {
    final db = catalog?.database;
    if (db == null ||
        db
            .select(
              "SELECT name FROM sqlite_schema WHERE name = 'cloud_metadata_sends'",
            )
            .isEmpty)
      return;
    final pending = db.select(
      'SELECT s.operation FROM cloud_metadata_sends s '
      'JOIN cloud_operations o ON s.operation = o.id LIMIT 64',
    );
    if (pending.isEmpty) return;
    final directory = _outgoingDirectory(await _directory());
    for (final row in pending) {
      final id = row['operation'] as String;
      if (!CloudMetadataCodec.isId(id)) throw _invalidHistory;
      final staged = File.fromUri(directory.uri.resolve('$id.tvli'));
      try {
        if (await staged.exists()) await staged.delete();
        db.execute('DELETE FROM cloud_metadata_sends WHERE operation = ?', [
          id,
        ]);
      } on FileSystemException {
        // Keep the reference so a later sync can reclaim this ciphertext.
      }
    }
  }

  Future<void> _serialize(Future<void> Function() action) {
    final run = _current.then((_) => action());
    _current = run.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return run;
  }

  /// Checks cached revisions against Telegram without re-downloading them.
  /// A list omission alone never proves deletion.
  Future<void> verifyHistory(
    SecureKey master, {
    int? suspect,
  }) => _serialize(() async {
    final transport = storage;
    final missing = <int>{};
    Future<void> check(int id) async {
      if (isArchived?.call(id) != true && await _verifyMissing(transport, id)) {
        missing.add(id);
      }
    }

    if (suspect != null) {
      if (catalog?.containsMetadataMessage(suspect, topicId: topic.topicId) ??
          _messageIds.contains(suspect))
        await check(suspect);
      await _requireArchiveCoverage(master, missing);
      return;
    }
    final history = transport as CloudMetadataHistory;
    var upper = tree.lastMessageId + 1;
    int? before;
    do {
      final page = await history.listMetadata(topic, before: before);
      final ids = _validatePage(page, before);
      final cursor = page.next;
      final lower = cursor ?? 1;
      final candidates =
          catalog?.metadataIdsBetween(lower, upper, topicId: topic.topicId) ??
          _messageIds.where((id) => id >= lower && id < upper);
      for (final id in candidates) {
        if (!ids.contains(id)) await check(id);
        if (missing.length == 128) {
          await _requireArchiveCoverage(master, missing);
          missing.clear();
        }
      }
      if (lower < upper) upper = lower;
      before = cursor;
    } while (before != null);
    await _requireArchiveCoverage(master, missing);
  });

  Future<void> _requireArchiveCoverage(
    SecureKey master,
    Set<int> missing,
  ) async {
    if (missing.isEmpty) return;
    final archived =
        await archiveCoverage?.call(master, missing) ?? const <int>{};
    for (final id in missing) {
      if (!archived.contains(id)) throw CloudMetadataMissing(id);
    }
  }

  Future<bool> _verifyMissing(StorageTransport transport, int id) async {
    try {
      await transport.inspectDocument((topic: topic, messageId: id));
    } on StorageTransportException catch (error) {
      if (error.problem == StorageTransportProblem.notFound) {
        return true;
      }
      rethrow;
    }
    throw const StorageTransportException(StorageTransportProblem.unavailable);
  }

  Set<int> _validatePage(StoragePage<StorageDocument, int> page, int? before) {
    final cursor = page.next;
    if (page.items.length > 50 ||
        cursor != null && (cursor <= 0 || before != null && cursor >= before)) {
      throw _invalidHistory;
    }
    final ids = <int>{};
    for (final candidate in page.items) {
      final id = candidate.ref.messageId;
      if (candidate.ref.topic != topic ||
          id <= 0 ||
          before != null && id >= before ||
          cursor != null && id < cursor ||
          !ids.add(id)) {
        throw _invalidHistory;
      }
    }
    return ids;
  }

  Future<void> _refresh(SecureKey master, {bool rebuild = false}) async {
    final transport = storage;
    final history = transport as CloudMetadataHistory;
    final previous = rebuild ? 0 : tree.lastMessageId;
    final persistent = catalog;
    final database = persistent?.database;
    final changes = <CloudChange>[];
    final count = await _downloadDelta(
      transport,
      history,
      master,
      previous,
      changes,
      persistent,
    );
    if (database != null && (count > 0 || rebuild)) {
      persistent!.transaction(() {
        if (rebuild) persistent.resetMetadata();
        var after = previous;
        while (true) {
          final page = database.select(
            'SELECT id, operation, envelope FROM cloud_delta '
            'WHERE id > ? ORDER BY id LIMIT 32',
            [after],
          );
          if (page.isEmpty) break;
          for (final row in page) {
            final id = row['id'] as int;
            final envelope = row['envelope'] as Uint8List;
            final change = _codec.decode(
              master,
              row['operation'] as String,
              id,
              envelope,
            );
            tree.apply(change);
            persistent.rememberMetadataMessage(
              change,
              ciphertextDigest: _codec.ciphertextDigest(envelope),
              topicId: topic.topicId,
            );
            after = id;
          }
        }
      });
      await _clearConfirmedSends();
    } else {
      changes.sort((left, right) => left.messageId.compareTo(right.messageId));
      for (final change in changes) {
        tree.apply(change);
        _messageIds.add(change.messageId);
        if (change.profile case final profile?) {
          _lastAuthenticatedProfile = profile.value;
        }
        if (change.recovered && tree.profileRevision == change.messageId) {
          _requiredMessages.clear();
          continue;
        }
        if (change.profile?.expected case final expected?) {
          _requiredMessages.add(expected);
        }
        for (final edit in change.edits) {
          if (edit.expected case final expected?)
            _requiredMessages.add(expected);
        }
      }
    }
  }

  Future<int> _downloadDelta(
    StorageTransport transport,
    CloudMetadataHistory history,
    SecureKey master,
    int previous,
    List<CloudChange> changes,
    CloudCatalog? persistent,
  ) async {
    final database = persistent?.database;
    database?.execute(
      'CREATE TEMP TABLE IF NOT EXISTS cloud_delta ('
      'id INTEGER PRIMARY KEY, operation TEXT NOT NULL, envelope BLOB NOT NULL)',
    );
    database?.execute('DELETE FROM cloud_delta');
    int? before;
    var count = 0;
    var upper = previous + 1;
    final missing = <int>{};
    do {
      final page = await history.listMetadata(topic, before: before);
      final ids = _validatePage(page, before);
      final lower = page.next ?? 1;
      if (persistent != null && previous > 0 && lower < upper) {
        for (final id in persistent.metadataIdsBetween(
          lower,
          upper,
          topicId: topic.topicId,
        )) {
          if (!ids.contains(id) &&
              isArchived?.call(id) != true &&
              await _verifyMissing(transport, id)) {
            missing.add(id);
            if (missing.length == 128) {
              await _requireArchiveCoverage(master, missing);
              missing.clear();
            }
          }
        }
        upper = lower;
      }
      for (final candidate in page.items) {
        final id = candidate.ref.messageId;
        if (id <= previous) continue;
        final operation = CloudMetadataCodec.operationFromFilename(
          candidate.name,
        );
        if (operation == null) throw _invalidHistory;
        final file = await downloadStorageDocument(
          transport,
          candidate.ref,
          maxBytes: CloudMetadataCodec.maxBytes,
        );
        try {
          final input = await file.open();
          try {
            final envelope = await input.read(CloudMetadataCodec.maxBytes + 1);
            if (database == null) {
              changes.add(_codec.decode(master, operation, id, envelope));
            } else {
              database.execute('INSERT INTO cloud_delta VALUES (?, ?, ?)', [
                id,
                operation,
                envelope,
              ]);
            }
            count++;
          } finally {
            await input.close();
          }
        } finally {
          await transport.releaseDownloadedDocument(candidate.ref);
        }
      }
      before = page.next;
    } while (before != null && before > previous);
    await _requireArchiveCoverage(master, missing);
    return count;
  }

  void close() => catalog?.close();

  static const _unconfirmed = StorageTransportException(
    StorageTransportProblem.outcomeUnknown,
  );

  static const _invalidHistory = StorageTransportException(
    StorageTransportProblem.malformedResponse,
  );
}

/// A previously authenticated metadata message was independently confirmed gone.
final class CloudMetadataMissing implements Exception {
  const CloudMetadataMissing(this.messageId);

  final int messageId;
}
