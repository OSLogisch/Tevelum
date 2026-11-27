/// Measures synthetic TVL encryption without provider or network costs.
library;

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:sodium/sodium_sumo.dart';
import 'package:tvl_core/tvl_core.dart';

Future<void> main(List<String> args) async {
  if (args.length > 3) {
    stderr.writeln(
      'Usage: dart run tool/bench.dart [MiB (default 1024)] [runs (default 3)] [compressible|pseudorandom]',
    );
    exitCode = 64;
    return;
  }
  final mib = args.isEmpty ? 1024 : int.tryParse(args.first);
  final runs = args.length < 2 ? 3 : int.tryParse(args[1]);
  final filter = args.length == 3 ? args[2] : null;
  const inputs = ['compressible', 'pseudorandom'];
  if (filter != null && !inputs.contains(filter)) {
    stderr.writeln('Unknown input distribution.');
    exitCode = 64;
    return;
  }
  if (mib == null ||
      runs == null ||
      mib < 1 ||
      mib > 102400 ||
      runs < 1 ||
      runs > 10) {
    stderr.writeln('Expected 1–102400 MiB and 1–10 runs.');
    exitCode = 64;
    return;
  }

  final sodiumLibrary = DynamicLibrary.open(
    Platform.environment['TEVELUM_TEST_SODIUM'] ?? 'libsodium.so.23',
  );
  final sodium = await SodiumSumoInit.init(() => sodiumLibrary);
  final zstd = DynamicLibrary.open(
    Platform.environment['TEVELUM_TEST_ZSTD'] ?? 'libzstd.so.1',
  );
  final archive = TvlArchive(
    sodium,
    TvlCodec(sodium, sodiumLibrary, compression: ZstdCodec(zstd)),
  );
  final block = Uint8List(1024 * 1024);
  final master = TvlVaultCrypto(sodium).createMasterKey();
  const fragmentBytes = TvlArchive.defaultFragmentBytes;
  stdout.writeln(
    jsonEncode({
      'os': Platform.operatingSystem,
      'osVersion': Platform.operatingSystemVersion,
      'abi': Abi.current().toString(),
      'dart': Platform.version,
      'fragmentBytes': fragmentBytes,
    }),
  );
  try {
    for (final kind in inputs.where(
      (value) => filter == null || value == filter,
    )) {
      if (kind == 'pseudorandom') {
        final random = Random(17);
        for (var i = 0; i < block.length; i++) {
          block[i] = random.nextInt(256);
        }
      }
      for (var run = 1; run <= runs; run++) {
        final inputBytes = mib * block.length;
        var remaining = inputBytes;
        var written = 0;
        var chunks = 0;
        final baseline = ProcessInfo.currentRss;
        var peak = baseline;
        final watch = Stopwatch()..start();
        final result = await archive.encrypt(
          masterKey: master,
          name: 'synthetic.bin',
          size: inputBytes,
          fragmentBytes: fragmentBytes,
          read: (maxBytes) async {
            final count = min(maxBytes, remaining);
            remaining -= count;
            return Uint8List.sublistView(block, 0, count);
          },
          write: (_, source) async {
            await for (final chunk in source) {
              written += chunk.length;
              if (++chunks % 16 == 0) peak = max(peak, ProcessInfo.currentRss);
            }
          },
        );
        watch.stop();
        peak = max(peak, ProcessInfo.currentRss);
        stdout.writeln(
          jsonEncode({
            'input': kind,
            'run': run,
            'inputBytes': inputBytes,
            'containerBytes': written,
            'compression': result.compression.name,
            'elapsedMilliseconds': watch.elapsedMilliseconds,
            'sampledRssIncreaseBytes': peak - baseline,
          }),
        );
      }
    }
  } finally {
    master.dispose();
  }
}
