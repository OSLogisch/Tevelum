@TestOn('linux')
library;

import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:sodium/sodium_sumo.dart';
import 'package:tevelum/services/local_archive_service.dart';
import 'package:tvl_core/tvl_core.dart';

void main() {
  late LocalArchiveService service;
  late SodiumSumo sodium;
  late SecureKey master;
  late Directory work;
  late Directory output;
  late File source;
  final bytes = Uint8List.fromList(List.generate(600, (index) => index % 256));

  setUpAll(() async {
    final library = DynamicLibrary.open(
      Platform.environment['TEVELUM_TEST_SODIUM'] ?? 'libsodium.so.23',
    );
    sodium = await SodiumSumoInit.init(() => library);
    service = LocalArchiveService(
      TvlArchive(sodium, TvlCodec(sodium, library)),
      sodium,
    );
  });

  setUp(() async {
    master = sodium.secureRandom(32);
    addTearDown(master.dispose);
    work = await Directory.systemTemp.createTemp('tevelum-local-test-');
    addTearDown(() => work.delete(recursive: true));
    output = await Directory('${work.path}/output').create();
    source = await File('${work.path}/example.bin').writeAsBytes(bytes);
  });

  Future<LocalArchiveResult> encrypt() => service.encrypt(
    masterKey: master,
    sourcePath: source.path,
    destinationDirectory: output.path,
    fragmentBytes: 230,
  );

  List<String> fragments(LocalArchiveResult result) =>
      Directory(result.directoryPath)
          .listSync()
          .where((item) => item.path.endsWith('.tvlf'))
          .map((item) => item.path)
          .toList();

  Future<String> restore(LocalArchiveResult result, List<String> parts) =>
      service.restore(
        masterKey: master,
        manifestPath: result.manifestPath,
        fragmentPaths: parts,
        destinationDirectory: output.path,
      );

  test(
    'publishes a complete set and restores unnamed shuffled fragments',
    () async {
      final result = await encrypt();
      expect(output.listSync().map((file) => file.path), [
        result.directoryPath,
      ]);
      expect(File(result.manifestPath).existsSync(), isTrue);
      final paths = fragments(result);
      expect(paths, hasLength(5));
      final renamed = <String>[];
      for (final (index, path) in paths.indexed) {
        final file = await File(
          path,
        ).rename('${result.directoryPath}/fragment$index');
        renamed.add(file.path);
      }
      final restored = await restore(result, renamed.reversed.toList());
      expect(File(restored).readAsBytesSync(), bytes);
      expect(File(restored).statSync().mode & 0x1ff, 0x180);
    },
  );

  test(
    'does not replace an existing output or leave a plaintext stage',
    () async {
      final result = await encrypt();
      final existing = await File(
        '${output.path}/example.bin',
      ).writeAsString('keep');
      await expectLater(
        restore(result, fragments(result)),
        _error(TvlErrorCode.conflict),
      );
      expect(existing.readAsStringSync(), 'keep');
      expect(output.listSync(), hasLength(2));
    },
  );

  test(
    'rejects a corrupted document set without publishing any plaintext',
    () async {
      final result = await encrypt();
      final paths = fragments(result);
      final part = File(paths.first);
      final altered = part.readAsBytesSync();
      altered[altered.length - 1] ^= 1;
      await part.writeAsBytes(altered);

      await expectLater(
        restore(result, paths),
        _error(TvlErrorCode.authenticationFailed),
      );
      expect(output.listSync(), hasLength(1));
    },
  );

  test(
    'uses a matching manifest hash among competing fragment paths',
    () async {
      final result = await encrypt();
      final paths = fragments(result);
      final altered = File(paths.first).readAsBytesSync();
      altered[altered.length - 1] ^= 1;
      final competitor = File('${work.path}/competitor');
      await competitor.writeAsBytes(altered);
      final restored = await restore(result, [competitor.path, ...paths]);
      expect(File(restored).readAsBytesSync(), bytes);
    },
  );

  test('rejects a symlink source and an output directory alias', () async {
    final sourceLink = await Link(
      '${work.path}/alias-file',
    ).create(source.path);
    final destinationLink = await Link(
      '${work.path}/alias-dir',
    ).create(output.path);
    for (final (sourcePath, destination) in [
      (sourceLink.path, output.path),
      (source.path, destinationLink.path),
    ]) {
      await expectLater(
        service.encrypt(
          masterKey: master,
          sourcePath: sourcePath,
          destinationDirectory: destination,
        ),
        _error(TvlErrorCode.ioFailure),
      );
    }
    expect(output.listSync(), isEmpty);
  });

  test(
    'rejects a destination where another user can rename staging entries',
    () async {
      final chmod = await Process.run('chmod', ['0777', output.path]);
      expect(chmod.exitCode, 0);
      await expectLater(encrypt(), _error(TvlErrorCode.ioFailure));
      expect(output.listSync(), isEmpty);
    },
  );

  test('publishes only once when verified restores run concurrently', () async {
    final result = await encrypt();
    final paths = fragments(result);
    Future<bool> attempt() async {
      try {
        await restore(result, paths);
        return true;
      } on TvlException catch (error) {
        expect(error.code, TvlErrorCode.conflict);
        return false;
      }
    }

    final outcomes = await Future.wait([attempt(), attempt()]);
    expect(outcomes, unorderedEquals([true, false]));
    expect(File('${output.path}/example.bin').readAsBytesSync(), bytes);
    expect(output.listSync(), hasLength(2));
  });

  test('rejects a missing fragment before creating a visible target', () async {
    final result = await encrypt();
    final paths = fragments(result)..removeAt(0);
    await expectLater(restore(result, paths), _error(TvlErrorCode.missingPart));
    expect(output.listSync(), hasLength(1));
  });
}

Matcher _error(TvlErrorCode code) =>
    throwsA(isA<TvlException>().having((error) => error.code, 'code', code));
