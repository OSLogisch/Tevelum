import 'dart:io';

/// Stable identifiers for one authenticated account and its selected forum.
typedef StorageScope = ({int accountId, int chatId});
typedef StorageTopicRef = ({StorageScope scope, int topicId});
typedef StorageDocumentRef = ({StorageTopicRef topic, int messageId});
typedef StorageGroupCursor = ({bool archived, int scanned});
typedef StorageTopicCursor = ({int date, int messageId, int topicId});

final class StoragePage<T, C> {
  const StoragePage(this.items, this.next);

  final List<T> items;
  final C? next;
}

final class StorageGroup {
  const StorageGroup({
    required this.scope,
    required this.title,
    required this.memberCount,
    required this.autoDelete,
    required this.canSendDocuments,
    required this.canCreateTopics,
    required this.canManageTopics,
    required this.canDeleteMessages,
  });

  final StorageScope scope;
  final String title;
  final int? memberCount;
  final Duration autoDelete;
  final bool canSendDocuments;
  final bool canCreateTopics;
  final bool canManageTopics;
  final bool canDeleteMessages;
}

enum StorageMemberRole { owner, administrator, member, restricted, unknown }

typedef StorageGroupMember = ({
  int userId,
  String displayName,
  StorageMemberRole role,
});

final class StorageTopic {
  const StorageTopic({
    required this.ref,
    required this.name,
    required this.isGeneral,
    required this.isClosed,
    required this.isHidden,
    required this.isOwned,
  });

  final StorageTopicRef ref;
  final String name;
  final bool isGeneral;
  final bool isClosed;
  final bool isHidden;
  final bool isOwned;
}

final class StorageDocument {
  const StorageDocument({
    required this.ref,
    required this.name,
    required this.size,
    required this.sentAt,
    this.remoteIdentity,
  });

  final StorageDocumentRef ref;

  /// A remote filename is only a candidate hint. It may be untrusted text.
  final String name;
  final int? size;
  final DateTime sentAt;
  final String? remoteIdentity;
}

/// Store this in the transfer journal as soon as TDLib accepts the send.
typedef StoragePendingSend = ({
  StorageTopicRef topic,
  int temporaryMessageId,
  String fileName,
  int size,
});

final class StorageSendReceipt {
  const StorageSendReceipt(
    this.pending,
    this.confirmed, {
    this.alreadyConfirmed,
  });

  // Some implementations return the verified final message directly.
  final StoragePendingSend? pending;
  final Future<StorageDocument> confirmed;
  final StorageDocument? alreadyConfirmed;
}

enum StorageChangeKind { group, topic, document, removed }

typedef StorageChange = ({
  StorageChangeKind kind,
  StorageScope scope,
  int? topicId,
  int? messageId,
});

enum StorageTransportProblem {
  unavailable,
  outOfScope,
  forbidden,
  notFound,
  invalidDocument,
  malformedResponse,
  rateLimited,
  premiumRequired,
  outcomeUnknown,
  failed,
}

final class StorageTransportException implements Exception {
  const StorageTransportException(this.problem, {this.retryAfter})
    : rejectedBeforeAcceptance = false;

  /// A correlated response rejected the dispatch before accepting a message.
  const StorageTransportException.sendRateLimited({this.retryAfter})
    : problem = StorageTransportProblem.rateLimited,
      rejectedBeforeAcceptance = true;

  final StorageTransportProblem problem;
  final Duration? retryAfter;
  final bool rejectedBeforeAcceptance;

  @override
  String toString() => 'Storage transport: ${problem.name}';
}

abstract interface class StorageTransport {
  Future<StoragePage<StorageGroup, StorageGroupCursor>> listGroups({
    StorageGroupCursor? cursor,
  });

  /// Refresh the members, permissions and retention summary before binding.
  Future<StorageGroup> inspectGroup(StorageScope scope);

  Future<StoragePage<StorageGroupMember, int>> listGroupMembers(
    StorageScope scope, {
    int? cursor,
  });

  Stream<StorageChange> changes(StorageScope scope);

  Future<StoragePage<StorageTopic, StorageTopicCursor>> listTopics(
    StorageScope scope, {
    StorageTopicCursor? cursor,
  });

  Future<StorageTopic> createTopic(StorageScope scope, String name);
  Future<void> renameTopic(StorageTopicRef ref, String name);
  Future<void> setTopicClosed(StorageTopicRef ref, bool closed);
  Future<void> deleteTopic(StorageTopicRef ref, {required bool confirmed});

  /// Server filename search finds candidates. A no-match result is not proof
  /// of absence. Reconciliation may need to scan unfiltered pages.
  Future<StoragePage<StorageDocument, int>> listDocuments(
    StorageTopicRef topic, {
    int? cursor,
    String? fileName,
    bool includeNonstandardNames = false,
  });

  Future<StorageDocument> inspectDocument(
    StorageDocumentRef ref, {
    bool includeNonstandardName = false,
  });

  Future<StorageSendReceipt> sendDocument(StorageTopicRef topic, File staged);

  /// Replace a manifest in the same message after the caller checks versions.
  Future<StorageDocument> replaceManifest(StorageDocumentRef ref, File staged);

  /// Wait for an already accepted send. This method never sends again.
  /// A notFound result refers to the old temporary ID. TDLib may have replaced
  /// it with a permanent ID, so the caller must reconcile remote history.
  Future<StorageDocument> confirmSend(StoragePendingSend pending);

  /// Returns a TDLib-owned cached file. The caller verifies TVL before use.
  Future<File> downloadDocument(
    StorageDocumentRef ref, {
    bool includeNonstandardName = false,
  });

  /// Delete only copies within the configured private TDLib files directory.
  Future<void> releaseDownloadedDocument(StorageDocumentRef ref);

  Future<void> deleteDocument(
    StorageDocumentRef ref, {
    required bool confirmed,
  });
}

/// Explicit removal of a single adopted Telegram document after verification.
abstract interface class ExternalStorageDocuments {
  Future<void> deleteExternalDocument(
    StorageDocumentRef ref, {
    required bool confirmed,
    required String expectedName,
    required int expectedSize,
    required String expectedRemoteIdentity,
  });
}

/// Resolves an already selected forum topic by its stable identifier.
abstract interface class StorageTopicLookup {
  Future<StorageTopic> inspectTopic(StorageTopicRef ref);
}

/// Ordered history for a vault's append-only metadata topic.
abstract interface class CloudMetadataHistory {
  Future<StoragePage<StorageDocument, int>> listMetadata(
    StorageTopicRef topic, {
    int? before,
  });
}

/// Ordered journal documents in a vault's metadata topic.
abstract interface class TransferJournalHistory {
  Future<StoragePage<StorageDocument, int>> listTransferJournal(
    StorageTopicRef topic, {
    int? before,
  });
}

/// Ordered server history to check for sibling manifests before collection.
abstract interface class ManagedPayloadHistory {
  Future<StoragePage<StorageDocument, int>> listManagedManifests(
    StorageTopicRef topic, {
    int? before,
  });
}

/// Ordered server history for complete snapshot descriptors in a vault.
abstract interface class CloudSnapshotHistory {
  Future<StoragePage<StorageDocument, int>> listCloudSnapshots(
    StorageTopicRef topic, {
    int? before,
  });
}

abstract interface class CloudGroupProvisioning {
  Future<StorageGroup> createStorageGroup(String title);
}

/// Transport capability for bounding a download before requesting remote bytes.
abstract interface class BoundedStorageDownloads {
  Future<File> downloadDocumentBounded(
    StorageDocumentRef ref, {
    required int maxBytes,
    bool includeNonstandardName = false,
  });
}

/// Prefer a transport-side bound. Legacy adapters can only check the local
/// file after download. As with [StorageTransport.downloadDocument], the
/// caller releases any successfully returned file.
Future<File> downloadStorageDocument(
  StorageTransport storage,
  StorageDocumentRef ref, {
  required int maxBytes,
  bool includeNonstandardName = false,
}) async {
  if (maxBytes < 1) throw ArgumentError.value(maxBytes, 'maxBytes');
  if (storage is BoundedStorageDownloads) {
    return (storage as BoundedStorageDownloads).downloadDocumentBounded(
      ref,
      maxBytes: maxBytes,
      includeNonstandardName: includeNonstandardName,
    );
  }
  final file = await storage.downloadDocument(
    ref,
    includeNonstandardName: includeNonstandardName,
  );
  try {
    final size = await file.length();
    if (size > 0 && size <= maxBytes) return file;
  } on FileSystemException {
    // An unreadable result has the same status as an invalid length.
  }
  await storage.releaseDownloadedDocument(ref);
  throw const StorageTransportException(
    StorageTransportProblem.invalidDocument,
  );
}
