import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:tevelum/adapters/platform/device_secret_store.dart';
import 'package:tevelum/adapters/telegram/telegram_profile_store.dart';

const _profileId = '0123456789abcdef0123456789abcdef';
const _otherId = 'fedcba9876543210fedcba9876543210';
const _apiHash = '00112233445566778899aabbccddeeff';

void main() {
  late _MemorySecrets secrets;
  late _SessionDirectories directories;
  late TelegramProfileStore store;

  setUp(() {
    secrets = _MemorySecrets();
    directories = _SessionDirectories();
    store = TelegramProfileStore(secrets: secrets, directories: directories);
  });

  Future<void> configure([String id = _profileId]) async {
    await store.configure(id, apiId: 123, apiHash: _apiHash, autoOpen: true);
  }

  test(
    'opening the profile after restart reuses key and directories',
    () async {
      await configure();
      final original = await store.openSession(_profileId);
      final key = Uint8List.fromList(original.databaseKey);
      final databaseDirectory = original.databaseDirectory;
      final filesDirectory = original.filesDirectory;
      await original.close();

      final restarted = TelegramProfileStore(
        secrets: secrets,
        directories: directories,
      );
      final session = await restarted.openSession(_profileId);
      addTearDown(session.close);
      expect(session.databaseKey, orderedEquals(key));
      expect(session.databaseDirectory, databaseDirectory);
      expect(session.filesDirectory, filesDirectory);
      expect(session.config.apiHash, _apiHash);
      expect(session.config.apiId, 123);
      expect((await restarted.getProfile(_profileId))?.autoOpen, isTrue);
    },
  );

  test('unreadable existing key does not trigger key replacement', () async {
    await configure();
    final session = await store.openSession(_profileId);
    await session.close();
    secrets.removeDatabaseKeys();

    await expectLater(
      store.openSession(_profileId),
      throwsA(_profileError(TelegramProfileError.missingDatabaseKey)),
    );
    expect(secrets.databaseKeyWrites, 1);
  });

  test('existing directory contents forbid initial key creation', () async {
    await configure();
    directories.sessionData.add(_profileId);

    await expectLater(
      store.openSession(_profileId),
      throwsA(_profileError(TelegramProfileError.missingDatabaseKey)),
    );
    expect(secrets.databaseKeyWrites, 0);
  });

  test('setup interrupted after key write resumes with that key', () async {
    await configure();
    secrets.abortNextKeyReadBack = true;
    await expectLater(
      store.openSession(_profileId),
      throwsA(
        isA<DeviceSecretStoreException>().having(
          (error) => error.code,
          'code',
          DeviceSecretStoreError.unlockCancelled,
        ),
      ),
    );
    expect(directories.prepared, isEmpty);

    final resumed = await store.openSession(_profileId);
    addTearDown(resumed.close);
    expect(resumed.databaseKey, hasLength(32));
    expect(secrets.databaseKeyWrites, 1);
  });

  test('concurrent opens permit a single session lease', () async {
    await configure();
    final another = TelegramProfileStore(
      secrets: secrets,
      directories: directories,
    );
    final first = store.openSession(_profileId);
    await expectLater(
      another.openSession(_profileId),
      throwsA(_profileError(TelegramProfileError.sessionInUse)),
    );
    final session = await first;
    addTearDown(session.close);
    expect(secrets.databaseKeyWrites, 1);
  });

  test(
    'a new profile with the same API configuration has a different key',
    () async {
      await configure();
      await configure(_otherId);
      final first = await store.openSession(_profileId);
      addTearDown(first.close);
      final second = await store.openSession(_otherId);
      addTearDown(second.close);
      expect(first.databaseKey, isNot(orderedEquals(second.databaseKey)));
      expect(first.databaseDirectory, isNot(second.databaseDirectory));
    },
  );

  test('profile API identity cannot be silently changed', () async {
    await configure();
    await expectLater(
      store.configure(_profileId, apiId: 124, apiHash: _apiHash),
      throwsA(_profileError(TelegramProfileError.configurationConflict)),
    );
    final session = await store.openSession(_profileId);
    addTearDown(session.close);
    expect(session.config.apiId, 123);
  });

  test('pending remote logout survives recreation of the store', () async {
    await configure();
    final original = await store.openSession(_profileId);
    await original.markLogoutPending();
    await original.close();

    final restarted = TelegramProfileStore(
      secrets: secrets,
      directories: directories,
    );
    final session = await restarted.openSession(_profileId);
    addTearDown(session.close);
    expect(session.pendingLogout, isTrue);
  });

  test(
    'interrupted cleanup blocks reuse and resumes with config retained',
    () async {
      await configure();
      final session = await store.openSession(_profileId);
      final key = Uint8List.fromList(session.databaseKey);
      directories.failRemove = true;
      await expectLater(session.removeLocalSession(), throwsStateError);
      await session.close();

      await expectLater(
        store.openSession(_profileId),
        throwsA(_profileError(TelegramProfileError.sessionCleanupPending)),
      );

      directories.failRemove = false;
      await store.removeLocalSession(_profileId);
      expect((await store.getProfile(_profileId))?.autoOpen, isFalse);
      final reopened = await store.openSession(_profileId);
      addTearDown(reopened.close);
      expect(reopened.config.apiHash, _apiHash);
      expect(reopened.databaseKey, isNot(orderedEquals(key)));
    },
  );

  test('interrupted configuration removal stays requested on retry', () async {
    await configure();
    directories.failRemove = true;
    await expectLater(
      store.removeLocalSession(_profileId, forgetConfiguration: true),
      throwsStateError,
    );

    directories.failRemove = false;
    await store.removeLocalSession(_profileId);

    expect(await store.getProfile(_profileId), isNull);
    await expectLater(
      store.openSession(_profileId),
      throwsA(_profileError(TelegramProfileError.missingProfile)),
    );
  });

  test('missing configuration cannot rebind existing session files', () async {
    directories.sessionData.add(_profileId);

    await expectLater(
      store.configure(_profileId, apiId: 123, apiHash: _apiHash),
      throwsA(_profileError(TelegramProfileError.configurationConflict)),
    );
    expect(await store.getProfile(_profileId), isNull);
  });

  test('explicit local removal can clean up an orphaned session', () async {
    await configure();
    final session = await store.openSession(_profileId);
    await session.close();

    secrets.records.remove(
      const DeviceSecretId(DeviceSecretNamespace.telegramProfile, _profileId),
    );
    await store.removeLocalSession(_profileId);

    expect(directories.sessionData, isEmpty);
    expect(secrets.records, isEmpty);
  });

  test('local removal leaves vault quick access records intact', () async {
    await configure();
    final session = await store.openSession(_profileId);
    final vaultId = const DeviceSecretId(
      DeviceSecretNamespace.vaultQuickAccess,
      _profileId,
    );
    await secrets.write(
      vaultId,
      Uint8List.fromList([1, 2, 3]),
      access: DeviceSecretAccess.userPresence,
    );

    await session.removeLocalSession(forgetConfiguration: true);
    await session.close();

    expect(await secrets.read(vaultId), orderedEquals([1, 2, 3]));
    expect(await store.getProfile(_profileId), isNull);
  });

  test('session close clears the borrowed key buffer', () async {
    await configure();
    final session = await store.openSession(_profileId);
    final key = session.databaseKey;
    await session.close();

    expect(key, everyElement(0));
    expect(() => session.databaseKey, throwsStateError);
  });
}

Matcher _profileError(TelegramProfileError code) =>
    isA<TelegramProfileException>().having((error) => error.code, 'code', code);

class _MemorySecrets implements DeviceSecretStore {
  final records = <DeviceSecretId, Uint8List>{};
  int databaseKeyWrites = 0;
  bool abortNextKeyReadBack = false;
  bool _cancelRead = false;

  @override
  Future<Uint8List?> read(DeviceSecretId id) async {
    if (_cancelRead && id.namespace == DeviceSecretNamespace.telegramDatabase) {
      _cancelRead = false;
      throw const DeviceSecretStoreException(
        DeviceSecretStoreError.unlockCancelled,
      );
    }
    final value = records[id];
    return value == null ? null : Uint8List.fromList(value);
  }

  @override
  Future<void> write(
    DeviceSecretId id,
    Uint8List value, {
    required DeviceSecretAccess access,
  }) async {
    records[id] = Uint8List.fromList(value);
    if (id.namespace == DeviceSecretNamespace.telegramDatabase) {
      databaseKeyWrites++;
      if (abortNextKeyReadBack) {
        abortNextKeyReadBack = false;
        _cancelRead = true;
      }
    }
  }

  @override
  Future<void> delete(DeviceSecretId id) async => records.remove(id);

  void removeDatabaseKeys() {
    records.removeWhere(
      (id, _) => id.namespace == DeviceSecretNamespace.telegramDatabase,
    );
  }
}

class _SessionDirectories implements TelegramSessionDirectories {
  final locked = <String>{};
  final prepared = <String>{};
  final sessionData = <String>{};
  bool failRemove = false;

  @override
  Future<TelegramSessionDirectoryLease> acquire(String profileId) async {
    if (!locked.add(profileId)) {
      throw const TelegramProfileException(TelegramProfileError.sessionInUse);
    }
    return _DirectoryLease(this, profileId);
  }
}

class _DirectoryLease implements TelegramSessionDirectoryLease {
  _DirectoryLease(this.owner, this.id);

  final _SessionDirectories owner;
  final String id;

  @override
  String get databaseDirectory => '/private/$id/database';

  @override
  String get filesDirectory => '/private/$id/files';

  @override
  Future<bool> hasSessionData() async => owner.sessionData.contains(id);

  @override
  Future<void> prepare() async {
    owner.prepared.add(id);
    owner.sessionData.add(id);
  }

  @override
  Future<void> remove() async {
    if (owner.failRemove) throw StateError('Simulated directory failure');
    owner.prepared.remove(id);
    owner.sessionData.remove(id);
  }

  @override
  Future<void> release() async => owner.locked.remove(id);
}
