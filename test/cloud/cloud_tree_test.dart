import 'package:flutter_test/flutter_test.dart';
import 'package:tevelum/services/cloud_tree.dart';

CloudEntry folder(String id, String name, {String? parent, int? topic}) =>
    CloudEntry(id: id, parentId: parent, name: name, topicId: topic);

void main() {
  test('replays nested folders and renames with stable IDs', () {
    final tree = CloudTree.replay([
      CloudChange(30, 'rename', [
        CloudEdit.put(folder('nested', 'Reisen', parent: 'root'), expected: 20),
      ]),
      CloudChange(20, 'nested', [
        CloudEdit.put(folder('nested', 'Fotos', parent: 'root')),
      ]),
      CloudChange(10, 'root', [
        CloudEdit.put(folder('root', 'Bilder', topic: 5)),
      ]),
    ]);

    expect(tree.childrenOf('root').single.name, 'Reisen');
    expect(tree.breadcrumbs('nested').map((entry) => entry.id), [
      'root',
      'nested',
    ]);
    expect(tree.conflicts, isEmpty);
  });

  test('concurrent moves cannot introduce cycles or partially apply', () {
    final tree = CloudTree.replay([
      CloudChange(10, 'root', [
        CloudEdit.put(folder('root', 'Bilder', topic: 5)),
        CloudEdit.put(folder('a', 'A', parent: 'root')),
        CloudEdit.put(folder('b', 'B', parent: 'root')),
      ]),
      CloudChange(20, 'move-a', [
        CloudEdit.put(folder('a', 'A', parent: 'b'), expected: 10),
      ]),
      CloudChange(30, 'move-b', [
        CloudEdit.put(folder('b', 'B', parent: 'a'), expected: 10),
        CloudEdit.put(folder('c', 'C', parent: 'root')),
      ]),
    ]);

    expect(tree.entries['b']!.parentId, 'root');
    expect(tree.entries['c'], isNull);
    expect(tree.conflicts, ['move-b']);
  });

  test('retries are idempotent and stale writes preserve accepted edits', () {
    const operation = 'rename';
    final tree = CloudTree.replay([
      CloudChange(10, 'root', [
        CloudEdit.put(folder('root', 'Bilder', topic: 5)),
      ]),
      CloudChange(20, operation, [
        CloudEdit.put(folder('root', 'Fotos', topic: 5), expected: 10),
      ]),
      CloudChange(30, operation, [
        CloudEdit.put(folder('root', 'Fotos', topic: 5), expected: 10),
      ]),
      CloudChange(40, 'stale-delete', [
        const CloudEdit.remove('root', expected: 10),
      ]),
    ]);

    expect(tree.entries['root']!.name, 'Fotos');
    expect(tree.conflicts, ['stale-delete']);
  });

  test('deletion cannot orphan concurrent children or reuse a deleted ID', () {
    final tree = CloudTree.replay([
      CloudChange(10, 'root', [
        CloudEdit.put(folder('root', 'Bilder', topic: 5)),
      ]),
      CloudChange(20, 'child', [
        CloudEdit.put(folder('child', 'Fotos', parent: 'root')),
      ]),
      CloudChange(30, 'orphan', [const CloudEdit.remove('root', expected: 10)]),
      CloudChange(40, 'delete', [
        const CloudEdit.remove('root', expected: 10),
        const CloudEdit.remove('child', expected: 20),
      ]),
      CloudChange(50, 'reuse', [
        CloudEdit.put(folder('root', 'Neuer Ordner', topic: 5)),
      ]),
    ]);

    expect(tree.entries, isEmpty);
    expect(tree.conflicts, ['orphan', 'reuse']);
  });
}
