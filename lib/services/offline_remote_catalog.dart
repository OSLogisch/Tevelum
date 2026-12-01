import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:tvl_core/tvl_core.dart';

import '../adapters/sqlite/catalog_repository.dart';
import '../adapters/sqlite/native_sqlite.dart';
import '../adapters/sqlite/remote_catalog.dart';
import 'local_archive_inputs.dart';
import 'local_vault.dart';
import 'storage_transport.dart';
import 'vault_operation_credential.dart';

typedef _Request = ({
  int? topicId,
  int? topicCursor,
  RemoteCatalogCursor? manifestCursor,
  SendPort reply,
});

/// Reads the selected group's encrypted catalog without a storage transport.
/// The worker keeps the unwrapped key for the lifetime of the browsing view.
final class OfflineRemoteCatalog {
  OfflineRemoteCatalog._(this._port);

  final SendPort _port;
  bool _closed = false;

  static const _unavailable = TvlException(
    TvlErrorCode.ioFailure,
    'Offline catalog unavailable',
  );
  static const _timeout = Duration(seconds: 30);

  static Future<OfflineRemoteCatalog> unlock(
    LocalVault vault,
    String password,
    StorageScope scope,
  ) => _unlock(vault, password, scope);

  static Future<OfflineRemoteCatalog> unlockUsing(
    LocalVault vault,
    VaultOperationCredential credential,
    StorageScope scope,
  ) => _unlock(
    vault,
    VaultOperationCredential.workerInput(null, credential),
    scope,
  );

  static Future<OfflineRemoteCatalog> _unlock(
    LocalVault vault,
    Object credential,
    StorageScope scope,
  ) async {
    final root = await vault.directory();
    final wrapper = await vault.readWrapper();
    final receive = ReceivePort();
    Isolate? worker;
    var opened = false;
    try {
      worker = await Isolate.spawn(
        _serve,
        (root.path, wrapper, credential, scope, receive.sendPort),
        onError: receive.sendPort,
        onExit: receive.sendPort,
      );
      final result = await receive.first.timeout(_timeout);
      if (result is Exception) throw result;
      if (result is! SendPort) throw _unavailable;
      opened = true;
      return OfflineRemoteCatalog._(result);
    } finally {
      receive.close();
      if (!opened) worker?.kill();
    }
  }

  Future<StoragePage<int, int>> topics({int? after}) =>
      _request(topicCursor: after);

  Future<StoragePage<CachedRemoteManifest, RemoteCatalogCursor>> manifests(
    int topicId, {
    RemoteCatalogCursor? after,
  }) => _request(topicId: topicId, manifestCursor: after);

  void close() {
    if (_closed) return;
    _closed = true;
    _port.send(null);
  }

  Future<T> _request<T>({
    int? topicId,
    int? topicCursor,
    RemoteCatalogCursor? manifestCursor,
  }) async {
    if (_closed) throw StateError('Offline catalog is closed');
    final receive = ReceivePort();
    try {
      final _Request request = (
        topicId: topicId,
        topicCursor: topicCursor,
        manifestCursor: manifestCursor,
        reply: receive.sendPort,
      );
      _port.send(request);
      final result = await receive.first.timeout(_timeout);
      if (result is Exception) throw result;
      return result as T;
    } finally {
      receive.close();
    }
  }

  static Future<void> _serve(
    (String, Uint8List, Object, StorageScope, SendPort) input,
  ) async {
    final (root, wrapper, credential, scope, reply) = input;
    final requests = ReceivePort();
    try {
      final sodium = await LocalVault.openSodium();
      final master = VaultOperationCredential.unwrap(
        sodium,
        wrapper,
        credential,
      );
      try {
        final digest = sodium.crypto.genericHash(
          message: TvlKeyDomains.vault(),
          key: master,
          outLen: 32,
        );
        final workspace = LocalArchiveInputs.hex(
          Uint8List.sublistView(digest, 0, 16),
        );
        digest.fillRange(0, digest.length, 0);
        configureNativeSqlite();
        final path = '$root${Platform.pathSeparator}remote-catalog.sqlite3';
        reply.send(requests.sendPort);
        await for (final request in requests) {
          if (request is! _Request) break;
          try {
            if (!await File(path).exists()) {
              request.reply.send(
                request.topicId == null
                    ? const StoragePage<int, int>([], null)
                    : const StoragePage<
                        CachedRemoteManifest,
                        RemoteCatalogCursor
                      >([], null),
              );
            } else if (request.topicId case final id?) {
              final installationId = await _readInstallationId(root);
              final catalog = SqliteRemoteCatalog.open(
                path: path,
                sodium: sodium,
                masterKey: master,
                installationId: installationId,
                workspace: workspace,
                topic: (scope: scope, topicId: id),
                readOnly: true,
              );
              try {
                request.reply.send(
                  catalog.readPage(after: request.manifestCursor),
                );
              } finally {
                catalog.close();
              }
            } else {
              request.reply.send(
                SqliteRemoteCatalog.readTopics(
                  path: path,
                  workspace: workspace,
                  scope: scope,
                  after: request.topicCursor,
                ),
              );
            }
          } on Exception catch (error) {
            request.reply.send(error);
          } on Object {
            request.reply.send(_unavailable);
          }
        }
      } finally {
        master.dispose();
      }
    } on TvlException catch (error) {
      reply.send(error);
    } on Object {
      reply.send(_unavailable);
    } finally {
      requests.close();
    }
  }

  static Future<Uint8List> _readInstallationId(String root) async {
    final source = await File(
      '$root${Platform.pathSeparator}installation-id',
    ).open();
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
}
