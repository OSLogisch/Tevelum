import 'dart:io';
import 'dart:isolate';

import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:sodium/sodium.dart';
import 'package:tvl_core/tvl_core.dart';

import '../adapters/platform/document_sources.dart';
import 'local_vault.dart';
import 'provider_archive.dart';

/// Keeps mobile platform reads and cryptography off the Flutter UI isolate.
/// The caller owns all leases and explicitly exports any verified result.
final class ProviderArchiveJobs {
  const ProviderArchiveJobs(this._vault);

  final LocalVault _vault;
  static bool _active = false;

  Future<ProviderArchiveArtifacts> encrypt({
    required String password,
    required DocumentSource source,
    required int fragmentBytes,
  }) => _run(
    password,
    (service, master) =>
        service.encrypt(master, source, fragmentBytes: fragmentBytes),
  );

  Future<ProviderArchiveArtifacts> restore({
    required String password,
    required DocumentSource manifest,
    required List<DocumentSource> fragments,
  }) => _run(
    password,
    (service, master) => service.restore(master, manifest, fragments),
  );

  Future<ProviderArchiveArtifacts> _run(
    String password,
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
    try {
      final cache = await getTemporaryDirectory();
      final wrapper = await _vault.readWrapper();
      return await _worker(token, cache.path, wrapper, password, job);
    } finally {
      _active = false;
    }
  }

  static Future<ProviderArchiveArtifacts> _worker(
    RootIsolateToken token,
    String cachePath,
    Uint8List wrapper,
    String password,
    Future<ProviderArchiveArtifacts> Function(ProviderArchive, SecureKey) job,
  ) => Isolate.run(() async {
    BackgroundIsolateBinaryMessenger.ensureInitialized(token);
    final sodium = await LocalVault.openSodium();
    final native = TvlCodec(
      sodium,
      LocalVault.sodiumLibrary(),
      compression: ZstdCodec(LocalVault.zstdLibrary()),
    );
    final master = TvlVaultCrypto(sodium).unwrap(wrapper, password);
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
