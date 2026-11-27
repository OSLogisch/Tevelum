import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:tevelum/services/remote_manifest_updates.dart';
import 'package:tevelum/services/storage_transport.dart';

const _scope = (accountId: 3, chatId: -100123);
const _topic = (scope: _scope, topicId: 11);
const _window = Duration(milliseconds: 50);

void main() {
  late _Transport transport;
  late List<RemoteManifestInvalidation> batches;

  setUp(() {
    transport = _Transport();
    batches = [];
    addTearDown(transport.events.close);
  });

  RemoteManifestUpdates watch({int limit = 64}) {
    final updates = RemoteManifestUpdates(
      transport,
      _topic,
      isVisible: (id) => id == 15 || id == 16,
      onInvalidated: batches.add,
      batchWindow: _window,
      maxMessageIds: limit,
    );
    addTearDown(updates.dispose);
    return updates;
  }

  testWidgets('filters references to the active account, chat and topic', (
    tester,
  ) async {
    watch();
    transport.emit(10, scope: (accountId: 4, chatId: -100123));
    transport.emit(11, scope: (accountId: 3, chatId: -100124));
    transport.emit(15, topicId: 12);
    transport.emit(12, kind: StorageChangeKind.group);
    transport.emit(13, kind: StorageChangeKind.topic);
    transport.emit(0);
    transport.emit(null);
    transport.emit(14);

    await tester.pump(_window);

    expect(batches.single.messageIds, {14});
    expect(batches.single.reloadRequired, isFalse);
  });

  testWidgets('emits edits and removals without topic only for visible IDs', (
    tester,
  ) async {
    watch();
    transport.emit(14, topicId: null);
    transport.emit(15, topicId: null);
    transport.emit(16, topicId: null, kind: StorageChangeKind.removed);
    transport.emit(17, topicId: null, kind: StorageChangeKind.removed);

    await tester.pump(_window);

    expect(batches.single.messageIds, {15, 16});
    expect(batches.single.reloadRequired, isFalse);
  });

  testWidgets('batches duplicate IDs and flushes without waiting for quiet', (
    tester,
  ) async {
    watch(limit: 2);
    transport.emit(14);
    await tester.pump(const Duration(milliseconds: 40));
    transport.emit(14);
    transport.emit(15);
    expect(batches, isEmpty);

    await tester.pump(const Duration(milliseconds: 10));

    expect(batches.single.messageIds, {14, 15});
    expect(batches.single.reloadRequired, isFalse);
  });

  testWidgets('requests a reload after distinct IDs exceed the batch limit', (
    tester,
  ) async {
    watch(limit: 2);
    transport.emit(14);
    transport.emit(15);
    transport.emit(16);
    transport.emit(17);

    await tester.pump(_window);

    expect(batches.single.messageIds, isEmpty);
    expect(batches.single.reloadRequired, isTrue);

    transport.emit(18);
    await tester.pump(_window);

    expect(batches.last.messageIds, {18});
    expect(batches.last.reloadRequired, isFalse);
  });

  test('disposal cancels the subscription and pending batch', () async {
    final updates = watch();
    expect(transport.events.hasListener, isTrue);
    transport.emit(14);

    await updates.dispose();
    transport.emit(15);
    await Future<void>.delayed(_window);

    expect(transport.events.hasListener, isFalse);
    expect(batches, isEmpty);
  });
}

final class _Transport implements StorageTransport {
  final events = StreamController<StorageChange>.broadcast(sync: true);

  @override
  Stream<StorageChange> changes(StorageScope scope) {
    expect(scope, _scope);
    return events.stream;
  }

  void emit(
    int? messageId, {
    StorageScope scope = _scope,
    int? topicId = 11,
    StorageChangeKind kind = StorageChangeKind.document,
  }) => events.add((
    kind: kind,
    scope: scope,
    topicId: topicId,
    messageId: messageId,
  ));

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
