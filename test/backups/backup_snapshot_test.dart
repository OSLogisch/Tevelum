import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:tevelum/services/backup_snapshot.dart';
import 'package:tvl_core/tvl_core.dart';

String _id(int value) => value.toRadixString(16).padLeft(32, '0');
const _chat = '-1001001001001';

BackupSnapshot _snapshot(
  int number, {
  int generation = 1,
  List<int> parents = const [],
  List<BackupFolder> folders = const [],
  List<BackupTopic> topics = const [],
  List<BackupTrashEntry> trash = const [],
  String chat = _chat,
}) => BackupSnapshot(
  id: _id(number),
  vault: _id(100),
  device: _id(101),
  chat: chat,
  created: DateTime.utc(2026, 11, 26),
  generation: generation,
  parents: parents.map(_id).toList(),
  folders: folders,
  topics: topics,
  trash: trash,
);

BackupFolder _folder(int value, [int? parent]) => BackupFolder(
  id: _id(value),
  parent: parent == null ? null : _id(parent),
  name: 'Folder ü $value',
  order: 0,
);

TvlHeader _header(int number) => TvlHeader(
  kind: TvlKind.backup,
  objectId: Uint8List(16)..[15] = number,
  fragmentNumber: 0,
  streamHeader: Uint8List(24),
);

BackupSnapshot _decode(Uint8List bytes, {int id = 1}) => BackupSnapshot.decode(
  bytes,
  _header(id),
  expectedVault: _id(100),
  expectedChat: _chat,
);

Matcher _error(TvlErrorCode code) =>
    throwsA(isA<TvlException>().having((error) => error.code, 'code', code));

BackupGraph _graph(List<BackupSnapshot> snapshots) =>
    BackupGraph(snapshots, vault: _id(100), chat: _chat);

void main() {
  test('round-trips trash fields and merges revisions', () {
    BackupTrashEntry entry(int revision, bool trashed, int operation) =>
        BackupTrashEntry(
          fileId: _id(9),
          originalFolder: _id(8),
          deletedAt: DateTime.utc(2026, 12, 1),
          revision: revision,
          operationId: _id(operation),
          trashed: trashed,
        );
    final deletion = entry(1, true, 1);
    final restore = entry(2, false, 3);
    final concurrentDelete = entry(2, true, 2);
    final encoded = _snapshot(1, trash: [deletion]).encode();
    final decoded = _decode(encoded);
    expect(decoded.trash.single.toJson(), deletion.toJson());
    expect(decoded.encode(), encoded);
    expect(BackupTrashEntry.merge([restore, deletion]).single, same(restore));
    expect(
      BackupTrashEntry.merge([restore, concurrentDelete]).single,
      same(concurrentDelete),
    );
    expect(
      BackupTrashEntry.merge([concurrentDelete, restore]).single,
      same(concurrentDelete),
    );
    expect(
      () => _snapshot(1, trash: [deletion, restore]),
      _error(TvlErrorCode.invalidFormat),
    );
  });

  test(
    'round-trips independent snapshot and preserves orphan topic reference',
    () {
      final snapshot = _snapshot(
        1,
        folders: [_folder(12, 11), _folder(11)],
        topics: [BackupTopic(topic: '12345', parent: _id(12), order: 8)],
      );
      final decoded = _decode(snapshot.encode());
      expect(decoded.id, _id(1));
      expect(decoded.chat, _chat);
      expect(decoded.folders[0].parent, _id(11));
      expect(decoded.folders[1].name, 'Folder ü 11');
      expect(decoded.topics.single.topic, '12345');
      expect(decoded.encode(), snapshot.encode());
    },
  );

  test(
    'rejects duplicate escaped keys, extra fields and incorrect context',
    () {
      final original = utf8.decode(_snapshot(1).encode());
      expect(
        () => _decode(
          utf8.encode(
            original.replaceFirst(
              '{"version":1,',
              r'{"version":1,"v\u0065rsion":1,',
            ),
          ),
        ),
        _error(TvlErrorCode.invalidFormat),
      );
      expect(
        () => _decode(
          utf8.encode(
            original.replaceFirst(
              '{"version":1,',
              '{"version":1,"unknown":false,',
            ),
          ),
        ),
        _error(TvlErrorCode.invalidFormat),
      );
      expect(
        () => _decode(utf8.encode(original), id: 2),
        _error(TvlErrorCode.conflict),
      );
      expect(
        () => _decode(_snapshot(1, chat: '-10023').encode()),
        _error(TvlErrorCode.conflict),
      );
    },
  );

  test('rejects cycles, missing folders and excessive tree depth', () {
    expect(
      () => _snapshot(1, folders: [_folder(2, 3), _folder(3, 2)]),
      _error(TvlErrorCode.invalidFormat),
    );
    expect(
      () => _snapshot(1, folders: [_folder(2, 3)]),
      _error(TvlErrorCode.invalidFormat),
    );
    final chain = List.generate(
      BackupSnapshot.maxDepth,
      (index) => _folder(index + 10, index == 0 ? null : index + 9),
    ).reversed.toList();
    expect(_snapshot(1, folders: chain).folders, hasLength(256));
    expect(
      () => _snapshot(1, folders: [...chain, _folder(266, 265)]),
      _error(TvlErrorCode.limitExceeded),
    );
    expect(
      () => _snapshot(
        1,
        folders: chain,
        topics: [BackupTopic(topic: '19', parent: _id(265), order: 0)],
      ),
      _error(TvlErrorCode.limitExceeded),
    );
  });

  test('bounds entry arrays before constructing snapshot rows', () {
    final source =
        jsonDecode(utf8.decode(_snapshot(1).encode())) as Map<String, Object?>;
    source['folders'] = List<Object?>.filled(
      BackupSnapshot.maxTreeEntries + 1,
      null,
    );
    expect(
      () => _decode(utf8.encode(jsonEncode(source))),
      _error(TvlErrorCode.limitExceeded),
    );
    expect(
      () => _snapshot(
        1,
        folders: List<BackupFolder>.filled(
          BackupSnapshot.maxTreeEntries,
          _folder(2),
        ),
        topics: [const BackupTopic(topic: '1', parent: null, order: 0)],
      ),
      _error(TvlErrorCode.limitExceeded),
    );
  });

  test('validates folder names and canonical numeric fields', () {
    final scalarName = List.filled(255, '🪻').join();
    expect(
      _snapshot(
        1,
        folders: [
          BackupFolder(id: _id(3), parent: null, name: scalarName, order: 0),
        ],
      ).folders.single.name.runes.length,
      255,
    );
    expect(
      () => _snapshot(
        1,
        folders: [
          BackupFolder(
            id: _id(3),
            parent: null,
            name: '${scalarName}!',
            order: 0,
          ),
        ],
      ),
      _error(TvlErrorCode.invalidFormat),
    );
    expect(
      () => _snapshot(
        1,
        topics: [const BackupTopic(topic: '01', parent: null, order: 0)],
      ),
      _error(TvlErrorCode.invalidFormat),
    );
  });

  test('concurrent snapshots remain separate heads until joint successor', () {
    final first = _snapshot(1);
    final second = _snapshot(2, generation: 2, parents: [1]);
    final third = _snapshot(3, generation: 2, parents: [1]);
    final conflict = _graph([third, first, second]);
    expect(conflict.hasConflict, isTrue);
    expect(conflict.heads.map((item) => item.id), [_id(2), _id(3)]);

    final merged = _snapshot(4, generation: 3, parents: [2, 3]);
    final resolved = _graph([first, second, third, merged]);
    expect(resolved.hasConflict, isFalse);
    expect(resolved.heads.single.id, _id(4));
    expect(resolved.missingParents, isEmpty);
  });

  test('keeps partial histories usable and rejects impossible generations', () {
    final first = _snapshot(1);
    final partial = _snapshot(3, generation: 3, parents: [1, 2]);
    expect(_graph([first, partial]).missingParents, {_id(2)});
    expect(_graph([first, partial]).heads.single.id, _id(3));
    expect(
      () => _graph([
        first,
        _snapshot(3, generation: 3, parents: [1]),
      ]),
      _error(TvlErrorCode.conflict),
    );
    expect(() => _graph([first, first]), _error(TvlErrorCode.conflict));
    expect(
      () => _snapshot(3, generation: 2, parents: [1, 1]),
      _error(TvlErrorCode.conflict),
    );
  });
}
