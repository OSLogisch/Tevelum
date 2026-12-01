import 'dart:async';
import 'dart:convert';

import '../platform/device_secret_store.dart';
import 'tdlib_client.dart';
import 'telegram_profile_store.dart';
import 'telegram_connection_diagnostics.dart';

enum TelegramAuthStep {
  offline,
  opening,
  phone,
  qr,
  code,
  password,
  extraVerification,
  ready,
  loggingOut,
  closing,
  failed,
}

enum TelegramConnection { unknown, offline, connecting, online }

enum TelegramAuthProblem {
  network,
  unlockCancelled,
  secretStore,
  missingDatabaseKey,
  invalidDatabaseKey,
  profileInUse,
  profileUnavailable,
  sessionRevoked,
  invalidPhone,
  invalidCode,
  expiredCode,
  invalidPassword,
  timeout,
  logoutPending,
  requestFailed,
  nativeTdlib,
  parametersRejected,
}

enum TelegramCodeDelivery { telegram, sms, call, fragment, firebase, other }

final class TelegramCodeInfo {
  const TelegramCodeInfo(this.delivery, this.resendAt);

  final TelegramCodeDelivery delivery;
  final DateTime? resendAt;
}

final class TelegramAuthState {
  const TelegramAuthState(
    this.step, {
    this.connection = TelegramConnection.unknown,
    this.problem,
    this.code,
    this.accountId,
    this.verificationStatus,
    this.qrLink,
  });

  final TelegramAuthStep step;
  final TelegramConnection connection;
  final TelegramAuthProblem? problem;
  final TelegramCodeInfo? code;
  final int? accountId;
  final TdlibAuthStep? verificationStatus;
  final String? qrLink;

  bool get onlineReady =>
      step == TelegramAuthStep.ready && connection == TelegramConnection.online;
}

typedef TelegramClientFactory = TdlibClient Function();

/// Owns authorization and the local lease for one selected Telegram profile.
/// It has no dependency on a TVL vault or its keys.
final class TelegramAuthController {
  TelegramAuthController({
    required TelegramProfileStore profiles,
    required TelegramClientFactory createClient,
    required this.systemLanguageCode,
    required this.deviceModel,
    required this.appVersion,
    this.useTestDc = false,
    this.diagnostics,
    this.onSessionClient,
    DateTime Function()? now,
  }) : _profiles = profiles,
       _createClient = createClient,
       _now = now ?? DateTime.now;

  final TelegramProfileStore _profiles;
  final TelegramClientFactory _createClient;
  final DateTime Function() _now;
  final String systemLanguageCode;
  final String deviceModel;
  final String appVersion;
  final bool useTestDc;
  final TelegramConnectionDiagnostics? diagnostics;
  final void Function(TdlibClient client, String filesDirectory)?
  onSessionClient;
  final _states = StreamController<TelegramAuthState>.broadcast();
  var _state = const TelegramAuthState(TelegramAuthStep.offline);
  _AuthRun? _run;
  bool _disposed = false;
  bool? _appForeground;
  final _revokedProfiles = <String>{};

  TelegramAuthState get state => _state;
  Stream<TelegramAuthState> get states => _states.stream;

  bool get inputAwaitingTdlib {
    final run = _run;
    return run != null && run.timedOutInputGeneration == run.authGeneration;
  }

  ({String text, int minAge})? get testRegistrationTerms =>
      useTestDc && state.verificationStatus == TdlibAuthStep.registration
      ? _run?.registrationTerms
      : null;

  /// Identity of the verified authorization, stable across connection loss.
  Object? get readyAuthorization =>
      _state.step == TelegramAuthStep.ready ? _run?.identification : null;

  String? get readyFilesDirectory {
    if (!_state.onlineReady) return null;
    return _run?.session?.filesDirectory;
  }

  /// Publishes this device's normal app presence for the verified session.
  void setAppForeground(bool foreground) {
    if (_disposed) return;
    _appForeground = foreground;
    final run = _run;
    if (run != null) unawaited(_reportPresence(run, foreground));
  }

  Future<void> _reportPresence(_AuthRun run, bool online) async {
    final client = run.client;
    if (client == null ||
        !identical(run, _run) ||
        !run.authorized ||
        run.stopping ||
        readyAuthorization == null ||
        (online && run.pendingLogout) ||
        run.requestedPresence?.online == online) {
      return;
    }
    final attempt = Object();
    run.requestedPresence = (online: online, attempt: attempt);
    if (online) run.presenceMayBeOnline = true;
    try {
      final reply = await client.request({
        '@type': 'setOption',
        'name': 'online',
        'value': {'@type': 'optionValueBoolean', 'value': online},
      }, timeout: const Duration(seconds: 2));
      if (reply['@type'] == 'ok') {
        if (identical(run.requestedPresence?.attempt, attempt)) {
          run.presenceMayBeOnline = online;
        }
        return;
      }
    } on Object {
      // A later lifecycle or connection event can report presence again.
    }
    if (identical(run.requestedPresence?.attempt, attempt)) {
      run.requestedPresence = null;
    }
  }

  /// Pass [offline] for explicit local-only startup. Even the factory and
  /// protected profile store are untouched on that path.
  Future<void> start(
    String profileId, {
    bool offline = false,
    bool onlyAutoOpen = false,
  }) {
    if (_disposed) throw StateError('Telegram controller is disposed');
    if (offline) return Future<void>.value();
    final current = _run;
    if (current != null) {
      if (current.profileId != profileId) {
        throw StateError('Another Telegram profile is active');
      }
      if (!onlyAutoOpen && current.connection != TelegramConnection.offline) {
        _retryIdentification(current);
      }
      return current.opened.future;
    }
    if (_revokedProfiles.contains(profileId)) {
      _publish(
        TelegramAuthStep.failed,
        problem: TelegramAuthProblem.sessionRevoked,
      );
      return Future<void>.value();
    }
    final run = _AuthRun(profileId);
    _run = run;
    _publish(TelegramAuthStep.opening);
    unawaited(_open(run, onlyAutoOpen: onlyAutoOpen));
    return run.opened.future;
  }

  Future<void> _open(_AuthRun run, {required bool onlyAutoOpen}) async {
    try {
      if (onlyAutoOpen) {
        final profile = await _profiles.getProfile(run.profileId);
        if (profile?.autoOpen != true || run.stopping) {
          _publish(TelegramAuthStep.offline);
          return;
        }
      }
      final session = await _profiles.openSession(
        run.profileId,
        onStage: diagnostics?.step,
      );
      run.session = session;
      run.pendingLogout = session.pendingLogout;
      if (run.stopping) return;
      diagnostics?.step(TelegramSetupStage.openFfi);
      final client = _createClient();
      run.client = client;
      onSessionClient?.call(client, session.filesDirectory);
      run.revocations = client.sessionRevocations.listen((_) => _revoke(run));
      run.updates = client.updates.listen((event) => _update(run, event));
      run.authorization = client.authorizationStates.listen(
        (event) => _authorization(run, event),
        onDone: () {
          if (_run == run && !run.stopping) {
            unawaited(
              _shutdown(
                run,
                TelegramAuthStep.failed,
                problem: TelegramAuthProblem.requestFailed,
              ),
            );
          }
        },
      );
      await client.start();
    } on TelegramProfileException catch (error) {
      diagnostics?.fail(error);
      _publish(
        TelegramAuthStep.failed,
        problem: switch (error.code) {
          TelegramProfileError.missingDatabaseKey =>
            TelegramAuthProblem.missingDatabaseKey,
          TelegramProfileError.sessionInUse => TelegramAuthProblem.profileInUse,
          TelegramProfileError.sessionRevoked =>
            TelegramAuthProblem.sessionRevoked,
          _ => TelegramAuthProblem.profileUnavailable,
        },
      );
    } on DeviceSecretStoreException catch (error) {
      diagnostics?.fail(error);
      _publish(
        TelegramAuthStep.failed,
        problem: error.code == DeviceSecretStoreError.unlockCancelled
            ? TelegramAuthProblem.unlockCancelled
            : TelegramAuthProblem.secretStore,
      );
    } on Object catch (error) {
      diagnostics?.fail(error);
      _publish(
        TelegramAuthStep.failed,
        problem: error is TdlibUnavailable
            ? TelegramAuthProblem.nativeTdlib
            : TelegramAuthProblem.requestFailed,
      );
    } finally {
      if (state.step == TelegramAuthStep.failed ||
          state.step == TelegramAuthStep.offline) {
        if (!run.stopping) {
          unawaited(_shutdown(run, state.step, problem: state.problem));
        }
      }
      run.opened.complete();
    }
  }

  void _update(_AuthRun run, TdlibJson update) {
    if (_run != run) return;
    switch (update['@type']) {
      case 'updateConnectionState':
        final connection = _type(update['state']);
        final previous = run.connection;
        run.connection = switch (connection) {
          'connectionStateWaitingForNetwork' => TelegramConnection.offline,
          'connectionStateConnecting' ||
          'connectionStateConnectingToProxy' ||
          'connectionStateUpdating' => TelegramConnection.connecting,
          'connectionStateReady' => TelegramConnection.online,
          _ => TelegramConnection.unknown,
        };
        final reconnected =
            previous != TelegramConnection.online &&
            run.connection == TelegramConnection.online;
        if (reconnected) run.onlineTransitions++;
        if (!run.stopping) {
          _publish(
            state.step,
            problem: state.problem,
            code: state.code,
            accountId: state.accountId,
            verificationStatus: state.verificationStatus,
            qrLink: state.qrLink,
          );
          if (run.pendingLogout &&
              run.authorized &&
              run.connection == TelegramConnection.online) {
            unawaited(_requestLogout(run));
          } else if (reconnected) {
            _retryIdentification(run);
          }
        }
    }
  }

  void _revoke(_AuthRun run) {
    if (_run != run || run.logoutConfirmed || run.revocation != null) return;
    _revokedProfiles.add(run.profileId);
    run.identification = null;
    run.revocation = _persistRevocation(run);
    unawaited(
      _shutdown(
        run,
        TelegramAuthStep.failed,
        problem: TelegramAuthProblem.sessionRevoked,
      ),
    );
  }

  Future<void> _persistRevocation(_AuthRun run) async {
    try {
      await run.session!.markRevoked();
    } on Exception catch (error) {
      diagnostics?.fail(error);
      run.revocationPersistenceFailed = true;
    }
  }

  void _authorization(_AuthRun run, TdlibAuthState value) {
    if (_run != run) return;
    final step = value.step;
    final previousStep = run.tdlibStep;
    run.tdlibStep = step;
    if (step != previousStep) {
      run.authGeneration++;
      diagnostics?.tdlibAuthorization(step);
    }
    if (step == TdlibAuthStep.closed) {
      final remove = run.sawLoggingOut && run.logoutSent;
      if (remove) run.logoutConfirmed = true;
      if (!remove && !run.stopping && (run.authorized || run.sawLoggingOut)) {
        _revoke(run);
        return;
      }
      final problem = run.pendingLogout && !remove
          ? TelegramAuthProblem.logoutPending
          : null;
      if (!run.stopping) {
        unawaited(
          _shutdown(
            run,
            problem == null
                ? TelegramAuthStep.offline
                : TelegramAuthStep.failed,
            problem: problem,
          ),
        );
      }
      return;
    }
    if (step == TdlibAuthStep.loggingOut) {
      run.sawLoggingOut = true;
    }
    if (run.stopping) return;
    if ((step == TdlibAuthStep.loggingOut && !run.logoutSent) ||
        (step != TdlibAuthStep.ready &&
            (step != TdlibAuthStep.parameters || run.authorized) &&
            step != TdlibAuthStep.closing &&
            step != TdlibAuthStep.loggingOut &&
            (run.authorized || run.session!.wasAuthorized))) {
      _revoke(run);
      return;
    }
    if (step != TdlibAuthStep.ready &&
        step != TdlibAuthStep.loggingOut &&
        step != TdlibAuthStep.closing) {
      run.authorized = false;
      run.identification = null;
      run.identificationRetryPending = false;
    }
    switch (step) {
      case TdlibAuthStep.parameters:
        if (!run.parametersSent) {
          run.parametersSent = true;
          unawaited(_setParameters(run));
        }
      case TdlibAuthStep.phoneNumber:
        diagnostics?.step(TelegramSetupStage.waitForPhone);
        if (run.pendingLogout) {
          _publish(
            TelegramAuthStep.failed,
            problem: TelegramAuthProblem.logoutPending,
          );
        } else {
          _publish(TelegramAuthStep.phone);
        }
      case TdlibAuthStep.code:
        _publish(TelegramAuthStep.code, code: _readCodeInfo(value));
      case TdlibAuthStep.password:
        _publish(TelegramAuthStep.password);
      case TdlibAuthStep.ready:
        if (run.authorized) return;
        run.authorized = true;
        _publish(TelegramAuthStep.opening);
        if (run.pendingLogout) {
          _publish(TelegramAuthStep.loggingOut);
          unawaited(_requestLogout(run));
        } else {
          final identification = Object();
          run.identification = identification;
          unawaited(_identifyAccount(run, identification));
        }
      case TdlibAuthStep.loggingOut:
        _publish(
          TelegramAuthStep.loggingOut,
          problem: run.pendingLogout
              ? null
              : TelegramAuthProblem.sessionRevoked,
        );
      case TdlibAuthStep.closing:
        _publish(TelegramAuthStep.closing);
      case TdlibAuthStep.closed:
        break;
      case TdlibAuthStep.registration:
        run.registrationTerms = value.registrationTerms;
        _publish(TelegramAuthStep.extraVerification, verificationStatus: step);
      case TdlibAuthStep.otherDevice:
        final link = value.qrLink;
        final valid =
            link != null &&
            link.length <= 512 &&
            RegExp(r'^tg://login[?]token=[A-Za-z0-9_-]+={0,2}$').hasMatch(link);
        _publish(TelegramAuthStep.qr, qrLink: valid ? link : null);
      case TdlibAuthStep.emailAddress:
      case TdlibAuthStep.emailCode:
      case TdlibAuthStep.premiumPurchase:
      case TdlibAuthStep.unsupported:
        _publish(TelegramAuthStep.extraVerification, verificationStatus: step);
    }
  }

  Future<void> _setParameters(_AuthRun run) async {
    await run.opened.future;
    if (run.stopping) return;
    final session = run.session!;
    diagnostics?.step(TelegramSetupStage.setTdlibParameters);
    try {
      await run.client!.request({
        '@type': 'setTdlibParameters',
        'use_test_dc': useTestDc,
        'database_directory': session.databaseDirectory,
        'files_directory': session.filesDirectory,
        'database_encryption_key': base64Encode(session.databaseKey),
        'use_file_database': true,
        'use_chat_info_database': true,
        'use_message_database': true,
        'use_secret_chats': false,
        'api_id': session.config.apiId,
        'api_hash': session.config.apiHash,
        'system_language_code': systemLanguageCode,
        'device_model': deviceModel,
        'application_version': appVersion,
      });
    } on TdlibRequestError catch (error) {
      diagnostics?.fail(error);
      if (!run.stopping) {
        unawaited(
          _shutdown(
            run,
            TelegramAuthStep.failed,
            problem: error.authProblem == null
                ? TelegramAuthProblem.parametersRejected
                : _failure(error),
          ),
        );
      }
    } on Object catch (error) {
      diagnostics?.fail(error);
      if (!run.stopping) {
        unawaited(
          _shutdown(run, TelegramAuthStep.failed, problem: _failure(error)),
        );
      }
    }
  }

  Future<void> _identifyAccount(_AuthRun run, Object identification) async {
    await run.opened.future;
    if (!_canIdentify(run, identification)) return;
    final onlineTransitions = run.onlineTransitions;
    try {
      await run.session!.markAuthorized();
      if (!_canIdentify(run, identification)) return;
      final me = await run.client!.request({'@type': 'getMe'});
      if (!_canIdentify(run, identification)) return;
      final id = me['id'];
      if (me['@type'] != 'user' || id is! int || id <= 0) {
        _publish(
          TelegramAuthStep.failed,
          problem: TelegramAuthProblem.requestFailed,
        );
        return;
      }
      _publish(TelegramAuthStep.ready, accountId: id);
    } on Exception catch (error) {
      if (!_canIdentify(run, identification)) return;
      final problem = _failure(error);
      if (problem == TelegramAuthProblem.sessionRevoked) {
        _revoke(run);
        return;
      }
      run.identificationRetryPending =
          error is TimeoutException ||
          error is TdlibUnavailable ||
          error is TdlibRequestError &&
              error.authProblem == null &&
              error.code >= 500 &&
              error.code < 600;
      if (run.identificationRetryPending &&
          run.connection == TelegramConnection.online &&
          run.onlineTransitions != onlineTransitions) {
        _retryIdentification(run);
        return;
      }
      _publish(TelegramAuthStep.failed, problem: problem);
    }
  }

  void _retryIdentification(_AuthRun run) {
    final identification = run.identification;
    if (!run.identificationRetryPending ||
        identification == null ||
        !_canIdentify(run, identification))
      return;
    run.identificationRetryPending = false;
    _publish(TelegramAuthStep.opening);
    unawaited(_identifyAccount(run, identification));
  }

  bool _canIdentify(_AuthRun run, Object identification) =>
      identical(_run, run) &&
      identical(run.identification, identification) &&
      !run.stopping &&
      run.authorized &&
      !run.pendingLogout &&
      state.step != TelegramAuthStep.loggingOut &&
      state.step != TelegramAuthStep.closing;

  Future<void> requestQrLogin() => _submit(TelegramAuthStep.phone, {
    '@type': 'requestQrCodeAuthentication',
    'other_user_ids': <int>[],
  });

  Future<void> submitPhone(String phone) => _submit(
    TelegramAuthStep.phone,
    {'@type': 'setAuthenticationPhoneNumber', 'phone_number': phone},
    invalid:
        !(useTestDc
                ? RegExp(r'^\+99966[1-3]\d{4}$')
                : RegExp(r'^\+[1-9]\d{1,14}$'))
            .hasMatch(phone)
        ? TelegramAuthProblem.invalidPhone
        : null,
  );

  Future<void> submitCode(String code) => _submit(TelegramAuthStep.code, {
    '@type': 'checkAuthenticationCode',
    'code': code,
  });

  Future<void> submitPassword(String password) => _submit(
    TelegramAuthStep.password,
    {'@type': 'checkAuthenticationPassword', 'password': password},
  );

  Future<void> registerTestAccount() {
    if (testRegistrationTerms == null) {
      throw StateError('Telegram is not waiting for a test registration');
    }
    return _submit(TelegramAuthStep.extraVerification, {
      '@type': 'registerUser',
      'first_name': 'Tevelum',
      'last_name': 'Test',
      'disable_notification': true,
    });
  }

  Future<void> resendCode() {
    final resendAt = state.code?.resendAt;
    if (resendAt == null || _now().isBefore(resendAt)) {
      throw StateError('Telegram has not offered a code resend');
    }
    return _submit(TelegramAuthStep.code, {
      '@type': 'resendAuthenticationCode',
      'reason': {'@type': 'resendCodeReasonUserRequest'},
    });
  }

  Future<void> _submit(
    TelegramAuthStep step,
    TdlibJson request, {
    TelegramAuthProblem? invalid,
  }) async {
    final run = _run;
    if (run == null ||
        state.step != step ||
        run.stopping ||
        run.pendingLogout) {
      throw StateError('Telegram is not waiting for this input');
    }
    if (run.inputPending || inputAwaitingTdlib) {
      throw StateError('Telegram input is already pending');
    }
    final generation = run.authGeneration;
    final code = state.code;
    final verification = state.verificationStatus;
    if (invalid != null) {
      _publish(
        step,
        problem: invalid,
        code: code,
        verificationStatus: verification,
      );
      return;
    }
    run.inputPending = true;
    _publish(step, code: code, verificationStatus: verification);
    try {
      await run.client!.request(request);
    } on Exception catch (error) {
      diagnostics?.authInputFailure(error);
      if (error is TimeoutException) run.timedOutInputGeneration = generation;
      if (!run.stopping &&
          state.step == step &&
          run.authGeneration == generation) {
        _publish(
          step,
          problem: _failure(error),
          code: code,
          verificationStatus: verification,
        );
      }
    } finally {
      run.inputPending = false;
      request.clear();
    }
  }

  Future<void> logout() async {
    final run = _run;
    final session = run?.session;
    if (run == null || session == null || run.stopping) {
      throw StateError('No active Telegram session');
    }
    if (!run.authorized) {
      throw StateError('Telegram session is not authorized');
    }
    if (!run.pendingLogout) {
      await (run.persistingLogout ??= _persistLogout(run, session));
    }
    if (run.stopping) return;
    final presence = run.presenceMayBeOnline
        ? _reportPresence(run, false)
        : null;
    _publish(TelegramAuthStep.loggingOut);
    await presence;
    if (await _requestLogout(run)) {
      try {
        await run.terminated.future.timeout(const Duration(seconds: 30));
      } on TimeoutException {
        if (!run.stopping) {
          _publish(
            TelegramAuthStep.loggingOut,
            problem: TelegramAuthProblem.logoutPending,
          );
        }
      }
    }
  }

  Future<void> _persistLogout(_AuthRun run, TelegramSession session) async {
    try {
      await session.markLogoutPending();
      run.pendingLogout = true;
    } finally {
      run.persistingLogout = null;
    }
  }

  Future<bool> _requestLogout(_AuthRun run) async {
    await run.opened.future;
    if (run.stopping || !run.authorized) return run.logoutConfirmed;
    if (run.logoutSent) return true;
    if (run.connection == TelegramConnection.offline) {
      _publish(
        TelegramAuthStep.loggingOut,
        problem: TelegramAuthProblem.network,
      );
      return false;
    }
    run.logoutSent = true;
    try {
      await run.client!.request({'@type': 'logOut'});
      return true;
    } on Exception catch (error) {
      if (run.sawLoggingOut) return true;
      run.logoutSent = false;
      if (!run.stopping) {
        _publish(TelegramAuthStep.loggingOut, problem: _failure(error));
      }
      return false;
    }
  }

  Future<void> close() {
    final run = _run;
    return run == null
        ? Future<void>.value()
        : _shutdown(run, TelegramAuthStep.offline);
  }

  Future<void> removeLocalSession(
    String profileId, {
    bool forgetConfiguration = false,
  }) async {
    if (_run?.profileId == profileId) await close();
    await _profiles.removeLocalSession(
      profileId,
      forgetConfiguration: forgetConfiguration,
    );
    _revokedProfiles.remove(profileId);
  }

  Future<void> dispose() async {
    _disposed = true;
    await close();
    await _states.close();
  }

  Future<void> _shutdown(
    _AuthRun run,
    TelegramAuthStep lastStep, {
    TelegramAuthProblem? problem,
  }) {
    final closing = run.closing;
    if (closing != null) return closing;
    final presence = run.presenceMayBeOnline && run.revocation == null
        ? _reportPresence(run, false)
        : null;
    run.stopping = true;
    _publish(TelegramAuthStep.closing);
    return run.closing = _finishShutdown(run, lastStep, problem, presence);
  }

  Future<void> _finishShutdown(
    _AuthRun run,
    TelegramAuthStep lastStep,
    TelegramAuthProblem? problem,
    Future<void>? presence,
  ) async {
    await run.opened.future;
    await presence;
    try {
      await run.client?.close();
    } on Exception catch (error) {
      // An unconfirmed native close cannot safely release the DB lease.
      run.closing = null;
      _publish(TelegramAuthStep.failed, problem: _failure(error));
      return;
    }
    try {
      await run.revocations?.cancel();
      await run.revocation;
      if (run.revocation != null) {
        lastStep = TelegramAuthStep.failed;
        problem = run.revocationPersistenceFailed
            ? TelegramAuthProblem.secretStore
            : TelegramAuthProblem.sessionRevoked;
      }
      await run.updates?.cancel();
      await run.authorization?.cancel();
      if (run.logoutConfirmed && run.revocation == null) {
        await run.session?.removeLocalSession();
      }
    } on Exception {
      lastStep = TelegramAuthStep.failed;
      problem = TelegramAuthProblem.profileUnavailable;
    } finally {
      await run.session?.close();
      _run = null;
      _publish(lastStep, problem: problem);
      run.terminated.complete();
    }
  }

  void _publish(
    TelegramAuthStep step, {
    TelegramAuthProblem? problem,
    TelegramCodeInfo? code,
    int? accountId,
    TdlibAuthStep? verificationStatus,
    String? qrLink,
  }) {
    final connection = _run?.connection ?? TelegramConnection.unknown;
    if (step != _state.step ||
        connection != _state.connection ||
        problem != _state.problem) {
      diagnostics?.authTransition(step.name, connection.name, problem?.name);
    }
    _state = TelegramAuthState(
      step,
      connection: connection,
      problem: problem,
      code: code,
      accountId: accountId,
      verificationStatus: verificationStatus,
      qrLink: qrLink,
    );
    if (!_states.isClosed) _states.add(_state);
    final run = _run;
    final foreground = _appForeground;
    if (step == TelegramAuthStep.ready && run != null && foreground != null) {
      unawaited(_reportPresence(run, foreground));
    }
  }

  TelegramCodeInfo _readCodeInfo(TdlibAuthState auth) {
    final delivery = switch (auth.codeType) {
      'authenticationCodeTypeTelegramMessage' => TelegramCodeDelivery.telegram,
      'authenticationCodeTypeSms' ||
      'authenticationCodeTypeSmsWord' ||
      'authenticationCodeTypeSmsPhrase' => TelegramCodeDelivery.sms,
      'authenticationCodeTypeCall' ||
      'authenticationCodeTypeFlashCall' ||
      'authenticationCodeTypeMissedCall' => TelegramCodeDelivery.call,
      'authenticationCodeTypeFragment' => TelegramCodeDelivery.fragment,
      'authenticationCodeTypeFirebaseAndroid' ||
      'authenticationCodeTypeFirebaseIos' => TelegramCodeDelivery.firebase,
      _ => TelegramCodeDelivery.other,
    };
    final delay = auth.resendDelay;
    final resendAt =
        auth.nextCodeType != null &&
            delay != null &&
            delay.inSeconds <= 0x7fffffff
        ? _now().add(delay)
        : null;
    return TelegramCodeInfo(delivery, resendAt);
  }

  TelegramAuthProblem _failure(Object error) {
    if (error is TimeoutException) return TelegramAuthProblem.timeout;
    if (error is TdlibRequestError) {
      final problem = switch (error.authProblem) {
        TdlibAuthProblem.invalidPhoneNumber => TelegramAuthProblem.invalidPhone,
        TdlibAuthProblem.invalidCode => TelegramAuthProblem.invalidCode,
        TdlibAuthProblem.expiredCode => TelegramAuthProblem.expiredCode,
        TdlibAuthProblem.invalidPassword => TelegramAuthProblem.invalidPassword,
        TdlibAuthProblem.sessionRevoked => TelegramAuthProblem.sessionRevoked,
        TdlibAuthProblem.databaseKeyRejected =>
          TelegramAuthProblem.invalidDatabaseKey,
        TdlibAuthProblem.databaseUnavailable =>
          TelegramAuthProblem.profileUnavailable,
        null => null,
      };
      if (problem != null) return problem;
    }
    return state.connection == TelegramConnection.offline
        ? TelegramAuthProblem.network
        : TelegramAuthProblem.requestFailed;
  }

  static String? _type(Object? value) {
    final type = value is Map ? value['@type'] : null;
    return type is String ? type : null;
  }
}

final class _AuthRun {
  _AuthRun(this.profileId);

  final String profileId;
  final opened = Completer<void>();
  final terminated = Completer<void>();
  TelegramSession? session;
  TdlibClient? client;
  StreamSubscription<TdlibJson>? updates;
  StreamSubscription<void>? revocations;
  Future<void>? revocation;
  bool revocationPersistenceFailed = false;
  StreamSubscription<TdlibAuthState>? authorization;
  Future<void>? closing;
  Future<void>? persistingLogout;
  var connection = TelegramConnection.unknown;
  int onlineTransitions = 0;
  TdlibAuthStep? tdlibStep;
  int authGeneration = 0;
  bool stopping = false;
  bool parametersSent = false;
  ({String text, int minAge})? registrationTerms;
  bool inputPending = false;
  int? timedOutInputGeneration;
  bool authorized = false;
  Object? identification;
  ({bool online, Object attempt})? requestedPresence;
  bool presenceMayBeOnline = false;
  bool identificationRetryPending = false;
  bool pendingLogout = false;
  bool logoutSent = false;
  bool sawLoggingOut = false;
  bool logoutConfirmed = false;
}
