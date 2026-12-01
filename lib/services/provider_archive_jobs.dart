import 'dart:io';
import 'dart:isolate';

import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:sodium/sodium.dart';
import 'package:tvl_core/tvl_core.dart';

import '../adapters/platform/document_sources.dart';
import 'local_vault.dart';
import 'provider_archive.dart';
import 'transfer_activity.dart';
import 'vault_operation_credential.dart';

/// Keeps mobile platform reads and cryptography off the Flutter UI isolate.
/// The caller owns all leases and explicitly exports any verified result.
final class ProviderArchiveJobs {
  const ProviderArchiveJobs(this._vault);

  final LocalVault _vault;
  static bool _active = false;

  Future<ProviderArchiveArtifacts> encrypt({
    String? password,
    VaultOperationCredential? credential,
    required DocumentSource source,
    required int fragmentBytes,
  }) => _run(
    TransferKind.localEncryption,
    VaultOperationCredential.workerInput(password, credential),
    (service, master) =>
        service.encrypt(master, source, fragmentBytes: fragmentBytes),
  );

  Future<ProviderArchiveArtifacts> restore({
    String? password,
    VaultOperationCredential? credential,
    required DocumentSource manifest,
    required List<DocumentSource> fragments,
  }) => _run(
    TransferKind.localRestore,
    VaultOperationCredential.workerInput(password, credential),
    (service, master) => service.restore(master, manifest, fragments),
  );

  Future<ProviderArchiveArtifacts> _run(
    TransferKind kind,
    Object credential,
    Future<ProviderArchiveArtifacts> Function(ProviderArchive, SecureKey) job,
  ) async {
    if (_active) {
      throw const TvlException(
        TvlErrorCode.conflict,
        'A provider transfer is active',
      );
    }
    final token = ServicesBinding.rootIsolateToken;
    if (token == null) {
      throw const TvlException(
        TvlErrorCode.ioFailure,
        'Provider channel unavailable',
      );
    }
    _active = true;
    final activity = TransferActivity.instance;
    final id = activity.begin(kind);
    try {
      final cache = await getTemporaryDirectory();
      final wrapper = await _vault.readWrapper();
      activity.report(id, TransferPhase.transferring);
      final result = await _worker(token, cache.path, wrapper, credential, job);
      activity.readyForExport(result.directory, id, result.manifest.size);
      return result;
    } catch (_) {
      activity.report(id, TransferPhase.failed);
      rethrow;
    } finally {
      _active = false;
    }
  }

  static Future<ProviderArchiveArtifacts> _worker(
    RootIsolateToken token,
    String cachePath,
    Uint8List wrapper,
    Object credential,
    Future<ProviderArchiveArtifacts> Function(ProviderArchive, SecureKey) job,
  ) => Isolate.run(() async {
    BackgroundIsolateBinaryMessenger.ensureInitialized(token);
    final sodium = await LocalVault.openSodium();
    final native = TvlCodec(
      sodium,
      LocalVault.sodiumLibrary(),
      compression: ZstdCodec(LocalVault.zstdLibrary()),
    );
    final master = VaultOperationCredential.unwrap(sodium, wrapper, credential);
    try {
      return await job(
        ProviderArchive(
          TvlArchive(sodium, native),
          sodium,
          Directory(cachePath),
          availableBytes: const NativeDocumentSources().availableCacheBytes,
        ),
        master,
      );
    } finally {
      master.dispose();
    }
  });
}
