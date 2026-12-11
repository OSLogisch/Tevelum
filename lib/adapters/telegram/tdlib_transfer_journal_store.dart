import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import '../../services/remote_transfer_journal.dart';
import '../../services/storage_transport.dart';

final class TdlibTransferJournalStore
    implements TransferJournalStore, TransferJournalCheckpointSink {
  const TdlibTransferJournalStore(
    this._storage,
    this._scratch, {
    this.readCache,
    this.onAuthenticated,
  });

  /// Retain old message IDs because confirmation records refer to claim IDs.
  final Iterable<TransferJournalEntry> Function(int after, String prefix)?
  readCache;
  final FutureOr<void> Function(TransferJournalEntry)? onAuthenticated;

  @override
  Future<void> record(TransferJournalEntry entry) async =>
      await onAuthenticated?.call(entry);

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
    final storage = _storage;
    if (storage is! TransferJournalHistory || after < 0) throw _incomplete;
    final history = storage as TransferJournalHistory;
    final cached = <int, TransferJournalEntry>{
      for (final entry
          in readCache?.call(after, namePrefix) ??
              const <TransferJournalEntry>[])
        entry.document.ref.messageId: entry,
    };
    final latest = namePrefix.isEmpty
        ? after
        : cached.keys.fold(after, (value, id) => id > value ? id : value);
    final docs = <int, StorageDocument>{};
    int? cursor;
    for (var pages = 0; ; pages++) {
      if (pages == 200) throw _incomplete;
      final page = await history.listTransferJournal(topic, before: cursor);
      for (final doc in page.items) {
        final id = doc.ref.messageId;
        if (doc.ref.topic != topic ||
            id <= 0 ||
            (cursor != null && id >= cursor))
          throw _incomplete;
        if (id <= latest ||
            !doc.name.startsWith(namePrefix) ||
            RemoteTransferJournal.namePattern.stringMatch(doc.name) != doc.name)
          continue;
        if (doc.size case final size?
            when size > RemoteTransferJournal.maxBytes || size < 82)
          throw _incomplete;
        if (docs.containsKey(id)) throw _incomplete;
        if (cached.containsKey(id)) {
          if (cached[id]!.document.name != doc.name) throw _incomplete;
          continue;
        }
        docs[id] = doc;
      }
      final next = page.next;
      if (next != null && (next <= 0 || cursor != null && next >= cursor)) {
        throw _incomplete;
      }
      if (next == null || next <= latest) break;
      cursor = next;
    }
    final ordered = docs.keys.toList()..sort();
    final result = cached.values.toList()
      ..sort(
        (a, b) => a.document.ref.messageId.compareTo(b.document.ref.messageId),
      );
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
    result.sort(
      (a, b) => a.document.ref.messageId.compareTo(b.document.ref.messageId),
    );
    return result;
  }

  @override
  Future<int> write(
    StorageTopicRef topic,
    String name,
    Uint8List ciphertext,
  ) async {
    if (!RemoteTransferJournal.namePattern.hasMatch(name) ||
        ciphertext.length < 82 ||
        ciphertext.length > RemoteTransferJournal.maxBytes) {
      throw _incomplete;
    }
    await _scratch.create(recursive: true);
    final directory = await _scratch.createTemp('transfer-journal-');
    var canClean = true;
    try {
      final file = File.fromUri(directory.uri.resolve(name));
      await file.writeAsBytes(ciphertext, flush: true);
      canClean = false;
      final receipt = await _storage.sendDocument(topic, file);
      final document = await receipt.confirmed;
      canClean = true;
      if (document.ref.topic != topic ||
          document.ref.messageId <= 0 ||
          document.name != name ||
          document.size != ciphertext.length) {
        throw _incomplete;
      }
      return document.ref.messageId;
    } on StorageTransportException catch (error) {
      if (error.rejectedBeforeAcceptance) canClean = true;
      rethrow;
    } finally {
      if (canClean) await directory.delete(recursive: true);
    }
  }
}
