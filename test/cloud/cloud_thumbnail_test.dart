@TestOn('linux')
library;

import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:sodium/sodium_sumo.dart';
import 'package:tevelum/adapters/platform/document_sources.dart';
import 'package:tevelum/adapters/sqlite/native_sqlite.dart';
import 'package:tevelum/services/cloud_thumbnail.dart';
import 'package:tevelum/services/local_vault.dart';
import 'package:tevelum/services/storage_transport.dart';
import 'package:tvl_core/tvl_core.dart';

const _topic = (scope: (accountId: 1, chatId: -100123), topicId: 3);
const _id = '1dbe76916c5e4733bf61fc238f87af05';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'only downloads encrypted preview data and can reuse it without a new request',
    () async {
      final scratch = await Directory.systemTemp.createTemp(
        'tevelum-previews-',
      );
      addTearDown(() => scratch.delete(recursive: true));
      final sodium = await LocalVault.openSodium();
      final key = TvlVaultCrypto(sodium).createMasterKey();
      addTearDown(key.dispose);
      final otherKey = TvlVaultCrypto(sodium).createMasterKey();
      addTearDown(otherKey.dispose);
      final transport = _PreviewStorage(scratch);
      final service = CloudThumbnail(sodium, transport, () async => scratch);
      addTearDown(service.close);
      final preview = _PreviewSource(await _png());
      final message = await service.publish(
        topic: _topic,
        fileId: _id,
        master: key,
        mime: 'video/mp4',
        source: preview,
      );
      expect(message, 42);
      final onServer = await transport.cache.readAsBytes();
      expect(CloudThumbnail.hasMagic(onServer), isTrue);
      expect(onServer, isNot(preview.original));
      final ref = (topic: _topic, messageId: message!);
      final images = await Future.wait([
        service.load(ref, key),
        service.load(ref, key),
      ]);
      try {
        expect(images.every((image) => image?.width == 20), isTrue);
        expect(transport.downloaded, [ref]);
        expect(transport.released, [ref]);
        await expectLater(
          service.load(ref, otherKey),
          throwsA(isA<SodiumException>()),
        );
        expect(transport.downloaded, [ref]);
      } finally {
        for (final image in images) {
          image?.dispose();
        }
      }
    },
  );

  test(
    'reopens verified thumbnails offline with the encrypted vault catalog',
    () async {
      final scratch = await Directory.systemTemp.createTemp(
        'tevelum-preview-cache-',
      );
      addTearDown(() => scratch.delete(recursive: true));
      final sodium = await LocalVault.openSodium();
      final key = TvlVaultCrypto(sodium).createMasterKey();
      addTearDown(key.dispose);
      final path = '${scratch.path}/vault.sqlite3';
      final installation = Uint8List(16);
      final transport = _PreviewStorage(scratch);
      final sender = CloudThumbnail(sodium, transport, () async => scratch);
      addTearDown(sender.close);
      final id = await sender.publish(
        topic: _topic,
        fileId: _id,
        master: key,
        mime: 'image/png',
        source: _PreviewSource(await _png()),
      );
      final ref = (topic: _topic, messageId: id!);
      final database = openVaultDatabase(
        path,
        sodium: sodium,
        masterKey: key,
        installationId: installation,
      );
      final receiver = CloudThumbnail(
        sodium,
        transport,
        () async => scratch,
        cache: database,
      );
      try {
        final online = await receiver.load(ref, key);
        expect(online?.width, 20);
        online?.dispose();
        expect(transport.downloaded, [ref]);
        final row = database
            .select('SELECT envelope FROM cloud_thumbnail_cache')
            .single;
        expect(row['envelope'], await transport.cache.readAsBytes());
      } finally {
        receiver.close();
        database.dispose();
      }
      final bytes = File(path).readAsBytesSync();
      expect(
        String.fromCharCodes(bytes.take(16)),
        isNot(startsWith('SQLite format 3')),
      );
      expect(String.fromCharCodes(bytes), isNot(contains(_id)));

      final reopened = openVaultDatabase(
        path,
        sodium: sodium,
        masterKey: key,
        installationId: installation,
      );
      final offline = CloudThumbnail(
        sodium,
        null,
        () async => scratch,
        cache: reopened,
      );
      try {
        final fromDisk = await offline.load(ref, key);
        expect(fromDisk?.height, 16);
        fromDisk?.dispose();
        expect(
          await offline.load((
            topic: _topic,
            messageId: ref.messageId + 1,
          ), key),
          isNull,
        );
        expect(transport.downloaded, [ref]);
        reopened.execute('''
          WITH RECURSIVE sequence(id) AS (
            VALUES (100)
            UNION ALL SELECT id + 1 FROM sequence WHERE id < 359
          )
          INSERT INTO cloud_thumbnail_cache
          SELECT account_id, chat_id, topic_id, id, object_id, envelope, accessed - 3600000
          FROM cloud_thumbnail_cache, sequence WHERE message_id = 42;
        ''');
        final connected = CloudThumbnail(
          sodium,
          null,
          () async => scratch,
          cache: reopened,
          currentStorage: () => transport,
        );
        addTearDown(connected.close);
        expect(
          await connected.publish(
            topic: _topic,
            fileId: _id,
            master: key,
            mime: 'image/png',
            source: _PreviewSource(await _png()),
          ),
          id,
        );
        expect(
          reopened
              .select('SELECT count(*) AS quantity FROM cloud_thumbnail_cache')
              .single['quantity'],
          256,
        );
        reopened.execute('UPDATE cloud_thumbnail_cache SET accessed = 1');
        final expired = CloudThumbnail(
          sodium,
          null,
          () async => scratch,
          cache: reopened,
        );
        addTearDown(expired.close);
        expect(await expired.load(ref, key), isNull);
      } finally {
        offline.close();
        reopened.dispose();
      }
    },
  );
}

Future<Uint8List> _png() async {
  final recorder = ui.PictureRecorder();
  ui.Canvas(recorder).drawColor(const ui.Color(0xff68b5fc), ui.BlendMode.src);
  final picture = recorder.endRecording();
  try {
    final image = await picture.toImage(20, 16);
    try {
      final data = (await image.toByteData(format: ui.ImageByteFormat.png))!;
      return data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
    } finally {
      image.dispose();
    }
  } finally {
    picture.dispose();
  }
}

final class _PreviewSource implements DocumentPreviewSource, DocumentSource {
  const _PreviewSource(this.original);

  final Uint8List original;

  @override
  String get name => 'sensitive-original.mp4';

  @override
  int get size => 50 * 1024 * 1024;

  @override
  Future<Uint8List> thumbnail() async => Uint8List.fromList(original);

  @override
  Future<void> close() async {}

  @override
  Future<Uint8List> read(int maxBytes) =>
      throw StateError('Unexpected original read');

  @override
  Future<void> rewind() => throw StateError('Unexpected original rewind');
}

final class _PreviewStorage
    implements StorageTransport, BoundedStorageDownloads {
  _PreviewStorage(this.directory);

  final Directory directory;
  final downloaded = <StorageDocumentRef>[];
  final released = <StorageDocumentRef>[];
  late final File cache = File.fromUri(
    directory.uri.resolve('encrypted-preview'),
  );
  StorageDocument? _document;

  @override
  Future<StorageSendReceipt> sendDocument(
    StorageTopicRef topic,
    File staged,
  ) async {
    await staged.copy(cache.path);
    final result = StorageDocument(
      ref: (topic: topic, messageId: 42),
      name: staged.uri.pathSegments.last,
      size: await staged.length(),
      sentAt: DateTime.utc(2026),
    );
    _document = result;
    return StorageSendReceipt(
      null,
      Future.value(result),
      alreadyConfirmed: result,
    );
  }

  @override
  Future<StorageDocument> inspectDocument(
    StorageDocumentRef ref, {
    bool includeNonstandardName = false,
  }) async {
    expect(ref, _document!.ref);
    return _document!;
  }

  @override
  Future<File> downloadDocumentBounded(
    StorageDocumentRef ref, {
    required int maxBytes,
    bool includeNonstandardName = false,
  }) async {
    expect(maxBytes, CloudThumbnail.maxBytes);
    downloaded.add(ref);
    return cache;
  }

  @override
  Future<void> releaseDownloadedDocument(StorageDocumentRef ref) async {
    released.add(ref);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
