/// Run on Linux with Flutter, libsodium and at least 5 GiB of scratch space.
@TestOn('linux')
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tevelum/adapters/platform/document_sources.dart';
import 'package:tevelum/services/encrypted_local_payload.dart';
import 'package:tevelum/services/local_vault.dart';
import 'package:tvl_core/tvl_core.dart';

void main() {
  test(
    'streams an offline payload larger than 4 GiB',
    () async {
      const boundary = 1 << 32;
      const size = boundary + 17;
      const markers = {0: 31, (1 << 30) - 1: 42, 1 << 30: 53, boundary: 64};
      final root = await Directory.systemTemp.createTemp('offline-large-');
      addTearDown(() => root.delete(recursive: true));
      final input = File('${root.path}/sparse-source');
      final writer = await input.open(mode: FileMode.write);
      try {
        await writer.truncate(size);
        for (final marker in markers.entries) {
          await writer.setPosition(marker.key);
          await writer.writeByte(marker.value);
        }
      } finally {
        await writer.close();
      }

      final vault = LocalVault(directory: () async => root);
      final setup = await vault.prepare('synthetic offline benchmark password');
      final sodium = await LocalVault.openSodium();
      final key = TvlVaultCrypto(sodium).recover(setup.recoveryCode);
      addTearDown(key.dispose);
      final codec = TvlCodec(sodium, LocalVault.sodiumLibrary());
      const id = '12345678123456781234567812345678';
      final payload = EncryptedLocalPayload(
        File('${root.path}/$id.tvlf'),
        id,
        size,
      );
      final source = FileDocumentSource(input, 'sparse-source', size);
      final watch = Stopwatch()..start();
      try {
        await payload.save(source, codec, key, isOpen: () => true);
      } finally {
        await source.close();
      }
      final saveMs = watch.elapsedMilliseconds;
      await input.delete();

      watch.reset();
      var offset = 0;
      final observed = <int, int>{};
      await for (final chunk in payload.open(codec, key)) {
        final end = offset + chunk.length;
        for (final position in markers.keys) {
          if (position >= offset && position < end) {
            observed[position] = chunk[position - offset];
          }
        }
        offset = end;
      }
      expect(offset, size);
      expect(observed, markers);
      stdout.writeln(
        jsonEncode({
          'plaintextBytes': size,
          'saveMs': saveMs,
          'restoreMs': watch.elapsedMilliseconds,
          'peakRssBytes': ProcessInfo.maxRss,
        }),
      );

      final damaged = await payload.file.open(mode: FileMode.append);
      try {
        await damaged.writeByte(0);
      } finally {
        await damaged.close();
      }
      await expectLater(
        payload.open(codec, key).drain<void>(),
        throwsA(isA<TvlException>()),
      );
    },
    timeout: const Timeout(Duration(minutes: 15)),
  );
}
