import '../../services/backup_service.dart';
import '../../services/backup_snapshot.dart';
import 'catalog_repository.dart';

/// Backup access to the worker-owned workspace catalog for one Telegram
/// account and its explicitly selected chat.
final class SqliteBackupCatalog implements BackupCatalog {
  const SqliteBackupCatalog(
    this.repository, {
    required this.accountId,
    required this.chat,
  });

  final CatalogRepository repository;
  final int accountId;
  final String chat;

  @override
  Future<BackupTreeRevision> readTree() async =>
      repository.readBackupTree(accountId: accountId, chat: chat);

  @override
  Future<bool> markSavedIfCurrent(int revision, String snapshotId) async =>
      repository.markBackupSavedIfCurrent(
        revision,
        snapshotId,
        accountId: accountId,
        chat: chat,
      );

  @override
  Future<bool> restoreIfCurrent(int revision, BackupSnapshot snapshot) async =>
      repository.restoreBackupIfCurrent(
        revision,
        snapshot,
        accountId: accountId,
        chat: chat,
      );
}
