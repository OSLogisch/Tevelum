import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:path_provider/path_provider.dart';
import 'package:sodium/sodium_sumo.dart';
import 'package:tvl_core/tvl_core.dart';

import '../adapters/platform/document_sources.dart';
import '../adapters/platform/native_telegram_storage.dart';
import '../adapters/sqlite/catalog_repository.dart';
import 'cloud_metadata.dart';
import 'cloud_sync.dart';
import 'cloud_thumbnail.dart';
import 'cloud_tree.dart';
import 'local_vault.dart';
import 'local_catalog.dart';
import 'provider_archive.dart';
import 'remote_manifest_index.dart';
import 'storage_transport.dart';
import 'telegram_restore.dart';
import 'telegram_upload_jobs.dart';
import 'upload_coordinator.dart';

/// Owns the in-memory master key for an unlocked vault and batches changes so
/// an operation either appears in full on every device or reports a conflict.
final class CloudVaultSession {
  CloudVaultSession(
    this._storage,
    this._sync,
    this._codec,
    SecureKey master, {
    LocalVault? journal,
    bool watch = false,
    StorageTopicRef? backupTopic,
    CloudVaultProfile? fallbackProfile,
  }) : _fallbackProfile = fallbackProfile,
       _backupTopic = backupTopic,
       _journal = journal,
       _master = master.copy() {
    if (watch) {
      _remote = _storage
          .changes(scope)
          .listen(_scheduleRefresh, onError: (Object _) {});
    }
  }

  final StorageTransport _storage;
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
  Future<CloudThumbnail>? _previews;

  CloudTree get tree => _sync.tree;
  StorageScope get scope => _sync.topic.scope;
  Stream<void> get updates => _updates.stream;
  String newGalleryId() => _codec.newId();

  Future<void> refresh({bool discoverTopics = true}) => _run(() async {
    if (_fallbackProfile != null) return;
    await _sync.refresh(_master);
    if (discoverTopics && tree.profile != null) await _synchronizeTopics();
  });

  void _scheduleRefresh(StorageChange change) {
    if (change.scope != scope ||
        _closing != null ||
        !(change.kind == StorageChangeKind.topic ||
            change.kind == StorageChangeKind.removed ||
            (change.kind == StorageChangeKind.document &&
                change.topicId == _sync.topic.topicId))) {
      return;
    }
    _refreshTimer?.cancel();
    _refreshTimer = Timer(const Duration(milliseconds: 400), () {
      if (_closing == null) {
        unawaited(refresh().then<void>((_) {}, onError: (Object _) {}));
      }
    });
  }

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
    const batch = 100;
    for (var offset = 0; offset < edits.length; offset += batch) {
      await _publish(edits.skip(offset).take(batch).toList());
    }
    await _sync.publish(
      _master,
      _codec.newId(),
      const [],
      profile: (
        value: tree.profile ?? fallback,
        expected: tree.profileRevision,
      ),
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
      topic.name == 'Tevelum Vault Index';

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
  }) => _mutate(() async {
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
        (sodium) => CloudThumbnail(sodium, _storage, local.directory),
      );

  Future<ProviderArchiveArtifacts> restore(CloudFile file) => _run(() async {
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
    return TelegramRestore(_storage, archive, sodium, cache).restore(
      manifestRef: (
        topic: (scope: scope, topicId: file.topicId),
        messageId: file.manifestMessageId,
      ),
      masterKey: _master,
    );
  });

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
    if (_fallbackProfile != null) throw _recoveryRequired;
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

  Future<String> createFolder(String name, {String? parentId}) =>
      _mutate(() async {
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

  Future<void> rename(String id, String name) => _mutate(() async {
    _checkName(name);
    final entry = _entry(id);
    if (entry.topicId case final topicId?) {
      _checkTopicName(name);
      await _storage.renameTopic((scope: scope, topicId: topicId), name);
    }
    if (entry.name != name) await _renameEntry(entry, name);
  });

  Future<void> _renameEntry(CloudEntry entry, String name) => _publish([
    CloudEdit.put(
      CloudEntry(
        id: entry.id,
        name: name,
        parentId: entry.parentId,
        topicId: entry.topicId,
        file: entry.file,
      ),
      expected: tree.revisionOf(entry.id),
    ),
  ]);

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

  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    _refreshTimer?.cancel();
    await _remote?.cancel();
    await _pending;
    _master.dispose();
    try {
      (await _previews)?.close();
    } on Exception {
      // No preview cache was created.
    }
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
    if (_fallbackProfile != null) throw _recoveryRequired;
    await _sync.refresh(_master);
    return action();
  });

  Future<void> _publish(List<CloudEdit> edits) =>
      _sync.publish(_master, _codec.newId(), edits);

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
