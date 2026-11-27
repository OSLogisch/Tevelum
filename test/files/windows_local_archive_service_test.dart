@TestOn('windows')
library;

import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sodium/sodium_sumo.dart';
import 'package:tevelum/services/local_archive_service.dart';
import 'package:tevelum/services/windows_local_archive_service.dart';
import 'package:tevelum/services/windows_verified_export.dart';
import 'package:tvl_core/tvl_core.dart';

void main() {
  late WindowsLocalArchiveService service;
  late SodiumSumo sodium;
  late SecureKey master;
  late Directory work;
  late Directory output;
  late File source;
  final bytes = List.generate(600, (i) => i % 256);

  setUpAll(() async {
    final library = DynamicLibrary.open(
      Platform.environment['TEVELUM_TEST_SODIUM'] ?? 'libsodium.dll',
    );
    sodium = await SodiumSumoInit.init(() => library);
    service = WindowsLocalArchiveService(
      TvlArchive(sodium, TvlCodec(sodium, library)),
      sodium,
    );
  });

  setUp(() async {
    master = sodium.secureRandom(32);
    addTearDown(master.dispose);
    work = await Directory.systemTemp.createTemp('tevelum-archive-windows-');
    addTearDown(() => work.delete(recursive: true));
    output = await Directory('${work.path}\\output').create();
    source = await File('${work.path}\\example.bin').writeAsBytes(bytes);
  });

  Future<LocalArchiveResult> encrypt({String? destination}) => service.encrypt(
    masterKey: master,
    sourcePath: source.path,
    destinationDirectory: destination ?? output.path,
    fragmentBytes: 230,
  );

  Future<String> restore(LocalArchiveResult result) async {
    final files = Directory(result.directoryPath)
        .listSync()
        .map((entry) => entry.path)
        .where((path) => path.endsWith('.tvlf'))
        .toList();
    return service.restore(
      masterKey: master,
      manifestPath: result.manifestPath,
      fragmentPaths: files.reversed,
      destinationDirectory: output.path,
    );
  }

  test('publishes one complete set and restores it byte for byte', () async {
    final result = await encrypt();
    expect(output.listSync(), hasLength(1));
    expect(File(result.manifestPath).existsSync(), isTrue);
    final recovered = await restore(result);
    expect(File(recovered).readAsBytesSync(), bytes);
    expect(output.listSync(), hasLength(2));
  });

  test('refuses overwrite and removes the private staging entry', () async {
    final result = await encrypt();
    final existing = File('${output.path}\\example.bin');
    await existing.writeAsString('keep');
    await expectLater(restore(result), _error(TvlErrorCode.conflict));
    expect(existing.readAsStringSync(), 'keep');
    expect(output.listSync(), hasLength(2));
  });

  test(
    'publishes a verified remote stage once without replacing a target',
    () async {
      Future<void> export() => exportVerifiedWindowsFile(
        source: source,
        destination: output.path,
        name: 'recovered.bin',
      );
      await export();
      expect(File('${output.path}\\recovered.bin').readAsBytesSync(), bytes);
      await expectLater(export(), _error(TvlErrorCode.conflict));
      expect(output.listSync(), hasLength(1));
    },
  );

  test('rejects a destination junction', () async {
    final junction = '${work.path}\\junction';
    final command = await Process.run('cmd.exe', [
      '/d',
      '/c',
      'mklink',
      '/J',
      junction,
      output.path,
    ]);
    expect(command.exitCode, 0);
    await expectLater(
      encrypt(destination: junction),
      _error(TvlErrorCode.ioFailure),
    );
    expect(output.listSync(), isEmpty);
  });
}

Matcher _error(TvlErrorCode code) =>
    throwsA(isA<TvlException>().having((error) => error.code, 'code', code));
