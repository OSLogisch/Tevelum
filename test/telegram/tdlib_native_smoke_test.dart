import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tevelum/adapters/telegram/tdlib_client.dart';

void main() {
  test(
    'synthetic native ABI verifies revision, exclusive receive, and restart',
    () async {
      final directory = await Directory.systemTemp.createTemp('tdjson-smoke-');
      addTearDown(() => directory.delete(recursive: true));

      Future<String> compileFixture(String name, String revision) async {
        final path = '${directory.path}/$name.so';
        final result = await Process.run('cc', [
          '-shared',
          '-fPIC',
          '-pthread',
          '-Wall',
          '-Wextra',
          '-Werror',
          '-DTD_REVISION="$revision"',
          '-o',
          path,
          'test/telegram/fixtures/tdjson_smoke.c',
        ]);
        expect(result.exitCode, 0, reason: result.stderr.toString());
        return path;
      }

      final wrongPath = await compileFixture('wrong', 'mismatched-revision');
      final wrong = TdlibClient.native(libraryPath: wrongPath);
      await expectLater(wrong.start(), throwsA(isA<TdlibUnavailable>()));

      final path = await compileFixture('tdjson', tdlibSourceRevision);
      final client = TdlibClient.native(libraryPath: path);
      final initialState = client.authorizationStates.first;
      await client.start();
      try {
        expect((await initialState).step, TdlibAuthStep.parameters);
        final competing = TdlibClient.native(libraryPath: path);
        await expectLater(competing.start(), throwsA(isA<TdlibUnavailable>()));
        expect((await client.request({'@type': 'getMe'}))['@type'], 'user');
      } finally {
        await client.close();
      }

      final reopened = TdlibClient.native(libraryPath: path);
      final reopenedState = reopened.authorizationStates.first;
      await reopened.start();
      try {
        expect((await reopenedState).step, TdlibAuthStep.parameters);
      } finally {
        await reopened.close();
      }
    },
    skip: !Platform.isLinux,
    timeout: const Timeout(Duration(seconds: 20)),
  );
}
