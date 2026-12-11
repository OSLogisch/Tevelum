import 'package:flutter_test/flutter_test.dart';
import 'package:tevelum/services/cloud_file_operations.dart';
import 'package:tevelum/services/cloud_tree.dart';
import 'package:tvl_core/tvl_core.dart';

CloudFile _payload(int topic, int message) => (
  topicId: topic,
  manifestMessageId: message,
  thumbnailMessageId: null,
  size: 250,
  mimeType: 'image/png',
  addedAt: DateTime.utc(2026, 11, 3),
);

CloudTree _tree() => CloudTree.replay([
  CloudChange(1, 'fixture', [
    CloudEdit.put(const CloudEntry(id: 'in', name: 'Eingang', topicId: 11)),
    CloudEdit.put(const CloudEntry(id: 'out', name: 'Ausgang', topicId: 12)),
    CloudEdit.put(const CloudEntry(id: 'a', name: 'Ordner A', parentId: 'in')),
    CloudEdit.put(const CloudEntry(id: 'b', name: 'Ordner B', parentId: 'in')),
    CloudEdit.put(
      CloudEntry(
        id: 'one',
        name: 'eins',
        parentId: 'a',
        file: _payload(11, 30),
      ),
    ),
    CloudEdit.put(
      CloudEntry(
        id: 'two',
        name: 'zwei',
        parentId: 'a',
        file: _payload(11, 30),
      ),
    ),
    CloudEdit.put(
      CloudEntry(
        id: 'direct',
        name: 'Original',
        parentId: 'a',
        file: _payload(11, 31),
        directKind: CloudDirectKind.plain,
      ),
    ),
  ]),
]);

void main() {
  test('same-topic moves keep IDs and Telegram payloads', () async {
    final tree = _tree();
    final result = await CloudFileOperations(tree).relocate(
      ['a', 'one'],
      copy: false,
      parentId: 'b',
      newId: () => throw StateError('Unexpected id allocation'),
      createTopic: (_) async => throw StateError('Unexpected topic creation'),
      transfer: (_, __, ___) async => throw StateError('Unexpected transfer'),
    );
    expect(result.ids, ['a']);
    expect(result.edits.single.expected, 1);
    expect(result.edits.single.entry!.parentId, 'b');
    tree.apply(CloudChange(2, 'move', result.edits));
    expect(tree.breadcrumbs('one').map((entry) => entry.id), [
      'in',
      'b',
      'a',
      'one',
    ]);
    expect(tree.entries['one']!.file, _payload(11, 30));
  });

  test(
    'cross-topic copy verifies shared payload once and leaves direct originals',
    () async {
      final tree = _tree();
      final operations = CloudFileOperations(tree);
      var lastId = 0;
      var transfers = 0;
      final result = await operations.relocate(
        ['a', 'one'],
        copy: true,
        parentId: 'out',
        newId: () => 'copy-${++lastId}',
        createTopic: (_) async => throw StateError('Unexpected topic creation'),
        transfer: (entry, topic, _) async {
          transfers++;
          expect(entry.id, 'one');
          expect(topic, 12);
          return _payload(topic, 40);
        },
      );
      expect(transfers, 1);
      expect(result.ids, ['copy-1']);
      expect(result.edits, hasLength(4));
      expect(tree.childrenOf('out'), isEmpty);
      tree.apply(CloudChange(2, 'copy', result.edits));
      final copies = tree.childrenOf('copy-1').toList();
      expect(
        copies.map((entry) => entry.name),
        unorderedEquals(['eins', 'zwei', 'Original']),
      );
      expect(
        copies
            .where((entry) => entry.directKind == null)
            .map((entry) => entry.file),
        [_payload(12, 40), _payload(12, 40)],
      );
      expect(
        copies.singleWhere((entry) => entry.directKind != null).file,
        _payload(11, 31),
      );
      expect(tree.entries['one']!.file, _payload(11, 30));
    },
  );

  test('failed transfer leaves the selected source tree untouched', () async {
    final tree = _tree();
    await expectLater(
      CloudFileOperations(tree).relocate(
        ['a'],
        copy: false,
        parentId: 'out',
        newId: () => throw StateError('Unexpected id allocation'),
        createTopic: (_) async => throw StateError('Unexpected topic creation'),
        transfer: (_, __, ___) async => throw StateError('Unverified transfer'),
      ),
      throwsStateError,
    );
    expect(tree.entries['a']!.parentId, 'in');
    expect(tree.childrenOf('out'), isEmpty);
    expect(tree.lastMessageId, 1);
  });

  test(
    'trash restores original paths and excludes direct and shared purge candidates',
    () {
      final tree = _tree();
      final operations = CloudFileOperations(tree);
      tree.apply(
        CloudChange(
          2,
          'trash-shared',
          operations.trash(['one', 'direct'], restoring: false),
        ),
      );
      expect(
        tree.trashedRoots.map((entry) => entry.id),
        unorderedEquals(['one', 'direct']),
      );
      expect(operations.purge(['one', 'direct']).payloads, isEmpty);
      tree.apply(
        CloudChange(
          3,
          'restore',
          operations.trash(['one', 'direct'], restoring: true),
        ),
      );
      expect(tree.entries['one']!.parentId, 'a');
      expect(tree.isVisible('one'), isTrue);
      tree.apply(
        CloudChange(
          4,
          'trash-folder',
          operations.trash(['in', 'a'], restoring: false),
        ),
      );
      expect(tree.trashedRoots.map((entry) => entry.id), ['in']);
      expect(tree.isVisible('one'), isFalse);
      final purge = operations.purge(['in']);
      expect(purge.payloads, [_payload(11, 30)]);
      expect(
        purge.edits.map((edit) => edit.id),
        unorderedEquals(['in', 'a', 'b', 'one', 'two', 'direct']),
      );
      tree.apply(CloudChange(5, 'purge', purge.edits));
      expect(tree.entries.keys, ['out']);
      expect(tree.hasEntryHistory('in'), isTrue);
    },
  );

  test('rejects a destination inside the selection before dispatch', () async {
    final tree = _tree();
    await expectLater(
      CloudFileOperations(tree).relocate(
        ['in'],
        copy: true,
        parentId: 'a',
        newId: () => throw StateError('Unexpected id allocation'),
        createTopic: (_) async => throw StateError('Unexpected topic creation'),
        transfer: (_, __, ___) async => throw StateError('Unexpected transfer'),
      ),
      throwsA(isA<TvlException>()),
    );
  });
}
