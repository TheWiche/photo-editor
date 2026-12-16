import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

/// Neutral dark palette: grey surfaces so photos are judged without a tint.
abstract final class AppColors {
  static const canvas = Color(0xFF111215);
  static const panel = Color(0xFF1A1B1F);
  static const panelHigh = Color(0xFF222328);
  static const panelHighest = Color(0xFF2A2C32);
  static const outline = Color(0xFF33353C);
  static const outlineSoft = Color(0xFF282A30);
  static const text = Color(0xFFE7E8EB);
  static const textMuted = Color(0xFF9B9EA6);
  static const accent = Color(0xFF7AA7FF);
  static const onAccent = Color(0xFF0B1733);
  static const danger = Color(0xFFFF8A80);
}

bool isDesktopPlatform(TargetPlatform p) =>
    p == TargetPlatform.windows ||
    p == TargetPlatform.linux ||
    p == TargetPlatform.macOS;

ThemeData buildAppTheme({TargetPlatform? platform}) {
  final desktop = isDesktopPlatform(platform ?? defaultTargetPlatform);
  const scheme = ColorScheme.dark(
    primary: AppColors.accent,
    onPrimary: AppColors.onAccent,
    primaryContainer: Color(0xFF233A66),
    onPrimaryContainer: Color(0xFFD9E3FF),
    secondary: Color(0xFFB4C0D8),
    onSecondary: Color(0xFF1D2433),
    secondaryContainer: Color(0xFF2C3342),
    onSecondaryContainer: Color(0xFFDCE2F2),
    surface: AppColors.panel,
    onSurface: AppColors.text,
    onSurfaceVariant: AppColors.textMuted,
    surfaceContainerLowest: AppColors.canvas,
    surfaceContainerLow: Color(0xFF16171A),
    surfaceContainer: AppColors.panel,
    surfaceContainerHigh: AppColors.panelHigh,
    surfaceContainerHighest: AppColors.panelHighest,
    outline: AppColors.outline,
    outlineVariant: AppColors.outlineSoft,
    error: AppColors.danger,
    onError: Color(0xFF3A0B07),
    inverseSurface: Color(0xFFE7E8EB),
    onInverseSurface: Color(0xFF1A1B1F),
  );

  final base = ThemeData(
    useMaterial3: true,
    colorScheme: scheme,
    brightness: Brightness.dark,
    platform: platform,
    visualDensity: desktop ? VisualDensity.compact : VisualDensity.standard,
    scaffoldBackgroundColor: AppColors.canvas,
  );

  return base.copyWith(
    textTheme: base.textTheme.apply(
      bodyColor: AppColors.text,
      displayColor: AppColors.text,
    ),
    appBarTheme: const AppBarTheme(
      backgroundColor: AppColors.panel,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      scrolledUnderElevation: 0,
      titleSpacing: 12,
    ),
    dividerTheme: const DividerThemeData(
      color: AppColors.outlineSoft,
      thickness: 1,
      space: 1,
    ),
    tooltipTheme: TooltipThemeData(
      waitDuration: const Duration(milliseconds: 450),
      decoration: BoxDecoration(
        color: const Color(0xFF34363D),
        borderRadius: BorderRadius.circular(6),
      ),
      textStyle: base.textTheme.bodySmall?.copyWith(
        color: AppColors.text,
        fontSize: 12,
      ),
    ),
    sliderTheme: const SliderThemeData(
      trackHeight: 3,
      activeTrackColor: AppColors.accent,
      inactiveTrackColor: AppColors.panelHighest,
      thumbColor: AppColors.text,
      overlayShape: RoundSliderOverlayShape(overlayRadius: 14),
      thumbShape: RoundSliderThumbShape(enabledThumbRadius: 7),
    ),
    snackBarTheme: SnackBarThemeData(
      behavior: SnackBarBehavior.floating,
      backgroundColor: AppColors.panelHighest,
      contentTextStyle: base.textTheme.bodyMedium?.copyWith(
        color: AppColors.text,
      ),
      actionTextColor: AppColors.accent,
    ),
    dialogTheme: DialogThemeData(
      titleTextStyle: base.textTheme.titleLarge?.copyWith(
        color: AppColors.text,
        fontWeight: FontWeight.w600,
      ),
      backgroundColor: AppColors.panelHigh,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
    ),
    bottomSheetTheme: const BottomSheetThemeData(
      backgroundColor: AppColors.panel,
      surfaceTintColor: Colors.transparent,
      showDragHandle: true,
      dragHandleColor: AppColors.outline,
    ),
    segmentedButtonTheme: SegmentedButtonThemeData(
      style: ButtonStyle(
        visualDensity: VisualDensity.compact,
        side: WidgetStatePropertyAll(
          BorderSide(color: AppColors.outline.withValues(alpha: 1)),
        ),
      ),
    ),
    listTileTheme: const ListTileThemeData(
      selectedColor: AppColors.text,
      selectedTileColor: Color(0xFF23314D),
      iconColor: AppColors.textMuted,
    ),
    iconButtonTheme: IconButtonThemeData(
      style: IconButton.styleFrom(foregroundColor: AppColors.text),
    ),
  );
}
