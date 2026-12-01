import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:sodium/sodium.dart';
import 'package:tvl_core/tvl_core.dart';

import '../adapters/sqlite/catalog_repository.dart';
import '../adapters/sqlite/native_sqlite.dart';
import '../adapters/sqlite/sqlite_backup_catalog.dart';
import '../adapters/telegram/tdlib_backup_transport.dart';
import 'backup_local_copies.dart';
import 'backup_service.dart';
import 'local_archive_inputs.dart';
import 'catalog_installation.dart';
import 'local_vault.dart';
import 'vault_operation_credential.dart';
import 'storage_transport.dart';
import 'vault_library.dart';

enum _Action { history, overview, save, load }

enum _Remote { topics, list, inspect, download, release, send }

typedef _Request = ({
  SendPort reply,
  _Remote action,
  StorageTopicRef? topic,
  StorageTopicCursor? topicCursor,
  int? id,
  String? path,
  int? maxBytes,
});
typedef _Input = ({
  SendPort events,
  String root,
  String privateBackups,
  Object credential,
  Uint8List wrapper,
  StorageTopicRef topic,
  _Action action,
  Set<String>? acceptedHeads,
  String? snapshotId,
  int? confirmedDirtyRevision,
});

typedef _RecoveryHistoryInput = ({
  SendPort events,
  StorageTopicRef topic,
  Uint8List wrapper,
  String password,
});

typedef TelegramBackupOverview = ({
  BackupHistory history,
  bool dirty,
  String? baseline,
});

/// Keeps catalog transactions, local staging and crypto in a worker. Telegram
/// requests stay on the isolate that owns the authenticated storage transport.
final class TelegramBackupJobs {
  TelegramBackupJobs(
    this._vault,
    this._storage, {
    required StorageTopicRef topic,
    required Directory privateBackupDirectory,
  }) : _topic = topic,
       _directory = privateBackupDirectory;

  final LocalVault _vault;
  final StorageTransport _storage;
  final StorageTopicRef _topic;
  final Directory _directory;
  bool _running = false;

  /// Relays scoped Telegram calls from an already unlocked catalog worker.
  static Future<bool> relayTrashSync(
    StorageTransport storage,
    StorageTopicRef topic,
    Future<bool> Function(SendPort events) run, {
    bool Function()? isActive,
  }) async {
    final events = ReceivePort();
    final requests = events
        .asyncMap((event) async {
          if (event is! _Request) return;
          if (event.action != _Remote.release && isActive?.call() == false) {
            event.reply.send(_outOfScope);
            return;
          }
          await _serveBackupRequest(storage, topic.scope, topic, event);
        })
        .listen((_) {});
    try {
      return await run(events.sendPort);
    } finally {
      events.close();
      await requests.cancel();
    }
  }

  static Future<bool> syncUnlockedTrash({
    required SendPort events,
    required StorageTopicRef topic,
    required Directory privateBackups,
    required CatalogRepository repository,
    required Sodium sodium,
    required SecureKey master,
    required String device,
  }) async {
    if (await FileSystemEntity.type(privateBackups.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      throw _unavailable;
    }
    final outgoing = await _subdirectory(privateBackups, 'outgoing');
    final precaution = await _subdirectory(privateBackups, 'precautions');
    final chat = topic.scope.chatId.toString();
    return BackupService(
      catalog: SqliteBackupCatalog(
        repository,
        accountId: topic.scope.accountId,
        chat: chat,
      ),
      transport: TdlibBackupTransport(
        _WorkerStorage(events, topic),
        topic,
        outgoing,
      ),
      localCopies: FileBackupLocalCopies(precaution),
      sodium: sodium,
      codec: TvlCodec(sodium, LocalVault.sodiumLibrary()),
      masterKey: master,
      vault: repository.workspace,
      chat: chat,
      device: device,
    ).syncTrash();
  }

  /// Verifies remote history before a recovered vault exists on this device.
  static Future<BackupHistory> recoveryHistory({
    required StorageTransport storage,
    required StorageTopicRef topic,
    required Uint8List wrapper,
    required String password,
  }) => _runBackupWorker<BackupHistory, _RecoveryHistoryInput>(
    storage,
    topic.scope,
    _executeRecoveryHistory,
    (events) =>
        (events: events, topic: topic, wrapper: wrapper, password: password),
    boundTopic: topic,
  );

  static Future<void> _executeRecoveryHistory(_RecoveryHistoryInput input) =>
      _completeBackupWorker(input.events, () async {
        final sodium = await LocalVault.openSodium();
        final key = TvlVaultCrypto(
          sodium,
        ).unwrap(input.wrapper, input.password);
        try {
          return await BackupService.readHistory(
            transport: TdlibBackupTransport.readOnly(
              _WorkerStorage(input.events, input.topic),
              input.topic,
            ),
            codec: TvlCodec(sodium, LocalVault.sodiumLibrary()),
            sodium: sodium,
            masterKey: key,
            vault: _vaultId(sodium, key),
            chat: input.topic.scope.chatId.toString(),
          );
        } finally {
          key.dispose();
        }
      });

  Future<BackupHistory> history({
    String? password,
    VaultOperationCredential? credential,
  }) => _run(
    VaultOperationCredential.workerInput(password, credential),
    _Action.history,
  );

  Future<TelegramBackupOverview> overview({
    String? password,
    VaultOperationCredential? credential,
  }) => _run(
    VaultOperationCredential.workerInput(password, credential),
    _Action.overview,
  );

  Future<BackupSaveResult> save({
    String? password,
    VaultOperationCredential? credential,
    Set<String>? acceptedHeads,
  }) => _run(
    VaultOperationCredential.workerInput(password, credential),
    _Action.save,
    acceptedHeads: acceptedHeads,
  );

  Future<BackupLoadResult> load({
    String? password,
    VaultOperationCredential? credential,
    String? snapshotId,
    int? confirmedDirtyRevision,
  }) => _run(
    VaultOperationCredential.workerInput(password, credential),
    _Action.load,
    snapshotId: snapshotId,
    confirmedDirtyRevision: confirmedDirtyRevision,
  );

  Future<T> _run<T>(
    Object credential,
    _Action action, {
    Set<String>? acceptedHeads,
    String? snapshotId,
    int? confirmedDirtyRevision,
  }) async {
    if (_running) {
      throw const BackupActionException(BackupActionError.operationInProgress);
    }
    _running = true;
    try {
      if (_topic.scope.accountId <= 0 ||
          _topic.scope.chatId >= 0 ||
          _topic.topicId < 0) {
        throw const StorageTransportException(
          StorageTransportProblem.outOfScope,
        );
      }
      final root = await _vault.directory();
      final wrapper = await _vault.readWrapper();
      return await _runBackupWorker<T, _Input>(
        _storage,
        _topic.scope,
        _execute,
        (events) => (
          events: events,
          root: root.path,
          privateBackups: _directory.path,
          credential: credential,
          wrapper: wrapper,
          topic: _topic,
          action: action,
          acceptedHeads: acceptedHeads == null ? null : Set.of(acceptedHeads),
          snapshotId: snapshotId,
          confirmedDirtyRevision: confirmedDirtyRevision,
        ),
        boundTopic: _topic,
      );
    } finally {
      _running = false;
    }
  }

  static Future<void> _execute(_Input input) =>
      _completeBackupWorker(input.events, () => _process(input));

  static Future<Object> _process(_Input input) async {
    final sodium = await LocalVault.openSodium();
    final master = VaultOperationCredential.unwrap(
      sodium,
      input.wrapper,
      input.credential,
    );
    try {
      final workspace = _vaultId(sodium, master);
      final installation = await catalogInstallationId(
        Directory(input.root),
        sodium.randombytes.buf(16),
      );
      final privateRoot = Directory(input.privateBackups);
      if (await FileSystemEntity.type(privateRoot.path, followLinks: false) !=
          FileSystemEntityType.directory)
        throw _unavailable;
      final outgoing = await _subdirectory(privateRoot, 'outgoing');
      final precaution = await _subdirectory(privateRoot, 'precautions');
      configureNativeSqlite();
      final repository = CatalogRepository.open(
        path: '${input.root}${Platform.pathSeparator}catalog.sqlite3',
        sodium: sodium,
        masterKey: master,
        installationId: installation,
        workspace: workspace,
      );
      try {
        final chat = '${input.topic.scope.chatId}';
        final display = await VaultLibrary.readDisplay(Directory(input.root));
        final catalog = SqliteBackupCatalog(
          repository,
          accountId: input.topic.scope.accountId,
          chat: chat,
        );
        final service = BackupService(
          catalog: catalog,
          transport: TdlibBackupTransport(
            _WorkerStorage(input.events, input.topic),
            input.topic,
            outgoing,
          ),
          localCopies: FileBackupLocalCopies(precaution),
          sodium: sodium,
          codec: TvlCodec(sodium, LocalVault.sodiumLibrary()),
          masterKey: master,
          vault: workspace,
          chat: chat,
          device: LocalArchiveInputs.hex(installation),
          vaultDisplay: display == null
              ? null
              : (name: display.name, icon: display.icon.name),
        );
        return switch (input.action) {
          _Action.history => await service.history(),
          _Action.overview => await _overview(service, catalog),
          _Action.save => await service.save(
            acceptedHeads: input.acceptedHeads,
          ),
          _Action.load => await service.load(
            snapshotId: input.snapshotId,
            confirmedDirtyRevision: input.confirmedDirtyRevision,
          ),
        };
      } finally {
        repository.close();
      }
    } finally {
      master.dispose();
    }
  }

  static Future<TelegramBackupOverview> _overview(
    BackupService service,
    BackupCatalog catalog,
  ) async {
    final history = await service.history();
    final tree = await catalog.readTree();
    return (
      history: history,
      dirty: tree.dirty,
      baseline: tree.remoteBaselineId,
    );
  }

  static Future<Directory> _subdirectory(Directory root, String name) async {
    final directory = Directory('${root.path}${Platform.pathSeparator}$name');
    if (await FileSystemEntity.type(directory.path, followLinks: false) ==
        FileSystemEntityType.notFound) {
      await directory.create();
    }
    if (await FileSystemEntity.type(directory.path, followLinks: false) !=
        FileSystemEntityType.directory)
      throw _unavailable;
    return directory;
  }
}

final class _WorkerStorage
    implements StorageTransport, BoundedStorageDownloads {
  const _WorkerStorage(this._events, this._topic);

  final SendPort _events;
  final StorageTopicRef _topic;

  void _check(StorageTopicRef topic) {
    if (topic != _topic) {
      throw const StorageTransportException(StorageTransportProblem.outOfScope);
    }
  }

  Future<T> _request<T>(
    _Remote action, {
    int? id,
    String? path,
    int? maxBytes,
  }) => _requestStorage<T>(
    _events,
    action,
    topic: _topic,
    id: id,
    path: path,
    maxBytes: maxBytes,
  );

  @override
  Future<StoragePage<StorageDocument, int>> listDocuments(
    StorageTopicRef topic, {
    int? cursor,
    String? fileName,
    bool includeNonstandardNames = false,
  }) {
    _check(topic);
    return _request(_Remote.list, id: cursor);
  }

  @override
  Future<StorageDocument> inspectDocument(
    StorageDocumentRef ref, {
    bool includeNonstandardName = false,
  }) {
    _check(ref.topic);
    return _request(_Remote.inspect, id: ref.messageId);
  }

  @override
  Future<File> downloadDocument(
    StorageDocumentRef ref, {
    bool includeNonstandardName = false,
  }) => downloadDocumentBounded(
    ref,
    maxBytes: TvlHeader.maxFragmentBytes,
    includeNonstandardName: includeNonstandardName,
  );

  @override
  Future<File> downloadDocumentBounded(
    StorageDocumentRef ref, {
    required int maxBytes,
    bool includeNonstandardName = false,
  }) async {
    _check(ref.topic);
    return File(
      await _request<String>(
        _Remote.download,
        id: ref.messageId,
        maxBytes: maxBytes,
      ),
    );
  }

  @override
  Future<void> releaseDownloadedDocument(StorageDocumentRef ref) {
    _check(ref.topic);
    return _request<Null>(_Remote.release, id: ref.messageId);
  }

  @override
  Future<StorageSendReceipt> sendDocument(
    StorageTopicRef topic,
    File staged,
  ) async {
    _check(topic);
    final document = await _request<StorageDocument>(
      _Remote.send,
      path: staged.path,
    );
    return StorageSendReceipt(
      null,
      Future.value(document),
      alreadyConfirmed: document,
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

typedef BackupDiscoveryResult = ({
  List<StorageTopic> candidates,
  bool incomplete,
});

typedef _DiscoveryInput = ({
  SendPort events,
  StorageScope scope,
  Object credential,
  Uint8List wrapper,
});

/// Finds topics with an authenticated snapshot for the selected chat and
/// unlocked vault. This read-only action does not bind a candidate or open the
/// local catalog. The caller chooses among the returned topics.
final class TelegramBackupDiscovery {
  TelegramBackupDiscovery(
    this._vault,
    this._storage, {
    required StorageScope scope,
  }) : _scope = scope;

  static const _maxTopicPages = 4;
  static const _maxDocumentPagesPerTopic = 3;
  static const _maxDocumentsPerTopic = 12;
  static const _maxDocuments = 100;
  static const _maxDownloadBytes = 128 * 1024 * 1024;

  final LocalVault _vault;
  final StorageTransport _storage;
  final StorageScope _scope;
  bool _running = false;

  Future<BackupDiscoveryResult> discover({
    String? password,
    VaultOperationCredential? credential,
  }) async {
    if (_running) {
      throw const BackupActionException(BackupActionError.operationInProgress);
    }
    if (_scope.accountId <= 0 || _scope.chatId >= 0) throw _outOfScope;

    _running = true;
    try {
      final wrapper = await _vault.readWrapper();
      return await _runBackupWorker<BackupDiscoveryResult, _DiscoveryInput>(
        _storage,
        _scope,
        _execute,
        (events) => (
          events: events,
          scope: _scope,
          credential: VaultOperationCredential.workerInput(
            password,
            credential,
          ),
          wrapper: wrapper,
        ),
      );
    } finally {
      _running = false;
    }
  }

  static Future<void> _execute(_DiscoveryInput input) =>
      _completeBackupWorker(input.events, () => _scan(input));

  static Future<BackupDiscoveryResult> _scan(_DiscoveryInput input) async {
    final sodium = await LocalVault.openSodium();
    final master = VaultOperationCredential.unwrap(
      sodium,
      input.wrapper,
      input.credential,
    );
    try {
      final codec = TvlCodec(sodium, LocalVault.sodiumLibrary());
      final vault = _vaultId(sodium, master);
      final chat = '${input.scope.chatId}';
      final candidates = <StorageTopic>[];
      final seenTopics = <StorageTopicRef>{};
      final seenCursors = <StorageTopicCursor>{};
      StorageTopicCursor? cursor;
      var incomplete = false;
      var remainingDocuments = _maxDocuments;
      var remainingBytes = _maxDownloadBytes;

      int reserveDownload(int? documentSize, int containerLimit) {
        final bound =
            documentSize ??
            (remainingBytes < containerLimit ? remainingBytes : containerLimit);
        if (bound > remainingBytes || bound <= 0) {
          throw const _DiscoveryDownloadLimit();
        }
        remainingBytes -= bound;
        return bound;
      }

      for (var pageNumber = 0; pageNumber < _maxTopicPages; pageNumber++) {
        final page =
            await _requestStorage<
              StoragePage<StorageTopic, StorageTopicCursor>
            >(input.events, _Remote.topics, topicCursor: cursor);
        for (final topic in page.items) {
          if (topic.ref.scope != input.scope || topic.ref.topicId <= 0) {
            throw _outOfScope;
          }
          if (!seenTopics.add(topic.ref)) continue;
          final transport = TdlibBackupTransport.readOnly(
            _WorkerStorage(input.events, topic.ref),
            topic.ref,
          );
          var topicDocuments = 0;
          await for (final document in transport.listNewestFirst(
            maxPages: _maxDocumentPagesPerTopic,
            onPageLimit: () => incomplete = true,
          )) {
            if (topicDocuments >= _maxDocumentsPerTopic ||
                remainingDocuments <= 0) {
              incomplete = true;
              break;
            }
            topicDocuments++;
            remainingDocuments--;
            try {
              if (await BackupService.isCompatibleSnapshot(
                transport.open(document, downloadBudget: reserveDownload),
                codec: codec,
                masterKey: master,
                vault: vault,
                chat: chat,
              )) {
                candidates.add(topic);
                break;
              }
            } on _DiscoveryDownloadLimit {
              incomplete = true;
            } on StorageTransportException catch (error) {
              if (error.problem != StorageTransportProblem.notFound &&
                  error.problem != StorageTransportProblem.invalidDocument) {
                rethrow;
              }
              incomplete = true;
            }
          }
        }
        cursor = page.next;
        if (cursor == null) break;
        if (!seenCursors.add(cursor)) {
          throw const StorageTransportException(
            StorageTransportProblem.malformedResponse,
          );
        }
      }

      return (
        candidates: List<StorageTopic>.unmodifiable(candidates),
        incomplete: incomplete || cursor != null,
      );
    } finally {
      master.dispose();
    }
  }
}

final class _DiscoveryDownloadLimit implements Exception {
  const _DiscoveryDownloadLimit();
}

Future<T> _runBackupWorker<T, I>(
  StorageTransport storage,
  StorageScope scope,
  Future<void> Function(I) entryPoint,
  I Function(SendPort) input, {
  StorageTopicRef? boundTopic,
}) async {
  final events = ReceivePort();
  Isolate? worker;
  try {
    worker = await Isolate.spawn(
      entryPoint,
      input(events.sendPort),
      onError: events.sendPort,
      onExit: events.sendPort,
    );
    await for (final event in events) {
      if (event is _Request) {
        await _serveBackupRequest(storage, scope, boundTopic, event);
      } else if (event is Exception) {
        throw event;
      } else if (event is T) {
        return event;
      } else {
        throw _unavailable;
      }
    }
    throw _unavailable;
  } finally {
    events.close();
    worker?.kill();
  }
}

Future<void> _completeBackupWorker(
  SendPort events,
  Future<Object> Function() process,
) async {
  try {
    events.send(await process());
  } on BackupActionException catch (error) {
    events.send(error);
  } on StorageTransportException catch (error) {
    events.send(error);
  } on TvlException catch (error) {
    events.send(error);
  } on Object {
    events.send(_unavailable);
  }
}

Future<void> _serveBackupRequest(
  StorageTransport storage,
  StorageScope scope,
  StorageTopicRef? boundTopic,
  _Request request,
) async {
  final (:reply, :action, :topic, :topicCursor, :id, :path, :maxBytes) =
      request;
  try {
    if (action == _Remote.topics && boundTopic == null) {
      reply.send(await storage.listTopics(scope, cursor: topicCursor));
      return;
    }
    if (topic == null ||
        topic.scope != scope ||
        (boundTopic != null && topic != boundTopic) ||
        (action == _Remote.send && boundTopic == null)) {
      throw _outOfScope;
    }
    final ref = (topic: topic, messageId: id ?? 0);
    final Object? result = switch (action) {
      _Remote.topics => throw _outOfScope,
      _Remote.list => await storage.listDocuments(topic, cursor: id),
      _Remote.inspect => await storage.inspectDocument(ref),
      _Remote.download => (await downloadStorageDocument(
        storage,
        ref,
        maxBytes: maxBytes!,
      )).path,
      _Remote.release => await _releaseDownload(storage, ref),
      _Remote.send => await (await storage.sendDocument(
        topic,
        File(path!),
      )).confirmed,
    };
    reply.send(result);
  } on StorageTransportException catch (error) {
    reply.send(error);
  } on Object {
    reply.send(_unavailable);
  }
}

Future<Null> _releaseDownload(
  StorageTransport storage,
  StorageDocumentRef ref,
) async {
  await storage.releaseDownloadedDocument(ref);
  return null;
}

Future<T> _requestStorage<T>(
  SendPort events,
  _Remote action, {
  StorageTopicRef? topic,
  StorageTopicCursor? topicCursor,
  int? id,
  String? path,
  int? maxBytes,
}) async {
  final receive = ReceivePort();
  try {
    final _Request request = (
      reply: receive.sendPort,
      action: action,
      topic: topic,
      topicCursor: topicCursor,
      id: id,
      path: path,
      maxBytes: maxBytes,
    );
    events.send(request);
    final result = await receive.first;
    if (result is Exception) throw result;
    return result as T;
  } finally {
    receive.close();
  }
}

String _vaultId(Sodium sodium, SecureKey master) => LocalArchiveInputs.hex(
  sodium.crypto
      .genericHash(message: TvlKeyDomains.vault(), key: master, outLen: 32)
      .sublist(0, 16),
);

const _outOfScope = StorageTransportException(
  StorageTransportProblem.outOfScope,
);
const _unavailable = TvlException(TvlErrorCode.ioFailure, 'Backup unavailable');
