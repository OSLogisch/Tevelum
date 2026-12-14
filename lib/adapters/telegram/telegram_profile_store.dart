import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import '../platform/device_secret_store.dart';
import 'telegram_connection_diagnostics.dart';

enum TelegramProfileError {
  invalidProfileId,
  invalidConfiguration,
  missingProfile,
  missingDatabaseKey,
  corruptRecord,
  configurationConflict,
  sessionCleanupPending,
  sessionInUse,
  sessionRevoked,
}

final class TelegramProfileException implements Exception {
  const TelegramProfileException(this.code);

  final TelegramProfileError code;

  @override
  String toString() => 'TelegramProfileException(${code.name})';
}

/// Access to per-profile data under an app-private, backup-excluded root.
abstract interface class TelegramSessionDirectories {
  /// Acquires a lease shared across all callers and processes. When the lease
  /// is held elsewhere, throw [TelegramProfileError.sessionInUse].
  /// This operation must not create the database or file directories.
  Future<TelegramSessionDirectoryLease> acquire(String profileId);
}

abstract interface class TelegramSessionDirectoryLease {
  String get databaseDirectory;
  String get filesDirectory;

  /// Includes any TDLib database or cached files at these locations.
  /// An inconclusive probe must fail with an error.
  Future<bool> hasSessionData();

  /// Creates or verifies the protected directories, rejecting unsafe paths.
  Future<void> prepare();

  /// Removes only data for this profile, keeping the exclusion lock intact.
  /// Removing absent files succeeds.
  Future<void> remove();

  Future<void> release();
}

final class TelegramApiConfiguration {
  const TelegramApiConfiguration._(this.apiId, this.apiHash);

  final int apiId;
  final String apiHash;
}

final class TelegramProfile {
  const TelegramProfile._(
    this.id, {
    required this.autoOpen,
    required this.pendingLogout,
    required this.cleanupPending,
  });

  final String id;
  final bool autoOpen;
  final bool pendingLogout;
  final bool cleanupPending;
}

enum _SessionState {
  unprovisioned,
  provisioned,
  authorized,
  revoked,
  logoutPending,
  cleanup,
  cleanupAndForget,
}

final class _ProfileRecord {
  const _ProfileRecord(this.config, this.autoOpen, this.state);

  final TelegramApiConfiguration config;
  final bool autoOpen;
  final _SessionState state;

  bool get cleanupPending =>
      state == _SessionState.cleanup || state == _SessionState.cleanupAndForget;

  TelegramProfile profile(String id) => TelegramProfile._(
    id,
    autoOpen: autoOpen,
    pendingLogout: state == _SessionState.logoutPending,
    cleanupPending: cleanupPending,
  );
}

final class TelegramProfileStore {
  TelegramProfileStore({
    required DeviceSecretStore secrets,
    required TelegramSessionDirectories directories,
    DeviceSecretAccess access = DeviceSecretAccess.deviceBound,
  }) : _secrets = secrets,
       _directories = directories,
       _access = access;

  static final _hex = RegExp(r'^[0-9a-f]{32}$');
  static final _apiHash = RegExp(r'^[0-9a-fA-F]{32}$');

  final DeviceSecretStore _secrets;
  final TelegramSessionDirectories _directories;
  final DeviceSecretAccess _access;

  /// Allocate an ID before setup so the caller can keep the same ID on retry.
  String newProfileId() => _randomBytes(
    16,
  ).map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();

  Future<TelegramProfile> configure(
    String profileId, {
    required int apiId,
    required String apiHash,
    bool autoOpen = false,
    void Function(TelegramSetupStage)? onStage,
  }) async {
    _validateId(profileId);
    if (!validConfiguration(apiId, apiHash)) {
      throw const TelegramProfileException(
        TelegramProfileError.invalidConfiguration,
      );
    }
    final config = TelegramApiConfiguration._(apiId, apiHash.toLowerCase());
    onStage?.call(TelegramSetupStage.acquireSession);
    final lease = await _directories.acquire(profileId);
    try {
      onStage?.call(TelegramSetupStage.readProfile);
      final current = await _readRecord(profileId);
      if (current?.cleanupPending ?? false) {
        throw const TelegramProfileException(
          TelegramProfileError.sessionCleanupPending,
        );
      }
      if (current == null) {
        final orphanedKey = await _secrets.read(_databaseKeyId(profileId));
        if (orphanedKey != null || await lease.hasSessionData()) {
          _clear(orphanedKey);
          throw const TelegramProfileException(
            TelegramProfileError.configurationConflict,
          );
        }
      }
      if (current != null &&
          (current.config.apiId != config.apiId ||
              current.config.apiHash != config.apiHash)) {
        throw const TelegramProfileException(
          TelegramProfileError.configurationConflict,
        );
      }
      final record = _ProfileRecord(
        config,
        autoOpen,
        current?.state ?? _SessionState.unprovisioned,
      );
      onStage?.call(TelegramSetupStage.saveProfile);
      await _writeRecord(profileId, record);
      return record.profile(profileId);
    } finally {
      await lease.release();
    }
  }

  Future<TelegramProfile?> getProfile(String profileId) async {
    _validateId(profileId);
    return (await _readRecord(profileId))?.profile(profileId);
  }

  /// Borrows the prepared TDLib parameters until [TelegramSession.close].
  /// The caller holds the lease throughout TDLib's lifetime, including close.
  Future<TelegramSession> openSession(
    String profileId, {
    void Function(TelegramSetupStage)? onStage,
  }) async {
    _validateId(profileId);
    onStage?.call(TelegramSetupStage.acquireSession);
    final lease = await _directories.acquire(profileId);
    Uint8List? key;
    try {
      onStage?.call(TelegramSetupStage.readProfile);
      var record = await _readRecord(profileId);
      if (record == null) {
        throw const TelegramProfileException(
          TelegramProfileError.missingProfile,
        );
      }
      if (record.cleanupPending) {
        throw const TelegramProfileException(
          TelegramProfileError.sessionCleanupPending,
        );
      }
      if (record.state == _SessionState.revoked) {
        throw const TelegramProfileException(
          TelegramProfileError.sessionRevoked,
        );
      }
      final keyId = _databaseKeyId(profileId);
      onStage?.call(TelegramSetupStage.readDatabaseKey);
      key = await _secrets.read(keyId);
      if (key == null) {
        if (record.state != _SessionState.unprovisioned ||
            await lease.hasSessionData()) {
          throw const TelegramProfileException(
            TelegramProfileError.missingDatabaseKey,
          );
        }
        final generated = _randomBytes(32);
        try {
          onStage?.call(TelegramSetupStage.saveDatabaseKey);
          await _secrets.write(keyId, generated, access: _access);
          key = await _secrets.read(keyId);
          if (key == null) {
            throw const TelegramProfileException(
              TelegramProfileError.missingDatabaseKey,
            );
          }
          if (!_sameBytes(generated, key)) {
            throw const TelegramProfileException(
              TelegramProfileError.corruptRecord,
            );
          }
        } finally {
          _clear(generated);
        }
      }
      if (key.length != 32) {
        throw const TelegramProfileException(
          TelegramProfileError.corruptRecord,
        );
      }
      if (record.state == _SessionState.unprovisioned) {
        record = _ProfileRecord(
          record.config,
          record.autoOpen,
          _SessionState.provisioned,
        );
        onStage?.call(TelegramSetupStage.saveProfile);
        await _writeRecord(profileId, record);
      }
      onStage?.call(TelegramSetupStage.prepareSessionDirectories);
      await lease.prepare();
      return TelegramSession._(this, profileId, lease, record, key);
    } catch (_) {
      _clear(key);
      await lease.release();
      rethrow;
    }
  }

  Future<void> removeLocalSession(
    String profileId, {
    bool forgetConfiguration = false,
  }) async {
    _validateId(profileId);
    final lease = await _directories.acquire(profileId);
    try {
      await _removeLocalSession(profileId, lease, forgetConfiguration);
    } finally {
      await lease.release();
    }
  }

  Future<void> _removeLocalSession(
    String profileId,
    TelegramSessionDirectoryLease lease,
    bool forgetConfiguration,
  ) async {
    final record = await _readRecord(profileId);
    if (record == null) {
      // An explicitly selected profile can be removed even if its
      // configuration disappeared from secure storage.
      await lease.remove();
      await _secrets.delete(_databaseKeyId(profileId));
      return;
    }

    final forget =
        forgetConfiguration || record.state == _SessionState.cleanupAndForget;
    final state = forget
        ? _SessionState.cleanupAndForget
        : _SessionState.cleanup;
    if (record.state != state) {
      await _writeRecord(
        profileId,
        _ProfileRecord(record.config, false, state),
      );
    }
    await lease.remove();
    await _secrets.delete(_databaseKeyId(profileId));
    if (forget) {
      await _secrets.delete(_profileRecordId(profileId));
    } else {
      await _writeRecord(
        profileId,
        _ProfileRecord(record.config, false, _SessionState.unprovisioned),
      );
    }
  }

  Future<_ProfileRecord?> _readRecord(String profileId) async {
    final bytes = await _secrets.read(_profileRecordId(profileId));
    if (bytes == null) return null;
    try {
      final decoded = jsonDecode(utf8.decode(bytes));
      if (decoded case {
        'version': 1,
        'apiId': final int apiId,
        'apiHash': final String apiHash,
        'autoOpen': final bool autoOpen,
        'session': final String session,
      } when validConfiguration(apiId, apiHash)) {
        return _ProfileRecord(
          TelegramApiConfiguration._(apiId, apiHash),
          autoOpen,
          _SessionState.values.byName(session),
        );
      }
    } on FormatException {
      // Malformed secure-storage data is reported without exposing its value.
    } on ArgumentError {
      // An unknown session state is also a corrupt record.
    } finally {
      _clear(bytes);
    }
    throw const TelegramProfileException(TelegramProfileError.corruptRecord);
  }

  Future<void> _writeRecord(String profileId, _ProfileRecord record) async {
    final bytes = utf8.encode(
      jsonEncode({
        'version': 1,
        'apiId': record.config.apiId,
        'apiHash': record.config.apiHash,
        'autoOpen': record.autoOpen,
        'session': record.state.name,
      }),
    );
    try {
      await _secrets.write(_profileRecordId(profileId), bytes, access: _access);
    } finally {
      _clear(bytes);
    }
  }

  static bool validConfiguration(int apiId, String apiHash) =>
      apiId > 0 &&
      apiId <= 0x7fffffff &&
      apiHash.length == 32 &&
      _apiHash.hasMatch(apiHash);

  static void _validateId(String profileId) {
    if (profileId.length != 32 || !_hex.hasMatch(profileId)) {
      throw const TelegramProfileException(
        TelegramProfileError.invalidProfileId,
      );
    }
  }

  static DeviceSecretId _profileRecordId(String profileId) =>
      DeviceSecretId(DeviceSecretNamespace.telegramProfile, profileId);

  static DeviceSecretId _databaseKeyId(String profileId) =>
      DeviceSecretId(DeviceSecretNamespace.telegramDatabase, profileId);
}

final class TelegramSession {
  TelegramSession._(
    this._store,
    this._profileId,
    this._lease,
    this._record,
    this._key,
  );

  final TelegramProfileStore _store;
  final String _profileId;
  final TelegramSessionDirectoryLease _lease;
  _ProfileRecord _record;
  final Uint8List _key;
  Future<void> _operations = Future<void>.value();
  Future<void>? _closing;
  bool _removing = false;

  TelegramApiConfiguration get config {
    _checkUsable();
    return _record.config;
  }

  Uint8List get databaseKey {
    _checkUsable();
    return _key.asUnmodifiableView();
  }

  String get databaseDirectory {
    _checkUsable();
    return _lease.databaseDirectory;
  }

  String get filesDirectory {
    _checkUsable();
    return _lease.filesDirectory;
  }

  bool get pendingLogout => _record.state == _SessionState.logoutPending;

  bool get wasAuthorized => _record.state == _SessionState.authorized;

  Future<void> markAuthorized() => _markState(_SessionState.authorized);
  Future<void> markRevoked() => _markState(_SessionState.revoked);
  Future<void> markLogoutPending() => _markState(_SessionState.logoutPending);

  Future<void> _markState(_SessionState state) {
    _checkUsable();
    return _enqueue(() async {
      if (_record.state == state || _record.state == _SessionState.revoked) {
        return;
      }
      final updated = _ProfileRecord(_record.config, _record.autoOpen, state);
      await _store._writeRecord(_profileId, updated);
      _record = updated;
    });
  }

  /// Call after TDLib is fully closed.
  Future<void> removeLocalSession({bool forgetConfiguration = false}) {
    if (_closing != null) throw StateError('Telegram session is closed');
    _removing = true;
    _clear(_key);
    return _enqueue(
      () => _store._removeLocalSession(_profileId, _lease, forgetConfiguration),
    );
  }

  /// Clears this handle's key and releases the profile for reuse.
  Future<void> close() => _closing ??= _enqueue(() async {
    _clear(_key);
    await _lease.release();
  });

  void _checkUsable() {
    if (_closing != null || _removing) {
      throw StateError('Telegram session is closed or being removed');
    }
  }

  Future<void> _enqueue(Future<void> Function() operation) {
    final result = _operations.then((_) => operation());
    _operations = result.then((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }
}

Uint8List _randomBytes(int length) {
  final random = Random.secure();
  final bytes = Uint8List(length);
  for (var i = 0; i < length; i++) {
    bytes[i] = random.nextInt(256);
  }
  return bytes;
}

bool _sameBytes(Uint8List left, Uint8List right) {
  if (left.length != right.length) return false;
  var difference = 0;
  for (var i = 0; i < left.length; i++) {
    difference |= left[i] ^ right[i];
  }
  return difference == 0;
}

void _clear(Uint8List? bytes) => bytes?.fillRange(0, bytes.length, 0);
