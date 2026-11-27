import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:path_provider/path_provider.dart';
import 'package:sodium/sodium_sumo.dart';
import 'package:tvl_core/tvl_core.dart';

final class VaultSetup {
  const VaultSetup(this.wrapper, this.recoveryCode);

  final Uint8List wrapper;
  final String recoveryCode;
}

/// Owns one password wrapper in application-private storage. The master key
/// exists only in the worker that opens or creates it.
final class LocalVault {
  const LocalVault({this.directory = getApplicationSupportDirectory});

  final Future<Directory> Function() directory;

  Future<File> _wrapper() async {
    final root = await directory();
    return File('${root.path}${Platform.pathSeparator}vault.tvk');
  }

  Future<bool> exists() async => (await _wrapper()).exists();

  Future<VaultSetup> prepare(String password, {String? recoveryCode}) {
    return Isolate.run(() async {
      final sodium = await openSodium();
      final vault = TvlVaultCrypto(sodium);
      final master = recoveryCode == null
          ? vault.createMasterKey()
          : vault.recover(recoveryCode);
      try {
        final wrapper = vault.wrap(master, password);
        final verified = vault.unwrap(wrapper, password);
        try {
          final code = vault.recoveryCode(master);
          if (vault.recoveryCode(verified) != code) {
            throw const TvlException(
              TvlErrorCode.authenticationFailed,
              'Wrapper verification failed',
            );
          }
          return VaultSetup(wrapper, code);
        } finally {
          verified.dispose();
        }
      } finally {
        master.dispose();
      }
    });
  }

  Future<void> create(Uint8List wrapper) async {
    final target = await _wrapper();
    await target.parent.create(recursive: true);
    final lock = await File('${target.path}.lock').open(mode: FileMode.append);
    Directory? scratch;
    try {
      await lock.lock(FileLock.blockingExclusive);
      if (await FileSystemEntity.type(target.path, followLinks: false) !=
          FileSystemEntityType.notFound) {
        throw const TvlException(TvlErrorCode.conflict, 'Vault already exists');
      }
      scratch = await target.parent.createTemp('vault-stage-');
      final staged = File('${scratch.path}${Platform.pathSeparator}vault.tvk');
      await staged.writeAsBytes(wrapper, flush: true);
      await staged.rename(target.path);
    } finally {
      try {
        await scratch?.delete(recursive: true);
      } finally {
        await lock.close();
      }
    }
  }

  Future<Uint8List> readWrapper() async {
    final target = await _wrapper();
    if (await FileSystemEntity.type(target.path, followLinks: false) !=
        FileSystemEntityType.file) {
      throw const TvlException(
        TvlErrorCode.ioFailure,
        'Vault wrapper unavailable',
      );
    }
    final source = await target.open();
    try {
      final bytes = await source.read(93);
      if (bytes.length != 92) {
        throw const TvlException(TvlErrorCode.invalidFormat, 'Invalid vault');
      }
      return bytes;
    } finally {
      await source.close();
    }
  }

  static DynamicLibrary sodiumLibrary() {
    if (Platform.isIOS) return DynamicLibrary.process();
    if (Platform.isWindows) {
      final root = File(Platform.resolvedExecutable).parent.path;
      return DynamicLibrary.open('$root${Platform.pathSeparator}libsodium.dll');
    }
    if (Platform.isAndroid) return DynamicLibrary.open('libsodium.so');
    if (Platform.isLinux) return DynamicLibrary.open('libsodium.so.23');
    throw UnsupportedError('Native libsodium unavailable');
  }

  static DynamicLibrary zstdLibrary() {
    if (Platform.isIOS) return DynamicLibrary.process();
    if (Platform.isWindows) {
      final root = File(Platform.resolvedExecutable).parent.path;
      return DynamicLibrary.open('$root${Platform.pathSeparator}zstd.dll');
    }
    if (Platform.isAndroid) return DynamicLibrary.open('libzstd.so');
    if (Platform.isLinux) return DynamicLibrary.open('libzstd.so.1');
    throw UnsupportedError('Native Zstd unavailable');
  }

  static Future<SodiumSumo> openSodium() => SodiumSumoInit.init(sodiumLibrary);
}
