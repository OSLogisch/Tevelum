@TestOn('linux')
library;

import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:sodium/sodium.dart';
import 'package:tevelum/services/storage_transport.dart';
import 'package:tevelum/services/telegram_restore_checkpoint.dart';
import 'package:tvl_core/tvl_core.dart';

void main() {
  const scope = (accountId: 3, chatId: -100123);
  const topic = (scope: scope, topicId: 11);
  const manifest = (topic: topic, messageId: 13);
  const initial = TvlRestoreCheckpoint(
    completedParts: 1,
    plainBytes: 0,
    prefixHash:
        '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef',
    compression: TvlCompression.raw,
  );
  const later = TvlRestoreCheckpoint(
    completedParts: 2,
    plainBytes: 11000000000,
    prefixHash:
        'fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210',
    compression: TvlCompression.mixed,
  );

  late Sodium sodium;
  late SecureKey rowKey;
  late Directory root;
  late Directory scratch;
  late File checkpoint;
  late File pending;

  setUpAll(() async {
    sodium = await SodiumInit.init(
      () => DynamicLibrary.open('libsodium.so.23'),
    );
  });

  setUp(() async {
    root = await Directory.systemTemp.createTemp('tvl-restore-checkpoint-');
    addTearDown(() => root.delete(recursive: true));
    scratch = await Directory('${root.path}/scratch').create();
    rowKey = sodium.secureRandom(32);
    addTearDown(rowKey.dispose);
    checkpoint = File('${scratch.path}/.restore-checkpoint');
    pending = File('${scratch.path}/.restore-checkpoint.tmp');
  });

  TelegramRestoreCheckpointStore store({
    SecureKey? key,
    StorageDocumentRef ref = manifest,
    Uint8List? fingerprint,
    Directory? directory,
  }) => TelegramRestoreCheckpointStore(
    sodium,
    directory ?? scratch,
    rowKey: key ?? rowKey,
    manifestRef: ref,
    manifestFingerprint: fingerprint ?? Uint8List(32),
  );

  test('reopens and replaces the checkpoint with a fresh nonce', () async {
    expect(await store().load(), isNull);
    await store().save(initial);
    final first = await store().load();
    expect(first?.plainBytes, 0);
    expect(first?.compression, TvlCompression.raw);

    final original = await checkpoint.readAsBytes();
    await pending.writeAsBytes(original);
    await store().save(initial);
    expect(await pending.exists(), isFalse);
    expect(await checkpoint.readAsBytes(), isNot(original));

    await store().save(later);
    final second = await store().load();
    expect(second?.completedParts, 2);
    expect(second?.plainBytes, 11000000000);
    expect(second?.prefixHash, later.prefixHash);
    expect(second?.compression, TvlCompression.mixed);
  });

  test(
    'authenticates the row key, each ref field and the fingerprint',
    () async {
      await store().save(initial);
      final otherKey = sodium.secureRandom(32);
      addTearDown(otherKey.dispose);
      expect(await store(key: otherKey).load(), isNull);
      expect(await store(fingerprint: Uint8List(32)..[31] = 1).load(), isNull);
      for (final other in <StorageDocumentRef>[
        (topic: topic, messageId: 14),
        (topic: (scope: scope, topicId: 12), messageId: 13),
        (
          topic: (scope: (accountId: 4, chatId: -100123), topicId: 11),
          messageId: 13,
        ),
        (
          topic: (scope: (accountId: 3, chatId: -100124), topicId: 11),
          messageId: 13,
        ),
      ]) {
        expect(await store(ref: other).load(), isNull);
      }
      expect(await store().load(), isNotNull);
    },
  );

  test(
    'ignores damaged, truncated, oversized and uncommitted entries',
    () async {
      await store().save(initial);
      final sealed = await checkpoint.readAsBytes();
      await pending.writeAsBytes(sealed);
      await checkpoint.delete();
      expect(await store().load(), isNull);
      for (final invalid in [
        Uint8List.fromList(sealed)..[sealed.length - 1] ^= 1,
        Uint8List.sublistView(sealed, 0, sealed.length - 1),
        Uint8List(sealed.length + 4096),
      ]) {
        await checkpoint.writeAsBytes(invalid);
        expect(await store().load(), isNull);
      }
    },
  );

  test('rejects symlinks and cleans only checkpoint-owned entries', () async {
    await store().save(initial);
    final sealed = await checkpoint.readAsBytes();
    final outside = await checkpoint.rename('${root.path}/outside');
    final unrelated = await File('${scratch.path}/keep').writeAsString('keep');
    await Link(checkpoint.path).create(outside.path);
    await Link(pending.path).create(outside.path);
    final scratchLink = '${root.path}/scratch-link';
    await Link(scratchLink).create(scratch.path);

    expect(await store().load(), isNull);
    expect(await store(directory: Directory(scratchLink)).load(), isNull);
    await expectLater(store().save(later), throwsA(isA<FileSystemException>()));
    await store().discard();
    expect(await outside.readAsBytes(), sealed);
    expect(await unrelated.readAsString(), 'keep');
    expect(await Link(checkpoint.path).exists(), isFalse);
    expect(await Link(pending.path).exists(), isFalse);
  });

  test(
    'a failed replacement leaves a previously committed record readable',
    () async {
      await store().save(initial);
      final unrelated = await File(
        '${pending.path}/keep',
      ).create(recursive: true);
      await expectLater(
        store().save(later),
        throwsA(isA<FileSystemException>()),
      );
      expect(await unrelated.exists(), isTrue);
      expect((await store().load())?.prefixHash, initial.prefixHash);
    },
  );
}
