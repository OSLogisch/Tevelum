import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tevelum/adapters/platform/device_secret_store.dart';
import 'package:tevelum/adapters/telegram/tdlib_client.dart';
import 'package:tevelum/adapters/telegram/telegram_auth_controller.dart';
import 'package:tevelum/adapters/telegram/telegram_connection_diagnostics.dart';
import 'package:tevelum/adapters/telegram/telegram_profile_store.dart';
import 'package:tevelum/app/tevelum_app.dart';
import 'package:tevelum/features/settings/storage_group_dialog.dart';
import 'package:tevelum/features/settings/telegram_group_dialog.dart';
import 'package:tevelum/services/storage_transport.dart';
import 'package:tevelum/services/telegram_workspace.dart';

class _Secrets implements DeviceSecretStore {
  final records = <DeviceSecretId, Uint8List>{};

  @override
  Future<Uint8List?> read(DeviceSecretId id) async {
    final record = records[id];
    return record == null ? null : Uint8List.fromList(record);
  }

  @override
  Future<void> write(
    DeviceSecretId id,
    Uint8List value, {
    required DeviceSecretAccess access,
  }) async {
    records[id] = Uint8List.fromList(value);
  }

  @override
  Future<void> delete(DeviceSecretId id) async => records.remove(id);
}

class _Directories implements TelegramSessionDirectories {
  bool held = false;
  bool prepared = false;

  @override
  Future<TelegramSessionDirectoryLease> acquire(String profileId) async {
    if (held) {
      throw const TelegramProfileException(TelegramProfileError.sessionInUse);
    }
    held = true;
    return _Lease(this);
  }
}

class _ProfileDirectories implements TelegramSessionDirectories {
  final _profiles = <String, _Directories>{};

  @override
  Future<TelegramSessionDirectoryLease> acquire(String profileId) =>
      _profiles.putIfAbsent(profileId, _Directories.new).acquire(profileId);
}

class _Lease implements TelegramSessionDirectoryLease {
  _Lease(this.owner);

  final _Directories owner;

  @override
  String get databaseDirectory => '/sandbox/database';

  @override
  String get filesDirectory => '/sandbox/files';

  @override
  Future<bool> hasSessionData() async => owner.prepared;

  @override
  Future<void> prepare() async => owner.prepared = true;

  @override
  Future<void> remove() async => owner.prepared = false;

  @override
  Future<void> release() async => owner.held = false;
}

class _Wire implements TdlibWire {
  final _events = StreamController<TdlibJson>.broadcast(sync: true);
  final requests = <TdlibJson>[];
  final replies = <String, TdlibJson>{};
  final deferred = <String>{};

  @override
  Stream<TdlibJson> get messages => _events.stream;

  @override
  Future<void> start() async => auth('WaitTdlibParameters');

  @override
  void send(TdlibJson request) {
    requests.add(request);
    final type = request['@type']! as String;
    if (type == 'close') {
      unawaited(finish());
    } else if (!deferred.contains(type)) {
      respond(request, replies.remove(type) ?? {'@type': 'ok'});
    }
  }

  void respond(TdlibJson request, TdlibJson response) {
    _events.add({...response, '@extra': request['@extra']});
  }

  void auth(String step, [TdlibJson metadata = const {}]) {
    _events.add({
      '@type': 'updateAuthorizationState',
      'authorization_state': {'@type': 'authorizationState$step', ...metadata},
    });
  }

  void connection(String step) {
    _events.add({
      '@type': 'updateConnectionState',
      'state': {'@type': 'connectionState$step'},
    });
  }

  Future<void> finish() async {
    auth('Closed');
    await _events.close();
  }
}

final class _GroupList implements StorageTransport {
  const _GroupList(this.group);
  final StorageGroup group;

  @override
  Future<StoragePage<StorageGroup, StorageGroupCursor>> listGroups({
    StorageGroupCursor? cursor,
  }) async => StoragePage([group], null);

  @override
  Future<StorageGroup> inspectGroup(StorageScope scope) async => group;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Fixture {
  _Fixture({this.useTestDc = false});

  final bool useTestDc;
  final secrets = _Secrets();
  final directories = _Directories();
  final wires = <_Wire>[];
  final diagnostics = TelegramConnectionDiagnostics();
  late final profiles = TelegramProfileStore(
    secrets: secrets,
    directories: directories,
  );
  late final controller = TelegramAuthController(
    profiles: profiles,
    createClient: () {
      final wire = _Wire();
      wires.add(wire);
      return TdlibClient(() => wire);
    },
    systemLanguageCode: 'de',
    deviceModel: 'Synthetic fixture',
    useTestDc: useTestDc,
    appVersion: '0.0.0',
    diagnostics: diagnostics,
    now: () => now,
  );
  var now = DateTime.utc(2026);
  late final String profileId = profiles.newProfileId();

  Future<void> configure() => profiles.configure(
    profileId,
    apiId: 1,
    apiHash: '00000000000000000000000000000000',
    autoOpen: true,
  );

  Future<void> until(TelegramAuthStep step) async {
    if (controller.state.step == step) return;
    await controller.states
        .firstWhere((state) => state.step == step)
        .timeout(const Duration(seconds: 2));
  }

  _Wire get wire => wires.last;
}

void main() {
  late _Fixture fixture;
  late TelegramAuthController auth;

  setUp(() async {
    fixture = _Fixture();
    auth = fixture.controller;
    await fixture.configure();
  });

  tearDown(() => auth.dispose());

  test(
    'QR authorization uses the existing client and survives reopening',
    () async {
      await auth.start(fixture.profileId);
      final wire = fixture.wire;
      wire.auth('WaitPhoneNumber');
      await fixture.until(TelegramAuthStep.phone);

      const requestType = 'requestQrCodeAuthentication';
      wire.deferred.add(requestType);
      final request = auth.requestQrLogin();
      await expectLater(auth.submitPhone('+61400000000'), throwsStateError);
      final sent = wire.requests.singleWhere((r) => r['@type'] == requestType);
      expect(sent['other_user_ids'], isEmpty);
      wire.respond(sent, {'@type': 'ok'});
      await request;

      const oldLink = 'tg://login?token=YWJj';
      const newLink = 'tg://login?token=ZGVm';
      final first = auth.states.firstWhere((state) => state.qrLink == oldLink);
      wire.auth('WaitOtherDeviceConfirmation', {'link': oldLink});
      await first;
      final renewed = auth.states.firstWhere(
        (state) => state.qrLink == newLink,
      );
      wire.auth('WaitOtherDeviceConfirmation', {'link': newLink});
      await renewed;
      final report = fixture.diagnostics.report(
        testDc: false,
        authorization: auth.state.step.name,
      );
      expect(report, contains('TDLib / otherDevice'));
      expect(report, isNot(contains(oldLink)));
      expect(report, isNot(contains(newLink)));

      wire.auth('WaitPassword');
      await fixture.until(TelegramAuthStep.password);
      expect(auth.state.qrLink, isNull);
      await auth.submitPassword('fixture');
      wire.replies['getMe'] = {'@type': 'user', 'id': 42};
      wire.auth('Ready');
      await fixture.until(TelegramAuthStep.ready);
      expect(fixture.wires, hasLength(1));
      await auth.close();

      await auth.start(fixture.profileId);
      final reopened = fixture.wire;
      reopened.replies['getMe'] = {'@type': 'user', 'id': 42};
      reopened.auth('Ready');
      await fixture.until(TelegramAuthStep.ready);
      expect(auth.state.accountId, 42);
      expect(
        reopened.requests.map((r) => r['@type']),
        unorderedEquals(['setTdlibParameters', 'getMe']),
      );
    },
  );

  test('a timed-out phone request blocks further auth input', () async {
    await auth.start(fixture.profileId);
    final wire = fixture.wire;
    wire.auth('WaitPhoneNumber');
    await fixture.until(TelegramAuthStep.phone);
    wire.deferred.add('setAuthenticationPhoneNumber');

    fakeAsync((clock) {
      var finished = false;
      unawaited(auth.submitPhone('+61400000000').then((_) => finished = true));
      clock.elapse(const Duration(seconds: 31));
      expect(finished, isTrue);
    });

    expect(auth.state.problem, TelegramAuthProblem.timeout);
    await expectLater(auth.requestQrLogin(), throwsStateError);
    expect(
      wire.requests.map((r) => r['@type']),
      unorderedEquals(['setTdlibParameters', 'setAuthenticationPhoneNumber']),
    );
  });

  test('malformed QR updates cannot be displayed', () async {
    await auth.start(fixture.profileId);
    final wire = fixture.wire;
    wire.auth('WaitPhoneNumber');
    await fixture.until(TelegramAuthStep.phone);
    await auth.requestQrLogin();
    wire.auth('WaitOtherDeviceConfirmation', {'link': 'https://example.org'});
    await fixture.until(TelegramAuthStep.qr);
    expect(auth.state.qrLink, isNull);
  });

  test(
    'test-DC authorization rejects production phone numbers locally',
    () async {
      final testFixture = _Fixture(useTestDc: true);
      final controller = testFixture.controller;
      addTearDown(controller.dispose);
      await testFixture.configure();
      await controller.start(testFixture.profileId);
      final wire = testFixture.wire;
      wire.auth('WaitPhoneNumber');
      await testFixture.until(TelegramAuthStep.phone);
      expect(
        wire.requests
            .where((request) => request['@type'] == 'setTdlibParameters')
            .single,
        containsPair('use_test_dc', true),
      );
      await controller.submitPhone('+491234567890');
      expect(controller.state.problem, TelegramAuthProblem.invalidPhone);
      expect(
        wire.requests.where(
          (request) => request['@type'] == 'setAuthenticationPhoneNumber',
        ),
        isEmpty,
      );
      await controller.submitPhone('+9996611234');
      expect(
        wire.requests
            .where(
              (request) => request['@type'] == 'setAuthenticationPhoneNumber',
            )
            .single,
        containsPair('phone_number', '+9996611234'),
      );
    },
  );

  test(
    'registration is explicitly submitted only for a test account',
    () async {
      const metadata = {
        'terms_of_service': {
          'text': {'text': 'Synthetic terms'},
          'min_user_age': 16,
        },
      };
      await auth.start(fixture.profileId);
      fixture.wire.auth('WaitRegistration', metadata);
      await fixture.until(TelegramAuthStep.extraVerification);
      expect(auth.testRegistrationTerms, isNull);
      expect(auth.registerTestAccount, throwsStateError);

      final testFixture = _Fixture(useTestDc: true);
      final controller = testFixture.controller;
      addTearDown(controller.dispose);
      await testFixture.configure();
      await controller.start(testFixture.profileId);
      final wire = testFixture.wire;
      wire.auth('WaitRegistration', metadata);
      await testFixture.until(TelegramAuthStep.extraVerification);
      expect(controller.testRegistrationTerms, (
        text: 'Synthetic terms',
        minAge: 16,
      ));
      expect(
        wire.requests.where((request) => request['@type'] == 'registerUser'),
        isEmpty,
      );
      await controller.registerTestAccount();
      expect(
        wire.requests
            .where((request) => request['@type'] == 'registerUser')
            .single,
        containsPair('disable_notification', true),
      );
    },
  );

  test(
    'credential validation precedes Keychain and trims pasted API hashes',
    () async {
      final secrets = _Secrets();
      final workspace = TelegramWorkspace(
        liveApproved: true,
        useTestDc: true,
        secrets: secrets,
        directories: _Directories(),
        createClient: () => TdlibClient(() => _Wire()),
      );
      addTearDown(workspace.auth.dispose);
      await expectLater(
        workspace.configure(
          apiId: 3,
          apiHash: 'malformed-sensitive-input',
          autoOpen: false,
        ),
        throwsA(isA<TelegramProfileException>()),
      );
      expect(secrets.records, isEmpty);
      expect(
        workspace.connectionReport(),
        contains('validateCredentials failed: invalidConfiguration'),
      );
      expect(
        workspace.connectionReport(),
        isNot(contains('malformed-sensitive-input')),
      );
      const hash = '1234567890abcdef1234567890abcdef';
      await workspace.configure(
        apiId: 1234567,
        apiHash: ' $hash\n',
        autoOpen: false,
      );
      expect(await workspace.hasProfile(), isTrue);
      expect(workspace.connectionReport(), contains('openFfi'));
      expect(workspace.connectionReport(), isNot(contains(hash)));
      expect(workspace.connectionReport(), isNot(contains('1234567')));
      expect(workspace.connectionReport(), isNot(contains('/sandbox')));
    },
  );

  List<bool> presence(_Wire wire) => [
    for (final request in wire.requests)
      if (request['@type'] == 'setOption' && request['name'] == 'online')
        (request['value'] as TdlibJson)['value'] as bool,
  ];

  test(
    'app presence is sent only after verified Telegram authorization',
    () async {
      auth.setAppForeground(true);
      await auth.start(fixture.profileId);
      fixture.wire.auth('WaitPhoneNumber');
      await fixture.until(TelegramAuthStep.phone);
      expect(presence(fixture.wire), isEmpty);

      fixture.wire.connection('Ready');
      fixture.wire.replies['getMe'] = {'@type': 'user', 'id': 42};
      fixture.wire.auth('Ready');
      await fixture.until(TelegramAuthStep.ready);
      expect(presence(fixture.wire), [true]);
      auth.setAppForeground(true);
      expect(presence(fixture.wire), [true]);

      await auth.close();
      expect(presence(fixture.wire), [true, false]);
      auth.setAppForeground(true);
      expect(presence(fixture.wire), [true, false]);
    },
  );

  test('closing clears presence after an unconfirmed online update', () async {
    auth.setAppForeground(true);
    await auth.start(fixture.profileId);
    fixture.wire.connection('Ready');
    fixture.wire.replies['getMe'] = {'@type': 'user', 'id': 42};
    fixture.wire.replies['setOption'] = {'@type': 'error', 'code': 500};
    fixture.wire.auth('Ready');
    await fixture.until(TelegramAuthStep.ready);
    await Future<void>.delayed(Duration.zero);
    await auth.close();
    expect(presence(fixture.wire), [true, false]);
  });

  testWidgets(
    'the iOS root reports presence for transitions to and from background',
    (tester) async {
      final (workspace, wire) = (await tester.runAsync(() async {
        final wire = _Wire();
        final workspace = TelegramWorkspace(
          liveApproved: true,
          secrets: _Secrets(),
          directories: _Directories(),
          createClient: () => TdlibClient(() => wire),
        );
        await workspace.configure(
          apiId: 1,
          apiHash: '00000000000000000000000000000000',
          autoOpen: false,
        );
        final ready = workspace.auth.states.firstWhere(
          (state) => state.onlineReady,
        );
        wire.connection('Ready');
        wire.replies['getMe'] = {'@type': 'user', 'id': 42};
        wire.auth('Ready');
        await ready.timeout(const Duration(seconds: 2));
        return (workspace, wire);
      }))!;
      try {
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.pumpWidget(TevelumApp(telegram: workspace));
        expect(presence(wire), [true]);

        await tester.tap(find.text('Transfers'));
        await tester.pump();
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
        expect(presence(wire), [true]);
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        expect(presence(wire), [true, false]);
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        expect(presence(wire), [true, false, true]);

        await tester.pumpWidget(const SizedBox.shrink());
        expect(presence(wire), [true, false, true, false]);
      } finally {
        await tester.runAsync(workspace.auth.dispose);
      }
    },
    variant: const TargetPlatformVariant({TargetPlatform.iOS}),
  );

  test(
    'keeps separate Telegram storage and backup bindings per vault',
    () async {
      const vaultId = '012345678901234567890123456789';
      final wire = _Wire();
      final workspace = TelegramWorkspace(
        liveApproved: true,
        secrets: fixture.secrets,
        directories: fixture.directories,
        createClient: () => TdlibClient(() => wire),
      )..additionalVaultIds = () async => [vaultId];
      addTearDown(workspace.auth.dispose);
      await workspace.configure(
        apiId: 1,
        apiHash: '00000000000000000000000000000000',
        autoOpen: false,
      );
      final ready = workspace.auth.states.firstWhere(
        (state) => state.onlineReady,
      );
      wire.connection('Ready');
      wire.replies['getMe'] = {'@type': 'user', 'id': 42};
      wire.auth('Ready');
      await ready.timeout(const Duration(seconds: 2));
      final authorization = workspace.auth.readyAuthorization!;

      Future<void> select(int chat, {String? vault}) {
        wire.replies['getChat'] = {
          '@type': 'chat',
          'id': chat,
          'title': 'Storage group',
          'message_auto_delete_time': 0,
          'type': {
            '@type': 'chatTypeSupergroup',
            'supergroup_id': -chat,
            'is_channel': false,
          },
        };
        wire.replies['getSupergroup'] = {
          '@type': 'supergroup',
          'id': -chat,
          'is_channel': false,
          'is_forum': true,
          'is_direct_messages_group': false,
          'has_location': false,
          'status': {'@type': 'chatMemberStatusCreator', 'is_member': true},
        };
        wire.replies['getSupergroupFullInfo'] = {'@type': 'supergroupFullInfo'};
        return workspace.selectGroup(
          (accountId: 42, chatId: chat),
          authorization: authorization,
          vaultId: vault,
        );
      }

      await select(-12);
      await expectLater(
        select(-12, vault: vaultId),
        throwsA(isA<StorageTransportException>()),
      );
      await select(-13, vault: vaultId);
      const first = (scope: (accountId: 42, chatId: -12), topicId: 7);
      const second = (scope: (accountId: 42, chatId: -13), topicId: 8);
      await workspace.bindBackupTopic(first);
      await workspace.bindBackupTopic(second, vaultId: vaultId);
      expect(await workspace.readGroup(), first.scope);
      expect(await workspace.readGroup(vaultId: vaultId), second.scope);
      expect(await workspace.readBackupTopic(), first);
      expect(await workspace.readBackupTopic(vaultId: vaultId), second);
      await workspace.forgetBackupTopic(second, vaultId: vaultId);
      expect(await workspace.readBackupTopic(vaultId: vaultId), isNull);
      expect(await workspace.readBackupTopic(), first);
      expect(workspace.auth.readyAuthorization, same(authorization));
    },
  );

  testWidgets('group views close access after their authorization changes', (
    tester,
  ) async {
    const scope = (accountId: 42, chatId: -12);
    final (workspace, wires) = (await tester.runAsync(() async {
      final wires = <_Wire>[];
      final workspace = TelegramWorkspace(
        liveApproved: true,
        secrets: fixture.secrets,
        directories: fixture.directories,
        createClient: () {
          final wire = _Wire();
          wires.add(wire);
          return TdlibClient(() => wire);
        },
      );
      await workspace.configure(
        apiId: 1,
        apiHash: '00000000000000000000000000000000',
        autoOpen: false,
      );
      final ready = workspace.auth.states.firstWhere(
        (state) => state.onlineReady,
      );
      final wire = wires.last;
      wire.connection('Ready');
      wire.replies['getMe'] = {'@type': 'user', 'id': scope.accountId};
      wire.auth('Ready');
      await ready.timeout(const Duration(seconds: 2));
      return (workspace, wires);
    }))!;
    try {
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Column(
              children: [
                TextButton(
                  onPressed: () => showTelegramGroupDialog(
                    context,
                    workspace,
                    scope,
                    (_) => const AlertDialog(
                      content: Text('Privater Katalogeintrag'),
                    ),
                  ),
                  child: const Text('Katalog öffnen'),
                ),
                TextButton(
                  onPressed: () => showStorageGroups(
                    context,
                    const _GroupList(
                      StorageGroup(
                        scope: scope,
                        title: 'Private Testgruppe',
                        memberCount: 1,
                        autoDelete: Duration.zero,
                        canSendDocuments: true,
                        canCreateTopics: true,
                        canManageTopics: true,
                        canDeleteMessages: true,
                      ),
                    ),
                    workspace,
                    workspace.auth.readyAuthorization!,
                  ),
                  child: const Text('Gruppenliste öffnen'),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.tap(find.text('Katalog öffnen'));
      await tester.pumpAndSettle();
      expect(find.text('Privater Katalogeintrag'), findsOneWidget);

      Future<void> switchAccount(int id) async {
        await tester.runAsync(() async {
          await workspace.auth.close();
          await workspace.start();
          final wire = wires.last;
          final ready = workspace.auth.states.firstWhere(
            (state) => state.accountId == id,
          );
          wire.connection('Ready');
          wire.replies['getMe'] = {'@type': 'user', 'id': id};
          wire.auth('Ready');
          await ready.timeout(const Duration(seconds: 2));
        });
        await tester.pumpAndSettle();
        expect(workspace.auth.state.accountId, id);
      }

      await switchAccount(43);
      expect(find.text('Privater Katalogeintrag'), findsNothing);
      expect(find.textContaining('anderen Telegram-Konto'), findsOneWidget);
      await switchAccount(42);
      expect(find.text('Privater Katalogeintrag'), findsNothing);
      await tester.tap(find.text('Schließen'));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);

      await tester.tap(find.text('Gruppenliste öffnen'));
      await tester.pumpAndSettle();
      expect(find.text('Private Testgruppe'), findsOneWidget);
      await tester.tap(find.text('Private Testgruppe'));
      await tester.pumpAndSettle();
      final confirm = find.widgetWithText(FilledButton, 'Auswählen');
      expect(tester.widget<FilledButton>(confirm).onPressed, isNotNull);
      Future<void> connection(
        String native,
        TelegramConnection expected,
      ) async {
        await tester.runAsync(() async {
          final changed = workspace.auth.states.firstWhere(
            (state) => state.connection == expected,
          );
          wires.last.connection(native);
          await changed.timeout(const Duration(seconds: 2));
        });
        await tester.pumpAndSettle();
      }

      await connection('WaitingForNetwork', TelegramConnection.offline);
      expect(find.text('Private Testgruppe'), findsOneWidget);
      expect(tester.widget<FilledButton>(confirm).onPressed, isNull);
      await connection('Ready', TelegramConnection.online);
      expect(tester.widget<FilledButton>(confirm).onPressed, isNotNull);

      final authorization = workspace.auth.readyAuthorization!;
      await switchAccount(42);
      expect(find.text('Private Testgruppe'), findsNothing);
      expect(confirm, findsNothing);
      final previousRequestCount = wires.last.requests.length;
      await expectLater(
        workspace.selectGroup(scope, authorization: authorization),
        throwsA(
          isA<StorageTransportException>().having(
            (error) => error.problem,
            'problem',
            StorageTransportProblem.outOfScope,
          ),
        ),
      );
      expect(wires.last.requests, hasLength(previousRequestCount));
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(workspace.auth.dispose);
    }
  });

  test(
    'offline preference survives restart and can be changed without reconfiguring',
    () async {
      final wires = <_Wire>[];
      TelegramWorkspace workspace() => TelegramWorkspace(
        liveApproved: true,
        secrets: fixture.secrets,
        directories: fixture.directories,
        createClient: () {
          final wire = _Wire();
          wires.add(wire);
          return TdlibClient(() => wire);
        },
      );
      final first = workspace();
      addTearDown(first.auth.dispose);
      await first.configure(
        apiId: 1,
        apiHash: '00000000000000000000000000000000',
        autoOpen: true,
      );
      expect(wires, hasLength(1));
      await first.workOffline();
      expect(await first.autoOpen(), isFalse);

      final restarted = workspace();
      addTearDown(restarted.auth.dispose);
      await restarted.start(onlyAutoOpen: true);
      expect(wires, hasLength(1));
      await restarted.start();
      expect(wires, hasLength(2));
      expect(await restarted.autoOpen(), isFalse);

      await restarted.setAutoOpen(true);
      await restarted.auth.close();
      await restarted.start(onlyAutoOpen: true);
      expect(wires, hasLength(3));
    },
  );

  test(
    'keeps two profile slots and their startup settings independent',
    () async {
      final wires = <_Wire>[];
      final directories = _ProfileDirectories();
      TelegramWorkspace workspace() => TelegramWorkspace(
        liveApproved: true,
        secrets: fixture.secrets,
        directories: directories,
        createClient: () {
          final wire = _Wire();
          wires.add(wire);
          return TdlibClient(() => wire);
        },
      );
      final first = workspace();
      addTearDown(first.auth.dispose);
      await first.configure(
        apiId: 1,
        apiHash: '00000000000000000000000000000000',
        autoOpen: true,
      );
      await first.switchAccount(secondary: true);
      expect(first.usesSecondaryAccount, isTrue);
      expect(await first.hasProfile(), isFalse);
      await first.configure(
        apiId: 2,
        apiHash: '11111111111111111111111111111111',
        autoOpen: false,
      );
      await first.auth.close();

      final restarted = workspace();
      addTearDown(restarted.auth.dispose);
      await restarted.start(onlyAutoOpen: true);
      expect(restarted.usesSecondaryAccount, isTrue);
      expect(await restarted.autoOpen(), isFalse);
      expect(wires, hasLength(2));
      await restarted.switchAccount(secondary: false);
      expect(restarted.usesSecondaryAccount, isFalse);
      expect(await restarted.autoOpen(), isTrue);
      expect(wires, hasLength(3));
      await restarted.switchAccount(secondary: true);
      expect(await restarted.autoOpen(), isFalse);
      expect(wires, hasLength(4));
    },
  );

  test(
    'retains the explicitly bound backup topic in the selected scope',
    () async {
      var wire = _Wire();
      final workspace = TelegramWorkspace(
        liveApproved: true,
        secrets: fixture.secrets,
        directories: fixture.directories,
        createClient: () => TdlibClient(() => wire),
      );
      addTearDown(workspace.auth.dispose);
      await workspace.configure(
        apiId: 1,
        apiHash: '00000000000000000000000000000000',
        autoOpen: false,
      );
      wire.replies['getMe'] = {'@type': 'user', 'id': 42};
      wire.connection('Ready');
      final ready = workspace.auth.states.firstWhere(
        (state) => state.onlineReady,
      );
      wire.auth('Ready');
      await ready.timeout(const Duration(seconds: 2));

      const groupPointer = DeviceSecretId(
        DeviceSecretNamespace.telegramProfile,
        'ffffffffffffffffffffffffffffffff',
      );
      Future<void> selectChat(int chatId) async {
        final bytes = ByteData(16)
          ..setInt64(0, 42, Endian.little)
          ..setInt64(8, chatId, Endian.little);
        await fixture.secrets.write(
          groupPointer,
          bytes.buffer.asUint8List(),
          access: DeviceSecretAccess.deviceBound,
        );
      }

      const topic = (scope: (accountId: 42, chatId: -12), topicId: 7);
      await selectChat(-12);
      await workspace.bindBackupTopic(topic);
      await workspace.bindBackupTopic(topic);
      await expectLater(
        workspace.bindBackupTopic((scope: topic.scope, topicId: 8)),
        throwsA(isA<StorageTransportException>()),
      );
      expect(await workspace.readGroup(), topic.scope);
      expect(await workspace.readBackupTopic(), topic);

      await workspace.auth.close();
      wire = _Wire();
      await workspace.start();
      wire.replies['getMe'] = {'@type': 'user', 'id': 43};
      final switched = workspace.auth.states.firstWhere(
        (state) => state.accountId == 43,
      );
      wire.auth('Ready');
      await switched.timeout(const Duration(seconds: 2));
      expect(await workspace.readGroup(), isNull);
      expect(await workspace.readBackupTopic(), isNull);
      await expectLater(
        workspace.forgetBackupTopic(topic),
        throwsA(isA<StorageTransportException>()),
      );

      await workspace.auth.close();
      final restarted = TelegramWorkspace(
        liveApproved: true,
        secrets: fixture.secrets,
        directories: fixture.directories,
      );
      addTearDown(restarted.auth.dispose);
      expect(await restarted.readBackupTopic(), topic);
      await selectChat(-15);
      expect(await restarted.readBackupTopic(), isNull);
      await expectLater(
        restarted.forgetBackupTopic(topic),
        throwsA(isA<StorageTransportException>()),
      );
      await selectChat(-12);
      await restarted.forgetBackupTopic(topic);
      expect(await restarted.readBackupTopic(), isNull);
    },
  );

  test(
    'reuses transport after network loss and retires it on reauthorization',
    () async {
      final wire = _Wire();
      final workspace = TelegramWorkspace(
        liveApproved: true,
        secrets: fixture.secrets,
        directories: fixture.directories,
        createClient: () => TdlibClient(() => wire),
      );
      addTearDown(workspace.auth.dispose);
      await workspace.configure(
        apiId: 1,
        apiHash: '00000000000000000000000000000000',
        autoOpen: false,
      );
      Future<void> identify() async {
        final ready = workspace.auth.states.firstWhere(
          (state) => state.onlineReady,
        );
        wire.replies['getMe'] = {'@type': 'user', 'id': 42};
        wire.auth('Ready');
        await ready.timeout(const Duration(seconds: 2));
      }

      final unavailable = throwsA(
        isA<StorageTransportException>().having(
          (error) => error.problem,
          'problem',
          StorageTransportProblem.unavailable,
        ),
      );
      void allowList() {
        wire.replies['getChats'] = {
          '@type': 'chats',
          'chat_ids': List.generate(50, (index) => index + 1),
        };
      }

      wire.connection('Ready');
      await identify();
      final first = workspace.storage!;
      final connectivity = <bool>[];
      final listener = workspace
          .connectivityFor(first)
          .listen(connectivity.add);
      addTearDown(listener.cancel);
      wire.connection('WaitingForNetwork');
      await Future<void>.delayed(Duration.zero);
      expect(workspace.auth.state.step, TelegramAuthStep.ready);
      expect(workspace.storage, isNull);
      await expectLater(first.listGroups(), unavailable);

      wire.connection('Ready');
      await Future<void>.delayed(Duration.zero);
      allowList();
      await first.listGroups();
      expect(wire.requests.where((r) => r['@type'] == 'getMe'), hasLength(1));
      expect(
        wire.requests.where(
          (r) => r['@type'] == 'setAuthenticationPhoneNumber',
        ),
        isEmpty,
      );

      wire.replies['getChats'] = {
        '@type': 'error',
        'code': 401,
        'message': 'AUTH_KEY_DUPLICATED',
      };
      final failed = workspace.auth.states.firstWhere(
        (state) => state.step == TelegramAuthStep.failed,
      );
      await expectLater(first.listGroups(), throwsException);
      expect(
        (await failed.timeout(const Duration(seconds: 2))).problem,
        TelegramAuthProblem.sessionRevoked,
      );
      final before = wire.requests.length;
      await expectLater(first.listGroups(), unavailable);
      expect(wire.requests, hasLength(before));
      expect(connectivity, [true, false, true, false]);
      expect(workspace.storage, isNull);
      expect(
        fixture.secrets.records.keys.any(
          (id) => id.namespace == DeviceSecretNamespace.telegramDatabase,
        ),
        isTrue,
      );
    },
  );

  test(
    'explicit offline startup skips an auto-open profile entirely',
    () async {
      await auth.start(fixture.profileId, offline: true, onlyAutoOpen: true);
      expect(fixture.wires, isEmpty);
      expect(fixture.directories.prepared, isFalse);
      expect(auth.state.step, TelegramAuthStep.offline);
    },
  );

  test(
    'uses TDLib steps and distinguishes incorrect and expired inputs',
    () async {
      final opened = auth.start(fixture.profileId);
      expect(auth.start(fixture.profileId), same(opened));
      await opened;
      final wire = fixture.wire;
      wire.auth('WaitPhoneNumber');
      await fixture.until(TelegramAuthStep.phone);
      await auth.submitPhone('+12025550100');
      expect(wire.requests.last['@type'], 'setAuthenticationPhoneNumber');

      wire.auth('WaitCode', {
        'code_info': {
          'type': {'@type': 'authenticationCodeTypeTelegramMessage'},
          'next_type': {'@type': 'authenticationCodeTypeSms'},
          'timeout': 4,
        },
      });
      await fixture.until(TelegramAuthStep.code);
      expect(auth.state.code?.delivery, TelegramCodeDelivery.telegram);
      expect(auth.resendCode, throwsStateError);
      fixture.now = fixture.now.add(const Duration(seconds: 4));
      await auth.resendCode();
      expect(wire.requests.last['@type'], 'resendAuthenticationCode');

      wire.replies['checkAuthenticationCode'] = {
        '@type': 'error',
        'code': 400,
        'message': 'PHONE_CODE_INVALID',
      };
      await auth.submitCode('0000');
      expect(auth.state.problem, TelegramAuthProblem.invalidCode);
      wire.replies['checkAuthenticationCode'] = {
        '@type': 'error',
        'code': 400,
        'message': 'PHONE_CODE_EXPIRED',
      };
      await auth.submitCode('0000');
      expect(auth.state.problem, TelegramAuthProblem.expiredCode);

      wire.auth('WaitPassword');
      await fixture.until(TelegramAuthStep.password);
      wire.replies['checkAuthenticationPassword'] = {
        '@type': 'error',
        'code': 400,
        'message': 'PASSWORD_HASH_INVALID',
      };
      await auth.submitPassword('sample password');
      expect(auth.state.problem, TelegramAuthProblem.invalidPassword);
      await auth.submitPassword('sample second password');

      wire.replies['getMe'] = {'@type': 'user', 'id': 42};
      wire.connection('Ready');
      wire.auth('Ready');
      await fixture.until(TelegramAuthStep.ready);
      expect(auth.state.accountId, 42);
      expect(auth.state.onlineReady, isTrue);
      expect(fixture.wires, hasLength(1));
    },
  );

  test(
    'cold start uses the same protected database key and skips input',
    () async {
      await auth.start(fixture.profileId);
      await Future<void>.delayed(Duration.zero);
      final firstParameters = fixture.wire.requests.single;
      expect(
        base64Decode(firstParameters['database_encryption_key']! as String),
        hasLength(32),
      );
      await auth.close();
      await auth.start(fixture.profileId, onlyAutoOpen: true);
      final wire = fixture.wire;
      wire.replies['getMe'] = {'@type': 'user', 'id': 42};
      wire.auth('Ready');
      await fixture.until(TelegramAuthStep.ready);
      expect(
        wire.requests.first,
        containsPair(
          'database_encryption_key',
          firstParameters['database_encryption_key'],
        ),
      );
      expect(
        wire.requests.first,
        containsPair(
          'database_directory',
          firstParameters['database_directory'],
        ),
      );
      expect(wire.requests.map((request) => request['@type']), [
        'setTdlibParameters',
        'getMe',
      ]);
    },
  );

  for (final reconnectBeforeFailure in [false, true]) {
    test(
      'retries account identification after reconnect (early reconnect: $reconnectBeforeFailure)',
      () async {
        await auth.start(fixture.profileId);
        final wire = fixture.wire..deferred.add('getMe');
        wire.connection('WaitingForNetwork');
        wire.auth('Ready');
        await Future<void>.delayed(Duration.zero);
        final previous = wire.requests.singleWhere(
          (r) => r['@type'] == 'getMe',
        );

        if (reconnectBeforeFailure) wire.connection('Ready');
        wire.respond(previous, {'@type': 'error', 'code': 503});
        if (!reconnectBeforeFailure) {
          await fixture.until(TelegramAuthStep.failed);
          expect(auth.state.problem, TelegramAuthProblem.network);
          wire.connection('Ready');
        }
        wire.connection('Ready');
        await Future<void>.delayed(Duration.zero);
        final lookups = wire.requests.where((r) => r['@type'] == 'getMe');
        expect(lookups, hasLength(2));
        expect(auth.state.accountId, isNull);
        wire.respond(lookups.last, {'@type': 'user', 'id': 42});
        await fixture.until(TelegramAuthStep.ready);
        expect(auth.state.accountId, 42);
        expect(auth.state.onlineReady, isTrue);
        expect(fixture.wires, hasLength(1));
        expect(
          wire.requests.where(
            (r) => r['@type'] == 'setAuthenticationPhoneNumber',
          ),
          isEmpty,
        );
      },
    );
  }

  test(
    'explicit restart retries a transient lookup on the same session once',
    () async {
      await auth.start(fixture.profileId);
      final wire = fixture.wire;
      wire.connection('Ready');
      wire.replies['getMe'] = {'@type': 'error', 'code': 503};
      wire.auth('Ready');
      await fixture.until(TelegramAuthStep.failed);
      wire.connection('Ready');
      await Future<void>.delayed(Duration.zero);
      expect(wire.requests.where((r) => r['@type'] == 'getMe'), hasLength(1));

      wire.replies['getMe'] = {'@type': 'user', 'id': 42};
      await Future.wait([
        auth.start(fixture.profileId),
        auth.start(fixture.profileId),
      ]);
      await fixture.until(TelegramAuthStep.ready);
      expect(auth.state.accountId, 42);
      expect(fixture.wires, hasLength(1));
      expect(wire.requests.where((r) => r['@type'] == 'getMe'), hasLength(2));
    },
  );

  test(
    'does not retry account identification after a session revocation',
    () async {
      await auth.start(fixture.profileId);
      final wire = fixture.wire;
      wire.replies['getMe'] = {
        '@type': 'error',
        'code': 401,
        'message': 'SESSION_REVOKED',
      };
      wire.connection('WaitingForNetwork');
      wire.auth('Ready');
      await fixture.until(TelegramAuthStep.failed);
      expect(auth.state.problem, TelegramAuthProblem.sessionRevoked);
      expect(auth.state.onlineReady, isFalse);
      expect(wire.requests.where((r) => r['@type'] == 'getMe'), hasLength(1));
      expect(wire.requests.last['@type'], 'close');
      await auth.start(fixture.profileId);
      await fixture.until(TelegramAuthStep.failed);
      expect(auth.state.problem, TelegramAuthProblem.sessionRevoked);
      expect(fixture.wires, hasLength(1));
    },
  );

  test('a restarted controller cannot reopen a revoked profile', () async {
    await auth.start(fixture.profileId);
    final wire = fixture.wire;
    wire.replies['getMe'] = {'@type': 'user', 'id': 42};
    wire.auth('Ready');
    await fixture.until(TelegramAuthStep.ready);
    wire.auth('WaitPhoneNumber');
    await fixture.until(TelegramAuthStep.failed);

    var starts = 0;
    final restarted = TelegramAuthController(
      profiles: fixture.profiles,
      createClient: () {
        starts++;
        return TdlibClient(() => _Wire());
      },
      systemLanguageCode: 'de',
      deviceModel: 'Synthetic fixture',
      appVersion: '0.0.0',
    );
    addTearDown(restarted.dispose);
    final blocked = restarted.states.firstWhere(
      (state) => state.problem == TelegramAuthProblem.sessionRevoked,
    );
    await restarted.start(fixture.profileId, onlyAutoOpen: true);
    await blocked.timeout(const Duration(seconds: 2));
    expect(starts, 0);
    expect(wire.requests.map((r) => r['@type']), isNot(contains('logOut')));
  });

  test('a late account reply cannot restore a revoked session', () async {
    await auth.start(fixture.profileId);
    final wire = fixture.wire..deferred.add('getMe');
    wire.connection('Ready');
    wire.auth('Ready');
    await Future<void>.delayed(Duration.zero);
    final previous = wire.requests.singleWhere((r) => r['@type'] == 'getMe');

    wire.auth('WaitPhoneNumber');
    wire.respond(previous, {'@type': 'user', 'id': 42});
    await fixture.until(TelegramAuthStep.failed);
    expect(auth.state.problem, TelegramAuthProblem.sessionRevoked);
    expect(auth.state.accountId, isNull);
    expect(wire.requests.where((r) => r['@type'] == 'getMe'), hasLength(1));
  });

  test(
    'offline logout persists and resumes before allowing online work',
    () async {
      await auth.start(fixture.profileId);
      fixture.wire.replies['getMe'] = {'@type': 'user', 'id': 42};
      fixture.wire.auth('Ready');
      fixture.wire.connection('WaitingForNetwork');
      await fixture.until(TelegramAuthStep.ready);
      await auth.logout();
      expect(auth.state.problem, TelegramAuthProblem.network);
      expect(
        (await fixture.profiles.getProfile(fixture.profileId))?.pendingLogout,
        isTrue,
      );
      expect(
        fixture.wire.requests.map((request) => request['@type']),
        isNot(contains('logOut')),
      );
      await auth.close();

      await auth.start(fixture.profileId);
      final wire = fixture.wire;
      wire.auth('Ready');
      await fixture.until(TelegramAuthStep.loggingOut);
      await Future<void>.delayed(Duration.zero);
      expect(wire.requests.last['@type'], 'logOut');
      expect(auth.state.onlineReady, isFalse);
      wire.auth('LoggingOut');
      await wire.finish();
      await fixture.until(TelegramAuthStep.offline);
      expect(
        (await fixture.profiles.getProfile(fixture.profileId))?.pendingLogout,
        isFalse,
      );
      expect(fixture.directories.prepared, isFalse);
      expect(
        fixture.secrets.records.keys.map((id) => id.namespace),
        isNot(contains(DeviceSecretNamespace.telegramDatabase)),
      );
    },
  );

  test(
    'online logout resolves only after TDLib closes and cleanup finishes',
    () async {
      await auth.start(fixture.profileId);
      final wire = fixture.wire;
      wire.replies['getMe'] = {'@type': 'user', 'id': 42};
      wire.auth('Ready');
      await fixture.until(TelegramAuthStep.ready);

      var finished = false;
      final pending = auth.logout().then((_) => finished = true);
      await fixture.until(TelegramAuthStep.loggingOut);
      await Future<void>.delayed(Duration.zero);
      expect(finished, isFalse);
      expect(fixture.directories.prepared, isTrue);

      wire.auth('LoggingOut');
      await wire.finish();
      await pending;
      expect(finished, isTrue);
      expect(fixture.directories.prepared, isFalse);
    },
  );

  test('missing database key prevents opening a native client', () async {
    await auth.start(fixture.profileId);
    await auth.close();
    fixture.secrets.records.removeWhere(
      (id, _) => id.namespace == DeviceSecretNamespace.telegramDatabase,
    );

    await auth.start(fixture.profileId);
    await fixture.until(TelegramAuthStep.failed);
    expect(auth.state.problem, TelegramAuthProblem.missingDatabaseKey);
    expect(fixture.wires, hasLength(1));
    expect(fixture.directories.prepared, isTrue);
  });

  test(
    'unsupported verification exposes the typed step without raw metadata',
    () async {
      await auth.start(fixture.profileId);
      fixture.wire.auth('WaitEmailCode', {
        'code_info': {'pattern': 'sample'},
      });
      await fixture.until(TelegramAuthStep.extraVerification);
      expect(auth.state.verificationStatus, TdlibAuthStep.emailCode);
      await auth.close();
      expect(auth.state.step, TelegramAuthStep.offline);
    },
  );
}
