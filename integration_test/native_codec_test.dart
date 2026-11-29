import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:tevelum/adapters/platform/document_sources.dart';
import 'package:tevelum/services/local_vault.dart';
import 'package:tevelum/services/provider_archive.dart';
import 'package:tvl_core/tvl_core.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'packaged native codec restores a portable multi-fragment archive',
    (_) async {
      final directory = await Directory.systemTemp.createTemp(
        'tevelum-native-codec-',
      );
      try {
        final local = LocalVault(directory: () async => directory);
        final setup = await local.prepare('synthetic native test passphrase');
        await local.create(setup.wrapper);
        final sodium = await LocalVault.openSodium();
        final prototype = TvlVaultCrypto(sodium);
        final original = Uint8List(4096)
          ..setRange(2048, 4096, List.generate(2048, (i) => i % 256));

        final writerKey = prototype.unwrap(
          await local.readWrapper(),
          'synthetic native test passphrase',
        );
        final codec = TvlCodec(
          sodium,
          LocalVault.sodiumLibrary(),
          compression: ZstdCodec(LocalVault.zstdLibrary()),
        );
        final provider = ProviderArchive(
          TvlArchive(sodium, codec),
          sodium,
          directory,
        );
        final ProviderArchiveArtifacts encrypted;
        try {
          encrypted = await provider.encrypt(
            writerKey,
            _Probe('native.bin', original),
            fragmentBytes: 1500,
          );
        } finally {
          writerKey.dispose();
        }
        expect(encrypted.manifest.parts.length, greaterThan(1));
        final reopenedKey = prototype.recover(setup.recoveryCode);
        try {
          final docs = [
            for (final file in encrypted.files)
              _Probe(file.uri.pathSegments.last, await file.readAsBytes()),
          ];
          final recovered = await provider.restore(
            reopenedKey,
            docs.last,
            docs.take(docs.length - 1).toList().reversed.toList(),
          );
          expect(await recovered.files.single.readAsBytes(), original);
        } finally {
          reopenedKey.dispose();
        }
      } finally {
        await directory.delete(recursive: true);
      }
    },
  );
}

final class _Probe implements DocumentSource {
  _Probe(this.name, this._bytes);

  @override
  final String name;
  final Uint8List _bytes;
  int _position = 0;

  @override
  int get size => _bytes.length;

  @override
  Future<Uint8List> read(int maxBytes) async {
    final end = min<int>(_bytes.length, _position + maxBytes);
    final chunk = Uint8List.sublistView(_bytes, _position, end);
    _position = end;
    return chunk;
  }

  @override
  Future<void> rewind() async {
    _position = 0;
  }

  @override
  Future<void> close() async {}
}
