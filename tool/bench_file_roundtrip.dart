/// Exercises the TVL codec with a reopenable sparse file and streaming recovery.
library;

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:sodium/sodium_sumo.dart';
import 'package:tvl_core/tvl_core.dart';

Future<void> main(List<String> args) async {
  const maxInputBytes = 100000000000;
  final size = args.isEmpty ? maxInputBytes : int.tryParse(args.first);
  if (!Platform.isLinux ||
      args.length > 1 ||
      size == null ||
      size < 1 ||
      size > maxInputBytes) {
    stderr.writeln(
      'Linux usage: dart run tool/bench_file_roundtrip.dart [bytes, 1–100000000000]',
    );
    exitCode = 64;
    return;
  }

  final library = DynamicLibrary.open(
    Platform.environment['TEVELUM_TEST_SODIUM'] ?? 'libsodium.so.23',
  );
  final sodium = await SodiumSumoInit.init(() => library);
  final zstd = ZstdCodec(
    DynamicLibrary.open(
      Platform.environment['TEVELUM_TEST_ZSTD'] ?? 'libzstd.so.1',
    ),
  );
  final archive = TvlArchive(
    sodium,
    TvlCodec(sodium, library, compression: zstd),
  );
  final root = await Directory.systemTemp.createTemp(
    'tevelum-sparse-roundtrip-',
  );
  final master = TvlVaultCrypto(sodium).createMasterKey();
  const fragmentBytes = TvlArchive.defaultFragmentBytes;
  const maxStoredBytes = 128 * 1024 * 1024;
  try {
    final capacity = TvlArchive.fragmentCapacity(fragmentBytes);
    const fourGiB = 4 * 1024 * 1024 * 1024;
    final offsets = <int>{
      0,
      size - 1,
      for (final boundary in [capacity, fourGiB])
        for (final offset in [boundary - 1, boundary, boundary + 1])
          if (offset < size) offset,
    }.toList()..sort();
    final source = File('${root.path}/synthetic.bin');
    await _writeSparseSource(source, size, offsets);
    final input = await source.open();
    final fragments = <File>[];
    File? manifestFile;
    var storedBytes = 0;
    final encode = _Measurement();
    final TvlManifest manifest;
    try {
      final inputBuffer = Uint8List(TvlRecords.maxPlaintextBytes);
      manifest = await archive.encrypt(
        masterKey: master,
        name: 'synthetic.bin',
        size: await input.length(),
        fragmentBytes: fragmentBytes,
        read: (limit) async {
          final count = await input.readInto(inputBuffer, 0, limit);
          return Uint8List.sublistView(inputBuffer, 0, count);
        },
        write: (name, stream) async {
          final file = File('${root.path}/$name');
          final target = await file.open(mode: FileMode.writeOnly);
          try {
            await for (final chunk in stream) {
              storedBytes += chunk.length;
              if (storedBytes > maxStoredBytes) {
                throw StateError('Sparse fixture exceeded its output budget');
              }
              await target.writeFrom(chunk);
              encode.sample();
            }
          } finally {
            await target.close();
          }
          if (name.endsWith('.tvlm')) {
            manifestFile = file;
          } else {
            fragments.add(file);
          }
        },
      );
    } finally {
      await input.close();
    }
    encode.report('encrypt', size, storedBytes, manifest.parts.length);

    final decode = _Measurement();
    final loaded = await archive.readManifest(manifestFile!.openRead(), master);
    if (loaded.size != size ||
        loaded.contentHash != manifest.contentHash ||
        loaded.parts.length != fragments.length) {
      throw StateError('Stored manifest differs from the encoder result');
    }
    var written = 0;
    var nextMarker = 0;
    await archive.restore(
      masterKey: master,
      manifest: loaded,
      open: (part) => fragments[part.number - 1].openRead(),
      stage: (chunk) async {
        final end = written + chunk.length;
        while (nextMarker < offsets.length && offsets[nextMarker] < end) {
          if (chunk[offsets[nextMarker] - written] != nextMarker + 1) {
            throw StateError('Recovered data differed at a sparse marker');
          }
          nextMarker++;
        }
        written = end;
        decode.sample();
      },
    );
    if (written != size || nextMarker != offsets.length) {
      throw StateError('Incomplete recovered stream');
    }
    decode.report('restore', written, storedBytes, loaded.parts.length);
  } finally {
    master.dispose();
    await root.delete(recursive: true);
  }
}

Future<void> _writeSparseSource(File file, int size, List<int> offsets) async {
  final output = await file.open(mode: FileMode.writeOnly);
  try {
    await output.truncate(size);
    for (final (index, offset) in offsets.indexed) {
      await output.setPosition(offset);
      await output.writeByte(index + 1);
    }
    await output.flush();
  } finally {
    await output.close();
  }
}

final class _Measurement {
  final _watch = Stopwatch()..start();
  final _baseline = ProcessInfo.currentRss;
  int _increase = 0;
  int _chunks = 0;

  void sample() {
    if (++_chunks % 16 == 0) _sampleRss();
  }

  void _sampleRss() {
    final increase = ProcessInfo.currentRss - _baseline;
    if (increase > _increase) _increase = increase;
  }

  void report(String phase, int bytes, int storedBytes, int parts) {
    _watch.stop();
    _sampleRss();
    stdout.writeln(
      jsonEncode({
        'phase': phase,
        'inputBytes': bytes,
        'containerBytes': storedBytes,
        'fragments': parts,
        'elapsedMilliseconds': _watch.elapsedMilliseconds,
        'sampledRssIncreaseBytes': _increase,
      }),
    );
  }
}
