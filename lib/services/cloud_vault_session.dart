import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:path_provider/path_provider.dart';
import 'package:sodium/sodium_sumo.dart';
import 'package:tvl_core/tvl_core.dart';

import '../adapters/platform/document_sources.dart';
import '../adapters/platform/native_telegram_storage.dart';
import '../adapters/sqlite/catalog_repository.dart';
import '../adapters/telegram/tdlib_transfer_journal_store.dart';
import 'cloud_direct_files.dart';
import 'cloud_file_operations.dart';
import 'cloud_metadata.dart';
import 'cloud_offline_queue.dart';
import 'cloud_payload_collection.dart';
import 'cloud_snapshots.dart';
import 'cloud_sync.dart';
import 'cloud_thumbnail.dart';
import 'cloud_tree.dart';
import 'encrypted_local_payload.dart';
import 'encrypted_transfer_cache.dart';
import 'local_vault.dart';
import 'local_catalog.dart';
import 'provider_archive.dart';
import 'remote_manifest_index.dart';
import 'storage_transport.dart';
import 'telegram_manifest_mutations.dart';
import 'telegram_restore.dart';
import 'telegram_upload_jobs.dart';
import 'upload_coordinator.dart';

/// Owns the in-memory master key for an unlocked vault and batches changes so
/// an operation either appears in full on every device or reports a conflict.
final class CloudVaultSession {
  CloudVaultSession(
    StorageTransport? storage,
    this._sync,
    this._codec,
    SecureKey master, {
    LocalVault? journal,
    bool watch = false,
    bool discoverDirectFiles = false,
    bool ownsCatalog = true,
    StorageTopicRef? backupTopic,
    CloudVaultProfile? fallbackProfile,
  }) : _storageConnection = storage,
       _watch = watch,
       _discoverDirectFiles = discoverDirectFiles,
       _ownsCatalog = ownsCatalog,
       _fallbackProfile = fallbackProfile,
       _backupTopic = backupTopic,
       _journal = journal,
       _master = master.copy() {
    _subscribe(storage);
  }

  StorageTransport? _storageConnection;
  final bool _watch;
  final bool _discoverDirectFiles;
  final bool _ownsCatalog;
  late final CloudOfflineQueue? _queue = _sync.catalog == null
      ? null
      : CloudOfflineQueue(_sync.catalog!);

  int get pendingCount => _queue?.pendingCount ?? 0;
  int get conflictCount => _queue?.conflictCount ?? 0;
  List<CloudOfflineAction> get queuedConflicts =>
      _queue?.conflicts() ?? const [];
  StorageTransport get _storage => _sync.storage;
  bool get online => _storageConnection != null;

  void bindStorage(StorageTransport? storage) {
    if (_closing != null || identical(_storageConnection, storage)) return;
    _storageConnection = storage;
    _sync.bindStorage(storage);
    unawaited(_remote?.cancel());
    _remote = null;
    _subscribe(storage);
  }

  void _subscribe(StorageTransport? storage) {
    if (storage != null && _watch) {
      _remote = storage
          .changes(scope)
          .listen(_scheduleRefresh, onError: (Object _) {});
    }
  }

  final CloudSync _sync;
  final CloudMetadataCodec _codec;
  final LocalVault? _journal;
  final StorageTopicRef? _backupTopic;
  final SecureKey _master;
  final CloudVaultProfile? _fallbackProfile;

  CloudVaultProfile? get profile => tree.profile ?? _fallbackProfile;
  Future<void> _pending = Future<void>.value();
  Future<void>? _closing;
  StreamSubscription<StorageChange>? _remote;
  Timer? _refreshTimer;
  final _updates = StreamController<void>.broadcast();
  final _suspectMessages = <int>{};
  final _changedTopics = <int>{};
  final _changedDirectMessages = <int>{};
  final _directDownloads =
      <
        StorageDocumentRef,
        ({StorageTransport transport, File file, int leases})
      >{};
  void Function()? onHistoryLoss;
  bool _needsHistoryRecovery = false;

  Future<T> recoverWithKey<T>(Future<T> Function(SecureKey) action) async {
    if (_closing != null || !_needsHistoryRecovery) throw _recoveryRequired;
    final key = _master.copy();
    try {
      return await action(key);
    } finally {
      key.dispose();
    }
  }

  Future<CloudThumbnail>? _previews;

  CloudTree get tree => _sync.tree;
  StorageScope get scope => _sync.topic.scope;
  Stream<void> get updates => _updates.stream;
  String newGalleryId() => _codec.newId();

  Future<void> refresh({
    bool discoverTopics = true,
    bool verifyHistory = true,
    bool scanAllDocuments = true,
  }) => _run(() async {
    if (_fallbackProfile != null || _needsHistoryRecovery || !online) return;
    try {
      for (final id in _suspectMessages.toList()) {
        await _sync.verifyHistory(_master, suspect: id);
        _suspectMessages.remove(id);
      }
      if (verifyHistory && tree.lastMessageId > 0)
        await _sync.verifyHistory(_master);
      await _sync.refresh(_master);
      if (discoverTopics && tree.profile != null) await _synchronizeTopics();
      await _drainQueue();
      if (_discoverDirectFiles && discoverTopics) {
        await _discoverDocuments(all: scanAllDocuments);
        final catalog = _sync.catalog;
        if (catalog != null && _changedDirectMessages.isNotEmpty) {
          final direct = CloudDirectFiles(_storage, catalog, scope);
          for (final id in _changedDirectMessages.toList()) {
            await direct.recheck(id, _publish);
            _changedDirectMessages.remove(id);
          }
        }
        if (scanAllDocuments) {
          try {
            await _resumeVerifiedTransfers();
            await _drainExternalDeletions();
          } on StorageTransportException {
            // Transfer history and permissions can lag behind metadata sync.
          }
        }
      }
    } on CloudMetadataMissing {
      _needsHistoryRecovery = true;
      onHistoryLoss?.call();
    } on StorageTransportException catch (error) {
      if (tree.profile != null &&
          (error.problem == StorageTransportProblem.notFound ||
              error.problem == StorageTransportProblem.failed) &&
          await _metadataTopicWasDeleted()) {
        _needsHistoryRecovery = true;
        onHistoryLoss?.call();
        return;
      }
      rethrow;
    }
  });

  Future<bool> _metadataTopicWasDeleted() async {
    final transport = _storage;
    if (transport is! StorageTopicLookup) return false;
    if ((await _listTopics()).any((topic) => topic.ref == _sync.topic)) {
      return false;
    }
    try {
      await (transport as StorageTopicLookup).inspectTopic(_sync.topic);
      return false;
    } on StorageTransportException catch (error) {
      if (error.problem != StorageTransportProblem.notFound) rethrow;
      return true;
    }
  }

  void _scheduleRefresh(StorageChange change) {
    if (change.scope != scope || _closing != null) return;
    final id = change.messageId;
    final knownMetadata = id != null && _sync.containsMessage(id);
    if (change.kind == StorageChangeKind.removed && knownMetadata) {
      _suspectMessages.add(id);
    }
    if (_discoverDirectFiles &&
        id != null &&
        !knownMetadata &&
        change.topicId == null &&
        (change.kind == StorageChangeKind.document ||
            change.kind == StorageChangeKind.removed)) {
      _changedDirectMessages.add(id);
    }
    final changedTopic = change.topicId;
    if (changedTopic != null && changedTopic != _sync.topic.topicId) {
      _changedTopics.add(changedTopic);
    }
    if (change.kind == StorageChangeKind.topic ||
        change.kind == StorageChangeKind.removed ||
        change.kind == StorageChangeKind.document) {
      _refreshTimer?.cancel();
      _refreshTimer = Timer(const Duration(milliseconds: 400), () {
        if (_closing == null) {
          unawaited(
            refresh(
              verifyHistory: false,
              scanAllDocuments: false,
            ).then<void>((_) {}, onError: (Object _) {}),
          );
        }
      });
    }
  }

  Future<void> _discoverDocuments({required bool all}) async {
    final catalog = _sync.catalog;
    if (catalog == null) return;
    final direct = CloudDirectFiles(_storage, catalog, scope);
    final changed = _changedTopics.toSet();
    for (final root in tree.visibleChildrenOf(null)) {
      if (!all && !changed.contains(root.topicId)) continue;
      await direct.scan(
        root,
        idFor: (topic, message) =>
            _codec.stableId(_master, 'direct:$topic:$message'),
        publish: _publish,
        canAuthenticateManifest: (candidate) async {
          final file = await (await _index(
            candidate.ref.topic,
          )).inspect(candidate, masterKey: _master);
          return file.status == RemoteManifestStatus.authenticated ||
              file.status == RemoteManifestStatus.missing;
        },
      );
      _changedTopics.remove(root.topicId);
    }
  }

  Future<CloudSnapshots> _snapshots() async => CloudSnapshots(
    _storage,
    scope,
    await LocalVault.openSodium(),
    directory: _journal!.directory,
  );

  Future<void> createSnapshot() => _mutate(() async {
    final catalog = _sync.catalog;
    if (catalog == null || _journal == null) throw _recoveryRequired;
    await _readTransfers(includeFinished: true);
    await (await _snapshots()).ensureRecoveryChains(
      catalog,
      _master,
      metadataTopicId: _sync.topic.topicId,
    );
  });

  Future<int> compactMetadata() => _mutate(() async {
    final catalog = _sync.catalog;
    if (catalog == null || _journal == null) throw _recoveryRequired;
    return (await _snapshots()).compact(
      catalog,
      _master,
      metadataTopicId: _sync.topic.topicId,
    );
  });

  /// Copies the legacy virtual hierarchy and authenticated Telegram manifests
  /// while leaving the old database, topic history and backups intact.
  Future<int> migrateLegacy(LocalCatalog legacy, {int? backupTopic}) => _mutate(
    () async {
      final topics = await _listTopics();
      final placements = await legacy.topicPlacements(
        accountId: scope.accountId,
        chat: scope.chatId.toString(),
        topicIds: topics.map((topic) => topic.ref.topicId.toString()).toList(),
      );
      final folders = <String?>[null];
      final migrated = <String, String>{};
      while (folders.isNotEmpty) {
        final parent = folders.removeLast();
        CatalogCursor? after;
        while (true) {
          final page = await legacy.children(
            CatalogItemKind.folder,
            parent: parent,
            after: after,
          );
          if (page.isEmpty) break;
          for (final old in page) {
            final id = _codec.migrationId(_master, 'folder:${old.id}');
            final parentId = migrated[parent];
            if (!tree.hasEntryHistory(id)) {
              if (parentId != null && !tree.entries.containsKey(parentId))
                continue;
              final topic = parentId == null
                  ? topics
                            .where((topic) => topic.name == 'tvl-$id')
                            .firstOrNull
                            ?.ref
                            .topicId ??
                        await _createTopic(id)
                  : null;
              await _publish([
                CloudEdit.put(
                  CloudEntry(
                    id: id,
                    name: old.name,
                    parentId: parentId,
                    topicId: topic,
                  ),
                ),
              ]);
            }
            migrated[old.id] = id;
            if (tree.entries.containsKey(id)) folders.add(old.id);
          }
          after = (order: page.last.order, id: page.last.id);
        }
      }

      var imported = 0;
      for (final topic in topics) {
        if (topic.ref == _sync.topic ||
            topic.ref.topicId == backupTopic ||
            topic.name.startsWith('tvl-') ||
            !CloudEntry.validName(topic.name)) {
          continue;
        }
        final id = _topicEntryId(topic.ref.topicId);
        if (!tree.hasEntryHistory(id)) {
          final parent =
              migrated[placements[topic.ref.topicId.toString()]?.parent];
          if (parent != null && !tree.entries.containsKey(parent)) continue;
          await _publish([
            CloudEdit.put(
              CloudEntry(
                id: id,
                name: topic.name,
                parentId: parent,
                topicId: parent == null ? topic.ref.topicId : null,
              ),
            ),
          ]);
        }
        if (!tree.entries.containsKey(id)) continue;
        final index = await _index(topic.ref);
        final results = <String, RemoteManifestFile>{};
        int? cursor;
        final pages = <int>{};
        do {
          final page = await index.scanPage(masterKey: _master, cursor: cursor);
          for (final file in page.items) {
            if (!tree.hasEntryHistory(file.objectId)) {
              results.update(
                file.objectId,
                (existing) => existing.merge(file),
                ifAbsent: () => file,
              );
            }
          }
          cursor = page.next;
          if (cursor != null && !pages.add(cursor)) throw _conflict;
        } while (cursor != null);
        final edits = [
          for (final file in results.values)
            if (file.status == RemoteManifestStatus.authenticated)
              _entryForRevision(file, id),
        ];
        const batch = 100;
        for (var offset = 0; offset < edits.length; offset += batch) {
          final chunk = edits.skip(offset).take(batch).toList();
          await _publish(chunk);
          imported += chunk.length;
        }
      }
      return imported;
    },
  );

  // Scan the complete forum before asking for confirmation or writing metadata.
  Future<List<CloudEdit>> scanRecovery() async {
    final edits = <CloudEdit>[];
    final files = <String, CloudEdit?>{};
    final roots = {
      for (final root in tree.childrenOf(null)) root.topicId: root.id,
    };
    for (final topic in await _listTopics()) {
      if (topic.isGeneral || _isSystemTopic(topic)) continue;
      final topicId = topic.ref.topicId;
      final parent = roots[topicId] ?? _topicEntryId(topicId);
      if (!roots.containsKey(topicId)) {
        if (tree.hasTopicHistory(topicId) || tree.hasEntryHistory(parent)) {
          continue;
        }
        edits.add(
          CloudEdit.put(
            CloudEntry(
              id: parent,
              name: _folderName(topic.name),
              topicId: topicId,
            ),
          ),
        );
      }

      final index = await _index(topic.ref);
      final results = <String, RemoteManifestFile>{};
      final cursors = <int>{};
      int? cursor;
      do {
        final page = await index.scanPage(masterKey: _master, cursor: cursor);
        for (final file in page.items) {
          if (tree.hasEntryHistory(file.objectId)) continue;
          results.update(
            file.objectId,
            (previous) => previous.merge(file),
            ifAbsent: () => file,
          );
        }
        cursor = page.next;
        if (cursor != null && !cursors.add(cursor)) throw _conflict;
      } while (cursor != null);
      for (final file in results.values) {
        if (file.revisions.isEmpty) continue;
        if (files.containsKey(file.objectId) ||
            file.status != RemoteManifestStatus.authenticated) {
          files[file.objectId] = null;
          continue;
        }
        final edit = _entryForRevision(file, parent);
        files[file.objectId] = CloudEntry.validName(edit.entry!.name)
            ? edit
            : null;
      }
    }
    return [...edits, ...files.values.whereType<CloudEdit>()];
  }

  Future<void> restoreMetadata(
    List<CloudEdit> edits,
    CloudVaultProfile fallback,
  ) async {
    final expected = tree.profileRevision;
    const batch = 100;
    for (var offset = 0; offset < edits.length; offset += batch) {
      await _publish(edits.skip(offset).take(batch).toList());
    }
    await _sync.publish(
      _master,
      _codec.newId(),
      const [],
      profile: (value: fallback, expected: expected),
      recovered: true,
    );
  }

  static const _recoveryRequired = TvlException(
    TvlErrorCode.ioFailure,
    'Cloud metadata recovery required',
  );

  Future<List<StorageTopic>> _listTopics() async {
    final topics = <int, StorageTopic>{};
    StorageTopicCursor? cursor;
    final pages = <StorageTopicCursor>{};
    do {
      final page = await _storage.listTopics(scope, cursor: cursor);
      for (final topic in page.items) {
        final id = topic.ref.topicId;
        if (topic.ref.scope != scope || id <= 0) throw _conflict;
        topics[id] = topic;
      }
      cursor = page.next;
      if (cursor != null && !pages.add(cursor)) throw _conflict;
    } while (cursor != null);
    return topics.values.toList();
  }

  Future<void> _synchronizeTopics() async {
    final topics = {
      for (final topic in await _listTopics()) topic.ref.topicId: topic,
    };
    final roots = tree.childrenOf(null).toList(growable: false);
    final lookup = _storage;
    // Forum pagination can omit a topic while its order changes. Confirm
    // absence by ID before hiding an existing folder.
    if (lookup is StorageTopicLookup) {
      for (final root in roots) {
        final id = root.topicId!;
        if (topics.containsKey(id)) continue;
        final ref = (scope: scope, topicId: id);
        try {
          final topic = await (lookup as StorageTopicLookup).inspectTopic(ref);
          if (topic.ref != ref) throw _conflict;
          topics[id] = topic;
        } on StorageTransportException catch (error) {
          if (error.problem != StorageTransportProblem.notFound) rethrow;
        }
      }
    }

    var visibilityChanged = false;
    for (final root in roots) {
      final topic = topics[root.topicId];
      if (topic == null && lookup is! StorageTopicLookup) continue;
      visibilityChanged =
          tree.setTopicAvailable(
            root.topicId!,
            topic != null && !_isSystemTopic(topic),
          ) ||
          visibilityChanged;
    }
    if (visibilityChanged) _updates.add(null);

    for (final root in roots) {
      final current = tree.entries[root.id];
      final topic = topics[current?.topicId];
      if (current != null &&
          topic != null &&
          tree.isVisible(current.id) &&
          !_provisionalName.hasMatch(topic.name)) {
        final name = _folderName(topic.name);
        if (name != current.name) await _renameEntry(current, name);
      }
    }

    final imports = [
      for (final topic in topics.values)
        if (!topic.isGeneral &&
            !_isSystemTopic(topic) &&
            !_provisionalName.hasMatch(topic.name) &&
            !tree.hasTopicHistory(topic.ref.topicId) &&
            !tree.hasEntryHistory(_topicEntryId(topic.ref.topicId)))
          CloudEdit.put(
            CloudEntry(
              id: _topicEntryId(topic.ref.topicId),
              name: _folderName(topic.name),
              topicId: topic.ref.topicId,
            ),
          ),
    ];
    const batch = 128;
    for (var offset = 0; offset < imports.length; offset += batch) {
      await _publish(imports.skip(offset).take(batch).toList());
    }
  }

  bool _isSystemTopic(StorageTopic topic) =>
      topic.ref == _sync.topic ||
      topic.ref == _backupTopic ||
      topic.isHidden ||
      topic.name == '_backend' ||
      topic.name == 'Tevelum Vault Index' ||
      topic.name == cloudSnapshotTopicName;

  String _topicEntryId(int topicId) =>
      _codec.migrationId(_master, 'topic:$topicId');

  static final _provisionalName = RegExp(r'^tvl-[a-f0-9]{32}$');

  static String _folderName(String name) {
    if (CloudEntry.validName(name)) return name;
    final safe = name.replaceAll(RegExp(r'[/\\\x00-\x1f]'), '_');
    return CloudEntry.validName(safe) ? safe : '_';
  }

  Future<void> upload({
    required String parentId,
    required int fragmentBytes,
    String? path,
    DocumentSource? document,
  }) {
    if (_queue != null) {
      return _run(() async {
        _checkWritable();
        _checkParent(parentId);
        final name = document?.name ?? File(path!).uri.pathSegments.last;
        _checkName(name);
        final id = _codec.newId();
        final payload = await TelegramUploadJobs.prepareUnlocked(
          master: _master,
          directory: await _preparedDirectory(),
          fileId: id,
          path: path,
          document: document,
          name: name,
          isOpen: () => _closing == null,
        );
        final preview = _preparedPreview(payload);
        try {
          final topic = tree.breadcrumbs(parentId).first.topicId!;
          await (await _previewService(_journal!)).prepare(
            preview,
            topic: (scope: scope, topicId: topic),
            master: _master,
            mime: cloudMimeType(name),
            path: path,
            source: document,
          );
          _queue.enqueue(
            CloudOfflineAction(
              id: id,
              kind: CloudOfflineKind.upload,
              entries: const [],
              revisions: _revisions(const [], parentId),
              destinationId: parentId,
              name: name,
              preparedId: id,
              preparedSize: payload.size,
              fragmentBytes: fragmentBytes,
            ),
          );
        } on Object {
          await payload.file.delete();
          if (await preview.exists()) await preview.delete();
          rethrow;
        }
        _updates.add(null);
        if (online) await _drainQueue();
      });
    }
    return _mutate(() async {
      _checkParent(parentId);
      final topicId = tree.breadcrumbs(parentId).first.topicId!;
      final topic = (scope: scope, topicId: topicId);
      final journal = _journal;
      if (journal == null) throw StateError('Upload journal is unavailable');
      final result = await TelegramUploadJobs(journal, _storage).startUnlocked(
        master: _master,
        topic: topic,
        effectiveFragmentBytes: fragmentBytes,
        source: path,
        document: document,
      );
      final messageId = result.manifestMessageId;
      if (result.status != UploadResult.done || messageId == null) {
        throw const StorageTransportException(
          StorageTransportProblem.outcomeUnknown,
        );
      }
      final candidate = await _storage.inspectDocument((
        topic: topic,
        messageId: messageId,
      ));
      final file = await (await _index(
        topic,
      )).inspect(candidate, masterKey: _master);
      if (file.status != RemoteManifestStatus.authenticated ||
          file.objectId != result.fileId) {
        throw const TvlException(
          TvlErrorCode.authenticationFailed,
          'Could not verify uploaded manifest',
        );
      }
      final metadata = file.revisions.single.manifest;
      final mime = metadata.mime ?? cloudMimeType(metadata.name);
      final previews = await _previewService(journal);
      final preview = await previews.publish(
        topic: topic,
        fileId: file.objectId,
        master: _master,
        mime: mime,
        path: path,
        source: document,
      );
      await _publish([_entryForRevision(file, parentId, thumbnail: preview)]);
    });
  }

  Future<Directory> _preparedDirectory() async {
    final root = await _journal!.directory();
    return Directory.fromUri(root.uri.resolve('prepared-uploads/'));
  }

  Future<EncryptedLocalPayload> _prepared(CloudOfflineAction action) async {
    final directory = await _preparedDirectory();
    final id = action.preparedId!;
    return EncryptedLocalPayload(
      File.fromUri(directory.uri.resolve('$id.tvlf')),
      id,
      action.preparedSize!,
    );
  }

  static File _preparedPreview(EncryptedLocalPayload payload) =>
      File.fromUri(payload.file.parent.uri.resolve('${payload.id}.tvlt'));

  Future<ui.Image?> thumbnail(CloudFile file) async {
    final local = _journal;
    final message = file.thumbnailMessageId;
    if (message == null || local == null || _closing != null) return null;
    final key = _master.copy();
    try {
      final previews = await _previewService(local);
      final topic = (scope: scope, topicId: file.topicId);
      return await previews.load((topic: topic, messageId: message), key);
    } on Exception {
      return null;
    } finally {
      key.dispose();
    }
  }

  Future<CloudThumbnail> _previewService(LocalVault local) =>
      _previews ??= LocalVault.openSodium().then(
        (sodium) => CloudThumbnail(
          sodium,
          null,
          local.directory,
          cache: _sync.catalog?.database,
          currentStorage: () => _storageConnection,
        ),
      );

  Future<ProviderArchiveArtifacts> restore(CloudFile file) =>
      _run(() => _restoreFile(file));

  Future<ProviderArchiveArtifacts> _restoreFile(CloudFile file) async {
    final sodium = await LocalVault.openSodium();
    final archive = TvlArchive(
      sodium,
      TvlCodec(
        sodium,
        LocalVault.sodiumLibrary(),
        compression: ZstdCodec(LocalVault.zstdLibrary()),
      ),
    );
    final cache = Platform.isIOS
        ? await nativeRestoreScratchDirectory()
        : await getTemporaryDirectory();
    final local = _journal;
    final encrypted = local == null
        ? null
        : EncryptedTransferCache(
            Directory.fromUri(
              (await local.directory()).uri.resolve('file-cache/'),
            ),
          );
    return TelegramRestore(
      _storageConnection,
      archive,
      sodium,
      cache,
      encryptedCache: encrypted,
    ).restore(
      manifestRef: (
        topic: (scope: scope, topicId: file.topicId),
        messageId: file.manifestMessageId,
      ),
      masterKey: _master,
    );
  }

  Future<RemoteManifestIndex> _index(StorageTopicRef topic) async {
    final sodium = await LocalVault.openSodium();
    final codec = TvlCodec(
      sodium,
      LocalVault.sodiumLibrary(),
      compression: ZstdCodec(LocalVault.zstdLibrary()),
    );
    return RemoteManifestIndex(
      _storage,
      TvlArchive(sodium, codec),
      sodium,
      topic,
    );
  }

  static CloudEdit _entryForRevision(
    RemoteManifestFile file,
    String parentId, {
    int? thumbnail,
  }) {
    final revision = file.revisions.single;
    final metadata = revision.manifest;
    return CloudEdit.put(
      CloudEntry(
        id: file.objectId,
        parentId: parentId,
        name: metadata.name,
        file: (
          topicId: revision.document.ref.topic.topicId,
          manifestMessageId: revision.document.ref.messageId,
          thumbnailMessageId: thumbnail,
          size: metadata.size,
          mimeType: metadata.mime ?? cloudMimeType(metadata.name),
          addedAt: metadata.uploaded,
        ),
      ),
    );
  }

  Future<void> saveProfile(CloudVaultProfile value) {
    if (_fallbackProfile != null || _needsHistoryRecovery)
      throw _recoveryRequired;
    final expected = tree.profileRevision;
    return _run(
      () => _sync.publish(
        _master,
        _codec.newId(),
        const [],
        profile: (value: value, expected: expected),
      ),
    );
  }

  Future<String> createFolder(String name, {String? parentId}) async {
    if (_queue != null) {
      _checkName(name);
      if (parentId == null) _checkTopicName(name);
      final id = _codec.newId();
      await _submit(
        CloudOfflineKind.createFolder,
        const [],
        destination: parentId,
        name: name,
        operationId: id,
      );
      return _operationFolderId(id);
    }
    return _mutate(() async {
      _checkName(name);
      _checkParent(parentId);
      final topic = parentId == null ? await _createNamedTopic(name) : null;
      final id = topic == null ? _codec.newId() : _topicEntryId(topic);
      await _publish([
        CloudEdit.put(
          CloudEntry(id: id, name: name, parentId: parentId, topicId: topic),
        ),
      ]);
      return id;
    });
  }

  Future<String> addFile(
    String name,
    CloudFile file, {
    required String parentId,
  }) => _mutate(() async {
    _checkName(name);
    _checkParent(parentId);
    final id = _codec.newId();
    await _publish([
      CloudEdit.put(
        CloudEntry(id: id, name: name, parentId: parentId, file: file),
      ),
    ]);
    return id;
  });

  Future<void> rename(String id, String name) {
    if (_queue != null) {
      return _submit(CloudOfflineKind.rename, [id], name: name);
    }
    return _mutate(() async {
      _checkName(name);
      final entry = _entry(id);
      if (entry.topicId case final topicId?) {
        _checkTopicName(name);
        await _storage.renameTopic((scope: scope, topicId: topicId), name);
      }
      if (entry.name != name) await _renameEntry(entry, name);
    });
  }

  Future<void> _renameEntry(CloudEntry entry, String name) =>
      _publish([_renamedEntry(entry, name)]);

  CloudEdit _renamedEntry(CloudEntry entry, String name) => CloudEdit.put(
    CloudEntry(
      id: entry.id,
      name: name,
      parentId: entry.parentId,
      topicId: entry.topicId,
      file: entry.file,
      trashed: entry.trashed,
      directKind: entry.directKind,
    ),
    expected: tree.revisionOf(entry.id),
  );

  Future<void> move(String id, {String? parentId}) => _mutate(() async {
    final entry = _entry(id);
    if (entry.parentId == parentId) return;
    _checkDestination(entry, parentId);
    final topic = parentId == null ? await _createTopic(id) : null;
    await _publish([
      CloudEdit.put(
        CloudEntry(
          id: id,
          name: entry.name,
          parentId: parentId,
          topicId: topic,
          file: entry.file,
        ),
        expected: tree.revisionOf(id),
      ),
    ]);
  });

  Future<String> copy(String id, {String? parentId, String? name}) =>
      _mutate(() async {
        final entry = _entry(id);
        _checkDestination(entry, parentId);
        final copyName = name ?? entry.name;
        _checkName(copyName);
        final copies = <String, String>{
          for (final item in _subtree(entry)) item.id: _codec.newId(),
        };
        final newId = copies[id]!;
        final topic = parentId == null ? await _createTopic(newId) : null;
        await _publish([
          for (final item in copies.keys)
            CloudEdit.put(
              CloudEntry(
                id: copies[item]!,
                name: item == id ? copyName : _entry(item).name,
                parentId: item == id ? parentId : copies[_entry(item).parentId],
                topicId: item == id ? topic : null,
                file: _entry(item).file,
              ),
            ),
        ]);
        return newId;
      });

  /// Unlinks an entry and its descendants. Shared encrypted payloads remain
  /// available to other file entries and to recoverable history.
  Future<void> delete(String id) => _mutate(
    () => _publish([
      for (final entry in _subtree(_entry(id)))
        CloudEdit.remove(entry.id, expected: tree.revisionOf(entry.id)!),
    ]),
  );

  Future<void> copyMany(List<String> ids, {String? parentId}) =>
      _submit(CloudOfflineKind.copy, ids, destination: parentId);

  Future<void> moveMany(List<String> ids, {String? parentId}) =>
      _submit(CloudOfflineKind.move, ids, destination: parentId);

  Future<void> trashMany(List<String> ids) =>
      _submit(CloudOfflineKind.trash, ids);

  Future<void> restoreTrash(List<String> ids) =>
      _submit(CloudOfflineKind.restore, ids);

  Future<void> purgeTrash(List<String> ids) => _mutate(() => _purge(ids));

  Future<void> emptyTrash() => _mutate(
    () => _purge(tree.trashedRoots.map((entry) => entry.id).toList()),
  );

  Future<void> _purge(List<String> ids) async {
    final plan = CloudFileOperations(tree).purge(ids);
    final retirements = _retirements(plan.payloads);
    await _publish(plan.edits, retire: retirements);
    await _reclaim(retirements);
  }

  Future<void> _reclaim(List<CloudPayloadRetirement> retirements) async {
    final journal = _journal;
    if (retirements.isEmpty || journal == null) return;
    final sodium = await LocalVault.openSodium();
    final codec = TvlCodec(
      sodium,
      LocalVault.sodiumLibrary(),
      compression: ZstdCodec(LocalVault.zstdLibrary()),
    );
    final collector = CloudPayloadCollection(
      _storage,
      await _transferJournal(),
      codec,
      sodium,
      await journal.directory(),
    );
    for (final ref in retirements.where((ref) => !ref.direct)) {
      final file = (
        topicId: ref.topicId,
        manifestMessageId: ref.manifestMessageId,
      );
      try {
        await collector.collect(
          manifestRef: (
            topic: (scope: scope, topicId: ref.topicId),
            messageId: ref.manifestMessageId,
          ),
          metadataTopic: _sync.topic,
          master: _master,
          stillRetired: () async {
            await _sync.refresh(_master);
            return tree.isPayloadRetired(file);
          },
        );
      } on StorageTransportException {
        // The tombstone remains authoritative when byte cleanup is unavailable.
      }
    }
  }

  Map<String, int?> _revisions(
    Iterable<String> entries,
    String? destination, {
    bool descendants = false,
  }) => {
    for (final id in entries)
      for (final entry in descendants ? _subtree(_entry(id)) : [_entry(id)])
        entry.id: tree.revisionOf(entry.id),
    if (destination != null)
      destination: tree.revisionOf(_entry(destination).id),
  };

  Future<void> _submit(
    CloudOfflineKind kind,
    List<String> entries, {
    String? destination,
    String? name,
    String? operationId,
  }) => _run(() async {
    _checkWritable();
    if (name != null) _checkName(name);
    _checkParent(destination);
    final action = CloudOfflineAction(
      id: operationId ?? _codec.newId(),
      kind: kind,
      entries: entries.toSet(),
      revisions: _revisions(
        entries,
        destination,
        descendants:
            kind == CloudOfflineKind.copy || kind == CloudOfflineKind.move,
      ),
      destinationId: destination,
      name: name,
    );
    if (_queue case final queue?) {
      queue.enqueue(action);
      _updates.add(null);
      if (online) await _drainQueue();
    } else {
      await _sync.refresh(_master);
      if (!action.matches(tree)) throw _conflict;
      await _execute(action);
    }
  });

  Future<void> retryQueued(String id) => _run(() async {
    _checkWritable();
    final queue = _queue!;
    final previous = queue.find(id) ?? (throw _conflict);
    if (online) await _sync.refresh(_master);
    queue.retry(
      id,
      revisions: _revisions(
        previous.entries,
        previous.destinationId,
        descendants:
            previous.kind == CloudOfflineKind.copy ||
            previous.kind == CloudOfflineKind.move,
      ),
      replacementId: tree.hasOperation(id) ? _codec.newId() : null,
    );
    _updates.add(null);
    if (online) await _drainQueue();
  });

  Future<void> discardQueued(String id) => _run(() async {
    final queue = _queue!;
    final action = queue.find(id);
    if (action == null || action.state != CloudOfflineState.conflict) return;
    await _complete(queue, action);
    _updates.add(null);
  });

  Future<void> _complete(
    CloudOfflineQueue queue,
    CloudOfflineAction action,
  ) async {
    queue.remove(action.id);
    if (action.preparedId != null) {
      final staged = await _prepared(action);
      try {
        for (final file in [staged.file, _preparedPreview(staged)]) {
          if (await file.exists()) await file.delete();
        }
      } on FileSystemException {
        // The encrypted payload is no longer retained by active work.
      }
    }
  }

  Future<void> _drainQueue() async {
    final queue = _queue;
    if (queue == null ||
        !online ||
        _closing != null ||
        queue.pending(limit: 1).isEmpty)
      return;
    await _sync.refresh(_master);
    while (online && _closing == null) {
      final pending = queue.pending();
      if (pending.isEmpty) return;
      for (var index = 0; index < pending.length; index++) {
        final action = pending[index];
        // Transfer jobs own their leases and writes; their final metadata is
        // serialized by CloudSync. Structural operations preserve FIFO order.
        if (action.kind == CloudOfflineKind.upload &&
            index + 1 < pending.length &&
            pending[index + 1].kind == CloudOfflineKind.upload) {
          await Future.wait([
            _replay(queue, action),
            _replay(queue, pending[++index]),
          ]);
        } else {
          await _replay(queue, action);
        }
        if (!online || _closing != null) return;
      }
    }
  }

  Future<void> _replay(
    CloudOfflineQueue queue,
    CloudOfflineAction action,
  ) async {
    try {
      if (tree.hasOperation(action.id)) {
        if (tree.hasConflict(action.id)) throw _conflict;
        if (action.destinationId == null &&
            (action.kind == CloudOfflineKind.createFolder ||
                action.kind == CloudOfflineKind.copy ||
                action.kind == CloudOfflineKind.move)) {
          await _nameOperationRoots(action);
        }
      } else {
        if (!action.matches(tree)) throw _conflict;
        queue.markRunning(action.id);
        await _execute(action);
      }
      await _complete(queue, action);
    } on TvlException catch (error) {
      if (error.code != TvlErrorCode.conflict &&
          error.code != TvlErrorCode.invalidFormat &&
          error.code != TvlErrorCode.limitExceeded) {
        rethrow;
      }
      queue.markConflict(action.id);
    } finally {
      _updates.add(null);
    }
  }

  Future<void> _execute(CloudOfflineAction action) async {
    final id = action.id;
    final ops = CloudFileOperations(tree);
    switch (action.kind) {
      case CloudOfflineKind.trash:
      case CloudOfflineKind.restore:
        await _publish(
          ops.trash(
            action.entries,
            restoring: action.kind == CloudOfflineKind.restore,
          ),
          operation: id,
        );
      case CloudOfflineKind.copy:
      case CloudOfflineKind.move:
        final copy = action.kind == CloudOfflineKind.copy;
        var next = 0;
        String newId() => _codec.stableId(_master, 'copy:$id:${next++}');
        final preview = await ops.relocate(
          action.entries,
          copy: copy,
          parentId: action.destinationId,
          name: action.name,
          newId: newId,
          createTopic: (_) async => 0x7fffffff,
          transfer: (entry, destination, _) async {
            final file = entry.file!;
            return (
              topicId: destination,
              manifestMessageId: 0x7fffffffffffffff,
              thumbnailMessageId: 0x7fffffffffffffff,
              size: file.size,
              mimeType: file.mimeType,
              addedAt: file.addedAt,
            );
          },
        );
        if (preview.edits.isEmpty) return;
        // Validate the log envelope before provisioning topics or copying bytes.
        _codec.encode(
          _master,
          id,
          preview.edits,
          retiredPayloads: copy ? const [] : _oldPayloads(preview.edits),
        );
        next = 0;
        final plan = await ops.relocate(
          action.entries,
          copy: copy,
          parentId: action.destinationId,
          name: action.name,
          newId: newId,
          createTopic: (rootId) =>
              _createStableTopic(_codec.stableId(_master, 'topic:$id:$rootId')),
          transfer: (entry, destination, destinationId) =>
              _copyPayload(entry, destination, destinationId, id),
        );
        final retire = copy
            ? const <CloudPayloadRetirement>[]
            : _oldPayloads(plan.edits);
        await _publish(plan.edits, operation: id, retire: retire);
        if (action.destinationId == null) await _nameOperationRoots(action);
        await _reclaim(retire);
      case CloudOfflineKind.rename:
        final entry = _entry(action.entries.single);
        if (!tree.isVisible(entry.id)) throw _conflict;
        final name = action.name!;
        if (entry.name == name) return;
        if (entry.topicId case final topic?) {
          _checkTopicName(name);
          await _storage.renameTopic((scope: scope, topicId: topic), name);
        }
        await _publish([_renamedEntry(entry, name)], operation: id);
      case CloudOfflineKind.createFolder:
        final name = action.name!;
        final item = _operationFolderId(id);
        final parent = action.destinationId;
        final topic = parent == null ? await _createStableTopic(item) : null;
        await _publish([
          CloudEdit.put(
            CloudEntry(id: item, name: name, parentId: parent, topicId: topic),
          ),
        ], operation: id);
        if (parent == null) await _nameOperationRoots(action);
      case CloudOfflineKind.encryptDirect:
      case CloudOfflineKind.encryptDirectAndRemove:
        await _convertDirect(
          action.entries.single,
          operation: id,
          deleteOriginal:
              action.kind == CloudOfflineKind.encryptDirectAndRemove,
        );
      case CloudOfflineKind.upload:
        final parent = action.destinationId!;
        if (!tree.isVisible(parent)) throw _conflict;
        final topic = tree.breadcrumbs(parent).first.topicId!;
        final prepared = await _prepared(action);
        final file = await _uploadVerified(
          id: action.preparedId!,
          topicId: topic,
          parentId: parent,
          fragmentBytes: action.fragmentBytes!,
          prepared: prepared,
          preparedName: action.name,
        );
        final preview = await (await _previewService(_journal!))
            .publishPrepared(_preparedPreview(prepared), (
              scope: scope,
              topicId: topic,
            ));
        await _publish([
          _entryForRevision(file, parent, thumbnail: preview),
        ], operation: id);
    }
  }

  String _operationFolderId(String id) =>
      _codec.stableId(_master, 'folder:$id');

  Future<int> _createStableTopic(String id) async {
    final expected = 'tvl-$id';
    final matches = (await _listTopics()).where(
      (topic) => topic.name == expected,
    );
    if (matches.length > 1) throw _conflict;
    final existing = matches.firstOrNull;
    if (existing != null) {
      if (existing.isGeneral ||
          existing.isHidden ||
          existing.isClosed ||
          tree.hasTopicHistory(existing.ref.topicId))
        throw _conflict;
      return existing.ref.topicId;
    }
    return _createTopic(id);
  }

  Future<void> _nameOperationRoots(CloudOfflineAction action) async {
    final db = _sync.catalog!.database;
    final roots = db.select(
      'SELECT e.id, e.name, e.topic_id FROM cloud_entries e '
      'JOIN cloud_revisions r ON r.id = e.id '
      'JOIN cloud_operations o ON o.message_id = r.revision '
      'WHERE o.id = ? AND e.topic_id IS NOT NULL',
      [action.id],
    );
    if (roots.isEmpty) return;
    final topics = {for (final topic in await _listTopics()) topic.ref: topic};
    for (final root in roots) {
      final ref = (scope: scope, topicId: root['topic_id'] as int);
      final id = root['id'] as String;
      final token = action.kind == CloudOfflineKind.createFolder
          ? id
          : _codec.stableId(_master, 'topic:${action.id}:$id');
      if (topics[ref]?.name != 'tvl-$token') continue;
      final name = root['name'] as String;
      _checkTopicName(name);
      await _storage.renameTopic(ref, name);
    }
  }

  List<CloudPayloadRetirement> _oldPayloads(List<CloudEdit> edits) {
    final changed = {for (final edit in edits) edit.id: edit.entry};
    final candidates = <CloudPayloadRef, CloudFile>{};
    for (final edit in edits) {
      final previous = tree.entries[edit.id];
      final file = previous?.file;
      if (file != null &&
          previous!.directKind == null &&
          file != edit.entry?.file) {
        candidates[_payload(file)] = file;
      }
    }
    return _retirements(
      candidates.values.where(
        (file) => tree.referencingPayload(file).every((entry) {
          if (entry.directKind != null || !changed.containsKey(entry.id))
            return false;
          final after = changed[entry.id]?.file;
          return after == null || _payload(after) != _payload(file);
        }),
      ),
    );
  }

  static CloudPayloadRef _payload(CloudFile file) =>
      (topicId: file.topicId, manifestMessageId: file.manifestMessageId);

  static List<CloudPayloadRetirement> _retirements(Iterable<CloudFile> files) =>
      [
        for (final file in files)
          (
            topicId: file.topicId,
            manifestMessageId: file.manifestMessageId,
            direct: false,
          ),
      ];

  Future<CloudFile> _copyPayload(
    CloudEntry entry,
    int topic,
    String destination,
    String operation,
  ) async {
    final file = entry.file!;
    final id = _codec.stableId(_master, 'transfer:$operation:$destination');
    final restored = await _restoreFile(file);
    try {
      final target = await _uploadVerified(
        id: id,
        topicId: topic,
        fragmentBytes: TvlArchive.defaultFragmentBytes,
        source: restored.files.single.path,
      );
      final destinationRef = target.revisions.single.document.ref;
      final sodium = await LocalVault.openSodium();
      final codec = TvlCodec(sodium, LocalVault.sodiumLibrary());
      final verified = await TelegramManifestMutations(
        _storage,
        codec,
        sodium,
        destinationRef.topic,
        restored.directory,
      ).inspect(destinationRef, masterKey: _master);
      if (verified.manifest.contentHash != restored.manifest.contentHash) {
        throw const TvlException(
          TvlErrorCode.authenticationFailed,
          'Transfer content changed',
        );
      }
      return _entryForRevision(target, destination).entry!.file!;
    } finally {
      await restored.directory.delete(recursive: true);
    }
  }

  Future<TdlibTransferJournalStore> _transferJournal() async {
    final directory = await _journal!.directory();
    final db = _sync.catalog?.database;
    return TdlibTransferJournalStore(
      _storage,
      directory,
      readCache: db == null
          ? null
          : (after, prefix) sync* {
              var position = after;
              while (true) {
                final page = db.select(
                  'SELECT * FROM cloud_transfer_journal '
                  'WHERE message_id > ? AND name LIKE ? '
                  'ORDER BY message_id LIMIT 128',
                  [position, '$prefix%'],
                );
                if (page.isEmpty) return;
                for (final row in page) {
                  position = row['message_id'] as int;
                  yield (
                    document: StorageDocument(
                      ref: (
                        topic: (scope: scope, topicId: row['topic_id'] as int),
                        messageId: position,
                      ),
                      name: row['name'] as String,
                      size: row['size'] as int,
                      sentAt: DateTime.fromMillisecondsSinceEpoch(
                        row['sent_at'] as int,
                        isUtc: true,
                      ),
                    ),
                    bytes: row['bytes'] as Uint8List,
                  );
                }
              }
            },
      onAuthenticated: db == null
          ? null
          : (event) {
              final doc = event.document;
              db.execute(
                'INSERT OR IGNORE INTO cloud_transfer_journal VALUES(?, ?, ?, ?, ?, ?)',
                [
                  doc.ref.messageId,
                  doc.ref.topic.topicId,
                  doc.name,
                  event.bytes.length,
                  doc.sentAt.millisecondsSinceEpoch,
                  event.bytes,
                ],
              );
            },
    );
  }

  Future<RemoteManifestFile> _uploadVerified({
    required String id,
    required int topicId,
    required int fragmentBytes,
    String? parentId,
    String? source,
    DocumentSource? document,
    EncryptedLocalPayload? prepared,
    String? preparedName,
    bool resume = false,
  }) async {
    final journal = _journal ?? (throw _recoveryRequired);
    final topic = (scope: scope, topicId: topicId);
    final jobs = TelegramUploadJobs(journal, _storage);
    final store = await _transferJournal();
    final job = resume
        ? await jobs.resumeUnlocked(
            master: _master,
            topic: topic,
            metadataTopic: _sync.topic,
            fileId: id,
            source: source,
            document: document,
            journalStore: store,
          )
        : await jobs.startUnlocked(
            master: _master,
            topic: topic,
            metadataTopic: _sync.topic,
            fileId: id,
            parentId: parentId,
            effectiveFragmentBytes: fragmentBytes,
            source: source,
            document: document,
            prepared: prepared,
            preparedName: preparedName,
            journalStore: store,
          );
    final messageId = job.manifestMessageId;
    if (job.status != UploadResult.done || messageId == null) {
      throw const StorageTransportException(
        StorageTransportProblem.outcomeUnknown,
      );
    }
    return _verifyManifest(topic, messageId, id);
  }

  Future<RemoteManifestFile> _verifyManifest(
    StorageTopicRef topic,
    int message,
    String id,
  ) async {
    final candidate = await _storage.inspectDocument((
      topic: topic,
      messageId: message,
    ));
    final file = await (await _index(
      topic,
    )).inspect(candidate, masterKey: _master);
    if (file.status != RemoteManifestStatus.authenticated ||
        file.objectId != id) {
      throw const TvlException(
        TvlErrorCode.authenticationFailed,
        'Could not verify uploaded manifest',
      );
    }
    return file;
  }

  Future<List<CloudPendingUpload>> pendingTransfers() =>
      _run(() => _readTransfers(includeFinished: false));

  Future<List<CloudPendingUpload>> _readTransfers({
    required bool includeFinished,
  }) async {
    final journal = _journal;
    if (journal == null || !online || _storage is! TransferJournalHistory)
      return [];
    final jobs = TelegramUploadJobs(journal, _storage);
    final store = await _transferJournal();
    final pending = <CloudPendingUpload>[];
    for (final root in tree.childrenOf(null)) {
      final target = (scope: scope, topicId: root.topicId!);
      final entries = await jobs.listUnlocked(
        master: _master,
        topic: target,
        metadataTopic: _sync.topic,
        journalStore: store,
      );
      for (final job in entries) {
        if (job.parentId != null &&
            (includeFinished || !tree.hasEntryHistory(job.fileId))) {
          pending.add(job);
        }
      }
    }
    return pending;
  }

  Future<void> resumeTransfer(
    CloudPendingUpload pending, {
    String? path,
    DocumentSource? document,
  }) => _mutate(() => _finishTransfer(pending, path: path, document: document));

  Future<void> _resumeVerifiedTransfers() async {
    for (final transfer in await _readTransfers(includeFinished: false)) {
      if (_closing != null || !online) return;
      if (transfer.manifestMessageId == null) continue;
      try {
        await _finishTransfer(transfer);
      } on TvlException catch (error) {
        if (error.code != TvlErrorCode.conflict &&
            error.code != TvlErrorCode.authenticationFailed)
          rethrow;
        // Leave this transfer visible for manual recovery.
      }
    }
  }

  Future<void> _finishTransfer(
    CloudPendingUpload pending, {
    String? path,
    DocumentSource? document,
  }) async {
    if (tree.hasEntryHistory(pending.fileId)) return;
    final parent = pending.parentId;
    if (parent == null ||
        !tree.isVisible(parent) ||
        tree.breadcrumbs(parent).first.topicId != pending.topicId) {
      throw _conflict;
    }
    final topic = (scope: scope, topicId: pending.topicId);
    final file = pending.manifestMessageId == null
        ? await _uploadVerified(
            id: pending.fileId,
            topicId: topic.topicId,
            fragmentBytes: TvlArchive.defaultFragmentBytes,
            source: path,
            document: document,
            resume: true,
          )
        : await _verifyManifest(
            topic,
            pending.manifestMessageId!,
            pending.fileId,
          );
    await _publish([
      _entryForRevision(file, parent),
    ], operation: pending.fileId);
  }

  Future<File> exportDirect(CloudEntry entry) => _run(() async {
    final current = _entry(entry.id);
    if (current.file != entry.file || current.directKind != entry.directKind) {
      throw _conflict;
    }
    final catalog = _sync.catalog ?? (throw _recoveryRequired);
    final transport = _storage;
    final ref = CloudDirectFiles.reference(scope, current);
    return _borrowDirect(
      ref,
      transport,
      () => CloudDirectFiles(transport, catalog, scope).openPlain(current),
    );
  });

  Future<File> _borrowDirect(
    StorageDocumentRef ref,
    StorageTransport transport,
    Future<File> Function() open,
  ) async {
    if (_directDownloads[ref] case final cached?) {
      _directDownloads[ref] = (
        transport: cached.transport,
        file: cached.file,
        leases: cached.leases + 1,
      );
      return cached.file;
    }
    final file = await open();
    _directDownloads[ref] = (transport: transport, file: file, leases: 1);
    return file;
  }

  Future<void> releaseDirect(CloudEntry entry) => _closing != null
      ? Future<void>.value()
      : _run(() => _releaseDirect(CloudDirectFiles.reference(scope, entry)));

  Future<void> _releaseDirect(StorageDocumentRef ref) async {
    final cached = _directDownloads[ref];
    if (cached == null) return;
    if (cached.leases > 1) {
      _directDownloads[ref] = (
        transport: cached.transport,
        file: cached.file,
        leases: cached.leases - 1,
      );
    } else {
      _directDownloads.remove(ref);
      await cached.transport.releaseDownloadedDocument(ref);
    }
  }

  Future<ui.Image?> thumbnailDirect(CloudEntry entry) async {
    final file = entry.file;
    if (file == null ||
        entry.directKind != CloudDirectKind.plain ||
        !file.mimeType.startsWith('image/') ||
        file.size > 8 * 1024 * 1024 ||
        !online ||
        _closing != null)
      return null;
    var opened = false;
    try {
      final source = await exportDirect(entry);
      opened = true;
      final codec = await ui.instantiateImageCodec(
        await source.readAsBytes(),
        targetWidth: 512,
        allowUpscaling: false,
      );
      try {
        return (await codec.getNextFrame()).image;
      } finally {
        codec.dispose();
      }
    } on Exception {
      return null;
    } finally {
      if (opened) await releaseDirect(entry);
    }
  }

  Future<void> encryptDirect(String id, {bool deleteOriginal = false}) =>
      _run(() async {
        _checkWritable();
        if (!online)
          throw const StorageTransportException(
            StorageTransportProblem.unavailable,
          );
        final entry = _entry(id);
        if (!tree.isVisible(id) || entry.directKind != CloudDirectKind.plain) {
          throw _conflict;
        }
        final operation = _codec.stableId(
          _master,
          'encrypt:${entry.file!.manifestMessageId}:$id',
        );
        final queue = _queue ?? (throw _recoveryRequired);
        if (queue.find(operation) == null) {
          queue.enqueue(
            CloudOfflineAction(
              id: operation,
              kind: deleteOriginal
                  ? CloudOfflineKind.encryptDirectAndRemove
                  : CloudOfflineKind.encryptDirect,
              entries: [id],
              revisions: _revisions([id], null),
            ),
          );
        }
        _updates.add(null);
        await _drainQueue();
      });

  Future<void> _convertDirect(
    String id, {
    required String operation,
    required bool deleteOriginal,
  }) async {
    final entry = _entry(id);
    if (!tree.isVisible(id) || entry.directKind != CloudDirectKind.plain) {
      throw _conflict;
    }
    final file = entry.file!;
    final catalog = _sync.catalog ?? (throw _recoveryRequired);
    final transport = _storage;
    final direct = CloudDirectFiles(transport, catalog, scope);
    final ref = CloudDirectFiles.reference(scope, entry);
    final upload = _codec.stableId(_master, 'encrypt:${ref.messageId}:$id');
    final parent = entry.parentId!;
    final topic = tree.breadcrumbs(parent).first.topicId!;
    final original = await transport.inspectDocument(
      ref,
      includeNonstandardName: true,
    );
    final plain = await _borrowDirect(
      ref,
      transport,
      () => direct.openPlain(entry),
    );
    final source = FileDocumentSource(plain, entry.name, file.size);
    try {
      final verified = await _uploadVerified(
        id: upload,
        topicId: topic,
        fragmentBytes: TvlArchive.defaultFragmentBytes,
        document: source,
      );
      final canDelete =
          deleteOriginal &&
          transport is ExternalStorageDocuments &&
          original.size == file.size &&
          original.remoteIdentity != null &&
          tree.referencingPayload(file).every((other) => other.id == id);
      if (canDelete) {
        _prepareExternalDeletions(catalog);
        catalog.database.execute(
          'INSERT OR IGNORE INTO cloud_external_deletions VALUES (?, ?, ?, ?, ?, ?)',
          [
            operation,
            ref.topic.topicId,
            ref.messageId,
            original.name,
            file.size,
            original.remoteIdentity,
          ],
        );
      }
      final converted = _entryForRevision(verified, parent).entry!;
      await _publish(
        [
          CloudEdit.put(
            CloudEntry(
              id: entry.id,
              name: entry.name,
              parentId: parent,
              file: converted.file,
            ),
            expected: tree.revisionOf(entry.id),
          ),
        ],
        operation: operation,
        retire: [
          if (canDelete)
            (
              topicId: file.topicId,
              manifestMessageId: file.manifestMessageId,
              direct: true,
            ),
        ],
      );
      if (canDelete) await _drainExternalDeletions();
    } finally {
      await source.close();
      await _releaseDirect(ref);
    }
  }

  static void _prepareExternalDeletions(CloudCatalog catalog) =>
      catalog.database.execute(
        'CREATE TABLE IF NOT EXISTS cloud_external_deletions ('
        'operation TEXT PRIMARY KEY, topic INTEGER NOT NULL, '
        'message INTEGER NOT NULL, name TEXT NOT NULL, size INTEGER NOT NULL, '
        'identity TEXT NOT NULL)',
      );

  Future<void> _drainExternalDeletions() async {
    final catalog = _sync.catalog;
    final transport = _storage;
    if (catalog == null || transport is! ExternalStorageDocuments) return;
    _prepareExternalDeletions(catalog);
    final db = catalog.database;
    final rows = db.select(
      'SELECT d.* FROM cloud_external_deletions d '
      'JOIN cloud_operations o ON o.id = d.operation LIMIT 32',
    );
    for (final row in rows) {
      final operation = row['operation'] as String;
      final ref = (
        topic: (scope: scope, topicId: row['topic'] as int),
        messageId: row['message'] as int,
      );
      final payload = (
        topicId: ref.topic.topicId,
        manifestMessageId: ref.messageId,
      );
      if (!tree.hasConflict(operation) && tree.isPayloadRetired(payload)) {
        try {
          await (transport as ExternalStorageDocuments).deleteExternalDocument(
            ref,
            confirmed: true,
            expectedName: row['name'] as String,
            expectedSize: row['size'] as int,
            expectedRemoteIdentity: row['identity'] as String,
          );
        } on StorageTransportException catch (error) {
          if (error.problem != StorageTransportProblem.notFound &&
              error.problem != StorageTransportProblem.forbidden)
            rethrow;
        }
      }
      db.execute('DELETE FROM cloud_external_deletions WHERE operation = ?', [
        operation,
      ]);
    }
  }

  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    _refreshTimer?.cancel();
    await _remote?.cancel();
    await _pending;
    _master.dispose();
    for (final ref in _directDownloads.keys.toList()) {
      try {
        await _directDownloads
            .remove(ref)
            ?.transport
            .releaseDownloadedDocument(ref);
      } on StorageTransportException {
        // TDLib owns the cache and may already be disconnected.
      }
    }
    try {
      (await _previews)?.close();
    } on Exception {
      // No preview cache was created.
    }
    if (_ownsCatalog) _sync.close();
    await _updates.close();
  }

  Future<T> _run<T>(Future<T> Function() action) {
    if (_closing != null) throw StateError('Vault is locked');
    final result = _pending.then((_) async {
      final previous = tree.lastMessageId;
      try {
        return await action();
      } finally {
        if (tree.lastMessageId != previous) _updates.add(null);
      }
    });
    _pending = result.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return result;
  }

  Future<T> _mutate<T>(Future<T> Function() action) => _run(() async {
    _checkWritable();
    await _sync.refresh(_master);
    return action();
  });

  void _checkWritable() {
    if (_fallbackProfile != null || _needsHistoryRecovery)
      throw _recoveryRequired;
  }

  Future<void> _publish(
    List<CloudEdit> edits, {
    String? operation,
    List<CloudPayloadRetirement> retire = const [],
  }) => edits.isEmpty
      ? Future.value()
      : _sync.publish(
          _master,
          operation ?? _codec.newId(),
          edits,
          retiredPayloads: retire,
        );

  CloudEntry _entry(String id) => tree.entries[id] ?? (throw _conflict);

  Iterable<CloudEntry> _subtree(CloudEntry entry) sync* {
    final pending = [entry];
    while (pending.isNotEmpty) {
      final current = pending.removeLast();
      yield current;
      pending.addAll(tree.childrenOf(current.id));
    }
  }

  void _checkParent(String? parentId) {
    if (parentId != null && !_entry(parentId).isFolder) throw _conflict;
  }

  void _checkDestination(CloudEntry entry, String? parentId) {
    _checkParent(parentId);
    if (parentId == null
        ? !entry.isFolder
        : tree
              .breadcrumbs(parentId)
              .any((ancestor) => ancestor.id == entry.id)) {
      throw _conflict;
    }
  }

  Future<int> _createTopic(String id) => _provisionTopic('tvl-$id');

  Future<int> _createNamedTopic(String name) {
    _checkTopicName(name);
    return _provisionTopic(name);
  }

  Future<int> _provisionTopic(String name) async {
    final topic = await _storage.createTopic(scope, name);
    if (topic.ref.scope != _sync.topic.scope ||
        topic.ref.topicId <= 0 ||
        tree.hasTopicHistory(topic.ref.topicId) ||
        _isSystemTopic(topic) ||
        topic.isGeneral ||
        topic.isClosed) {
      throw const StorageTransportException(
        StorageTransportProblem.malformedResponse,
      );
    }
    return topic.ref.topicId;
  }

  static void _checkTopicName(String name) {
    final title = name.trim();
    if (title.runes.length > 128 ||
        title == '_backend' ||
        title == 'Tevelum Vault Index' ||
        title == cloudSnapshotTopicName ||
        _provisionalName.hasMatch(title)) {
      throw const TvlException(
        TvlErrorCode.invalidFormat,
        'Invalid Telegram topic name',
      );
    }
  }

  static void _checkName(String name) {
    if (!CloudEntry.validName(name)) {
      throw const TvlException(
        TvlErrorCode.invalidFormat,
        'Invalid cloud entry name',
      );
    }
  }

  static const _conflict = TvlException(
    TvlErrorCode.conflict,
    'The cloud folder changed',
  );
}
