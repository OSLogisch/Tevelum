import 'dart:io';

import '../adapters/telegram/tdlib_backup_transport.dart';
import 'forum_folders.dart';
import 'local_catalog.dart';
import 'local_vault.dart';
import 'storage_transport.dart';

/// Folder metadata lives in General, the built-in root of an existing forum.
final class ForumFolderSession {
  ForumFolderSession(
    StorageTransport storage,
    StorageScope scope,
    this.catalog,
    this.vault,
  ) : folders = ForumFolders(storage, scope);

  final ForumFolders folders;
  final LocalCatalog catalog;
  final LocalVault vault;
  StorageGroup? group;
  bool metadataReady = false;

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
  }
}
