import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:ui' show IsolateNameServer;

import 'package:ffi/ffi.dart';

typedef TdlibJson = Map<String, Object?>;

/// Source revision for both the tdjson library and the request schema.
const tdlibSourceRevision = '1b9efe84d6e9a2e2f6eadeeea32b0726d2b8c25d';

enum TdlibAuthStep {
  parameters,
  phoneNumber,
  emailAddress,
  emailCode,
  code,
  password,
  otherDevice,
  registration,
  premiumPurchase,
  ready,
  loggingOut,
  closing,
  closed,
  unsupported,
}

class TdlibAuthState {
  TdlibAuthState._(this.step, TdlibJson source)
    : registrationTerms = step == TdlibAuthStep.registration
          ? _getRegistrationTerms(source['terms_of_service'])
          : null,
      codeType = _getCodeType(source['code_info'], 'type'),
      nextCodeType = _getCodeType(source['code_info'], 'next_type'),
      resendDelay = _getResendDelay(source['code_info']),
      qrLink = step == TdlibAuthStep.otherDevice && source['link'] is String
          ? source['link'] as String
          : null;

  final TdlibAuthStep step;
  final ({String text, int minAge})? registrationTerms;
  final String? codeType;
  final String? nextCodeType;
  final Duration? resendDelay;

  /// Only for display as a local QR code during the active auth step.
  final String? qrLink;

  static ({String text, int minAge})? _getRegistrationTerms(Object? value) {
    if (value is! TdlibJson) return null;
    final formatted = value['text'];
    final age = value['min_user_age'];
    if (formatted is! TdlibJson || age is! int || age < 0) return null;
    final text = formatted['text'];
    return text is String ? (text: text, minAge: age) : null;
  }

  static Duration? _getResendDelay(Object? info) {
    final seconds = info is TdlibJson ? info['timeout'] : null;
    return seconds is int && seconds >= 0 ? Duration(seconds: seconds) : null;
  }

  static String? _getCodeType(Object? info, String key) {
    final type = info is TdlibJson ? info[key] : null;
    final name = type is TdlibJson ? type['@type'] : null;
    return name is String ? name : null;
  }

  static TdlibAuthState fromJson(TdlibJson state) {
    final step = switch (state['@type']) {
      'authorizationStateWaitTdlibParameters' => TdlibAuthStep.parameters,
      'authorizationStateWaitPhoneNumber' => TdlibAuthStep.phoneNumber,
      'authorizationStateWaitEmailAddress' => TdlibAuthStep.emailAddress,
      'authorizationStateWaitEmailCode' => TdlibAuthStep.emailCode,
      'authorizationStateWaitCode' => TdlibAuthStep.code,
      'authorizationStateWaitPassword' => TdlibAuthStep.password,
      'authorizationStateWaitOtherDeviceConfirmation' =>
        TdlibAuthStep.otherDevice,
      'authorizationStateWaitRegistration' => TdlibAuthStep.registration,
      'authorizationStateWaitPremiumPurchase' => TdlibAuthStep.premiumPurchase,
      'authorizationStateReady' => TdlibAuthStep.ready,
      'authorizationStateLoggingOut' => TdlibAuthStep.loggingOut,
      'authorizationStateClosing' => TdlibAuthStep.closing,
      'authorizationStateClosed' => TdlibAuthStep.closed,
      _ => TdlibAuthStep.unsupported,
    };
    return TdlibAuthState._(step, state);
  }
}

class TdlibRequestError implements Exception {
  const TdlibRequestError(
    this.code, {
    this.retryAfter,
    this.authProblem,
    this.groupCreationRestricted = false,
  });

  final int code;
  final Duration? retryAfter;
  final TdlibAuthProblem? authProblem;
  final bool groupCreationRestricted;

  @override
  String toString() => 'TDLib request failed ($code)';

  static TdlibRequestError _fromJson(TdlibJson response, String requestType) {
    final code = response['code'];
    final message = response['message'];
    final problem = switch ((requestType, code, message)) {
      ('setTdlibParameters', 401, 'Wrong database encryption key') =>
        TdlibAuthProblem.databaseKeyRejected,
      ('setTdlibParameters', 400, final String diagnostic)
          when diagnostic.startsWith("Can't init database in the directory ") ||
              diagnostic.startsWith("Can't init files directory ") =>
        TdlibAuthProblem.databaseUnavailable,
      (_, _, 'PHONE_NUMBER_INVALID') => TdlibAuthProblem.invalidPhoneNumber,
      (_, _, 'PHONE_CODE_INVALID') => TdlibAuthProblem.invalidCode,
      (_, _, 'PHONE_CODE_EXPIRED') => TdlibAuthProblem.expiredCode,
      (_, _, 'PASSWORD_HASH_INVALID') => TdlibAuthProblem.invalidPassword,
      (_, _, 'SESSION_REVOKED' || 'AUTH_KEY_UNREGISTERED') =>
        TdlibAuthProblem.sessionRevoked,
      _ => null,
    };
    final waitMatch = code == 429 && message is String
        ? RegExp(
            r'^(?:Too Many Requests: retry after |FLOOD_WAIT_)([0-9]{1,10})$',
          ).firstMatch(message)
        : null;
    final seconds = waitMatch != null ? int.parse(waitMatch.group(1)!) : null;
    return TdlibRequestError(
      code is int ? code : 0,
      groupCreationRestricted:
          requestType == 'createNewSupergroupChat' &&
          (message == 'USER_RESTRICTED' || message == 'CHAT_ADMIN_REQUIRED'),
      retryAfter: seconds == null ? null : Duration(seconds: seconds),
      authProblem: problem,
    );
  }
}

enum TdlibAuthProblem {
  invalidPhoneNumber,
  invalidCode,
  expiredCode,
  invalidPassword,
  sessionRevoked,
  databaseKeyRejected,
  databaseUnavailable,
}

enum TdlibFfiStage {
  unknown,
  receiveLease,
  sendSymbol,
  receiverSpawn,
  receiveSymbols,
  logging,
  revision,
  clientId,
  receiveLoop,
}

class TdlibUnavailable implements Exception {
  const TdlibUnavailable([this.stage = TdlibFfiStage.unknown]);

  final TdlibFfiStage stage;

  @override
  String toString() => 'TDLib client is unavailable';
}

abstract interface class TdlibWire {
  Stream<TdlibJson> get messages;
  Future<void> start();
  void send(TdlibJson request);
}

/// Single-use client. Instantiate freely and call start only on an online path.
class TdlibClient {
  TdlibClient(this._openWire);

  factory TdlibClient.native({String? libraryPath}) =>
      TdlibClient(() => _NativeTdlibWire(libraryPath));

  final TdlibWire Function() _openWire;
  final _updates = StreamController<TdlibJson>.broadcast();
  final _auth = StreamController<TdlibAuthState>.broadcast();
  final _closed = Completer<bool>();
  final _pending =
      <
        int,
        ({Completer<TdlibJson> reply, Timer? timeout, String requestType})
      >{};
  TdlibWire? _wire;
  StreamSubscription<TdlibJson>? _subscription;
  Future<void>? _starting;
  TdlibAuthStep? _authStep;
  int _requestId = 0;
  bool _started = false;
  bool _closing = false;

  Stream<TdlibJson> get updates => _updates.stream;
  Stream<TdlibAuthState> get authorizationStates => _auth.stream;

  Future<void> start() {
    if (_closing || _closed.isCompleted) {
      return Future.error(const TdlibUnavailable());
    }
    return _starting ??= _startWire();
  }

  Future<void> _startWire() async {
    try {
      final wire = _openWire();
      _wire = wire;
      _subscription = wire.messages.listen(
        _dispatch,
        onError: (Object _) => _finish(false),
        onDone: () => _finish(_authStep == TdlibAuthStep.closed),
      );
      await wire.start();
      if (_closed.isCompleted) {
        throw const TdlibUnavailable();
      }
      _started = true;
    } on Object {
      _finish(false);
      rethrow;
    }
  }

  Future<TdlibJson> request(
    TdlibJson request, {
    Duration timeout = const Duration(seconds: 30),
  }) => _request(request, timeout);

  /// Login requests can outlive the normal application request deadline.
  /// Closing the client still rejects the outstanding request.
  Future<TdlibJson> requestWithNativeDeadline(TdlibJson request) =>
      _request(request, null);

  Future<TdlibJson> _request(TdlibJson request, Duration? timeout) {
    if (!_started ||
        _closing ||
        _closed.isCompleted ||
        _isEnding(_authStep) ||
        _pending.length >= 1024) {
      return Future.error(const TdlibUnavailable());
    }
    final type = request['@type'];
    if (type is! String ||
        type.isEmpty ||
        type == 'close' ||
        type == 'destroy' ||
        type.startsWith('setLog') ||
        request.containsKey('@client_id') ||
        request.containsKey('@extra') ||
        (timeout != null && timeout <= Duration.zero)) {
      return Future.error(ArgumentError('Invalid TDLib request'));
    }

    final id = ++_requestId;
    final reply = Completer<TdlibJson>();
    final timer = timeout == null
        ? null
        : Timer(timeout, () {
            _pending.remove(id);
            reply.completeError(TimeoutException('TDLib request timed out'));
          });
    _pending[id] = (reply: reply, timeout: timer, requestType: type);
    try {
      _wire!.send({...request, '@extra': id});
    } catch (_) {
      final pending = _pending.remove(id);
      if (pending != null) {
        pending.timeout?.cancel();
        reply.completeError(const TdlibUnavailable());
      }
    }
    return reply.future;
  }

  /// Requests an orderly close and waits for the dispatcher to terminate.
  /// A caller timeout leaves the dispatcher running so it can finish safely.
  Future<void> close({Duration timeout = const Duration(seconds: 30)}) async {
    if (!_closing && !_closed.isCompleted) {
      _closing = true;
      _rejectPending();
      final starting = _starting;
      if (starting == null) {
        _finish(true);
      } else if (_started) {
        _sendClose();
      } else {
        unawaited(_initiateClose(starting));
      }
    }
    if (!await _closed.future.timeout(timeout)) {
      throw const TdlibUnavailable();
    }
  }

  Future<void> _initiateClose(Future<void> starting) async {
    try {
      await starting;
      _sendClose();
    } catch (_) {
      _finish(false);
    }
  }

  void _sendClose() {
    if (_closed.isCompleted || _isEnding(_authStep)) return;
    try {
      _wire!.send({'@type': 'close'});
    } catch (_) {
      _finish(false);
    }
  }

  static bool _isEnding(TdlibAuthStep? step) =>
      step == TdlibAuthStep.loggingOut ||
      step == TdlibAuthStep.closing ||
      step == TdlibAuthStep.closed;

  void _dispatch(TdlibJson message) {
    final type = message['@type'];
    if (message.containsKey('@extra')) {
      final id = message['@extra'];
      final pending = id is int ? _pending.remove(id) : null;
      if (pending != null) {
        pending.timeout?.cancel();
        if (type == 'error') {
          pending.reply.completeError(
            TdlibRequestError._fromJson(message, pending.requestType),
          );
        } else {
          pending.reply.complete(Map<String, Object?>.unmodifiable(message));
        }
      }
      return;
    }
    if (type == 'updateAuthorizationState') {
      final payload = message['authorization_state'];
      if (payload is TdlibJson) {
        final state = TdlibAuthState.fromJson(payload);
        _authStep = state.step;
        if (state.step == TdlibAuthStep.closed) _rejectPending();
        _auth.add(state);
      }
    } else if (!_closing && type is String && type.startsWith('update')) {
      _updates.add(Map<String, Object?>.unmodifiable(message));
    }
  }

  void _rejectPending() {
    for (final pending in _pending.values) {
      pending.timeout?.cancel();
      pending.reply.completeError(const TdlibUnavailable());
    }
    _pending.clear();
  }

  void _finish(bool graceful) {
    if (_closed.isCompleted) return;
    final subscription = _subscription;
    if (subscription != null) unawaited(subscription.cancel());
    _wire = null;
    _rejectPending();
    unawaited(_updates.close());
    unawaited(_auth.close());
    _closed.complete(graceful);
  }
}

class _NativeTdlibWire implements TdlibWire {
  _NativeTdlibWire(this._libraryPath);

  // td_receive is global to the process, even if callers use several isolates.
  static const _leaseName = 'Tevelum.tdjson.receive';
  static const _closeMessage = 'tdlib.closed';

  final String? _libraryPath;
  final _messages = StreamController<TdlibJson>.broadcast(sync: true);
  final _ready = Completer<bool>();
  var _failure = TdlibFfiStage.unknown;
  late final void Function(int, Pointer<Utf8>) _sendNative;
  int? _clientId;
  bool _createdClient = false;
  bool _observedClose = false;

  @override
  Stream<TdlibJson> get messages => _messages.stream;

  @override
  Future<void> start() async {
    final port = ReceivePort();
    if (!IsolateNameServer.registerPortWithName(port.sendPort, _leaseName)) {
      port.close();
      throw const TdlibUnavailable(TdlibFfiStage.receiveLease);
    }
    port.listen((message) => _onWorkerMessage(port, message));
    var stage = TdlibFfiStage.sendSymbol;
    try {
      _sendNative = _openLibrary(_libraryPath)
          .lookupFunction<
            Void Function(Int, Pointer<Utf8>),
            void Function(int, Pointer<Utf8>)
          >('td_send');
      stage = TdlibFfiStage.receiverSpawn;
      await Isolate.spawn(
        _receive,
        (port.sendPort, _libraryPath),
        onError: port.sendPort,
        onExit: port.sendPort,
      );
    } catch (_) {
      _release(port);
      unawaited(_messages.close());
      throw TdlibUnavailable(stage);
    }
    if (!await _ready.future) throw TdlibUnavailable(_failure);
  }

  void _onWorkerMessage(ReceivePort port, Object? message) {
    if (message is int && !_ready.isCompleted) {
      _createdClient = true;
      _clientId = message;
      try {
        // The modern ABI does not emit authorization updates before this.
        send({'@type': 'getAuthorizationState'});
        _ready.complete(true);
      } catch (_) {
        _failure = TdlibFfiStage.clientId;
        _ready.complete(false);
      }
    } else if (message is TdlibJson) {
      _messages.add(message);
    } else if (message == _closeMessage) {
      _observedClose = true;
      _clientId = null;
    } else if (message == null) {
      if (_observedClose || !_createdClient) {
        _release(port);
      } else {
        // A client may still own its database after a receiver failure.
        // Preserve the process-wide lease until process termination.
        port.close();
      }
      if (!_ready.isCompleted) {
        _ready.complete(false);
      }
      unawaited(_messages.close());
    } else if (message is TdlibFfiStage || message is List) {
      _failure = message is TdlibFfiStage ? message : TdlibFfiStage.receiveLoop;
      if (_ready.isCompleted) {
        _messages.addError(TdlibUnavailable(_failure));
      }
    }
  }

  void _release(ReceivePort port) {
    IsolateNameServer.removePortNameMapping(_leaseName);
    port.close();
  }

  @override
  void send(TdlibJson request) {
    final clientId = _clientId;
    if (clientId == null) throw const TdlibUnavailable();
    final input = jsonEncode(request).toNativeUtf8(allocator: calloc);
    try {
      _sendNative(clientId, input);
    } finally {
      final bytes = input.cast<Uint8>().asTypedList(input.length);
      bytes.fillRange(0, bytes.length, 0);
      calloc.free(input);
    }
  }

  static DynamicLibrary _openLibrary(String? path) {
    if (path != null) return DynamicLibrary.open(path);
    if (Platform.isIOS) return DynamicLibrary.process();
    if (Platform.isWindows) {
      final bundle = File(Platform.resolvedExecutable).parent.path;
      return DynamicLibrary.open('$bundle${Platform.pathSeparator}tdjson.dll');
    }
    return DynamicLibrary.open('libtdjson.so');
  }

  static void _receive((SendPort, String?) arguments) {
    final (port, path) = arguments;
    var stage = TdlibFfiStage.receiveSymbols;
    try {
      final native = _openLibrary(path);
      final create = native.lookupFunction<Int Function(), int Function()>(
        'td_create_client_id',
      );
      final receive = native
          .lookupFunction<
            Pointer<Utf8> Function(Double),
            Pointer<Utf8> Function(double)
          >('td_receive');
      final execute = native
          .lookupFunction<
            Pointer<Utf8> Function(Pointer<Utf8>),
            Pointer<Utf8> Function(Pointer<Utf8>)
          >('td_execute');

      // Configure the process-wide log before creating a client. Abort if the
      // binary cannot disable the sink.
      stage = TdlibFfiStage.logging;
      final options = const [
        {
          '@type': 'setLogStream',
          'log_stream': {'@type': 'logStreamEmpty'},
        },
        {'@type': 'setLogVerbosityLevel', 'new_verbosity_level': 0},
      ];
      for (final option in options) {
        if (_execute(execute, option)['@type'] != 'ok') {
          throw const TdlibUnavailable();
        }
      }
      stage = TdlibFfiStage.revision;
      final revision = _execute(execute, {
        '@type': 'getOption',
        'name': 'commit_hash',
      });
      if (revision['@type'] != 'optionValueString' ||
          revision['value'] != tdlibSourceRevision) {
        throw const TdlibUnavailable();
      }
      stage = TdlibFfiStage.clientId;
      final clientId = create();
      if (clientId <= 0) throw const TdlibUnavailable();
      port.send(clientId);
      stage = TdlibFfiStage.receiveLoop;
      while (true) {
        // Block here, never on the Flutter isolate. td_send wakes the native
        // consumer when commands complete; a long timeout avoids idle polling.
        final response = receive(30);
        if (response == nullptr) continue;
        final message = jsonDecode(response.toDartString()) as TdlibJson;
        if (message['@client_id'] != clientId) continue;
        port.send(message);
        final authorization = message['authorization_state'];
        if (message['@type'] == 'updateAuthorizationState' &&
            authorization is TdlibJson &&
            authorization['@type'] == 'authorizationStateClosed') {
          port.send(_closeMessage);
          return;
        }
      }
    } catch (_) {
      port.send(stage);
    }
  }

  static TdlibJson _execute(
    Pointer<Utf8> Function(Pointer<Utf8>) execute,
    TdlibJson request,
  ) {
    final input = jsonEncode(request).toNativeUtf8(allocator: calloc);
    try {
      final result = execute(input);
      if (result == nullptr) throw const TdlibUnavailable();
      return jsonDecode(result.toDartString()) as TdlibJson;
    } finally {
      calloc.free(input);
    }
  }
}
