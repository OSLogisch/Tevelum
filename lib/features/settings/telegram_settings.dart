import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr/qr.dart';

import '../../adapters/platform/device_secret_store.dart';

import '../../adapters/telegram/telegram_auth_controller.dart';
import '../../adapters/telegram/telegram_profile_store.dart';
import '../../services/local_vault.dart';
import '../../services/storage_transport.dart';
import '../../services/telegram_workspace.dart';
import 'offline_remote_catalog_dialog.dart';
import 'storage_group_dialog.dart';
import 'storage_topics_dialog.dart';

class TelegramSettings extends StatefulWidget {
  const TelegramSettings({super.key, required this.workspace, this.vault});

  final TelegramWorkspace? workspace;
  final LocalVault? vault;

  @override
  State<TelegramSettings> createState() => _TelegramSettingsState();
}

class _TelegramSettingsState extends State<TelegramSettings> {
  final _apiId = TextEditingController();
  final _apiHash = TextEditingController();
  final _input = TextEditingController();
  var _autoOpen = true;
  var _working = false;
  var _cancellingLogin = false;
  var _configured = false;
  String? _error;
  StorageScope? _scope;
  TelegramAuthStep? _changePhoneFrom;

  @override
  void initState() {
    super.initState();
    _refreshProfile();
  }

  Future<void> _refreshProfile() async {
    try {
      final autoOpen = await widget.workspace?.autoOpen();
      final group = await widget.workspace?.readGroup();
      if (mounted) {
        setState(() {
          _configured = autoOpen != null;
          if (autoOpen != null) _autoOpen = autoOpen;
          _scope = group;
        });
      }
    } on Object {
      if (mounted)
        setState(() => _error = 'Das Telegram-Profil ist nicht zugänglich.');
    }
  }

  @override
  void dispose() {
    _apiId.dispose();
    _apiHash.dispose();
    _input.dispose();
    super.dispose();
  }

  Future<void> _run(Future<void> Function() task) async {
    if (_working) return;
    setState(() {
      _working = true;
      _error = null;
    });
    try {
      await task();
      await _refreshProfile();
    } on Object catch (error) {
      if (mounted) setState(() => _error = _setupError(error));
    } finally {
      if (mounted) setState(() => _working = false);
    }
  }

  Future<void> _cancelLogin(TelegramWorkspace workspace) async {
    if (_cancellingLogin) return;
    setState(() => _cancellingLogin = true);
    try {
      await workspace.workOffline();
      await _refreshProfile();
    } on Object catch (error) {
      if (mounted) setState(() => _error = _setupError(error));
    } finally {
      if (mounted) setState(() => _cancellingLogin = false);
    }
  }

  Future<void> _remove(TelegramWorkspace workspace) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: const Text('Telegram von diesem Gerät entfernen'),
        content: const Text(
          'Die lokale Sitzung wird gelöscht. Telegram kann die Sitzung '
          'weiterhin unter Einstellungen → Geräte anzeigen. Dort kannst du '
          'den serverseitigen Zugriff beenden.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog, false),
            child: const Text('Abbrechen'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialog, true),
            child: const Text('Entfernen'),
          ),
        ],
      ),
    );
    if (confirmed == true && mounted) {
      await _run(() => workspace.removeLocalSession(forgetConfiguration: true));
    }
  }

  Future<void> _selectGroup(TelegramWorkspace workspace) async {
    final storage = workspace.storage;
    final authorization = workspace.auth.readyAuthorization;
    if (storage == null || authorization == null) return;
    final scope = await showStorageGroups(
      context,
      storage,
      workspace,
      authorization,
    );
    if (scope != null && mounted) {
      await _run(
        () => workspace.selectGroup(scope, authorization: authorization),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final workspace = widget.workspace;
    final theme = Theme.of(context);
    final isIOS = theme.platform == TargetPlatform.iOS;
    if (workspace == null || !workspace.liveApproved) {
      final status = ListTile(
        contentPadding: isIOS ? const EdgeInsets.all(16) : null,
        leading: Icon(
          Icons.link_off,
          color: isIOS ? theme.colorScheme.primary : null,
        ),
        title: const Text('Telegram-Verbindung'),
        subtitle: Text(
          workspace == null
              ? 'Kein Telegram-Profil eingerichtet'
              : isIOS
              ? 'Die Telegram-Anmeldung ist in dieser Version deaktiviert. '
                    'Deinen Tresor kannst du offline verwenden.'
              : 'Telegram ist für diesen Build gesperrt.',
        ),
      );
      return isIOS ? Card(child: status) : status;
    }
    final auth = workspace.auth;
    return StreamBuilder<TelegramAuthState>(
      stream: auth.states,
      initialData: auth.state,
      builder: (context, snapshot) {
        final state = snapshot.data ?? auth.state;
        final step = state.step;
        final working =
            _working || auth.phoneRequestPending || _cancellingLogin;
        final enteringPhone =
            step == TelegramAuthStep.phone || _changePhoneFrom == step;
        final problem = _problem(state.problem);
        final registration = auth.testRegistrationTerms;
        void submitLogin() {
          if (working) return;
          _run(() async {
            final input = _input.text;
            _input.clear();
            if (enteringPhone) {
              await auth.submitPhone(input);
              if (mounted && auth.state.problem == null) {
                setState(() => _changePhoneFrom = null);
              }
              return;
            }
            await (step == TelegramAuthStep.code
                ? auth.submitCode(input)
                : auth.submitPassword(input));
          });
        }

        final colors = theme.colorScheme;
        final title = Text(
          'Telegram-Verbindung',
          style: theme.textTheme.titleLarge,
        );
        final connection = Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (isIOS)
              Row(
                children: [
                  Icon(Icons.send_rounded, color: colors.primary),
                  const SizedBox(width: 12),
                  Expanded(child: title),
                ],
              )
            else
              title,
            const SizedBox(height: 8),
            Text(
              workspace.useTestDc
                  ? 'Telegram-Testserver. Nur reservierte Testnummern und synthetische Dateien verwenden.'
                  : 'Tevelum ist unabhängig und verbindet dein Gerät über die Telegram-API.',
            ),
            const SizedBox(height: 16),
            if (_error case final error?)
              Semantics(
                liveRegion: true,
                child: Text(error, style: TextStyle(color: colors.error)),
              ),
            if (problem != null)
              Semantics(
                liveRegion: true,
                child: Text(problem, style: TextStyle(color: colors.error)),
              ),
            if (working) const LinearProgressIndicator(),
            if (auth.phoneRequestPending) const Text('Warte auf Telegram …'),
            if (step == TelegramAuthStep.opening ||
                step == TelegramAuthStep.closing ||
                step == TelegramAuthStep.loggingOut)
              const LinearProgressIndicator()
            else if (step == TelegramAuthStep.ready) ...[
              if (isIOS)
                Row(
                  children: [
                    Icon(
                      state.onlineReady
                          ? Icons.check_circle_outline
                          : Icons.cloud_off_outlined,
                      color: colors.primary,
                      size: 20,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        state.onlineReady ? 'Verbunden' : 'Offline',
                        style: theme.textTheme.titleMedium,
                      ),
                    ),
                  ],
                )
              else
                Text(
                  'Konto ${state.accountId ?? ''} · ${state.onlineReady ? 'Online' : 'Offline'}',
                ),
              if (isIOS && state.onlineReady) ...[
                const SizedBox(height: 16),
                Text('Dateiablage', style: theme.textTheme.titleMedium),
              ],
              if (state.onlineReady)
                OutlinedButton(
                  onPressed: working ? null : () => _selectGroup(workspace),
                  child: Text(
                    _scope?.accountId == state.accountId
                        ? 'Andere Speichergruppe auswählen'
                        : 'Speichergruppe auswählen',
                  ),
                ),
              if (state.onlineReady && _scope?.accountId == state.accountId)
                OutlinedButton(
                  onPressed: working
                      ? null
                      : () {
                          final active = workspace.storage;
                          if (active != null)
                            showStorageTopics(
                              context,
                              active,
                              _scope!,
                              widget.vault,
                              workspace,
                            );
                        },
                  child: const Text('Themen der Speichergruppe'),
                ),
            ] else if (step == TelegramAuthStep.qr) ...[
              const Text(
                'Scanne den QR-Code in Telegram unter Einstellungen → Geräte.',
              ),
              if (_loginCode(state.qrLink) case final image?)
                Align(
                  child: Semantics(
                    image: true,
                    label: 'QR-Code zur Telegram-Anmeldung',
                    child: CustomPaint(
                      size: const Size.square(200),
                      painter: _LoginQrPainter(image),
                    ),
                  ),
                )
              else
                const Text('Telegram hat noch keinen QR-Code bereitgestellt.'),
              TextButton(
                onPressed: working ? null : () => _run(auth.restartPhoneLogin),
                child: const Text('Mit Telefonnummer anmelden'),
              ),
            ] else if (enteringPhone ||
                step == TelegramAuthStep.code ||
                step == TelegramAuthStep.password) ...[
              TextField(
                key: ValueKey((step, enteringPhone)),
                controller: _input,
                enabled: !working,
                obscureText: !enteringPhone,
                autocorrect: false,
                enableSuggestions: false,
                keyboardType: switch (enteringPhone
                    ? TelegramAuthStep.phone
                    : step) {
                  TelegramAuthStep.phone => TextInputType.phone,
                  TelegramAuthStep.code when isIOS => TextInputType.number,
                  _ => TextInputType.text,
                },
                autofillHints: isIOS
                    ? switch (enteringPhone ? TelegramAuthStep.phone : step) {
                        TelegramAuthStep.phone => const [
                          AutofillHints.telephoneNumber,
                        ],
                        TelegramAuthStep.code => const [
                          AutofillHints.oneTimeCode,
                        ],
                        _ => null,
                      }
                    : null,
                textInputAction: isIOS ? TextInputAction.go : null,
                onSubmitted: isIOS ? (_) => submitLogin() : null,
                decoration: InputDecoration(
                  labelText: enteringPhone ? _phoneLabel : _label(state),
                ),
              ),
              const SizedBox(height: 8),
              FilledButton(
                onPressed: working ? null : submitLogin,
                child: const Text('Weiter'),
              ),
            ] else if (registration != null)
              FilledButton(
                onPressed: working
                    ? null
                    : () => _run(() async {
                        final accepted = await showDialog<bool>(
                          context: context,
                          builder: (context) => AlertDialog(
                            title: const Text('Telegram-Testkonto erstellen'),
                            scrollable: true,
                            content: Text(
                              [
                                'Der Anzeigename lautet Tevelum Test.',
                                if (registration.text.isNotEmpty)
                                  registration.text,
                                if (registration.minAge > 0)
                                  'Ich bin mindestens ${registration.minAge} Jahre alt.',
                              ].join('\n\n'),
                            ),
                            actions: [
                              TextButton(
                                onPressed: () => Navigator.pop(context, false),
                                child: const Text('Abbrechen'),
                              ),
                              FilledButton(
                                onPressed: () => Navigator.pop(context, true),
                                child: const Text('Akzeptieren und erstellen'),
                              ),
                            ],
                          ),
                        );
                        if (accepted == true && mounted) {
                          await auth.registerTestAccount();
                        }
                      }),
                child: const Text('Testkonto erstellen'),
              )
            else if (step == TelegramAuthStep.extraVerification)
              const Text(
                'Telegram verlangt eine zusätzliche Prüfung. Du kannst lokal weiterarbeiten.',
              )
            else if (_configured)
              FilledButton(
                onPressed: working ? null : () => _run(workspace.start),
                child: Text(
                  state.problem == TelegramAuthProblem.sessionRevoked
                      ? 'Erneut bei Telegram anmelden'
                      : 'Telegram öffnen',
                ),
              )
            else ...[
              if (isIOS) ...[
                const Text(
                  'Gib die API-ID und den API-Hash für Tevelum ein. '
                  'Die Zugangsdaten werden auf diesem Gerät gespeichert.',
                ),
                const SizedBox(height: 12),
              ],
              TextField(
                controller: _apiId,
                keyboardType: TextInputType.number,
                enableSuggestions: false,
                decoration: const InputDecoration(labelText: 'API-ID'),
              ),
              const SizedBox(height: 8),
              TextField(
                controller: _apiHash,
                obscureText: true,
                enableSuggestions: false,
                autocorrect: false,
                decoration: const InputDecoration(labelText: 'API-Hash'),
              ),
              SwitchListTile.adaptive(
                value: _autoOpen,
                onChanged: working
                    ? null
                    : (value) => setState(() => _autoOpen = value),
                title: const Text('Telegram beim Start öffnen'),
              ),
              FilledButton(
                onPressed: working
                    ? null
                    : () => _run(() async {
                        await workspace.configure(
                          apiId: int.tryParse(_apiId.text.trim()) ?? 0,
                          apiHash: _apiHash.text,
                          autoOpen: _autoOpen,
                        );
                        if (mounted) {
                          _apiId.clear();
                          _apiHash.clear();
                        }
                      }),
                child: const Text('Telegram verbinden'),
              ),
            ],
            if (state.canRequestQr) ...[
              TextButton.icon(
                icon: const Icon(Icons.qr_code_rounded),
                label: const Text('Mit QR-Code anmelden'),
                onPressed: working
                    ? null
                    : () {
                        _input.clear();
                        setState(() => _changePhoneFrom = null);
                        _run(auth.requestQrLogin);
                      },
              ),
              if (step != TelegramAuthStep.phone)
                TextButton(
                  onPressed: working
                      ? null
                      : () {
                          _input.clear();
                          setState(
                            () =>
                                _changePhoneFrom = enteringPhone ? null : step,
                          );
                        },
                  child: Text(
                    enteringPhone ? 'Zurück' : 'Mit Telefonnummer anmelden',
                  ),
                ),
            ],
            TextButton.icon(
              icon: const Icon(Icons.copy_rounded),
              label: const Text('Verbindungsdiagnose kopieren'),
              onPressed: () async {
                await Clipboard.setData(
                  ClipboardData(text: workspace.connectionReport()),
                );
                if (context.mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(
                      content: Text('Verbindungsdiagnose kopiert.'),
                    ),
                  );
                }
              },
            ),
            if (_configured) ...[
              const SizedBox(height: 12),
              if (isIOS) ...[
                const Divider(),
                const SizedBox(height: 8),
                Text('Sitzung', style: theme.textTheme.titleMedium),
              ],
              SwitchListTile.adaptive(
                contentPadding: EdgeInsets.zero,
                value: _autoOpen,
                onChanged: working
                    ? null
                    : (value) => _run(() => workspace.setAutoOpen(value)),
                title: const Text('Telegram beim Start öffnen'),
              ),
              OutlinedButton(
                onPressed: _cancellingLogin
                    ? null
                    : auth.phoneRequestPending
                    ? () => _cancelLogin(workspace)
                    : working
                    ? null
                    : () => _run(workspace.workOffline),
                child: const Text('Offline arbeiten'),
              ),
              if (step == TelegramAuthStep.ready)
                OutlinedButton(
                  onPressed: working ? null : () => _run(auth.logout),
                  child: const Text('Von Telegram abmelden'),
                ),
              TextButton(
                onPressed: working ? null : () => _remove(workspace),
                child: const Text('Nur von diesem Gerät entfernen'),
              ),
            ],
            if (_scope case final scope? when workspace.canReadGroup(scope))
              if (widget.vault case final vault?)
                OutlinedButton.icon(
                  onPressed: working
                      ? null
                      : () => showOfflineRemoteCatalog(
                          context,
                          vault,
                          scope,
                          workspace: workspace,
                        ),
                  icon: const Icon(Icons.inventory_2_outlined),
                  label: const Text('Gespeicherten Telegram-Katalog öffnen'),
                ),
          ],
        );
        if (!isIOS) return connection;
        return Card(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: InputDecorationTheme(
              data: theme.inputDecorationTheme.copyWith(
                fillColor: colors.surfaceContainerLow,
              ),
              child: connection,
            ),
          ),
        );
      },
    );
  }

  static const _telegramTwoFactorLabel = 'Telegram-2FA-Passwort';
  static const _phoneLabel = 'Telefonnummer mit Ländervorwahl';

  String _label(TelegramAuthState state) => switch (state.step) {
    TelegramAuthStep.phone => _phoneLabel,
    TelegramAuthStep.password => _telegramTwoFactorLabel,
    _ => switch (state.code?.delivery) {
      TelegramCodeDelivery.telegram => 'Bestätigungscode aus Telegram',
      TelegramCodeDelivery.sms => 'SMS-Bestätigungscode',
      TelegramCodeDelivery.call => 'Bestätigungscode aus dem Anruf',
      _ => 'Telegram-Bestätigungscode',
    },
  };

  String _setupError(Object error) => switch (error) {
    TelegramProfileException(code: TelegramProfileError.invalidConfiguration) =>
      'Die API-ID muss eine positive Zahl sein. Der API-Hash muss aus 32 Hexadezimalzeichen bestehen.',
    TelegramProfileException(
      code: TelegramProfileError.configurationConflict,
    ) =>
      'Die API-Daten passen nicht zum gespeicherten Profil. Entferne die lokale Telegram-Konfiguration, bevor du andere Daten eingibst.',
    TelegramProfileException(code: TelegramProfileError.sessionInUse) =>
      'Die lokale Telegram-Sitzung wird bereits verwendet. Beende Tevelum und öffne die App erneut.',
    TelegramProfileException() =>
      'Das lokale Telegram-Profil konnte nicht geöffnet werden.',
    DeviceSecretStoreException(
      code: DeviceSecretStoreError.missingNativeBridge,
    ) =>
      'Die native iOS-Speicheranbindung ist in diesem Build nicht verfügbar. Kopiere die Verbindungsdiagnose.',
    DeviceSecretStoreException(nativeStatus: -34018) =>
      'iOS verweigert den Schlüsselbundzugriff für diese App-Signatur. Kopiere die Verbindungsdiagnose.',
    DeviceSecretStoreException(
      operation: DeviceSecretOperation.sessionAcquire ||
          DeviceSecretOperation.sessionHasData ||
          DeviceSecretOperation.sessionPrepare ||
          DeviceSecretOperation.sessionRelease,
    ) =>
      'Der geschützte Telegram-Sitzungsordner ist nicht verfügbar. Kopiere die Verbindungsdiagnose.',
    DeviceSecretStoreException() =>
      'Der iOS-Schlüsselbund ist nicht verfügbar. Entsperre das Gerät und kopiere bei erneutem Fehler die Verbindungsdiagnose.',
    _ =>
      'Die Telegram-Aktion ist fehlgeschlagen. Kopiere die Verbindungsdiagnose für die Fehlersuche.',
  };

  String? _problem(TelegramAuthProblem? problem) => switch (problem) {
    null => null,
    TelegramAuthProblem.invalidPhone => 'Die Telefonnummer ist ungültig.',
    TelegramAuthProblem.invalidCode => 'Der Bestätigungscode ist falsch.',
    TelegramAuthProblem.expiredCode => 'Der Bestätigungscode ist abgelaufen.',
    TelegramAuthProblem.invalidPassword =>
      'Das Telegram-2FA-Passwort ist falsch.',
    TelegramAuthProblem.nativeTdlib =>
      'Die native TDLib konnte nicht geladen oder initialisiert werden. Kopiere die Verbindungsdiagnose.',
    TelegramAuthProblem.parametersRejected =>
      'TDLib hat die Startparameter abgelehnt. Prüfe die API-Daten und kopiere die Verbindungsdiagnose.',
    TelegramAuthProblem.secretStore =>
      'Der geschützte Sitzungsschlüssel oder der Sitzungsordner ist nicht verfügbar. Kopiere die Verbindungsdiagnose.',
    TelegramAuthProblem.profileInUse =>
      'Die lokale Telegram-Sitzung ist geöffnet. Starte Tevelum neu.',
    TelegramAuthProblem.profileUnavailable =>
      'TDLib konnte die geschützte Telegram-Sitzung nicht öffnen. Kopiere die Verbindungsdiagnose.',
    TelegramAuthProblem.network => 'Telegram ist derzeit offline.',
    TelegramAuthProblem.missingDatabaseKey =>
      'Der lokale Sitzungsschlüssel fehlt.',
    TelegramAuthProblem.invalidDatabaseKey =>
      'Die Telegram-Sitzung konnte nicht entschlüsselt werden.',
    TelegramAuthProblem.unlockCancelled =>
      'Die Geräteentsperrung wurde abgebrochen.',
    TelegramAuthProblem.sessionRevoked =>
      'Telegram hat die Sitzung widerrufen.',
    TelegramAuthProblem.logoutPending =>
      'Die Abmeldung wird beim nächsten Online-Start fortgesetzt.',
    TelegramAuthProblem.timeout =>
      'Telegram hat nicht rechtzeitig geantwortet.',
    _ => 'Die Telegram-Sitzung ist derzeit nicht verfügbar.',
  };
}

QrImage? _loginCode(String? link) {
  if (link == null ||
      link.length > 512 ||
      !RegExp(r'^tg://login\?token=[A-Za-z0-9_-]+$').hasMatch(link)) {
    return null;
  }
  return QrImage(
    QrCode.fromData(data: link, errorCorrectLevel: QrErrorCorrectLevel.M),
  );
}

final class _LoginQrPainter extends CustomPainter {
  const _LoginQrPainter(this.image);

  final QrImage image;

  @override
  void paint(Canvas canvas, Size size) {
    final bounds = Offset.zero & size;
    canvas.drawRect(bounds, Paint()..color = Colors.white);
    const quietZone = 4;
    final scale = (size.shortestSide / (image.moduleCount + quietZone * 2))
        .floorToDouble();
    if (scale == 0) return;
    final half = image.moduleCount * scale / 2;
    final start = bounds.center - Offset(half, half);
    final module = Paint()
      ..color = Colors.black
      ..isAntiAlias = false;
    for (var row = 0; row < image.moduleCount; row++) {
      for (var column = 0; column < image.moduleCount; column++) {
        if (image.isDark(row, column)) {
          canvas.drawRect(
            Rect.fromLTWH(
              start.dx + column * scale,
              start.dy + row * scale,
              scale,
              scale,
            ),
            module,
          );
        }
      }
    }
  }

  @override
  bool shouldRepaint(_LoginQrPainter oldDelegate) => image != oldDelegate.image;
}
