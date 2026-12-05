import 'dart:io';
import 'dart:typed_data';

import 'package:tvl_core/tvl_core.dart';

import '../adapters/telegram/tdlib_backup_transport.dart';
import 'backup_service.dart';
import 'forum_folders.dart';
import 'local_catalog.dart';
import 'local_vault.dart';
import 'storage_transport.dart';

/// Folder metadata lives in General, the built-in root of an existing forum.
final class ForumFolderSession {
  ForumFolderSession(
    StorageTransport? storage,
    StorageScope scope,
    this.catalog,
    this.vault,
  ) : folders = ForumFolders(storage, scope);

  final ForumFolders folders;
  final LocalCatalog catalog;
  final LocalVault vault;
  StorageGroup? group;
  bool metadataReady = false;

  Future<void> loadLocal() async {
    final state = await catalog.readForumState(folders.scope);
    if (state != null) folders.loadState(state);
  }

  Future<void> saveLocal() =>
      catalog.writeForumState(folders.scope, folders.encodeState());

  Future<TdlibBackupTransport> _transport() async {
    final root = await vault.directory();
    final scratch = Directory(
      '${root.path}${Platform.pathSeparator}folder-staging',
    );
    return TdlibBackupTransport.folderRecords(folders.storage, (
      scope: folders.scope,
      topicId: forumRootTopicId,
    ), scratch);
  }

  Future<TdlibBackupTransport> _snapshotTransport(StorageTopicRef topic) async {
    final root = await vault.directory();
    return TdlibBackupTransport(
      folders.storage,
      topic,
      Directory('${root.path}${Platform.pathSeparator}folder-staging'),
    );
  }

  Future<({String state, int version})> _readSnapshot(
    TdlibBackupTransport transport,
    BackupDocument document, {
    bool restore = false,
    Uint8List? expected,
  }) async {
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in transport.open(document)) {
      bytes.add(chunk);
    }
    final encrypted = bytes.takeBytes();
    if (expected != null &&
        (expected.length != encrypted.length ||
            Iterable<int>.generate(
              expected.length,
            ).any((i) => expected[i] != encrypted[i]))) {
      throw const FormatException('Snapshot did not verify after upload');
    }
    return catalog.readForumSnapshot(
      folders.scope,
      document.name,
      encrypted,
      restore: restore,
    );
  }

  Future<
    List<
      ({
        StorageTopicRef topic,
        int message,
        String name,
        int version,
        int cursor,
      })
    >
  >
  _verifiedSnapshots() async {
    final copies =
        <
          ({
            StorageTopicRef topic,
            int message,
            String name,
            int version,
            int cursor,
          })
        >[];
    final names = <String>{};
    for (final topic in folders.snapshotTopics) {
      final transport = await _snapshotTransport(topic.ref);
      var found = 0;
      var old = 0;
      await for (final doc in transport.listNewestFirst()) {
        if (names.contains(doc.name)) continue;
        try {
          final (:state, :version) = await _readSnapshot(transport, doc);
          final validated = ForumFolders(null, folders.scope)..loadState(state);
          copies.add((
            topic: topic.ref,
            message: int.parse(doc.id),
            name: doc.name,
            version: version,
            cursor: validated.lastScanned,
          ));
          names.add(doc.name);
          if (version == 2 && ++found == 2 || version == 1 && ++old == 2) break;
        } on FormatException {
          continue;
        } on TvlException catch (error) {
          if (error.code == TvlErrorCode.ioFailure) rethrow;
        } on StorageTransportException catch (error) {
          if (error.problem != StorageTransportProblem.notFound &&
              error.problem != StorageTransportProblem.invalidDocument)
            rethrow;
        }
      }
    }
    copies.sort((a, b) {
      final version = b.version.compareTo(a.version);
      if (version != 0) return version;
      final coverage = b.cursor.compareTo(a.cursor);
      return coverage == 0 ? b.message.compareTo(a.message) : coverage;
    });
    return copies;
  }

  Future<bool> bootstrapSnapshot() async {
    if (folders.lastScanned != 0) return false;
    final verified = await _verifiedSnapshots();
    if (verified.isNotEmpty) {
      final selected = verified.first;
      final transport = await _snapshotTransport(selected.topic);
      final (:state, :version) = await _readSnapshot(
        transport,
        BackupDocument(id: '${selected.message}', name: selected.name),
        restore: true,
      );
      folders.loadState(state, preserveTopics: true);
      await saveLocal();
      return version == 2;
    }
    return false;
  }

  Future<void> maintainSnapshots() async {
    if (!canWrite) return;
    final verified = await _verifiedSnapshots();
    final currentCount = verified.where((copy) => copy.version == 2).length;
    final fresh =
        currentCount >= 2 &&
        verified.first.cursor >= folders.lastScanned &&
        DateTime.now().difference(
              (await folders.storage.inspectDocument((
                topic: verified.first.topic,
                messageId: verified.first.message,
              ))).sentAt,
            ) <
            const Duration(days: 1);
    if (fresh) {
      return;
    }
    final registered =
        folders.snapshotTopics
            .where(
              (topic) =>
                  !topic.isClosed &&
                  !topic.isHidden &&
                  (folders.isRegisteredSystemTopic(topic.ref.topicId) ||
                      verified.any((copy) => copy.topic == topic.ref)),
            )
            .toList()
          ..sort((a, b) => a.ref.topicId.compareTo(b.ref.topicId));
    final StorageTopic topic;
    if (registered.isNotEmpty) {
      topic = registered.first;
    } else {
      if (group?.canCreateTopics != true) return;
      topic = await folders.create(forumSnapshotTopicName);
      await publish(ForumFolderRecord.system(topic.ref.topicId));
    }
    final transport = await _snapshotTransport(topic.ref);
    final state = folders.encodeState();
    final copies = currentCount == 0 ? 2 : 1;
    for (var i = 0; i < copies; i++) {
      final sealed = await catalog.sealForumSnapshot(folders.scope, state);
      final sent = await transport.sendConfirmed(
        sealed.name,
        Stream.value(sealed.bytes),
      );
      await _readSnapshot(transport, sent, expected: sealed.bytes);
    }
    // Preserve all verified recovery points and the journals needed to replay
    // them until retention can prove coverage of the entire file catalog.
  }

  Future<void> refreshTopics(StorageTopicRef? backup) async {
    group = await folders.storage.inspectGroup(folders.scope);
    if (backup?.scope == folders.scope)
      folders.hideSystemTopic(backup!.topicId);
    final scope = folders.scope;
    final known = await catalog.topicIds(scope.accountId, '${scope.chatId}');
    await folders.refresh(known: known.map(int.parse));
    await catalog.removeMissingTopics(
      accountId: folders.scope.accountId,
      chat: '${folders.scope.chatId}',
      present: folders.topicIds.map((id) => '$id').toSet(),
    );
  }

  Future<void> refreshMetadata(StorageTopicRef? backup) async {
    metadataReady = false;
    final transport = await _transport();
    await folders.readMetadata(
      transport,
      (name, bytes) =>
          catalog.openForumFolder(folders.scope.chatId, name, bytes),
    );
    await saveLocal();
    metadataReady = true;
    if (backup?.scope == folders.scope &&
        backup!.topicId != forumRootTopicId &&
        !folders.isRegisteredSystemTopic(backup.topicId) &&
        canWrite) {
      await publish(ForumFolderRecord.system(backup.topicId));
    }
  }

  bool get canWrite =>
      metadataReady &&
      group?.canSendDocuments == true &&
      group?.autoDelete == Duration.zero &&
      folders.root?.isClosed == false &&
      folders.root?.isHidden == false;

  Future<void> recheckWritable() async {
    group = await folders.storage.inspectGroup(folders.scope);
    await refreshMetadata(null);
    if (!canWrite) {
      throw const StorageTransportException(StorageTransportProblem.forbidden);
    }
  }

  Future<void> trashItems(Iterable<ForumFolderRecord> items) async {
    final deletedAt = DateTime.now().toUtc();
    for (final item in items) {
      if (folders.topic(item.topic) == null ||
          folders.isSystemTopic(item.topic)) {
        throw const StorageTransportException(
          StorageTransportProblem.outOfScope,
        );
      }
      if (folders.currentTrash(item)?.name != null) continue;
      await publish(
        ForumFolderRecord.trash(
          item.action,
          item.topic,
          item.id,
          item.parent,
          deletedAt,
        ),
      );
    }
  }

  Future<void> restoreTrash(ForumFolderRecord item) async {
    await recheckWritable();
    final current = folders.currentTrash(item);
    if (current != item || current?.name == null || item.purgePhase != 0)
      return;
    if (item.action != ForumFolderAction.trashTopic &&
        folders.isFolderHidden(item.topic, item.parent)) {
      throw const StorageTransportException(StorageTransportProblem.outOfScope);
    }
    await publish(
      ForumFolderRecord.trash(
        item.action,
        item.topic,
        item.id,
        item.parent,
        null,
      ),
    );
  }

  Future<void> publish(ForumFolderRecord record) async {
    if (!canWrite) {
      throw const StorageTransportException(StorageTransportProblem.forbidden);
    }
    final transport = await _transport();
    await folders.publish(
      transport,
      record,
      (record) => catalog.sealForumFolder(folders.scope.chatId, record),
    );
    await saveLocal();
  }
}
