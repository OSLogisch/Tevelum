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
        center: const Alignment(0.92, -1.02),
        radius: 0.82,
        colors: [accent.withValues(alpha: 0.19), Colors.black],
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

String cloudSize(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  if (bytes < 1024 * 1024 * 1024)
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(1)} GB';
}
