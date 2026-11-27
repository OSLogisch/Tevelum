import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:tvl_core/tvl_core.dart';

import '../adapters/sqlite/catalog_repository.dart';
import '../adapters/sqlite/native_sqlite.dart';
import '../adapters/sqlite/sqlite_backup_catalog.dart';
import '../adapters/telegram/tdlib_backup_transport.dart';
import 'backup_local_copies.dart';
import 'backup_service.dart';
import 'local_archive_inputs.dart';
import 'local_catalog.dart';
import 'local_vault.dart';
import 'storage_transport.dart';

enum _Action { history, save, load }

enum _Remote { list, inspect, download, release, send }

typedef _Request = (SendPort, _Remote, int?, String?, int?);
typedef _Input = ({
  SendPort events,
  String root,
  String privateBackups,
  String password,
  Uint8List wrapper,
  StorageTopicRef topic,
  _Action action,
  Set<String>? acceptedHeads,
  String? snapshotId,
  int? confirmedDirtyRevision,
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

  Future<BackupHistory> history({required String password}) =>
      _run(password, _Action.history);

  Future<BackupSaveResult> save({
    required String password,
    Set<String>? acceptedHeads,
  }) => _run(password, _Action.save, acceptedHeads: acceptedHeads);

  Future<BackupLoadResult> load({
    required String password,
    String? snapshotId,
    int? confirmedDirtyRevision,
  }) => _run(
    password,
    _Action.load,
    snapshotId: snapshotId,
    confirmedDirtyRevision: confirmedDirtyRevision,
  );

  Future<T> _run<T>(
    String password,
    _Action action, {
    Set<String>? acceptedHeads,
    String? snapshotId,
    int? confirmedDirtyRevision,
  }) async {
    if (_running) {
      throw const BackupActionException(BackupActionError.operationInProgress);
    }
    _running = true;
    final events = ReceivePort();
    Isolate? worker;
    try {
      if (_topic.scope.accountId <= 0 ||
          _topic.scope.chatId >= 0 ||
          _topic.topicId < 0) {
        throw const StorageTransportException(
          StorageTransportProblem.outOfScope,
        );
      }
      final root = await _vault.directory();
      final _Input input = (
        events: events.sendPort,
        root: root.path,
        privateBackups: _directory.path,
        password: password,
        wrapper: await _vault.readWrapper(),
        topic: _topic,
        action: action,
        acceptedHeads: acceptedHeads == null ? null : Set.of(acceptedHeads),
        snapshotId: snapshotId,
        confirmedDirtyRevision: confirmedDirtyRevision,
      );
      worker = await Isolate.spawn(
        _execute,
        input,
        onError: events.sendPort,
        onExit: events.sendPort,
      );
      await for (final event in events) {
        if (event is _Request) {
          await _serve(event);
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
      _running = false;
    }
  }

  Future<void> _serve(_Request request) async {
    final (reply, action, id, path, maxBytes) = request;
    try {
      final ref = (topic: _topic, messageId: id ?? 0);
      final Object? result = switch (action) {
        _Remote.list => await _storage.listDocuments(_topic, cursor: id),
        _Remote.inspect => await _storage.inspectDocument(ref),
        _Remote.download => (await downloadStorageDocument(
          _storage,
          ref,
          maxBytes: maxBytes!,
        )).path,
        _Remote.release => await _release(ref),
        _Remote.send => await (await _storage.sendDocument(
          _topic,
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

  Future<Null> _release(StorageDocumentRef ref) async {
    await _storage.releaseDownloadedDocument(ref);
    return null;
  }

  static Future<void> _execute(_Input input) async {
    try {
      final result = await _process(input);
      input.events.send(result);
    } on BackupActionException catch (error) {
      input.events.send(error);
    } on StorageTransportException catch (error) {
      input.events.send(error);
    } on TvlException catch (error) {
      input.events.send(error);
    } on Object {
      input.events.send(_unavailable);
    }
  }

  static Future<Object> _process(_Input input) async {
    final sodium = await LocalVault.openSodium();
    final master = TvlVaultCrypto(sodium).unwrap(input.wrapper, input.password);
    try {
      final workspace = LocalArchiveInputs.hex(
        sodium.crypto
            .genericHash(
              message: TvlKeyDomains.vault(),
              key: master,
              outLen: 32,
            )
            .sublist(0, 16),
      );
      final installation = await LocalCatalog.installationId(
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
        final service = BackupService(
          catalog: SqliteBackupCatalog(
            repository,
            accountId: input.topic.scope.accountId,
            chat: chat,
          ),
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
        );
        return switch (input.action) {
          _Action.history => await service.history(),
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

  static const _unavailable = TvlException(
    TvlErrorCode.ioFailure,
    'Backup unavailable',
  );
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
  }) async {
    final receive = ReceivePort();
    try {
      final _Request request = (receive.sendPort, action, id, path, maxBytes);
      _events.send(request);
      final result = await receive.first;
      if (result is Exception) throw result;
      return result as T;
    } finally {
      receive.close();
    }
  }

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
