import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:tevelum/services/cloud_snapshots.dart';
import 'package:tevelum/services/cloud_tree.dart';
import 'package:tevelum/services/local_vault.dart';
import 'package:tevelum/services/storage_transport.dart';
import 'package:tvl_core/tvl_core.dart';

void main() {
  test(
    'restores two independent roots and falls back after corruption',
    () async {
      final directory = await Directory.systemTemp.createTemp('cloud-snapshot');
      final sodium = await LocalVault.openSodium();
      final master = TvlVaultCrypto(sodium).createMasterKey();
      final storage = _Storage(directory);
      final service = CloudSnapshots(
        storage,
        _Storage.scope,
        sodium,
        directory: () async => directory,
      );
      CloudCatalog open(String name) => CloudCatalog.open(
        '${directory.path}/$name.db',
        sodium: sodium,
        masterKey: master,
        installationId: Uint8List(16),
      );

      final source = open('source');
      final target = open('target');
      addTearDown(() async {
        source.close();
        target.close();
        master.dispose();
        await directory.delete(recursive: true);
      });

      _apply(
        source,
        CloudChange(
          10,
          'initial',
          [
            CloudEdit.put(
              const CloudEntry(id: 'root', name: 'Vertraulich', topicId: 2),
            ),
            CloudEdit.put(
              const CloudEntry(
                id: 'trash',
                name: 'Papierkorb',
                parentId: 'root',
                trashed: true,
              ),
            ),
            CloudEdit.put(
              CloudEntry(
                id: 'external',
                name: 'Telegram-Bild',
                parentId: 'root',
                directKind: CloudDirectKind.plain,
                file: (
                  topicId: 2,
                  manifestMessageId: 33,
                  thumbnailMessageId: null,
                  size: 12,
                  mimeType: 'image/jpeg',
                  addedAt: DateTime.utc(2026),
                ),
              ),
            ),
          ],
          profile: (
            value: CloudVaultProfile(
              name: 'Privater Tresor',
              icon: 1,
              color: 0,
            ),
            expected: null,
          ),
        ),
      );
      source.database.execute(
        'INSERT INTO cloud_transfer_journal VALUES(?, ?, ?, ?, ?, ?)',
        [
          11,
          1,
          'source event',
          3,
          2,
          Uint8List.fromList([1, 2, 3]),
        ],
      );
      final original = (await service.publish(
        source,
        master,
        metadataTopicId: 1,
      ))!;
      expect(original.throughMessageId, 10);
      expect(
        await service.verifiedCoverage(
          master,
          metadataTopicId: 1,
          messageIds: {10},
        ),
        isEmpty,
      );
      _apply(
        source,
        CloudChange(20, 'remove', [CloudEdit.remove('trash', expected: 10)]),
      );
      final newer = (await service.publish(
        source,
        master,
        metadataTopicId: 1,
      ))!;
      expect(newer.throughMessageId, 20);
      final roots = await service.verifiedRecoveryChains(
        master,
        metadataTopicId: 1,
      );
      expect(roots.map((root) => root.ref), [newer.ref, original.ref]);
      expect(
        await service.verifiedCoverage(
          master,
          metadataTopicId: 1,
          messageIds: {10, 20},
        ),
        {10},
      );
      final document = await storage.downloadDocument(newer.ref);
      expect(
        latin1.decode(await document.readAsBytes()),
        isNot(contains('Privater Tresor')),
      );
      final stale = open('stale');
      try {
        _apply(
          stale,
          CloudChange(
            5,
            'stale',
            const [],
            profile: (
              value: CloudVaultProfile(
                name: 'Veralteter Tresor',
                icon: 1,
                color: 0,
              ),
              expected: null,
            ),
          ),
        );
        await service.publish(stale, master, metadataTopicId: 1);
      } finally {
        stale.close();
      }

      target.database.execute(
        'CREATE TABLE cloud_pending_marker (id INTEGER PRIMARY KEY);'
        'INSERT INTO cloud_pending_marker VALUES (1);',
      );
      target.database.execute(
        'INSERT INTO cloud_transfer_journal VALUES(?, ?, ?, ?, ?, ?)',
        [
          31,
          1,
          'local event',
          3,
          2,
          Uint8List.fromList([4, 5, 6]),
        ],
      );
      await document.writeAsBytes([0, 1, 2]);
      final readable = await service.verifiedRecoveryChains(
        master,
        metadataTopicId: 1,
        minimumMessageId: 6,
      );
      expect(readable.map((root) => root.ref), [original.ref]);
      final restored = (await service.restoreLatest(
        target,
        master,
        metadataTopicId: 99,
        allowOtherMetadataTopic: true,
      ))!;
      expect(restored.ref, original.ref);
      expect(target.tree.profile!.name, 'Privater Tresor');
      expect(
        target.tree.entries['external']!.directKind,
        CloudDirectKind.plain,
      );
      expect(target.tree.trashedRoots.single.id, 'trash');
      expect(target.containsMetadataMessage(10), isTrue);
      expect(target.containsMetadataMessage(20), isFalse);
      expect(
        target.database.select('SELECT * FROM cloud_pending_marker'),
        hasLength(1),
      );
      expect(
        target.database.select('SELECT * FROM cloud_transfer_journal'),
        hasLength(2),
      );
    },
  );

  test(
    'resumes a pending snapshot without sending its accepted part again',
    () async {
      final directory = await Directory.systemTemp.createTemp('cloud-snapshot');
      final sodium = await LocalVault.openSodium();
      final master = TvlVaultCrypto(sodium).createMasterKey();
      final storage = _Storage(directory)..interruptNext = true;
      final service = CloudSnapshots(
        storage,
        _Storage.scope,
        sodium,
        directory: () async => directory,
      );
      CloudCatalog open() => CloudCatalog.open(
        '${directory.path}/vault.db',
        sodium: sodium,
        masterKey: master,
        installationId: Uint8List(16),
      );
      var catalog = open();
      addTearDown(() async {
        catalog.close();
        master.dispose();
        await directory.delete(recursive: true);
      });
      _apply(
        catalog,
        CloudChange(
          10,
          'initial',
          const [],
          profile: (
            value: CloudVaultProfile(name: 'Tresor', icon: 1, color: 0),
            expected: null,
          ),
        ),
      );
      await expectLater(
        service.publish(catalog, master, metadataTopicId: 1),
        throwsA(isA<StorageTransportException>()),
      );
      expect(storage.documents, hasLength(1));
      catalog.close();
      catalog = open();
      expect(
        await service.publish(catalog, master, metadataTopicId: 1),
        isNotNull,
      );
      expect(storage.documents, hasLength(2));
    },
  );

  test(
    'compaction requires two roots and the same current ciphertext',
    () async {
      final directory = await Directory.systemTemp.createTemp('cloud-snapshot');
      final sodium = await LocalVault.openSodium();
      final master = TvlVaultCrypto(sodium).createMasterKey();
      final storage = _Storage(directory);
      final service = CloudSnapshots(
        storage,
        _Storage.scope,
        sodium,
        directory: () async => directory,
      );
      CloudCatalog open() => CloudCatalog.open(
        '${directory.path}/vault.db',
        sodium: sodium,
        masterKey: master,
        installationId: Uint8List(16),
      );
      var catalog = open();
      addTearDown(() async {
        catalog.close();
        master.dispose();
        await directory.delete(recursive: true);
      });
      String operation(int id) => id.toString().padLeft(32, '0');
      final profile = CloudVaultProfile(name: 'Tresor', icon: 1, color: 0);
      for (final id in [10, 20, 30]) {
        final ciphertext = Uint8List.fromList(List.filled(73, id));
        await storage.seedMetadata(id, operation(id), ciphertext);
        _apply(
          catalog,
          CloudChange(
            id,
            operation(id),
            const [],
            profile: (value: profile, expected: id == 10 ? null : id - 10),
          ),
          digest: sodium.crypto.genericHash(message: ciphertext, outLen: 32),
        );
      }
      await service.publish(catalog, master, metadataTopicId: 1);
      expect(
        await service.compact(
          catalog,
          master,
          metadataTopicId: 1,
          keepLatest: 1,
        ),
        0,
      );
      await service.publish(catalog, master, metadataTopicId: 1);
      final changed = storage.documents.singleWhere(
        (doc) => doc.ref.messageId == 20,
      );
      await (await storage.downloadDocument(
        changed.ref,
      )).writeAsBytes(List.filled(73, 66));
      expect(
        await service.compact(
          catalog,
          master,
          metadataTopicId: 1,
          keepLatest: 1,
        ),
        1,
      );
      expect(storage.deleted.map((ref) => ref.messageId), [10]);
      expect(catalog.containsMetadataMessage(10), isTrue);
      catalog.close();
      catalog = open();
      expect(
        CloudSnapshots.isConfirmedRetired(catalog, 10, metadataTopicId: 1),
        isTrue,
      );
      expect(
        CloudSnapshots.isConfirmedRetired(catalog, 10, metadataTopicId: 2),
        isFalse,
      );
      expect(
        CloudSnapshots.isConfirmedRetired(catalog, 20, metadataTopicId: 1),
        isFalse,
      );
      catalog.database.execute(
        'UPDATE cloud_messages SET ciphertext_digest = ? WHERE message_id = ?',
        [Uint8List(32), 10],
      );
      expect(
        CloudSnapshots.isConfirmedRetired(catalog, 10, metadataTopicId: 1),
        isFalse,
      );
    },
  );
}

void _apply(CloudCatalog catalog, CloudChange change, {Uint8List? digest}) {
  catalog.transaction(() {
    catalog.tree.apply(change);
    catalog.rememberMetadataMessage(change, ciphertextDigest: digest);
  });
}

final class _Storage implements StorageTransport {
  _Storage(this._directory);

  final Directory _directory;
  final documents = <StorageDocument>[];
  final deleted = <StorageDocumentRef>[];
  var _opened = false;
  var interruptNext = false;
  static const scope = (accountId: 3, chatId: -100);
  static const _snapshot = (scope: scope, topicId: 4);
  static const _topic = StorageTopic(
    ref: _snapshot,
    name: cloudSnapshotTopicName,
    isGeneral: false,
    isClosed: false,
    isHidden: false,
    isOwned: true,
  );

  @override
  Future<StoragePage<StorageTopic, StorageTopicCursor>> listTopics(
    StorageScope scope, {
    StorageTopicCursor? cursor,
  }) async => StoragePage(_opened ? [_topic] : [], null);

  @override
  Future<StorageGroup> inspectGroup(StorageScope scope) async => StorageGroup(
    scope: scope,
    title: 'Test',
    memberCount: 1,
    autoDelete: Duration.zero,
    canSendDocuments: true,
    canCreateTopics: true,
    canManageTopics: true,
    canDeleteMessages: true,
  );

  @override
  Future<StorageTopic> createTopic(StorageScope scope, String name) async {
    _opened = true;
    return _topic;
  }

  @override
  Future<StoragePage<StorageDocument, int>> listDocuments(
    StorageTopicRef topic, {
    int? cursor,
    String? fileName,
    bool includeNonstandardNames = false,
  }) async => StoragePage(
    documents.reversed
        .where(
          (document) =>
              document.ref.topic == topic &&
              (fileName == null || document.name == fileName),
        )
        .toList(),
    null,
  );

  @override
  Future<StorageDocument> inspectDocument(
    StorageDocumentRef ref, {
    bool includeNonstandardName = false,
  }) async => documents.singleWhere((document) => document.ref == ref);

  @override
  Future<StorageSendReceipt> sendDocument(
    StorageTopicRef topic,
    File staged,
  ) async {
    final ref = (topic: topic, messageId: 100 + documents.length);
    final document = StorageDocument(
      ref: ref,
      name: staged.uri.pathSegments.last,
      size: await staged.length(),
      sentAt: DateTime.utc(2026),
    );
    await staged.copy(_path(ref));
    documents.add(document);
    if (interruptNext) {
      interruptNext = false;
      throw const StorageTransportException(
        StorageTransportProblem.outcomeUnknown,
      );
    }
    return StorageSendReceipt(
      null,
      Future.value(document),
      alreadyConfirmed: document,
    );
  }

  @override
  Future<File> downloadDocument(
    StorageDocumentRef ref, {
    bool includeNonstandardName = false,
  }) async => File(_path(ref));

  @override
  Future<void> releaseDownloadedDocument(StorageDocumentRef ref) async {}

  @override
  Future<void> deleteDocument(
    StorageDocumentRef ref, {
    required bool confirmed,
  }) async {
    if (!confirmed) throw StateError('Expected explicit confirmation');
    deleted.add(ref);
    documents.removeWhere((document) => document.ref == ref);
    await File(_path(ref)).delete();
  }

  Future<void> seedMetadata(int id, String operation, Uint8List bytes) async {
    final ref = (topic: (scope: scope, topicId: 1), messageId: id);
    await File(_path(ref)).writeAsBytes(bytes);
    documents.add(
      StorageDocument(
        ref: ref,
        name: '$operation.tvli',
        size: bytes.length,
        sentAt: DateTime.utc(2026),
      ),
    );
  }

  String _path(StorageDocumentRef ref) => '${_directory.path}/${ref.messageId}';

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
