import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:tvl_core/tvl_core.dart';
import 'package:sodium/sodium_sumo.dart' show SecureKey;

import '../../adapters/platform/device_secret_store.dart';
import '../../adapters/telegram/telegram_auth_controller.dart';
import '../../services/cloud_tree.dart';
import '../../services/cloud_vault_session.dart';
import '../../services/cloud_vault_store.dart';
import '../../services/local_catalog.dart';
import '../../services/local_vault.dart';
import '../../services/storage_transport.dart';
import '../../services/telegram_workspace.dart';
import '../files/vault_password_dialog.dart';
import '../files/vault_setup_dialog.dart';
import '../settings/offline_remote_catalog_dialog.dart';
import '../settings/storage_group_dialog.dart';
import '../settings/storage_topics_dialog.dart';
import '../settings/telegram_group_dialog.dart';
import '../settings/telegram_settings.dart';
import '../transfers/transfer_list.dart';
import 'cloud_dialogs.dart';
import 'cloud_files.dart';
import 'cloud_gallery.dart';
import 'cloud_style.dart';
import 'cloud_vault_cards.dart';

class CloudWorkspace extends StatefulWidget {
  const CloudWorkspace({
    super.key,
    required this.local,
    required this.telegram,
    this.offline = false,
  });

  final LocalVault local;
  final TelegramWorkspace telegram;
  final bool offline;

  @override
  State<CloudWorkspace> createState() => _CloudWorkspaceState();
}

class _CloudWorkspaceState extends State<CloudWorkspace>
    with WidgetsBindingObserver {
  late final _store = CloudVaultStore(widget.local);
  final _sessions = <String, CloudVaultSession>{};
  List<CloudVaultRecord> _records = [];
  CloudVaultRecord? _opened;
  CloudVaultRecord? _galleryVault;
  String? _galleryId;
  CloudVaultRecord? _pendingGalleryVault;
  String? _pendingGalleryId;
  bool _galleryAuthorized = false;
  bool _concealed = false;
  bool _working = false;
  bool _hasLegacy = false;
  int _selection = 0;
  int _galleryEpoch = 0;
  String? _notice;
  late final StreamSubscription<TelegramAuthState> _auth;
  Object? _authorization;
  bool _wasOnline = false;

  bool get _ios => Theme.of(context).platform == TargetPlatform.iOS;
  bool get _connected => widget.telegram.auth.state.onlineReady;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _authorization = widget.telegram.auth.readyAuthorization;
    _auth = widget.telegram.auth.states.listen(_authChanged);
    if (WidgetsBinding.instance.lifecycleState case final state?) {
      _concealed = state != AppLifecycleState.resumed;
      widget.telegram.auth.setAppForeground(!_concealed);
    }
    unawaited(_reload());
    unawaited(_start());
  }

  Future<void> _start() async {
    try {
      await widget.telegram.start(onlyAutoOpen: true, offline: widget.offline);
    } on Object {
      // Detailed connection errors are shown in settings.
    }
  }

  void _authChanged(TelegramAuthState state) {
    if (!mounted) return;
    final next = widget.telegram.auth.readyAuthorization;
    final authorizationChanged =
        _authorization != null && !identical(next, _authorization);
    _authorization = next;
    if (authorizationChanged || state.step == TelegramAuthStep.loggingOut) {
      _galleryEpoch++;
      for (final session in _sessions.values) {
        unawaited(session.close());
      }
      _sessions.clear();
      _opened = null;
      _galleryAuthorized = false;
    }
    if (state.onlineReady != _wasOnline ||
        next != null && authorizationChanged) {
      final storage = widget.telegram.storage;
      for (final session in _sessions.values.toList()) {
        if (state.accountId != null &&
            state.accountId != session.scope.accountId) {
          unawaited(session.close());
          _sessions.removeWhere(
            (_, candidate) => identical(candidate, session),
          );
        } else {
          session.bindStorage(storage);
          if (storage != null) {
            unawaited(
              session.refresh().then<void>((_) {}, onError: (Object _) {}),
            );
          }
        }
      }
    }
    _wasOnline = state.onlineReady;
    setState(() {});
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!mounted) return;
    setState(() {
      _concealed = state != AppLifecycleState.resumed;
      if (state == AppLifecycleState.hidden ||
          state == AppLifecycleState.paused ||
          state == AppLifecycleState.detached) {
        _galleryEpoch++;
        _galleryAuthorized = false;
        widget.telegram.auth.setAppForeground(false);
      } else if (state == AppLifecycleState.resumed) {
        widget.telegram.auth.setAppForeground(true);
      }
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    widget.telegram.auth.setAppForeground(false);
    unawaited(_auth.cancel());
    for (final session in _sessions.values) {
      unawaited(session.close());
    }
    super.dispose();
  }

  Future<void> _reload() async {
    try {
      final records = await _store.list();
      final legacy = await widget.local.exists();
      if (mounted)
        setState(() {
          _records = records;
          _hasLegacy = legacy;
        });
    } on Object {
      if (mounted)
        setState(() => _notice = 'Die Tresore konnten nicht geladen werden.');
    }
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_working) return;
    setState(() {
      _working = true;
      _notice = null;
    });
    try {
      await action();
    } on TvlException catch (error) {
      if (mounted)
        setState(
          () => _notice = switch (error.code) {
            TvlErrorCode.authenticationFailed =>
              'Entsperren fehlgeschlagen. Prüfe Passwort oder Wiederherstellungscode.',
            TvlErrorCode.conflict =>
              'Der Tresor wurde bereits hinzugefügt oder auf einem anderen Gerät geändert.',
            _ => 'Die Tresoraktion konnte nicht abgeschlossen werden.',
          },
        );
    } on StorageTransportException catch (error) {
      if (mounted) setState(() => _notice = _storageNotice(error));
    } on FileSystemException {
      if (mounted) {
        setState(
          () => _notice =
              'Die lokalen Tresordaten konnten nicht gespeichert werden.',
        );
      }
    } on DeviceSecretStoreException catch (error) {
      if (mounted && error.code != DeviceSecretStoreError.unlockCancelled) {
        setState(
          () => _notice =
              'Face ID ist nicht verfügbar. Verwende das Tresorpasswort.',
        );
      }
    } on Object {
      if (mounted)
        setState(
          () => _notice = 'Die Tresoraktion konnte nicht abgeschlossen werden.',
        );
    } finally {
      if (mounted) setState(() => _working = false);
    }
  }

  String _storageNotice(
    StorageTransportException error,
  ) => switch (error.problem) {
    StorageTransportProblem.unavailable =>
      'Die Telegram-Sitzung ist nicht verfügbar. Verbinde das Konto erneut.',
    StorageTransportProblem.forbidden =>
      'Telegram verweigert die Aktion. Prüfe die Rechte zum Erstellen von Themen und Senden von Dateien sowie die automatische Löschung.',
    StorageTransportProblem.outOfScope =>
      'Der Tresor benötigt eine private Telegram-Forengruppe, auf die dieses Konto Zugriff hat.',
    StorageTransportProblem.rateLimited =>
      error.retryAfter == null
          ? 'Telegram begrenzt Anfragen. Warte vor einem neuen Versuch.'
          : 'Telegram begrenzt Anfragen. Warte mindestens ${error.retryAfter!.inSeconds} Sekunden.',
    StorageTransportProblem.outcomeUnknown =>
      'Telegram konnte den Abschluss nicht bestätigen. Prüfe zuerst, ob Gruppe oder Tresor bereits angelegt wurden.',
    StorageTransportProblem.notFound =>
      'Telegram findet die Tresorgruppe oder ihr Thema nicht mehr.',
    StorageTransportProblem.malformedResponse =>
      'Telegram hat unerwartete Daten zur Tresorgruppe zurückgegeben.',
    _ => 'Telegram konnte die Tresoraktion nicht ausführen.',
  };

  void _select(int tab) {
    if (_selection == tab) return;
    setState(() {
      _selection = tab;
      _galleryEpoch++;
      _galleryAuthorized = false;
    });
    if (tab == 1) unawaited(_authenticateGallery());
  }

  Future<CloudVaultSession?> _unlock(
    CloudVaultRecord record, {
    String? password,
    bool discoverTopics = true,
    CloudVaultSession? recovering,
  }) async {
    final authorization = _authorization;
    final account = widget.telegram.auth.state.accountId;
    final storage = account == record.topic.scope.accountId
        ? widget.telegram.storage
        : null;
    if (account != null && account != record.topic.scope.accountId) {
      if (mounted)
        setState(() => _notice = 'Verbinde das Telegram-Konto dieses Tresors.');
      return null;
    }
    StorageTopicRef? backupTopic;
    try {
      backupTopic = await widget.telegram.readBackupTopic();
    } on Exception {
      // Optional legacy backup settings must not block vault unlock.
    }
    if (!mounted || !identical(authorization, _authorization)) return null;
    var current = record;
    Future<CloudVaultSession> unlock([SecureKey? key]) => _store.unlock(
      storage,
      record,
      password: password,
      backupTopic: backupTopic,
      discoverTopics: discoverTopics,
      preferCached: recovering == null,
      discoverDirectFiles: true,
      unlockedKey: key,
      onRecovered: (updated) => current = updated,
      onRecoveryDeferred: () {
        if (mounted && identical(authorization, _authorization)) {
          setState(
            () => _notice =
                'Die Wiederherstellung konnte nicht vorbereitet werden.',
          );
        }
      },
      confirmRecovery: (empty) async {
        if (!mounted || !identical(authorization, _authorization)) return false;
        final confirmed = await showDialog<bool>(
          context: context,
          builder: (dialog) => AlertDialog(
            title: const Text('Tresor-Metadaten wiederherstellen'),
            content: Text(
              empty
                  ? 'Die Telegram-Metadaten fehlen. Es wurden keine '
                        'wiederherstellbaren Themen oder Dateien gefunden. '
                        'Möchtest du eine leere Tresorstruktur anlegen?'
                  : 'Die Telegram-Metadaten sind unvollständig. Möchtest du '
                        'die Tresorstruktur aus den verbliebenen Themen und '
                        'Dateimanifesten wiederherstellen?',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialog, false),
                child: const Text('Später'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(dialog, true),
                child: Text(empty ? 'Leer initialisieren' : 'Wiederherstellen'),
              ),
            ],
          ),
        );
        return confirmed == true &&
            mounted &&
            identical(authorization, _authorization);
      },
    );
    final session = recovering == null
        ? await unlock()
        : await recovering.recoverWithKey(unlock);
    if (!mounted || !identical(authorization, _authorization)) {
      await session.close();
      return null;
    }
    await _sessions[record.id]?.close();
    _sessions[record.id] = session;
    session.onHistoryLoss = () {
      if (!mounted || !identical(_sessions[record.id], session)) return;
      unawaited(_recoverDuringSync(record, session));
    };
    final updated = await _store.cacheProfile(current, session.profile!);
    if (mounted && identical(_sessions[record.id], session)) {
      setState(() => _replace(updated));
      if (storage != null && recovering == null) {
        unawaited(
          session
              .refresh(verifyHistory: false)
              .then<void>((_) {}, onError: (Object _) {}),
        );
      }
      return session;
    }
    return null;
  }

  Future<void> _recoverDuringSync(
    CloudVaultRecord record,
    CloudVaultSession session,
  ) async {
    try {
      await _unlock(record, recovering: session);
    } on Object catch (error) {
      if (mounted && identical(_sessions[record.id], session)) {
        setState(
          () => _notice = error is StorageTransportException
              ? _storageNotice(error)
              : 'Die Wiederherstellung konnte nicht vorbereitet werden.',
        );
      }
    }
  }

  Future<void> _open(CloudVaultRecord record, {bool faceId = false}) => _run(
    () async {
      if (!_sessions.containsKey(record.id)) {
        String? password;
        if (faceId) {
          if (!_ios || !record.quickAccess) {
            setState(() => _notice = 'Richte Face ID über das Tresormenü ein.');
            return;
          }
        } else {
          password = await showLocalVaultPassword(context);
          if (!mounted || password == null) return;
        }
        if (await _unlock(record, password: password) == null) return;
      }
      if (mounted)
        setState(
          () => _opened = _records.firstWhere((item) => item.id == record.id),
        );
    },
  );

  Future<void> _quickAccess(CloudVaultRecord record) => _run(() async {
    final password = await showLocalVaultPassword(context);
    if (!mounted || password == null) return;
    final updated = await _store.setQuickAccess(
      record,
      password,
      enabled: !record.quickAccess,
    );
    if (mounted) setState(() => _replace(updated));
  });

  void _replace(CloudVaultRecord record) {
    _records = [
      for (final value in _records)
        if (value.id == record.id) record else value,
    ];
    if (_opened?.id == record.id) _opened = record;
    if (_galleryVault?.id == record.id) _galleryVault = record;
  }

  Future<void> _lock(CloudVaultRecord record) async {
    final session = _sessions.remove(record.id);
    setState(() {
      if (_opened?.id == record.id) _opened = null;
      if (_galleryVault?.id == record.id) {
        _galleryEpoch++;
        _galleryAuthorized = false;
      }
    });
    await session?.close();
  }

  Future<void> _attach() => _run(() async {
    final storage = widget.telegram.storage;
    final authorization = _authorization;
    if (storage == null || authorization == null) {
      setState(
        () => _notice = 'Verbinde zuerst Telegram in den Einstellungen.',
      );
      return;
    }
    final mode = await showCloudVaultActions(context, hasLegacy: _hasLegacy);
    if (!mounted ||
        mode == null ||
        !identical(authorization, widget.telegram.auth.readyAuthorization)) {
      return;
    }
    final provisioner = switch (storage) {
      CloudGroupProvisioning available => available,
      _ => null,
    };
    final choice = await showStorageGroups(
      context,
      storage,
      widget.telegram,
      authorization,
      offerNewGroup: mode == CloudVaultAction.create && provisioner != null,
      excluded: mode == CloudVaultAction.legacy
          ? const {}
          : {for (final record in _records) record.topic.scope},
    );
    if (!mounted ||
        choice == null ||
        !identical(authorization, widget.telegram.auth.readyAuthorization)) {
      return;
    }
    final selectedScope = choice.existing;
    final existing = _records
        .where((record) => record.topic.scope == selectedScope)
        .firstOrNull;
    if (existing != null) {
      if (mode == CloudVaultAction.legacy &&
          await _store.usesLegacyWrapper(existing)) {
        if (!mounted) return;
        final password = await showLocalVaultPassword(context);
        if (mounted && password != null) await _migrate(existing, password);
        return;
      }
      setState(
        () => _notice =
            'Diese Telegram-Gruppe ist bereits mit einem Tresor verbunden.',
      );
      return;
    }

    CloudVaultProfile? profile;
    if (mode != CloudVaultAction.recover) {
      final appearance = await showCloudAppearance(
        context,
        title: 'Neuer Tresor',
        initial: (name: '', icon: 0, color: cloudAccent.toARGB32()),
      );
      if (!mounted || appearance == null) return;
      profile = CloudVaultProfile(
        name: appearance.name,
        icon: appearance.icon,
        color: appearance.color,
      );
    }

    final String password;
    final VaultSetup setup;
    if (mode == CloudVaultAction.legacy) {
      final entered = await showLocalVaultPassword(context);
      if (!mounted || entered == null) return;
      password = entered;
      setup = VaultSetup(await widget.local.readWrapper(), '');
    } else {
      final credentials = await showCloudCredentials(
        context,
        recover: mode == CloudVaultAction.recover,
      );
      if (!mounted || credentials == null) return;
      password = credentials.password;
      setup = await widget.local.prepare(
        password,
        recoveryCode: credentials.recovery,
      );
      if (!mounted) return;
      if (mode == CloudVaultAction.create &&
          !await _confirmRecovery(
            setup.recoveryCode,
            createsGroup: selectedScope == null,
          ))
        return;
    }
    if (!mounted) return;
    if (!identical(authorization, widget.telegram.auth.readyAuthorization) ||
        !_connected) {
      setState(
        () => _notice =
            'Die Telegram-Verbindung hat sich geändert. Öffne die Tresorerstellung erneut.',
      );
      return;
    }
    var scope = selectedScope;
    if (scope == null) {
      if (mode != CloudVaultAction.create || provisioner == null) return;
      final suffix = setup.wrapper
          .skip(4)
          .take(4)
          .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
          .join();
      try {
        final group = await provisioner.createStorageGroup('Tevelum $suffix');
        scope = group.scope;
      } on StorageTransportException catch (error) {
        if (mounted) {
          setState(
            () => _notice = error.problem == StorageTransportProblem.forbidden
                ? 'Telegram erlaubt diesem Konto keine neue Gruppe. Wähle eine bestehende private Forengruppe.'
                : 'Telegram-Gruppe „Tevelum $suffix“: ${_storageNotice(error)}',
          );
        }
        return;
      }
    }
    if (!mounted ||
        !identical(authorization, widget.telegram.auth.readyAuthorization) ||
        !_connected) {
      if (mounted)
        setState(() => _notice = 'Die Telegram-Verbindung hat sich geändert.');
      return;
    }
    final record = await _store.attach(
      storage,
      scope,
      setup: setup,
      password: password,
      initialProfile: profile,
    );
    await _reload();
    if (mode == CloudVaultAction.legacy && mounted)
      await _migrate(record, password);
  });

  Future<void> _showVaultGroup(CloudVaultRecord record) async {
    final workspace = widget.telegram;
    final scope = record.topic.scope;
    final storage = workspace.storage;
    if (!workspace.canReadGroup(scope)) return;
    Future<StorageGroup>? details;
    await showTelegramGroupDialog<void>(
      context,
      workspace,
      scope,
      (dialog) => AlertDialog(
        title: Text(record.name),
        content: FutureBuilder<StorageGroup>(
          future: details ??= storage?.inspectGroup(scope),
          builder: (context, snapshot) =>
              Text(snapshot.data?.title ?? 'Telegram-Gruppe ${scope.chatId}'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog),
            child: const Text('Schließen'),
          ),
        ],
      ),
    );
  }

  Future<void> _legacyBackups() async {
    final workspace = widget.telegram;
    final storage = workspace.storage;
    final authorization = workspace.auth.readyAuthorization;
    var scope = await workspace.readGroup();
    if (!mounted) return;
    if (scope == null && storage != null && authorization != null) {
      final choice = await showStorageGroups(
        context,
        storage,
        workspace,
        authorization,
      );
      if (!mounted || choice?.existing == null) return;
      final group = choice!.existing!;
      await workspace.selectGroup(group, authorization: authorization);
      scope = group;
    }
    if (!mounted) return;
    if (scope == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Verbinde Telegram, um die bisherige TVL-Backupgruppe auszuwählen.',
          ),
        ),
      );
      return;
    }
    if (storage != null &&
        workspace.auth.state.onlineReady &&
        identical(workspace.auth.readyAuthorization, authorization)) {
      await showStorageTopics(context, storage, scope, widget.local, workspace);
    } else {
      await showOfflineRemoteCatalog(
        context,
        widget.local,
        scope,
        workspace: workspace,
      );
    }
  }

  Future<void> _migrate(CloudVaultRecord record, String password) async {
    final session = await _unlock(
      record,
      password: password,
      discoverTopics: false,
    );
    if (session == null) return;
    final legacy = await LocalCatalog.unlock(widget.local, password);
    try {
      final backup = await widget.telegram.readBackupTopic();
      final imported = await session.migrateLegacy(
        legacy,
        backupTopic: backup?.scope == record.topic.scope
            ? backup?.topicId
            : null,
      );
      if (mounted)
        setState(
          () => _notice = '$imported verschlüsselte Dateien übernommen.',
        );
    } finally {
      await legacy.close();
    }
  }

  Future<bool> _confirmRecovery(
    String code, {
    required bool createsGroup,
  }) async {
    var entered = '';
    return await showDialog<bool>(
          context: context,
          builder: (dialog) => StatefulBuilder(
            builder: (context, update) => AlertDialog(
              title: const Text('Wiederherstellungscode sichern'),
              scrollable: true,
              content: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'Bewahre den Code getrennt von deinem Telegram-Konto auf.',
                  ),
                  if (createsGroup) ...[
                    const SizedBox(height: 8),
                    const Text(
                      'Beim Erstellen wird eine neue private Telegram-Gruppe angelegt.',
                    ),
                  ],
                  const SizedBox(height: 12),
                  SelectableText(code),
                  const SizedBox(height: 12),
                  TextField(
                    onChanged: (value) => update(() => entered = value.trim()),
                    autocorrect: false,
                    enableSuggestions: false,
                    decoration: const InputDecoration(
                      labelText: 'Wiederherstellungscode bestätigen',
                    ),
                  ),
                ],
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(dialog, false),
                  child: const Text('Abbrechen'),
                ),
                FilledButton(
                  onPressed: entered == code
                      ? () => Navigator.pop(dialog, true)
                      : null,
                  child: const Text('Tresor erstellen'),
                ),
              ],
            ),
          ),
        ) ??
        false;
  }

  Future<void> _edit(CloudVaultRecord record, CloudVaultSession session) =>
      _run(() async {
        final profile = session.profile!;
        final appearance = await showCloudAppearance(
          context,
          title: 'Tresor bearbeiten',
          initial: profileAppearance(profile),
        );
        if (!mounted || appearance == null) return;
        final updated = CloudVaultProfile(
          name: appearance.name,
          icon: appearance.icon,
          color: appearance.color,
          galleries: profile.galleries,
        );
        await session.saveProfile(updated);
        final cached = await _store.cacheProfile(record, updated);
        if (mounted) setState(() => _replace(cached));
      });

  Future<void> _authenticateGallery({
    CloudVaultRecord? vault,
    String? id,
    bool password = false,
  }) async {
    final record =
        vault ??
        _pendingGalleryVault ??
        _galleryVault ??
        _opened ??
        _records
            .where((item) => widget.telegram.canReadGroup(item.topic.scope))
            .firstOrNull;
    if (record == null || _working || _selection != 1) return;
    final epoch = ++_galleryEpoch;
    final requested =
        id ??
        (_pendingGalleryVault?.id == record.id ? _pendingGalleryId : null);
    setState(() {
      _galleryAuthorized = false;
      _pendingGalleryVault = record;
      _pendingGalleryId = requested;
    });
    await _run(() async {
      var session = _sessions[record.id];
      var authorized = false;
      if (password) {
        final entered = await showLocalVaultPassword(context);
        if (!mounted || epoch != _galleryEpoch || entered == null) return;
        if (session == null) {
          session = await _unlock(record, password: entered);
        } else {
          await _store.verifyPassword(record, entered);
        }
        authorized = session != null;
      } else if (_ios) {
        if (session == null && record.quickAccess) {
          session = await _unlock(record);
          authorized = session != null;
        } else if (session != null) {
          try {
            authorized =
                await const MethodChannel(
                  'app.tevelum/biometrics',
                ).invokeMethod<bool>('authenticateFaceId') ??
                false;
          } on PlatformException {
            authorized = false;
          } on MissingPluginException {
            authorized = false;
          }
        }
      }
      if (mounted && epoch == _galleryEpoch && authorized && _selection == 1) {
        setState(() {
          final previous = _galleryVault;
          _galleryVault =
              _records.where((item) => item.id == record.id).firstOrNull ??
              record;
          _galleryId =
              requested ?? (previous?.id == record.id ? _galleryId : null);
          _pendingGalleryVault = null;
          _pendingGalleryId = null;
          _galleryAuthorized = true;
        });
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final opened = _opened;
    final session = _sessions[opened?.id];
    final gallery = _sessions[_galleryVault?.id];
    final accent = _selection == 0 && opened != null
        ? Color(opened.color)
        : cloudAccent;
    final usable = _records
        .where((record) => widget.telegram.canReadGroup(record.topic.scope))
        .toList();
    return Scaffold(
      body: CloudBackdrop(
        accent: accent,
        child: SafeArea(
          bottom: false,
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 620),
              child: Stack(
                fit: StackFit.expand,
                children: [
                  IndexedStack(
                    index: _selection,
                    children: [
                      if (opened != null && session != null)
                        CloudFiles(
                          key: ValueKey((opened.id, session)),
                          session: session,
                          record: opened,
                          local: _store.localTools(opened),
                          onBack: () => setState(() => _opened = null),
                          onLock: () => unawaited(_lock(opened)),
                          onEdit: () => unawaited(_edit(opened, session)),
                          connected: _connected,
                        )
                      else
                        CloudVaultCards(
                          records: usable,
                          unlocked: _sessions.keys.toSet(),
                          onOpen: (record) => unawaited(_open(record)),
                          onFaceId: (record) =>
                              unawaited(_open(record, faceId: true)),
                          onQuickAccess: _ios
                              ? (record) => unawaited(_quickAccess(record))
                              : null,
                          onGroup: (record) =>
                              unawaited(_showVaultGroup(record)),
                          onAdd: () => unawaited(_attach()),
                          onSettings: () => _select(3),
                          onRefresh: _reload,
                          busy: _working,
                          notice: _notice,
                        ),
                      if (_selection == 1 &&
                          _galleryAuthorized &&
                          gallery != null &&
                          _galleryVault != null)
                        Navigator(
                          key: ValueKey(_galleryEpoch),
                          onDidRemovePage: (_) {},
                          pages: [
                            MaterialPage<void>(
                              child: CloudGalleryPane(
                                session: gallery,
                                vault: _galleryVault!,
                                selected: _galleryId,
                                otherVaults: usable
                                    .where(
                                      (record) =>
                                          record.id != _galleryVault!.id,
                                    )
                                    .toList(),
                                onVault: (record) => unawaited(
                                  _authenticateGallery(vault: record),
                                ),
                                onSelect: (id) =>
                                    unawaited(_authenticateGallery(id: id)),
                                sourceVaults: {
                                  for (final record in usable)
                                    if (record.id != _galleryVault!.id &&
                                        _sessions[record.id] != null)
                                      record: _sessions[record.id]!,
                                },
                                onExternalGallery: (record, id) => unawaited(
                                  _authenticateGallery(vault: record, id: id),
                                ),
                              ),
                            ),
                          ],
                        )
                      else
                        _GalleryLock(
                          busy: _working,
                          hasVault: usable.isNotEmpty,
                          notice: _notice,
                          faceId: _ios
                              ? () => unawaited(_authenticateGallery())
                              : null,
                          password: () =>
                              unawaited(_authenticateGallery(password: true)),
                        ),
                      const _CloudPage(
                        title: 'Transfers',
                        child: TransferList(),
                      ),
                      _CloudPage(
                        title: 'Einstellungen',
                        child: Column(
                          children: [
                            if (_notice case final notice?)
                              Padding(
                                padding: const EdgeInsets.only(bottom: 8),
                                child: Semantics(
                                  liveRegion: true,
                                  child: Text(notice),
                                ),
                              ),
                            TelegramSettings(workspace: widget.telegram),
                            const SizedBox(height: 8),
                            Card(
                              child: Padding(
                                padding: const EdgeInsets.all(16),
                                child: Column(
                                  crossAxisAlignment:
                                      CrossAxisAlignment.stretch,
                                  children: [
                                    Text(
                                      'Bisheriger TVL-Tresor',
                                      style: Theme.of(
                                        context,
                                      ).textTheme.titleLarge,
                                    ),
                                    const SizedBox(height: 8),
                                    if (_hasLegacy)
                                      CloudActionButton(
                                        label: 'Gespeicherte TVL-Backups',
                                        icon: Icons.inventory_2_outlined,
                                        onPressed: () =>
                                            unawaited(_run(_legacyBackups)),
                                      )
                                    else
                                      CloudActionButton(
                                        label:
                                            'Lokalen TVL-Tresor wiederherstellen',
                                        icon: Icons.restore_rounded,
                                        onPressed: () async {
                                          await showVaultSetup(
                                            context,
                                            widget.local,
                                            VaultSetupMode.recover,
                                          );
                                          await _reload();
                                        },
                                      ),
                                  ],
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  if (_concealed)
                    const BlockSemantics(
                      child: ColoredBox(color: Colors.black),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
      bottomNavigationBar: CloudNavigationBar(
        selection: _selection,
        onSelected: _select,
      ),
    );
  }
}

class _CloudPage extends StatelessWidget {
  const _CloudPage({required this.title, required this.child});
  final String title;
  final Widget child;

  @override
  Widget build(BuildContext context) => ListView(
    padding: const EdgeInsets.all(18),
    children: [
      const CloudBrand(),
      const SizedBox(height: 16),
      Text(
        title,
        style: const TextStyle(fontSize: 33, fontWeight: FontWeight.w800),
      ),
      const SizedBox(height: 15),
      child,
    ],
  );
}

class _GalleryLock extends StatelessWidget {
  const _GalleryLock({
    required this.busy,
    required this.hasVault,
    required this.notice,
    required this.faceId,
    required this.password,
  });

  final bool busy;
  final bool hasVault;
  final String? notice;
  final VoidCallback? faceId;
  final VoidCallback password;

  @override
  Widget build(BuildContext context) => Center(
    child: Padding(
      padding: const EdgeInsets.all(24),
      child: Card(
        color: cloudPanel,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(24),
          side: const BorderSide(color: cloudLine),
        ),
        child: Padding(
          padding: const EdgeInsets.all(22),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(
                Icons.face_retouching_natural_outlined,
                size: 52,
                color: cloudAccent,
              ),
              const SizedBox(height: 12),
              Text(
                faceId == null
                    ? 'Galerie entsperren'
                    : 'Mit Face ID entsperren',
                textAlign: TextAlign.center,
                style: const TextStyle(
                  fontSize: 24,
                  fontWeight: FontWeight.w800,
                ),
              ),
              const SizedBox(height: 9),
              Text(
                notice ??
                    (hasVault
                        ? 'Deine Galerie ist geschützt.'
                        : 'Füge einen Cloud-Tresor hinzu.'),
                style: const TextStyle(color: cloudMuted),
                textAlign: TextAlign.center,
              ),
              if (busy) const LinearProgressIndicator(),
              if (hasVault) ...[
                const SizedBox(height: 14),
                if (faceId != null)
                  FilledButton(
                    onPressed: busy ? null : faceId,
                    child: const Text('Face ID'),
                  ),
                OutlinedButton.icon(
                  onPressed: busy ? null : password,
                  icon: const Icon(Icons.key_outlined),
                  label: const Text('Passwort verwenden'),
                ),
              ],
            ],
          ),
        ),
      ),
    ),
  );
}
