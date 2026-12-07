import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:tevelum/services/cloud_offline_queue.dart';
import 'package:tevelum/services/cloud_tree.dart';
import 'package:tevelum/services/local_vault.dart';
import 'package:tvl_core/tvl_core.dart';

const _actionId = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
const _secondId = 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';
const _retryId = 'cccccccccccccccccccccccccccccccc';
const _folderId = 'ffffffffffffffffffffffffffffffff';
const _label = 'Vertrauliche Projektunterlagen';

CloudOfflineAction _rename({String id = _actionId, String name = _label}) =>
    CloudOfflineAction(
      id: id,
      kind: CloudOfflineKind.rename,
      entries: [_folderId],
      revisions: const {_folderId: 12},
      name: name,
    );

void main() {
  late Directory scratch;
  late CloudCatalog Function(String) open;
  final catalogs = <CloudCatalog>[];

  setUp(() async {
    scratch = await Directory.systemTemp.createTemp('cloud-offline-test-');
    final sodium = await LocalVault.openSodium();
    final master = TvlVaultCrypto(sodium).createMasterKey();
    final identity = Uint8List(16)..last = 7;
    open = (name) {
      final catalog = CloudCatalog.open(
        '${scratch.path}/$name',
        sodium: sodium,
        masterKey: master,
        installationId: identity,
      );
      catalogs.add(catalog);
      return catalog;
    };
    addTearDown(() async {
      for (final catalog in catalogs) {
        catalog.close();
      }
      catalogs.clear();
      master.dispose();
      await scratch.delete(recursive: true);
    });
  });

  test('SQLCipher persists file preparation and interrupted work', () async {
    final catalog = open('offline.db');
    final queue = CloudOfflineQueue(catalog);
    queue.enqueue(_rename());
    queue.markRunning(_actionId);
    queue.enqueue(
      CloudOfflineAction(
        id: _secondId,
        kind: CloudOfflineKind.upload,
        entries: const [],
        revisions: const {_folderId: 12},
        destinationId: _folderId,
        name: 'Disk image',
        preparedId: _secondId,
        preparedSize: 5 * 1024 * 1024 * 1024,
        fragmentBytes: 1024 * 1024 * 1024,
      ),
    );

    catalog.close();
    catalogs.remove(catalog);
    final ciphertext = await File('${scratch.path}/offline.db').readAsBytes();
    expect(latin1.decode(ciphertext), isNot(contains(_label)));
    expect(
      latin1.decode(ciphertext.take(16).toList()),
      isNot(contains('SQLite')),
    );

    final restarted = open('offline.db');
    restarted.resetMetadata();
    final resumed = CloudOfflineQueue(restarted);
    expect(resumed.pendingCount, 2);
    expect(resumed.pending().map((item) => item.id), [_actionId, _secondId]);
    expect(resumed.find(_actionId)!.state, CloudOfflineState.running);
    final upload = resumed.find(_secondId)!;
    expect(upload.preparedId, _secondId);
    expect(upload.preparedSize, 5 * 1024 * 1024 * 1024);
  });

  test('stale revisions require an explicit retry and preserve FIFO', () {
    final catalog = open('revisions.db');
    final queue = CloudOfflineQueue(catalog);
    catalog.tree.apply(
      CloudChange(12, _retryId, [
        CloudEdit.put(
          const CloudEntry(id: _folderId, name: 'Before', topicId: 5),
        ),
      ]),
    );
    queue.enqueue(_rename());
    queue.markRunning(_actionId);
    queue.enqueue(_rename());
    expect(queue.find(_actionId)!.state, CloudOfflineState.running);
    expect(
      () => queue.enqueue(_rename(name: 'Different')),
      throwsA(isA<TvlException>()),
    );
    queue.enqueue(_rename(id: _secondId));
    expect(queue.find(_actionId)!.matches(catalog.tree), isTrue);

    catalog.tree.apply(
      CloudChange(42, _secondId, [
        CloudEdit.put(
          const CloudEntry(
            id: _folderId,
            name: 'Changed elsewhere',
            topicId: 5,
          ),
          expected: 12,
        ),
      ]),
    );
    expect(queue.find(_actionId)!.matches(catalog.tree), isFalse);
    queue.markConflict(_actionId);
    expect(queue.pending().map((item) => item.id), [_secondId]);
    expect(queue.conflicts().single.id, _actionId);

    final retried = queue.retry(
      _actionId,
      revisions: const {_folderId: 42},
      replacementId: _retryId,
    );
    expect(retried.matches(catalog.tree), isTrue);
    expect(queue.pending().map((item) => item.id), [_retryId, _secondId]);
    expect(queue.find(_actionId), isNull);
    queue.remove(_retryId);
    expect(queue.pendingCount, 1);
    expect(queue.conflictCount, 0);
  });

  test(
    'catalog replacement carries in-flight work without dropping source',
    () {
      final source = CloudOfflineQueue(open('old.db'));
      final target = CloudOfflineQueue(open('replacement.db'));
      source.enqueue(_rename());
      source.markRunning(_actionId);
      source.enqueue(_rename(id: _secondId));
      source.markConflict(_secondId);
      source.copyTo(target);
      source.copyTo(target);
      expect(target.find(_actionId)!.state, CloudOfflineState.running);
      expect(target.find(_secondId)!.state, CloudOfflineState.conflict);
      expect(target.conflictCount, 1);
      target.remove(_actionId);
      expect(source.find(_actionId), isNotNull);
    },
  );

  test('requires all selected and destination revisions', () {
    expect(
      () => CloudOfflineAction(
        id: _actionId,
        kind: CloudOfflineKind.move,
        entries: const [_folderId],
        revisions: const {_folderId: 12},
        destinationId: _secondId,
      ),
      throwsFormatException,
    );
  });
}
