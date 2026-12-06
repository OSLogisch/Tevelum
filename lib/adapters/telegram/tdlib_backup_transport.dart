import 'dart:io';
import 'dart:math';

import 'package:tvl_core/tvl_core.dart';

import '../../services/backup_service.dart';
import '../../services/forum_folders.dart';
import '../../services/remote_transfer_journal.dart';
import '../../services/storage_transport.dart';
import 'tdlib_storage_transport.dart';

/// Backup access for one explicitly bound Telegram topic. The scratch root
/// must be private to the application and excluded from device backup.
final class TdlibBackupTransport implements BackupTransport {
  TdlibBackupTransport(this._storage, this._topic, this._scratch)
    : _folderRecords = false;
  TdlibBackupTransport.readOnly(this._storage, this._topic)
    : _scratch = null,
      _folderRecords = false;
  TdlibBackupTransport.folderRecords(this._storage, this._topic, this._scratch)
    : _folderRecords = true;

  final StorageTransport _storage;
  final StorageTopicRef _topic;
  final Directory? _scratch;
  final bool _folderRecords;

  static final _name = RegExp(r'^[0-9a-f]{32}\.tvlb$');
  static const _outgoingLimit =
      TvlHeader.length +
      TvlHeader.maxMetadataBytes +
      26 * (TvlHeader.maxMetadataBytes ~/ TvlRecords.maxPlaintextBytes);
  static const _incomingLimit =
      TvlHeader.length + 27 * TvlHeader.maxMetadataBytes;

  @override
  Stream<BackupDocument> listNewestFirst({
    int? maxPages,
    void Function()? onPageLimit,
  }) async* {
    int? cursor;
    int? last;
    var pages = 0;
    final cursors = <int>{};
    final seen = <int>{};
    do {
      if (maxPages != null && pages >= maxPages) {
        onPageLimit?.call();
        return;
      }
      final page = await _storage.listDocuments(_topic, cursor: cursor);
      pages++;
      final documents = page.items.toList()
        ..sort((a, b) => b.ref.messageId.compareTo(a.ref.messageId));
      for (final document in documents) {
        final id = document.ref.messageId;
        if (document.ref.topic != _topic || id <= 0) throw _invalid;
        if (!_validName(document.name) ||
            !seen.add(id) ||
            RemoteTransferJournal.namePattern.stringMatch(document.name) ==
                document.name)
          continue;
        final previous = last;
        if (previous != null && previous < id) throw _invalid;
        last = id;
        yield BackupDocument(id: '$id', name: document.name, remote: document);
      }
      cursor = page.next;
      if (cursor != null && !cursors.add(cursor)) throw _invalid;
    } while (cursor != null);
  }

  @override
  Stream<List<int>> open(
    BackupDocument document, {
    int Function(int? size, int maxBytes)? downloadBudget,
  }) async* {
    final id = int.tryParse(document.id);
    if (id == null ||
        id <= 0 ||
        '$id' != document.id ||
        !_validName(document.name)) {
      throw _invalid;
    }
    final ref = (topic: _topic, messageId: id);
    final storage = _storage;
    final hint = document.remote;
    final matching = storage is TdlibStorageTransport && hint?.revision != null;
    final remote = matching ? hint! : await storage.inspectDocument(ref);
    if (remote.ref != ref || remote.name != document.name) throw _invalid;
    final size = remote.size;
    final incomingLimit = _folderRecords
        ? folderRecordMaxBytes
        : _incomingLimit;
    if (size != null &&
        (size < TvlHeader.length + 26 || size > incomingLimit)) {
      throw const TvlException(
        TvlErrorCode.limitExceeded,
        'Backup size invalid',
      );
    }
    final maxBytes =
        downloadBudget?.call(size, incomingLimit) ?? size ?? incomingLimit;
    final file = matching
        ? await storage.downloadMatchingDocument(remote, maxBytes)
        : await downloadStorageDocument(storage, ref, maxBytes: maxBytes);
    try {
      final input = await file.open();
      try {
        var remaining = maxBytes;
        while (true) {
          final bytes = await input.read(
            min(TvlRecords.maxPlaintextBytes, remaining + 1),
          );
          if (bytes.isEmpty) break;
          remaining -= bytes.length;
          if (remaining < 0) {
            throw const TvlException(
              TvlErrorCode.limitExceeded,
              'Backup exceeds size limit',
            );
          }
          yield bytes;
        }
      } finally {
        await input.close();
      }
    } finally {
      await _storage.releaseDownloadedDocument(ref);
    }
  }

  @override
  Future<BackupDocument> sendConfirmed(
    String name,
    Stream<List<int>> ciphertext,
  ) async {
    if (!_validName(name)) throw _invalid;
    final scratch = _scratch;
    if (scratch == null) throw UnsupportedError('Read-only backup transport');
    await scratch.create(recursive: true);
    final directory = await scratch.createTemp('backup-send-');
    var dispatchStarted = false;
    var confirmed = false;
    try {
      final staged = File('${directory.path}${Platform.pathSeparator}$name');
      final output = await staged.open(mode: FileMode.writeOnly);
      var length = 0;
      final outgoingLimit = _folderRecords
          ? folderRecordMaxBytes
          : _outgoingLimit;
      try {
        await for (final bytes in ciphertext) {
          if (bytes.length > outgoingLimit - length) {
            throw const TvlException(
              TvlErrorCode.limitExceeded,
              'Backup exceeds size limit',
            );
          }
          await output.writeFrom(bytes);
          length += bytes.length;
        }
        await output.flush();
      } finally {
        await output.close();
      }
      if (length < TvlHeader.length + 26) throw _invalid;
      dispatchStarted = true;
      final receipt = await _storage.sendDocument(_topic, staged);
      final document = await receipt.confirmed;
      if (document.ref.topic != _topic ||
          document.ref.messageId <= 0 ||
          document.name != name ||
          document.size != length) {
        throw _invalid;
      }
      confirmed = true;
      return BackupDocument(
        id: '${document.ref.messageId}',
        name: name,
        remote: document,
      );
    } finally {
      // An uncertain send may still be reading its encrypted source in TDLib.
      if (!dispatchStarted || confirmed)
        await directory.delete(recursive: true);
    }
  }

  bool _validName(String name) =>
      (_folderRecords ? folderRecordName : _name).stringMatch(name) == name;
  static const _invalid = TvlException(
    TvlErrorCode.ioFailure,
    'Invalid backup document',
  );
}
