import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

const tevelumGraphite = Color(0xff202020);
const tevelumLime = Color(0xffb6d80b);

const _panel = Color(0xff2b2b29);
const _raised = Color(0xff353531);
const _ink = Color(0xfff2f2ea);
const _muted = Color(0xffbdbfb4);
const _edge = Color(0xff55564e);
const _selection = Color(0xff353d1c);

ThemeData buildTevelumTheme({Color accent = tevelumLime}) {
  final scheme =
      ColorScheme.fromSeed(
        seedColor: accent,
        brightness: Brightness.dark,
      ).copyWith(
        primary: accent,
        onPrimary: tevelumGraphite,
        primaryContainer: _selection,
        onPrimaryContainer: accent,
        secondary: accent,
        onSecondary: tevelumGraphite,
        secondaryContainer: _selection,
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
        surfaceContainerHighest: const Color(0xff41413b),
        onSurface: _ink,
        onSurfaceVariant: _muted,
        outline: _edge,
        outlineVariant: const Color(0xff3d3e36),
        inverseSurface: _ink,
        onInverseSurface: tevelumGraphite,
        inversePrimary: const Color(0xff495900),
        surfaceTint: Colors.transparent,
      );
  final shape = RoundedRectangleBorder(
    borderRadius: BorderRadius.circular(26),
    side: const BorderSide(color: Color(0xff44453d)),
  );
  final base = ThemeData(
    brightness: Brightness.dark,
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
      color: Color(0xff494a42),
      thickness: 1,
    ),
    navigationBarTheme: const NavigationBarThemeData(
      backgroundColor: _panel,
      indicatorColor: _selection,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
    ),
    navigationRailTheme: NavigationRailThemeData(
      backgroundColor: tevelumGraphite,
      indicatorColor: _selection,
      useIndicator: true,
      selectedIconTheme: IconThemeData(color: accent),
    ),
    progressIndicatorTheme: ProgressIndicatorThemeData(
      color: accent,
      linearTrackColor: _selection,
    ),
    textSelectionTheme: TextSelectionThemeData(
      cursorColor: accent,
      selectionHandleColor: accent,
      selectionColor: accent.withAlpha(80),
    ),
  );
  return base.copyWith(
    textTheme: base.textTheme.copyWith(
      headlineLarge: base.textTheme.headlineLarge?.copyWith(
        fontWeight: FontWeight.w700,
        letterSpacing: -1.3,
      ),
      headlineSmall: base.textTheme.headlineSmall?.copyWith(
        fontWeight: FontWeight.w700,
        letterSpacing: -.55,
      ),
      titleMedium: base.textTheme.titleMedium?.copyWith(
        fontWeight: FontWeight.w600,
      ),
    ),
  );
}

const tevelumAtmosphere = BoxDecoration(
  color: tevelumGraphite,
  gradient: RadialGradient(
    center: Alignment(.85, -.75),
    radius: .8,
    colors: [Color(0xff353726), tevelumGraphite],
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
  Widget build(BuildContext context) => Container(
    width: 38,
    height: 38,
    decoration: const BoxDecoration(
      shape: BoxShape.circle,
      gradient: RadialGradient(
        center: Alignment(-.4, -.4),
        colors: [Color(0xff474b2c), Color(0xff292b22)],
      ),
      border: Border.fromBorderSide(BorderSide(color: Color(0xff62673d))),
    ),
    child: Icon(icon, size: 19, color: Theme.of(context).colorScheme.primary),
  );
}

/// Raised gradient surface for groups of related controls.
class TevelumPanel extends StatelessWidget {
  const TevelumPanel({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final radius = BorderRadius.circular(28);
    return DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: radius,
        boxShadow: const [
          BoxShadow(
            color: Color(0x4d000000),
            blurRadius: 22,
            offset: Offset(0, 9),
          ),
        ],
      ),
      child: Material(
        color: Colors.transparent,
        borderRadius: radius,
        clipBehavior: Clip.antiAlias,
        child: Ink(
          decoration: BoxDecoration(
            borderRadius: radius,
            border: Border.all(color: const Color(0xff4f5143)),
            gradient: const LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [Color(0xff3b3d30), _panel, Color(0xff272725)],
            ),
          ),
          child: child,
        ),
      ),
    );
  }
}
