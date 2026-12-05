import 'package:material_ui/material_ui.dart';

import 'theme.dart';

ThemeData buildDesktopTheme() {
  const scheme = ColorScheme.dark(
    surface: Color(0xFF171822),
    surfaceContainerLowest: Color(0xFF101118),
    surfaceContainerLow: Color(0xFF14151E),
    surfaceContainer: Color(0xFF1A1B28),
    surfaceContainerHigh: Color(0xFF202132),
    surfaceContainerHighest: Color(0xFF2A2B40),
    onSurface: Color(0xFFF0EFF8),
    onSurfaceVariant: Color(0xFFA4A6BD),
    outline: Color(0xFF555871),
    outlineVariant: Color(0xFF2C2D40),
    primary: Color(0xFFC6B6FF),
    onPrimary: Color(0xFF211737),
    primaryContainer: Color(0xFF30254C),
    onPrimaryContainer: Color(0xFFDFD4FF),
    secondary: Color(0xFFABB7FE),
    tertiary: Color(0xFF64E6CF),
    onTertiary: Color(0xFF082923),
    error: Color(0xFFFF919F),
  );
  final base = ThemeData(
    useMaterial3: true,
    colorScheme: scheme,
    platform: TargetPlatform.windows,
    scaffoldBackgroundColor: scheme.surfaceContainerLowest,
    visualDensity: VisualDensity.compact,
    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
    splashFactory: NoSplash.splashFactory,
    fontFamily: 'Segoe UI',
    fontFamilyFallback: const ['Microsoft YaHei UI', kDesktopCjkFont],
  );
  const shape = RoundedRectangleBorder(
    borderRadius: BorderRadius.all(Radius.circular(7)),
  );
  const controlSize = Size(0, 34);
  const controlPadding = EdgeInsets.symmetric(horizontal: 12);
  final border = OutlineInputBorder(
    borderRadius: const BorderRadius.all(Radius.circular(7)),
    borderSide: BorderSide(color: scheme.outlineVariant),
  );
  return base.copyWith(
    extensions: const [
      SemanticColors(
        ok: Color(0xFF64E6CF),
        warn: Color(0xFFFFC780),
        danger: Color(0xFFFF919F),
        accentGradient: [Color(0xFF8973EE), Color(0xFFC6B6FF)],
      ),
    ],
    dividerTheme: DividerThemeData(
      color: scheme.outlineVariant,
      thickness: 1,
      space: 1,
    ),
    inputDecorationTheme: InputDecorationTheme(
      isDense: true,
      filled: true,
      fillColor: scheme.surfaceContainerLow,
      contentPadding: const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
      hintStyle: TextStyle(fontSize: 13, color: scheme.onSurfaceVariant),
      prefixIconColor: scheme.onSurfaceVariant,
      suffixIconColor: scheme.onSurfaceVariant,
      border: border,
      enabledBorder: border,
      focusedBorder: border.copyWith(
        borderSide: BorderSide(color: scheme.primary),
      ),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        minimumSize: controlSize,
        padding: controlPadding,
        shape: shape,
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        minimumSize: controlSize,
        padding: controlPadding,
        foregroundColor: scheme.onSurface,
        side: BorderSide(color: scheme.outlineVariant),
        shape: shape,
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(
        minimumSize: controlSize,
        padding: controlPadding,
        shape: shape,
      ),
    ),
    iconButtonTheme: IconButtonThemeData(
      style: IconButton.styleFrom(
        minimumSize: const Size(32, 32),
        padding: const EdgeInsets.all(6),
        foregroundColor: scheme.onSurfaceVariant,
        shape: shape,
      ),
    ),
    segmentedButtonTheme: SegmentedButtonThemeData(
      style: SegmentedButton.styleFrom(
        shape: shape,
        side: BorderSide(color: scheme.outlineVariant),
        selectedBackgroundColor: scheme.primaryContainer,
        selectedForegroundColor: scheme.onPrimaryContainer,
      ),
    ),
    tabBarTheme: TabBarThemeData(
      dividerColor: scheme.outlineVariant,
      labelColor: scheme.primary,
      unselectedLabelColor: scheme.onSurfaceVariant,
      indicatorSize: TabBarIndicatorSize.label,
    ),
    popupMenuTheme: PopupMenuThemeData(
      color: scheme.surfaceContainerHigh,
      surfaceTintColor: Colors.transparent,
      shape: shape,
    ),
    tooltipTheme: TooltipThemeData(
      waitDuration: const Duration(milliseconds: 350),
      decoration: ShapeDecoration(
        color: scheme.surfaceContainerHighest,
        shape: shape.copyWith(side: BorderSide(color: scheme.outline)),
      ),
      textStyle: TextStyle(color: scheme.onSurface, fontSize: 12),
    ),
  );
}
