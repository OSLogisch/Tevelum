import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tevelum/services/backup_local_copies.dart';
import 'package:tvl_core/tvl_core.dart';

void main() {
  final name = '${'a' * 32}.tvlb';
  final bytes = List<int>.generate(128, (i) => i);
  late Directory root;

  setUp(
    () async => root = await Directory.systemTemp.createTemp('backup-copies-'),
  );
  tearDown(() async => root.delete(recursive: true));

  Future<List<int>> read(Stream<List<int>> stream) =>
      stream.expand((chunk) => chunk).toList();

  test(
    'same name written concurrently retains both independently reopenable copies',
    () async {
      final store = FileBackupLocalCopies(root);
      final other = bytes.reversed.toList();
      final copies = await Future.wait([
        store.writeAtomically(name, Stream.value(bytes)),
        store.writeAtomically(name, Stream.value(other)),
      ]);
      expect(await read(copies.first()), bytes);
      expect(await read(copies.last()), other);
      expect(await read(copies.first()), bytes);
      expect(
        await root.list(recursive: true).where((entry) => entry is File).length,
        2,
      );
    },
  );

  test('a failed stream never leaves a published copy or stage', () async {
    final store = FileBackupLocalCopies(root);
    Stream<List<int>> broken() async* {
      yield bytes;
      throw StateError('failed input');
    }

    await expectLater(store.writeAtomically(name, broken()), throwsStateError);
    expect(await root.list().isEmpty, isTrue);
  });

  test(
    'rejects invalid names and detects a truncated published copy',
    () async {
      final store = FileBackupLocalCopies(root);
      await expectLater(
        store.writeAtomically('../$name', Stream.value(bytes)),
        throwsA(isA<TvlException>()),
      );
      final copy = await store.writeAtomically(name, Stream.value(bytes));
      final file =
          await root.list(recursive: true).where((entry) => entry is File).first
              as File;
      await file.writeAsBytes([1]);
      await expectLater(read(copy()), throwsA(isA<TvlException>()));
    },
  );
}
