import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:sodium/sodium.dart';
import 'package:tvl_core/tvl_core.dart';

import '../adapters/sqlite/native_sqlite.dart';
import '../adapters/sqlite/catalog_repository.dart';
import 'backup_service.dart';
import 'catalog_installation.dart';
import 'local_vault.dart';
import 'remote_manifest_index.dart';
import 'storage_transport.dart';
import 'telegram_backup_jobs.dart';
import 'vault_operation_credential.dart';
import 'vault_quick_access.dart';

enum _Action {
  children,
  search,
  folderPath,
  setFavorite,
  setFolderIcon,
  setFolderGallery,
  galleryThumbnail,
  removeTelegramFile,
  create,
  rename,
  move,
  delete,
  putFile,
  recordTelegramFiles,
  moveFiles,
  setFilesHidden,
  hiddenFiles,
  setFilesTrashed,
  trashedFiles,
  syncTrash,
  topicPlacements,
  topicsInFolder,
  moveTopics,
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

  static Future<LocalCatalog> unlock(LocalVault vault, String password) =>
      _open(vault, password);

  static Future<LocalCatalog> unlockWithCredential(
    LocalVault vault,
    VaultOperationCredential credential,
  ) => _open(vault, VaultOperationCredential.workerInput(null, credential));

  static Future<LocalCatalog> unlockWithDeviceProtection(
    LocalVault vault,
    VaultQuickAccess access,
  ) async {
    final record = await access.read();
    if (record == null) {
      throw const TvlException(
        TvlErrorCode.ioFailure,
        'Device access unavailable',
      );
    }
    final TransferableTypedData credential;
    try {
      credential = TransferableTypedData.fromList([record]);
    } finally {
      record.fillRange(0, record.length, 0);
    }
    return _open(vault, credential);
  }

  static Future<LocalCatalog> _open(LocalVault vault, Object credential) async {
    final root = await vault.directory();
    final wrapper = await vault.readWrapper();
    final receive = ReceivePort();
    final isolate = await Isolate.spawn(
      _worker,
      (root.path, wrapper, credential, receive.sendPort),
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
    StorageScope? trashScope,
  }) => _request(_Action.children, {
    'kind': kind,
    'parent': parent,
    'after': after,
    'trashScope': trashScope,
  });

  Future<List<CatalogItem>> search(
    String text, {
    CatalogSearchCursor? after,
    StorageScope? trashScope,
  }) => _request(_Action.search, {
    'text': text,
    'after': after,
    'trashScope': trashScope,
  });

  Future<List<CatalogItem>> folderPath(String? id) =>
      _request(_Action.folderPath, {'id': id});

  Future<void> setFavorite(CatalogItem item, bool favorite) => _request(
    _Action.setFavorite,
    {'kind': item.kind, 'id': item.id, 'favorite': favorite},
  );

  Future<void> setFolderIcon(String id, CatalogFolderIcon? icon) =>
      _request(_Action.setFolderIcon, {'id': id, 'icon': icon});

  Future<void> setFolderGallery(String id, bool enabled) =>
      _request(_Action.setFolderGallery, {'id': id, 'enabled': enabled});

  Future<Uint8List?> galleryThumbnail(String id, {StorageScope? scope}) =>
      _request(_Action.galleryThumbnail, {'id': id, 'scope': scope});

  Future<void> removeTelegramFile(StorageDocumentRef ref) =>
      _request(_Action.removeTelegramFile, {'ref': ref});

  Future<void> createFolder(String name, {String? parent}) =>
      _request(_Action.create, {'name': name, 'parent': parent});

  Future<void> renameFolder(String id, String name) =>
      _request(_Action.rename, {'id': id, 'name': name});

  Future<void> moveFolder(String id, {String? parent, required int order}) =>
      _request(_Action.move, {'id': id, 'parent': parent, 'order': order});

  Future<void> deleteFolder(String id) => _request(_Action.delete, {'id': id});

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

  Future<bool> syncTrash(
    StorageTransport storage,
    StorageTopicRef topic,
    Directory privateBackups, {
    bool Function()? isActive,
  }) => TelegramBackupJobs.relayTrashSync(
    storage,
    topic,
    (events) => _request(_Action.syncTrash, {
      'events': events,
      'topic': topic,
      'privateBackups': privateBackups.path,
    }, timeout: null),
    isActive: isActive,
  );

  Future<void> setFilesTrashed(
    StorageScope scope,
    List<String> ids,
    bool trashed,
  ) => _request(_Action.setFilesTrashed, {
    'scope': scope,
    'ids': ids,
    'trashed': trashed,
  });

  Future<List<CatalogTrashItem>> trashedFiles(
    StorageScope scope, {
    String? after,
  }) => _request(_Action.trashedFiles, {'scope': scope, 'after': after});

  Future<void> setFilesHidden(List<String> ids, bool hidden) =>
      _request(_Action.setFilesHidden, {'ids': ids, 'hidden': hidden});

  Future<List<CatalogItem>> hiddenFiles({String? after, StorageScope? scope}) =>
      _request(_Action.hiddenFiles, {'after': after, 'scope': scope});

  Future<void> moveFiles(List<String> ids, {String? parent}) =>
      _request(_Action.moveFiles, {'ids': ids, 'parent': parent});

  Future<int> recordTelegramFiles(
    StorageTopicRef topic,
    List<RemoteManifestFile> rows,
  ) {
    final records = <CatalogTelegramFile>[];
    for (final row in rows) {
      if (row.status != RemoteManifestStatus.authenticated) continue;
      final revision = row.revisions.single;
      final metadata = revision.manifest;
      records.add((
        id: row.objectId,
        name: metadata.name,
        mime: metadata.mime,
        size: metadata.size,
        uploaded: metadata.uploaded,
        modified: metadata.modified,
        source: revision.document.ref,
      ));
    }
    if (records.isEmpty) return Future.value(0);
    return _request(_Action.recordTelegramFiles, {
      'topic': topic,
      'files': records,
    });
  }

  Future<void> putFile(
    TvlManifest manifest, {
    String? parent,
    Uint8List? thumbnail,
    StorageDocumentRef? telegramSource,
  }) => _request(_Action.putFile, {
    'id': manifest.objectId,
    'name': manifest.name,
    'mime': manifest.mime,
    'size': manifest.size,
    'uploaded': manifest.uploaded,
    'modified': manifest.modified,
    'thumbnail': thumbnail,
    'telegramSource': telegramSource,
    'parent': parent,
  });

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _request<void>(_Action.close, const {});
  }

  Future<T> _request<T>(
    _Action action,
    Map<String, Object?> arguments, {
    Duration? timeout = const Duration(seconds: 30),
  }) async {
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
      final result = receive.first;
      final response = await (timeout == null
          ? result
          : result.timeout(timeout));
      if (response is Exception) throw response;
      return response as T;
    } finally {
      receive.close();
    }
  }

  static Future<void> _worker(
    (String, Uint8List, Object, SendPort) setup,
  ) async {
    final (root, wrapper, credential, reply) = setup;
    CatalogRepository? repository;
    ReceivePort? commands;
    SecureKey? masterKey;
    try {
      final sodium = await LocalVault.openSodium();
      final master = credential is String
          ? TvlVaultCrypto(sodium).unwrap(wrapper, credential)
          : VaultQuickAccess.unwrap(
              sodium,
              wrapper,
              (credential as TransferableTypedData).materialize().asUint8List(),
            );
      masterKey = master;
      final workspace = _hex(
        sodium.crypto
            .genericHash(
              message: TvlKeyDomains.vault(),
              key: master,
              outLen: 32,
            )
            .take(16),
      );
      final installation = await catalogInstallationId(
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
      final active = repository;
      commands = ReceivePort();
      reply.send(commands.sendPort);
      Future<void>? syncing;
      await for (final request in commands.cast<_Request>()) {
        final (:action, :data, reply: response) = request;
        if (action == _Action.close) {
          await syncing;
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
                trashScope: data['trashScope'] as StorageScope?,
              );
            case _Action.search:
              result = active.search(
                data['text']! as String,
                after: data['after'] as CatalogSearchCursor?,
                trashScope: data['trashScope'] as StorageScope?,
              );
            case _Action.folderPath:
              result = active.folderPath(data['id'] as String?);
            case _Action.setFavorite:
              active.setFavorite(
                data['kind']! as CatalogItemKind,
                data['id']! as String,
                data['favorite']! as bool,
              );
              result = null;
            case _Action.setFolderIcon:
              active.setFolderIcon(
                data['id']! as String,
                data['icon'] as CatalogFolderIcon?,
              );
              result = null;
            case _Action.setFolderGallery:
              active.setFolderGallery(
                data['id']! as String,
                data['enabled']! as bool,
              );
              result = null;
            case _Action.galleryThumbnail:
              result = active.galleryThumbnail(
                data['id']! as String,
                scope: data['scope'] as StorageScope?,
              );
            case _Action.removeTelegramFile:
              active.removeTelegramFile(data['ref']! as StorageDocumentRef);
              result = null;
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
            case _Action.syncTrash:
              if (syncing != null) {
                throw const BackupActionException(
                  BackupActionError.operationInProgress,
                );
              }
              syncing =
                  TelegramBackupJobs.syncUnlockedTrash(
                        events: data['events']! as SendPort,
                        topic: data['topic']! as StorageTopicRef,
                        privateBackups: Directory(
                          data['privateBackups']! as String,
                        ),
                        repository: active,
                        sodium: sodium,
                        master: master,
                        device: _hex(installation),
                      )
                      .then<void>(
                        response.send,
                        onError: (Object error) => response.send(
                          error is Exception
                              ? error
                              : const TvlException(
                                  TvlErrorCode.ioFailure,
                                  'Trash sync failed',
                                ),
                        ),
                      )
                      .whenComplete(() => syncing = null);
              continue;
            case _Action.setFilesTrashed:
              active.setFilesTrashed(
                data['scope']! as StorageScope,
                data['ids']! as List<String>,
                data['trashed']! as bool,
              );
              result = null;
            case _Action.trashedFiles:
              result = active.listTrashedFiles(
                data['scope']! as StorageScope,
                after: data['after'] as String?,
              );
            case _Action.setFilesHidden:
              active.setFilesHidden(
                data['ids']! as List<String>,
                data['hidden']! as bool,
              );
              result = null;
            case _Action.hiddenFiles:
              result = active.listHiddenFiles(
                after: data['after'] as String?,
                scope: data['scope'] as StorageScope?,
              );
            case _Action.moveFiles:
              active.moveFiles(
                data['ids']! as List<String>,
                parent: data['parent'] as String?,
              );
              result = null;
            case _Action.recordTelegramFiles:
              result = active.recordTelegramFiles(
                data['topic']! as StorageTopicRef,
                data['files']! as List<CatalogTelegramFile>,
              );
            case _Action.putFile:
              active.putFile(
                id: data['id']! as String,
                name: data['name']! as String,
                mime: data['mime'] as String?,
                size: data['size'] as int?,
                uploaded: data['uploaded'] as DateTime?,
                modified: data['modified'] as DateTime?,
                parent: data['parent'] as String?,
                thumbnail: data['thumbnail'] as Uint8List?,
                telegramSource: data['telegramSource'] as StorageDocumentRef?,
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
            case _Action.close:
              throw StateError('Catalog has already stopped');
          }
          response.send(result);
        } on BackupActionException catch (error) {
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
      repository?.close();
      commands?.close();
      masterKey?.dispose();
    }
  }

  static String _path(String parent, String name) =>
      '$parent${Platform.pathSeparator}$name';

  static String _hex(Iterable<int> bytes) =>
      bytes.map((value) => value.toRadixString(16).padLeft(2, '0')).join();
}
