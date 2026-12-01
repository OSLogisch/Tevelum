import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../adapters/telegram/telegram_auth_controller.dart';
import '../features/files/change_vault_password_dialog.dart';
import '../features/files/local_catalog_view.dart';
import '../features/files/vault_gallery_view.dart';
import '../features/files/vault_protection_dialog.dart';
import '../features/files/vault_setup_dialog.dart';
import '../features/messaging/telegram_chats.dart';
import '../features/settings/storage_usage_dialog.dart';
import '../features/settings/telegram_settings.dart';
import '../features/settings/telegram_vault_recovery_dialog.dart';
import '../features/transfers/transfer_list.dart';
import '../services/idle_vault_catalogs.dart';
import '../services/local_vault.dart';
import '../services/telegram_workspace.dart';
import '../services/vault_library.dart';
import 'tevelum_design.dart';

const _telegramNotice =
    'Tevelum ist eine unabhängige App. Für die optionale Online-Verbindung '
    'nutzt Tevelum die Telegram-API.';

enum _Section {
  files('Files', Icons.folder_outlined),
  gallery('Galerie', Icons.photo_library_outlined),
  transfers('Transfers', Icons.swap_vert),
  settings('Settings', Icons.settings_outlined);

  const _Section(this.label, this.icon);

  final String label;
  final IconData icon;

  String get iosLabel => switch (this) {
    files => 'Dateien',
    transfers => 'Transfers',
    settings => 'Einstellungen',
    gallery => 'Galerie',
  };

  IconData get iosIcon => switch (this) {
    files => Icons.folder_outlined,
    transfers => Icons.swap_vert_rounded,
    settings => Icons.settings_outlined,
    gallery => Icons.photo_library_outlined,
  };

  IconData get iosActiveIcon => switch (this) {
    files => Icons.folder_rounded,
    transfers => Icons.swap_vert_rounded,
    settings => Icons.settings_rounded,
    gallery => Icons.photo_library_rounded,
  };
}

enum _Accent {
  lime('Limette', tevelumLime),
  blue('Blau', Color(0xffa9c7ff)),
  violet('Violett', Color(0xffd9bbff)),
  amber('Bernstein', Color(0xffffc667)),
  mint('Minze', Color(0xff8fe7bb)),
  cyan('Türkis', Color(0xff80dfe9)),
  coral('Koralle', Color(0xffffa397)),
  rose('Rosé', Color(0xfff4afd0)),
  lavender('Lavendel', Color(0xffbdbbff)),
  sand('Sand', Color(0xffe7cca4));

  const _Accent(this.label, this.color);

  final String label;
  final Color color;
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
  var _accent = _Accent.lime;
  var _accentChanged = false;
  var _savingAccent = false;

  @override
  void initState() {
    super.initState();
    final vault = widget.vault;
    if (vault != null) unawaited(_loadAccent(vault));
  }

  Future<File> _accentFile(LocalVault vault) async {
    final root = await vault.directory();
    return File('${root.path}${Platform.pathSeparator}accent');
  }

  Future<void> _loadAccent(LocalVault vault) async {
    try {
      final file = await _accentFile(vault);
      if (!await file.exists()) return;
      final name = await file.readAsString();
      final accent = _Accent.values.where((value) => value.name == name);
      if (mounted && !_accentChanged && accent.isNotEmpty) {
        setState(() => _accent = accent.first);
      }
    } on Object {
      // Appearance settings are optional.
    }
  }

  Future<void> _setAccent(_Accent accent) async {
    if (_savingAccent || accent == _accent) return;
    final vault = widget.vault;
    setState(() {
      _accentChanged = true;
      _savingAccent = true;
      _accent = accent;
    });
    try {
      if (vault != null) {
        final file = await _accentFile(vault);
        await file.parent.create(recursive: true);
        await file.writeAsString(accent.name, flush: true);
      }
    } on Object {
      // Keep the selection for this session if storage is unavailable.
    } finally {
      if (mounted) setState(() => _savingAccent = false);
    }
  }

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'Tevelum',
    debugShowCheckedModeBanner: false,
    theme: buildTevelumTheme(accent: _accent.color),
    home: _Workspace(
      vault: widget.vault,
      telegram: widget.telegram,
      offline: widget.offline,
      appearance: ListTile(
        leading: const TevelumIconBadge(Icons.palette_outlined),
        title: const Text('Akzentfarbe'),
        trailing: DropdownButton<_Accent>(
          value: _accent,
          onChanged: _savingAccent
              ? null
              : (accent) {
                  if (accent != null) unawaited(_setAccent(accent));
                },
          items: [
            for (final accent in _Accent.values)
              DropdownMenuItem(value: accent, child: Text(accent.label)),
          ],
        ),
      ),
    ),
  );
}

class _Workspace extends StatefulWidget {
  const _Workspace({
    required this.vault,
    required this.telegram,
    required this.offline,
    required this.appearance,
  });

  final LocalVault? vault;
  final TelegramWorkspace? telegram;
  final bool offline;
  final Widget appearance;

  @override
  State<_Workspace> createState() => _WorkspaceState();
}

class _WorkspaceState extends State<_Workspace> with WidgetsBindingObserver {
  var _section = _Section.files;
  final _visitedSections = {_Section.files};
  final _idleCatalogs = IdleVaultCatalogs();
  List<VaultEntry> _vaults = const [];
  VaultEntry? _selectedVault;
  bool get _hasVault => _selectedVault != null;
  LocalVault? get _activeVault => _selectedVault?.vault ?? widget.vault;
  VaultLibrary? get _library =>
      widget.vault == null ? null : VaultLibrary(widget.vault!);
  var _observingPresence = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _observeIosPresence();
    _configureStorageGroups();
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
    if (binding.lifecycleState case final state?) {
      didChangeAppLifecycleState(state);
    }
  }

  void _stopObservingPresence(TelegramWorkspace? workspace) {
    if (!_observingPresence) return;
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
    if (oldWidget.vault != widget.vault ||
        oldWidget.telegram != widget.telegram) {
      _idleCatalogs.clear();
      _configureStorageGroups();
      unawaited(_refreshVault());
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
    if (foreground != null) {
      _idleCatalogs.setForeground(foreground);
      if (_observingPresence)
        widget.telegram?.auth.setAppForeground(foreground);
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _idleCatalogs.setForeground(false);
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

  void _configureStorageGroups() {
    final workspace = widget.telegram;
    if (workspace != null)
      workspace.additionalVaultIds = _library?.additionalIds;
  }

  Future<void> _refreshVault([LocalVault? select]) async {
    final library = _library;
    if (library == null) {
      if (_vaults.isNotEmpty) {
        setState(() {
          _vaults = const [];
          _selectedVault = null;
        });
      }
      return;
    }
    try {
      final vaults = await library.entries();
      if (!mounted || library.original != widget.vault) return;
      final selectedId = select != null ? select.id : _selectedVault?.vault.id;
      setState(() {
        _vaults = vaults;
        _selectedVault =
            vaults.where((entry) => entry.vault.id == selectedId).firstOrNull ??
            vaults.firstOrNull;
      });
    } on Object {
      // Setup reports storage failures when the user opens it.
    }
  }

  Future<void> _setup(VaultSetupMode mode, {bool additional = false}) async {
    final vault = additional ? _library?.newVault() : widget.vault;
    if (vault == null) return;
    if (await showVaultSetup(context, vault, mode) && mounted) {
      await _refreshVault(vault);
      if (additional && mounted && _selectedVault?.vault.id == vault.id) {
        await _editVault();
      }
    }
  }

  Future<void> _recoverFromTelegram() async {
    final workspace = widget.telegram;
    final library = _library;
    if (workspace == null || library == null) return;
    if (workspace.storage == null) {
      _select(_Section.settings.index);
      return;
    }
    final vault = await showTelegramVaultRecovery(context, workspace, library);
    if (vault == null || !mounted) return;
    await _refreshVault(vault);
    if (await VaultLibrary.readDisplay(await vault.directory()) == null &&
        mounted &&
        _selectedVault?.vault.id == vault.id) {
      await _editVault();
    }
  }

  Future<void> _editVault() async {
    final entry = _selectedVault;
    final library = _library;
    if (entry == null || library == null) return;
    var name = entry.name;
    var icon = entry.icon;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialog) => StatefulBuilder(
        builder: (context, update) => AlertDialog(
          title: const Text('Tresor bearbeiten'),
          scrollable: true,
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextFormField(
                initialValue: name,
                maxLength: 60,
                onChanged: (value) => update(() => name = value),
                decoration: const InputDecoration(labelText: 'Tresorname'),
              ),
              DropdownButton<VaultIcon>(
                value: icon,
                onChanged: (value) {
                  if (value != null) update(() => icon = value);
                },
                items: [
                  for (final option in VaultIcon.values)
                    DropdownMenuItem(
                      value: option,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(_vaultIcon(option)),
                          const SizedBox(width: 8),
                          Text(_vaultIconLabel(option)),
                        ],
                      ),
                    ),
                ],
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialog),
              child: const Text('Abbrechen'),
            ),
            FilledButton(
              onPressed: name.trim().isEmpty
                  ? null
                  : () => Navigator.pop(dialog, true),
              child: const Text('Speichern'),
            ),
          ],
        ),
      ),
    );
    if (confirmed != true || !mounted) return;
    try {
      await library.rename(entry.vault, name, icon);
      await _refreshVault(entry.vault);
    } on Object {
      if (mounted)
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Tresor konnte nicht gespeichert werden.'),
          ),
        );
    }
  }

  static IconData _vaultIcon(VaultIcon icon) => switch (icon) {
    VaultIcon.shield => Icons.shield_outlined,
    VaultIcon.briefcase => Icons.work_outline,
    VaultIcon.archive => Icons.archive_outlined,
    VaultIcon.photos => Icons.photo_library_outlined,
    VaultIcon.documents => Icons.description_outlined,
    VaultIcon.star => Icons.star_outline,
    VaultIcon.code => Icons.code,
    VaultIcon.book => Icons.menu_book_outlined,
    VaultIcon.video => Icons.movie_outlined,
    VaultIcon.music => Icons.headphones_outlined,
    VaultIcon.travel => Icons.flight_takeoff_outlined,
    VaultIcon.home => Icons.home_outlined,
    VaultIcon.folder => Icons.folder_outlined,
    VaultIcon.cloud => Icons.cloud_outlined,
  };

  static String _vaultIconLabel(VaultIcon icon) => switch (icon) {
    VaultIcon.shield => 'Schutzschild',
    VaultIcon.briefcase => 'Arbeit',
    VaultIcon.archive => 'Archiv',
    VaultIcon.photos => 'Fotos',
    VaultIcon.documents => 'Dokumente',
    VaultIcon.star => 'Favoriten',
    VaultIcon.code => 'Code',
    VaultIcon.book => 'Bücher',
    VaultIcon.video => 'Videos',
    VaultIcon.music => 'Musik',
    VaultIcon.travel => 'Reisen',
    VaultIcon.home => 'Privat',
    VaultIcon.folder => 'Ordner',
    VaultIcon.cloud => 'Cloud',
  };

  Widget _vaultSelector(VaultEntry entry) => PopupMenuButton<int>(
    tooltip: 'Tresore verwalten',
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      child: Row(
        children: [
          Icon(_vaultIcon(entry.icon), size: 20),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              entry.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          const Icon(Icons.expand_more, size: 20),
        ],
      ),
    ),
    onSelected: (choice) {
      switch (choice) {
        case -1:
          unawaited(_editVault());
        case -2:
          unawaited(_setup(VaultSetupMode.create, additional: true));
        case -3:
          unawaited(_setup(VaultSetupMode.recover, additional: true));
        case -4:
          unawaited(_recoverFromTelegram());
        default:
          setState(() => _selectedVault = _vaults[choice]);
      }
    },
    itemBuilder: (context) => [
      for (final (index, vault) in _vaults.indexed)
        CheckedPopupMenuItem(
          value: index,
          checked: vault.vault.id == entry.vault.id,
          child: Text(vault.name, maxLines: 1, overflow: TextOverflow.ellipsis),
        ),
      const PopupMenuDivider(),
      const PopupMenuItem(value: -1, child: Text('Tresor bearbeiten')),
      const PopupMenuItem(value: -2, child: Text('Weiteren Tresor erstellen')),
      const PopupMenuItem(
        value: -3,
        child: Text('Weiteren Tresor wiederherstellen'),
      ),
      if (widget.telegram?.liveApproved == true)
        const PopupMenuItem(
          value: -4,
          child: Text('Tresor aus Telegram wiederherstellen'),
        ),
    ],
  );

  void _select(int index) {
    if (index == _section.index) return;
    if (Theme.of(context).platform == TargetPlatform.iOS) {
      unawaited(HapticFeedback.selectionClick());
    }
    setState(() {
      _section = _Section.values[index];
      _visitedSections.add(_section);
    });
  }

  void _openTelegramSettings() {
    Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (context) => Scaffold(
          appBar: AppBar(title: const Text('Telegram')),
          body: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              TelegramSettings(workspace: widget.telegram, vault: _activeVault),
            ],
          ),
        ),
      ),
    );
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
                key: PageStorageKey((
                  section,
                  section == _Section.files ? _selectedVault?.vault.id : null,
                )),
                keyboardDismissBehavior:
                    ScrollViewKeyboardDismissBehavior.onDrag,
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 20),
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
                              style: Theme.of(context).textTheme.headlineLarge,
                            ),
                          ),
                        ),
                        if (section == _Section.files)
                          Flexible(
                            child: _CloudStatus(
                              auth: workspace?.liveApproved == true
                                  ? workspace?.auth
                                  : null,
                              openSettings: _openTelegramSettings,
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
                      if (_selectedVault case final entry?) ...[
                        _vaultSelector(entry),
                        LocalCatalogView(
                          key: ValueKey((widget.vault, entry.vault.id)),
                          vault: entry.vault,
                          telegram: widget.telegram,
                          active: _section == _Section.files,
                          idleCatalogs: _idleCatalogs,
                        ),
                      ] else if (ios)
                        _VaultWelcome(
                          create: widget.vault == null
                              ? null
                              : () => _setup(VaultSetupMode.create),
                          recover: widget.vault == null
                              ? null
                              : () => _setup(VaultSetupMode.recover),
                          recoverFromTelegram:
                              widget.vault != null &&
                                  workspace?.liveApproved == true
                              ? _recoverFromTelegram
                              : null,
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
                        if (widget.vault != null &&
                            workspace?.liveApproved == true)
                          ListTile(
                            leading: const Icon(Icons.cloud_download_outlined),
                            title: const Text(
                              'Tresor aus Telegram wiederherstellen',
                            ),
                            onTap: _recoverFromTelegram,
                          ),
                      ],
                      if (!ios || !_hasVault)
                        ListTile(
                          leading: const TevelumIconBadge(Icons.link_rounded),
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
                    _Section.gallery => [
                      VaultGalleryView(
                        vaults: _vaults,
                        initialVault: _selectedVault,
                        telegram: widget.telegram,
                        active: _section == _Section.gallery,
                      ),
                    ],
                    _Section.settings => [
                      if (_selectedVault case final entry?) ...[
                        TevelumPanel(child: _vaultSelector(entry)),
                        const SizedBox(height: 12),
                      ],
                      TevelumPanel(
                        child: StreamBuilder<TelegramAuthState>(
                          stream: workspace?.auth.states,
                          initialData: workspace?.auth.state,
                          builder: (context, snapshot) => ListTile(
                            leading: const TevelumIconBadge(
                              Icons.send_outlined,
                            ),
                            title: const Text('Telegram-Verbindung'),
                            subtitle: Text(
                              snapshot.data?.onlineReady == true
                                  ? 'Verbunden'
                                  : 'Telegram-Konto und Speicher konfigurieren',
                            ),
                            trailing: const Icon(Icons.chevron_right),
                            onTap: _openTelegramSettings,
                          ),
                        ),
                      ),
                      const SizedBox(height: 12),
                      TevelumPanel(
                        child: Column(
                          children: [
                            ListTile(
                              leading: const TevelumIconBadge(
                                Icons.storage_outlined,
                              ),
                              title: const Text('Speicher'),
                              trailing: const Icon(Icons.chevron_right),
                              onTap: () => showStorageUsage(
                                context,
                                vault: _activeVault,
                                workspace: widget.telegram,
                                vaults: _vaults
                                    .map((entry) => entry.vault)
                                    .toList(),
                              ),
                            ),
                            const Divider(height: 1, indent: 64, endIndent: 16),
                            widget.appearance,
                          ],
                        ),
                      ),
                      if (_selectedVault?.vault case final vault?) ...[
                        const Padding(
                          padding: EdgeInsets.fromLTRB(12, 18, 12, 8),
                          child: Text('Sicherheit'),
                        ),
                        TevelumPanel(
                          child: Column(
                            children: [
                              if (Platform.isIOS)
                                ListTile(
                                  leading: const Icon(Icons.fingerprint),
                                  title: const Text('Face ID / Touch ID'),
                                  trailing: const Icon(Icons.chevron_right),
                                  onTap: () => showVaultProtectionSettings(
                                    context,
                                    vault,
                                  ),
                                ),
                              ListTile(
                                leading: const Icon(Icons.lock_outline),
                                title: const Text('Tresorpasswort ändern'),
                                trailing: const Icon(Icons.chevron_right),
                                onTap: () async {
                                  final changed = await showChangeVaultPassword(
                                    context,
                                    vault,
                                  );
                                  if (changed && context.mounted) {
                                    ScaffoldMessenger.of(context).showSnackBar(
                                      const SnackBar(
                                        content: Text(
                                          'Tresorpasswort geändert.',
                                        ),
                                      ),
                                    );
                                  }
                                },
                              ),
                            ],
                          ),
                        ),
                      ],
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
                      child: _visitedSections.contains(section)
                          ? pane(section)
                          : const SizedBox.shrink(),
                    ),
                  ),
              ],
            )
          : pane(_section);

      final scaffold = Scaffold(
        appBar: ios ? null : AppBar(title: const Text('Tevelum')),
        body: DecoratedBox(
          decoration: tevelumAtmosphere(colorScheme.primary),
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
                minimum: const EdgeInsets.fromLTRB(10, 0, 10, 8),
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

class _CloudStatus extends StatelessWidget {
  const _CloudStatus({required this.auth, required this.openSettings});

  final TelegramAuthController? auth;
  final VoidCallback openSettings;

  @override
  Widget build(BuildContext context) => StreamBuilder<TelegramAuthState>(
    stream: auth?.states,
    initialData: auth?.state,
    builder: (context, snapshot) {
      final state = snapshot.data;
      final (icon, label) = switch (state) {
        TelegramAuthState(onlineReady: true) => (
          Icons.cloud_done_outlined,
          'Cloud verbunden',
        ),
        TelegramAuthState(connection: TelegramConnection.connecting) => (
          Icons.cloud_queue,
          'Cloud verbindet',
        ),
        _ => (Icons.cloud_off_outlined, 'Cloud offline'),
      };
      return TextButton.icon(
        onPressed: openSettings,
        icon: Icon(icon, size: 16),
        style: TextButton.styleFrom(
          padding: const EdgeInsets.symmetric(horizontal: 4),
        ),
        label: Text(label, maxLines: 2),
      );
    },
  );
}

class _VaultWelcome extends StatelessWidget {
  const _VaultWelcome({
    required this.create,
    required this.recover,
    this.recoverFromTelegram,
  });

  final VoidCallback? create;
  final VoidCallback? recover;
  final VoidCallback? recoverFromTelegram;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text('Tevelum', style: theme.textTheme.headlineLarge),
        const SizedBox(height: 8),
        const Text(
          'Verschlüssele Dateien mit deinem eigenen Schlüssel. '
          'Dein Tresor funktioniert auch offline.',
        ),
        const VaultEmblem(),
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
              if (recoverFromTelegram != null) ...[
                const Divider(height: 1, indent: 66, endIndent: 14),
                ListTile(
                  leading: const TevelumIconBadge(
                    Icons.cloud_download_outlined,
                  ),
                  title: const Text('Aus Telegram wiederherstellen'),
                  trailing: const Icon(Icons.chevron_right_rounded),
                  onTap: recoverFromTelegram,
                ),
              ],
            ],
          ),
        ),
        const SizedBox(height: 16),
        Text(_telegramNotice, style: theme.textTheme.bodySmall),
      ],
    );
  }
}
