import 'dart:async';

import '../platform/device_secret_store.dart';
import 'tdlib_client.dart';
import 'telegram_profile_store.dart';

enum TelegramSetupStage {
  validateCredentials,
  readProfilePointer,
  saveProfilePointer,
  acquireSession,
  readProfile,
  saveProfile,
  readDatabaseKey,
  saveDatabaseKey,
  prepareSessionDirectories,
  openFfi,
  setTdlibParameters,
  waitForPhone,
  setAuthenticationPhoneNumber,
}

final class TelegramConnectionDiagnostics {
  final _events = <String>[];
  TelegramSetupStage? stage;

  void begin() {
    _events.clear();
    stage = null;
  }

  void step(TelegramSetupStage next) {
    stage = next;
    _append(next.name);
  }

  void phoneResult(String result, String connection) {
    _append('setAuthenticationPhoneNumber $result / connection $connection');
  }

  void authorizationState(TdlibAuthStep step) {
    _append('TDLib-Autorisierung: ${step.name}');
  }

  void logoutRequested() {
    _append('Tevelum-Anfrage: logOut');
  }

  void fail(Object error, {TelegramSetupStage? operation}) {
    final detail = switch (error) {
      DeviceSecretStoreException() => [
        error.code.name,
        if (error.operation != null) error.operation!.name,
        if (error.nativeStatus != null) 'iOS status ${error.nativeStatus}',
      ].join(' / '),
      TelegramProfileException() => error.code.name,
      TdlibRequestError() =>
        'TDLib code ${error.code}${error.authProblem == null ? '' : ' / ${error.authProblem!.name}'}',
      TdlibUnavailable() => 'TDLib / ${error.stage.name}',
      TimeoutException() => 'timeout',
      _ => 'unexpectedError',
    };
    _append('${(operation ?? stage)?.name ?? 'setup'} failed: $detail');
  }

  void _append(String event) {
    if (_events.length == 24) _events.removeAt(0);
    _events.add(event);
  }

  String report({required bool testDc, required String authorization}) => [
    'Tevelum · Telegram-Verbindungsdiagnose',
    'Netz: ${testDc ? 'Testserver' : 'Produktion'}',
    'TDLib-Revision: $tdlibSourceRevision',
    'Autorisierung: $authorization',
    ..._events,
  ].join('\n');
}
