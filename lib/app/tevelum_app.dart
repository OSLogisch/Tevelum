import 'package:flutter/material.dart';

enum _Section {
  files('Files', Icons.folder_outlined),
  transfers('Transfers', Icons.swap_vert),
  settings('Settings', Icons.settings_outlined);

  const _Section(this.label, this.icon);

  final String label;
  final IconData icon;
}

class TevelumApp extends StatelessWidget {
  const TevelumApp({super.key});

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'Tevelum',
    theme: _theme(Brightness.light),
    darkTheme: _theme(Brightness.dark),
    home: const _Workspace(),
  );

  static ThemeData _theme(Brightness brightness) {
    final (
      background,
      surface,
      text,
      primary,
      secondary,
    ) = brightness == Brightness.light
        ? (
            const Color(0xfff7f8fc),
            Colors.white,
            const Color(0xff172039),
            const Color(0xff4057ad),
            const Color(0xff6952a3),
          )
        : (
            const Color(0xff101420),
            const Color(0xff1a2131),
            const Color(0xffeef1fa),
            const Color(0xffa9b8ff),
            const Color(0xffc5b0ff),
          );
    final base = ThemeData(
      brightness: brightness,
      colorScheme:
          ColorScheme.fromSeed(
            seedColor: primary,
            brightness: brightness,
          ).copyWith(
            primary: primary,
            secondary: secondary,
            surface: surface,
            onSurface: text,
          ),
      scaffoldBackgroundColor: background,
    );
    return base.copyWith(
      textTheme: base.textTheme.copyWith(
        headlineSmall: base.textTheme.headlineSmall?.copyWith(
          fontSize: 24,
          fontWeight: FontWeight.w700,
        ),
        bodyLarge: base.textTheme.bodyLarge?.copyWith(fontSize: 16),
        bodyMedium: base.textTheme.bodyMedium?.copyWith(fontSize: 14),
      ),
    );
  }
}

class _Workspace extends StatefulWidget {
  const _Workspace();

  @override
  State<_Workspace> createState() => _WorkspaceState();
}

class _WorkspaceState extends State<_Workspace> {
  var _section = _Section.files;

  void _select(int index) {
    setState(() => _section = _Section.values[index]);
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final compact = constraints.maxWidth < 720;
      final content = SafeArea(
        child: Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 720),
            child: ListView(
              padding: const EdgeInsets.all(24),
              children: [
                Text(
                  _section.label,
                  style: Theme.of(context).textTheme.headlineSmall,
                ),
                const SizedBox(height: 16),
                ...switch (_section) {
                  _Section.files => [
                    const ListTile(
                      leading: Icon(Icons.lock_outline),
                      title: Text('Lokalen Tresor erstellen'),
                      subtitle: Text('Noch nicht verfügbar'),
                    ),
                    const ListTile(
                      leading: Icon(Icons.restore),
                      title: Text('Tresor wiederherstellen'),
                      subtitle: Text('Noch nicht verfügbar'),
                    ),
                    ListTile(
                      leading: const Icon(Icons.link),
                      title: const Text('Telegram verbinden'),
                      onTap: () => _select(_Section.settings.index),
                    ),
                  ],
                  _Section.transfers => [const Text('Keine Übertragungen')],
                  _Section.settings => [
                    const ListTile(
                      leading: Icon(Icons.link_off),
                      title: Text('Telegram-Verbindung'),
                      subtitle: Text('Kein Telegram-Profil eingerichtet'),
                    ),
                  ],
                },
              ],
            ),
          ),
        ),
      );

      return Scaffold(
        appBar: AppBar(title: const Text('Tevelum')),
        body: compact
            ? content
            : Row(
                children: [
                  NavigationRail(
                    extended: constraints.maxWidth >= 1000,
                    labelType: constraints.maxWidth >= 1000
                        ? NavigationRailLabelType.none
                        : NavigationRailLabelType.all,
                    selectedIndex: _section.index,
                    onDestinationSelected: _select,
                    destinations: [
                      for (final section in _Section.values)
                        NavigationRailDestination(
                          icon: Icon(section.icon),
                          label: Text(section.label),
                        ),
                    ],
                  ),
                  Expanded(child: content),
                ],
              ),
        bottomNavigationBar: compact
            ? NavigationBar(
                selectedIndex: _section.index,
                onDestinationSelected: _select,
                destinations: [
                  for (final section in _Section.values)
                    NavigationDestination(
                      icon: Icon(section.icon),
                      label: section.label,
                    ),
                ],
              )
            : null,
      );
    },
  );
}
