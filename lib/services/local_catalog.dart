import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:sodium/sodium.dart';
import 'package:tvl_core/tvl_core.dart';

import '../adapters/platform/document_sources.dart';
import '../adapters/sqlite/native_sqlite.dart';
import '../adapters/sqlite/catalog_repository.dart';
import 'encrypted_local_payload.dart';
import 'forum_folders.dart';
import '../adapters/sqlite/remote_catalog.dart';
import 'local_vault.dart';
import 'remote_transfer_journal.dart';
import 'storage_transport.dart';
import 'telegram_direct_files.dart';

enum _Action {
  children,
  search,
  create,
  rename,
  move,
  delete,
  putFile,
  topicPlacements,
  topicsInFolder,
  moveTopics,
  sealFolder,
  openFolder,
  sealChanges,
  openChanges,
  newFolderId,
  deriveTransferId,
  removeMissingTopics,
  topicIds,
  cachedManifests,
  cachedDirectFiles,
  putDirectFiles,
  trashFiles,
  cachedTopics,
  sealForumSnapshot,
  checkpointTransfers,
  openForumSnapshot,
  readForumState,
  writeForumState,
  syncKey,
  readThumbnail,
  writeThumbnail,
  readSync,
  recordSync,
  close,
}

typedef _Request = ({
  _Action action,
  Map<String, Object?> data,
  SendPort reply,
});

/// Owns the single catalog worker for an unlocked local workspace.
final class LocalCatalog {
  LocalCatalog._(this._port);

  final SendPort _port;
  bool _closed = false;
  final _closedSignal = Completer<void>();
  Future<void> get whenClosed => _closedSignal.future;

  static Future<LocalCatalog> unlock(LocalVault vault, String password) async {
    final root = await vault.directory();
    final wrapper = await vault.readWrapper();
    final receive = ReceivePort();
    final isolate = await Isolate.spawn(
      _worker,
      (root.path, wrapper, password, receive.sendPort),
      onError: receive.sendPort,
      onExit: receive.sendPort,
    );
    try {
      final response = await receive.first.timeout(const Duration(seconds: 30));
      if (response is SendPort) return LocalCatalog._(response);
      isolate.kill();
      if (response is TvlException) throw response;
      if (response is CatalogException) throw response;
      throw const TvlException(TvlErrorCode.ioFailure, 'Catalog unavailable');
    } on TimeoutException {
      isolate.kill();
      rethrow;
    } finally {
      receive.close();
    }
  }

  Future<List<CatalogItem>> children(
    CatalogItemKind kind, {
    String? parent,
    CatalogCursor? after,
  }) => _request(_Action.children, {
    'kind': kind,
    'parent': parent,
    'after': after,
  });

  Future<List<CatalogItem>> search(String text, {CatalogSearchCursor? after}) =>
      _request(_Action.search, {'text': text, 'after': after});

  Future<void> createFolder(String name, {String? parent}) =>
      _request(_Action.create, {'name': name, 'parent': parent});

  Future<void> renameFolder(String id, String name) =>
      _request(_Action.rename, {'id': id, 'name': name});

  Future<void> moveFolder(String id, {String? parent, required int order}) =>
      _request(_Action.move, {'id': id, 'parent': parent, 'order': order});

  Future<void> deleteFolder(String id) => _request(_Action.delete, {'id': id});

  Future<List<String>> topicIds(int accountId, String chat) =>
      _request(_Action.topicIds, {'accountId': accountId, 'chat': chat});

  Future<void> removeMissingTopics({
    required int accountId,
    required String chat,
    required Set<String> present,
  }) => _request(_Action.removeMissingTopics, {
    'accountId': accountId,
    'chat': chat,
    'present': present,
  });

  Future<String> newFolderId() => _request(_Action.newFolderId, {});

  Future<String> deriveTransferId(String operation, String object) => _request(
    _Action.deriveTransferId,
    {'operation': operation, 'object': object},
  );

  Future<({String name, Uint8List bytes})> sealForumFolder(
    int chat,
    ForumFolderRecord record,
  ) => _request(_Action.sealFolder, {'chat': chat, 'record': record});

  Future<ForumFolderRecord> openForumFolder(
    int chat,
    String name,
    Uint8List bytes,
  ) => _request(_Action.openFolder, {
    'chat': chat,
    'name': name,
    'bytes': bytes,
  });

  Future<Map<String, TopicPlacement>> topicPlacements({
    required int accountId,
    required String chat,
    required List<String> topicIds,
  }) => _request(_Action.topicPlacements, {
    'accountId': accountId,
    'chat': chat,
    'topicIds': topicIds,
  });

  Future<List<CatalogCursor>> topicsInFolder({
    required int accountId,
    required String chat,
    String? parent,
    CatalogCursor? after,
  }) => _request(_Action.topicsInFolder, {
    'accountId': accountId,
    'chat': chat,
    'parent': parent,
    'after': after,
  });

  Future<void> moveTopics({
    required int accountId,
    required String chat,
    required List<String> topicIds,
    String? parent,
  }) => _request(_Action.moveTopics, {
    'accountId': accountId,
    'chat': chat,
    'topicIds': topicIds,
    'parent': parent,
  });

  Future<void> putFile(TvlManifest manifest, {String? parent}) =>
      _request(_Action.putFile, {
        'id': manifest.objectId,
        'name': manifest.name,
        'mime': manifest.mime,
        'size': manifest.size,
        'uploaded': manifest.uploaded,
        'modified': manifest.modified,
        'parent': parent,
      });

  Future<StoragePage<CachedRemoteManifest, RemoteCatalogCursor>>
  cachedManifests(StorageTopicRef topic, {RemoteCatalogCursor? after}) =>
      _request(_Action.cachedManifests, {'topic': topic, 'after': after});

  Future<StoragePage<CachedDirectFile, int>> cachedDirectFiles(
    StorageTopicRef topic, {
    int? after,
  }) => _request(_Action.cachedDirectFiles, {'topic': topic, 'after': after});

  Future<void> putDirectFiles(
    StorageTopicRef topic,
    List<CachedDirectFile> files, {
    List<int> removed = const [],
  }) => _request(_Action.putDirectFiles, {
    'topic': topic,
    'files': files,
    'removed': removed,
  });

  Future<Map<String, ({String? name, bool deleted})>> trashFiles(
    StorageTopicRef topic,
    Set<String> ids,
  ) => _request(_Action.trashFiles, {'topic': topic, 'ids': ids});

  Future<StoragePage<int, int>> cachedTopics(
    StorageScope scope, {
    int? after,
  }) => _request(_Action.cachedTopics, {'scope': scope, 'after': after});

  Future<({String name, Uint8List bytes})> sealForumSnapshot(
    StorageScope scope,
    String state, {
    Object? journal,
  }) => _request(_Action.sealForumSnapshot, {
    'scope': scope,
    'state': state,
    'journal': journal,
  });

  Future<TransferJournalCheckpoint> transferCheckpoint(
    StorageScope scope,
  ) async {
    final raw = await _request<String?>(_Action.readForumState, {
      'scope': scope,
      'transfer': true,
    });
    return TransferJournalCheckpoint.parse(
      scope,
      raw == null ? [] : jsonDecode(raw),
    );
  }

  Future<TransferJournalCheckpoint> checkpointTransfers(
    StorageScope scope,
    List<int> topics,
    List<TransferJournalEntry> delta,
  ) => _request(_Action.checkpointTransfers, {
    'scope': scope,
    'topics': topics,
    'delta': delta,
  });

  Future<String> openForumSnapshot(
    StorageScope scope,
    String name,
    Uint8List bytes, {
    bool restore = false,
  }) async =>
      (await readForumSnapshot(scope, name, bytes, restore: restore)).state;

  Future<({String state, int version, int transferCursor, String? digest})>
  readForumSnapshot(
    StorageScope scope,
    String name,
    Uint8List bytes, {
    bool restore = false,
    bool fingerprint = false,
  }) => _request(_Action.openForumSnapshot, {
    'scope': scope,
    'name': name,
    'bytes': bytes,
    'restore': restore,
    'fingerprint': fingerprint,
  });

  Future<String?> readForumState(StorageScope scope) =>
      _request(_Action.readForumState, {'scope': scope});

  Future<void> writeForumState(StorageScope scope, String state) =>
      _request(_Action.writeForumState, {'scope': scope, 'state': state});

  bool get isOpen => !_closed;

  Future<String?> readForumPending(StorageScope scope) =>
      _request(_Action.readForumState, {'scope': scope, 'pending': true});

  Future<void> writeForumPending(StorageScope scope, String state) => _request(
    _Action.writeForumState,
    {'scope': scope, 'state': state, 'pending': true},
  );

  Future<({String name, Uint8List bytes})> sealForumChanges(
    int chat,
    ForumChangeBatch batch,
  ) => _request(_Action.sealChanges, {'chat': chat, 'batch': batch});

  Future<Object> openForumChanges(int chat, String name, Uint8List bytes) =>
      _request(_Action.openChanges, {
        'chat': chat,
        'name': name,
        'bytes': bytes,
      });

  Future<void> retainPayload(
    EncryptedLocalPayload payload,
    DocumentSource source,
  ) => _withKey(
    (codec, key) => payload.save(source, codec, key, isOpen: () => isOpen),
  );

  Future<Uint8List?> readThumbnail(String id) =>
      _request(_Action.readThumbnail, {'id': id});

  Future<void> writeThumbnail(String id, Uint8List bytes) =>
      _request(_Action.writeThumbnail, {
        'id': id,
        'bytes': TransferableTypedData.fromList([bytes]),
      });

  Future<Uint8List> previewPayload(EncryptedLocalPayload payload) async {
    if (payload.size > 16 * 1024 * 1024) {
      throw const TvlException(
        TvlErrorCode.limitExceeded,
        'Offline preview size',
      );
    }
    return _withKey((codec, key) async {
      final bytes = Uint8List(payload.size);
      var offset = 0;
      try {
        await for (final chunk in payload.open(codec, key)) {
          if (!isOpen) throw StateError('Catalog is closed');
          bytes.setRange(offset, offset + chunk.length, chunk);
          offset += chunk.length;
        }
        return bytes;
      } catch (_) {
        bytes.fillRange(0, offset, 0);
        rethrow;
      }
    });
  }

  Future<void> exportPayload(EncryptedLocalPayload payload, File destination) =>
      _withKey((codec, key) async {
        final output = await destination.open(mode: FileMode.writeOnly);
        try {
          await for (final chunk in payload.open(codec, key)) {
            if (!isOpen) throw StateError('Catalog is closed');
            await output.writeFrom(chunk);
          }
          if (!isOpen) throw StateError('Catalog is closed');
          await output.flush();
        } finally {
          await output.close();
        }
      });

  Future<T> _withKey<T>(Future<T> Function(TvlCodec, SecureKey) use) async {
    final sodium = await LocalVault.openSodium();
    final bytes = (await syncKey()).materialize().asUint8List();
    try {
      if (!isOpen) throw StateError('Catalog is closed');
      final key = sodium.secureCopy(bytes);
      bytes.fillRange(0, bytes.length, 0);
      try {
        return await use(TvlCodec(sodium, LocalVault.sodiumLibrary()), key);
      } finally {
        key.dispose();
      }
    } finally {
      bytes.fillRange(0, bytes.length, 0);
    }
  }

  /// Provides a one-use native-memory transfer to an authenticated sync worker.
  Future<TransferableTypedData> syncKey() =>
      _request(_Action.syncKey, const {});

  Future<DateTime?> lastSync(StorageScope scope) =>
      _request(_Action.readSync, {'scope': scope});

  Future<void> recordSync(StorageScope scope, DateTime completedAt) =>
      _request(_Action.recordSync, {'scope': scope, 'time': completedAt});

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _closedSignal.complete();
    await _request<void>(_Action.close, const {});
  }

  Future<T> _request<T>(_Action action, Map<String, Object?> arguments) async {
    if (_closed && action != _Action.close) {
      throw StateError('Catalog is closed');
    }
    final receive = ReceivePort();
    try {
      final _Request request = (
        action: action,
        data: arguments,
        reply: receive.sendPort,
      );
      _port.send(request);
      final response = await receive.first.timeout(const Duration(seconds: 30));
      if (response is Exception) throw response;
      return response as T;
    } finally {
      receive.close();
    }
  }

  static Future<void> _worker(
    (String, Uint8List, String, SendPort) setup,
  ) async {
    final (root, wrapper, password, reply) = setup;
    CatalogRepository? repository;
    ReceivePort? commands;
    SecureKey? ownedMaster;
    try {
      final sodium = await LocalVault.openSodium();
      final master = ownedMaster = TvlVaultCrypto(
        sodium,
      ).unwrap(wrapper, password);
      final workspace = _hex(
        sodium.crypto
            .genericHash(
              message: TvlKeyDomains.vault(),
              key: master,
              outLen: 32,
            )
            .take(16),
      );
      final installation = await installationId(
        Directory(root),
        sodium.randombytes.buf(16),
      );
      configureNativeSqlite();
      repository = CatalogRepository.open(
        path: _path(root, 'catalog.sqlite3'),
        sodium: sodium,
        masterKey: master,
        installationId: installation,
        workspace: workspace,
      );
      TvlCodec? codec;
      final active = repository;
      final remotePath = _path(root, 'remote-catalog.sqlite3');
      SqliteRemoteCatalog remote(
        StorageTopicRef topic, {
        bool readOnly = false,
      }) => SqliteRemoteCatalog.open(
        path: remotePath,
        sodium: sodium,
        masterKey: master,
        installationId: installation,
        workspace: workspace,
        topic: topic,
        readOnly: readOnly,
      );
      const snapshotRowLimit = 100000;
      commands = ReceivePort();
      reply.send(commands.sendPort);
      await for (final request in commands.cast<_Request>()) {
        final (:action, :data, reply: response) = request;
        if (action == _Action.close) {
          active.close();
          repository = null;
          response.send(null);
          break;
        }
        try {
          final Object? result;
          switch (action) {
            case _Action.children:
              result = active.listChildren(
                data['kind'] as CatalogItemKind,
                parent: data['parent'] as String?,
                after: data['after'] as CatalogCursor?,
              );
            case _Action.search:
              result = active.search(
                data['text']! as String,
                after: data['after'] as CatalogSearchCursor?,
              );
            case _Action.create:
              active.createFolder(
                id: _hex(sodium.randombytes.buf(16)),
                name: data['name']! as String,
                parent: data['parent'] as String?,
              );
              result = null;
            case _Action.rename:
              active.renameFolder(
                data['id']! as String,
                data['name']! as String,
              );
              result = null;
            case _Action.move:
              active.moveFolder(
                data['id']! as String,
                parent: data['parent'] as String?,
                order: data['order']! as int,
              );
              result = null;
            case _Action.delete:
              active.deleteFolder(data['id']! as String);
              result = null;
            case _Action.putFile:
              active.putFile(
                id: data['id']! as String,
                name: data['name']! as String,
                mime: data['mime'] as String?,
                size: data['size'] as int?,
                uploaded: data['uploaded'] as DateTime?,
                modified: data['modified'] as DateTime?,
                parent: data['parent'] as String?,
              );
              result = null;
            case _Action.topicPlacements:
              result = active.topicPlacements(
                accountId: data['accountId']! as int,
                chat: data['chat']! as String,
                topicIds: data['topicIds']! as List<String>,
              );
            case _Action.topicsInFolder:
              result = active.topicsInFolder(
                accountId: data['accountId']! as int,
                chat: data['chat']! as String,
                parent: data['parent'] as String?,
                after: data['after'] as CatalogCursor?,
              );
            case _Action.moveTopics:
              active.moveTopics(
                accountId: data['accountId']! as int,
                chat: data['chat']! as String,
                topicIds: data['topicIds']! as List<String>,
                parent: data['parent'] as String?,
              );
              result = null;
            case _Action.topicIds:
              result = active.topicIds(
                data['accountId']! as int,
                data['chat']! as String,
              );
            case _Action.removeMissingTopics:
              active.removeMissingTopics(
                accountId: data['accountId']! as int,
                chat: data['chat']! as String,
                present: data['present']! as Set<String>,
              );
              result = null;
            case _Action.newFolderId:
              result = _hex(sodium.randombytes.buf(16));
            case _Action.deriveTransferId:
              result = _hex(
                sodium.crypto.genericHash(
                  message: Uint8List.fromList(
                    utf8.encode(
                      'tevelum-transfer-v1/${data['operation']}/${data['object']}',
                    ),
                  ),
                  outLen: 16,
                ),
              );
            case _Action.sealFolder:
              result = await ForumFolderRecord.seal(
                data['record']! as ForumFolderRecord,
                chat: data['chat']! as int,
                codec: codec ??= TvlCodec(sodium, LocalVault.sodiumLibrary()),
                sodium: sodium,
                key: master,
              );
            case _Action.openFolder:
              result = await ForumFolderRecord.open(
                data['name']! as String,
                data['bytes']! as Uint8List,
                chat: data['chat']! as int,
                codec: codec ??= TvlCodec(sodium, LocalVault.sodiumLibrary()),
                key: master,
              );
            case _Action.sealChanges:
              result = await (data['batch'] as ForumChangeBatch).seal(
                data['chat'] as int,
                codec ??= TvlCodec(sodium, LocalVault.sodiumLibrary()),
                master,
              );
            case _Action.openChanges:
              result = await ForumChangeBatch.open(
                data['name'] as String,
                data['bytes'] as Uint8List,
                data['chat'] as int,
                codec ??= TvlCodec(sodium, LocalVault.sodiumLibrary()),
                master,
              );
            case _Action.cachedManifests:
              if (!File(remotePath).existsSync()) {
                result =
                    const StoragePage<
                      CachedRemoteManifest,
                      RemoteCatalogCursor
                    >([], null);
              } else {
                final selected = remote(
                  data['topic'] as StorageTopicRef,
                  readOnly: true,
                );
                try {
                  result = selected.readPage(
                    after: data['after'] as RemoteCatalogCursor?,
                  );
                } finally {
                  selected.close();
                }
              }
            case _Action.cachedDirectFiles:
              if (!File(remotePath).existsSync()) {
                result = const StoragePage<CachedDirectFile, int>([], null);
              } else {
                final selected = remote(
                  data['topic'] as StorageTopicRef,
                  readOnly: true,
                );
                try {
                  result = selected.readDirectFiles(
                    after: data['after'] as int?,
                  );
                } finally {
                  selected.close();
                }
              }
            case _Action.putDirectFiles:
              final selected = remote(data['topic'] as StorageTopicRef);
              try {
                selected.putDirectFiles(
                  data['files'] as List<CachedDirectFile>,
                  removed: data['removed'] as List<int>,
                );
              } finally {
                selected.close();
              }
              result = null;
            case _Action.trashFiles:
              final lookup = <String, ({String? name, bool deleted})>{};
              if (File(remotePath).existsSync()) {
                final selected = remote(
                  data['topic'] as StorageTopicRef,
                  readOnly: true,
                );
                try {
                  for (final id in data['ids'] as Set<String>) {
                    final manifest = selected.lookupTrashFile(id);
                    final message = TelegramDirectFiles.messageId(id);
                    final direct = message == null
                        ? null
                        : selected.readDirectFile(message)?.document;
                    lookup[id] =
                        manifest.name == null &&
                            !manifest.deleted &&
                            direct != null &&
                            TelegramDirectFiles.id(direct) == id
                        ? (name: direct.name, deleted: false)
                        : manifest;
                  }
                } finally {
                  selected.close();
                }
              }
              result = lookup;
            case _Action.cachedTopics:
              result = File(remotePath).existsSync()
                  ? SqliteRemoteCatalog.readTopics(
                      path: remotePath,
                      sodium: sodium,
                      masterKey: master,
                      installationId: installation,
                      workspace: workspace,
                      scope: data['scope'] as StorageScope,
                      after: data['after'] as int?,
                    )
                  : const StoragePage<int, int>([], null);
            case _Action.checkpointTransfers:
              final scope = data['scope'] as StorageScope;
              final raw = active.readForumState(scope, transfer: true);
              final existing = TransferJournalCheckpoint.parse(
                scope,
                raw == null ? [] : jsonDecode(raw),
              );
              final entries = <int, TransferJournalEntry>{
                for (final entry in existing.entries)
                  entry.document.ref.messageId: entry,
              };
              for (final entry in data['delta'] as List<TransferJournalEntry>) {
                entries.putIfAbsent(entry.document.ref.messageId, () => entry);
              }
              final ids = entries.keys.toList()..sort();
              final validated = TransferJournalCheckpoint(
                await RemoteTransferJournal.validateCheckpoint(
                  scope,
                  data['topics'] as List<int>,
                  ids.map((id) => entries[id]!),
                  codec ??= TvlCodec(sodium, LocalVault.sodiumLibrary()),
                  sodium,
                  master,
                ),
              );
              active.writeForumState(
                scope,
                jsonEncode(validated.encode()),
                transfer: true,
              );
              result = validated;
            case _Action.sealForumSnapshot:
              final scope = data['scope'] as StorageScope;
              final state = data['state'] as String;
              final forum = ForumFolders(null, scope)..loadState(state);
              var entries = const <Object?>[];
              if (File(remotePath).existsSync()) {
                final selected = remote((
                  scope: scope,
                  topicId: forumRootTopicId,
                ), readOnly: true);
                try {
                  entries = selected.exportSnapshot(
                    includeTopic: (id) => !forum.isSystemTopic(id),
                    limit: snapshotRowLimit,
                  );
                } finally {
                  selected.close();
                }
              }
              result = await ForumFolderRecord.sealSnapshot(
                jsonEncode([
                  if (data['journal'] != null) 3 else 2,
                  state,
                  entries,
                  if (data['journal'] case final journal?) journal,
                ]),
                chat: scope.chatId,
                codec: codec ??= TvlCodec(sodium, LocalVault.sodiumLibrary()),
                sodium: sodium,
                key: master,
              );
            case _Action.openForumSnapshot:
              final scope = data['scope'] as StorageScope;
              final payload = await ForumFolderRecord.openSnapshot(
                data['name'] as String,
                data['bytes'] as Uint8List,
                chat: scope.chatId,
                codec: codec ??= TvlCodec(sodium, LocalVault.sodiumLibrary()),
                key: master,
              );
              final parsed = jsonDecode(payload);
              final (version, state, entries, journal) = switch (parsed) {
                [String state, List<Object?> entries] => (
                  1,
                  state,
                  entries,
                  null,
                ),
                [2, String state, List<Object?> entries] => (
                  2,
                  state,
                  entries,
                  null,
                ),
                [3, String state, List<Object?> entries, final journal] => (
                  3,
                  state,
                  entries,
                  journal,
                ),
                _ => throw const FormatException('Invalid catalog snapshot'),
              };
              final legacy = version == 1;
              final forum = ForumFolders(null, scope)..loadState(state);
              TransferJournalCheckpoint? checkpoint;
              if (version == 3) {
                final candidate = TransferJournalCheckpoint.parse(
                  scope,
                  journal,
                );
                final verified = await RemoteTransferJournal.validateCheckpoint(
                  scope,
                  forum.topicIds,
                  candidate.entries,
                  codec,
                  sodium,
                  master,
                );
                if (verified.length != candidate.entries.length) {
                  throw const FormatException(
                    'Unverified snapshot transfer entry',
                  );
                }
                checkpoint = candidate;
              }
              final topics =
                  <
                    int,
                    (List<Object?>, List<Object?>, RemoteCatalogSyncMarker?)
                  >{};
              var remaining = snapshotRowLimit;
              for (final entry in entries) {
                final (id, manifests, direct, marker) = switch (entry) {
                  [int id, List<Object?> rows] when legacy => (
                    id,
                    rows,
                    const <Object?>[],
                    null,
                  ),
                  [int id, List<Object?> manifests, List<Object?> direct]
                      when !legacy =>
                    (id, manifests, direct, null),
                  [
                    int id,
                    List<Object?> manifests,
                    List<Object?> direct,
                    [int highManifest, int? highDirect],
                  ]
                      when !legacy &&
                          highManifest >= 0 &&
                          (highDirect == null || highDirect >= 0) =>
                    (
                      id,
                      manifests,
                      direct,
                      (manifest: highManifest, direct: highDirect),
                    ),
                  _ => throw const FormatException('Invalid snapshot topic'),
                };
                final count = manifests.length + direct.length;
                if (id <= 0 ||
                    topics.containsKey(id) ||
                    count > remaining ||
                    (!legacy && forum.isSystemTopic(id))) {
                  throw const FormatException('Invalid snapshot topic');
                }
                var last = 0;
                for (final row in manifests) {
                  final (message, _, fields) =
                      SqliteRemoteCatalog.validateSnapshotRow(row);
                  if (message <= last || (legacy && fields.length == 1)) {
                    throw const FormatException(
                      'Invalid snapshot manifest order',
                    );
                  }
                  last = message;
                }
                last = 0;
                for (final row in direct) {
                  final (message, _) =
                      SqliteRemoteCatalog.validateDirectSnapshotRow(row);
                  if (message <= last) {
                    throw const FormatException(
                      'Invalid snapshot direct file order',
                    );
                  }
                  last = message;
                }
                topics[id] = (manifests, direct, marker);
                remaining -= count;
              }
              if (data['restore'] == true && topics.isNotEmpty) {
                final selected = remote((
                  scope: scope,
                  topicId: forumRootTopicId,
                ));
                try {
                  selected.importSnapshot(topics);
                } finally {
                  selected.close();
                }
              }
              if (data['restore'] == true && checkpoint != null) {
                final raw = active.readForumState(scope, transfer: true);
                final local = TransferJournalCheckpoint.parse(
                  scope,
                  raw == null ? [] : jsonDecode(raw),
                );
                final known = <int, TransferJournalEntry>{
                  for (final entry in checkpoint.entries)
                    entry.document.ref.messageId: entry,
                  for (final entry in local.entries)
                    entry.document.ref.messageId: entry,
                };
                final ordered = known.keys.toList()..sort();
                final combined = TransferJournalCheckpoint(
                  ordered.map((id) => known[id]!).toList(),
                );
                active.writeForumState(
                  scope,
                  jsonEncode(combined.encode()),
                  transfer: true,
                );
              }
              result = (
                state: state,
                version: version,
                transferCursor: checkpoint?.cursor ?? 0,
                digest: data['fingerprint'] == true
                    ? sha256.convert(utf8.encode(payload)).toString()
                    : null,
              );
            case _Action.readForumState:
              result = active.readForumState(
                data['scope'] as StorageScope,
                pending: data['pending'] == true,
                transfer: data['transfer'] == true,
              );
            case _Action.writeForumState:
              active.writeForumState(
                data['scope'] as StorageScope,
                data['state'] as String,
                pending: data['pending'] == true,
              );
              result = null;
            case _Action.syncKey:
              result = master.runUnlockedSync(
                (bytes) => TransferableTypedData.fromList([bytes]),
              );
            case _Action.readThumbnail:
              result = active.readThumbnail(data['id'] as String);
            case _Action.writeThumbnail:
              final bytes = (data['bytes'] as TransferableTypedData)
                  .materialize()
                  .asUint8List();
              try {
                active.writeThumbnail(data['id'] as String, bytes);
              } finally {
                bytes.fillRange(0, bytes.length, 0);
              }
              result = null;
            case _Action.readSync:
              result = active.lastSync(data['scope'] as StorageScope);
            case _Action.recordSync:
              active.recordSync(
                data['scope'] as StorageScope,
                data['time'] as DateTime,
              );
              result = null;
            case _Action.close:
              throw StateError('Catalog has already stopped');
          }
          response.send(result);
        } on FormatException catch (error) {
          response.send(error);
        } on TvlException catch (error) {
          response.send(error);
        } on CatalogException catch (error) {
          response.send(error);
        } on Object {
          response.send(
            const TvlException(
              TvlErrorCode.ioFailure,
              'Catalog operation failed',
            ),
          );
        }
      }
    } on TvlException catch (error) {
      reply.send(error);
    } on CatalogException catch (error) {
      reply.send(error);
    } on Object {
      reply.send(
        const TvlException(TvlErrorCode.ioFailure, 'Catalog unavailable'),
      );
    } finally {
      ownedMaster?.dispose();
      repository?.close();
      commands?.close();
    }
  }

  static Future<Uint8List> installationId(
    Directory root,
    Uint8List fresh,
  ) async {
    final target = File(_path(root.path, 'installation-id'));
    final lock = await File('${target.path}.lock').open(mode: FileMode.append);
    try {
      await lock.lock(FileLock.blockingExclusive);
      if (await target.exists()) {
        final source = await target.open();
        try {
          final bytes = await source.read(17);
          if (bytes.length != 16) {
            throw const CatalogException(CatalogError.corrupt);
          }
          return bytes;
        } finally {
          await source.close();
        }
      }
      final stage = await root.createTemp('catalog-stage-');
      try {
        final file = File(_path(stage.path, 'installation-id'));
        await file.writeAsBytes(fresh, flush: true);
        await file.rename(target.path);
        return fresh;
      } finally {
        await stage.delete(recursive: true);
      }
    } finally {
      await lock.close();
    }
  }

  static String _path(String parent, String name) =>
      '$parent${Platform.pathSeparator}$name';

  static String _hex(Iterable<int> bytes) =>
      bytes.map((value) => value.toRadixString(16).padLeft(2, '0')).join();
}
