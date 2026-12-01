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

  void fail(Object error) {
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
    _append('${stage?.name ?? 'setup'} failed: $detail');
  }

  void tdlibAuthorization(TdlibAuthStep step) {
    _append('TDLib / ${step.name}');
  }

  void authInputFailure(Exception error) {
    final detail = switch (error) {
      TdlibRequestError() => 'TDLib code ${error.code}',
      TimeoutException() => 'timeout',
      _ => 'requestFailed',
    };
    _append('auth input / $detail');
  }

  void authTransition(String step, String connection, String? problem) {
    _append(
      ['auth', step, connection, if (problem != null) problem].join(' / '),
    );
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
