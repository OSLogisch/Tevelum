import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'package:tvl_core/tvl_core.dart';

import '../adapters/platform/document_sources.dart';
import '../adapters/telegram/tdlib_backup_transport.dart';
import '../adapters/telegram/tdlib_transfer_journal_store.dart';
import 'backup_service.dart';
import 'encrypted_local_payload.dart';
import 'forum_folders.dart';
import 'local_catalog.dart';
import 'local_vault.dart';
import 'remote_transfer_journal.dart';
import 'storage_transport.dart';
import 'telegram_upload_jobs.dart';
import 'upload_coordinator.dart';

typedef _VerifiedSnapshot = ({
  StorageTopicRef topic,
  BackupDocument document,
  int message,
  int version,
  int cursor,
  int transferCursor,
  String? digest,
});

/// Folder metadata lives in General, the built-in root of an existing forum.
final class ForumFolderSession {
  ForumFolderSession(
    StorageTransport? storage,
    StorageScope scope,
    this.catalog,
    this.vault,
  ) : folders = ForumFolders(storage, scope);

  final ForumFolders folders;
  final LocalCatalog catalog;
  final LocalVault vault;
  StorageGroup? group;
  bool metadataReady = false;

  List<PendingForumChange> _pending = [];
  List<PendingForumTopic> _topics = [];
  List<PendingForumUpload> _uploads = [];
  List<PendingForumUpload> get pendingUploads => List.unmodifiable(_uploads);
  String? _activeUpload;
  DateTime? _retryAfter;
  bool get rateLimited => _retryAfter?.isAfter(DateTime.now()) == true;

  Future<void> delaySync(Duration duration) => _inQueue(() {
    final retry = DateTime.now().add(duration);
    final previous = _retryAfter;
    return _savePending(
      _pending,
      retryAfter: previous != null && previous.isAfter(retry)
          ? previous
          : retry,
    );
  });
  Map<int, int> _aliases = {};
  List<PendingForumTopic> get pendingTopics => List.unmodifiable(_topics);
  int resolveTopic(int id) => _aliases[id] ?? id;
  List<PendingForumChange> get pending => List.unmodifiable(_pending);
  Future<void> _queueTail = Future.value();
  ForumFolders? _preview;
  final _changes = StreamController<void>.broadcast();
  Stream<void> get changes => _changes.stream;
  void dispose() => unawaited(_changes.close());

  void _changed() {
    if (!_changes.isClosed) _changes.add(null);
  }

  ForumFolders get view => _preview ?? folders;
  bool get canQueue => catalog.isOpen && view.root != null;

  Future<void> loadLocal() async {
    final state = await catalog.readForumState(folders.scope);
    if (state != null) folders.loadState(state);
    if (await catalog.readForumPending(folders.scope) case final stored?) {
      final decoded = jsonDecode(stored);
      final (entries, topics, aliases, uploads, retryAt) = switch (decoded) {
        [1, List entries] => (entries, const [], const [], const [], null),
        [2, List entries, List topics, List aliases] => (
          entries,
          topics,
          aliases,
          const [],
          null,
        ),
        [3, List entries, List topics, List aliases, List uploads] => (
          entries,
          topics,
          aliases,
          uploads,
          null,
        ),
        [
          3,
          List entries,
          List topics,
          List aliases,
          List uploads,
          int? retryAt,
        ] =>
          (entries, topics, aliases, uploads, retryAt),
        _ => throw const FormatException('Unsupported queue format'),
      };
      _uploads = uploads.map(PendingForumUpload.parse).toList();
      _retryAfter = retryAt == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(retryAt);
      _pending = [
        for (final row in entries)
          if (row case [String status, final batch])
            (
              batch: ForumChangeBatch.parse(
                batch,
                folders.scope.chatId,
                local: true,
              ),
              status: ForumChangeStatus.values.byName(status),
            )
          else
            throw const FormatException('Invalid pending change'),
      ];
      _topics = [
        for (final row in topics)
          if (row
              case [
                int id,
                String? marker,
                String? previous,
                String name,
                int? confirmed,
                String status,
              ]
              when id != 0 &&
                  ForumFolderRecord.validName(name) &&
                  (marker == null &&
                          id > forumRootTopicId &&
                          previous != null ||
                      marker != null &&
                          id < 0 &&
                          marker.startsWith(forumPendingTopicPrefix)))
            (
              id: id,
              marker: marker,
              previous: previous,
              name: name,
              confirmed: confirmed,
              status: ForumChangeStatus.values.byName(status),
            )
          else
            throw const FormatException('Invalid pending topic'),
      ];
      final decodedAliases = <int, int>{};
      for (final row in aliases) {
        if (row case [int temporary, int confirmed]
            when temporary < 0 &&
                confirmed > 1 &&
                !decodedAliases.containsKey(temporary)) {
          decodedAliases[temporary] = confirmed;
        } else {
          throw const FormatException('Invalid topic alias');
        }
      }
      _aliases = decodedAliases;
    }
    _updatePreview();
  }

  void _updatePreview() {
    if (_pending.isEmpty && _topics.isEmpty) {
      _preview = null;
      _changed();
      return;
    }
    final projected = folders.preview();
    for (final topic in _topics) {
      if (topic.status == ForumChangeStatus.conflict) continue;
      if (topic.marker != null || projected.topic(topic.id) != null) {
        projected.previewTopic(topic.id, topic.name);
      }
    }
    // The projected revision is only used in memory. It never enters a snapshot.
    var revision = 0x4000000000000000;
    for (final entry in _pending) {
      if (entry.status == ForumChangeStatus.conflict ||
          projected.batchAccepted(entry.batch.id) != null) {
        continue;
      }
      projected.applyBatch(++revision, entry.batch);
    }
    _preview = projected;
    _changed();
  }

  Future<void> _inQueue(Future<void> Function() operation) {
    final run = _queueTail.then((_) => operation());
    _queueTail = run.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return run;
  }

  Future<void> _savePending(
    List<PendingForumChange> value, {
    List<PendingForumTopic>? topics,
    Map<int, int>? aliases,
    List<PendingForumUpload>? uploads,
    DateTime? retryAfter,
  }) async {
    final nextTopics = topics ?? _topics;
    final nextAliases = aliases ?? _aliases;
    final nextUploads = uploads ?? _uploads;
    final nextRetry = retryAfter ?? _retryAfter;
    await catalog.writeForumPending(
      folders.scope,
      jsonEncode([
        3,
        [
          for (final entry in value)
            [entry.status.name, entry.batch.encode(folders.scope.chatId)],
        ],
        [
          for (final topic in nextTopics)
            [
              topic.id,
              topic.marker,
              topic.previous,
              topic.name,
              topic.confirmed,
              topic.status.name,
            ],
        ],
        [
          for (final entry in nextAliases.entries) [entry.key, entry.value],
        ],
        [for (final upload in nextUploads) upload.encode()],
        nextRetry?.millisecondsSinceEpoch,
      ]),
    );
    _pending = value;
    _topics = nextTopics;
    _aliases = nextAliases;
    _uploads = nextUploads;
    _retryAfter = nextRetry;
    _updatePreview();
  }

  Future<EncryptedLocalPayload> _uploadPayload(String id, int size) async {
    final root = await vault.directory();
    final separator = Platform.pathSeparator;
    return EncryptedLocalPayload(
      File('${root.path}${separator}offline-uploads-v1$separator$id.tvlf'),
      id,
      size,
    );
  }

  Future<void> queueUpload({
    required int topic,
    required String? parent,
    required DocumentSource source,
    required int fragmentBytes,
  }) async {
    TvlManifest.checkName(source.name);
    if (!canQueue ||
        view.topic(topic) == null ||
        view.isSystemTopic(topic) ||
        view.isFolderHidden(topic, parent)) {
      throw const StorageTransportException(StorageTransportProblem.outOfScope);
    }
    final id = await catalog.newFolderId();
    final payload = await _uploadPayload(id, source.size);
    await catalog.retainPayload(payload, source);
    // A failed acknowledgement of the queue transaction can hide a commit.
    // Retain the encrypted source until its durable state is known.
    await _inQueue(() async {
      final destination = resolveTopic(topic);
      if (view.topic(destination) == null ||
          view.isFolderHidden(destination, parent)) {
        throw const StorageTransportException(
          StorageTransportProblem.outOfScope,
        );
      }
      await _savePending(
        _pending,
        uploads: [
          ..._uploads,
          PendingForumUpload(
            id,
            destination,
            parent,
            source.name,
            source.size,
            fragmentBytes,
          ),
        ],
      );
    });
  }

  Future<void> replaceUploadSource(String id, DocumentSource source) =>
      _inQueue(() async {
        final upload = _uploads.where((item) => item.id == id).firstOrNull;
        if (upload == null ||
            _activeUpload == id ||
            upload.cancel ||
            upload.status != UploadResult.needsSource ||
            source.name != upload.name ||
            source.size != upload.size) {
          throw const TvlException(
            TvlErrorCode.conflict,
            'Select the original upload source',
          );
        }
        final payload = await _uploadPayload(id, source.size);
        await catalog.retainPayload(payload, source);
        await _replaceUpload(
          upload.state(started: upload.started, cancel: false, status: null),
        );
      });

  Future<void> updatePendingUpload(String id, {required bool cancel}) =>
      _inQueue(() async {
        final upload = _uploads.where((item) => item.id == id).firstOrNull;
        if (upload == null || _activeUpload == id) return;
        if (cancel && !upload.started) {
          await _savePending(
            _pending,
            uploads: _uploads.where((item) => item.id != id).toList(),
          );
          final payload = await _uploadPayload(id, upload.size);
          if (await payload.file.exists()) await payload.file.delete();
        } else {
          await _savePending(
            _pending,
            uploads: [
              for (final item in _uploads)
                if (item.id == id)
                  item.state(
                    started: item.started,
                    cancel: cancel,
                    status: null,
                  )
                else
                  item,
            ],
          );
        }
      });

  Future<void> drainUploads({required bool Function() cancelled}) async {
    if (!canWrite ||
        _activeUpload != null ||
        folders.storage is! StorageTopicHistory)
      return;
    final uploader = TelegramUploadJobs(
      vault,
      folders.storage,
      catalog: catalog,
    );
    bool locked() => !catalog.isOpen || cancelled();
    for (final candidate in [..._uploads]) {
      if (locked()) return;
      PendingForumUpload? work;
      final payload = await _uploadPayload(candidate.id, candidate.size);
      final exists = await payload.file.exists();
      await _inQueue(() async {
        if (_activeUpload != null || locked()) return;
        for (final item in _uploads) {
          if (item.id != candidate.id) continue;
          final topic = resolveTopic(item.topic);
          if (topic < 0 ||
              item.status == UploadResult.conflict ||
              item.status == UploadResult.needsSource)
            return;
          if (!item.cancel &&
              (!exists ||
                  folders.topic(topic) == null ||
                  folders.isFolderHidden(topic, item.parent) ||
                  folders.isSystemTopic(topic))) {
            final status = exists
                ? UploadResult.conflict
                : UploadResult.needsSource;
            await _replaceUpload(
              item.state(
                started: item.started,
                cancel: item.cancel,
                status: status,
              ),
            );
            return;
          }
          work = item.state(started: true, cancel: item.cancel, status: null);
          await _replaceUpload(work!);
          _activeUpload = item.id;
        }
      });
      final upload = work;
      if (upload == null) continue;
      try {
        final topic = resolveTopic(upload.topic);
        if (locked()) return;
        final result = await uploader.runStaged(
          topic: (scope: folders.scope, topicId: topic),
          payload: payload,
          name: upload.name,
          fragmentBytes: upload.fragmentBytes,
          folder: upload.parent,
          shouldPause: locked,
          cancel: upload.cancel,
          placeFolder: (id, parent) async {
            if (locked() || folders.isFolderHidden(topic, parent)) {
              throw const StorageTransportException(
                StorageTransportProblem.outOfScope,
              );
            }
            if (folders.fileParent(topic, id) != parent) {
              await publish(ForumFolderRecord.file(topic, id, parent));
            }
          },
        );
        if (!catalog.isOpen) return;
        await _inQueue(() async {
          if (result.status == UploadResult.done ||
              result.status == UploadResult.cancelled) {
            await _savePending(
              _pending,
              uploads: _uploads.where((item) => item.id != upload.id).toList(),
            );
            if (await payload.file.exists()) await payload.file.delete();
          } else {
            await _replaceUpload(
              upload.state(
                started: true,
                cancel: upload.cancel,
                status: result.status,
              ),
            );
          }
        });
        if (result.status == UploadResult.waitingRetry ||
            result.status == UploadResult.paused)
          return;
      } finally {
        _activeUpload = null;
      }
    }
  }

  Future<void> _replaceUpload(PendingForumUpload replacement) => _savePending(
    _pending,
    uploads: [
      for (final item in _uploads)
        if (item.id == replacement.id) replacement else item,
    ],
  );

  Future<void> queueTopic({
    int? id,
    required String name,
  }) => _inQueue(() async {
    if (!canQueue ||
        !ForumFolderRecord.validName(name) ||
        name == forumSnapshotTopicName ||
        name.startsWith(forumPendingTopicPrefix)) {
      throw const TvlException(TvlErrorCode.conflict, 'Invalid topic name');
    }
    final active = id == null ? null : view.topic(id);
    if (id != null &&
        (active == null || view.isSystemTopic(id) || view.isTopicTrashed(id))) {
      throw const TvlException(TvlErrorCode.conflict, 'Topic unavailable');
    }
    if (active?.name == name) return;
    if (view.mainFolders.any(
      (topic) =>
          topic.ref.topicId != id &&
          topic.name.toLowerCase() == name.toLowerCase(),
    )) {
      throw const TvlException(TvlErrorCode.conflict, 'Topic name exists');
    }
    final next = [..._topics];
    final index = next.indexWhere((topic) => topic.id == id);
    if (index >= 0) {
      final topic = next[index];
      if (topic.status != ForumChangeStatus.queued) {
        throw const StorageTransportException(
          StorageTransportProblem.outcomeUnknown,
        );
      }
      next[index] = (
        id: topic.id,
        marker: topic.marker,
        previous: topic.previous,
        name: name,
        confirmed: topic.confirmed,
        status: topic.status,
      );
    } else {
      final random = await catalog.newFolderId();
      final temporary = -(1 + int.parse(random.substring(0, 7), radix: 16));
      if (id == null &&
          (_aliases.containsKey(temporary) || view.topic(temporary) != null)) {
        throw const TvlException(
          TvlErrorCode.conflict,
          'Temporary topic ID collision',
        );
      }
      next.add((
        id: id ?? temporary,
        marker: id == null ? '$forumPendingTopicPrefix$random' : null,
        previous: active?.name,
        name: name,
        confirmed: null,
        status: ForumChangeStatus.queued,
      ));
    }
    await _savePending(_pending, topics: next);
  });

  Future<void> cancelPendingTopic(int id) => _inQueue(() async {
    final index = _topics.indexWhere((topic) => topic.id == id);
    if (index < 0) return;
    if (_uploads.any((upload) => upload.topic == id)) {
      throw const TvlException(
        TvlErrorCode.conflict,
        'Cancel the dependent uploads first',
      );
    }
    final topic = _topics[index];
    if (topic.confirmed != null ||
        (topic.status == ForumChangeStatus.awaitingConfirmation ||
            topic.status == ForumChangeStatus.awaitingRename)) {
      throw const StorageTransportException(
        StorageTransportProblem.outcomeUnknown,
      );
    }
    final firstDependent = _pending.indexWhere(
      (entry) => entry.batch.changes.any(
        (change) => id < 0 && change.record.usesTopic(id),
      ),
    );
    await _savePending(
      firstDependent < 0 ? _pending : _pending.take(firstDependent).toList(),
      topics: [..._topics]..removeAt(index),
    );
  });

  Future<void> drainTopics({required bool Function() cancelled}) => _inQueue(
    () async {
      for (final topic in [..._topics]) {
        if (!canWrite || !catalog.isOpen || cancelled()) return;
        if (topic.status == ForumChangeStatus.conflict) continue;
        var operation = topic;
        Future<void> remember({
          int? confirmed,
          required ForumChangeStatus status,
        }) async {
          final next = (
            id: topic.id,
            marker: topic.marker,
            previous: topic.previous,
            name: topic.name,
            confirmed: confirmed,
            status: status,
          );
          await _savePending(
            _pending,
            topics: [
              for (final item in _topics)
                if (item.id == topic.id) next else item,
            ],
          );
          operation = next;
        }

        StorageTopic? active;
        final marker = topic.marker;
        if (marker == null) {
          active = folders.topic(topic.id);
          if (active == null ||
              folders.isTopicTrashed(topic.id) ||
              operation.status == ForumChangeStatus.awaitingRename &&
                  active.name != topic.name &&
                  active.name != topic.previous) {
            await remember(status: ForumChangeStatus.conflict);
            continue;
          }
        } else if (operation.confirmed case final confirmed?) {
          active = folders.topic(confirmed);
          if (active == null ||
              active.name != marker && active.name != topic.name) {
            await remember(
              confirmed: confirmed,
              status: ForumChangeStatus.conflict,
            );
            continue;
          }
        } else {
          final matching = folders.topicIds
              .map(folders.topic)
              .where((item) => item?.name == marker)
              .toList();
          if (matching.length > 1 || matching.singleOrNull?.isOwned == false) {
            await remember(status: ForumChangeStatus.conflict);
            continue;
          }
          active = matching.singleOrNull;
          if (active == null &&
              operation.status == ForumChangeStatus.awaitingConfirmation)
            continue;
          if (active == null) {
            if (group?.canCreateTopics != true) continue;
            await remember(status: ForumChangeStatus.awaitingConfirmation);
            if (!catalog.isOpen || cancelled()) return;
            try {
              active = await folders.create(marker);
            } on StorageTransportException catch (error) {
              if (error.problem == StorageTransportProblem.forbidden ||
                  error.problem == StorageTransportProblem.rateLimited) {
                await remember(status: ForumChangeStatus.queued);
              }
              rethrow;
            }
          }
          await remember(
            confirmed: active.ref.topicId,
            status: ForumChangeStatus.awaitingConfirmation,
          );
        }
        if (active.name != topic.name) {
          if (operation.status == ForumChangeStatus.awaitingRename) continue;
          if (folders.mainFolders.any(
            (other) =>
                other.ref != active!.ref &&
                other.name.toLowerCase() == topic.name.toLowerCase(),
          )) {
            await remember(
              confirmed: operation.confirmed,
              status: ForumChangeStatus.conflict,
            );
            continue;
          }
          await remember(
            confirmed: operation.confirmed,
            status: ForumChangeStatus.awaitingRename,
          );
          if (!catalog.isOpen || cancelled()) return;
          try {
            await folders.rename(
              active,
              topic.name,
              finishCreation: marker != null,
            );
          } on StorageTransportException catch (error) {
            if (error.problem == StorageTransportProblem.forbidden ||
                error.problem == StorageTransportProblem.rateLimited) {
              await remember(
                confirmed: operation.confirmed,
                status: marker == null
                    ? ForumChangeStatus.queued
                    : ForumChangeStatus.awaitingConfirmation,
              );
            }
            rethrow;
          }
        }
        await saveLocal();
        final confirmed = active.ref.topicId;
        await _savePending(
          [
            for (final entry in _pending)
              (
                status: entry.status,
                batch: ForumChangeBatch(entry.batch.id, entry.batch.after, [
                  for (final change in entry.batch.changes)
                    (
                      before: change.before?.remapTopic(topic.id, confirmed),
                      record: change.record.remapTopic(topic.id, confirmed),
                    ),
                ]),
              ),
          ],
          topics: _topics.where((item) => item.id != topic.id).toList(),
          aliases: {..._aliases, if (topic.id < 0) topic.id: confirmed},
        );
      }
    },
  );

  Future<void> queueTransfers({
    required int sourceTopic,
    required ForumTransferKind kind,
    required Iterable<String?> sources,
    required ForumTransferTarget target,
    required bool copy,
  }) async {
    final operations = <ForumFolderRecord>[];
    for (final source in sources) {
      operations.add(
        ForumFolderRecord.transfer(
          resolveTopic(sourceTopic),
          await catalog.newFolderId(),
          source,
          kind,
          (topic: resolveTopic(target.topic), parent: target.parent),
          copy,
        ),
      );
    }
    await queue(operations);
  }

  Future<void> queue(Iterable<ForumFolderRecord> records) => _inQueue(() async {
    if (!canQueue) {
      throw const StorageTransportException(StorageTransportProblem.forbidden);
    }
    final staged = [..._pending];
    final projected = view.preview();
    var revision = 0x5000000000000000;
    final rows = records.toList();
    var offset = 0;
    while (offset < rows.length) {
      final random = await catalog.newFolderId();
      final id = ForumChangeBatch.prefix + random.substring(8);
      final after = staged.lastOrNull?.batch.id;
      final changes = <ForumChange>[];
      final keys = <(ForumFolderAction, int, String?)>{};
      while (offset < rows.length &&
          changes.length < ForumChangeBatch.maxChanges) {
        final record = rows[offset];
        if (!keys.add((record.action, record.topic, record.id))) break;
        changes.add((before: projected.current(record), record: record));
        final serialized = ForumChangeBatch(
          id,
          after,
          changes,
        ).encode(folders.scope.chatId);
        if (utf8.encode(jsonEncode(serialized)).length >
            folderRecordMaxBytes - TvlHeader.length - 32) {
          changes.removeLast();
          break;
        }
        offset++;
      }
      if (changes.isEmpty) {
        throw const TvlException(
          TvlErrorCode.limitExceeded,
          'Metadata batch size',
        );
      }
      final batch = ForumChangeBatch(id, after, changes);
      ForumChangeBatch.parse(
        batch.encode(folders.scope.chatId),
        folders.scope.chatId,
        local: true,
      );
      if (!projected.applyBatch(++revision, batch)) {
        throw const TvlException(TvlErrorCode.conflict, 'Invalid pending edit');
      }
      staged.add((batch: batch, status: ForumChangeStatus.queued));
    }
    await _savePending(staged);
  });

  Future<void> cancelPending(String id) => _inQueue(() async {
    final index = _pending.indexWhere((entry) => entry.batch.id == id);
    if (index < 0 ||
        _pending
            .skip(index)
            .any(
              (entry) => entry.status == ForumChangeStatus.awaitingConfirmation,
            )) {
      throw const StorageTransportException(
        StorageTransportProblem.outcomeUnknown,
      );
    }
    await _savePending(_pending.take(index).toList());
  });

  Future<void> drainPending({
    required bool Function() cancelled,
  }) => _inQueue(() async {
    while (_pending.isNotEmpty && canWrite && catalog.isOpen && !cancelled()) {
      final first = _pending.first;
      final id = first.batch.id;
      final confirmed = folders.batchAccepted(id);
      if (first.batch.changes.any((change) => change.record.provisional))
        return;
      if (confirmed == true) {
        // refreshMetadata has durably stored the acknowledgement first.
        await _savePending(_pending.skip(1).toList());
        continue;
      }
      if (confirmed == false ||
          first.status == ForumChangeStatus.queued &&
              !folders.preview().applyBatch(0x4000000000000000, first.batch)) {
        await _savePending([
          (batch: first.batch, status: ForumChangeStatus.conflict),
          ..._pending.skip(1),
        ]);
        return;
      }
      if (first.status != ForumChangeStatus.queued) return;
      final sealed = await catalog.sealForumChanges(
        folders.scope.chatId,
        first.batch,
      );
      final transport = await _transport();
      await _savePending([
        (batch: first.batch, status: ForumChangeStatus.awaitingConfirmation),
        ..._pending.skip(1),
      ]);
      if (!catalog.isOpen || cancelled()) return;
      try {
        await transport.sendConfirmed(sealed.name, Stream.value(sealed.bytes));
      } on StorageTransportException catch (error) {
        if (error.problem == StorageTransportProblem.rateLimited ||
            error.problem == StorageTransportProblem.forbidden) {
          // Telegram explicitly rejected the request.
          await _savePending([first, ..._pending.skip(1)]);
        }
        rethrow;
      }
      if (!catalog.isOpen || cancelled()) return;
      await refreshMetadata(null);
    }
  });

  Future<void> saveLocal() =>
      catalog.writeForumState(folders.scope, folders.encodeState());

  Future<TdlibBackupTransport> _transport() async {
    final root = await vault.directory();
    final scratch = Directory(
      '${root.path}${Platform.pathSeparator}folder-staging',
    );
    return TdlibBackupTransport.folderRecords(folders.storage, (
      scope: folders.scope,
      topicId: forumRootTopicId,
    ), scratch);
  }

  Future<TdlibBackupTransport> _snapshotTransport(StorageTopicRef topic) async {
    final root = await vault.directory();
    return TdlibBackupTransport(
      folders.storage,
      topic,
      Directory('${root.path}${Platform.pathSeparator}folder-staging'),
    );
  }

  Future<({String state, int version, int transferCursor, String? digest})>
  _readSnapshot(
    TdlibBackupTransport transport,
    BackupDocument document, {
    bool restore = false,
    bool fingerprint = false,
    Uint8List? expected,
  }) async {
    final bytes = BytesBuilder(copy: false);
    // Bound the buffered envelope to the chunked snapshots this app emits.
    const maxBytes =
        TvlHeader.maxMetadataBytes +
        TvlHeader.length +
        26 * (TvlHeader.maxMetadataBytes ~/ TvlRecords.maxPlaintextBytes + 1);
    await for (final chunk in transport.open(
      document,
      downloadBudget: (size, _) {
        if (size != null && size > maxBytes)
          throw const FormatException('Snapshot size');
        return size ?? maxBytes;
      },
    )) {
      bytes.add(chunk);
    }
    final encrypted = bytes.takeBytes();
    if (expected != null &&
        (expected.length != encrypted.length ||
            Iterable<int>.generate(
              expected.length,
            ).any((i) => expected[i] != encrypted[i]))) {
      throw const FormatException('Snapshot did not verify after upload');
    }
    return catalog.readForumSnapshot(
      folders.scope,
      document.name,
      encrypted,
      restore: restore,
      fingerprint: fingerprint,
    );
  }

  Future<List<_VerifiedSnapshot>> _verifiedSnapshots({
    bool maintenance = false,
  }) async {
    final copies = <_VerifiedSnapshot>[];
    final names = <String>{};
    for (final topic in folders.snapshotTopics) {
      final transport = await _snapshotTransport(topic.ref);
      final counts = <int, int>{};
      await for (final doc in transport.listNewestFirst(
        maxPages: maintenance ? 2 : null,
      )) {
        if (names.contains(doc.name)) continue;
        try {
          final (:state, :version, :transferCursor, :digest) =
              await _readSnapshot(transport, doc, fingerprint: maintenance);
          final validated = ForumFolders(null, folders.scope)..loadState(state);
          copies.add((
            topic: topic.ref,
            document: doc,
            message: int.parse(doc.id),
            version: version,
            cursor: validated.lastScanned,
            transferCursor: transferCursor,
            digest: digest,
          ));
          names.add(doc.name);
          counts.update(version, (count) => count + 1, ifAbsent: () => 1);
          if (version == 3 && counts[3] == (maintenance ? 4 : 2)) break;
        } on FormatException {
          continue;
        } on TvlException catch (error) {
          if (error.code == TvlErrorCode.ioFailure) rethrow;
        } on StorageTransportException catch (error) {
          if (error.problem != StorageTransportProblem.notFound &&
              error.problem != StorageTransportProblem.invalidDocument)
            rethrow;
        }
      }
    }
    copies.sort((a, b) {
      final version = b.version.compareTo(a.version);
      if (version != 0) return version;
      final coverage = b.cursor.compareTo(a.cursor);
      if (coverage != 0) return coverage;
      final transfers = b.transferCursor.compareTo(a.transferCursor);
      return transfers == 0 ? b.message.compareTo(a.message) : transfers;
    });
    return copies;
  }

  Future<bool> bootstrapSnapshot() async {
    if (folders.lastScanned != 0) return false;
    final verified = await _verifiedSnapshots();
    if (verified.isNotEmpty) {
      final selected = verified.first;
      final transport = await _snapshotTransport(selected.topic);
      final (:state, :version, transferCursor: _, digest: _) =
          await _readSnapshot(transport, selected.document, restore: true);
      folders.loadState(state, preserveTopics: true);
      await saveLocal();
      return version >= 2;
    }
    return false;
  }

  Future<void> maintainSnapshots() async {
    if (!canWrite) return;
    final verified = await _verifiedSnapshots(maintenance: true);
    final storage = folders.storage;
    TransferJournalCheckpoint? journal;
    if (storage is StorageTopicHistory) {
      final root = await vault.directory();
      final reference = (scope: folders.scope, topicId: forumRootTopicId);
      final store = TdlibTransferJournalStore(storage, root);
      final checkpoint = await catalog.transferCheckpoint(folders.scope);
      final delta = await store.read(
        reference,
        after: checkpoint.cursor,
        namePrefix: '74786a31',
      );
      journal = await catalog.checkpointTransfers(
        folders.scope,
        folders.topicIds.toList(),
        delta,
      );
    }
    final currentVersion = journal == null ? 2 : 3;
    final currentCount = verified
        .where((copy) => copy.version == currentVersion)
        .length;
    final fresh =
        currentCount >= 2 &&
        verified.first.cursor >= folders.lastScanned &&
        verified.first.transferCursor >= (journal?.cursor ?? 0) &&
        DateTime.now().difference(
              (await folders.storage.inspectDocument((
                topic: verified.first.topic,
                messageId: verified.first.message,
              ))).sentAt,
            ) <
            const Duration(days: 1);
    if (fresh) {
      await _removeEquivalentMetadata(verified);
      return;
    }
    final registered =
        folders.snapshotTopics
            .where(
              (topic) =>
                  !topic.isClosed &&
                  !topic.isHidden &&
                  (folders.isRegisteredSystemTopic(topic.ref.topicId) ||
                      verified.any((copy) => copy.topic == topic.ref)),
            )
            .toList()
          ..sort((a, b) => a.ref.topicId.compareTo(b.ref.topicId));
    final StorageTopic topic;
    if (registered.isNotEmpty) {
      topic = registered.first;
    } else {
      if (group?.canCreateTopics != true) return;
      topic = await folders.create(forumSnapshotTopicName);
      await publish(ForumFolderRecord.system(topic.ref.topicId));
    }
    final transport = await _snapshotTransport(topic.ref);
    final state = folders.encodeState();
    final copies = currentCount < 2 ? 2 - currentCount : 1;
    for (var i = 0; i < copies; i++) {
      final sealed = await catalog.sealForumSnapshot(
        folders.scope,
        state,
        journal: journal?.encode(),
      );
      final sent = await transport.sendConfirmed(
        sealed.name,
        Stream.value(sealed.bytes),
      );
      await _readSnapshot(transport, sent, expected: sealed.bytes);
    }
    await _removeEquivalentMetadata(verified);
  }

  Future<void> _removeEquivalentMetadata(
    List<_VerifiedSnapshot> verified,
  ) async {
    final storage = folders.storage;
    if (storage is! StorageDirectFiles || !canWrite) return;
    final retained = <_VerifiedSnapshot>[
      for (final snapshot in verified)
        if (snapshot.version == 3 &&
            snapshot.digest != null &&
            snapshot.document.remote?.revision != null &&
            folders.isRegisteredSystemTopic(snapshot.topic.topicId))
          snapshot,
    ]..sort((a, b) => b.message.compareTo(a.message));
    if (retained.length < 2) return;

    Future<bool> unchanged(StorageDocument document) async {
      try {
        final current = await folders.storage.inspectDocument(document.ref);
        return current.ref == document.ref &&
            current.revision == document.revision &&
            current.name == document.name &&
            current.size == document.size;
      } on StorageTransportException catch (error) {
        if (error.problem == StorageTransportProblem.notFound ||
            error.problem == StorageTransportProblem.invalidDocument)
          return false;
        rethrow;
      }
    }

    Future<void> remove(
      StorageDocument candidate,
      StorageDocument first,
      StorageDocument second,
    ) async {
      final oldest = DateTime.now().toUtc().subtract(const Duration(days: 30));
      if (!canWrite ||
          candidate.revision == null ||
          !candidate.sentAt.isBefore(oldest) ||
          !await unchanged(first) ||
          !await unchanged(second))
        return;
      try {
        await (storage as StorageDirectFiles).deleteDirectFiles([
          candidate,
        ], confirmed: true);
      } on StorageTransportException catch (error) {
        if (error.problem != StorageTransportProblem.notFound &&
            error.problem != StorageTransportProblem.invalidDocument &&
            error.problem != StorageTransportProblem.forbidden)
          rethrow;
      }
    }

    // Each deletion points strictly towards two newer identical full recovery
    // points. Independent cleaners cannot remove the last two.
    final byDigest = <String, List<_VerifiedSnapshot>>{};
    for (final snapshot in retained) {
      final exact = byDigest.putIfAbsent(snapshot.digest!, () => []);
      if (exact.length < 2) {
        exact.add(snapshot);
      } else {
        await remove(
          snapshot.document.remote!,
          exact[0].document.remote!,
          exact[1].document.remote!,
        );
      }
    }

    // Only repeated copies of an authenticated batch may be removed. Keep
    // the earlier message so its ordering and conflicts remain the same on
    // older devices too. Transfer journals and unique deltas are excluded.
    final transport = await _transport();
    final groups = <String, List<BackupDocument>>{};
    await for (final doc in transport.listNewestFirst(maxPages: 2)) {
      if (doc.name.startsWith(ForumChangeBatch.prefix) &&
          doc.remote?.revision != null &&
          int.parse(doc.id) <= folders.lastScanned) {
        groups.putIfAbsent(doc.name, () => []).add(doc);
      }
    }
    for (final group in groups.values.where((group) => group.length > 1)) {
      final earlier = group.last;
      final first = await _verifiedBatchDigest(transport, earlier);
      if (first == null) continue;
      for (final duplicate in group.take(group.length - 1)) {
        if (await _verifiedBatchDigest(transport, duplicate) != first ||
            !await unchanged(earlier.remote!))
          continue;
        await remove(
          duplicate.remote!,
          retained[0].document.remote!,
          retained[1].document.remote!,
        );
      }
    }
  }

  Future<Digest?> _verifiedBatchDigest(
    TdlibBackupTransport transport,
    BackupDocument doc,
  ) async {
    try {
      final bytes = BytesBuilder(copy: false);
      await for (final chunk in transport.open(doc)) {
        bytes.add(chunk);
      }
      final body = bytes.takeBytes();
      final record = await catalog.openForumChanges(
        folders.scope.chatId,
        doc.name,
        body,
      );
      if (record is ForumChangeBatch) return sha256.convert(body);
    } on FormatException {
      return null;
    } on TvlException catch (error) {
      if (error.code == TvlErrorCode.ioFailure) rethrow;
    } on StorageTransportException catch (error) {
      if (error.problem != StorageTransportProblem.notFound &&
          error.problem != StorageTransportProblem.invalidDocument)
        rethrow;
    }
    return null;
  }

  Future<void> refreshTopics(StorageTopicRef? backup) async {
    group = await folders.storage.inspectGroup(folders.scope);
    if (backup?.scope == folders.scope)
      folders.hideSystemTopic(backup!.topicId);
    final scope = folders.scope;
    final known = await catalog.topicIds(scope.accountId, '${scope.chatId}');
    await folders.refresh(known: known.map(int.parse));
    await catalog.removeMissingTopics(
      accountId: folders.scope.accountId,
      chat: '${folders.scope.chatId}',
      present: folders.topicIds.map((id) => '$id').toSet(),
    );
  }

  Future<void> refreshMetadata(StorageTopicRef? backup) async {
    metadataReady = false;
    final transport = await _transport();
    await folders.readMetadata(
      transport,
      (name, bytes) =>
          catalog.openForumChanges(folders.scope.chatId, name, bytes),
    );
    await saveLocal();
    metadataReady = true;
    _updatePreview();
    if (backup?.scope == folders.scope &&
        backup!.topicId != forumRootTopicId &&
        !folders.isRegisteredSystemTopic(backup.topicId) &&
        canWrite) {
      await publish(ForumFolderRecord.system(backup.topicId));
    }
  }

  bool get canWrite =>
      catalog.isOpen &&
      metadataReady &&
      group?.canSendDocuments == true &&
      group?.autoDelete == Duration.zero &&
      folders.root?.isClosed == false &&
      folders.root?.isHidden == false;

  Future<void> recheckWritable() async {
    group = await folders.storage.inspectGroup(folders.scope);
    await refreshMetadata(null);
    if (!canWrite) {
      throw const StorageTransportException(StorageTransportProblem.forbidden);
    }
  }

  Future<void> trashItems(
    Iterable<ForumFolderRecord> items, {
    bool defer = false,
  }) async {
    final deletedAt = DateTime.now().toUtc();
    final records = <ForumFolderRecord>[];
    for (final item in items) {
      if (view.topic(item.topic) == null || view.isSystemTopic(item.topic)) {
        throw const StorageTransportException(
          StorageTransportProblem.outOfScope,
        );
      }
      if (view.currentTrash(item)?.name != null) continue;
      records.add(
        ForumFolderRecord.trash(
          item.action,
          item.topic,
          item.id,
          item.parent,
          deletedAt,
        ),
      );
    }
    if (records.isEmpty) return;
    await queue(records);
    if (!defer) await drainPending(cancelled: () => false);
  }

  Future<void> restoreTrash(
    ForumFolderRecord item, {
    bool defer = false,
  }) async {
    final current = view.currentTrash(item);
    if (current != item || current?.name == null || item.purgePhase != 0)
      return;
    if (item.action != ForumFolderAction.trashTopic &&
        view.isFolderHidden(item.topic, item.parent)) {
      throw const StorageTransportException(StorageTransportProblem.outOfScope);
    }
    await queue([
      ForumFolderRecord.trash(
        item.action,
        item.topic,
        item.id,
        item.parent,
        null,
      ),
    ]);
    if (!defer) await drainPending(cancelled: () => false);
  }

  Future<void> publish(ForumFolderRecord record) async {
    if (!canWrite) {
      throw const StorageTransportException(StorageTransportProblem.forbidden);
    }
    final transport = await _transport();
    await folders.publish(
      transport,
      record,
      (record) => catalog.sealForumFolder(folders.scope.chatId, record),
    );
    await saveLocal();
    _updatePreview();
  }
}

enum ForumChangeStatus {
  queued,
  awaitingConfirmation,
  awaitingRename,
  conflict,
}

typedef PendingForumChange = ({
  ForumChangeBatch batch,
  ForumChangeStatus status,
});

typedef PendingForumTopic = ({
  int id,
  String? marker,
  String? previous,
  String name,
  int? confirmed,
  ForumChangeStatus status,
});

final class PendingForumUpload {
  const PendingForumUpload(
    this.id,
    this.topic,
    this.parent,
    this.name,
    this.size,
    this.fragmentBytes, {
    this.started = false,
    this.cancel = false,
    this.status,
  });

  final String id;
  final int topic;
  final String? parent;
  final String name;
  final int size;
  final int fragmentBytes;
  final bool started;
  final bool cancel;
  final UploadResult? status;

  List<Object?> encode() => [
    id,
    topic,
    parent,
    name,
    size,
    fragmentBytes,
    started,
    cancel,
    status?.name,
  ];

  static PendingForumUpload parse(Object? row) {
    if (row
        case [
          String id,
          int topic,
          String? parent,
          String name,
          int size,
          int fragmentBytes,
          bool started,
          bool cancel,
          String? status,
        ]
        when RegExp(r'^[0-9a-f]{32}$').hasMatch(id) &&
            topic != 0 &&
            size >= 0 &&
            size <= EncryptedLocalPayload.maxBytes &&
            fragmentBytes > 0) {
      TvlManifest.checkName(name);
      return PendingForumUpload(
        id,
        topic,
        parent,
        name,
        size,
        fragmentBytes,
        started: started,
        cancel: cancel,
        status: status == null ? null : UploadResult.values.byName(status),
      );
    }
    throw const FormatException('Invalid pending upload');
  }

  PendingForumUpload state({
    required bool started,
    required bool cancel,
    required UploadResult? status,
  }) => PendingForumUpload(
    id,
    topic,
    parent,
    name,
    size,
    fragmentBytes,
    started: started,
    cancel: cancel,
    status: status,
  );
}
