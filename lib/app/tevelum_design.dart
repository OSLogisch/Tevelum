import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

const tevelumGraphite = Color(0xff000000);
const tevelumLime = Color(0xffd3ee3c);

const _panel = Color(0xff141414);
const _raised = Color(0xff1e1e1e);
const _ink = Color(0xfff5f5f5);
const _muted = Color(0xffc0c0c0);
const _edge = Color(0xff383838);

ThemeData buildTevelumTheme({Color accent = tevelumLime}) {
  final selection = Color.alphaBlend(accent.withAlpha(36), _panel);
  final scheme =
      ColorScheme.fromSeed(
        seedColor: accent,
        brightness: Brightness.dark,
      ).copyWith(
        primary: accent,
        onPrimary: tevelumGraphite,
        primaryContainer: selection,
        onPrimaryContainer: accent,
        secondary: accent,
        onSecondary: tevelumGraphite,
        secondaryContainer: selection,
        onSecondaryContainer: accent,
        tertiary: _ink,
        onTertiary: tevelumGraphite,
        tertiaryContainer: _raised,
        onTertiaryContainer: _ink,
        surface: tevelumGraphite,
        surfaceDim: tevelumGraphite,
        surfaceBright: _raised,
        surfaceContainerLowest: const Color(0xff191919),
        surfaceContainerLow: _panel,
        surfaceContainer: _panel,
        surfaceContainerHigh: _raised,
        surfaceContainerHighest: const Color(0xff292929),
        onSurface: _ink,
        onSurfaceVariant: _muted,
        outline: _edge,
        outlineVariant: const Color(0xff292929),
        inverseSurface: _ink,
        onInverseSurface: tevelumGraphite,
        inversePrimary: const Color(0xff495900),
        surfaceTint: Colors.transparent,
      );
  final shape = RoundedRectangleBorder(
    borderRadius: BorderRadius.circular(18),
    side: const BorderSide(color: Color(0xff323232)),
  );
  final base = ThemeData(
    brightness: Brightness.dark,
    fontFamily: 'Inter',
    colorScheme: scheme,
    scaffoldBackgroundColor: tevelumGraphite,
    canvasColor: tevelumGraphite,
    splashFactory: InkRipple.splashFactory,
    cupertinoOverrideTheme: NoDefaultCupertinoThemeData(
      brightness: Brightness.dark,
      primaryColor: accent,
      primaryContrastingColor: tevelumGraphite,
      barBackgroundColor: _panel,
      scaffoldBackgroundColor: tevelumGraphite,
    ),
    appBarTheme: const AppBarThemeData(
      backgroundColor: tevelumGraphite,
      foregroundColor: _ink,
      surfaceTintColor: Colors.transparent,
      systemOverlayStyle: SystemUiOverlayStyle.light,
      centerTitle: true,
      elevation: 0,
      scrolledUnderElevation: 0,
    ),
    cardTheme: CardThemeData(
      color: _panel,
      elevation: 0,
      margin: EdgeInsets.zero,
      shape: shape,
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: _panel,
      surfaceTintColor: Colors.transparent,
      elevation: 12,
      shape: shape,
    ),
    bottomSheetTheme: BottomSheetThemeData(
      backgroundColor: _raised,
      modalBackgroundColor: _raised,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: const BorderRadius.vertical(top: Radius.circular(32)),
        side: const BorderSide(color: _edge),
      ),
    ),
    popupMenuTheme: PopupMenuThemeData(
      color: _raised,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
    ),
    inputDecorationTheme: InputDecorationThemeData(
      filled: true,
      fillColor: _panel,
      prefixIconColor: _muted,
      suffixIconColor: _muted,
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(18),
        borderSide: const BorderSide(color: _edge),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(18),
        borderSide: const BorderSide(color: _edge),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(18),
        borderSide: BorderSide(color: accent, width: 1.5),
      ),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        minimumSize: const Size(48, 44),
        shape: const StadiumBorder(),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        minimumSize: const Size(48, 44),
        side: const BorderSide(color: _edge),
        shape: const StadiumBorder(),
      ),
    ),
    listTileTheme: const ListTileThemeData(
      iconColor: _muted,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.all(Radius.circular(18)),
      ),
    ),
    dividerTheme: const DividerThemeData(
      color: Color(0xff303030),
      thickness: 1,
    ),
    navigationBarTheme: NavigationBarThemeData(
      backgroundColor: _panel,
      indicatorColor: selection,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      labelTextStyle: WidgetStateProperty.all(
        const TextStyle(fontSize: 11, fontWeight: FontWeight.w600),
      ),
    ),
    navigationRailTheme: NavigationRailThemeData(
      backgroundColor: tevelumGraphite,
      indicatorColor: selection,
      useIndicator: true,
      selectedIconTheme: IconThemeData(color: accent),
    ),
    progressIndicatorTheme: ProgressIndicatorThemeData(
      color: accent,
      linearTrackColor: selection,
    ),
    textSelectionTheme: TextSelectionThemeData(
      cursorColor: accent,
      selectionHandleColor: accent,
      selectionColor: accent.withAlpha(80),
    ),
  );
  return base.copyWith(
    textTheme: base.textTheme.copyWith(
      bodyLarge: base.textTheme.bodyLarge?.copyWith(letterSpacing: 0),
      bodyMedium: base.textTheme.bodyMedium?.copyWith(letterSpacing: 0),
      bodySmall: base.textTheme.bodySmall?.copyWith(letterSpacing: 0),
      labelLarge: base.textTheme.labelLarge?.copyWith(
        fontWeight: FontWeight.w600,
        letterSpacing: 0,
      ),
      headlineLarge: base.textTheme.headlineLarge?.copyWith(
        fontWeight: FontWeight.w700,
        letterSpacing: 0,
      ),
      headlineSmall: base.textTheme.headlineSmall?.copyWith(
        fontWeight: FontWeight.w700,
        letterSpacing: 0,
      ),
      titleMedium: base.textTheme.titleMedium?.copyWith(
        fontWeight: FontWeight.w600,
        letterSpacing: 0,
      ),
    ),
  );
}

BoxDecoration tevelumAtmosphere(Color accent) => BoxDecoration(
  color: tevelumGraphite,
  gradient: RadialGradient(
    center: Alignment.topRight,
    radius: .55,
    colors: [accent.withAlpha(30), tevelumGraphite],
  ),
);

class VaultEmblem extends StatelessWidget {
  const VaultEmblem({super.key});

  @override
  Widget build(BuildContext context) {
    final accent = Theme.of(context).colorScheme.primary;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 24),
      child: Center(
        child: Container(
          width: 94,
          height: 84,
          padding: const EdgeInsets.all(9),
          decoration: BoxDecoration(
            color: _panel,
            border: Border.all(color: accent, width: 2),
            borderRadius: BorderRadius.circular(16),
          ),
          child: DecoratedBox(
            decoration: BoxDecoration(
              border: Border.all(color: accent.withAlpha(140)),
              borderRadius: BorderRadius.circular(9),
            ),
            child: Icon(Icons.adjust_rounded, color: accent, size: 36),
          ),
        ),
      ),
    );
  }
}

class TevelumIconBadge extends StatelessWidget {
  const TevelumIconBadge(this.icon, {super.key});

  final IconData icon;

  @override
  Widget build(BuildContext context) {
    final accent = Theme.of(context).colorScheme.primary;
    return Container(
      width: 38,
      height: 38,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        gradient: RadialGradient(
          center: const Alignment(-.4, -.4),
          colors: [accent.withAlpha(72), accent.withAlpha(18)],
        ),
        border: Border.all(color: accent.withAlpha(45)),
      ),
      child: Icon(icon, size: 19, color: accent),
    );
  }
}

/// Bounded graphite surface with a static accent highlight.
class TevelumPanel extends StatelessWidget {
  const TevelumPanel({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final accent = Theme.of(context).colorScheme.primary;
    final radius = BorderRadius.circular(18);
    return DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: radius,
        border: Border.all(color: _edge),
        gradient: RadialGradient(
          center: Alignment.topLeft,
          radius: .8,
          colors: [Color.alphaBlend(accent.withAlpha(28), _panel), _panel],
        ),
      ),
      child: Material(
        type: MaterialType.transparency,
        borderRadius: radius,
        clipBehavior: Clip.antiAlias,
        child: child,
      ),
    );
  }
}
