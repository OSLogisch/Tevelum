import 'dart:io';
import 'dart:math';

import 'package:tvl_core/tvl_core.dart';

import '../adapters/platform/document_sources.dart';
import 'forum_folder_session.dart';
import 'forum_folders.dart';
import 'storage_transport.dart';
import 'telegram_archive_evidence.dart';
import 'telegram_direct_files.dart';
import 'telegram_restore_jobs.dart';
import 'telegram_upload_jobs.dart';
import 'upload_coordinator.dart';

final class ForumArchiveOperations {
  ForumArchiveOperations(
    this.session,
    this.password, {
    this.availableBytes,
    this.shouldPause,
    this.temporaryDirectory,
  });

  final ForumFolderSession session;
  final String? password;
  final bool Function()? shouldPause;

  bool _paused() => !session.catalog.isOpen || shouldPause?.call() == true;

  void _checkOpen() {
    if (_paused()) {
      throw const StorageTransportException(
        StorageTransportProblem.unavailable,
      );
    }
  }

  final Future<int> Function()? availableBytes;
  final Future<Directory> Function()? temporaryDirectory;

  ForumFolders get _folders => session.folders;
  StorageTransport get _storage => _folders.storage;

  TelegramRestoreJobs get _jobs => TelegramRestoreJobs(
    session.vault,
    _storage,
    availableBytes: availableBytes,
    temporaryDirectory: temporaryDirectory,
    unlockedCatalog: session.catalog,
    shouldPause: _paused,
  );

  static bool _busy = false;
  static final _retryUntil = <StorageScope, DateTime>{};

  Future<void> purge(
    Iterable<ForumFolderRecord> items, {
    void Function(int done, int total)? progress,
  }) => _exclusive(() async {
    await session.recheckWritable();
    final ordered = items.toList()
      ..sort((a, b) => a.action.index.compareTo(b.action.index));
    for (final (index, item) in ordered.indexed) {
      progress?.call(index, ordered.length);
      final current = _folders.currentTrash(item);
      if (current?.deletedAt == null) continue;
      if (_folders.pendingTransfers.any(
        (record) =>
            record.topic == item.topic ||
            record.transfer.target.topic == item.topic,
      ))
        throw archiveChanged;
      await _purgeEntry(current!);
    }
  });

  Future<void> transfer({
    required int sourceTopic,
    required ForumTransferKind kind,
    required Iterable<String?> sources,
    required ForumTransferTarget target,
    required bool copy,
    void Function(int done, int total)? progress,
  }) => _exclusive(() async {
    await session.recheckWritable();
    final operations = <ForumFolderRecord>[];
    for (final source in sources) {
      final existing = _folders.pendingTransfers
          .where(
            (record) =>
                record.topic == sourceTopic &&
                record.parent == source &&
                record.transfer.kind == kind,
          )
          .firstOrNull;
      if (existing != null) {
        if (existing.transfer.target != target ||
            existing.transfer.copy != copy) {
          throw archiveChanged;
        }
        operations.add(existing);
        continue;
      }
      _validateDestination(sourceTopic, kind, source, target);
      final record = ForumFolderRecord.transfer(
        sourceTopic,
        await session.catalog.newFolderId(),
        source,
        kind,
        target,
        copy,
      );
      await session.publish(record);
      operations.add(record);
    }
    for (final operation in operations) {
      await _transferEntry(operation, progress);
    }
  });

  Future<void> resume(
    ForumFolderRecord operation, {
    void Function(int done, int total)? progress,
  }) => _exclusive(() async {
    await session.recheckWritable();
    final pending = _folders.findTransfer(operation.id!, operation.topic);
    if (pending?.icon == 0) await _transferEntry(pending!, progress);
  });

  void _validateDestination(
    int sourceTopic,
    ForumTransferKind kind,
    String? source,
    ForumTransferTarget target,
  ) {
    final destination = _folders.topic(target.topic);
    if (destination == null ||
        destination.isClosed ||
        destination.isHidden ||
        _folders.isSystemTopic(sourceTopic) ||
        _folders.isSystemTopic(target.topic) ||
        (sourceTopic == target.topic && kind == ForumTransferKind.topic) ||
        _folders.isFolderHidden(
          target.topic,
          target.parent,
          excluding:
              sourceTopic == target.topic && kind == ForumTransferKind.folder
              ? source
              : null,
        )) {
      throw archiveChanged;
    }
  }

  Future<void> _transferEntry(
    ForumFolderRecord operation,
    void Function(int, int)? progress,
  ) async {
    final (:kind, :target, :copy) = operation.transfer;
    final source = operation.parent;
    final from = _folders.topic(operation.topic);
    if (from == null) throw archiveChanged;
    _validateDestination(operation.topic, kind, source, target);
    final to = _folders.topic(target.topic)!;
    final sourceHistory = await topicHistory(_storage, from.ref);
    final root = kind == ForumTransferKind.folder
        ? _folders.folder(operation.topic, source!)
        : null;
    if (kind == ForumTransferKind.folder && root == null) {
      final top = await session.catalog.deriveTransferId(operation.id!, 'top');
      if (!copy &&
          from.ref != to.ref &&
          _folders.isPurgedFolder(operation.topic, source!) &&
          _folders.folder(target.topic, top)?.parent == target.parent &&
          _folders.folder(target.topic, top) != null) {
        await _finishTransfer(operation);
        return;
      }
      throw archiveChanged;
    }
    if (kind != ForumTransferKind.file &&
        _folders.isFolderHidden(operation.topic, source)) {
      throw archiveChanged;
    }
    if (kind == ForumTransferKind.file &&
        _folders.isFileHidden(operation.topic, source!)) {
      throw archiveChanged;
    }
    final tree = kind == ForumTransferKind.file
        ? <ForumFolderRecord>[]
        : _subtree(operation.topic, source)
              .where(
                (child) =>
                    !copy ||
                    !_folders.isFolderHidden(operation.topic, child.id),
              )
              .toList();
    final folders = {
      if (root != null) root.id!,
      for (final child in tree) child.id!,
    };
    final manifests = sourceHistory.where((doc) {
      if (tvlManifestDocument.stringMatch(doc.name) != doc.name) return false;
      final id = doc.name.substring(0, 32);
      if (kind == ForumTransferKind.file) return id == source;
      if (copy && _folders.isFileHidden(operation.topic, id)) return false;
      return kind == ForumTransferKind.topic ||
          folders.contains(_folders.fileParent(operation.topic, id));
    }).toList();
    final direct = sourceHistory.where((doc) {
      if (!TelegramDirectFiles.visible(doc)) return false;
      final id = TelegramDirectFiles.id(doc);
      if (kind == ForumTransferKind.file) return id == source;
      return (kind == ForumTransferKind.topic ||
              folders.contains(_folders.fileParent(operation.topic, id))) &&
          (!copy || !_folders.isFileHidden(operation.topic, id));
    }).toList();
    if (!copy &&
        direct.any(
          (doc) => _folders.isFileHidden(
            operation.topic,
            TelegramDirectFiles.id(doc),
          ),
        )) {
      throw archiveChanged;
    }
    if (!copy &&
        kind != ForumTransferKind.file &&
        (tree.any(
              (child) => _folders.isFolderHidden(operation.topic, child.id),
            ) ||
            manifests.any(
              (doc) => _folders.isFileHidden(
                operation.topic,
                doc.name.substring(0, 32),
              ),
            ))) {
      throw archiveChanged;
    }
    if (kind == ForumTransferKind.topic &&
        !copy &&
        sourceHistory.any(
          (doc) =>
              !manifests.contains(doc) &&
              !direct.contains(doc) &&
              !manifests.any(
                (manifest) =>
                    doc.name.startsWith('${manifest.name.substring(0, 32)}_'),
              ),
        )) {
      throw const StorageTransportException(StorageTransportProblem.forbidden);
    }

    // Derived IDs keep the destination tree stable across retries and devices.
    final mapped = <String?, String?>{null: target.parent};
    if (kind != ForumTransferKind.file) {
      final top = await session.catalog.deriveTransferId(operation.id!, 'top');
      final label = root?.name ?? from.name;
      final style = root == null
          ? _folders.style(from.ref.topicId)
          : (icon: root.icon, color: root.color);
      await _placeFolder(target.topic, top, target.parent, label, style);
      mapped[source] = top;
      for (final child in tree) {
        final id = await session.catalog.deriveTransferId(
          operation.id!,
          'folder/${child.id}',
        );
        final parent = mapped[child.parent];
        if (parent == null) throw archiveChanged;
        await _placeFolder(target.topic, id, parent, child.name!, (
          icon: child.icon,
          color: child.color,
        ));
        mapped[child.id] = id;
      }
    }
    // Keep the logical operation open until the exact destination is
    // confirmed and any requested source removal has been reconciled.
    if (kind == ForumTransferKind.file &&
        manifests.isEmpty &&
        (direct.isNotEmpty || TelegramDirectFiles.messageId(source!) != null)) {
      final message = TelegramDirectFiles.messageId(source!)!;
      final original = direct.singleOrNull;
      if (original == null &&
          sourceHistory.any((doc) => doc.ref.messageId == message))
        throw archiveChanged;
      await _transferDirect(
        operation,
        (topic: from.ref, messageId: message),
        original,
        to.ref,
        target.parent,
        copy,
      );
      await _finishTransfer(operation);
      return;
    }
    for (final document in direct) {
      await _transferDirect(
        operation,
        document.ref,
        document,
        to.ref,
        mapped[_folders.fileParent(
          operation.topic,
          TelegramDirectFiles.id(document),
        )],
        copy,
      );
    }

    var destinationHistory = from.ref == to.ref
        ? sourceHistory
        : await topicHistory(_storage, to.ref);
    if (kind == ForumTransferKind.file && manifests.isEmpty) {
      final id = copy
          ? await session.catalog.deriveTransferId(
              operation.id!,
              'file/$source',
            )
          : source!;
      final matches = destinationHistory
          .where((doc) => doc.name == '$id.tvlm')
          .toList();
      if (matches.length != 1 || from.ref == to.ref && !copy)
        throw archiveChanged;
      await _jobs.archiveEvidence(
        password: password,
        manifest: matches.single,
        history: destinationHistory,
      );
      await _placeFile(target.topic, id, target.parent);
      await _finishTransfer(operation);
      return;
    }
    for (final (index, manifest) in manifests.indexed) {
      progress?.call(index, manifests.length);
      final id = manifest.name.substring(0, 32);
      final parent = kind == ForumTransferKind.file
          ? target.parent
          : mapped[_folders.fileParent(operation.topic, id)];
      if (copy) {
        final copiedId = await session.catalog.deriveTransferId(
          operation.id!,
          'file/$id',
        );
        await _copyArchive(
          manifest,
          sourceHistory,
          to.ref,
          destinationHistory,
          copiedId,
          parent,
        );
        await _placeFile(target.topic, copiedId, parent);
      } else {
        await _moveArchive(
          manifest,
          sourceHistory,
          to.ref,
          destinationHistory,
          parent,
        );
      }
      destinationHistory = await topicHistory(_storage, to.ref);
    }

    if (!copy && kind != ForumTransferKind.file && from.ref != to.ref) {
      // Delete only metadata for paths whose source data was transferred.
      // Unknown messages in a main topic prevent removal.
      if (kind == ForumTransferKind.topic) {
        await _removeEmptyTopic(from);
      } else {
        // Recheck before pruning paths in case another writer added content.
        final remaining = await topicHistory(_storage, from.ref);
        if (remaining.any(
          (doc) =>
              (tvlManifestDocument.stringMatch(doc.name) == doc.name &&
                  folders.contains(
                    _folders.fileParent(
                      operation.topic,
                      doc.name.substring(0, 32),
                    ),
                  )) ||
              (TelegramDirectFiles.visible(doc) &&
                  folders.contains(
                    _folders.fileParent(
                      operation.topic,
                      TelegramDirectFiles.id(doc),
                    ),
                  )),
        )) {
          throw archiveChanged;
        }
        for (final child in [...tree.reversed, root!]) {
          await session.publish(
            ForumFolderRecord.trash(
              ForumFolderAction.trashFolder,
              operation.topic,
              child.id,
              null,
              null,
              purgePhase: 2,
            ),
          );
        }
      }
    }
    await _finishTransfer(operation);
  }

  Future<void> _transferDirect(
    ForumFolderRecord operation,
    StorageDocumentRef ref,
    StorageDocument? source,
    StorageTopicRef target,
    String? parent,
    bool copy,
  ) async {
    final storage = _storage;
    if (storage is! StorageDirectFiles || storage is! StorageDirectFileCopy)
      throw archiveChanged;
    if (source != null) {
      await (storage as StorageDirectFiles).requireDirectFileAccess(source);
      if (!copy && storage is StorageTopicHistory) {
        await (storage as StorageTopicHistory).requireDocumentDeletionAllowed(
          source,
        );
      }
    }
    final id = await session.catalog.deriveTransferId(
      operation.id!,
      'direct/${ref.messageId}',
    );
    final destination =
        await TelegramUploadJobs(
          session.vault,
          storage,
          catalog: session.catalog,
        ).copyDirect(
          password: password,
          shouldPause: _paused,
          topic: target,
          id: id,
          sourceRef: ref,
          source: source,
          folder: parent,
        );
    await _placeFile(
      target.topicId,
      TelegramDirectFiles.id(destination),
      parent,
    );
    await session.catalog.putDirectFiles(target, [
      (document: destination, status: DirectFileStatus.unknown),
    ]);
    if (!copy && source != null) {
      _checkOpen();
      await (storage as StorageDirectFiles).deleteDirectFiles([
        source,
      ], confirmed: true);
      await session.catalog.putDirectFiles(
        ref.topic,
        [],
        removed: [ref.messageId],
      );
    }
  }

  Future<void> _finishTransfer(ForumFolderRecord operation) {
    final (:kind, :target, :copy) = operation.transfer;
    return session.publish(
      ForumFolderRecord.transfer(
        operation.topic,
        operation.id!,
        operation.parent,
        kind,
        target,
        copy,
        completed: true,
      ),
    );
  }

  Future<void> _placeFolder(
    int topic,
    String id,
    String? parent,
    String name,
    ForumFolderStyle style,
  ) async {
    if (_folders.isFolderHidden(topic, parent)) throw archiveChanged;
    final existing = _folders.folder(topic, id);
    if (existing != null) {
      if (existing.parent != parent || _folders.isFolderHidden(topic, id))
        throw archiveChanged;
      return;
    }
    final siblings = _folders.children(topic, parent);
    final used = siblings.any(
      (sibling) => sibling.name!.toLowerCase() == name.toLowerCase(),
    );
    final available = used
        ? '${String.fromCharCodes(name.runes.take(115))} (${id.substring(0, 8)})'
        : name;
    await session.publish(
      ForumFolderRecord.folder(
        topic,
        id,
        parent,
        available,
        style.icon,
        style.color,
      ),
    );
  }

  Future<void> _placeFile(int topic, String id, String? parent) async {
    if (_folders.isFolderHidden(topic, parent) ||
        _folders.isFileTrashed(topic, id))
      throw archiveChanged;
    if (_folders.fileParent(topic, id) != parent) {
      await session.publish(ForumFolderRecord.file(topic, id, parent));
    }
  }

  Future<void> _copyArchive(
    StorageDocument manifest,
    List<StorageDocument> sourceHistory,
    StorageTopicRef target,
    List<StorageDocument> destinationHistory,
    String id,
    String? parent,
  ) async {
    final existing = destinationHistory
        .where((doc) => doc.name == '$id.tvlm')
        .toList();
    if (existing.length > 1) throw archiveChanged;
    if (existing.isNotEmpty) {
      final before = await _jobs.archiveEvidence(
        password: password,
        manifest: manifest,
        history: sourceHistory,
      );
      final after = await _jobs.archiveEvidence(
        password: password,
        manifest: existing.single,
        history: destinationHistory,
      );
      if (after.contentHash != before.contentHash || after.size != before.size)
        throw archiveChanged;
      return;
    }
    final storage = _storage;
    if (storage is! StorageDocumentReuse) throw archiveChanged;
    final reuse = storage as StorageDocumentReuse;
    final evidence = await _jobs.archiveEvidence(
      password: password,
      manifest: manifest,
      history: sourceHistory,
    );
    for (final document in [evidence.manifest, ...evidence.fragments]) {
      await reuse.requireDocumentReuseAllowed(document);
    }
    final verified = await _jobs.restore(
      password: password,
      manifestRef: manifest.ref,
      forExport: false,
    );
    try {
      if (verified.manifest.contentHash != evidence.contentHash ||
          verified.manifest.size != evidence.size)
        throw archiveChanged;
      final name = manifest.ref.topic == target
          ? _copyName(verified.manifest.name, id)
          : verified.manifest.name;
      final free = await availableBytes?.call();
      final capacity = free == null
          ? TvlArchive.defaultFragmentBytes
          : min(TvlArchive.defaultFragmentBytes, free - 16 * 1024 * 1024);
      if (capacity < 1024) throw archiveChanged;
      final upload =
          await TelegramUploadJobs(
            session.vault,
            _storage,
            catalog: session.catalog,
          ).copyArchive(
            password: password,
            shouldPause: _paused,
            topic: target,
            fileId: id,
            source: ArchiveUploadSource(
              verified.files.single,
              name,
              verified.manifest.size,
              mime: verified.manifest.mime,
              created: verified.manifest.created,
              modified: verified.manifest.modified,
            ),
            fragmentBytes: capacity,
            sourceRef: manifest.ref,
            folder: parent,
            create: !destinationHistory.any(
              (doc) => doc.name.startsWith('${id}_'),
            ),
          );
      if (upload.status != UploadResult.done) {
        throw StorageTransportException(
          upload.status == UploadResult.waitingRetry
              ? StorageTransportProblem.rateLimited
              : StorageTransportProblem.outcomeUnknown,
        );
      }
      final history = await topicHistory(_storage, target);
      final document = history.where((doc) => doc.name == '$id.tvlm').single;
      final copied = await _jobs.archiveEvidence(
        password: password,
        manifest: document,
        history: history,
      );
      if (copied.contentHash != evidence.contentHash ||
          copied.size != evidence.size)
        throw archiveChanged;
    } finally {
      await verified.discard();
    }
  }

  static String _copyName(String name, String id) {
    final dot = name.lastIndexOf('.');
    final base = dot > 0 ? name.substring(0, dot) : name;
    final extension = dot > 0 ? name.substring(dot) : '';
    final suffix = ' (Kopie ${id.substring(0, 6)})';
    final limit = 55 - suffix.runes.length;
    final candidate =
        '${String.fromCharCodes(base.runes.take(limit)).trimRight()}$suffix${String.fromCharCodes(extension.runes.take(10))}';
    TvlManifest.checkName(candidate);
    return candidate;
  }

  Future<void> _moveArchive(
    StorageDocument manifest,
    List<StorageDocument> sourceHistory,
    StorageTopicRef target,
    List<StorageDocument> destinationHistory,
    String? parent,
  ) async {
    final id = manifest.name.substring(0, 32);
    if (manifest.ref.topic == target) {
      await _placeFile(target.topicId, id, parent);
      return;
    }
    final storage = _storage;
    if (storage is! StorageDocumentReuse) throw archiveChanged;
    final existing = destinationHistory
        .where((doc) => doc.name == manifest.name)
        .toList();
    if (existing.length > 1) throw archiveChanged;
    final source = await _jobs.archiveEvidence(
      password: password,
      manifest: manifest,
      history: sourceHistory,
      allowMissing: existing.isNotEmpty,
    );
    if (existing.isEmpty) {
      final moveId = await session.catalog.deriveTransferId(
        id,
        'move/${manifest.ref.topic.topicId}/${manifest.ref.messageId}/${target.topicId}',
      );
      final move =
          await TelegramUploadJobs(
            session.vault,
            storage,
            catalog: session.catalog,
          ).moveArchive(
            password: password,
            shouldPause: _paused,
            topic: target,
            id: moveId,
            folder: parent,
            source: [...source.fragments, source.manifest],
            destination: destinationHistory,
          );
      if (move.status != UploadResult.done) {
        throw StorageTransportException(
          move.status == UploadResult.waitingRetry
              ? StorageTransportProblem.rateLimited
              : StorageTransportProblem.outcomeUnknown,
        );
      }
    }
    final currentHistory = await topicHistory(_storage, target);
    final destination = currentHistory
        .where((doc) => doc.name == manifest.name)
        .single;
    if (!sameRemoteDocument(source.manifest, destination)) throw archiveChanged;
    final proof = await _jobs.archiveEvidence(
      password: password,
      manifest: destination,
      history: currentHistory,
    );
    if (proof.contentHash != source.contentHash || proof.size != source.size)
      throw archiveChanged;
    await _placeFile(target.topicId, id, parent);
    await _erase(source);
    await _placeFile(manifest.ref.topic.topicId, id, null);
  }

  Future<void> _exclusive(Future<void> Function() action) async {
    if (_busy) throw archiveChanged;
    final scope = _folders.scope;
    final now = DateTime.now();
    final until = _retryUntil[scope];
    if (until != null && until.isAfter(now)) {
      throw StorageTransportException(
        StorageTransportProblem.rateLimited,
        retryAfter: until.difference(now),
      );
    }
    _retryUntil.remove(scope);
    _busy = true;
    try {
      _checkOpen();
      if (password case final value?) await session.vault.verifyPassword(value);
      await action();
    } on StorageTransportException catch (error) {
      if (error.problem == StorageTransportProblem.rateLimited) {
        _retryUntil[scope] = DateTime.now().add(
          error.retryAfter ?? const Duration(seconds: 30),
        );
      }
      rethrow;
    } finally {
      _busy = false;
    }
  }

  Future<void> _purgeEntry(ForumFolderRecord entry) async {
    final topic = _folders.topic(entry.topic);
    if (topic == null || _folders.isSystemTopic(entry.topic))
      throw archiveChanged;
    final removesTopic = entry.action == ForumFolderAction.trashTopic;
    final removesFile = entry.action == ForumFolderAction.trashFile;
    final tree = removesFile
        ? <ForumFolderRecord>[]
        : _subtree(entry.topic, entry.id);
    final ids = {
      if (entry.id != null) entry.id!,
      for (final child in tree) child.id!,
    };
    var history = await topicHistory(_storage, topic.ref);
    bool selected(String id) =>
        removesTopic ||
        (removesFile
            ? entry.id == id
            : ids.contains(_folders.fileParent(entry.topic, id)));
    final manifests = history
        .where(
          (doc) =>
              tvlManifestDocument.stringMatch(doc.name) == doc.name &&
              selected(doc.name.substring(0, 32)),
        )
        .toList();
    final direct = history
        .where(
          (doc) =>
              TelegramDirectFiles.visible(doc) &&
              selected(TelegramDirectFiles.id(doc)),
        )
        .toList();
    final directRef = removesFile
        ? TelegramDirectFiles.messageId(entry.id!)
        : null;
    if (directRef != null &&
        manifests.isEmpty &&
        direct.isEmpty &&
        history.any((doc) => doc.ref.messageId == directRef)) {
      throw archiveChanged;
    }
    if (removesTopic &&
        history.any(
          (doc) =>
              !manifests.contains(doc) &&
              !direct.contains(doc) &&
              !manifests.any(
                (manifest) =>
                    doc.name.startsWith('${manifest.name.substring(0, 32)}_'),
              ),
        )) {
      throw const StorageTransportException(StorageTransportProblem.forbidden);
    }
    var started = entry.purgePhase != 0;
    Future<void> startPurge() async {
      if (started) return;
      await session.publish(
        ForumFolderRecord.trash(
          entry.action,
          entry.topic,
          entry.id,
          entry.parent,
          entry.deletedAt,
          purgePhase: 1,
        ),
      );
      started = true;
    }

    if (direct.isNotEmpty) {
      final storage = _storage;
      if (storage is! StorageDirectFiles ||
          direct.any((doc) => doc.revision == null))
        throw archiveChanged;
      await startPurge();
      _checkOpen();
      await (storage as StorageDirectFiles).deleteDirectFiles(
        direct,
        confirmed: true,
      );
      await session.catalog.putDirectFiles(
        topic.ref,
        [],
        removed: [for (final doc in direct) doc.ref.messageId],
      );
      for (final doc in direct) {
        await _finishFile(entry.topic, TelegramDirectFiles.id(doc));
      }
      history = history.where((doc) => !direct.contains(doc)).toList();
    }

    for (final manifest in manifests) {
      final proof = await _jobs.archiveEvidence(
        password: password,
        manifest: manifest,
        history: history,
        allowMissing: true,
      );
      await _erase(proof, beforeDelete: startPurge);
      final deleted = {
        manifest.ref,
        for (final part in proof.fragments) part.ref,
      };
      history = history.where((doc) => !deleted.contains(doc.ref)).toList();
      await _finishFile(entry.topic, proof.objectId);
    }
    if (history.any(
      (doc) =>
          doc.name.length > 33 &&
          doc.name.endsWith('.tvlf') &&
          selected(doc.name.substring(0, 32)),
    )) {
      throw archiveChanged;
    }
    await startPurge();
    for (final child in tree.reversed) {
      await session.publish(
        ForumFolderRecord.trash(
          ForumFolderAction.trashFolder,
          entry.topic,
          child.id,
          null,
          null,
          purgePhase: 2,
        ),
      );
    }
    if (removesTopic) {
      await _removeEmptyTopic(topic);
      await session.refreshTopics(null);
      return;
    }
    if (!removesFile || !_folders.isPurgedFile(entry.topic, entry.id!)) {
      await session.publish(
        ForumFolderRecord.trash(
          entry.action,
          entry.topic,
          entry.id,
          null,
          null,
          purgePhase: 2,
        ),
      );
    }
  }

  Future<void> _removeEmptyTopic(StorageTopic topic) async {
    final storage = _storage;
    if (storage is! StorageTopicHistory ||
        (await topicHistory(storage, topic.ref)).isNotEmpty)
      throw archiveChanged;
    final history = storage as StorageTopicHistory;
    _checkOpen();
    if (!topic.isClosed) await storage.setTopicClosed(topic.ref, true);
    try {
      _checkOpen();
      await history.deleteEmptyTopic(topic.ref);
    } on StorageTransportException catch (error) {
      if (!topic.isClosed &&
          error.problem == StorageTransportProblem.forbidden) {
        await storage.setTopicClosed(topic.ref, false);
      }
      rethrow;
    }
  }

  Future<void> _erase(
    TelegramArchiveEvidence proof, {
    Future<void> Function()? beforeDelete,
  }) async {
    // A manifest stays available as durable proof until its last fragment is
    // confirmed gone. A retry can authenticate the remaining fragments.
    final manifest = await _storage.inspectDocument(proof.manifest.ref);
    if (manifest.name != proof.manifest.name ||
        manifest.size != proof.manifest.size ||
        manifest.revision == null ||
        manifest.revision != proof.manifest.revision) {
      throw archiveChanged;
    }
    final storage = _storage;
    if (storage is! StorageTopicHistory) throw archiveChanged;
    final history = storage as StorageTopicHistory;
    for (final document in [...proof.fragments, proof.manifest]) {
      try {
        await history.requireDocumentDeletionAllowed(document);
      } on StorageTransportException catch (error) {
        if (error.problem != StorageTransportProblem.notFound) rethrow;
      }
    }
    await beforeDelete?.call();
    for (final expected in [...proof.fragments, proof.manifest]) {
      try {
        final before = await _storage.inspectDocument(expected.ref);
        if (before.name != expected.name ||
            before.size != expected.size ||
            before.revision == null ||
            before.revision != expected.revision) {
          throw archiveChanged;
        }
        _checkOpen();
        await _storage.deleteDocument(before.ref, confirmed: true);
        await _storage.inspectDocument(
          before.ref,
          includeNonstandardName: true,
        );
        throw const StorageTransportException(
          StorageTransportProblem.outcomeUnknown,
        );
      } on StorageTransportException catch (error) {
        if (error.problem != StorageTransportProblem.notFound) rethrow;
      }
    }
  }

  Future<void> _finishFile(int topic, String id) async {
    await session.publish(
      ForumFolderRecord.trash(
        ForumFolderAction.trashFile,
        topic,
        id,
        null,
        null,
        purgePhase: 2,
      ),
    );
  }

  List<ForumFolderRecord> _subtree(int topic, String? root) {
    final children = <ForumFolderRecord>[];
    final visited = <String?>{root};
    final pending = <String?>[root];
    while (pending.isNotEmpty) {
      for (final child in _folders.allChildren(topic, pending.removeLast())) {
        final id = child.id!;
        if (!visited.add(id)) throw archiveChanged;
        children.add(child);
        pending.add(id);
      }
    }
    return children;
  }
}
