@TestOn('linux')
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:tevelum/services/cloud_metadata.dart';
import 'package:tevelum/services/cloud_tree.dart';
import 'package:tevelum/services/local_vault.dart';
import 'package:tvl_core/tvl_core.dart';

void main() {
  const operation = '3292f643274f4cb0a7d5dbd14efd4e7d';
  const entry = 'd9c07f1e9f004236aab012a9cec694fa';
  const name = 'Vertrauliche Unterlagen';
  const chat = -100123;
  const topic = 10;

  test(
    'authenticates metadata, cryptographic scope and operation identity',
    () async {
      final sodium = await LocalVault.openSodium();
      final master = TvlVaultCrypto(sodium).createMasterKey();
      final otherKey = TvlVaultCrypto(sodium).createMasterKey();
      addTearDown(master.dispose);
      addTearDown(otherKey.dispose);
      final codec = CloudMetadataCodec(sodium, chatId: chat, topicId: topic);
      final edits = [
        CloudEdit.put(const CloudEntry(id: entry, name: name, topicId: 9)),
      ];
      final ciphertext = codec.encode(master, operation, edits);
      final second = codec.encode(master, operation, edits);
      expect(ciphertext, isNot(second));
      expect(latin1.decode(ciphertext), isNot(contains(name)));
      expect(
        codec
            .decode(master, operation, 42, ciphertext)
            .edits
            .single
            .entry!
            .name,
        name,
      );

      final modified = Uint8List.fromList(ciphertext);
      modified[modified.length - 1] ^= 1;
      for (final decode in [
        () => codec.decode(master, operation, 42, modified),
        () => codec.decode(otherKey, operation, 42, ciphertext),
        () => codec.decode(master, entry, 42, ciphertext),
        () => CloudMetadataCodec(
          sodium,
          chatId: chat - 1,
          topicId: topic,
        ).decode(master, operation, 42, ciphertext),
        () => CloudMetadataCodec(
          sodium,
          chatId: chat,
          topicId: topic + 1,
        ).decode(master, operation, 42, ciphertext),
      ]) {
        expect(decode, throwsA(isA<TvlException>()));
      }
    },
  );
}
