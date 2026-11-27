import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:tevelum/adapters/telegram/tdlib_backup_transport.dart';
import 'package:tevelum/services/backup_service.dart';
import 'package:tevelum/services/storage_transport.dart';
import 'package:tvl_core/tvl_core.dart';

const _topic = (scope: (accountId: 1, chatId: -2), topicId: 3);
const _name = '0123456789abcdef0123456789abcdef.tvlb';
const _size = TvlHeader.length + 26;

StorageDocument _doc(int id, [String name = _name]) => StorageDocument(
  ref: (topic: _topic, messageId: id),
  name: name,
  size: _size,
  sentAt: DateTime.utc(2026),
);

class _Wire implements StorageTransport {
  late File cache;
  var releases = 0;
  var unknown = false;

  @override
  Future<StoragePage<StorageDocument, int>> listDocuments(
    StorageTopicRef topic, {
    int? cursor,
    String? fileName,
    bool includeNonstandardNames = false,
  }) async {
    expect(topic, _topic);
    return cursor == null
        ? StoragePage([_doc(4), _doc(5), _doc(6, 'other.tvlf')], 4)
        : StoragePage([_doc(3), _doc(4)], null);
  }

  @override
  Future<StorageDocument> inspectDocument(
    StorageDocumentRef ref, {
    bool includeNonstandardName = false,
  }) async {
    expect(ref.topic, _topic);
    return _doc(ref.messageId);
  }

  @override
  Future<File> downloadDocument(
    StorageDocumentRef ref, {
    bool includeNonstandardName = false,
  }) async => cache;

  @override
  Future<void> releaseDownloadedDocument(StorageDocumentRef ref) async {
    releases++;
  }

  @override
  Future<StorageSendReceipt> sendDocument(
    StorageTopicRef topic,
    File staged,
  ) async {
    expect(topic, _topic);
    expect(await staged.length(), _size);
    final Future<StorageDocument> result = unknown
        ? Future.error(
            const StorageTransportException(
              StorageTransportProblem.outcomeUnknown,
            ),
          )
        : Future.value(_doc(9));
    return StorageSendReceipt(null, result);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late Directory root;
  late _Wire wire;
  late TdlibBackupTransport transport;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('backup-transport-test');
    wire = _Wire()
      ..cache = await File(
        '${root.path}/cache',
      ).writeAsBytes(List.filled(_size, 0));
    transport = TdlibBackupTransport(
      wire,
      _topic,
      Directory('${root.path}/scratch'),
    );
  });

  tearDown(() => root.delete(recursive: true));

  test(
    'paginates newest first and releases cache after a scoped read',
    () async {
      final documents = await transport.listNewestFirst().toList();
      expect(documents.map((document) => document.id), ['5', '4', '3']);
      expect(
        await transport.open(documents.first).expand((b) => b).length,
        _size,
      );
      expect(wire.releases, 1);
      await expectLater(
        transport.open(const BackupDocument(id: '../5', name: _name)),
        emitsError(isA<TvlException>()),
      );
    },
  );

  test(
    'cleans confirmed sends and keeps ciphertext on uncertain sends',
    () async {
      Stream<List<int>> bytes() => Stream.value(List.filled(_size, 0));
      expect((await transport.sendConfirmed(_name, bytes())).id, '9');
      final scratch = Directory('${root.path}/scratch');
      expect(await scratch.list().length, 0);
      wire.unknown = true;
      await expectLater(
        transport.sendConfirmed(_name, bytes()),
        throwsA(isA<StorageTransportException>()),
      );
      expect(await scratch.list().length, 1);
    },
  );
}
