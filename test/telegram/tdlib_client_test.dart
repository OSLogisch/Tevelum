import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:tevelum/adapters/telegram/tdlib_client.dart';

class _Wire implements TdlibWire {
  final events = StreamController<TdlibJson>.broadcast(sync: true);
  final requests = <TdlibJson>[];

  @override
  Stream<TdlibJson> get messages => events.stream;

  @override
  Future<void> start() async {}

  @override
  void send(TdlibJson request) => requests.add(request);

  Future<void> finish() async {
    events.add({
      '@type': 'updateAuthorizationState',
      'authorization_state': {'@type': 'authorizationStateClosed'},
    });
    await events.close();
  }
}

void main() {
  test('offline construction and close never create or start a wire', () async {
    final client = TdlibClient(() => throw StateError('Opened offline'));
    await client.close();
  });

  test(
    'correlates out-of-order replies and publishes typed auth states',
    () async {
      final wire = _Wire();
      final client = TdlibClient(() => wire);
      await client.start();
      final state = client.authorizationStates.first;
      wire.events.add({
        '@type': 'updateAuthorizationState',
        'authorization_state': {'@type': 'authorizationStateWaitPassword'},
      });
      expect((await state).step, TdlibAuthStep.password);

      final first = client.request({'@type': 'getMe'});
      final second = client.request({'@type': 'getChats'});
      wire.events.add({'@type': 'chats', '@extra': wire.requests[1]['@extra']});
      wire.events.add({'@type': 'user', '@extra': wire.requests[0]['@extra']});
      expect((await first)['@type'], 'user');
      expect((await second)['@type'], 'chats');
      final close = client.close();
      await wire.finish();
      await close;
    },
  );

  test('close waits for Closed and rejects unresolved work', () async {
    final wire = _Wire();
    final client = TdlibClient(() => wire);
    await client.start();
    final pending = client.request({'@type': 'getMe'});
    final rejected = expectLater(pending, throwsA(isA<TdlibUnavailable>()));
    var complete = false;
    final close = client.close().then((_) => complete = true);
    await rejected;
    expect(wire.requests.last['@type'], 'close');
    expect(complete, isFalse);
    await wire.finish();
    await close;
    expect(complete, isTrue);
  });

  test('server errors discard the native diagnostic', () async {
    final wire = _Wire();
    final client = TdlibClient(() => wire);
    await client.start();
    final pending = client.request({'@type': 'getMe'});
    final rejected = expectLater(
      pending,
      throwsA(
        isA<TdlibRequestError>()
            .having((error) => error.code, 'code', 429)
            .having(
              (error) => error.retryAfter,
              'retryAfter',
              const Duration(seconds: 7),
            )
            .having(
              (error) => error.toString(),
              'diagnostic',
              'TDLib request failed (429)',
            ),
      ),
    );
    wire.events.add({
      '@type': 'error',
      '@extra': wire.requests.single['@extra'],
      'code': 429,
      'message': 'Too Many Requests: retry after 7',
    });
    await rejected;
    final close = client.close();
    await wire.finish();
    await close;
  });

  test('database setup failures redact filesystem paths', () async {
    final wire = _Wire();
    final client = TdlibClient(() => wire);
    await client.start();
    final pending = client.request({'@type': 'setTdlibParameters'});
    final rejected = expectLater(
      pending,
      throwsA(
        isA<TdlibRequestError>()
            .having(
              (error) => error.authProblem,
              'auth problem',
              TdlibAuthProblem.databaseUnavailable,
            )
            .having(
              (error) => error.toString(),
              'diagnostic',
              'TDLib request failed (400)',
            ),
      ),
    );
    wire.events.add({
      '@type': 'error',
      '@extra': wire.requests.single['@extra'],
      'code': 400,
      'message':
          'Can\'t init database in the directory "fixture-private": error',
    });
    await rejected;
    final close = client.close();
    await wire.finish();
    await close;
  });
}
