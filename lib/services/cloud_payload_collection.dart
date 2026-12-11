import 'dart:io';

import 'package:sodium/sodium.dart';
import 'package:tvl_core/tvl_core.dart';

import '../adapters/telegram/tdlib_upload_wire.dart';
import 'remote_transfer_journal.dart';
import 'storage_transport.dart';
import 'telegram_manifest_mutations.dart';
import 'upload_coordinator.dart';

/// Collects retired TVL payloads whose exact Telegram messages were recorded by
/// the authenticated upload protocol. Old and externally uploaded messages that
/// lack this proof remain untouched.
final class CloudPayloadCollection {
  const CloudPayloadCollection(
    this._storage,
    this._journal,
    this._codec,
    this._sodium,
    this._scratch,
  );

  final StorageTransport _storage;
  final TransferJournalStore _journal;
  final TvlCodec _codec;
  final Sodium _sodium;
  final Directory _scratch;

  /// Returns false if the authenticated journal cannot establish ownership or
  /// a same-object sibling manifest can still reference a fragment.
  ///
  /// [stillRetired] must refresh and prove that the retirement is committed
  /// and guarded against future metadata references before each dispatch.
  Future<bool> collect({
    required StorageDocumentRef manifestRef,
    required StorageTopicRef metadataTopic,
    required SecureKey master,
    required Future<bool> Function() stillRetired,
  }) async {
    final storage = _storage;
    if (storage is! ManagedPayloadHistory ||
        manifestRef.topic.scope != metadataTopic.scope ||
        !await stillRetired()) {
      return false;
    }
    final journal = RemoteTransferJournal(
      manifestRef.topic,
      metadataTopic,
      _journal,
      _codec,
      _sodium,
      master,
    );
    await journal.refresh();
    final jobs = journal.jobs.values.where(
      (job) =>
          job.done &&
          !job.raw &&
          job.confirmed.last.confirmedMessageId == manifestRef.messageId,
    );
    final job = jobs.firstOrNull;
    if (job == null || jobs.skip(1).isNotEmpty) return false;

    final wire = TdlibUploadWire(storage);
    final manifest = await _inspect(manifestRef);
    if (manifest == null) return true;
    if (!await _uniqueManifest(
      storage as ManagedPayloadHistory,
      manifest,
      job.plan,
    ))
      return false;

    final lastPart = job.confirmed.last;
    if (await wire.verifyConfirmed(job.plan, lastPart, manifest)
        is! UploadConfirmed)
      return false;
    final authenticated = await TelegramManifestMutations(
      storage,
      _codec,
      _sodium,
      manifestRef.topic,
      _scratch,
    ).inspect(manifestRef, masterKey: master);
    if (authenticated.manifest.objectId != job.plan.fileId ||
        authenticated.fingerprint != lastPart.artifact.containerHash ||
        authenticated.manifest.parts.length != job.plan.fragmentCount) {
      return false;
    }
    final parts = authenticated.manifest.parts;
    for (var i = 0; i < parts.length; i++) {
      final entry = parts[i];
      final part = job.confirmed[i];
      if (entry.number != part.ordinal ||
          entry.hash != part.artifact.containerHash ||
          entry.storedBytes != part.artifact.storedBytes ||
          entry.plainBytes != part.artifact.plaintextBytes ||
          entry.messageId != part.confirmedMessageId.toString())
        return false;
    }

    for (final part in job.confirmed.take(parts.length)) {
      final ref = (
        topic: manifestRef.topic,
        messageId: part.confirmedMessageId!,
      );
      final document = await _inspect(ref);
      if (document == null) continue;
      if (await wire.verifyConfirmed(job.plan, part, document)
              is! UploadConfirmed ||
          !await stillRetired())
        return false;
      await _delete(ref);
    }

    if (!await stillRetired()) return false;
    await _delete(manifestRef);
    return true;
  }

  Future<bool> _uniqueManifest(
    ManagedPayloadHistory storage,
    StorageDocument manifest,
    UploadPlan plan,
  ) async {
    final name = plan.containerName(plan.manifestOrdinal);
    if (manifest.name != name) return false;
    int? before;
    var present = false;
    for (var pages = 0; pages < 200; pages++) {
      final page = await storage.listManagedManifests(
        manifest.ref.topic,
        before: before,
      );
      final next = page.next;
      if (page.items.length > 50 ||
          next != null && (next <= 0 || before != null && next >= before)) {
        return false;
      }
      for (final document in page.items) {
        final id = document.ref.messageId;
        if (document.ref.topic != manifest.ref.topic ||
            id <= 0 ||
            before != null && id >= before ||
            next != null && id < next)
          return false;
        if (document.name == name) {
          if (document.ref != manifest.ref || present) return false;
          present = true;
        }
      }
      if (next == null) return present;
      before = next;
    }
    return false;
  }

  Future<StorageDocument?> _inspect(StorageDocumentRef ref) async {
    try {
      final document = await _storage.inspectDocument(
        ref,
        includeNonstandardName: true,
      );
      if (document.ref != ref) throw _uncertain;
      return document;
    } on StorageTransportException catch (error) {
      if (error.problem == StorageTransportProblem.notFound) return null;
      rethrow;
    }
  }

  Future<void> _delete(StorageDocumentRef ref) async {
    await _storage.deleteDocument(ref, confirmed: true);
    if (await _inspect(ref) != null) throw _uncertain;
  }

  static const _uncertain = StorageTransportException(
    StorageTransportProblem.outcomeUnknown,
  );
}
