import 'package:flutter/material.dart';

/// 统一色板（靛蓝主色 + 深色底 + 青强调），与既有多项目保持视觉一致。
class QtColors {
  static const primary = Color(0xFF4F46E5);
  static const primaryDark = Color(0xFF4338CA);
  static const cyan = Color(0xFF06B6D4);
  static const bg = Color(0xFF0F172A);
  static const surface = Color(0xFF1E293B);
  static const surfaceAlt = Color(0xFF27344A);
  static const border = Color(0xFF334155);
  static const text = Color(0xFFE2E8F0);
  static const textMuted = Color(0xFF94A3B8);
  static const success = Color(0xFF22C55E);
  static const danger = Color(0xFFEF4444);
  static const warning = Color(0xFFF59E0B);
}

ThemeData buildQtTheme() {
  final base = ThemeData.dark(useMaterial3: true);
  return base.copyWith(
    scaffoldBackgroundColor: QtColors.bg,
    colorScheme: const ColorScheme.dark(
      primary: QtColors.primary,
      onPrimary: Colors.white,
      secondary: QtColors.cyan,
      onSecondary: Colors.white,
      surface: QtColors.surface,
      onSurface: QtColors.text,
      error: QtColors.danger,
    ),
    appBarTheme: const AppBarTheme(
      backgroundColor: QtColors.bg,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      centerTitle: false,
      titleTextStyle: TextStyle(
        color: QtColors.text,
        fontSize: 19,
        fontWeight: FontWeight.w600,
      ),
      iconTheme: IconThemeData(color: QtColors.text),
    ),
    cardTheme: CardThemeData(
      color: QtColors.surface,
      elevation: 0,
      margin: EdgeInsets.zero,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: const BorderSide(color: QtColors.border),
      ),
    ),
    listTileTheme: const ListTileThemeData(
      iconColor: QtColors.cyan,
      textColor: QtColors.text,
    ),
    dividerTheme: const DividerThemeData(color: QtColors.border, thickness: 1),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        backgroundColor: QtColors.primary,
        foregroundColor: Colors.white,
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        foregroundColor: QtColors.cyan,
        side: const BorderSide(color: QtColors.border),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      ),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: QtColors.surfaceAlt,
      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(10),
        borderSide: const BorderSide(color: QtColors.border),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(10),
        borderSide: const BorderSide(color: QtColors.border),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(10),
        borderSide: const BorderSide(color: QtColors.cyan, width: 1.6),
      ),
      hintStyle: const TextStyle(color: QtColors.textMuted),
      labelStyle: const TextStyle(color: QtColors.textMuted),
    ),
    navigationBarTheme: NavigationBarThemeData(
      backgroundColor: QtColors.surface,
      indicatorColor: QtColors.primary.withValues(alpha: 0.28),
      labelTextStyle: WidgetStateProperty.all(
        const TextStyle(fontSize: 12, color: QtColors.text),
      ),
      iconTheme: WidgetStateProperty.all(
        const IconThemeData(color: QtColors.text),
      ),
    ),
    snackBarTheme: const SnackBarThemeData(
      backgroundColor: QtColors.surfaceAlt,
      contentTextStyle: TextStyle(color: QtColors.text),
      behavior: SnackBarBehavior.floating,
    ),
  );
}
