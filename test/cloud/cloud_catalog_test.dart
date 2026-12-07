import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:tevelum/services/cloud_tree.dart';
import 'package:tevelum/services/local_vault.dart';
import 'package:tvl_core/tvl_core.dart';

CloudEntry _file(
  String id,
  String name, {
  String parent = 'root',
  int size = 4,
  int manifest = 20,
}) => CloudEntry(
  id: id,
  name: name,
  parentId: parent,
  file: (
    topicId: 2,
    manifestMessageId: manifest,
    thumbnailMessageId: null,
    size: size,
    mimeType: 'image/jpeg',
    addedAt: DateTime.utc(2026, 12, 6),
  ),
);

void _apply(CloudCatalog catalog, CloudChange change) {
  catalog.transaction(() {
    catalog.tree.apply(change);
    catalog.rememberMetadataMessage(change);
  });
}

void main() {
  test('refuses retirement while another placement references the payload', () {
    final tree = CloudTree();
    tree.apply(
      CloudChange(10, 'create', [
        CloudEdit.put(const CloudEntry(id: 'root', name: 'Ordner', topicId: 2)),
        CloudEdit.put(_file('one', 'Eins')),
        CloudEdit.put(_file('two', 'Zwei')),
      ]),
    );
    const ref = (topicId: 2, manifestMessageId: 20);
    const retirement = (topicId: 2, manifestMessageId: 20, direct: false);
    tree.apply(
      CloudChange(
        20,
        'shared',
        [const CloudEdit.remove('one', expected: 10)],
        retiredPayloads: [retirement],
      ),
    );
    expect(tree.hasConflict('shared'), isTrue);
    expect(
      tree.referencingPayload(_file('unused', 'Unused').file!),
      hasLength(2),
    );
    expect(tree.isPayloadRetired(ref), isFalse);

    tree.apply(
      CloudChange(
        30,
        'purge',
        [
          const CloudEdit.remove('one', expected: 10),
          const CloudEdit.remove('two', expected: 10),
        ],
        retiredPayloads: [retirement],
      ),
    );
    expect(tree.hasConflict('purge'), isFalse);
    expect(tree.isPayloadRetired(ref), isTrue);

    tree.apply(
      CloudChange(40, 'copy-later', [CloudEdit.put(_file('three', 'Drei'))]),
    );
    expect(tree.hasConflict('copy-later'), isTrue);
    expect(tree.entries['three'], isNull);
  });

  test(
    'encrypted projection, recovery markers and optimistic revision survive restart',
    () async {
      final sodium = await LocalVault.openSodium();
      final master = TvlVaultCrypto(sodium).createMasterKey();
      final otherKey = TvlVaultCrypto(sodium).createMasterKey();
      final scratch = await Directory.systemTemp.createTemp('cloud-catalog');
      final path = '${scratch.path}/index.sqlite';
      final installation = Uint8List(16)..last = 7;
      CloudCatalog open() => CloudCatalog.open(
        path,
        sodium: sodium,
        masterKey: master,
        installationId: installation,
      );
      var catalog = open();
      addTearDown(() async {
        catalog.close();
        master.dispose();
        otherKey.dispose();
        await scratch.delete(recursive: true);
      });

      final profile = CloudVaultProfile(name: 'Cloud', icon: 0, color: 0);
      _apply(
        catalog,
        CloudChange(
          11,
          'initial',
          [
            CloudEdit.put(
              const CloudEntry(id: 'root', name: 'Privat', topicId: 2),
            ),
            CloudEdit.put(_file('original', 'Vertrauliches Foto')),
          ],
          profile: (value: profile, expected: null),
        ),
      );
      _apply(
        catalog,
        CloudChange(20, 'conflict', [
          CloudEdit.put(_file('original', 'Staler Name'), expected: 9),
        ]),
      );
      expect(catalog.tree.revisionOf('original'), 11);
      expect(catalog.missingMetadataDependencies, [9]);
      expect(catalog.metadataIdsBetween(11, 20), [11]);
      expect(catalog.containsMetadataMessage(20), isTrue);
      catalog.validateSnapshot();

      catalog.close();
      expect(
        latin1.decode(await File(path).readAsBytes()),
        isNot(contains('Vertrauliches Foto')),
      );
      expect(
        () => CloudCatalog.open(
          path,
          sodium: sodium,
          masterKey: otherKey,
          installationId: installation,
        ),
        throwsA(isA<Exception>()),
      );

      catalog = open();
      expect(catalog.tree.entries['original']!.name, 'Vertrauliches Foto');
      expect(catalog.tree.lastMessageId, 20);
      expect(catalog.tree.hasConflict('conflict'), isTrue);
      expect(catalog.tree.profile!.name, 'Cloud');
      expect(catalog.lastAuthenticatedProfile!.name, 'Cloud');

      expect(
        () => catalog.transaction(() {
          catalog.resetMetadata();
          throw StateError('simulated failure');
        }),
        throwsStateError,
      );
      expect(catalog.tree.entries['original'], isNotNull);
      expect(catalog.metadataMessageIds, [11, 20]);

      final reader = catalog.openSnapshotReader(
        sodium: sodium,
        masterKey: master,
      );
      addTearDown(reader.dispose);
      reader.execute('BEGIN');
      expect(
        reader
            .select('SELECT last_message_id FROM cloud_state')
            .single['last_message_id'],
        20,
      );
      _apply(
        catalog,
        CloudChange(
          21,
          'repair',
          const [],
          profile: (value: profile, expected: 11),
          recovered: true,
        ),
      );
      expect(
        reader
            .select('SELECT last_message_id FROM cloud_state')
            .single['last_message_id'],
        20,
      );
      reader.execute('COMMIT');
      expect(catalog.missingMetadataDependencies, isEmpty);
      expect(catalog.tree.lastMessageId, 21);
    },
  );

  test(
    'indexed paging, visibility and shared payloads at 100,005 entries',
    () async {
      final sodium = await LocalVault.openSodium();
      final master = TvlVaultCrypto(sodium).createMasterKey();
      final scratch = await Directory.systemTemp.createTemp(
        'cloud-catalog-scale',
      );
      final catalog = CloudCatalog.open(
        '${scratch.path}/index.sqlite',
        sodium: sodium,
        masterKey: master,
        installationId: Uint8List(16),
      );
      addTearDown(() async {
        catalog.close();
        master.dispose();
        await scratch.delete(recursive: true);
      });

      _apply(
        catalog,
        CloudChange(
          1,
          'initial',
          [
            CloudEdit.put(
              const CloudEntry(id: 'root', name: 'Ordner', topicId: 2),
            ),
            CloudEdit.put(
              const CloudEntry(
                id: 'trash',
                name: 'Trash',
                parentId: 'root',
                trashed: true,
              ),
            ),
            CloudEdit.put(
              _file('hidden-file', 'Gleicher Name', parent: 'trash'),
            ),
            CloudEdit.put(
              const CloudEntry(id: 'other', name: 'Extern', topicId: 15),
            ),
            CloudEdit.put(
              _file('unavailable-file', 'Gleicher Name', parent: 'other'),
            ),
          ],
          profile: (
            value: CloudVaultProfile(name: 'Cloud', icon: 0, color: 0),
            expected: null,
          ),
        ),
      );
      catalog.tree.setTopicAvailable(15, false);

      // Bulk-insert synthetic files through the same reducer and revisions used
      // by remote changes, without retaining the full corpus in Dart.
      catalog.transaction(() {
        for (var batch = 0; batch < 100; batch++) {
          final first = batch * 1000;
          _apply(
            catalog,
            CloudChange(batch + 2, 'files-$batch', [
              for (var index = first; index < first + 1000; index++)
                CloudEdit.put(
                  _file(
                    'img-${index.toString().padLeft(6, '0')}',
                    index == 99999 ? 'Seltener Treffer' : 'Gleicher Name',
                    size: index,
                    manifest: index == 0 ? 20 : 1000 + index,
                  ),
                ),
            ]),
          );
        }
      });

      expect(catalog.tree.entries, hasLength(100005));
      expect(catalog.tree.trashedRoots.single.id, 'trash');
      expect(catalog.tree.isVisible('hidden-file'), isFalse);
      expect(catalog.tree.isVisible('unavailable-file'), isFalse);
      expect(
        catalog.tree.page(query: 'seltener').items.single.id,
        'img-099999',
      );
      expect(
        catalog.tree.page(parentId: 'root', query: 'treffer').items.single.id,
        'img-099999',
      );
      expect(
        catalog.tree.page(parentId: 'other', query: 'gleicher').items,
        isEmpty,
      );
      final first = catalog.tree.page(
        parentId: 'root',
        order: CloudEntryOrder.size,
      );
      final second = catalog.tree.page(
        parentId: 'root',
        order: CloudEntryOrder.size,
        after: first.next,
      );
      expect(first.items.first.id, 'img-099999');
      expect(first.items.last.id, 'img-099940');
      expect(second.items.first.id, 'img-099939');
      expect(catalog.tree.page(trashOnly: true).items.single.id, 'trash');
      expect(catalog.tree.folderTotals('root').files, 100000);
      final references = catalog.tree.referencingPayload(
        _file('id', 'Name').file!,
      );
      expect(references.map((entry) => entry.id), [
        'hidden-file',
        'img-000000',
        'unavailable-file',
      ]);
      final firstMedia = catalog.tree.page(
        parentId: 'root',
        order: CloudEntryOrder.newest,
        mediaOnly: true,
      );
      expect(firstMedia.items.first.id, 'img-000000');
      expect(
        catalog.tree
            .page(
              parentId: 'root',
              order: CloudEntryOrder.newest,
              mediaOnly: true,
              after: firstMedia.next,
            )
            .items
            .first
            .id,
        'img-000060',
      );
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
