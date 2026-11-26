/// Exercises Dart TVL archive writing and recovery with ephemeral test data.
/// Also restores the Dart output with the independent Python decoder.
library;

import 'dart:ffi';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:sodium/sodium_sumo.dart';
import 'package:tvl_core/tvl_core.dart';

Future<void> main() async {
  final sodiumLibrary = DynamicLibrary.open(
    Platform.environment['TEVELUM_TEST_SODIUM'] ?? 'libsodium.so.23',
  );
  final sodium = await SodiumSumoInit.init(() => sodiumLibrary);
  final zstd = ZstdCodec(
    DynamicLibrary.open(
      Platform.environment['TEVELUM_TEST_ZSTD'] ?? 'libzstd.so.1',
    ),
  );
  final vault = TvlVaultCrypto(sodium);
  final archive = TvlArchive(
    sodium,
    TvlCodec(sodium, sodiumLibrary, compression: zstd),
  );
  final root = await Directory.systemTemp.createTemp('tevelum-roundtrip-');
  final master = vault.createMasterKey();
  try {
    final code = vault.recoveryCode(master);
    final sourceFile = File('${root.path}/synthetic.bin');
    final synthetic = Uint8List(3 * 1024 * 1024);
    final random = Random(42);
    for (var index = 1024 * 1024; index < synthetic.length; index++) {
      synthetic[index] = random.nextInt(256);
    }
    await sourceFile.writeAsBytes(synthetic);
    final documents = await Directory('${root.path}/documents').create();
    final files = <File>[];
    final source = await sourceFile.open();
    final TvlManifest manifest;
    try {
      manifest = await archive.encrypt(
        masterKey: master,
        name: 'synthetic.bin',
        size: await source.length(),
        read: source.read,
        fragmentBytes: 1100000,
        write: (name, bytes) async {
          final file = File('${documents.path}/$name');
          final output = await file.open(mode: FileMode.write);
          try {
            await for (final chunk in bytes) {
              await output.writeFrom(chunk);
            }
            await output.flush();
          } finally {
            await output.close();
          }
          files.add(file);
        },
      );
    } finally {
      await source.close();
    }
    if (files.length < 3 ||
        manifest.compression != TvlCompression.mixed ||
        !files.last.path.endsWith('.tvlm')) {
      throw StateError('Expected a mixed-codec multi-fragment test vector');
    }

    final recoveredKey = vault.recover(code);
    final staged = await File(
      '${root.path}/dart-recovery',
    ).open(mode: FileMode.write);
    try {
      final loaded = await archive.readManifest(
        files.last.openRead(),
        recoveredKey,
      );
      await archive.restore(
        masterKey: recoveredKey,
        manifest: loaded,
        open: (part) => files[part.number - 1].openRead(),
        stage: (bytes) async {
          await staged.writeFrom(bytes);
        },
      );
      await staged.flush();
    } finally {
      await staged.close();
      recoveredKey.dispose();
    }
    _verify(synthetic, await File('${root.path}/dart-recovery').readAsBytes());

    final referenceDestination = await Directory(
      '${root.path}/reference',
    ).create();
    final decoder = await Process.start('python3', [
      'tool/verify_tvl.py',
      '--manifest',
      files.last.path,
      '--destination',
      referenceDestination.path,
      ...files
          .take(files.length - 1)
          .toList()
          .reversed
          .map((file) => file.path),
    ]);
    final stdoutDone = stdout.addStream(decoder.stdout);
    final stderrDone = stderr.addStream(decoder.stderr);
    decoder.stdin.writeln(code);
    await decoder.stdin.close();
    final status = await decoder.exitCode;
    await Future.wait([stdoutDone, stderrDone]);
    if (status != 0) throw StateError('Reference decoder failed');
    _verify(
      synthetic,
      await File('${referenceDestination.path}/synthetic.bin').readAsBytes(),
    );
    stdout.writeln('Dart and reference recovery verified byte for byte');
  } finally {
    master.dispose();
    await root.delete(recursive: true);
  }
}

void _verify(Uint8List expected, Uint8List recovered) {
  if (expected.length != recovered.length) {
    throw StateError('Recovered size differs');
  }
  for (var index = 0; index < expected.length; index++) {
    if (expected[index] != recovered[index]) {
      throw StateError('Recovered content differs');
    }
  }
}
