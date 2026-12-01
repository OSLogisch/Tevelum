import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:path_provider/path_provider.dart';
import 'package:sodium/sodium_sumo.dart';
import 'package:tvl_core/tvl_core.dart';

import 'vault_operation_credential.dart';

final class VaultSetup {
  const VaultSetup(this.wrapper, this.recoveryCode);

  final Uint8List wrapper;
  final String recoveryCode;
}

/// Owns one password wrapper in application-private storage. The master key
/// exists only in the worker that opens or creates it.
final class LocalVault {
  const LocalVault({this.directory = getApplicationSupportDirectory, this.id});

  final String? id;

  final Future<Directory> Function() directory;
  static final _writing = <String>{};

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
        return VaultSetup(
          _verifiedWrapper(vault, master, password),
          vault.recoveryCode(master),
        );
      } finally {
        master.dispose();
      }
    });
  }

  Future<void> create(Uint8List wrapper) => _update((target) async {
    if (wrapper.length != 92) {
      throw const TvlException(
        TvlErrorCode.invalidFormat,
        'Invalid vault wrapper',
      );
    }
    if (await FileSystemEntity.type(target.path, followLinks: false) !=
        FileSystemEntityType.notFound) {
      throw const TvlException(TvlErrorCode.conflict, 'Vault already exists');
    }
    return wrapper;
  });

  Future<void> verifyCredential(VaultOperationCredential credential) async {
    final wrapper = await readWrapper();
    final input = VaultOperationCredential.workerInput(null, credential);
    await Isolate.run(() async {
      VaultOperationCredential.unwrap(
        await openSodium(),
        wrapper,
        input,
      ).dispose();
    });
  }

  Future<void> changePassword(String current, String replacement) =>
      _update((target) async {
        final previous = await _read(target);
        return Isolate.run(() async {
          final vault = TvlVaultCrypto(await openSodium());
          final master = vault.unwrap(previous, current);
          try {
            return _verifiedWrapper(vault, master, replacement);
          } finally {
            master.dispose();
          }
        });
      });

  static Uint8List _verifiedWrapper(
    TvlVaultCrypto vault,
    SecureKey master,
    String password,
  ) {
    final wrapper = vault.wrap(master, password);
    final verified = vault.unwrap(wrapper, password);
    try {
      if (vault.recoveryCode(verified) != vault.recoveryCode(master)) {
        throw const TvlException(
          TvlErrorCode.authenticationFailed,
          'Wrapper verification failed',
        );
      }
      return wrapper;
    } finally {
      verified.dispose();
    }
  }

  Future<void> _update(Future<Uint8List> Function(File) update) async {
    final target = (await _wrapper()).absolute;
    if (!_writing.add(target.path)) {
      throw const TvlException(TvlErrorCode.conflict, 'Vault update active');
    }
    RandomAccessFile? lock;
    Directory? scratch;
    try {
      await target.parent.create(recursive: true);
      lock = await File('${target.path}.lock').open(mode: FileMode.append);
      await lock.lock(FileLock.blockingExclusive);
      final wrapper = await update(target);
      scratch = await target.parent.createTemp('vault-stage-');
      final staged = File('${scratch.path}${Platform.pathSeparator}vault.tvk');
      await staged.writeAsBytes(wrapper, flush: true);
      await staged.rename(target.path);
    } finally {
      try {
        await scratch?.delete(recursive: true);
      } on FileSystemException {
        // A cleanup failure cannot undo a committed wrapper replacement.
      } finally {
        try {
          await lock?.close();
        } finally {
          _writing.remove(target.path);
        }
      }
    }
  }

  Future<Uint8List> readWrapper() async => _read(await _wrapper());

  static Future<Uint8List> _read(File target) async {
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
