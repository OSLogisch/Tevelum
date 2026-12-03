import 'package:flutter/material.dart';

const cloudAccent = Color(0xffdcff37);
const cloudPanel = Color(0xff111113);
const cloudLine = Color(0xff333336);
const cloudMuted = Color(0xffb9b9bc);
const cloudIcons = [
  Icons.shield_outlined,
  Icons.language_outlined,
  Icons.storage_rounded,
  Icons.image_outlined,
  Icons.flight_outlined,
  Icons.people_outline,
  Icons.folder_outlined,
  Icons.camera_alt_outlined,
];

const cloudColors = [
  cloudAccent,
  Color(0xff68b5fc),
  Color(0xffc880f4),
  Color(0xffed8fb4),
  Color(0xfff5a248),
  Color(0xffef6464),
  Color(0xff5acdc5),
];

IconData cloudIcon(int index) => index >= 0 && index < cloudIcons.length
    ? cloudIcons[index]
    : cloudIcons.first;

Color cloudInk(Color color) =>
    color.computeLuminance() > 0.3 ? Colors.black : Colors.white;

const cloudButtonHeight = 48.0;
const _cloudButtonPadding = EdgeInsets.symmetric(horizontal: 14, vertical: 10);
const _cloudButtonTextStyle = TextStyle(
  fontFamily: 'Inter',
  fontSize: 14,
  fontWeight: FontWeight.w600,
);
final _cloudButtonShape = RoundedRectangleBorder(
  borderRadius: BorderRadius.circular(16),
);

ThemeData cloudTheme() => ThemeData(
  brightness: Brightness.dark,
  useMaterial3: true,
  fontFamily: 'Inter',
  scaffoldBackgroundColor: Colors.black,
  colorScheme: const ColorScheme.dark(
    primary: cloudAccent,
    onPrimary: Colors.black,
    surface: cloudPanel,
    onSurface: Colors.white,
    onSurfaceVariant: cloudMuted,
    outline: cloudLine,
  ),
  cardTheme: CardThemeData(
    color: cloudPanel,
    margin: EdgeInsets.zero,
    elevation: 0,
    shape: RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(20),
      side: const BorderSide(color: cloudLine),
    ),
  ),
  filledButtonTheme: FilledButtonThemeData(
    style: FilledButton.styleFrom(
      minimumSize: const Size(0, cloudButtonHeight),
      padding: _cloudButtonPadding,
      shape: _cloudButtonShape,
      iconSize: 21,
      textStyle: _cloudButtonTextStyle,
    ),
  ),
  outlinedButtonTheme: OutlinedButtonThemeData(
    style: OutlinedButton.styleFrom(
      minimumSize: const Size(0, cloudButtonHeight),
      padding: _cloudButtonPadding,
      shape: _cloudButtonShape,
      iconSize: 21,
      textStyle: _cloudButtonTextStyle,
    ),
  ),
  textButtonTheme: TextButtonThemeData(
    style: TextButton.styleFrom(
      minimumSize: const Size(0, cloudButtonHeight),
      padding: _cloudButtonPadding,
      shape: _cloudButtonShape,
      iconSize: 21,
      textStyle: _cloudButtonTextStyle,
    ),
  ),
  navigationBarTheme: const NavigationBarThemeData(
    labelTextStyle: WidgetStatePropertyAll(
      TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
    ),
  ),
  inputDecorationTheme: InputDecorationThemeData(
    filled: true,
    fillColor: cloudPanel,
    border: OutlineInputBorder(
      borderRadius: BorderRadius.circular(18),
      borderSide: const BorderSide(color: cloudLine),
    ),
  ),
);

class CloudBackdrop extends StatelessWidget {
  const CloudBackdrop({
    super.key,
    required this.child,
    this.accent = cloudAccent,
  });

  final Widget child;
  final Color accent;

  @override
  Widget build(BuildContext context) => DecoratedBox(
    decoration: BoxDecoration(
      gradient: RadialGradient(
        center: const Alignment(0.98, -1.03),
        radius: 0.55,
        colors: [accent.withValues(alpha: 0.16), Colors.black],
      ),
    ),
    child: child,
  );
}

class CloudGlyph extends StatelessWidget {
  const CloudGlyph(this.icon, this.color, {super.key, this.size = 56});

  final IconData icon;
  final Color color;
  final double size;

  @override
  Widget build(BuildContext context) => Container(
    width: size,
    height: size,
    decoration: BoxDecoration(
      borderRadius: BorderRadius.circular(size * 0.23),
      border: Border.all(color: color.withValues(alpha: 0.38)),
      gradient: LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: [color.withValues(alpha: 0.28), color.withValues(alpha: 0.035)],
      ),
    ),
    child: Icon(icon, size: size * 0.54, color: color),
  );
}

class CloudBrand extends StatelessWidget {
  const CloudBrand({super.key});

  @override
  Widget build(BuildContext context) => const Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      Icon(Icons.layers_outlined, size: 26, color: cloudAccent),
      SizedBox(width: 8),
      Text(
        'Tevelum',
        style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700),
      ),
    ],
  );
}

IconData cloudFileIcon(String mime) => switch (mime.split('/').first) {
  'image' => Icons.image_outlined,
  'video' => Icons.movie_outlined,
  'audio' => Icons.audio_file_outlined,
  _ => Icons.description_outlined,
};

String cloudFileType(String name, String mime) {
  final dot = name.lastIndexOf('.');
  if (dot > 0 && dot < name.length - 1)
    return name.substring(dot + 1).toUpperCase();
  return mime == 'application/octet-stream'
      ? 'Datei'
      : mime.split('/').last.toUpperCase();
}

String cloudSize(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  if (bytes < 1024 * 1024 * 1024)
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(1)} GB';
}

class CloudNavigationBar extends StatelessWidget {
  const CloudNavigationBar({
    super.key,
    required this.selection,
    required this.onSelected,
  });

  final int selection;
  final ValueChanged<int> onSelected;

  @override
  Widget build(BuildContext context) => SafeArea(
    top: false,
    minimum: const EdgeInsets.fromLTRB(12, 0, 12, 9),
    child: Center(
      heightFactor: 1,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 620),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(30),
          child: NavigationBar(
            height: 65,
            backgroundColor: cloudPanel,
            indicatorColor: const Color(0xff394014),
            selectedIndex: selection,
            onDestinationSelected: onSelected,
            destinations: const [
              NavigationDestination(
                icon: Icon(Icons.folder_outlined),
                selectedIcon: Icon(Icons.folder, color: cloudAccent),
                label: 'Dateien',
              ),
              NavigationDestination(
                icon: Icon(Icons.photo_library_outlined),
                selectedIcon: Icon(Icons.photo_library, color: cloudAccent),
                label: 'Galerie',
              ),
              NavigationDestination(
                icon: Icon(Icons.swap_vert),
                selectedIcon: Icon(Icons.swap_vert, color: cloudAccent),
                label: 'Transfers',
              ),
              NavigationDestination(
                icon: Icon(Icons.settings_outlined),
                selectedIcon: Icon(Icons.settings, color: cloudAccent),
                label: 'Einstellungen',
              ),
            ],
          ),
        ),
      ),
    ),
  );
}

class CloudActionButton extends StatelessWidget {
  const CloudActionButton({
    super.key,
    required this.icon,
    required this.label,
    required this.onPressed,
    this.primary = false,
  });

  final IconData icon;
  final String label;
  final VoidCallback? onPressed;
  final bool primary;

  @override
  Widget build(BuildContext context) {
    final content = Row(
      children: [
        Icon(icon, size: 21),
        const SizedBox(width: 12),
        Expanded(child: Text(label)),
        const SizedBox(width: 8),
        const Icon(Icons.chevron_right_rounded, size: 20),
      ],
    );
    return primary
        ? FilledButton(onPressed: onPressed, child: content)
        : OutlinedButton(onPressed: onPressed, child: content);
  }
}
