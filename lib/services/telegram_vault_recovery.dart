import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:sodium/sodium.dart';
import 'package:tvl_core/tvl_core.dart';

import '../adapters/sqlite/catalog_repository.dart';
import '../adapters/sqlite/native_sqlite.dart';
import 'backup_service.dart';
import 'backup_snapshot.dart';
import 'catalog_installation.dart';
import 'local_archive_inputs.dart';
import 'local_vault.dart';
import 'storage_transport.dart';
import 'telegram_backup_jobs.dart';
import 'vault_library.dart';
import 'vault_recovery_capsule.dart';

final class TelegramVaultRecoveryMaterial {
  const TelegramVaultRecoveryMaterial._(
    this.wrapper,
    this.snapshot,
    this._capsule,
    this._encodedCapsule,
    this._trash,
  );

  final Uint8List wrapper;
  final BackupSnapshot snapshot;
  final StorageDocument _capsule;
  final Uint8List _encodedCapsule;
  final List<BackupTrashEntry> _trash;
  StorageTopicRef get topic => _capsule.ref.topic;
}

final class TelegramVaultRecoveryOptions {
  const TelegramVaultRecoveryOptions._(
    this._anchor,
    this._history,
    this.automatic,
  );

  final TelegramVaultRecoveryMaterial _anchor;
  final BackupHistory _history;
  final BackupSnapshot? automatic;
  List<BackupSnapshot> get candidates => _history.graph.heads;

  TelegramVaultRecoveryMaterial select(String id) {
    final snapshot = candidates.where((snapshot) => snapshot.id == id).single;
    return TelegramVaultRecoveryMaterial._(
      _anchor.wrapper,
      snapshot,
      _anchor._capsule,
      _anchor._encodedCapsule,
      _history.trash,
    );
  }
}

final class TelegramRecoveryPreviousPasswordRequired implements Exception {
  const TelegramRecoveryPreviousPasswordRequired();
}

/// Publishes a password-encrypted TVK only after verifying its linked TVLB.
/// Read/write operations are confined to one explicitly chosen backup topic.
final class TelegramVaultRecovery {
  TelegramVaultRecovery(this._storage, this.topic) {
    if (topic.scope.accountId <= 0 ||
        topic.scope.chatId >= 0 ||
        topic.topicId <= 0)
      throw _invalid;
  }

  final StorageTransport _storage;
  final StorageTopicRef topic;
  static const _maxSnapshotBytes =
      TvlHeader.length + 27 * TvlHeader.maxMetadataBytes;

  Future<StorageDocument?> newestCapsule() =>
      _find(VaultRecoveryCapsule.isFilename);

  Future<TelegramVaultRecoveryMaterial> recover({
    required String password,
  }) async {
    final document = await newestCapsule();
    if (document == null) {
      throw const StorageTransportException(StorageTransportProblem.notFound);
    }
    final bytes = await _readCapsule(document);
    final capsule = VaultRecoveryCapsule.decode(bytes);
    final snapshot = await _verify(bytes, document.name, capsule, password);
    return TelegramVaultRecoveryMaterial._(
      Uint8List.fromList(capsule.wrapper),
      snapshot,
      document,
      bytes,
      snapshot.trash,
    );
  }

  Future<TelegramVaultRecoveryOptions> recoveryOptions({
    required String password,
  }) async {
    final anchor = await recover(password: password);
    final history = await TelegramBackupJobs.recoveryHistory(
      storage: _storage,
      topic: topic,
      wrapper: anchor.wrapper,
      password: password,
    );
    final versions = {
      for (final snapshot in history.versions) snapshot.id: snapshot,
    };
    final recorded = versions[anchor.snapshot.id];
    if (recorded == null ||
        !listEquals(recorded.encode(), anchor.snapshot.encode())) {
      throw _conflict;
    }
    await _requireCurrentCapsule(anchor);
    final head = history.graph.heads.length == 1
        ? history.graph.heads.single
        : null;
    BackupSnapshot? automatic;
    if (head != null) {
      final pending = [head.id];
      final seen = <String>{};
      while (pending.isNotEmpty) {
        final id = pending.removeLast();
        if (id == anchor.snapshot.id) {
          automatic = head;
          break;
        }
        if (seen.add(id)) pending.addAll(versions[id]?.parents ?? const []);
      }
    }
    return TelegramVaultRecoveryOptions._(anchor, history, automatic);
  }

  Future<void> _requireCurrentCapsule(
    TelegramVaultRecoveryMaterial material, {
    bool recheckBytes = false,
  }) async {
    final current = await newestCapsule();
    final earlier = material._capsule;
    if (current == null ||
        current.ref != earlier.ref ||
        current.name != earlier.name ||
        current.size != earlier.size ||
        (recheckBytes &&
            !listEquals(
              await _readCapsule(current),
              material._encodedCapsule,
            ))) {
      throw _conflict;
    }
  }

  /// Assembles a new vault privately, then publishes the complete directory.
  /// If binding fails, cleanup touches only the installation made here.
  Future<LocalVault> install(
    VaultLibrary library,
    TelegramVaultRecoveryMaterial material, {
    required String password,
    Future<void> Function(LocalVault vault)? bind,
  }) async {
    if (material.topic != topic ||
        material.snapshot.chat != topic.scope.chatId.toString()) {
      throw _conflict;
    }
    await _requireCurrentCapsule(material);
    final targetVault = library.newVault();
    final target = await targetVault.directory();
    final parent = target.parent;
    final parentType = await FileSystemEntity.type(
      parent.path,
      followLinks: false,
    );
    if (parentType == FileSystemEntityType.notFound) {
      await parent.create(recursive: true);
    } else if (parentType != FileSystemEntityType.directory) {
      throw _conflict;
    }
    final stage = await parent.createTemp('.recovery-');
    var published = false;
    try {
      final stagedVault = LocalVault(directory: () async => stage);
      await stagedVault.create(material.wrapper);
      if (material.snapshot.vaultDisplay case final display?) {
        final icon = VaultIcon.values
            .where((option) => option.name == display.icon)
            .firstOrNull;
        await library.rename(
          stagedVault,
          display.name,
          icon ?? VaultIcon.shield,
        );
      }
      final path = stage.path;
      final snapshot = material.snapshot;
      final accountId = topic.scope.accountId;
      final trash = material._trash;
      final wrapper = material.wrapper;
      await Isolate.run(() async {
        final sodium = await LocalVault.openSodium();
        final master = TvlVaultCrypto(sodium).unwrap(wrapper, password);
        try {
          final workspace = _vaultId(sodium, master);
          if (workspace != snapshot.vault) throw _conflict;
          final root = Directory(path);
          final installation = await catalogInstallationId(
            root,
            sodium.randombytes.buf(16),
          );
          configureNativeSqlite();
          final catalog = CatalogRepository.open(
            path: '$path${Platform.pathSeparator}catalog.sqlite3',
            sodium: sodium,
            masterKey: master,
            installationId: installation,
            workspace: workspace,
          );
          try {
            if (!catalog.restoreBackupIfCurrent(
              0,
              snapshot,
              accountId: accountId,
              chat: snapshot.chat,
            )) {
              throw _conflict;
            }
            catalog.mergeTrash(
              accountId: accountId,
              chat: snapshot.chat,
              entries: trash,
            );
          } finally {
            catalog.close();
          }
        } finally {
          master.dispose();
        }
      });
      if (await FileSystemEntity.type(target.path, followLinks: false) !=
          FileSystemEntityType.notFound)
        throw _conflict;
      await _requireCurrentCapsule(material, recheckBytes: true);
      await stage.rename(target.path);
      published = true;
      if (bind != null) {
        try {
          await bind(targetVault);
        } on Object {
          await target.delete(recursive: true);
          rethrow;
        }
      }
      return targetVault;
    } finally {
      if (!published) await stage.delete(recursive: true);
    }
  }

  /// A replacement requires the password that unlocks the current cloud key.
  /// A device holding a stale password therefore cannot replace a newer key.
  Future<void> publish({
    required LocalVault vault,
    required String password,
    required String snapshotId,
    required Directory privateDirectory,
    String? previousPassword,
  }) async {
    final wrapper = await vault.readWrapper();
    final (bytes, name) = await Isolate.run(() async {
      final sodium = await LocalVault.openSodium();
      final master = TvlVaultCrypto(sodium).unwrap(wrapper, password);
      try {
        final payload = VaultRecoveryCapsule.encodePayload(wrapper, snapshotId);
        final bytes = Uint8List.fromList([
          ...payload,
          ..._tag(sodium, master, payload),
        ]);
        return (bytes, _capsuleName(sodium, bytes));
      } finally {
        master.dispose();
      }
    });
    final capsule = VaultRecoveryCapsule.decode(bytes);
    final observed = await newestCapsule();
    final previous = observed == null ? null : await _readCapsule(observed);
    await _verify(
      bytes,
      name,
      capsule,
      password,
      previous: previous,
      previousName: observed?.name,
      previousPassword: previousPassword,
    );
    if (observed?.ref != (await newestCapsule())?.ref) throw _conflict;
    if (previous != null && listEquals(previous, bytes)) return;

    final directory = await privateDirectory.createTemp('vault-recovery-send-');
    var dispatched = false;
    var confirmed = false;
    try {
      final staged = File('${directory.path}${Platform.pathSeparator}$name');
      await staged.writeAsBytes(bytes, flush: true);
      dispatched = true;
      final receipt = await _storage.sendDocument(topic, staged);
      final document = await receipt.confirmed;
      if (document.name != name ||
          !listEquals(await _readCapsule(document), bytes)) {
        throw _conflict;
      }
      confirmed = true;
    } finally {
      // TDLib may still hold an uncertain send's ciphertext.
      if (!dispatched || confirmed) await directory.delete(recursive: true);
    }
  }

  Future<BackupSnapshot> _verify(
    Uint8List bytes,
    String name,
    VaultRecoveryCapsule capsule,
    String password, {
    Uint8List? previous,
    String? previousName,
    String? previousPassword,
  }) async {
    final snapshotName = '${capsule.snapshotId}.tvlb';
    final document = await _find((name) => name == snapshotName);
    if (document == null) {
      throw const StorageTransportException(StorageTransportProblem.notFound);
    }
    final chat = topic.scope.chatId.toString();
    return _download(document, _maxSnapshotBytes, (file) {
      final path = file.path;
      return Isolate.run(() async {
        final sodium = await LocalVault.openSodium();
        if (_capsuleName(sodium, bytes) != name) throw _invalid;
        final crypto = TvlVaultCrypto(sodium);
        final master = crypto.unwrap(capsule.wrapper, password);
        try {
          _verifyTag(sodium, master, capsule);
          final vault = _vaultId(sodium, master);
          if (previous != null) {
            if (_capsuleName(sodium, previous) != previousName) throw _invalid;
            final old = VaultRecoveryCapsule.decode(previous);
            if (!listEquals(capsule.wrapper, old.wrapper)) {
              final SecureKey oldKey;
              try {
                oldKey = crypto.unwrap(
                  old.wrapper,
                  previousPassword ?? password,
                );
              } on TvlException catch (error) {
                if (previousPassword == null &&
                    error.code == TvlErrorCode.authenticationFailed) {
                  throw const TelegramRecoveryPreviousPasswordRequired();
                }
                rethrow;
              }
              try {
                _verifyTag(sodium, oldKey, old);
                if (_vaultId(sodium, oldKey) != vault) throw _conflict;
              } finally {
                oldKey.dispose();
              }
            } else {
              _verifyTag(sodium, master, old);
            }
          }
          final backup = await BackupService.readAuthenticatedSnapshot(
            File(path).openRead(),
            codec: TvlCodec(sodium, LocalVault.sodiumLibrary()),
            masterKey: master,
            vault: vault,
            chat: chat,
          );
          if (backup.id != capsule.snapshotId || backup.trashOnly)
            throw _conflict;
          return backup;
        } finally {
          master.dispose();
        }
      });
    });
  }

  Future<StorageDocument?> _find(bool Function(String) match) async {
    final seen = <int>{};
    int? cursor;
    int? last;
    do {
      final page = await _storage.listDocuments(topic, cursor: cursor);
      final documents = page.items.toList()
        ..sort(
          (left, right) => right.ref.messageId.compareTo(left.ref.messageId),
        );
      for (final document in documents) {
        final id = document.ref.messageId;
        if (document.ref.topic != topic ||
            id <= 0 ||
            (last != null && last < id)) {
          throw _invalid;
        }
        last = id;
        if (match(document.name)) return document;
      }
      cursor = page.next;
      if (cursor != null && (cursor <= 0 || !seen.add(cursor))) throw _invalid;
    } while (cursor != null);
    return null;
  }

  Future<Uint8List> _readCapsule(StorageDocument document) async {
    if (!VaultRecoveryCapsule.isFilename(document.name) ||
        document.size != VaultRecoveryCapsule.byteLength)
      throw _invalid;
    return _download(
      document,
      VaultRecoveryCapsule.byteLength,
      (file) => file.readAsBytes(),
    );
  }

  Future<T> _download<T>(
    StorageDocument document,
    int maxBytes,
    Future<T> Function(File) read,
  ) async {
    if (document.ref.topic != topic || document.ref.messageId <= 0)
      throw _invalid;
    final current = await _storage.inspectDocument(document.ref);
    final size = current.size;
    if (current.ref != document.ref ||
        current.name != document.name ||
        size == null ||
        size <= 0 ||
        size > maxBytes ||
        size != document.size) {
      throw _invalid;
    }
    final file = await downloadStorageDocument(
      _storage,
      document.ref,
      maxBytes: size,
    );
    try {
      if (await file.length() != size) throw _invalid;
      return await read(file);
    } finally {
      await _storage.releaseDownloadedDocument(document.ref);
    }
  }

  static Uint8List _tag(Sodium sodium, SecureKey master, Uint8List payload) =>
      sodium.crypto.genericHash(
        message: Uint8List.fromList([
          ...ascii.encode('Tevelum TVKC v1'),
          ...payload,
        ]),
        key: master,
        outLen: VaultRecoveryCapsule.tagLength,
      );

  static void _verifyTag(
    Sodium sodium,
    SecureKey master,
    VaultRecoveryCapsule capsule,
  ) {
    final actual = _tag(sodium, master, capsule.payload);
    var difference = 0;
    for (var i = 0; i < actual.length; i++) {
      difference |= actual[i] ^ capsule.tag[i];
    }
    if (difference != 0) throw _conflict;
  }

  static String _capsuleName(Sodium sodium, Uint8List bytes) =>
      '${LocalArchiveInputs.hex(sodium.crypto.genericHash(message: bytes, outLen: 16))}.tvk';

  static String _vaultId(Sodium sodium, SecureKey master) =>
      LocalArchiveInputs.hex(
        sodium.crypto
            .genericHash(
              message: TvlKeyDomains.vault(),
              key: master,
              outLen: 32,
            )
            .sublist(0, 16),
      );

  static const _invalid = StorageTransportException(
    StorageTransportProblem.invalidDocument,
  );
  static const _conflict = TvlException(
    TvlErrorCode.conflict,
    'Recovery state changed',
  );
}
