import 'dart:async';

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../features/files/local_catalog_view.dart';
import '../features/files/vault_setup_dialog.dart';
import '../features/files/vault_password_dialog.dart';
import '../features/messaging/telegram_chats.dart';
import '../features/settings/telegram_settings.dart';
import '../features/transfers/transfer_list.dart';
import '../services/local_vault.dart';
import '../services/telegram_workspace.dart';
import 'tevelum_design.dart';

const _telegramNotice =
    'Tevelum ist eine unabhängige App. Für die optionale Online-Verbindung '
    'nutzt Tevelum die Telegram-API.';

enum _Section {
  files('Files', Icons.folder_outlined),
  transfers('Transfers', Icons.swap_vert),
  settings('Settings', Icons.settings_outlined);

  const _Section(this.label, this.icon);

  final String label;
  final IconData icon;

  String get iosLabel => switch (this) {
    files => 'Dateien',
    transfers => 'Transfers',
    settings => 'Einstellungen',
  };

  IconData get iosIcon => switch (this) {
    files => Icons.folder_outlined,
    transfers => Icons.swap_vert_rounded,
    settings => Icons.settings_outlined,
  };

  IconData get iosActiveIcon => switch (this) {
    files => Icons.folder_rounded,
    transfers => Icons.swap_vert_rounded,
    settings => Icons.settings_rounded,
  };
}

class TevelumApp extends StatefulWidget {
  const TevelumApp({
    super.key,
    this.vault,
    this.telegram,
    this.offline = false,
  });

  final LocalVault? vault;
  final TelegramWorkspace? telegram;
  final bool offline;

  @override
  State<TevelumApp> createState() => _TevelumAppState();
}

class _TevelumAppState extends State<TevelumApp> {
  final _session = VaultSession();

  @override
  void didUpdateWidget(TevelumApp oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.vault, widget.vault)) _session.lock();
  }

  @override
  void dispose() {
    _session.lock();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => MaterialApp(
    builder: (_, child) => VaultSessionScope(session: _session, child: child!),
    title: 'Tevelum',
    debugShowCheckedModeBanner: false,
    theme: _theme,
    home: _Workspace(
      vault: widget.vault,
      telegram: widget.telegram,
      offline: widget.offline,
    ),
  );

  static final _theme = buildTevelumTheme();
}

class _Workspace extends StatefulWidget {
  const _Workspace({
    required this.vault,
    required this.telegram,
    required this.offline,
  });

  final LocalVault? vault;
  final TelegramWorkspace? telegram;
  final bool offline;

  @override
  State<_Workspace> createState() => _WorkspaceState();
}

class _WorkspaceState extends State<_Workspace> with WidgetsBindingObserver {
  var _section = _Section.files;
  var _hasVault = false;
  var _observingPresence = false;

  @override
  void initState() {
    super.initState();
    _observeIosPresence();
    unawaited(_refreshVault());
    unawaited(_startTelegram());
  }

  void _observeIosPresence() {
    if (defaultTargetPlatform != TargetPlatform.iOS ||
        widget.telegram?.liveApproved != true) {
      return;
    }
    _observingPresence = true;
    final binding = WidgetsBinding.instance;
    binding.addObserver(this);
    if (binding.lifecycleState case final state?) {
      didChangeAppLifecycleState(state);
    }
  }

  void _stopObservingPresence(TelegramWorkspace? workspace) {
    if (!_observingPresence) return;
    WidgetsBinding.instance.removeObserver(this);
    _observingPresence = false;
    workspace?.auth.setAppForeground(false);
  }

  @override
  void didUpdateWidget(_Workspace oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.telegram, widget.telegram)) {
      _stopObservingPresence(oldWidget.telegram);
      _observeIosPresence();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final foreground = switch (state) {
      AppLifecycleState.resumed => true,
      AppLifecycleState.inactive => null,
      AppLifecycleState.hidden ||
      AppLifecycleState.paused ||
      AppLifecycleState.detached => false,
    };
    if (_observingPresence && foreground != null) {
      widget.telegram?.auth.setAppForeground(foreground);
    }
  }

  @override
  void dispose() {
    _stopObservingPresence(widget.telegram);
    super.dispose();
  }

  Future<void> _startTelegram() async {
    try {
      await widget.telegram?.start(offline: widget.offline, onlyAutoOpen: true);
    } on Object {
      // The settings view surfaces availability when the user opens it.
    }
  }

  Future<void> _refreshVault() async {
    final vault = widget.vault;
    if (vault == null) return;
    try {
      final exists = await vault.exists();
      if (mounted) setState(() => _hasVault = exists);
    } on Object {
      // Setup reports storage failures when the user opens it.
    }
  }

  Future<void> _setup(VaultSetupMode mode) async {
    final vault = widget.vault;
    if (vault == null) return;
    if (await showVaultSetup(context, vault, mode) && mounted) {
      setState(() => _hasVault = true);
    }
  }

  void _select(int index) {
    setState(() => _section = _Section.values[index]);
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final compact = constraints.maxWidth < 720;
      final ios = Theme.of(context).platform == TargetPlatform.iOS;
      final colorScheme = Theme.of(context).colorScheme;
      final workspace = widget.telegram;
      Widget pane(_Section section) {
        final onboarding = ios && section == _Section.files && !_hasVault;
        return SafeArea(
          child: Align(
            alignment: Alignment.topCenter,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 720),
              child: ListView(
                key: PageStorageKey(section),
                keyboardDismissBehavior:
                    ScrollViewKeyboardDismissBehavior.onDrag,
                padding: const EdgeInsets.fromLTRB(24, 26, 24, 24),
                children: [
                  if (workspace?.useTestDc == true) ...[
                    const ListTile(
                      leading: Icon(Icons.science_outlined),
                      title: Text('Telegram-Testserver'),
                      subtitle: Text('Nur synthetische Dateien verwenden.'),
                    ),
                    const SizedBox(height: 12),
                  ],
                  if (!onboarding) ...[
                    Row(
                      children: [
                        Expanded(
                          child: Semantics(
                            header: true,
                            child: Text(
                              ios ? section.iosLabel : section.label,
                              style: ios
                                  ? Theme.of(
                                      context,
                                    ).textTheme.headlineLarge?.copyWith(
                                      fontWeight: FontWeight.w700,
                                      letterSpacing: -1.15,
                                    )
                                  : Theme.of(context).textTheme.headlineSmall,
                            ),
                          ),
                        ),
                        if (ios &&
                            section == _Section.files &&
                            workspace != null &&
                            workspace.liveApproved)
                          IconButton.filledTonal(
                            tooltip: 'Telegram-Nachrichten',
                            icon: const Icon(Icons.chat_bubble_outline_rounded),
                            onPressed: () {
                              if (workspace.textChats == null) {
                                _select(_Section.settings.index);
                                return;
                              }
                              unawaited(showTelegramChats(context, workspace));
                            },
                          ),
                      ],
                    ),
                    const SizedBox(height: 16),
                  ],
                  ...switch (section) {
                    _Section.files => [
                      if (_hasVault && widget.vault != null)
                        LocalCatalogView(
                          vault: widget.vault!,
                          telegram: widget.telegram,
                        )
                      else if (ios)
                        _VaultWelcome(
                          create: widget.vault == null
                              ? null
                              : () => _setup(VaultSetupMode.create),
                          recover: widget.vault == null
                              ? null
                              : () => _setup(VaultSetupMode.recover),
                        )
                      else ...[
                        const Padding(
                          padding: EdgeInsets.only(bottom: 8),
                          child: Text(_telegramNotice),
                        ),
                        ListTile(
                          leading: const Icon(Icons.lock_outline),
                          title: const Text('Lokalen Tresor erstellen'),
                          onTap: widget.vault == null
                              ? null
                              : () => _setup(VaultSetupMode.create),
                        ),
                        ListTile(
                          leading: const Icon(Icons.restore),
                          title: const Text('Tresor wiederherstellen'),
                          onTap: widget.vault == null
                              ? null
                              : () => _setup(VaultSetupMode.recover),
                        ),
                      ],
                      if (!ios || !_hasVault)
                        ListTile(
                          leading: Icon(ios ? Icons.link_rounded : Icons.link),
                          title: const Text('Telegram verbinden'),
                          trailing: ios
                              ? const Icon(
                                  Icons.chevron_right_rounded,
                                  size: 16,
                                )
                              : null,
                          onTap: () => _select(_Section.settings.index),
                        ),
                    ],
                    _Section.transfers => [const TransferList()],
                    _Section.settings => [
                      TelegramSettings(
                        workspace: widget.telegram,
                        vault: widget.vault,
                      ),
                      const SizedBox(height: 12),
                      const Card(child: _AboutTevelum()),
                    ],
                  },
                ],
              ),
            ),
          ),
        );
      }

      final content = ios
          ? IndexedStack(
              index: _section.index,
              sizing: StackFit.expand,
              children: [
                for (final section in _Section.values)
                  ExcludeFocus(
                    excluding: section != _section,
                    child: TickerMode(
                      enabled: section == _section,
                      child: pane(section),
                    ),
                  ),
              ],
            )
          : pane(_section);

      final scaffold = Scaffold(
        appBar: ios ? null : AppBar(title: const Text('Tevelum')),
        body: DecoratedBox(
          decoration: tevelumAtmosphere,
          child: Row(
            children: [
              if (!compact)
                SafeArea(
                  bottom: false,
                  child: NavigationRail(
                    backgroundColor: ios ? colorScheme.surface : null,
                    extended: constraints.maxWidth >= 1000,
                    labelType: constraints.maxWidth >= 1000
                        ? NavigationRailLabelType.none
                        : NavigationRailLabelType.all,
                    selectedIndex: _section.index,
                    onDestinationSelected: _select,
                    destinations: [
                      for (final section in _Section.values)
                        NavigationRailDestination(
                          icon: Icon(ios ? section.iosIcon : section.icon),
                          selectedIcon: ios
                              ? Icon(section.iosActiveIcon)
                              : null,
                          label: Text(ios ? section.iosLabel : section.label),
                        ),
                    ],
                  ),
                ),
              // Width changes in Split View should not dispose the open catalog.
              Expanded(
                key: const ValueKey('workspace-content'),
                child: content,
              ),
            ],
          ),
        ),
        bottomNavigationBar: !compact
            ? null
            : SafeArea(
                top: false,
                minimum: const EdgeInsets.fromLTRB(18, 0, 18, 10),
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(28),
                    border: Border.all(color: colorScheme.outlineVariant),
                    boxShadow: const [
                      BoxShadow(
                        color: Color(0x74000000),
                        blurRadius: 22,
                        offset: Offset(0, 8),
                      ),
                    ],
                  ),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(28),
                    child: NavigationBar(
                      height: 64,
                      selectedIndex: _section.index,
                      onDestinationSelected: _select,
                      destinations: [
                        for (final section in _Section.values)
                          NavigationDestination(
                            icon: Icon(ios ? section.iosIcon : section.icon),
                            selectedIcon: Icon(
                              section.iosActiveIcon,
                              color: colorScheme.primary,
                            ),
                            label: ios ? section.iosLabel : section.label,
                          ),
                      ],
                    ),
                  ),
                ),
              ),
      );
      if (!ios) return scaffold;
      return AnnotatedRegion<SystemUiOverlayStyle>(
        value: colorScheme.brightness == Brightness.dark
            ? SystemUiOverlayStyle.light
            : SystemUiOverlayStyle.dark,
        child: scaffold,
      );
    },
  );
}

class _AboutTevelum extends StatelessWidget {
  const _AboutTevelum();

  @override
  Widget build(BuildContext context) => const AboutListTile(
    icon: TevelumIconBadge(Icons.info_outline),
    applicationName: 'Tevelum',
    aboutBoxChildren: [Text(_telegramNotice)],
    child: Text('Über Tevelum'),
  );
}

class _VaultWelcome extends StatelessWidget {
  const _VaultWelcome({required this.create, required this.recover});

  final VoidCallback? create;
  final VoidCallback? recover;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4),
          child: Text('Tevelum', style: theme.textTheme.headlineLarge),
        ),
        const SizedBox(height: 8),
        const Padding(
          padding: EdgeInsets.symmetric(horizontal: 4),
          child: Text('Dein verschlüsselter Speicher.'),
        ),
        const SizedBox(height: 18),
        const VaultArtwork(height: 265),
        const SizedBox(height: 14),
        TevelumPanel(
          child: Column(
            children: [
              ListTile(
                leading: const TevelumIconBadge(Icons.add_rounded),
                title: const Text('Lokalen Tresor erstellen'),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: create,
              ),
              const Divider(height: 1, indent: 66, endIndent: 14),
              ListTile(
                leading: const TevelumIconBadge(Icons.restore_rounded),
                title: const Text('Tresor wiederherstellen'),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: recover,
              ),
            ],
          ),
        ),
      ],
    );
  }
}
