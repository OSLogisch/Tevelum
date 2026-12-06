import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:sodium/sodium_sumo.dart';
import 'package:tvl_core/tvl_core.dart';

import '../adapters/platform/device_secret_store.dart';
import '../adapters/platform/native_telegram_storage.dart';
import 'cloud_metadata.dart';
import 'cloud_sync.dart';
import 'cloud_tree.dart';
import 'cloud_vault_session.dart';
import 'local_vault.dart';
import 'storage_transport.dart';

/// Local information needed to select a vault before authenticating. The
/// authoritative profile, gallery names and filesystem live in cloud metadata.
final class CloudVaultRecord {
  const CloudVaultRecord({
    required this.id,
    required this.topic,
    required this.name,
    required this.icon,
    required this.color,
    this.quickAccess = false,
  });

  final String id;
  final StorageTopicRef topic;
  final String name;
  final int icon;
  final int color;
  final bool quickAccess;

  CloudVaultRecord withProfile(CloudVaultProfile profile) => CloudVaultRecord(
    id: id,
    topic: topic,
    name: profile.name,
    icon: profile.icon,
    color: profile.color,
    quickAccess: quickAccess,
  );
}

final class CloudVaultStore {
  const CloudVaultStore(
    this._local, {
    DeviceSecretStore secrets = const NativeDeviceSecretStore(),
  }) : _secrets = secrets;

  static const metadataTopic = 'Tevelum Vault Index';
  final LocalVault _local;
  final DeviceSecretStore _secrets;

  Future<List<CloudVaultRecord>> list() async {
    final root = await _root();
    if (!await root.exists()) return const [];
    final results = <CloudVaultRecord>[];
    await for (final child in root.list(followLinks: false)) {
      if (child is! Directory) continue;
      final folder = child.uri.pathSegments.reversed.skip(1).first;
      if (!_vaultFolder.hasMatch(folder)) continue;
      final record = await _read(File.fromUri(child.uri.resolve('vault.json')));
      if (record != null && _folder(record.topic.scope) == folder) {
        results.add(record);
      }
    }
    return results..sort((left, right) => left.name.compareTo(right.name));
  }

  Future<CloudVaultRecord> attach(
    StorageTransport storage,
    StorageScope scope, {
    required VaultSetup setup,
    required String password,
    CloudVaultProfile? initialProfile,
  }) async {
    final target = await _directory(scope);
    if (await target.exists()) {
      throw const TvlException(
        TvlErrorCode.conflict,
        'Vault already registered',
      );
    }
    final group = await storage.inspectGroup(scope);
    if (group.scope != scope ||
        group.autoDelete != Duration.zero ||
        !group.canSendDocuments) {
      throw const StorageTransportException(StorageTransportProblem.forbidden);
    }
    var topic = await _findTopic(storage, scope);
    if (topic == null) {
      if (initialProfile == null) throw _unavailable;
      if (!group.canCreateTopics) {
        throw const StorageTransportException(
          StorageTransportProblem.forbidden,
        );
      }
      topic = await storage.createTopic(scope, metadataTopic);
    }
    if (topic.ref.scope != scope ||
        topic.isGeneral ||
        topic.isHidden ||
        topic.isClosed) {
      throw _unavailable;
    }

    final sodium = await LocalVault.openSodium();
    final master = await _unwrap(sodium, setup.wrapper, password);
    final codec = CloudMetadataCodec(
      sodium,
      chatId: scope.chatId,
      topicId: topic.ref.topicId,
    );
    final sync = CloudSync(
      storage,
      topic.ref,
      codec,
      directory: _local.directory,
    );
    final session = CloudVaultSession(storage, sync, codec, master);
    master.dispose();
    try {
      await session.refresh(discoverTopics: false);
      if (session.tree.profile == null && initialProfile != null) {
        await session.saveProfile(initialProfile);
      }
      final profile = session.tree.profile;
      if (profile == null) throw _unavailable;
      final record = CloudVaultRecord(
        id: codec.newId(),
        topic: topic.ref,
        name: profile.name,
        icon: profile.icon,
        color: profile.color,
      );
      final root = await _root();
      await root.create(recursive: true);
      final staging = await root.createTemp('vault-');
      try {
        await LocalVault(directory: () async => staging).create(setup.wrapper);
        await _writeRecord(staging, record);
        await staging.rename(target.path);
      } finally {
        if (await staging.exists()) await staging.delete(recursive: true);
      }
      return record;
    } finally {
      await session.close();
    }
  }

  Future<CloudVaultSession> unlock(
    StorageTransport storage,
    CloudVaultRecord record, {
    String? password,
    StorageTopicRef? backupTopic,
    bool discoverTopics = true,
  }) async {
    final sodium = await LocalVault.openSodium();
    final master = password == null
        ? await _quickKey(sodium, record)
        : await _unwrap(
            sodium,
            await _wrapper(record.topic.scope).readWrapper(),
            password,
          );
    CloudVaultSession? session;
    try {
      final codec = CloudMetadataCodec(
        sodium,
        chatId: record.topic.scope.chatId,
        topicId: record.topic.topicId,
      );
      final sync = CloudSync(
        storage,
        record.topic,
        codec,
        directory: _local.directory,
      );
      session = CloudVaultSession(
        storage,
        sync,
        codec,
        master,
        journal: _wrapper(record.topic.scope),
        watch: true,
        backupTopic: backupTopic,
      );
      await session.refresh(discoverTopics: false);
      if (session.tree.profile == null) throw _unavailable;
      if (discoverTopics) {
        try {
          await session.refresh();
        } on StorageTransportException {
          // Keep the authenticated vault available if the forum scan fails.
        } on TvlException {
          // A concurrent edit can be reconciled on the next refresh.
        }
      }
      return session;
    } on Object {
      await session?.close();
      rethrow;
    } finally {
      master.dispose();
    }
  }

  Future<CloudVaultRecord> cacheProfile(
    CloudVaultRecord record,
    CloudVaultProfile profile,
  ) async {
    final updated = record.withProfile(profile);
    if (updated.name == record.name &&
        updated.icon == record.icon &&
        updated.color == record.color) {
      return record;
    }
    await _saveRecord(updated);
    return updated;
  }

  Future<void> verifyPassword(CloudVaultRecord record, String password) async {
    final sodium = await LocalVault.openSodium();
    final master = await _unwrap(
      sodium,
      await _wrapper(record.topic.scope).readWrapper(),
      password,
    );
    master.dispose();
  }

  Future<CloudVaultRecord> setQuickAccess(
    CloudVaultRecord record,
    String password, {
    required bool enabled,
  }) async {
    final sodium = await LocalVault.openSodium();
    final master = await _unwrap(
      sodium,
      await _wrapper(record.topic.scope).readWrapper(),
      password,
    );
    try {
      if (enabled) {
        final bytes = master.extractBytes();
        try {
          await _secrets.write(
            _quickId(record),
            bytes,
            access: DeviceSecretAccess.userPresence,
          );
        } finally {
          bytes.fillRange(0, bytes.length, 0);
        }
      } else {
        await _secrets.delete(_quickId(record));
      }
      final updated = CloudVaultRecord(
        id: record.id,
        topic: record.topic,
        name: record.name,
        icon: record.icon,
        color: record.color,
        quickAccess: enabled,
      );
      await _saveRecord(updated);
      return updated;
    } finally {
      master.dispose();
    }
  }

  Future<SecureKey> _quickKey(
    SodiumSumo sodium,
    CloudVaultRecord record,
  ) async {
    if (!record.quickAccess) throw _unavailable;
    final bytes = await _secrets.read(_quickId(record));
    if (bytes == null) throw _unavailable;
    try {
      if (bytes.length != 32) throw _unavailable;
      return sodium.secureCopy(bytes);
    } finally {
      bytes.fillRange(0, bytes.length, 0);
    }
  }

  static DeviceSecretId _quickId(CloudVaultRecord record) =>
      DeviceSecretId(DeviceSecretNamespace.vaultQuickAccess, record.id);

  static Future<SecureKey> _unwrap(
    SodiumSumo sodium,
    Uint8List wrapper,
    String password,
  ) async {
    final transferable = await Isolate.run(() => _derive(wrapper, password));
    final bytes = transferable.materialize().asUint8List();
    try {
      return sodium.secureCopy(bytes);
    } finally {
      bytes.fillRange(0, bytes.length, 0);
    }
  }

  static Future<TransferableTypedData> _derive(
    Uint8List wrapper,
    String password,
  ) async {
    final master = TvlVaultCrypto(
      await LocalVault.openSodium(),
    ).unwrap(wrapper, password);
    try {
      final bytes = master.extractBytes();
      try {
        return TransferableTypedData.fromList([bytes]);
      } finally {
        bytes.fillRange(0, bytes.length, 0);
      }
    } finally {
      master.dispose();
    }
  }

  static Future<StorageTopic?> _findTopic(
    StorageTransport storage,
    StorageScope scope,
  ) async {
    StorageTopic? match;
    StorageTopicCursor? cursor;
    final seen = <StorageTopicCursor>{};
    do {
      final page = await storage.listTopics(scope, cursor: cursor);
      for (final topic in page.items) {
        if (topic.ref.scope != scope) throw _unavailable;
        if (topic.name != metadataTopic) continue;
        if (match != null && match.ref != topic.ref) throw _unavailable;
        match = topic;
      }
      cursor = page.next;
      if (cursor != null && !seen.add(cursor)) throw _unavailable;
    } while (cursor != null);
    return match;
  }

  Future<void> _saveRecord(CloudVaultRecord record) async {
    final target = await _directory(record.topic.scope);
    final scratch = await target.createTemp('profile-');
    try {
      final file = await _writeRecord(scratch, record);
      await file.rename(File.fromUri(target.uri.resolve('vault.json')).path);
    } finally {
      await scratch.delete(recursive: true);
    }
  }

  static Future<File> _writeRecord(Directory parent, CloudVaultRecord record) =>
      File.fromUri(parent.uri.resolve('vault.json')).writeAsString(
        jsonEncode({
          'id': record.id,
          'account': record.topic.scope.accountId,
          'chat': record.topic.scope.chatId,
          'topic': record.topic.topicId,
          'name': record.name,
          'icon': record.icon,
          'color': record.color,
          'quickAccess': record.quickAccess,
        }),
        flush: true,
      );

  static Future<CloudVaultRecord?> _read(File file) async {
    if (await FileSystemEntity.type(file.path, followLinks: false) !=
        FileSystemEntityType.file) {
      return null;
    }
    final source = await file.open();
    try {
      final bytes = await source.read(8193);
      if (bytes.length > 8192) throw _unavailable;
      final value = jsonDecode(utf8.decode(bytes));
      if (value
          case {
            'id': String id,
            'account': int account,
            'chat': int chat,
            'topic': int topic,
            'name': String name,
            'icon': int icon,
            'color': int color,
            'quickAccess': bool quickAccess,
          }
          when CloudMetadataCodec.isId(id) &&
              account > 0 &&
              chat < 0 &&
              topic > 0 &&
              name.trim().isNotEmpty &&
              name.length <= 128 &&
              icon >= 0 &&
              icon < 256 &&
              color >= 0xff000000 &&
              color <= 0xffffffff) {
        return CloudVaultRecord(
          id: id,
          topic: (scope: (accountId: account, chatId: chat), topicId: topic),
          name: name,
          icon: icon,
          color: color,
          quickAccess: quickAccess,
        );
      }
      throw _unavailable;
    } on FormatException {
      throw _unavailable;
    } finally {
      await source.close();
    }
  }

  LocalVault _wrapper(StorageScope scope) =>
      LocalVault(directory: () => _directory(scope));
  LocalVault localTools(CloudVaultRecord record) =>
      _wrapper(record.topic.scope);

  Future<bool> usesLegacyWrapper(CloudVaultRecord record) async {
    if (!await _local.exists()) return false;
    final original = await _local.readWrapper();
    final registered = await _wrapper(record.topic.scope).readWrapper();
    return original.length == registered.length &&
        original.indexed.every((byte) => byte.$2 == registered[byte.$1]);
  }

  Future<Directory> _directory(StorageScope scope) async =>
      Directory.fromUri((await _root()).uri.resolve('${_folder(scope)}/'));

  Future<Directory> _root() async => Directory.fromUri(
    (await _local.directory()).uri.resolve('cloud-vaults/'),
  );

  static String _folder(StorageScope scope) =>
      'v-${scope.accountId}-${-scope.chatId}';
  static final _vaultFolder = RegExp(r'^v-[1-9]\d*-[1-9]\d*$');
  static const _unavailable = TvlException(
    TvlErrorCode.ioFailure,
    'Cloud vault unavailable',
  );
}
