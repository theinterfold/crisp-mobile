import 'package:material_ui/material_ui.dart';

/// The Interfold palette: black and white, with green only where the app acts on a vote.
abstract final class AppColors {
  static const ink = Color(0xFF121718);
  static const paper = Color(0xFFFFFFFF);
  static const ground = Color(0xFFF1F1F1);
  static const chrome = Color(0xFFE7E8E8);
  static const stroke = Color(0xFFD9DADA);
  static const strokeHover = Color(0xFFB3B5B5);
  static const surfaceMuted = Color(0xFFF4F5F4);
  static const logo = Color(0xFF35393E);
  static const muted = Color(0xFF596364);
  static const muted2 = Color(0xFF737D7E);
  static const green = Color(0xFF3A5E3C);
  static const greenSoft = Color(0xFFE6ECE6);
  static const greenBorder = Color(0xFFC7D4C7);
  static const negative = Color(0xFFA84932);
  static const negativeSoft = Color(0xFFF6E9E5);
  static const negativeBorder = Color(0xFFE3C4BB);
  static const warning = Color(0xFF8A6A40);
  static const warningSoft = Color(0xFFF5EFE5);
  static const warningBorder = Color(0xFFE7D8C1);
  static const warningInk = Color(0xFF6B5130);
  static const info = Color(0xFF355A8A);
  static const infoSoft = Color(0xFFE8EEF5);
  static const infoBorder = Color(0xFFC9D6E6);
}

abstract final class AppRadius {
  static const double r = 6;
  static const border = BorderRadius.all(Radius.circular(r));
}

/// Inter for the interface, Source Serif 4 for editorial titles, JetBrains Mono for addresses,
/// hashes and numbers. The fonts are bundled, so the app looks the same offline.
abstract final class AppText {
  static const _inter = 'Inter';

  static const body = TextStyle(fontFamily: _inter, fontSize: 14, height: 1.45, fontWeight: FontWeight.w400, color: AppColors.ink);
  static const bodyMuted = TextStyle(fontFamily: _inter, fontSize: 14, height: 1.45, fontWeight: FontWeight.w400, color: AppColors.muted);
  static const section = TextStyle(fontFamily: _inter, fontSize: 16, height: 1.35, fontWeight: FontWeight.w600, color: AppColors.ink);
  static const meta = TextStyle(fontFamily: _inter, fontSize: 13, height: 1.35, fontWeight: FontWeight.w500, color: AppColors.muted);
  static const button = TextStyle(fontFamily: _inter, fontSize: 15, height: 1.2, fontWeight: FontWeight.w600);

  /// Card and section titles: the web's `h2`/`h3`, in the serif.
  static const card = TextStyle(fontFamily: 'SourceSerif4', fontSize: 20, height: 1.25, fontWeight: FontWeight.w600, color: AppColors.ink);

  /// The mono caps above a title: the web's `.eyebrow`.
  static const eyebrow = TextStyle(fontFamily: 'JetBrainsMono', fontSize: 12, height: 1.35, letterSpacing: 0.9, fontWeight: FontWeight.w400, color: AppColors.muted);

  /// The text of a badge: mono caps.
  static const badge = TextStyle(fontFamily: 'JetBrainsMono', fontSize: 11, height: 1.2, letterSpacing: 0.66, fontWeight: FontWeight.w500);

  static const title = TextStyle(fontFamily: 'SourceSerif4', fontSize: 32, height: 1.15, fontWeight: FontWeight.w600, color: AppColors.ink);
  static const headline = TextStyle(fontFamily: 'SourceSerif4', fontSize: 24, height: 1.2, fontWeight: FontWeight.w600, color: AppColors.ink);

  static const mono = TextStyle(fontFamily: 'JetBrainsMono', fontSize: 13, height: 1.4, fontWeight: FontWeight.w400, color: AppColors.ink);
  static const monoMeta = TextStyle(fontFamily: 'JetBrainsMono', fontSize: 12, height: 1.4, fontWeight: FontWeight.w400, color: AppColors.muted);

  static const textTheme = TextTheme(
    displaySmall: title,
    headlineMedium: title,
    headlineSmall: headline,
    titleLarge: card,
    titleMedium: section,
    titleSmall: section,
    bodyLarge: TextStyle(fontFamily: _inter, fontSize: 16, height: 1.45, fontWeight: FontWeight.w400, color: AppColors.ink),
    bodyMedium: body,
    bodySmall: meta,
    labelLarge: button,
    labelMedium: meta,
    labelSmall: meta,
  );
}

ThemeData buildTheme() {
  const scheme = ColorScheme.light(
    primary: AppColors.ink,
    onPrimary: AppColors.paper,
    secondary: AppColors.green,
    onSecondary: AppColors.paper,
    surface: AppColors.paper,
    onSurface: AppColors.ink,
    error: AppColors.negative,
    onError: AppColors.paper,
    outline: AppColors.stroke,
  );
  const shape = RoundedRectangleBorder(borderRadius: AppRadius.border);
  const minimum = Size(44, 48);
  return ThemeData(
    useMaterial3: true,
    colorScheme: scheme,
    fontFamily: 'Inter',
    textTheme: AppText.textTheme,
    scaffoldBackgroundColor: AppColors.ground,
    splashFactory: NoSplash.splashFactory,
    dividerTheme: const DividerThemeData(color: AppColors.stroke, thickness: 1, space: 1),
    progressIndicatorTheme: const ProgressIndicatorThemeData(color: AppColors.ink, linearTrackColor: AppColors.chrome),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        backgroundColor: AppColors.ink,
        foregroundColor: AppColors.paper,
        disabledBackgroundColor: AppColors.chrome,
        disabledForegroundColor: AppColors.muted2,
        minimumSize: minimum,
        shape: shape,
        textStyle: AppText.button,
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        foregroundColor: AppColors.ink,
        disabledForegroundColor: AppColors.muted2,
        minimumSize: minimum,
        shape: shape,
        side: const BorderSide(color: AppColors.stroke),
        textStyle: AppText.button,
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(
        foregroundColor: AppColors.ink,
        minimumSize: minimum,
        shape: shape,
        textStyle: AppText.button.copyWith(fontSize: 14),
      ),
    ),
    iconButtonTheme: IconButtonThemeData(
      style: IconButton.styleFrom(foregroundColor: AppColors.ink, minimumSize: const Size(44, 44), shape: shape),
    ),
    snackBarTheme: const SnackBarThemeData(
      behavior: SnackBarBehavior.floating,
      backgroundColor: AppColors.ink,
      contentTextStyle: TextStyle(fontFamily: 'Inter', fontSize: 14, color: AppColors.paper),
      shape: shape,
    ),
    bottomSheetTheme: const BottomSheetThemeData(
      backgroundColor: AppColors.paper,
      surfaceTintColor: Colors.transparent,
      showDragHandle: true,
      dragHandleColor: AppColors.stroke,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(AppRadius.r * 2))),
    ),
    navigationBarTheme: NavigationBarThemeData(
      backgroundColor: AppColors.paper,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      indicatorColor: Colors.transparent,
      height: 64,
      labelTextStyle: WidgetStateProperty.resolveWith(
        (states) => AppText.meta.copyWith(color: states.contains(WidgetState.selected) ? AppColors.ink : AppColors.muted),
      ),
      iconTheme: WidgetStateProperty.resolveWith(
        (states) => IconThemeData(color: states.contains(WidgetState.selected) ? AppColors.ink : AppColors.muted, size: 24),
      ),
    ),
  );
}
