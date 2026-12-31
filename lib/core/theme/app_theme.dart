import 'package:material_ui/material_ui.dart';

import '../constants.dart';

/// Three refined, low-glare dark themes designed for long comic reading sessions.
enum AppThemePreset {
  obsidianAmber(
    id: 'obsidian_amber',
    titleFa: 'کهربایی سینمایی',
    subtitleFa: 'Obsidian + Amber',
    background: Color(0xFF101012),
    surface: Color(0xFF18181C),
    surfaceElevated: Color(0xFF222228),
    border: Color(0xFF2E2E36),
    primary: Color(0xFFE0A44D),
    primaryContainer: Color(0xFF3A2C16),
    onPrimary: Color(0xFF181207),
    textPrimary: Color(0xFFF2EFEA),
    textSecondary: Color(0xFFA9A39A),
    success: Color(0xFF5FA87C),
    danger: Color(0xFFD66A6A),
  ),
  slateNavyIce(
    id: 'slate_navy_ice',
    titleFa: 'شب قطبی',
    subtitleFa: 'Slate Navy + Ice Blue',
    background: Color(0xFF0E131B),
    surface: Color(0xFF151C27),
    surfaceElevated: Color(0xFF1D2635),
    border: Color(0xFF2A364B),
    primary: Color(0xFF7CB6E6),
    primaryContainer: Color(0xFF1B2E42),
    onPrimary: Color(0xFF09131D),
    textPrimary: Color(0xFFEAF1F8),
    textSecondary: Color(0xFF97A6BA),
    success: Color(0xFF5BB299),
    danger: Color(0xFFD4747D),
  ),
  oledEmerald(
    id: 'oled_emerald',
    titleFa: 'مشکی مطلق OLED',
    subtitleFa: 'True Black OLED + Emerald',
    background: Color(0xFF000000),
    surface: Color(0xFF0C0F0D),
    surfaceElevated: Color(0xFF151A17),
    border: Color(0xFF222B25),
    primary: Color(0xFF4BB58A),
    primaryContainer: Color(0xFF123023),
    onPrimary: Color(0xFF05150E),
    textPrimary: Color(0xFFEDF4F0),
    textSecondary: Color(0xFF8FA398),
    success: Color(0xFF4BB58A),
    danger: Color(0xFFC96A6A),
  );

  const AppThemePreset({
    required this.id,
    required this.titleFa,
    required this.subtitleFa,
    required this.background,
    required this.surface,
    required this.surfaceElevated,
    required this.border,
    required this.primary,
    required this.primaryContainer,
    required this.onPrimary,
    required this.textPrimary,
    required this.textSecondary,
    required this.success,
    required this.danger,
  });

  final String id;
  final String titleFa;
  final String subtitleFa;
  final Color background;
  final Color surface;
  final Color surfaceElevated;
  final Color border;
  final Color primary;
  final Color primaryContainer;
  final Color onPrimary;
  final Color textPrimary;
  final Color textSecondary;
  final Color success;
  final Color danger;

  static AppThemePreset fromId(String? id) {
    for (final preset in values) {
      if (preset.id == id) return preset;
    }
    return AppThemePreset.obsidianAmber;
  }

  ThemeData toThemeData() {
    final colorScheme = ColorScheme.dark(
      surface: surface,
      primary: primary,
      onPrimary: onPrimary,
      primaryContainer: primaryContainer,
      onPrimaryContainer: textPrimary,
      secondary: primary,
      onSecondary: onPrimary,
      error: danger,
      onError: Colors.white,
      onSurface: textPrimary,
      onSurfaceVariant: textSecondary,
      outline: border,
    );

    return ThemeData(
      useMaterial3: true,
      brightness: Brightness.dark,
      fontFamily: AppConstants.fontDialogue,
      scaffoldBackgroundColor: background,
      colorScheme: colorScheme,
      dividerColor: border,
      appBarTheme: AppBarTheme(
        backgroundColor: surface,
        foregroundColor: textPrimary,
        elevation: 0,
        scrolledUnderElevation: 0,
        centerTitle: false,
        titleTextStyle: TextStyle(
          fontFamily: AppConstants.fontDialogue,
          fontSize: 18,
          fontWeight: FontWeight.w700,
          color: textPrimary,
        ),
      ),
      cardTheme: CardThemeData(
        color: surface,
        elevation: 0,
        margin: EdgeInsets.zero,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: BorderSide(color: border),
        ),
      ),
      bottomSheetTheme: BottomSheetThemeData(
        backgroundColor: surface,
        surfaceTintColor: Colors.transparent,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
        ),
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: surfaceElevated,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(20),
          side: BorderSide(color: border),
        ),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: surfaceElevated,
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide(color: border),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide(color: border),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide(color: primary, width: 1.5),
        ),
      ),
      chipTheme: ChipThemeData(
        backgroundColor: surfaceElevated,
        selectedColor: primaryContainer,
        side: BorderSide(color: border),
        labelStyle: TextStyle(
          fontFamily: AppConstants.fontDialogue,
          fontSize: 12,
          color: textPrimary,
        ),
      ),
      snackBarTheme: SnackBarThemeData(
        backgroundColor: surfaceElevated,
        contentTextStyle: TextStyle(
          fontFamily: AppConstants.fontDialogue,
          color: textPrimary,
        ),
        behavior: SnackBarBehavior.floating,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(color: border),
        ),
      ),
    );
  }
}
