import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:sodium/sodium_sumo.dart';
import 'package:tvl_core/tvl_core.dart';

import '../adapters/platform/device_secret_store.dart';
import '../adapters/platform/native_telegram_storage.dart';
import 'catalog_installation.dart';
import 'local_vault.dart';

/// Protects the master key with device-bound user presence. The local flag
/// controls which unlock action to show and contains no key material.
final class VaultQuickAccess {
  const VaultQuickAccess(
    this.vault, {
    this.secrets = const NativeDeviceSecretStore(),
  });

  final LocalVault vault;
  final DeviceSecretStore secrets;

  Future<File> _flag() async => File(
    '${(await vault.directory()).path}${Platform.pathSeparator}quick-access',
  );

  Future<bool> enabled() async =>
      await FileSystemEntity.type((await _flag()).path, followLinks: false) ==
      FileSystemEntityType.file;

  Future<DeviceSecretId> _id() async {
    final sodium = await LocalVault.openSodium();
    final installation = await catalogInstallationId(
      await vault.directory(),
      sodium.randombytes.buf(16),
    );
    final scope = installation
        .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
        .join();
    return DeviceSecretId(DeviceSecretNamespace.vaultQuickAccess, scope);
  }

  Future<void> enable(String password) async {
    final wrapper = await vault.readWrapper();
    final record = await Isolate.run(() async {
      final master = TvlVaultCrypto(
        await LocalVault.openSodium(),
      ).unwrap(wrapper, password);
      try {
        final bytes = master.extractBytes();
        try {
          return Uint8List(wrapper.length + bytes.length)
            ..setRange(0, wrapper.length, wrapper)
            ..setRange(wrapper.length, wrapper.length + bytes.length, bytes);
        } finally {
          bytes.fillRange(0, bytes.length, 0);
        }
      } finally {
        master.dispose();
      }
    });
    try {
      final id = await _id();
      await secrets.write(id, record, access: DeviceSecretAccess.userPresence);
      try {
        await (await _flag()).create();
      } on Object {
        await secrets.delete(id);
        rethrow;
      }
    } finally {
      record.fillRange(0, record.length, 0);
    }
  }

  Future<void> disable() async {
    await secrets.delete(await _id());
    final flag = await _flag();
    if (await flag.exists()) await flag.delete();
  }

  Future<Uint8List?> read() async =>
      await enabled() ? secrets.read(await _id()) : null;

  static bool matches(Uint8List wrapper, Uint8List record) =>
      record.length == wrapper.length + 32 &&
      listEquals(Uint8List.sublistView(record, 0, wrapper.length), wrapper);

  static SecureKey unwrap(Sodium sodium, Uint8List wrapper, Uint8List record) {
    try {
      if (matches(wrapper, record)) {
        return sodium.secureCopy(Uint8List.sublistView(record, wrapper.length));
      }
      throw const TvlException(
        TvlErrorCode.conflict,
        'Device access record expired',
      );
    } finally {
      record.fillRange(0, record.length, 0);
    }
  }
}
