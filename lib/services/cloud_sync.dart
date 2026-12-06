import 'dart:io';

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
    this._storage,
    this.topic,
    this._codec, {
    Future<Directory> Function() directory = getTemporaryDirectory,
  }) : _directory = directory {
    if (_storage is! CloudMetadataHistory ||
        topic.scope.chatId != _codec.chatId ||
        topic.topicId != _codec.topicId) {
      throw ArgumentError('Invalid cloud metadata source');
    }
  }

  final StorageTransport _storage;
  final StorageTopicRef topic;
  final CloudMetadataCodec _codec;
  final Future<Directory> Function() _directory;
  final tree = CloudTree();
  final messageIds = <int>{};
  final _requiredMessages = <int>{};
  CloudVaultProfile? lastAuthenticatedProfile;
  Future<void> Function(SecureKey key)? rememberMessages;

  Iterable<int> get missingDependencies =>
      _requiredMessages.where((id) => !messageIds.contains(id));
  Future<void> _current = Future<void>.value();

  Future<void> refresh(SecureKey master) => _serialize(() => _refresh(master));

  /// The caller retains [operationId] when retrying an unconfirmed publish.
  Future<void> publish(
    SecureKey master,
    String operationId,
    List<CloudEdit> edits, {
    CloudProfileEdit? profile,
    bool recovered = false,
  }) => _serialize(() async {
    await _refresh(master);
    if (!tree.hasOperation(operationId)) {
      final bytes = _codec.encode(
        master,
        operationId,
        edits,
        profile: profile,
        recovered: recovered,
      );
      final root = await _directory();
      await root.create(recursive: true);
      final staging = await root.createTemp('tevelum-cloud-');
      try {
        final file = File.fromUri(staging.uri.resolve('$operationId.tvli'));
        await file.writeAsBytes(bytes, flush: true);
        final receipt = await _storage.sendDocument(topic, file);
        final sent = await receipt.confirmed;
        if (sent.ref.topic != topic ||
            sent.ref.messageId <= 0 ||
            sent.name != file.uri.pathSegments.last ||
            sent.size != bytes.length) {
          throw const StorageTransportException(
            StorageTransportProblem.outcomeUnknown,
          );
        }
      } finally {
        await staging.delete(recursive: true);
      }
      await _refresh(master);
    }

    if (!tree.hasOperation(operationId)) {
      throw const StorageTransportException(
        StorageTransportProblem.outcomeUnknown,
      );
    }
    if (tree.conflicts.contains(operationId)) {
      throw const TvlException(TvlErrorCode.conflict, 'Cloud entries changed');
    }
  });

  Future<void> _serialize(Future<void> Function() action) {
    final run = _current.then((_) => action());
    _current = run.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return run;
  }

  Future<void> _refresh(SecureKey master) async {
    final history = _storage as CloudMetadataHistory;
    final previous = tree.lastMessageId;
    int? before;
    final changes = <CloudChange>[];
    final seenMessages = <int>{};
    do {
      final page = await history.listMetadata(topic, before: before);
      final cursor = page.next;
      if (page.items.length > 50 ||
          cursor != null &&
              (cursor <= 0 || before != null && cursor >= before)) {
        throw _invalidHistory;
      }
      for (final candidate in page.items) {
        final id = candidate.ref.messageId;
        if (candidate.ref.topic != topic ||
            id <= 0 ||
            before != null && id >= before ||
            cursor != null && id < cursor ||
            !seenMessages.add(id)) {
          throw _invalidHistory;
        }
        if (id <= previous) continue;
        final operation = CloudMetadataCodec.operationFromFilename(
          candidate.name,
        );
        if (operation == null) throw _invalidHistory;
        final file = await downloadStorageDocument(
          _storage,
          candidate.ref,
          maxBytes: CloudMetadataCodec.maxBytes,
        );
        try {
          final input = await file.open();
          try {
            final envelope = await input.read(CloudMetadataCodec.maxBytes + 1);
            changes.add(_codec.decode(master, operation, id, envelope));
          } finally {
            await input.close();
          }
        } finally {
          await _storage.releaseDownloadedDocument(candidate.ref);
        }
      }
      before = cursor;
    } while (before != null && before > previous);

    changes.sort((left, right) => left.messageId.compareTo(right.messageId));
    for (final change in changes) {
      tree.apply(change);
      messageIds.add(change.messageId);
      if (change.profile case final profile?) {
        lastAuthenticatedProfile = profile.value;
      }
      if (change.recovered && tree.profileRevision == change.messageId) {
        _requiredMessages.clear();
        continue;
      }
      if (change.profile?.expected case final expected?) {
        _requiredMessages.add(expected);
      }
      for (final edit in change.edits) {
        if (edit.expected case final expected?) _requiredMessages.add(expected);
      }
    }
    if (changes.isNotEmpty) await rememberMessages?.call(master);
  }

  static const _invalidHistory = StorageTransportException(
    StorageTransportProblem.malformedResponse,
  );
}
