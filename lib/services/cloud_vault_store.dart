import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:sodium/sodium_sumo.dart';
import 'package:tvl_core/tvl_core.dart';

import '../adapters/platform/device_secret_store.dart';
import '../adapters/platform/native_telegram_storage.dart';
import 'cloud_metadata.dart';
import 'cloud_offline_queue.dart';
import 'cloud_sync.dart';
import 'cloud_snapshots.dart';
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

  CloudVaultRecord withTopic(StorageTopicRef updated) => CloudVaultRecord(
    id: id,
    topic: updated,
    name: name,
    icon: icon,
    color: color,
    quickAccess: quickAccess,
  );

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
    Directory? staging;
    CloudCatalog? catalog;
    CloudVaultSession? session;
    try {
      final root = await _root();
      await root.create(recursive: true);
      staging = await root.createTemp('vault-');
      await LocalVault(directory: () async => staging!).create(setup.wrapper);
      catalog = _openCatalog(staging, topic.ref, sodium, master);
      await CloudSnapshots(
        storage,
        scope,
        sodium,
        directory: _local.directory,
      ).restoreLatest(catalog, master, metadataTopicId: topic.ref.topicId);
      final sync = CloudSync(
        storage,
        topic.ref,
        codec,
        directory: _local.directory,
        catalog: catalog,
      );
      session = CloudVaultSession(
        storage,
        sync,
        codec,
        master,
        ownsCatalog: false,
      );
      _guardArchive(sync, catalog, sodium);
      await sync.refresh(master);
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
      await session.close();
      session = null;
      catalog.close();
      catalog = null;
      await _writeRecord(staging, record);
      await staging.rename(target.path);
      return record;
    } finally {
      await session?.close();
      catalog?.close();
      master.dispose();
      if (staging != null && await staging.exists()) {
        await staging.delete(recursive: true);
      }
    }
  }

  void _guardArchive(CloudSync sync, CloudCatalog catalog, SodiumSumo sodium) {
    final id = sync.topic.topicId;
    sync.isArchived = (message) => CloudSnapshots.isConfirmedRetired(
      catalog,
      message,
      metadataTopicId: id,
    );
    sync.archiveCoverage = (key, ids) async {
      final covered =
          await CloudSnapshots(
            sync.storage,
            sync.topic.scope,
            sodium,
            directory: _local.directory,
          ).verifiedCoverage(
            key,
            metadataTopicId: id,
            messageIds: ids,
            catalog: catalog,
          );
      CloudSnapshots.rememberVerifiedRetirements(
        catalog,
        covered,
        metadataTopicId: id,
      );
      return covered;
    };
  }

  static CloudCatalog _openCatalog(
    Directory directory,
    StorageTopicRef ref,
    SodiumSumo sodium,
    SecureKey master,
  ) {
    final identity = ByteData(16)
      ..setInt64(0, ref.scope.accountId)
      ..setInt64(8, ref.scope.chatId);
    return CloudCatalog.open(
      File.fromUri(directory.uri.resolve('index-${ref.topicId}.db')).path,
      sodium: sodium,
      masterKey: master,
      installationId: identity.buffer.asUint8List(),
    );
  }

  Future<CloudVaultSession> unlock(
    StorageTransport? storage,
    CloudVaultRecord record, {
    String? password,
    StorageTopicRef? backupTopic,
    bool discoverTopics = true,
    bool preferCached = false,
    bool discoverDirectFiles = false,
    SecureKey? unlockedKey,
    Future<bool> Function(bool empty)? confirmRecovery,
    void Function(CloudVaultRecord)? onRecovered,
    void Function()? onRecoveryDeferred,
  }) async {
    final sodium = await LocalVault.openSodium();
    final master =
        unlockedKey?.copy() ??
        (password == null
            ? await _quickKey(sodium, record)
            : await _unwrap(
                sodium,
                await _wrapper(record.topic.scope).readWrapper(),
                password,
              ));
    CloudVaultSession? session;
    final scope = record.topic.scope;
    final journal = _wrapper(scope);
    var current = record;
    final vaultDirectory = await _directory(scope);

    CloudCatalog? catalog;
    CloudCatalog openCatalog(StorageTopicRef ref) =>
        _openCatalog(vaultDirectory, ref, sodium, master);

    (CloudSync, CloudMetadataCodec) openIndex(
      StorageTopicRef ref, {
      CloudCatalog? persistent,
    }) {
      final codec = CloudMetadataCodec(
        sodium,
        chatId: scope.chatId,
        topicId: ref.topicId,
      );
      final sync = CloudSync(
        storage,
        ref,
        codec,
        directory: _local.directory,
        catalog: persistent,
      );
      if (persistent != null) _guardArchive(sync, persistent, sodium);
      return (sync, codec);
    }

    try {
      catalog = openCatalog(record.topic);
      var (sync, codec) = openIndex(record.topic, persistent: catalog);
      final cached = sync.tree.profile != null;
      if (storage == null || preferCached && cached) {
        if (!cached) {
          throw const StorageTransportException(
            StorageTransportProblem.unavailable,
          );
        }
        session = CloudVaultSession(
          storage,
          sync,
          codec,
          master,
          journal: journal,
          watch: true,
          discoverDirectFiles: discoverDirectFiles,
          backupTopic: backupTopic,
        );
        catalog = null;
        return session;
      }

      var topicMissing = false;
      final knownMissing = <int>{};
      try {
        if (cached) {
          await sync.verifyHistory(master);
        } else {
          await CloudSnapshots(
            storage,
            scope,
            sodium,
            directory: _local.directory,
          ).restoreLatest(
            catalog,
            master,
            metadataTopicId: record.topic.topicId,
          );
        }
        await sync.refresh(master);
      } on CloudMetadataMissing catch (error) {
        topicMissing = await _confirmedMissingTopic(storage, record.topic);
        knownMissing.add(error.messageId);
        (sync, codec) = openIndex(record.topic);
        if (!topicMissing) await sync.refresh(master);
      } on StorageTransportException catch (error) {
        if (error.problem != StorageTransportProblem.notFound &&
            error.problem != StorageTransportProblem.failed) {
          rethrow;
        }
        // A history request can fail when the thread has been deleted.
        // Require independent forum and topic evidence before recovery.
        topicMissing = await _confirmedMissingTopic(storage, record.topic);
        if (!topicMissing) rethrow;
        (sync, codec) = openIndex(record.topic);
      }

      final checkpoint = cached
          ? (ids: <int>{}, profile: catalog.tree.profile)
          : await _readCheckpoint(record.topic, codec, master);
      final missing = {
        ...checkpoint.ids.where((id) => !sync.containsMessage(id)),
        ...knownMissing,
        ...sync.missingDependencies,
      };
      if (sync.tree.profile == null && !topicMissing) {
        topicMissing = await _confirmedMissingTopic(storage, record.topic);
      }
      if (!topicMissing) {
        for (final id in missing) {
          try {
            await storage.inspectDocument((topic: record.topic, messageId: id));
          } on StorageTransportException catch (error) {
            if (error.problem == StorageTransportProblem.notFound) continue;
            rethrow;
          }
          // The document still exists. History is incomplete.
          throw _unavailable;
        }
      }

      if (topicMissing || missing.isNotEmpty || sync.tree.profile == null) {
        if (sync.catalog != null) {
          (sync, codec) = openIndex(record.topic);
          if (!topicMissing) await sync.refresh(master);
        }
        final cachedProfile = missing.any((id) => id > sync.tree.lastMessageId)
            ? checkpoint.profile
            : null;
        final fallback =
            cachedProfile ??
            sync.lastAuthenticatedProfile ??
            checkpoint.profile ??
            CloudVaultProfile(
              name: record.name,
              icon: record.icon,
              color: record.color,
            );
        session = CloudVaultSession(
          storage,
          sync,
          codec,
          master,
          journal: journal,
          backupTopic: backupTopic,
          fallbackProfile: fallback,
        );

        if (confirmRecovery == null) return session;
        final List<CloudEdit> edits;
        try {
          edits = await session.scanRecovery();
        } on StorageTransportException {
          onRecoveryDeferred?.call();
          return session;
        }
        if (topicMissing && catalog.tree.profile == null) {
          try {
            await CloudSnapshots(
              storage,
              scope,
              sodium,
              directory: _local.directory,
            ).restoreLatest(
              catalog,
              master,
              metadataTopicId: record.topic.topicId,
            );
          } on StorageTransportException {
            onRecoveryDeferred?.call();
            return session;
          }
        }
        final empty =
            edits.isEmpty &&
            sync.tree.entries.isEmpty &&
            (!topicMissing || catalog.tree.entries.isEmpty);
        if (!await confirmRecovery(empty)) return session;
        CloudVaultSession? writer;
        CloudCatalog? replacementCatalog;
        try {
          if (topicMissing) {
            if (!await _confirmedMissingTopic(storage, record.topic)) {
              throw _unavailable;
            }
            final group = await storage.inspectGroup(scope);
            if (group.scope != scope ||
                group.autoDelete != Duration.zero ||
                !group.canSendDocuments) {
              throw _unavailable;
            }
            var replacement = await _findTopic(storage, scope);
            if (replacement == null) {
              if (!group.canCreateTopics) throw _unavailable;
              replacement = await storage.createTopic(scope, metadataTopic);
            }
            if (replacement.ref.scope != scope ||
                replacement.ref == record.topic ||
                replacement.isGeneral ||
                replacement.isClosed ||
                replacement.isHidden) {
              throw _unavailable;
            }
            replacementCatalog = openCatalog(replacement.ref);
            final snapshots = CloudSnapshots(
              storage,
              scope,
              sodium,
              directory: _local.directory,
            );
            if (replacementCatalog.tree.profile == null) {
              final installed = await snapshots.restoreLatest(
                replacementCatalog,
                master,
                metadataTopicId: replacement.ref.topicId,
              );
              if (installed == null) {
                await snapshots.restoreLatest(
                  replacementCatalog,
                  master,
                  metadataTopicId: record.topic.topicId,
                );
              }
            }
            (sync, codec) = openIndex(
              replacement.ref,
              persistent: replacementCatalog,
            );
            await sync.refresh(master);
            current = record.withTopic(replacement.ref);
          }
          writer = CloudVaultSession(
            storage,
            sync,
            codec,
            master,
            journal: journal,
            backupTopic: backupTopic,
            ownsCatalog: false,
          );
          // Rescan if a retry found an existing replacement index. Preserve its
          // authenticated structure and use IDs derived for its new topic only.
          final recovered = topicMissing ? await writer.scanRecovery() : edits;
          if (empty && (recovered.isNotEmpty || sync.tree.entries.isNotEmpty)) {
            throw _unavailable;
          }
          await writer.restoreMetadata(
            recovered,
            topicMissing ? sync.tree.profile ?? fallback : fallback,
          );
          if (replacementCatalog != null) {
            CloudOfflineQueue(
              catalog,
            ).copyTo(CloudOfflineQueue(replacementCatalog));
            if (replacementCatalog.database.select(
              'SELECT 1 FROM cloud_messages WHERE topic_id NOT IN (0, ?) LIMIT 1',
              [current.topic.topicId],
            ).isNotEmpty) {
              // The replacement topic needs two independent recovery roots
              // before any device can rely on its inherited revisions.
              final snapshots = CloudSnapshots(
                storage,
                scope,
                sodium,
                directory: _local.directory,
              );
              final watermark = replacementCatalog.tree.lastMessageId;
              var chains = await snapshots.verifiedRecoveryChains(
                master,
                metadataTopicId: current.topic.topicId,
                minimumMessageId: watermark,
              );
              for (var i = chains.length; i < 2; i++) {
                await snapshots.publish(
                  replacementCatalog,
                  master,
                  metadataTopicId: current.topic.topicId,
                );
              }
              chains = await snapshots.verifiedRecoveryChains(
                master,
                metadataTopicId: current.topic.topicId,
                minimumMessageId: watermark,
              );
              if (chains.length < 2) throw _unavailable;
            }
            await _saveRecord(current);
            catalog.close();
            catalog = replacementCatalog;
            replacementCatalog = null;
          }
          onRecovered?.call(current);
        } on StorageTransportException {
          onRecoveryDeferred?.call();
          return session;
        } on TvlException {
          onRecoveryDeferred?.call();
          return session;
        } finally {
          await writer?.close();
          replacementCatalog?.close();
        }
        await session.close();
        session = null;
      }

      if (sync.catalog == null) {
        (sync, codec) = openIndex(current.topic, persistent: catalog);
        await sync.refresh(master, rebuild: true);
      }
      session = CloudVaultSession(
        storage,
        sync,
        codec,
        master,
        journal: journal,
        watch: true,
        discoverDirectFiles: discoverDirectFiles,
        backupTopic: backupTopic,
      );
      catalog = null;
      if (discoverTopics) {
        try {
          await session.refresh(verifyHistory: false);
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
      catalog?.close();
      master.dispose();
    }
  }

  static Future<bool> _confirmedMissingTopic(
    StorageTransport storage,
    StorageTopicRef ref,
  ) async {
    StorageTopicCursor? cursor;
    final seen = <StorageTopicCursor>{};
    do {
      final page = await storage.listTopics(ref.scope, cursor: cursor);
      for (final topic in page.items) {
        if (topic.ref.scope != ref.scope) throw _unavailable;
        if (topic.ref == ref) return false;
      }
      cursor = page.next;
      if (cursor != null && !seen.add(cursor)) throw _unavailable;
    } while (cursor != null);
    if (storage is! StorageTopicLookup) throw _unavailable;
    try {
      final current = await (storage as StorageTopicLookup).inspectTopic(ref);
      if (current.ref != ref) throw _unavailable;
      return false;
    } on StorageTransportException catch (error) {
      if (error.problem != StorageTransportProblem.notFound) rethrow;
      return true;
    }
  }

  Future<File> _checkpoint(StorageTopicRef ref) async => File.fromUri(
    (await _directory(ref.scope)).uri.resolve('index-${ref.topicId}.json'),
  );

  Future<({Set<int> ids, CloudVaultProfile? profile})> _readCheckpoint(
    StorageTopicRef ref,
    CloudMetadataCodec codec,
    SecureKey key,
  ) async {
    final file = await _checkpoint(ref);
    if (!await file.exists()) return (ids: <int>{}, profile: null);
    final value = jsonDecode(await file.readAsString());
    if (value case {
      'ids': List ids,
      'operation': String operation,
      'envelope': String envelope,
    } when ids.every((id) => id is int && id > 0)) {
      return (
        ids: ids.cast<int>().toSet(),
        profile: codec
            .decode(key, operation, 1, base64Decode(envelope))
            .profile
            ?.value,
      );
    }
    throw _unavailable;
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
