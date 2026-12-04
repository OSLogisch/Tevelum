import 'dart:io';
import 'dart:typed_data';

import '../../services/remote_transfer_journal.dart';
import '../../services/storage_transport.dart';
import 'tdlib_backup_transport.dart';

final class TdlibTransferJournalStore implements TransferJournalStore {
  const TdlibTransferJournalStore(this._storage, this._scratch);

  final StorageTransport _storage;
  final Directory _scratch;
  static const _incomplete = StorageTransportException(
    StorageTransportProblem.outcomeUnknown,
  );

  @override
  Future<List<TransferJournalEntry>> read(
    StorageTopicRef topic, {
    required int after,
    required String namePrefix,
  }) async {
    final history = _storage as StorageTopicHistory;
    final docs = <int, StorageDocument>{};
    int? cursor;
    for (var pages = 0; ; pages++) {
      if (pages == 200) throw _incomplete;
      final page = await history.listTopicHistory(topic, cursor: cursor);
      for (final doc in page.items) {
        final id = doc.ref.messageId;
        if (doc.ref.topic != topic ||
            id <= 0 ||
            (cursor != null && id >= cursor))
          throw _incomplete;
        if (id <= after ||
            !doc.name.startsWith(namePrefix) ||
            RemoteTransferJournal.namePattern.stringMatch(doc.name) != doc.name)
          continue;
        if (doc.size case final size?
            when size > RemoteTransferJournal.maxBytes || size < 82)
          throw _incomplete;
        docs[id] = doc;
      }
      final next = page.next;
      if (next == null || next <= after) break;
      if (cursor != null && next >= cursor) throw _incomplete;
      cursor = next;
    }
    final ordered = docs.keys.toList()..sort();
    final result = <TransferJournalEntry>[];
    for (final id in ordered) {
      final doc = docs[id]!;
      final file = await downloadStorageDocument(
        _storage,
        doc.ref,
        maxBytes: RemoteTransferJournal.maxBytes,
      );
      try {
        final input = await file.open();
        try {
          final bytes = await input.read(RemoteTransferJournal.maxBytes + 1);
          if (bytes.length > RemoteTransferJournal.maxBytes) throw _incomplete;
          result.add((document: doc, bytes: bytes));
        } finally {
          await input.close();
        }
      } finally {
        await _storage.releaseDownloadedDocument(doc.ref);
      }
    }
    return result;
  }

  @override
  Future<int> write(
    StorageTopicRef topic,
    String name,
    Uint8List ciphertext,
  ) async {
    final document = await TdlibBackupTransport.folderRecords(
      _storage,
      topic,
      _scratch,
    ).sendConfirmed(name, Stream.value(ciphertext));
    return int.parse(document.id);
  }
}
