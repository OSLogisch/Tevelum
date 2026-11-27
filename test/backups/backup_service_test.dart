import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:sodium/sodium.dart';
import 'package:tevelum/services/backup_service.dart';
import 'package:tevelum/services/backup_snapshot.dart';
import 'package:tvl_core/tvl_core.dart';

final _vault = '0' * 32;
final _device = '1' * 32;
const _chat = '-1001001001001';

Future<Uint8List> _bytes(Stream<List<int>> source) async {
  final output = BytesBuilder(copy: false);
  await for (final chunk in source) {
    output.add(chunk);
  }
  return output.takeBytes();
}

class _Catalog implements BackupCatalog {
  var revision = 1;
  int? saved;
  String? baseline;
  var folders = [_folder('Local')];

  @override
  Future<BackupTreeRevision> readTree() async => BackupTreeRevision(
    revision: revision,
    savedRevision: saved,
    remoteBaselineId: baseline,
    folders: folders,
    topics: [],
  );

  @override
  Future<bool> markSavedIfCurrent(int expected, String snapshotId) async {
    if (expected != revision) return false;
    saved = expected;
    baseline = snapshotId;
    return true;
  }

  @override
  Future<bool> restoreIfCurrent(int expected, BackupSnapshot snapshot) async {
    if (expected != revision) return false;
    folders = snapshot.folders;
    saved = ++revision;
    baseline = snapshot.id;
    return true;
  }

  void change(String name) {
    folders = [_folder(name)];
    revision++;
  }

  static BackupFolder _folder(String name) =>
      BackupFolder(id: '2' * 32, parent: null, name: name, order: 0);
}

class _Transport implements BackupTransport {
  final documents = <BackupDocument>[];
  final bodies = <String, Uint8List>{};
  void Function()? afterSend;
  var corruptNext = false;

  BackupDocument add(String name, Uint8List bytes) {
    final id = (documents.length + 1).toString();
    final document = BackupDocument(id: id, name: name);
    documents.insert(0, document);
    bodies[id] = bytes;
    return document;
  }

  @override
  Stream<BackupDocument> listNewestFirst() => Stream.fromIterable(documents);

  @override
  Stream<List<int>> open(BackupDocument document) =>
      Stream.value(bodies[document.id]!);

  @override
  Future<BackupDocument> sendConfirmed(
    String name,
    Stream<List<int>> ciphertext,
  ) async {
    final bytes = await _bytes(ciphertext);
    if (corruptNext) {
      corruptNext = false;
      bytes[bytes.length - 1] ^= 1;
    }
    final document = add(name, bytes);
    afterSend?.call();
    return document;
  }
}

class _Copies implements BackupLocalCopies {
  final published = <String, Uint8List>{};
  var corruptNext = false;
  void Function()? afterWrite;

  @override
  Future<BackupReader> writeAtomically(
    String filename,
    Stream<List<int>> ciphertext,
  ) async {
    final bytes = await _bytes(ciphertext);
    if (corruptNext) {
      corruptNext = false;
      bytes[bytes.length - 1] ^= 1;
    }
    published[filename] = bytes;
    afterWrite?.call();
    return () => Stream.value(published[filename]!);
  }
}

Matcher _error(BackupActionError code) => throwsA(
  isA<BackupActionException>().having((error) => error.code, 'code', code),
);

void main() {
  late Sodium sodium;
  late TvlCodec codec;
  late SecureKey masterKey;
  late _Catalog catalog;
  late _Transport transport;
  late _Copies copies;

  BackupService service(_Catalog local) => BackupService(
    catalog: local,
    transport: transport,
    localCopies: copies,
    sodium: sodium,
    codec: codec,
    masterKey: masterKey,
    vault: _vault,
    chat: _chat,
    device: _device,
  );

  setUpAll(() async {
    final library = DynamicLibrary.open(
      Platform.environment['TEVELUM_SODIUM_LIBRARY'] ?? 'libsodium.so.23',
    );
    sodium = await SodiumInit.init(() => library);
    codec = TvlCodec(sodium, library);
  });

  setUp(() {
    masterKey = sodium.secureRandom(32);
    catalog = _Catalog();
    transport = _Transport();
    copies = _Copies();
  });

  tearDown(() => masterKey.dispose());

  test(
    'save marks only the revision read before remote confirmation',
    () async {
      final backup = service(catalog);
      transport.afterSend = () => catalog.change('New edits');
      final result = await backup.save();

      expect(result.markedClean, isFalse);
      expect(result.snapshot.folders.single.name, 'Local');
      expect(catalog.folders.single.name, 'New edits');
      expect(catalog.saved, isNull);

      transport.afterSend = null;
      final retried = await backup.save(acceptedHeads: {result.snapshot.id});
      expect(retried.markedClean, isTrue);
      expect(retried.snapshot.parents, [result.snapshot.id]);
      expect(retried.snapshot.generation, 2);
      expect(catalog.saved, catalog.revision);
    },
  );

  test('confirmed remote document must re-open and authenticate', () async {
    final backup = service(catalog);
    transport.corruptNext = true;
    await expectLater(
      backup.save(),
      _error(BackupActionError.verificationFailed),
    );
    expect(catalog.saved, isNull);
    expect(catalog.baseline, isNull);
    final history = await backup.history();
    expect(history.skipped, 1);
    expect(history.versions, isEmpty);
  });

  test('save rejects changed heads and permits an explicit merge', () async {
    final first = service(catalog);
    final root = (await first.save()).snapshot;
    final otherCatalog = _Catalog()
      ..baseline = root.id
      ..change('Other device');
    final other = service(otherCatalog);
    final branch = (await other.save()).snapshot;
    await expectLater(
      first.save(acceptedHeads: {root.id}),
      _error(BackupActionError.remoteConflict),
    );

    // Independent writer appended a separate root between reads.
    final independent = _Catalog()..change('Independent');
    final isolated = _Transport();
    final independentService = BackupService(
      catalog: independent,
      transport: isolated,
      localCopies: copies,
      sodium: sodium,
      codec: codec,
      masterKey: masterKey,
      vault: _vault,
      chat: _chat,
      device: _device,
    );
    final fork = (await independentService.save()).snapshot;
    final forkDoc = isolated.documents.single;
    transport.add(forkDoc.name, isolated.bodies[forkDoc.id]!);
    await expectLater(
      first.load(confirmedDirtyRevision: catalog.revision),
      _error(BackupActionError.remoteConflict),
    );
    final merged = (await first.save(
      acceptedHeads: {branch.id, fork.id},
    )).snapshot;
    expect(merged.parents.toSet(), {branch.id, fork.id});
    expect(merged.generation, 3);
    expect((await first.history()).graph.heads.single.id, merged.id);
  });

  test(
    'load skips corrupt newer data and verifies a local copy first',
    () async {
      final backup = service(catalog);
      final saved = (await backup.save()).snapshot;
      transport.add('unknown.tvlb', Uint8List(1));
      catalog.change('Unsaved edits');

      await expectLater(backup.load(), _error(BackupActionError.dirtyTree));
      expect(copies.published, isEmpty);
      copies.corruptNext = true;
      await expectLater(
        backup.load(confirmedDirtyRevision: catalog.revision),
        _error(BackupActionError.verificationFailed),
      );
      expect(catalog.folders.single.name, 'Unsaved edits');

      final loaded = await backup.load(
        confirmedDirtyRevision: catalog.revision,
      );
      expect(loaded.snapshot.id, saved.id);
      expect(loaded.skipped, 1);
      expect(catalog.folders.single.name, 'Local');
      expect(copies.published, hasLength(2));
      final precaution = copies.published.values.last;
      TvlHeader? header;
      final plaintext = await _bytes(
        codec.decode(
          Stream.value(precaution),
          masterKey: masterKey,
          onAuthenticatedHeader: (value) => header = value,
        ),
      );
      final localSnapshot = BackupSnapshot.decode(
        plaintext,
        header!,
        expectedVault: _vault,
        expectedChat: _chat,
      );
      expect(localSnapshot.folders.single.name, 'Unsaved edits');
    },
  );

  test(
    'restore CAS preserves edits made after precaution was written',
    () async {
      final backup = service(catalog);
      await backup.save();
      catalog.change('Pending');
      copies.afterWrite = () => catalog.change('Concurrent edit');

      await expectLater(
        backup.load(confirmedDirtyRevision: catalog.revision),
        _error(BackupActionError.localRevisionChanged),
      );
      expect(catalog.folders.single.name, 'Concurrent edit');
      expect(copies.published, hasLength(1));
    },
  );
}
