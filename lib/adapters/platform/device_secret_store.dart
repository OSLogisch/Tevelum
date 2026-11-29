import 'dart:typed_data';

enum DeviceSecretNamespace {
  telegramProfile,
  telegramDatabase,
  vaultQuickAccess,
}

enum DeviceSecretAccess {
  /// The current OS user on this installation. Never synced or backed up.
  deviceBound,

  /// Reading the stored secret must require OS-verified user presence.
  userPresence,
}

final class DeviceSecretId {
  const DeviceSecretId(this.namespace, this.scope);

  final DeviceSecretNamespace namespace;
  final String scope;

  @override
  bool operator ==(Object other) =>
      other is DeviceSecretId &&
      other.namespace == namespace &&
      other.scope == scope;

  @override
  int get hashCode => Object.hash(namespace, scope);
}

enum DeviceSecretStoreError {
  unlockCancelled,
  unavailable,
  accessDenied,
  missingNativeBridge,
}

enum DeviceSecretOperation {
  secretRead,
  secretWrite,
  secretDelete,
  sessionAcquire,
  sessionHasData,
  sessionPrepare,
  sessionRemove,
  sessionRelease,
  backupDirectory,
  restoreScratchDirectory,
}

final class DeviceSecretStoreException implements Exception {
  const DeviceSecretStoreException(
    this.code, {
    this.operation,
    this.nativeStatus,
  });

  final DeviceSecretOperation? operation;
  final int? nativeStatus;

  final DeviceSecretStoreError code;

  @override
  String toString() => 'DeviceSecretStoreException(${code.name})';
}

/// Native secure storage for private, installation-bound records.
///
/// Adapters enforce the requested protection on the record itself, and fail
/// closed when a policy is unavailable. They exclude the records and any
/// backing data from backups, migration and synchronization.
abstract interface class DeviceSecretStore {
  /// Returns an owned buffer for the caller to clear. A null result means
  /// the record is absent. Cancellation or access errors must be reported
  /// separately.
  Future<Uint8List?> read(DeviceSecretId id);

  /// Replaces one record atomically and durably. The adapter may borrow
  /// [value] only until this future completes.
  Future<void> write(
    DeviceSecretId id,
    Uint8List value, {
    required DeviceSecretAccess access,
  });

  /// Removes the record. Removing an absent record succeeds.
  Future<void> delete(DeviceSecretId id);
}
