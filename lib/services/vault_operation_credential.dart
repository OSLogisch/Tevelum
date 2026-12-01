import 'dart:isolate';
import 'dart:typed_data';

import 'package:sodium/sodium_sumo.dart';
import 'package:tvl_core/tvl_core.dart';

import 'vault_quick_access.dart';

/// One authorization for a foreground operation, including every file in a
/// batch. The caller disposes it when the operation or picker is finished.
final class VaultOperationCredential {
  VaultOperationCredential.password(String password) : _password = password;
  VaultOperationCredential._device(this._record);

  String? _password;
  Uint8List? _record;

  static Future<VaultOperationCredential?> device(
    VaultQuickAccess access,
  ) async {
    final record = await access.read();
    if (record == null) return null;
    var accepted = false;
    try {
      accepted = VaultQuickAccess.matches(
        await access.vault.readWrapper(),
        record,
      );
      return accepted ? VaultOperationCredential._device(record) : null;
    } finally {
      if (!accepted) record.fillRange(0, record.length, 0);
    }
  }

  static Object workerInput(
    String? password,
    VaultOperationCredential? credential,
  ) {
    if (password != null && credential == null) return password;
    if (password == null && credential != null)
      return credential._workerInput();
    throw ArgumentError('Exactly one vault credential is required');
  }

  Object _workerInput() {
    if (_password case final password?) return password;
    if (_record case final record?)
      return TransferableTypedData.fromList([record]);
    throw StateError('Vault credential has been disposed');
  }

  void dispose() {
    _password = null;
    final record = _record;
    _record = null;
    record?.fillRange(0, record.length, 0);
  }

  static SecureKey unwrap(
    SodiumSumo sodium,
    Uint8List wrapper,
    Object payload,
  ) => switch (payload) {
    String password => TvlVaultCrypto(sodium).unwrap(wrapper, password),
    TransferableTypedData data => VaultQuickAccess.unwrap(
      sodium,
      wrapper,
      data.materialize().asUint8List(),
    ),
    _ => throw ArgumentError('Invalid vault credential'),
  };
}
