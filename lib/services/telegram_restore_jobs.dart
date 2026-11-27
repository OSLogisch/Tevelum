import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:path_provider/path_provider.dart';
import 'package:sodium/sodium.dart';
import 'package:tvl_core/tvl_core.dart';

import '../adapters/sqlite/native_sqlite.dart';
import '../adapters/sqlite/remote_catalog.dart';
import 'local_archive_inputs.dart';
import 'local_catalog.dart';
import 'local_vault.dart';
import 'provider_archive.dart';
import 'remote_manifest_index.dart';
import 'storage_transport.dart';
import 'telegram_restore.dart';

enum _Operation { inspect, list, download, release, availableBytes }

typedef _Request = ({
  SendPort reply,
  _Operation operation,
  StorageDocumentRef? ref,
  StorageTopicRef? topic,
  int? cursor,
  String? name,
  bool nonstandard,
  int? maxBytes,
});

typedef _WorkerInput = ({
  SendPort events,
  String cachePath,
  String rootPath,
  Uint8List wrapper,
  String password,
  StorageDocumentRef? manifest,
  StorageTopicRef topic,
  int? pageCursor,
  bool readCache,
  RemoteCatalogCursor? cacheCursor,
  bool checkSpace,
});

/// Signals that the requesting route no longer needs the result.
final class TelegramRestoreCancelled implements Exception {
  const TelegramRestoreCancelled();
}

/// Decrypts and verifies a Telegram archive on a worker isolate. TDLib and
/// optional platform capacity queries remain on the requesting isolate.
final class TelegramRestoreJobs {
  const TelegramRestoreJobs(
    this._vault,
    this._storage, {
    Future<Directory> Function()? temporaryDirectory,
    Future<int> Function()? availableBytes,
  }) : _temporaryDirectory = temporaryDirectory ?? getTemporaryDirectory,
       _availableBytes = availableBytes;

  final LocalVault _vault;
  final StorageTransport _storage;
  final Future<Directory> Function() _temporaryDirectory;
  final Future<int> Function()? _availableBytes;
  static bool _running = false;

  /// When [isCancelled] becomes true, stops requesting encrypted documents
  /// and discards any private output before returning. The callback runs on
  /// the requesting isolate, so it can safely check widget lifecycle state.
  ///
  /// After success, the caller owns the returned private staging directory.
  Future<ProviderArchiveArtifacts> restore({
    required String password,
    required StorageDocumentRef manifestRef,
    bool Function()? isCancelled,
  }) => _run(
    password: password,
    topic: manifestRef.topic,
    manifestRef: manifestRef,
    isCancelled: isCancelled,
  );

  Future<StoragePage<RemoteManifestFile, int>> inspectPage({
    required String password,
    required StorageTopicRef topic,
    int? cursor,
    bool Function()? isCancelled,
  }) => _run(
    password: password,
    topic: topic,
    pageCursor: cursor,
    isCancelled: isCancelled,
  );

  Future<StoragePage<CachedRemoteManifest, RemoteCatalogCursor>> cachedPage({
    required String password,
    required StorageTopicRef topic,
    RemoteCatalogCursor? after,
    bool Function()? isCancelled,
  }) => _run(
    password: password,
    topic: topic,
    readCache: true,
    cacheCursor: after,
    isCancelled: isCancelled,
  );

  Future<T> _run<T>({
    required String password,
    required StorageTopicRef topic,
    StorageDocumentRef? manifestRef,
    int? pageCursor,
    bool readCache = false,
    RemoteCatalogCursor? cacheCursor,
    bool Function()? isCancelled,
  }) async {
    if (_running) {
      throw const TvlException(TvlErrorCode.conflict, 'Restore active');
    }
    _checkCancellation(isCancelled);
    _running = true;
    final events = ReceivePort();
    final leases = <StorageDocumentRef>{};
    Isolate? worker;
    try {
      final root = await _vault.directory();
      final cache = readCache ? root : await _temporaryDirectory();
      final wrapper = await _vault.readWrapper();
      _checkCancellation(isCancelled);
      final _WorkerInput input = (
        events: events.sendPort,
        cachePath: cache.path,
        rootPath: root.path,
        wrapper: wrapper,
        password: password,
        manifest: manifestRef,
        topic: topic,
        pageCursor: pageCursor,
        readCache: readCache,
        cacheCursor: cacheCursor,
        checkSpace: _availableBytes != null,
      );
      worker = await Isolate.spawn(
        _execute,
        input,
        onError: events.sendPort,
        onExit: events.sendPort,
      );
      await for (final event in events) {
        switch (event) {
          case final _Request request:
            await _respond(request, topic, leases, isCancelled);
          case final ProviderArchiveArtifacts artifacts:
            if (isCancelled?.call() == true) {
              await artifacts.directory.delete(recursive: true);
              throw const TelegramRestoreCancelled();
            }
            return artifacts as T;
          case final StoragePage<RemoteManifestFile, int> page:
            _checkCancellation(isCancelled);
            return page as T;
          case final StoragePage<CachedRemoteManifest, RemoteCatalogCursor>
          page:
            _checkCancellation(isCancelled);
            return page as T;
          case final Exception error:
            _checkCancellation(isCancelled);
            throw error;
          default:
            throw _workerFailure;
        }
      }
      throw _workerFailure;
    } finally {
      events.close();
      worker?.kill();
      try {
        // A failed worker may still hold a native file lease. Only release
        // downloads that this job obtained successfully.
        for (final ref in leases) {
          try {
            await _storage.releaseDownloadedDocument(ref);
          } on Exception {
            // The adapter owns cleanup when the Telegram session closes.
          }
        }
      } finally {
        _running = false;
      }
    }
  }

  Future<void> _respond(
    _Request request,
    StorageTopicRef boundTopic,
    Set<StorageDocumentRef> leases,
    bool Function()? isCancelled,
  ) async {
    try {
      if (request.operation != _Operation.release) {
        _checkCancellation(isCancelled);
      }
      final ref = request.ref;
      if ((ref != null && (ref.topic != boundTopic || ref.messageId <= 0)) ||
          (request.topic != null && request.topic != boundTopic)) {
        throw const StorageTransportException(
          StorageTransportProblem.outOfScope,
        );
      }
      final Object? result;
      switch (request.operation) {
        case _Operation.inspect:
          result = await _storage.inspectDocument(
            ref!,
            includeNonstandardName: request.nonstandard,
          );
        case _Operation.list:
          result = await _storage.listDocuments(
            request.topic!,
            cursor: request.cursor,
            fileName: request.name,
            includeNonstandardNames: request.nonstandard,
          );
        case _Operation.download:
          if (leases.isNotEmpty) {
            throw const TvlException(
              TvlErrorCode.conflict,
              'Restore cache already leased',
            );
          }
          final file = await downloadStorageDocument(
            _storage,
            ref!,
            maxBytes: request.maxBytes!,
            includeNonstandardName: request.nonstandard,
          );
          leases.add(ref);
          if (isCancelled?.call() == true) {
            await _storage.releaseDownloadedDocument(ref);
            leases.remove(ref);
            throw const TelegramRestoreCancelled();
          }
          result = file.path;
        case _Operation.release:
          if (!leases.contains(ref)) {
            throw const StorageTransportException(
              StorageTransportProblem.outOfScope,
            );
          }
          await _storage.releaseDownloadedDocument(ref!);
          leases.remove(ref);
          result = null;
        case _Operation.availableBytes:
          result = await _availableBytes!.call();
      }
      request.reply.send(result);
    } on StorageTransportException catch (error) {
      request.reply.send(error);
    } on TelegramRestoreCancelled catch (error) {
      request.reply.send(error);
    } on TvlException catch (error) {
      request.reply.send(error);
    } on Object {
      request.reply.send(_workerFailure);
    }
  }

  static Future<void> _execute(_WorkerInput input) async {
    try {
      final sodium = await LocalVault.openSodium();
      final master = TvlVaultCrypto(
        sodium,
      ).unwrap(input.wrapper, input.password);
      final wire = _RestoreWire(input.events);
      final Object result;
      try {
        if (input.readCache) {
          final catalog = await _openCatalog(input, sodium, master);
          try {
            result = catalog.readPage(after: input.cacheCursor);
          } finally {
            catalog.close();
          }
        } else {
          final codec = TvlCodec(
            sodium,
            LocalVault.sodiumLibrary(),
            compression: ZstdCodec(LocalVault.zstdLibrary()),
          );
          final archive = TvlArchive(sodium, codec);
          final available = input.checkSpace ? wire.availableBytes : null;
          final manifest = input.manifest;
          if (manifest == null) {
            final page = await RemoteManifestIndex(
              wire,
              archive,
              sodium,
              input.topic,
              availableBytes: available,
            ).scanPage(masterKey: master, cursor: input.pageCursor);
            final catalog = await _openCatalog(input, sodium, master);
            try {
              catalog.putPage(page.items);
            } finally {
              catalog.close();
            }
            result = page;
          } else {
            result = await TelegramRestore(
              wire,
              archive,
              sodium,
              Directory(input.cachePath),
              availableBytes: available,
            ).restore(manifestRef: manifest, masterKey: master);
          }
        }
      } finally {
        master.dispose();
      }
      Isolate.exit(input.events, result);
    } on TvlException catch (error) {
      Isolate.exit(input.events, error);
    } on StorageTransportException catch (error) {
      Isolate.exit(input.events, error);
    } on ProviderSpaceException catch (error) {
      Isolate.exit(input.events, error);
    } on TelegramRestoreCancelled catch (error) {
      Isolate.exit(input.events, error);
    } on Object {
      Isolate.exit(input.events, _workerFailure);
    }
  }

  static Future<SqliteRemoteCatalog> _openCatalog(
    _WorkerInput input,
    Sodium sodium,
    SecureKey master,
  ) async {
    final root = Directory(input.rootPath);
    final installationId = await LocalCatalog.installationId(
      root,
      sodium.randombytes.buf(16),
    );
    final digest = sodium.crypto.genericHash(
      message: TvlKeyDomains.vault(),
      key: master,
      outLen: 32,
    );
    final workspace = LocalArchiveInputs.hex(
      Uint8List.sublistView(digest, 0, 16),
    );
    configureNativeSqlite();
    return SqliteRemoteCatalog.open(
      path: '${root.path}${Platform.pathSeparator}remote-catalog.sqlite3',
      sodium: sodium,
      masterKey: master,
      installationId: installationId,
      workspace: workspace,
      topic: input.topic,
    );
  }

  static void _checkCancellation(bool Function()? cancelled) {
    if (cancelled?.call() == true) throw const TelegramRestoreCancelled();
  }

  static const _workerFailure = TvlException(
    TvlErrorCode.ioFailure,
    'Restore worker unavailable',
  );
}

final class _RestoreWire implements StorageTransport, BoundedStorageDownloads {
  const _RestoreWire(this._events);

  final SendPort _events;

  Future<T> _call<T>(
    _Operation operation, {
    StorageDocumentRef? ref,
    StorageTopicRef? topic,
    int? cursor,
    String? name,
    bool nonstandard = false,
    int? maxBytes,
  }) async {
    final messages = ReceivePort();
    try {
      final _Request request = (
        reply: messages.sendPort,
        operation: operation,
        ref: ref,
        topic: topic,
        cursor: cursor,
        name: name,
        nonstandard: nonstandard,
        maxBytes: maxBytes,
      );
      _events.send(request);
      final response = await messages.first;
      if (response is Exception) throw response;
      return response as T;
    } finally {
      messages.close();
    }
  }

  Future<int> availableBytes() => _call(_Operation.availableBytes);

  @override
  Future<StorageDocument> inspectDocument(
    StorageDocumentRef ref, {
    bool includeNonstandardName = false,
  }) =>
      _call(_Operation.inspect, ref: ref, nonstandard: includeNonstandardName);

  @override
  Future<StoragePage<StorageDocument, int>> listDocuments(
    StorageTopicRef topic, {
    int? cursor,
    String? fileName,
    bool includeNonstandardNames = false,
  }) => _call(
    _Operation.list,
    topic: topic,
    cursor: cursor,
    name: fileName,
    nonstandard: includeNonstandardNames,
  );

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
  }) async => File(
    await _call<String>(
      _Operation.download,
      ref: ref,
      nonstandard: includeNonstandardName,
      maxBytes: maxBytes,
    ),
  );

  @override
  Future<void> releaseDownloadedDocument(StorageDocumentRef ref) =>
      _call<void>(_Operation.release, ref: ref);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
