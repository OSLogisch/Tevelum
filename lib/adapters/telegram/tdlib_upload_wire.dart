import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:tvl_core/tvl_core.dart';

import '../../services/local_vault.dart';
import '../../services/storage_transport.dart';
import '../../services/upload_coordinator.dart';

/// Connects the durable upload journal to an authenticated TDLib transport.
/// Only [send] may produce a remote write. Reconciliation never resends.
final class TdlibUploadWire implements UploadWire {
  TdlibUploadWire(this._transport, {this.maxHistoryPages = 20}) {
    if (maxHistoryPages < 1) throw ArgumentError('Invalid history budget');
  }

  final StorageTransport _transport;
  final int maxHistoryPages;
  _TrackedSend? _tracked;

  @override
  Future<UploadEvidence> send(UploadPlan plan, UploadPart part) async {
    if (part.temporaryMessageId != null || part.confirmedMessageId != null) {
      return const UploadConflict();
    }
    final name = plan.containerName(part.ordinal);
    try {
      if (!await _matches(part.artifact.path, name, part.artifact)) {
        return const UploadConflict();
      }
      final receipt = await _transport.sendDocument(
        plan.target,
        File(part.artifact.path),
      );
      final confirmed = receipt.alreadyConfirmed;
      if (confirmed != null) {
        return _boundConfirmation(plan, part, name, confirmed);
      }
      final pending = receipt.pending;
      if (pending == null) return const UploadUnknown();
      if (pending.topic != plan.target ||
          pending.temporaryMessageId == 0 ||
          pending.fileName != name ||
          pending.size != part.artifact.storedBytes) {
        return const UploadConflict();
      }
      _tracked = _TrackedSend(
        fileId: plan.fileId,
        ordinal: part.ordinal,
        hash: part.artifact.containerHash,
        pending: pending,
        confirmed: receipt.confirmed,
      );
      return UploadPending((
        topic: pending.topic,
        messageId: pending.temporaryMessageId,
      ));
    } on StorageTransportException catch (error) {
      if (error case StorageTransportException(
        rejectedBeforeAcceptance: true,
        retryAfter: final Duration delay,
      ) when delay > Duration.zero) {
        return UploadDispatchRateLimited(delay);
      }
      if (_unresolved(error)) return const UploadUnknown();
      rethrow;
    } on FileSystemException {
      return const UploadUnknown();
    }
  }

  @override
  Future<UploadEvidence> reconcile(UploadPlan plan, UploadPart part) async {
    final name = plan.containerName(part.ordinal);
    final tracked = _tracked;
    if (tracked != null && tracked.matches(plan, part)) {
      try {
        final document = await tracked.confirmed;
        return _boundConfirmation(plan, part, name, document);
      } on StorageTransportException catch (error) {
        if (!_unresolved(error)) rethrow;
        // TDLib may still be reading the staged file. On resume, consult the
        // old ID before searching history or allowing staged bytes to go away.
        return const UploadUnknown();
      } finally {
        if (identical(_tracked, tracked)) _tracked = null;
      }
    }

    try {
      final temporaryId = part.temporaryMessageId;
      if (temporaryId != null) {
        StorageDocument? document;
        try {
          document = await _transport.confirmSend((
            topic: plan.target,
            temporaryMessageId: temporaryId,
            fileName: name,
            size: part.artifact.storedBytes,
          ));
        } on StorageTransportException catch (error) {
          if (error.problem != StorageTransportProblem.notFound) rethrow;
        }
        if (document != null) {
          // This correlation came from a previous connection. Validate
          // actual bytes instead of trusting a reused native temporary ID.
          return await _verifyRemote(plan, part, name, document);
        }
      }
      return await _scanHistory(plan, part, name);
    } on StorageTransportException catch (error) {
      if (_unresolved(error)) return const UploadUnknown();
      rethrow;
    } on FileSystemException {
      return const UploadUnknown();
    }
  }

  Future<UploadEvidence> verifyConfirmed(
    UploadPlan plan,
    UploadPart part,
  ) async {
    final id = part.confirmedMessageId;
    if (id == null) return const UploadConflict();
    final ref = (topic: plan.target, messageId: id);
    final document = await _transport.inspectDocument(ref);
    if (document.ref != ref) return const UploadConflict();
    return _verifyRemote(
      plan,
      part,
      plan.containerName(part.ordinal),
      document,
    );
  }

  /// Cancelled transfers may remove only a confirmed, exact fragment, never
  /// a manifest or anything found solely by name.
  Future<void> deleteConfirmedFragment(UploadPlan plan, UploadPart part) async {
    final id = part.confirmedMessageId;
    final storage = _transport;
    const conflict = StorageTransportException(
      StorageTransportProblem.invalidDocument,
    );
    if (id == null ||
        part.ordinal < 1 ||
        part.ordinal > plan.fragmentCount ||
        storage is! StorageTopicHistory) {
      throw conflict;
    }
    final ref = (topic: plan.target, messageId: id);
    try {
      final document = await storage.inspectDocument(ref);
      if (document.ref != ref ||
          await _verifyRemote(
                plan,
                part,
                plan.containerName(part.ordinal),
                document,
              )
              is! UploadConfirmed) {
        throw conflict;
      }
      final current = await storage.inspectDocument(ref);
      if (document.revision == null ||
          current.revision != document.revision ||
          current.name != document.name ||
          current.size != document.size) {
        throw conflict;
      }
      await (storage as StorageTopicHistory).requireDocumentDeletionAllowed(
        current,
      );
      await storage.deleteDocument(ref, confirmed: true);
    } on StorageTransportException catch (error) {
      if (error.problem != StorageTransportProblem.notFound) rethrow;
    }
  }

  Future<UploadEvidence> _scanHistory(
    UploadPlan plan,
    UploadPart part,
    String name,
  ) async {
    StorageDocument? candidate;
    int? cursor;
    final seen = <int>{};
    for (var pageNumber = 0; pageNumber < maxHistoryPages; pageNumber++) {
      final page = await _transport.listDocuments(
        plan.target,
        cursor: cursor,
        fileName: name,
      );
      for (final document in page.items) {
        if (document.name != name) continue;
        if (document.ref.topic != plan.target ||
            document.ref.messageId <= 0 ||
            (candidate != null && candidate.ref != document.ref)) {
          return const UploadConflict();
        }
        candidate = document;
      }

      final next = page.next;
      if (next == null) {
        if (candidate == null) return const UploadUnknown();
        return _verifyRemote(plan, part, name, candidate);
      }
      if (next <= 0 || !seen.add(next)) return const UploadUnknown();
      cursor = next;
    }
    return const UploadUnknown();
  }

  Future<UploadEvidence> _verifyRemote(
    UploadPlan plan,
    UploadPart part,
    String name,
    StorageDocument document,
  ) async {
    if (!_sameDocument(plan, name, document) ||
        (document.size != null && document.size != part.artifact.storedBytes)) {
      return const UploadConflict();
    }
    final File candidate;
    try {
      candidate = await downloadStorageDocument(
        _transport,
        document.ref,
        maxBytes: part.artifact.storedBytes,
      );
    } on StorageTransportException catch (error) {
      if (error.problem == StorageTransportProblem.invalidDocument) {
        return const UploadConflict();
      }
      rethrow;
    }
    try {
      if (!await _matches(candidate.path, name, part.artifact)) {
        return const UploadConflict();
      }
      return UploadConfirmed(document.ref, part.artifact.containerHash);
    } finally {
      await _transport.releaseDownloadedDocument(document.ref);
    }
  }

  static UploadEvidence _boundConfirmation(
    UploadPlan plan,
    UploadPart part,
    String name,
    StorageDocument document,
  ) {
    if (!_sameDocument(plan, name, document) ||
        document.size != part.artifact.storedBytes) {
      return const UploadConflict();
    }
    return UploadConfirmed(document.ref, part.artifact.containerHash);
  }

  static bool _sameDocument(
    UploadPlan plan,
    String name,
    StorageDocument document,
  ) =>
      document.ref.topic == plan.target &&
      document.ref.messageId > 0 &&
      document.name == name;

  static bool _unresolved(StorageTransportException error) =>
      switch (error.problem) {
        StorageTransportProblem.unavailable ||
        StorageTransportProblem.notFound ||
        StorageTransportProblem.outcomeUnknown => true,
        _ => false,
      };

  static Future<bool> _matches(
    String path,
    String name,
    UploadArtifact artifact,
  ) => Isolate.run(
    () => _verifyContainer(
      path,
      name,
      artifact.storedBytes,
      artifact.containerHash,
    ),
  );
}

final class _TrackedSend {
  const _TrackedSend({
    required this.fileId,
    required this.ordinal,
    required this.hash,
    required this.pending,
    required this.confirmed,
  });

  final String fileId;
  final int ordinal;
  final String hash;
  final StoragePendingSend pending;
  final Future<StorageDocument> confirmed;

  bool matches(UploadPlan plan, UploadPart part) =>
      fileId == plan.fileId &&
      ordinal == part.ordinal &&
      hash == part.artifact.containerHash &&
      pending.topic == plan.target &&
      pending.temporaryMessageId == part.temporaryMessageId;
}

Future<bool> _verifyContainer(
  String path,
  String name,
  int expectedBytes,
  String expectedHash,
) async {
  if (expectedBytes < TvlHeader.length + 26 ||
      expectedBytes > TvlHeader.maxFragmentBytes) {
    return false;
  }
  if (await FileSystemEntity.type(path, followLinks: false) !=
      FileSystemEntityType.file) {
    return false;
  }

  final input = await File(path).open();
  try {
    if (await input.length() != expectedBytes) return false;
    final header = await input.read(TvlHeader.length);
    if (TvlHeader.decode(header).fileName != name) return false;

    final sodium = await LocalVault.openSodium();
    final hash = sodium.crypto.genericHash.createConsumer(outLen: 32);
    Uint8List calculated;
    try {
      hash.add(header);
      var remaining = expectedBytes - header.length;
      while (remaining > 0) {
        final block = await input.read(remaining < 65536 ? remaining : 65536);
        if (block.isEmpty) return false;
        hash.add(block);
        remaining -= block.length;
      }
      if ((await input.read(1)).isNotEmpty) return false;
    } finally {
      calculated = await hash.close();
    }
    return calculated
            .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
            .join() ==
        expectedHash;
  } on TvlException {
    return false;
  } finally {
    await input.close();
  }
}
