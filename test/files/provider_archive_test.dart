@TestOn('linux')
library;

import 'dart:ffi';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:sodium/sodium_sumo.dart';
import 'package:tevelum/adapters/platform/document_sources.dart';
import 'package:tevelum/services/local_vault.dart';
import 'package:tevelum/services/managed_local_files.dart';
import 'package:tevelum/services/provider_archive.dart';
import 'package:tvl_core/tvl_core.dart';

void main() {
  test(
    'stages a verified restoration from short provider reads and discards a failed one',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'tevelum-provider-test-',
      );
      addTearDown(() => root.delete(recursive: true));
      final library = DynamicLibrary.open('libsodium.so.23');
      final sodium = await SodiumSumoInit.init(() => library);
      final master = sodium.secureRandom(32);
      addTearDown(master.dispose);
      final service = ProviderArchive(
        TvlArchive(sodium, TvlCodec(sodium, library)),
        sodium,
        root,
      );
      final original = Uint8List.fromList(List.generate(120, (i) => i));
      final encrypted = await service.encrypt(
        master,
        _Source('fixture.bin', original),
        fragmentBytes: 140,
      );
      final files = [
        for (final file in encrypted.files)
          _Source(file.uri.pathSegments.last, await file.readAsBytes()),
      ];
      final restored = await service.restore(
        master,
        files.last,
        files.take(files.length - 1).toList().reversed.toList(),
      );
      expect(await restored.files.single.readAsBytes(), original);
      final content = files.first.bytes;
      content[content.length - 1] ^= 1;
      await expectLater(
        service.restore(
          master,
          files.last,
          files.take(files.length - 1).toList(),
        ),
        throwsA(isA<TvlException>()),
      );
      expect(await root.list().length, 2);
    },
  );
  test('retains encrypted imports beyond the staging lifetime', () async {
    final root = await Directory.systemTemp.createTemp(
      'tevelum-managed-local-',
    );
    addTearDown(() => root.delete(recursive: true));
    final staging = await root.createTemp('staging-');
    final library = DynamicLibrary.open('libsodium.so.23');
    final sodium = await SodiumSumoInit.init(() => library);
    final master = sodium.secureRandom(32);
    addTearDown(master.dispose);
    final archive = ProviderArchive(
      TvlArchive(sodium, TvlCodec(sodium, library)),
      sodium,
      staging,
    );
    final encrypted = await archive.encrypt(
      master,
      _Source('fixture.bin', Uint8List.fromList([1, 2, 3])),
      fragmentBytes: 140,
    );
    final id = encrypted.manifest.objectId;
    final store = ManagedLocalFiles(LocalVault(directory: () async => root));
    expect(await store.contains(id), isFalse);
    await store.store(encrypted);
    await staging.delete(recursive: true);
    expect(await store.contains(id), isTrue);
    expect(
      await Directory('${root.path}/local-files/$id').list().length,
      encrypted.files.length,
    );
    await store.remove(id);
    expect(await store.contains(id), isFalse);
  });

  test(
    'rejects insufficient cache before reading any document bytes',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'tevelum-provider-space-',
      );
      addTearDown(() => root.delete(recursive: true));
      final library = DynamicLibrary.open('libsodium.so.23');
      final sodium = await SodiumSumoInit.init(() => library);
      final master = sodium.secureRandom(32);
      addTearDown(master.dispose);
      final provider = ProviderArchive(
        TvlArchive(sodium, TvlCodec(sodium, library)),
        sodium,
        root,
        availableBytes: () async => 10,
      );
      final source = _Source('fixture.bin', Uint8List(120));
      await expectLater(
        provider.encrypt(master, source),
        throwsA(isA<ProviderSpaceException>()),
      );
      expect(source._offset, 0);
      expect(await root.list().isEmpty, isTrue);
    },
  );
}

final class _Source implements DocumentSource {
  _Source(this.name, this.bytes);

  @override
  final String name;
  final Uint8List bytes;
  int _offset = 0;

  @override
  int get size => bytes.length;

  @override
  Future<Uint8List> read(int maxBytes) async {
    final end = min<int>(bytes.length, _offset + min(13, maxBytes));
    final data = Uint8List.sublistView(bytes, _offset, end);
    _offset = end;
    return data;
  }

  @override
  Future<void> rewind() async {
    _offset = 0;
  }

  @override
  Future<void> close() async {}
}
