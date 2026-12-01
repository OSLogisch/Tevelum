import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' show PlatformDispatcher;

import '../adapters/platform/device_secret_store.dart';
import '../adapters/platform/native_telegram_storage.dart';
import '../adapters/telegram/tdlib_client.dart';
import '../adapters/telegram/tdlib_storage_transport.dart';
import '../adapters/telegram/tdlib_text_chats.dart';
import '../adapters/telegram/telegram_auth_controller.dart';
import '../adapters/telegram/telegram_document_outbox.dart';
import '../adapters/telegram/telegram_profile_store.dart';
import '../adapters/telegram/telegram_connection_diagnostics.dart';
import 'storage_transport.dart';
import 'telegram_upload_jobs.dart';

/// Connects the account settings to one local Telegram profile.
final class TelegramWorkspace {
  TelegramWorkspace({
    required this.liveApproved,
    this.useTestDc = false,
    DeviceSecretStore secrets = const NativeDeviceSecretStore(),
    TelegramSessionDirectories directories =
        const NativeTelegramSessionDirectories(),
    TdlibClient Function()? createClient,
  }) : _secrets = secrets {
    _profiles = TelegramProfileStore(
      secrets: secrets,
      directories: directories,
    );
    auth = TelegramAuthController(
      profiles: _profiles,
      useTestDc: useTestDc,
      diagnostics: diagnostics,
      createClient: () {
        final client = (createClient ?? TdlibClient.native)();
        _client = client;
        return client;
      },
      onSessionClient: Platform.isIOS
          ? (client, files) {
              _documentOutbox = TelegramDocumentOutbox(
                client,
                Directory(files),
              );
            }
          : null,
      systemLanguageCode: PlatformDispatcher.instance.locale.toLanguageTag(),
      deviceModel: 'Tevelum (${Platform.operatingSystem})',
      appVersion: '0.1.0',
    );
  }

  bool _secondary = false;
  bool get usesSecondaryAccount => _secondary;

  bool _switching = false;
  bool _starting = false;
  final _verifiedSecondaryGroups = <int, Object>{};

  DeviceSecretId _accountSlot(String purpose) => DeviceSecretId(
    DeviceSecretNamespace.telegramProfile,
    '${useTestDc ? 'c2' : 'c1'}${purpose.padLeft(30, '0')}',
  );

  DeviceSecretId get _accountPreference => _accountSlot('1');

  Future<void> switchAccount({required bool secondary}) async {
    if (!liveApproved || secondary == _secondary) return;
    if (_switching ||
        _starting ||
        _selectingGroup ||
        TelegramUploadJobs.isRunning) {
      throw const StorageTransportException(
        StorageTransportProblem.unavailable,
      );
    }
    _switching = true;
    try {
      await auth.close();
      _verifiedSecondaryGroups.clear();
      await _secrets.write(
        _accountPreference,
        Uint8List.fromList([secondary ? 1 : 0]),
        access: DeviceSecretAccess.deviceBound,
      );
      _secondary = secondary;
      await _startSelected(onlyAutoOpen: false);
    } finally {
      _switching = false;
    }
  }

  DeviceSecretId get _pointer => _secondary
      ? _accountSlot('2')
      : DeviceSecretId(
          DeviceSecretNamespace.telegramProfile,
          useTestDc
              ? '11111111111111111111111111111111'
              : '00000000000000000000000000000000',
        );
  DeviceSecretId get _groupPointer => DeviceSecretId(
    DeviceSecretNamespace.telegramProfile,
    useTestDc
        ? '22222222222222222222222222222222'
        : 'ffffffffffffffffffffffffffffffff',
  );
  DeviceSecretId get _backupPointer => DeviceSecretId(
    DeviceSecretNamespace.telegramProfile,
    useTestDc
        ? '33333333333333333333333333333333'
        : 'eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee',
  );
  DeviceSecretId get _startupPreference => _secondary
      ? _accountSlot('3')
      : DeviceSecretId(
          DeviceSecretNamespace.telegramProfile,
          useTestDc
              ? '44444444444444444444444444444444'
              : 'dddddddddddddddddddddddddddddddd',
        );
  Future<List<String>> Function()? additionalVaultIds;
  bool _selectingGroup = false;
  static final _vaultShape = RegExp(r'^[0-9a-f]{30}$');

  DeviceSecretId _vaultPointer(String? id, {required bool backup}) {
    if (id == null) return backup ? _backupPointer : _groupPointer;
    if (id.length != 30 || !_vaultShape.hasMatch(id)) {
      throw ArgumentError.value(id, 'vaultId', 'Invalid vault identifier');
    }
    final prefix = useTestDc ? (backup ? 'b2' : 'b1') : (backup ? 'a2' : 'a1');
    return DeviceSecretId(DeviceSecretNamespace.telegramProfile, '$prefix$id');
  }

  Future<bool> _storageGroupContains(
    StorageScope scope, {
    String? except,
    bool skip = false,
  }) async {
    for (final id in [null, ...?await additionalVaultIds?.call()]) {
      if (skip && id == except) continue;
      final stored = await _readStoredGroup(id);
      if (stored?.chatId == scope.chatId) return true;
    }
    return false;
  }

  static final _profileShape = RegExp(r'^[0-9a-f]{32}$');

  final DeviceSecretStore _secrets;
  final diagnostics = TelegramConnectionDiagnostics();
  String connectionReport() => diagnostics.report(
    testDc: useTestDc,
    authorization: auth.state.step.name,
  );

  final bool liveApproved;
  final bool useTestDc;
  late final TelegramProfileStore _profiles;
  late final TelegramAuthController auth;
  final _bindings = StreamController<String?>.broadcast();
  Stream<String?> get bindingChanges => _bindings.stream;

  TdlibClient? _client;
  TelegramDocumentOutbox? _documentOutbox;

  TdlibTextChats? get textChats {
    final client = _client;
    final files = auth.readyFilesDirectory;
    final authorization = auth.readyAuthorization;
    if (!liveApproved ||
        !auth.state.onlineReady ||
        client == null ||
        files == null ||
        authorization == null) {
      return null;
    }
    return TdlibTextChats(
      client,
      mediaCache: Directory(files),
      documentOutbox: _documentOutbox,
      mayUseForum: (chatId) async {
        final accountId = auth.state.accountId;
        if (accountId == null) return false;
        final reserved = await _storageGroupContains((
          accountId: accountId,
          chatId: chatId,
        ));
        return identical(auth.readyAuthorization, authorization) &&
            auth.state.onlineReady &&
            !reserved;
      },
      isReady: () =>
          identical(client, _client) &&
          identical(auth.readyAuthorization, authorization) &&
          auth.state.onlineReady,
    );
  }

  StorageTransport? get storage => _storageForActiveAccount();

  TdlibStorageTransport? _storageForActiveAccount({bool verify = false}) {
    final client = _client;
    final accountId = auth.state.accountId;
    final files = auth.readyFilesDirectory;
    final authorization = auth.readyAuthorization;
    if (!liveApproved ||
        !auth.state.onlineReady ||
        client == null ||
        accountId == null ||
        files == null ||
        authorization == null) {
      return null;
    }
    return TdlibStorageTransport(
      client,
      accountId: accountId,
      isAccountReady: () =>
          identical(client, _client) &&
          identical(auth.readyAuthorization, authorization) &&
          auth.state.onlineReady &&
          auth.state.accountId == accountId,
      downloadCache: Directory(files),
      requiresAdministrator: _secondary,
      allowsChat: !_secondary || verify
          ? null
          : (chatId) =>
                identical(_verifiedSecondaryGroups[chatId], authorization),
    );
  }

  Stream<bool> connectivityFor(StorageTransport storage) =>
      Stream<bool>.multi((controller) {
        bool isReady() => storage is TdlibStorageTransport && storage.isReady;
        final subscription = auth.states.listen(
          (state) => controller.add(state.onlineReady && isReady()),
          onDone: controller.close,
        );
        controller.onCancel = subscription.cancel;
        controller.add(isReady());
      }).distinct();

  bool canReadGroup(StorageScope scope) =>
      _groupMatchesAccount(scope, auth.state.accountId);

  Stream<bool> groupVisibility(StorageScope scope) => auth.states
      .map((state) => _groupMatchesAccount(scope, state.accountId))
      .distinct();

  bool _groupMatchesAccount(StorageScope scope, int? account) =>
      liveApproved &&
      !_switching &&
      (account == null || account == scope.accountId) &&
      (!_secondary ||
          (account != null &&
              identical(
                _verifiedSecondaryGroups[scope.chatId],
                auth.readyAuthorization,
              ) &&
              auth.readyAuthorization != null));

  Future<StorageScope?> readGroup({String? vaultId}) async {
    final stored = await _readStoredGroup(vaultId);
    if (stored == null) return null;
    if (!_secondary) return canReadGroup(stored) ? stored : null;

    final accountId = auth.state.accountId;
    final authorization = auth.readyAuthorization;
    final transport = _storageForActiveAccount(verify: true);
    if (accountId == null || authorization == null || transport == null) {
      return null;
    }
    final scope = (accountId: accountId, chatId: stored.chatId);
    if (!identical(_verifiedSecondaryGroups[scope.chatId], authorization)) {
      try {
        if (!await transport.verifyAdministratorPair(scope, stored.accountId) ||
            !_secondary ||
            !identical(auth.readyAuthorization, authorization) ||
            await _readStoredGroup(vaultId) != stored) {
          return null;
        }
        _verifiedSecondaryGroups[scope.chatId] = authorization;
      } on StorageTransportException {
        return null;
      }
    }
    return canReadGroup(scope) ? scope : null;
  }

  Future<StorageScope?> _readStoredGroup(String? vaultId) async {
    if (!liveApproved) return null;
    final value = await _secrets.read(_vaultPointer(vaultId, backup: false));
    if (value == null) return null;
    try {
      if (value.length != 16) {
        throw const TelegramProfileException(
          TelegramProfileError.corruptRecord,
        );
      }
      final bytes = ByteData.sublistView(value);
      final accountId = bytes.getInt64(0, Endian.little);
      final chatId = bytes.getInt64(8, Endian.little);
      if (accountId <= 0 || chatId >= 0) {
        throw const TelegramProfileException(
          TelegramProfileError.corruptRecord,
        );
      }
      return (accountId: accountId, chatId: chatId);
    } finally {
      value.fillRange(0, value.length, 0);
    }
  }

  Future<void> selectGroup(
    StorageScope scope, {
    required Object authorization,
    String? vaultId,
  }) async {
    if (_selectingGroup || _secondary || _switching) {
      throw const StorageTransportException(StorageTransportProblem.outOfScope);
    }
    _selectingGroup = true;
    try {
      bool canSelect() =>
          auth.state.onlineReady &&
          auth.state.accountId == scope.accountId &&
          identical(auth.readyAuthorization, authorization);
      final active = storage;
      if (active == null || !canSelect()) {
        throw const StorageTransportException(
          StorageTransportProblem.outOfScope,
        );
      }
      final verified = await active.inspectGroup(scope);
      if (verified.scope != scope ||
          await _storageGroupContains(scope, except: vaultId, skip: true) ||
          !canSelect()) {
        throw const StorageTransportException(
          StorageTransportProblem.outOfScope,
        );
      }
      final raw = Uint8List(16);
      ByteData.sublistView(raw)
        ..setInt64(0, scope.accountId, Endian.little)
        ..setInt64(8, scope.chatId, Endian.little);
      try {
        await _secrets.write(
          _vaultPointer(vaultId, backup: false),
          raw,
          access: DeviceSecretAccess.deviceBound,
        );
        _bindings.add(vaultId);
      } finally {
        raw.fillRange(0, raw.length, 0);
      }
    } finally {
      _selectingGroup = false;
    }
  }

  Future<StorageTopicRef?> readBackupTopic({String? vaultId}) async {
    final group = await readGroup(vaultId: vaultId);
    if (group == null) return null;
    final raw = await _secrets.read(_vaultPointer(vaultId, backup: true));
    if (raw == null) return null;
    try {
      if (raw.length != 24) {
        throw const TelegramProfileException(
          TelegramProfileError.corruptRecord,
        );
      }
      final bytes = ByteData.sublistView(raw);
      final scope = (
        accountId: bytes.getInt64(0, Endian.little),
        chatId: bytes.getInt64(8, Endian.little),
      );
      final topicId = bytes.getInt64(16, Endian.little);
      if (topicId <= 0 || scope.accountId <= 0 || scope.chatId >= 0) {
        throw const TelegramProfileException(
          TelegramProfileError.corruptRecord,
        );
      }
      final stored = await _readStoredGroup(vaultId);
      return scope == stored && scope.chatId == group.chatId
          ? (scope: group, topicId: topicId)
          : null;
    } finally {
      raw.fillRange(0, raw.length, 0);
    }
  }

  Future<void> bindBackupTopic(StorageTopicRef topic, {String? vaultId}) async {
    final existing = await readBackupTopic(vaultId: vaultId);
    if (topic.topicId <= 0 ||
        (existing != null && existing != topic) ||
        topic.scope != await readGroup(vaultId: vaultId) ||
        !auth.state.onlineReady ||
        topic.scope.accountId != auth.state.accountId) {
      throw const StorageTransportException(StorageTransportProblem.outOfScope);
    }
    if (existing == topic) return;
    final stored = await _readStoredGroup(vaultId);
    if (stored == null || stored.chatId != topic.scope.chatId) {
      throw const StorageTransportException(StorageTransportProblem.outOfScope);
    }
    final raw = Uint8List(24);
    ByteData.sublistView(raw)
      ..setInt64(0, stored.accountId, Endian.little)
      ..setInt64(8, topic.scope.chatId, Endian.little)
      ..setInt64(16, topic.topicId, Endian.little);
    try {
      await _secrets.write(
        _vaultPointer(vaultId, backup: true),
        raw,
        access: DeviceSecretAccess.deviceBound,
      );
      _bindings.add(vaultId);
    } finally {
      raw.fillRange(0, raw.length, 0);
    }
  }

  Future<void> bindRecoveredVault(
    StorageTopicRef topic, {
    required String vaultId,
    required Object authorization,
  }) async {
    final group = _vaultPointer(vaultId, backup: false);
    final backup = _vaultPointer(vaultId, backup: true);
    if (await _secrets.read(group) != null ||
        await _secrets.read(backup) != null) {
      throw const StorageTransportException(StorageTransportProblem.outOfScope);
    }
    await selectGroup(
      topic.scope,
      authorization: authorization,
      vaultId: vaultId,
    );
    try {
      if (!identical(auth.readyAuthorization, authorization)) {
        throw const StorageTransportException(
          StorageTransportProblem.outOfScope,
        );
      }
      await bindBackupTopic(topic, vaultId: vaultId);
    } on Object {
      try {
        await _secrets.delete(backup);
      } finally {
        await _secrets.delete(group);
      }
      rethrow;
    }
  }

  Future<void> forgetBackupTopic(
    StorageTopicRef topic, {
    String? vaultId,
  }) async {
    if (await readBackupTopic(vaultId: vaultId) != topic) {
      throw const StorageTransportException(StorageTransportProblem.outOfScope);
    }
    await _secrets.delete(_vaultPointer(vaultId, backup: true));
    _bindings.add(vaultId);
  }

  Future<String?> _selected() async {
    final raw = await _secrets.read(_pointer);
    if (raw == null) return null;
    try {
      final id = ascii.decode(raw);
      if (id.length != 32 ||
          !_profileShape.hasMatch(id) ||
          id == _pointer.scope ||
          id == _groupPointer.scope ||
          id == _backupPointer.scope ||
          id == _startupPreference.scope) {
        throw const TelegramProfileException(
          TelegramProfileError.corruptRecord,
        );
      }
      return id;
    } finally {
      raw.fillRange(0, raw.length, 0);
    }
  }

  Future<bool> hasProfile() async {
    if (!liveApproved) return false;
    final id = await _selected();
    return id != null && await _profiles.getProfile(id) != null;
  }

  Future<bool?> autoOpen() async {
    if (!liveApproved) return null;
    final id = await _selected();
    if (id == null) return null;
    final profile = await _profiles.getProfile(id);
    if (profile == null) return null;
    return await _autoOpenOverride(id) ?? profile.autoOpen;
  }

  Future<bool?> _autoOpenOverride(String id) async {
    final raw = await _secrets.read(_startupPreference);
    if (raw == null) return null;
    try {
      if (raw.length != 33 || raw.last > 1) {
        throw const TelegramProfileException(
          TelegramProfileError.corruptRecord,
        );
      }
      final storedId = ascii.decode(Uint8List.sublistView(raw, 0, 32));
      if (!_profileShape.hasMatch(storedId)) {
        throw const TelegramProfileException(
          TelegramProfileError.corruptRecord,
        );
      }
      return storedId == id ? raw.last == 1 : null;
    } finally {
      raw.fillRange(0, raw.length, 0);
    }
  }

  Future<void> setAutoOpen(bool enabled) async {
    if (!liveApproved) return;
    final id = await _selected();
    if (id == null || await _profiles.getProfile(id) == null) {
      throw const TelegramProfileException(TelegramProfileError.missingProfile);
    }
    final raw = Uint8List.fromList([...ascii.encode(id), enabled ? 1 : 0]);
    try {
      await _secrets.write(
        _startupPreference,
        raw,
        access: DeviceSecretAccess.deviceBound,
      );
    } finally {
      raw.fillRange(0, raw.length, 0);
    }
  }

  Future<void> workOffline() async {
    try {
      await setAutoOpen(false);
    } finally {
      await auth.close();
    }
  }

  Future<void> start({bool offline = false, bool onlyAutoOpen = false}) async {
    if (!liveApproved || offline || _switching || _starting) return;
    _starting = true;
    try {
      final preference = await _secrets.read(_accountPreference);
      if (preference != null) {
        try {
          if (preference.length != 1 || preference.single > 1) {
            throw const TelegramProfileException(
              TelegramProfileError.corruptRecord,
            );
          }
          _secondary = preference.single == 1;
        } finally {
          preference.fillRange(0, preference.length, 0);
        }
      }
      await _startSelected(onlyAutoOpen: onlyAutoOpen);
    } finally {
      _starting = false;
    }
  }

  Future<void> _startSelected({required bool onlyAutoOpen}) async {
    diagnostics.begin();
    try {
      diagnostics.step(TelegramSetupStage.readProfilePointer);
      final id = await _selected();
      if (id == null) return;
      diagnostics.step(TelegramSetupStage.readProfile);
      final profile = await _profiles.getProfile(id);
      if (profile == null) return;
      if (onlyAutoOpen && !(await _autoOpenOverride(id) ?? profile.autoOpen))
        return;
      await auth.start(id);
    } on Object catch (error) {
      diagnostics.fail(error);
      rethrow;
    }
  }

  Future<void> configure({
    required int apiId,
    required String apiHash,
    required bool autoOpen,
  }) async {
    if (!liveApproved) return;
    diagnostics.begin();
    diagnostics.step(TelegramSetupStage.validateCredentials);
    final hash = apiHash.trim();
    try {
      if (!TelegramProfileStore.validConfiguration(apiId, hash)) {
        throw const TelegramProfileException(
          TelegramProfileError.invalidConfiguration,
        );
      }
      diagnostics.step(TelegramSetupStage.readProfilePointer);
      var id = await _selected();
      if (id == null) {
        do {
          id = _profiles.newProfileId();
        } while (id == _pointer.scope ||
            id == _groupPointer.scope ||
            id == _backupPointer.scope ||
            id == _startupPreference.scope);
        final raw = Uint8List.fromList(ascii.encode(id));
        try {
          diagnostics.step(TelegramSetupStage.saveProfilePointer);
          await _secrets.write(
            _pointer,
            raw,
            access: DeviceSecretAccess.deviceBound,
          );
        } finally {
          raw.fillRange(0, raw.length, 0);
        }
      }
      await _profiles.configure(
        id,
        apiId: apiId,
        apiHash: hash,
        onStage: diagnostics.step,
        autoOpen: autoOpen,
      );
      await auth.start(id);
    } on Object catch (error) {
      diagnostics.fail(error);
      rethrow;
    }
  }

  Future<void> removeLocalSession({bool forgetConfiguration = false}) async {
    if (!liveApproved) return;
    final id = await _selected();
    if (id == null) return;
    await auth.removeLocalSession(id, forgetConfiguration: forgetConfiguration);
    if (forgetConfiguration) {
      await _secrets.delete(_startupPreference);
      if (!_secondary) {
        for (final vaultId in [null, ...?await additionalVaultIds?.call()]) {
          await _secrets.delete(_vaultPointer(vaultId, backup: true));
          await _secrets.delete(_vaultPointer(vaultId, backup: false));
        }
      }
      await _secrets.delete(_pointer);
    }
  }
}
