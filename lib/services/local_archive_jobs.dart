import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:sodium/sodium.dart';
import 'package:tvl_core/tvl_core.dart';

import 'local_archive_service.dart';
import 'local_vault.dart';
import 'transfer_activity.dart';
import 'vault_operation_credential.dart';
import 'windows_local_archive_service.dart';

final class LocalArchiveJobs {
  const LocalArchiveJobs();

  static var _running = false;

  static bool get supportsNativePaths =>
      LocalArchiveService.isSupported ||
      (const bool.fromEnvironment('TEVELUM_WINDOWS_FILE_PATHS_APPROVED') &&
          WindowsLocalArchiveService.isSupported);

  Future<TvlManifest> encrypt({
    String? password,
    VaultOperationCredential? credential,
    required Uint8List wrapper,
    required String source,
    required String destination,
  }) => _withArchive(
    TransferKind.localEncryption,
    VaultOperationCredential.workerInput(password, credential),
    wrapper,
    (service, master) async {
      final result = await service.encrypt(
        masterKey: master,
        sourcePath: source,
        destinationDirectory: destination,
      );
      return result.manifest;
    },
  );

  Future<void> recover({
    String? password,
    VaultOperationCredential? credential,
    required Uint8List wrapper,
    required String manifest,
    required List<String> fragments,
    required String destination,
  }) => _withArchive(
    TransferKind.localRestore,
    VaultOperationCredential.workerInput(password, credential),
    wrapper,
    (service, master) async {
      await service.restore(
        masterKey: master,
        manifestPath: manifest,
        fragmentPaths: fragments,
        destinationDirectory: destination,
      );
    },
  );

  static Future<T> _withArchive<T>(
    TransferKind kind,
    Object credential,
    Uint8List wrapper,
    Future<T> Function(LocalArchiveOperations service, SecureKey master) job,
  ) async {
    if (_running) {
      throw const TvlException(
        TvlErrorCode.conflict,
        'A local transfer is active',
      );
    }
    _running = true;
    final activity = TransferActivity.instance;
    final id = activity.begin(kind);
    try {
      activity.report(id, TransferPhase.transferring);
      final result = await Isolate.run(() async {
        final sodium = await LocalVault.openSodium();
        final zstdLibrary = LocalVault.zstdLibrary();
        final codec = TvlCodec(
          sodium,
          LocalVault.sodiumLibrary(),
          compression: ZstdCodec(zstdLibrary),
        );
        final archive = TvlArchive(sodium, codec);
        final master = VaultOperationCredential.unwrap(
          sodium,
          wrapper,
          credential,
        );
        try {
          final service = Platform.isWindows
              ? WindowsLocalArchiveService(archive, sodium)
              : LocalArchiveService(archive, sodium);
          return await job(service, master);
        } finally {
          master.dispose();
        }
      });
      activity.report(id, TransferPhase.done);
      return result;
    } catch (_) {
      activity.report(id, TransferPhase.failed);
      rethrow;
    } finally {
      _running = false;
    }
  }
}
