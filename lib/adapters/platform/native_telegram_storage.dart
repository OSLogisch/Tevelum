import 'dart:io';

import 'package:flutter/services.dart';

import '../telegram/telegram_profile_store.dart';
import 'device_secret_store.dart';

const _channel = MethodChannel('app.tevelum/private_storage');

Future<Directory> nativeBackupDirectory() =>
    _protectedDirectory('backupDirectory');

Future<Directory> nativeRestoreScratchDirectory() =>
    _protectedDirectory('restoreScratchDirectory');

Future<Directory> _protectedDirectory(String method) async {
  final path = await _invokeDirectory<String>(method, const {});
  if (path == null || path.isEmpty || !Directory(path).isAbsolute) {
    throw const DeviceSecretStoreException(DeviceSecretStoreError.unavailable);
  }
  return Directory(path);
}

final class NativeDeviceSecretStore implements DeviceSecretStore {
  const NativeDeviceSecretStore();

  @override
  Future<Uint8List?> read(DeviceSecretId id) async {
    final bytes = await _invoke<Uint8List>('secretRead', {'id': _recordId(id)});
    // The engine owns the read-only response buffer. Callers zero their copy.
    return bytes == null ? null : Uint8List.fromList(bytes);
  }

  @override
  Future<void> write(
    DeviceSecretId id,
    Uint8List value, {
    required DeviceSecretAccess access,
  }) async {
    await _invoke<void>('secretWrite', {
      'id': _recordId(id),
      'value': value,
      'access': access.name,
    });
  }

  @override
  Future<void> delete(DeviceSecretId id) async {
    await _invoke<void>('secretDelete', {'id': _recordId(id)});
  }

  static String _recordId(DeviceSecretId id) =>
      '${id.namespace.name}.${id.scope}';

  static Future<T?> _invoke<T>(
    String method,
    Map<String, Object> arguments,
  ) async {
    try {
      return await _channel.invokeMethod<T>(method, arguments);
    } on MissingPluginException {
      throw _nativeFailure(method, DeviceSecretStoreError.missingNativeBridge);
    } on PlatformException catch (error) {
      final code = switch (error.code) {
        'unlockCancelled' => DeviceSecretStoreError.unlockCancelled,
        'accessDenied' => DeviceSecretStoreError.accessDenied,
        _ => DeviceSecretStoreError.unavailable,
      };
      throw _nativeFailure(method, code, error.details);
    }
  }
}

final class NativeTelegramSessionDirectories
    implements TelegramSessionDirectories {
  const NativeTelegramSessionDirectories();

  @override
  Future<TelegramSessionDirectoryLease> acquire(String profileId) async {
    final data = await _invokeDirectory<Map<Object?, Object?>>(
      'sessionAcquire',
      {'profileId': profileId},
    );
    if (data case {
      'token': final String token,
      'databaseDirectory': final String database,
      'filesDirectory': final String files,
    } when token.isNotEmpty && database.isNotEmpty && files.isNotEmpty) {
      return _NativeDirectoryLease(token, database, files);
    }
    throw const DeviceSecretStoreException(DeviceSecretStoreError.unavailable);
  }
}

final class _NativeDirectoryLease implements TelegramSessionDirectoryLease {
  const _NativeDirectoryLease(
    this._token,
    this.databaseDirectory,
    this.filesDirectory,
  );

  final String _token;

  @override
  final String databaseDirectory;

  @override
  final String filesDirectory;

  @override
  Future<bool> hasSessionData() async =>
      await _invoke<bool>('sessionHasData') ??
      (throw const DeviceSecretStoreException(
        DeviceSecretStoreError.unavailable,
      ));

  @override
  Future<void> prepare() async => _invoke<void>('sessionPrepare');

  @override
  Future<void> remove() async => _invoke<void>('sessionRemove');

  @override
  Future<void> release() async => _invoke<void>('sessionRelease');

  Future<T?> _invoke<T>(String method) =>
      _invokeDirectory<T>(method, {'token': _token});
}

Future<T?> _invokeDirectory<T>(
  String method,
  Map<String, Object> arguments,
) async {
  try {
    return await _channel.invokeMethod<T>(method, arguments);
  } on MissingPluginException {
    throw _nativeFailure(method, DeviceSecretStoreError.missingNativeBridge);
  } on PlatformException catch (error) {
    if (error.code == 'sessionInUse') {
      throw const TelegramProfileException(TelegramProfileError.sessionInUse);
    }
    final code = error.code == 'accessDenied'
        ? DeviceSecretStoreError.accessDenied
        : DeviceSecretStoreError.unavailable;
    throw _nativeFailure(method, code, error.details);
  }
}

DeviceSecretStoreException _nativeFailure(
  String method,
  DeviceSecretStoreError code, [
  Object? details,
]) => DeviceSecretStoreException(
  code,
  operation: DeviceSecretOperation.values.byName(method),
  nativeStatus:
      details is int && details >= -2147483648 && details <= 2147483647
      ? details
      : null,
);
