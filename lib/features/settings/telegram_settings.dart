import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr/qr.dart';

import '../../adapters/platform/device_secret_store.dart';
import '../../adapters/telegram/telegram_auth_controller.dart';
import '../../adapters/telegram/telegram_profile_store.dart';
import '../../app/tevelum_design.dart';
import '../../services/local_vault.dart';
import '../../services/storage_transport.dart';
import '../../services/telegram_workspace.dart';
import '../files/vault_operation_dialog.dart';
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
  var _configured = false;
  String? _error;
  StorageScope? _scope;

  @override
  void initState() {
    super.initState();
    _refreshProfile();
  }

  Future<void> _refreshProfile() async {
    try {
      final autoOpen = await widget.workspace?.autoOpen();
      final group = await widget.workspace?.readGroup(
        vaultId: widget.vault?.id,
      );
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
    if (!await authorizeProtectedVault(context, widget.vault) || !mounted)
      return;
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
        () => workspace.selectGroup(
          scope,
          authorization: authorization,
          vaultId: widget.vault?.id,
        ),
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
        leading: const TevelumIconBadge(Icons.link_off),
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
      return TevelumPanel(child: status);
    }
    final auth = workspace.auth;
    return StreamBuilder<TelegramAuthState>(
      stream: auth.states,
      initialData: auth.state,
      builder: (context, snapshot) {
        final state = snapshot.data ?? auth.state;
        final step = state.step;
        final problem = _problem(state.problem);
        final registration = auth.testRegistrationTerms;
        final inputBlocked = _working || auth.inputAwaitingTdlib;
        void submitLogin() {
          if (inputBlocked) return;
          _run(() {
            final input = _input.text;
            _input.clear();
            return switch (step) {
              TelegramAuthStep.phone => auth.submitPhone(input.trim()),
              TelegramAuthStep.code => auth.submitCode(input.trim()),
              _ => auth.submitPassword(input),
            };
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
                  const TevelumIconBadge(Icons.send_rounded),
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
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.switch_account_outlined),
              title: Text(
                workspace.usesSecondaryAccount ? 'Zweitkonto' : 'Hauptkonto',
              ),
              subtitle: Text(
                workspace.usesSecondaryAccount
                    ? 'Verwendet die Speichergruppe des Hauptkontos.'
                    : 'Ein Zweitkonto kann dieselbe Speichergruppe nutzen.',
              ),
            ),
            OutlinedButton(
              onPressed: inputBlocked
                  ? null
                  : () => _run(() async {
                      _apiId.clear();
                      _apiHash.clear();
                      _input.clear();
                      await workspace.switchAccount(
                        secondary: !workspace.usesSecondaryAccount,
                      );
                    }),
              child: Text(
                workspace.usesSecondaryAccount
                    ? 'Zum Hauptkonto wechseln'
                    : 'Zum Zweitkonto wechseln',
              ),
            ),
            if (_working) const LinearProgressIndicator(),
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
              if (state.onlineReady && workspace.usesSecondaryAccount)
                OutlinedButton(
                  onPressed: _working
                      ? null
                      : () => _run(() async {
                          final scope = await workspace.readGroup(
                            vaultId: widget.vault?.id,
                          );
                          if (scope == null) {
                            throw const StorageTransportException(
                              StorageTransportProblem.forbidden,
                            );
                          }
                        }),
                  child: const Text('Gemeinsame Speichergruppe prüfen'),
                ),
              if (state.onlineReady && !workspace.usesSecondaryAccount)
                OutlinedButton(
                  onPressed: _working ? null : () => _selectGroup(workspace),
                  child: Text(
                    _scope?.accountId == state.accountId
                        ? 'Andere Speichergruppe auswählen'
                        : 'Speichergruppe auswählen',
                  ),
                ),
              if (state.onlineReady && _scope?.accountId == state.accountId)
                OutlinedButton(
                  onPressed: _working
                      ? null
                      : () => _run(() async {
                          if (!await authorizeProtectedVault(
                                context,
                                widget.vault,
                              ) ||
                              !mounted)
                            return;
                          final active = workspace.storage;
                          final scope = await workspace.readGroup(
                            vaultId: widget.vault?.id,
                          );
                          if (mounted && active != null && scope != null) {
                            await showStorageTopics(
                              context,
                              active,
                              scope,
                              widget.vault,
                              workspace,
                            );
                          }
                        }),
                  child: const Text('Themen der Speichergruppe'),
                ),
            ] else if (step == TelegramAuthStep.phone ||
                step == TelegramAuthStep.code ||
                step == TelegramAuthStep.password) ...[
              if (step == TelegramAuthStep.phone) ...[
                OutlinedButton(
                  onPressed: inputBlocked
                      ? null
                      : () => _run(auth.requestQrLogin),
                  child: const Text('Mit Telegram anmelden'),
                ),
                const SizedBox(height: 12),
              ],
              TextField(
                key: ValueKey(step),
                controller: _input,
                enabled: !inputBlocked,
                obscureText: step != TelegramAuthStep.phone,
                autocorrect: false,
                enableSuggestions: false,
                keyboardType: switch (step) {
                  TelegramAuthStep.phone => TextInputType.phone,
                  TelegramAuthStep.code when isIOS => TextInputType.number,
                  _ => TextInputType.text,
                },
                autofillHints: isIOS
                    ? switch (step) {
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
                decoration: InputDecoration(labelText: _label(state)),
              ),
              const SizedBox(height: 8),
              FilledButton(
                onPressed: inputBlocked ? null : submitLogin,
                child: Text(
                  step == TelegramAuthStep.phone
                      ? 'Mit Telefonnummer anmelden'
                      : 'Weiter',
                ),
              ),
            ] else if (step == TelegramAuthStep.qr) ...[
              if (state.qrLink case final link?) ...[
                if (workspace.useTestDc)
                  const Text(
                    'Verwende eine Telegram-Sitzung auf den Testservern.',
                  ),
                const Text(
                  'Öffne Telegram auf einem anderen Gerät. Wähle unter '
                  'Einstellungen → Geräte die Option zum Verknüpfen eines '
                  'Geräts und scanne diesen QR-Code.',
                ),
                const SizedBox(height: 12),
                Center(
                  child: CustomPaint(
                    size: const Size.square(240),
                    painter: _TelegramLoginQr(link),
                    child: SizedBox.square(
                      dimension: 240,
                      child: Semantics(label: 'Telegram-Anmeldecode'),
                    ),
                  ),
                ),
              ] else
                const Text('Telegram hat keinen lesbaren QR-Code geliefert.'),
            ] else if (registration != null)
              FilledButton(
                onPressed: inputBlocked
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
            else if (_configured &&
                state.problem != TelegramAuthProblem.sessionRevoked)
              FilledButton(
                onPressed: _working ? null : () => _run(workspace.start),
                child: const Text('Telegram öffnen'),
              )
            else if (!_configured) ...[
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
                onChanged: _working
                    ? null
                    : (value) => setState(() => _autoOpen = value),
                title: const Text('Telegram beim Start öffnen'),
              ),
              FilledButton(
                onPressed: _working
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
                onChanged: _working
                    ? null
                    : (value) => _run(() => workspace.setAutoOpen(value)),
                title: const Text('Telegram beim Start öffnen'),
              ),
              OutlinedButton(
                onPressed: _working ? null : () => _run(workspace.workOffline),
                child: const Text('Offline arbeiten'),
              ),
              if (step == TelegramAuthStep.ready)
                OutlinedButton(
                  onPressed: _working ? null : () => _run(auth.logout),
                  child: const Text('Von Telegram abmelden'),
                ),
              TextButton(
                onPressed: _working ? null : () => _remove(workspace),
                child: const Text('Nur von diesem Gerät entfernen'),
              ),
            ],
            if (_scope case final scope? when workspace.canReadGroup(scope))
              if (widget.vault case final vault?)
                OutlinedButton.icon(
                  onPressed: _working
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
        return TevelumPanel(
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

  String _label(TelegramAuthState state) => switch (state.step) {
    TelegramAuthStep.phone => 'Telefonnummer mit Ländervorwahl',
    TelegramAuthStep.password => _telegramTwoFactorLabel,
    _ => switch (state.code?.delivery) {
      TelegramCodeDelivery.telegram => 'Bestätigungscode aus Telegram',
      TelegramCodeDelivery.sms => 'SMS-Bestätigungscode',
      TelegramCodeDelivery.call => 'Bestätigungscode aus dem Anruf',
      _ => 'Telegram-Bestätigungscode',
    },
  };

  String _setupError(Object error) => switch (error) {
    StorageTransportException(problem: StorageTransportProblem.forbidden) =>
      'Beide Konten müssen unterschiedliche Administratoren derselben privaten Speichergruppe sein.',
    StorageTransportException(problem: StorageTransportProblem.unavailable) =>
      'Warte, bis der Upload oder der Verbindungswechsel abgeschlossen ist.',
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
      'Die Telegram-Sitzung wurde gesperrt. Prüfe zuerst die aktiven Geräte in der offiziellen Telegram-App.',
    TelegramAuthProblem.logoutPending =>
      'Die Abmeldung wird beim nächsten Online-Start fortgesetzt.',
    TelegramAuthProblem.timeout =>
      'Telegram hat nicht rechtzeitig geantwortet. Warte auf den nächsten Schritt oder schließe die Verbindung über „Offline arbeiten“.',
    _ => 'Die Telegram-Sitzung ist derzeit nicht verfügbar.',
  };
}

final class _TelegramLoginQr extends CustomPainter {
  _TelegramLoginQr(this.link);

  final String link;

  @override
  void paint(Canvas canvas, Size size) {
    final image = QrImage(
      QrCode.fromData(data: link, errorCorrectLevel: QrErrorCorrectLevel.M),
    );
    final module = (size.shortestSide / (image.moduleCount + 8))
        .floorToDouble();
    final offset = ((size.shortestSide - image.moduleCount * module) / 2)
        .floorToDouble();
    final paint = Paint()..color = Colors.white;
    canvas.drawRect(Offset.zero & size, paint);
    paint.color = Colors.black;
    paint.isAntiAlias = false;
    for (var row = 0; row < image.moduleCount; row++) {
      for (var column = 0; column < image.moduleCount; column++) {
        if (image.isDark(row, column)) {
          canvas.drawRect(
            Rect.fromLTWH(
              offset + column * module,
              offset + row * module,
              module,
              module,
            ),
            paint,
          );
        }
      }
    }
  }

  @override
  bool shouldRepaint(_TelegramLoginQr oldDelegate) => link != oldDelegate.link;
}
