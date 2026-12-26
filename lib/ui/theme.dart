import 'dart:io';

import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// Snaps logical font sizes on Windows so that `scaledLogicalSize * devicePixelRatio`
/// always lands on an exact integer physical pixel (`ppem`).
///
/// DirectWrite / TrueType bytecode grid-fitting in `Microsoft YaHei` (`msyh.ttc`)
/// only aligns horizontal & vertical stems cleanly at integer physical pixel sizes.
/// Fractional sizes (`11.5`, `12.5`, `13.5`) or fractional Windows DPI scales
/// (`125%` = 1.25, `150%` = 1.5, `175%` = 1.75) otherwise rasterize at non-integer
/// `ppem`, causing grayscale stem smearing ("Windows 字体发虚").
class WindowsPixelSnapTextScaler extends TextScaler {
  final TextScaler baseScaler;
  final double devicePixelRatio;

  const WindowsPixelSnapTextScaler({
    required this.baseScaler,
    required this.devicePixelRatio,
  });

  @override
  double scale(double fontSize) {
    if (!fontSize.isFinite || fontSize <= 0) return 0.0;
    final scaled = baseScaler.scale(fontSize);
    final dpr =
        (devicePixelRatio.isFinite && devicePixelRatio > 0)
            ? devicePixelRatio
            : 1.0;
    final physicalPpem = (scaled * dpr).roundToDouble();
    return (physicalPpem < 1.0 ? 1.0 : physicalPpem) / dpr;
  }

  @override
  // ignore: deprecated_member_use
  double get textScaleFactor => baseScaler.scale(14.0) / 14.0;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is WindowsPixelSnapTextScaler &&
          other.baseScaler == baseScaler &&
          other.devicePixelRatio == devicePixelRatio);

  @override
  int get hashCode => Object.hash(baseScaler, devicePixelRatio);
}

class AppThemePalette {
  final String id;
  final String name;
  final String subtitle;
  final Brightness brightness;
  final Color bgPrimary;
  final Color bgElevated;
  final Color bgCard;
  final Color bgHover;
  final Color bgInput;
  final Color borderSubtle;
  final Color borderStrong;
  final Color accent;
  final Color accentHover;
  final Color badgeHot;
  final Color success;
  final Color warning;
  final Color danger;
  final Color textPrimary;
  final Color textSecondary;
  final Color textMuted;

  const AppThemePalette({
    required this.id,
    required this.name,
    required this.subtitle,
    required this.brightness,
    required this.bgPrimary,
    required this.bgElevated,
    required this.bgCard,
    required this.bgHover,
    required this.bgInput,
    required this.borderSubtle,
    required this.borderStrong,
    required this.accent,
    required this.accentHover,
    required this.badgeHot,
    required this.success,
    required this.warning,
    required this.danger,
    required this.textPrimary,
    required this.textSecondary,
    required this.textMuted,
  });
}

/// Conventional video streaming platform design tokens (Bilibili / Infuse / Netflix / iQIYI style).
/// Supports multiple switchable dark & light themes with zero AI-generated visual clichés.
class VideoPlatformTheme {
  static const List<AppThemePalette> presets = [
    AppThemePalette(
      id: 'ocean_dark',
      name: '爆米花暗黑',
      subtitle: '网易爆米花同款影院黑金配色',
      brightness: Brightness.dark,
      bgPrimary: Color(0xFF0B0C10),
      bgElevated: Color(0xFF12141C),
      bgCard: Color(0xFF191C26),
      bgHover: Color(0xFF232736),
      bgInput: Color(0xFF1E222E),
      borderSubtle: Color(0xFF232734),
      borderStrong: Color(0xFF343A4D),
      accent: Color(0xFFFF9F0A),
      accentHover: Color(0xFFFFB340),
      badgeHot: Color(0xFFFF5C38),
      success: Color(0xFF30D158),
      warning: Color(0xFFFFB800),
      danger: Color(0xFFFF453A),
      textPrimary: Color(0xFFF5F6FA),
      textSecondary: Color(0xFFA2A7B8),
      textMuted: Color(0xFF696F82),
    ),
    AppThemePalette(
      id: 'amber_gold',
      name: '深空蓝',
      subtitle: '经典暗黑蓝青配色',
      brightness: Brightness.dark,
      bgPrimary: Color(0xFF0F1014),
      bgElevated: Color(0xFF17181E),
      bgCard: Color(0xFF1D1F27),
      bgHover: Color(0xFF252833),
      bgInput: Color(0xFF22242E),
      borderSubtle: Color(0xFF262934),
      borderStrong: Color(0xFF343846),
      accent: Color(0xFF00AEEC),
      accentHover: Color(0xFF26BEFF),
      badgeHot: Color(0xFFFF5C38),
      success: Color(0xFF2EBE70),
      warning: Color(0xFFF5A623),
      danger: Color(0xFFE54D42),
      textPrimary: Color(0xFFF1F2F5),
      textSecondary: Color(0xFF9EA3B0),
      textMuted: Color(0xFF686D7A),
    ),
    AppThemePalette(
      id: 'cinema_red',
      name: '剧院红',
      subtitle: '沉浸式纯黑影院风格',
      brightness: Brightness.dark,
      bgPrimary: Color(0xFF0B0B0D),
      bgElevated: Color(0xFF141418),
      bgCard: Color(0xFF1B1B21),
      bgHover: Color(0xFF24242C),
      bgInput: Color(0xFF202028),
      borderSubtle: Color(0xFF272730),
      borderStrong: Color(0xFF383845),
      accent: Color(0xFFE5222E),
      accentHover: Color(0xFFFF3B47),
      badgeHot: Color(0xFFFF7A29),
      success: Color(0xFF2EBE70),
      warning: Color(0xFFF5A623),
      danger: Color(0xFFE54D42),
      textPrimary: Color(0xFFF4F4F6),
      textSecondary: Color(0xFFA3A3AE),
      textMuted: Color(0xFF6E6E7A),
    ),
    AppThemePalette(
      id: 'jade_night',
      name: '翡翠绿',
      subtitle: '低疲劳夜间护眼暗色',
      brightness: Brightness.dark,
      bgPrimary: Color(0xFF0C110F),
      bgElevated: Color(0xFF131A17),
      bgCard: Color(0xFF1A231F),
      bgHover: Color(0xFF222E29),
      bgInput: Color(0xFF1E2924),
      borderSubtle: Color(0xFF24322C),
      borderStrong: Color(0xFF32463D),
      accent: Color(0xFF14B866),
      accentHover: Color(0xFF2CD17E),
      badgeHot: Color(0xFFFF6438),
      success: Color(0xFF2EBE70),
      warning: Color(0xFFF5A623),
      danger: Color(0xFFE54D42),
      textPrimary: Color(0xFFEEF4F1),
      textSecondary: Color(0xFF98AAA2),
      textMuted: Color(0xFF63756D),
    ),
    AppThemePalette(
      id: 'daylight_clean',
      name: '晴空白',
      subtitle: '清爽日间桌面浅色模式',
      brightness: Brightness.light,
      bgPrimary: Color(0xFFF3F5F8),
      bgElevated: Color(0xFFFFFFFF),
      bgCard: Color(0xFFFFFFFF),
      bgHover: Color(0xFFEAECEF),
      bgInput: Color(0xFFF0F2F5),
      borderSubtle: Color(0xFFE2E5EC),
      borderStrong: Color(0xFFCFD4DF),
      accent: Color(0xFF0098D4),
      accentHover: Color(0xFF00AEEC),
      badgeHot: Color(0xFFFF522B),
      success: Color(0xFF1FA85F),
      warning: Color(0xFFE08E0B),
      danger: Color(0xFFD9382E),
      textPrimary: Color(0xFF18191C),
      textSecondary: Color(0xFF59606D),
      textMuted: Color(0xFF8A919F),
    ),
  ];

  static AppThemePalette _currentPalette = presets.first;

  static AppThemePalette get currentPalette => _currentPalette;

  static AppThemePalette paletteById(String id) {
    for (final p in presets) {
      if (p.id == id) return p;
    }
    return presets.first;
  }

  static void setTheme(String id) {
    _currentPalette = paletteById(id);
  }

  static bool get isDark => _currentPalette.brightness == Brightness.dark;

  // Core surfaces
  static Color get bgPrimary => _currentPalette.bgPrimary;
  static Color get bgElevated => _currentPalette.bgElevated;
  static Color get bgCard => _currentPalette.bgCard;
  static Color get bgHover => _currentPalette.bgHover;
  static Color get bgInput => _currentPalette.bgInput;

  // Borders & dividers
  static Color get borderSubtle => _currentPalette.borderSubtle;
  static Color get borderStrong => _currentPalette.borderStrong;

  // Brand & status colors
  static Color get accent => _currentPalette.accent;
  static Color get accentHover => _currentPalette.accentHover;
  static Color get badgeHot => _currentPalette.badgeHot;
  static Color get success => _currentPalette.success;
  static Color get warning => _currentPalette.warning;
  static Color get danger => _currentPalette.danger;

  // Text hierarchy
  static Color get textPrimary => _currentPalette.textPrimary;
  static Color get textSecondary => _currentPalette.textSecondary;
  static Color get textMuted => _currentPalette.textMuted;

  /// High-contrast TV D-Pad focus highlight border color (`#FFE066` bright gold).
  static const Color tvFocusBorderColor = Color(0xFFFFE066);

  /// Tracks whether the active MaterialApp theme was built in TV Leanback mode.
  static bool isTvMode = false;

  /// Resolves a custom [BorderSide] when unfocused while preserving a prominent
  /// `#FFE066` gold focus ring when focused via TV remote or keyboard.
  static WidgetStateProperty<BorderSide?> focusableBorderSide(
    BorderSide? unfocused, {
    Color? focusColor,
    double? focusWidth,
  }) {
    return WidgetStateProperty.resolveWith((states) {
      if (states.contains(WidgetState.focused)) {
        return BorderSide(
          color: focusColor ?? (isTvMode ? tvFocusBorderColor : accent),
          width: focusWidth ?? (isTvMode ? 2.2 : 1.5),
        );
      }
      return unfocused;
    });
  }

  static ThemeData buildDarkTheme() => buildTheme(_currentPalette.id);

  /// Simplified Chinese shaping locale passed to Skia / DirectWrite / CoreText
  /// so Han Unification glyphs always select Simplified Chinese fonts (`Microsoft YaHei`
  /// on Windows) instead of thin Japanese (`Yu Gothic`) or bitmap `SimSun` fallbacks.
  static const Locale cjkShapingLocale = Locale('zh', 'CN');

  /// Primary UI font family on Windows (`msyh.ttc` fallback when bundled font
  /// files are absent).
  static const String windowsPrimaryFontFamily = 'Microsoft YaHei';

  /// Bundled SIL-OFL Simplified Chinese UI font loaded dynamically at startup
  /// on Windows from `data\fonts\` so Android / iOS / macOS bundles stay lean.
  /// Provides crisp grayscale-AA strokes and true Regular (400) / Medium (500) /
  /// Bold (700) weights.
  static const String windowsBundledFontFamily = 'Noto Sans SC';
  static bool _windowsBundledFontLoaded = false;

  static bool get windowsBundledFontLoaded => _windowsBundledFontLoaded;

  @visibleForTesting
  static void setWindowsBundledFontLoadedForTest(bool loaded) {
    _windowsBundledFontLoaded = loaded;
  }

  /// Loads Windows-only bundled Noto Sans SC font files from `<exeDir>\data\fonts\`
  /// via [FontLoader]. Safe no-op on non-Windows platforms or when files are absent.
  static Future<bool> loadBundledWindowsFonts() async {
    if (kIsWeb || !Platform.isWindows) return false;
    try {
      final exeDir = File(Platform.resolvedExecutable).parent.path;
      final fontsDir = Directory('$exeDir\\data\\fonts');
      if (!fontsDir.existsSync()) return false;

      const candidateNames = <String>[
        'NotoSansSC-Regular.ttf',
        'NotoSansSC-Medium.ttf',
        'NotoSansSC-Bold.ttf',
        'NotoSansSC-Regular.otf',
        'NotoSansSC-Medium.otf',
        'NotoSansSC-Bold.otf',
      ];
      final filesToLoad = <File>[];
      for (final name in candidateNames) {
        final f = File('${fontsDir.path}\\$name');
        if (f.existsSync() && f.lengthSync() > 100 * 1024) {
          filesToLoad.add(f);
        }
      }
      if (filesToLoad.isEmpty) return false;

      final loader = FontLoader(windowsBundledFontFamily);
      for (final f in filesToLoad) {
        final bytes = await f.readAsBytes();
        loader.addFont(
          Future<ByteData>.value(
            ByteData.sublistView(Uint8List.fromList(bytes)),
          ),
        );
      }
      await loader.load();
      _windowsBundledFontLoaded = true;
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Ordered CJK & UI fallback chain for Windows 10 / Windows 11.
  static const List<String> windowsFontFamilyFallback = <String>[
    'Noto Sans SC',
    'Microsoft YaHei',
    'Microsoft YaHei UI',
    '微软雅黑',
    'HarmonyOS Sans SC',
    'PingFang SC',
    'Noto Sans CJK SC',
    'Source Han Sans SC',
    'DengXian',
    'Segoe UI',
    'Segoe UI Emoji',
    'Segoe UI Symbol',
    'sans-serif',
  ];

  static const List<String> appleFontFamilyFallback = <String>[
    'PingFang SC',
    'Heiti SC',
    '.AppleSystemUIFont',
    'sans-serif',
  ];

  static const List<String> linuxAndroidFontFamilyFallback = <String>[
    'Noto Sans CJK SC',
    'Source Han Sans SC',
    'Droid Sans Fallback',
    'Roboto',
    'sans-serif',
  ];

  /// Cross-platform monospace fallback stack including crisp Windows DirectWrite
  /// coding fonts (`Cascadia Mono`, `Consolas`) + CJK (`Microsoft YaHei`) so
  /// `'monospace'` never degrades to jagged bitmap `SimSun` / `Courier New` on Windows.
  static const List<String> monospaceFontFallback = <String>[
    'Cascadia Mono',
    'Consolas',
    'Menlo',
    'Monaco',
    'Liberation Mono',
    'Sarasa Mono SC',
    'Noto Sans Mono CJK SC',
    'Microsoft YaHei',
    'Microsoft YaHei UI',
    'PingFang SC',
    'Segoe UI Emoji',
    'Segoe UI Symbol',
    'monospace',
  ];

  static TargetPlatform resolveEffectivePlatform([
    TargetPlatform? platformOverride,
  ]) {
    if (platformOverride != null) return platformOverride;
    if (!kIsWeb && debugDefaultTargetPlatformOverride == null) {
      if (Platform.isWindows) return TargetPlatform.windows;
      if (Platform.isMacOS) return TargetPlatform.macOS;
      if (Platform.isLinux) return TargetPlatform.linux;
      if (Platform.isIOS) return TargetPlatform.iOS;
      if (Platform.isAndroid) return TargetPlatform.android;
    }
    return defaultTargetPlatform;
  }

  static String get monospaceFontFamily {
    return switch (resolveEffectivePlatform()) {
      TargetPlatform.windows => 'Consolas',
      TargetPlatform.macOS || TargetPlatform.iOS => 'Menlo',
      _ => 'monospace',
    };
  }

  static ThemeData buildTheme([
    String? themeId,
    bool tvMode = false,
    TargetPlatform? platformOverride,
  ]) {
    if (themeId != null) {
      _currentPalette = paletteById(themeId);
    }
    isTvMode = tvMode;
    final p = _currentPalette;
    final isLight = p.brightness == Brightness.light;
    final targetPlatform = resolveEffectivePlatform(platformOverride);
    final isWindows = targetPlatform == TargetPlatform.windows;
    final String? primaryFontFamily = isWindows
        ? (_windowsBundledFontLoaded
            ? windowsBundledFontFamily
            : windowsPrimaryFontFamily)
        : null;
    final List<String> fontFallback = switch (targetPlatform) {
      TargetPlatform.windows => windowsFontFamilyFallback,
      TargetPlatform.macOS || TargetPlatform.iOS => appleFontFamilyFallback,
      _ => linuxAndroidFontFamilyFallback,
    };

    final colorScheme = isLight
        ? ColorScheme.light(
            primary: p.accent,
            secondary: p.accent,
            surface: p.bgElevated,
            error: p.danger,
            onPrimary: Colors.white,
            onSecondary: Colors.white,
            onSurface: p.textPrimary,
            onError: Colors.white,
          )
        : ColorScheme.dark(
            primary: p.accent,
            secondary: p.accent,
            surface: p.bgElevated,
            error: p.danger,
            onPrimary: Colors.white,
            onSecondary: Colors.white,
            onSurface: p.textPrimary,
            onError: Colors.white,
          );

    TextStyle crispUiStyle(
      TextStyle? base, {
      Color? fallbackColor,
    }) {
      final src = base ?? const TextStyle();
      return src.copyWith(
        fontFamily: primaryFontFamily ?? src.fontFamily,
        fontFamilyFallback: fontFallback,
        locale: cjkShapingLocale,
        // Eliminate Material 3's fractional letterSpacing (0.1 / 0.25 / 0.4 / 0.5)
        // on Windows so CJK glyph X-advances stay aligned to integer pixel boundaries.
        letterSpacing: isWindows ? 0.0 : src.letterSpacing,
        color: src.color ?? fallbackColor,
      );
    }

    TextTheme buildCrispTextTheme(TextTheme base, {Color? defaultColor}) {
      return TextTheme(
        displayLarge: crispUiStyle(base.displayLarge, fallbackColor: defaultColor),
        displayMedium: crispUiStyle(base.displayMedium, fallbackColor: defaultColor),
        displaySmall: crispUiStyle(base.displaySmall, fallbackColor: defaultColor),
        headlineLarge: crispUiStyle(base.headlineLarge, fallbackColor: defaultColor),
        headlineMedium: crispUiStyle(base.headlineMedium, fallbackColor: defaultColor),
        headlineSmall: crispUiStyle(base.headlineSmall, fallbackColor: defaultColor),
        titleLarge: crispUiStyle(base.titleLarge, fallbackColor: defaultColor),
        titleMedium: crispUiStyle(base.titleMedium, fallbackColor: defaultColor),
        titleSmall: crispUiStyle(base.titleSmall, fallbackColor: defaultColor),
        bodyLarge: crispUiStyle(base.bodyLarge, fallbackColor: defaultColor),
        bodyMedium: crispUiStyle(base.bodyMedium, fallbackColor: defaultColor),
        bodySmall: crispUiStyle(
          base.bodySmall,
          fallbackColor: defaultColor ?? p.textSecondary,
        ),
        labelLarge: crispUiStyle(base.labelLarge, fallbackColor: defaultColor),
        labelMedium: crispUiStyle(base.labelMedium, fallbackColor: defaultColor),
        labelSmall: crispUiStyle(
          base.labelSmall,
          fallbackColor: defaultColor ?? p.textSecondary,
        ),
      );
    }

    final typography = Typography.material2021(
      platform: targetPlatform,
      colorScheme: colorScheme,
    );
    final rawTextTheme = isLight ? typography.black : typography.white;
    final crispTextTheme = buildCrispTextTheme(
      rawTextTheme,
      defaultColor: p.textPrimary,
    );
    final crispPrimaryTextTheme = buildCrispTextTheme(
      typography.white,
      defaultColor: Colors.white,
    );
    final buttonTextStyle = crispUiStyle(
      const TextStyle(
        fontSize: 12.5,
        height: 1.2,
        fontWeight: FontWeight.w600,
      ),
    );

    return ThemeData(
      useMaterial3: true,
      fontFamily: primaryFontFamily,
      fontFamilyFallback: fontFallback,
      typography: typography,
      textTheme: crispTextTheme,
      primaryTextTheme: crispPrimaryTextTheme,
      visualDensity: VisualDensity.compact,
      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
      brightness: p.brightness,
      scaffoldBackgroundColor: p.bgPrimary,
      colorScheme: colorScheme,
      dividerColor: p.borderSubtle,
      focusColor: tvMode
          ? const Color(0x38FFE066)
          : p.accent.withValues(alpha: 0.36),
      splashFactory: NoSplash.splashFactory,
      highlightColor: Colors.transparent,
      pageTransitionsTheme: const PageTransitionsTheme(
        builders: {
          TargetPlatform.iOS: CupertinoPageTransitionsBuilder(),
          TargetPlatform.android: CupertinoPageTransitionsBuilder(),
          TargetPlatform.macOS: CupertinoPageTransitionsBuilder(),
        },
      ),
      appBarTheme: AppBarTheme(
        backgroundColor: p.bgElevated,
        foregroundColor: p.textPrimary,
        elevation: 0,
        scrolledUnderElevation: 0,
        centerTitle: false,
        titleTextStyle: crispUiStyle(
          TextStyle(
            color: p.textPrimary,
            fontSize: 16,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
      cardTheme: CardThemeData(
        color: p.bgCard,
        elevation: 0,
        margin: EdgeInsets.zero,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(6),
          side: BorderSide(color: p.borderSubtle, width: 1),
        ),
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: p.bgElevated,
        elevation: 8,
        titleTextStyle: crispUiStyle(
          TextStyle(
            color: p.textPrimary,
            fontSize: 16,
            fontWeight: FontWeight.w600,
          ),
        ),
        contentTextStyle: crispUiStyle(
          TextStyle(
            color: p.textSecondary,
            fontSize: 13.5,
          ),
        ),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(8),
          side: BorderSide(color: p.borderStrong, width: 1),
        ),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: p.bgInput,
        isDense: true,
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 12,
          vertical: 10,
        ),
        hintStyle: crispUiStyle(TextStyle(color: p.textMuted, fontSize: 13)),
        labelStyle: crispUiStyle(
          TextStyle(color: p.textSecondary, fontSize: 13),
        ),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(6),
          borderSide: BorderSide(color: p.borderSubtle, width: 1.2),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(6),
          borderSide: BorderSide(color: p.borderSubtle, width: 1.2),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(6),
          borderSide: BorderSide(
            color: tvMode ? const Color(0xFFFFE066) : p.accent,
            width: tvMode ? 2.2 : 1.2,
          ),
        ),
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: ButtonStyle(
          visualDensity: VisualDensity.compact,
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          minimumSize: WidgetStateProperty.all(const Size(44, 34)),
          backgroundColor: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.disabled)) {
              return p.bgHover;
            }
            if (states.contains(WidgetState.focused)) {
              return tvMode
                  ? Color.lerp(p.accentHover, const Color(0xFF1F2937), 0.16)!
                  : p.accentHover;
            }
            if (states.contains(WidgetState.hovered)) {
              return p.accentHover;
            }
            return p.accent;
          }),
          foregroundColor: WidgetStateProperty.all(Colors.white),
          elevation: WidgetStateProperty.all(0),
          shadowColor: WidgetStateProperty.all(Colors.transparent),
          padding: WidgetStateProperty.all(
            const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          ),
          side: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.focused)) {
              return BorderSide(
                color: tvMode ? tvFocusBorderColor : Colors.white,
                width: tvMode ? 2.2 : 1.5,
              );
            }
            return BorderSide(
              color: Colors.transparent,
              width: tvMode ? 2.2 : 1.2,
            );
          }),
          shape: WidgetStateProperty.all(
            RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(6),
            ),
          ),
          textStyle: WidgetStateProperty.all(buttonTextStyle),
        ),
      ),
      elevatedButtonTheme: ElevatedButtonThemeData(
        style: ButtonStyle(
          visualDensity: VisualDensity.compact,
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          minimumSize: WidgetStateProperty.all(const Size(44, 34)),
          backgroundColor: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.disabled)) {
              return p.bgHover;
            }
            if (states.contains(WidgetState.focused)) {
              return p.accent.withValues(alpha: tvMode ? 0.42 : 0.34);
            }
            if (states.contains(WidgetState.hovered)) {
              return p.bgHover;
            }
            return p.bgCard;
          }),
          foregroundColor: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.focused)) {
              return Colors.white;
            }
            return p.textPrimary;
          }),
          elevation: WidgetStateProperty.all(0),
          shadowColor: WidgetStateProperty.all(Colors.transparent),
          side: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.focused)) {
              return BorderSide(
                color: tvMode ? tvFocusBorderColor : Colors.white,
                width: tvMode ? 2.2 : 1.5,
              );
            }
            return BorderSide(color: p.borderStrong, width: 1.2);
          }),
          padding: WidgetStateProperty.all(
            const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          ),
          shape: WidgetStateProperty.all(
            RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(6),
            ),
          ),
          textStyle: WidgetStateProperty.all(buttonTextStyle),
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: ButtonStyle(
          visualDensity: VisualDensity.compact,
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          minimumSize: WidgetStateProperty.all(const Size(44, 34)),
          backgroundColor: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.focused)) {
              return p.accent.withValues(alpha: tvMode ? 0.40 : 0.34);
            }
            if (states.contains(WidgetState.hovered)) {
              return p.bgHover;
            }
            return Colors.transparent;
          }),
          foregroundColor: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.focused)) {
              return Colors.white;
            }
            return p.textPrimary;
          }),
          elevation: WidgetStateProperty.all(0),
          shadowColor: WidgetStateProperty.all(Colors.transparent),
          side: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.focused)) {
              return BorderSide(
                color: tvMode ? tvFocusBorderColor : Colors.white,
                width: tvMode ? 2.2 : 1.5,
              );
            }
            return BorderSide(color: p.borderStrong, width: 1.2);
          }),
          padding: WidgetStateProperty.all(
            const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          ),
          shape: WidgetStateProperty.all(
            RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(6),
            ),
          ),
          textStyle: WidgetStateProperty.all(buttonTextStyle),
        ),
      ),
      textButtonTheme: TextButtonThemeData(
        style: ButtonStyle(
          visualDensity: VisualDensity.compact,
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          minimumSize: WidgetStateProperty.all(const Size(40, 32)),
          backgroundColor: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.focused)) {
              return p.accent.withValues(alpha: tvMode ? 0.40 : 0.34);
            }
            if (states.contains(WidgetState.hovered)) {
              return p.bgHover;
            }
            return Colors.transparent;
          }),
          foregroundColor: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.focused)) {
              return Colors.white;
            }
            return p.textSecondary;
          }),
          side: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.focused)) {
              return BorderSide(
                color: tvMode ? tvFocusBorderColor : Colors.white,
                width: tvMode ? 2.2 : 1.5,
              );
            }
            return const BorderSide(color: Colors.transparent, width: 1.2);
          }),
          padding: WidgetStateProperty.all(
            const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
          ),
          shape: WidgetStateProperty.all(
            RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(6),
            ),
          ),
          textStyle: WidgetStateProperty.all(buttonTextStyle),
        ),
      ),
      chipTheme: ChipThemeData(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        backgroundColor: p.bgCard,
        selectedColor: p.accent,
        showCheckmark: false,
        checkmarkColor: Colors.white,
        color: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.focused)) {
            return states.contains(WidgetState.selected)
                ? Color.lerp(p.accentHover, const Color(0xFF1F2937), 0.16)!
                : p.accent.withValues(alpha: tvMode ? 0.42 : 0.36);
          }
          if (states.contains(WidgetState.selected)) {
            return p.accent;
          }
          return p.bgCard;
        }),
        side: WidgetStateBorderSide.resolveWith((states) {
          if (states.contains(WidgetState.focused)) {
            return BorderSide(
              color: tvFocusBorderColor,
              width: tvMode ? 2.2 : 1.5,
            );
          }
          if (states.contains(WidgetState.selected)) {
            return BorderSide(color: p.accent, width: 1.2);
          }
          return BorderSide(color: p.borderSubtle, width: 1.2);
        }),
        labelStyle: crispUiStyle(
          TextStyle(
            fontSize: 12,
            height: 1.2,
            fontWeight: FontWeight.w600,
            color: p.textPrimary,
          ),
        ),
        secondaryLabelStyle: crispUiStyle(
          const TextStyle(
            fontSize: 12,
            height: 1.2,
            fontWeight: FontWeight.w600,
            color: Colors.white,
          ),
        ),
      ),
      listTileTheme: ListTileThemeData(
        selectedTileColor: p.accent.withValues(alpha: 0.18),
        titleTextStyle: crispUiStyle(
          TextStyle(
            fontSize: 14,
            fontWeight: FontWeight.w500,
            color: p.textPrimary,
          ),
        ),
        subtitleTextStyle: crispUiStyle(
          TextStyle(
            fontSize: 12,
            color: p.textSecondary,
          ),
        ),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(8),
        ),
      ),
      popupMenuTheme: PopupMenuThemeData(
        color: p.bgElevated,
        textStyle: crispUiStyle(
          TextStyle(color: p.textPrimary, fontSize: 13),
        ),
      ),
      tooltipTheme: TooltipThemeData(
        textStyle: crispUiStyle(
          const TextStyle(color: Colors.white, fontSize: 12),
        ),
      ),
      switchTheme: SwitchThemeData(
        overlayColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.focused)) {
            return const Color(0x55FFE066);
          }
          return null;
        }),
      ),
      checkboxTheme: CheckboxThemeData(
        overlayColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.focused)) {
            return const Color(0x55FFE066);
          }
          return null;
        }),
      ),
      iconButtonTheme: IconButtonThemeData(
        style: ButtonStyle(
          backgroundColor: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.focused)) {
              return p.accent.withValues(alpha: tvMode ? 0.44 : 0.38);
            }
            if (states.contains(WidgetState.hovered)) {
              return p.bgHover;
            }
            return Colors.transparent;
          }),
          foregroundColor: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.focused)) {
              return Colors.white;
            }
            return p.textPrimary;
          }),
          side: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.focused)) {
              return BorderSide(
                color: tvMode ? tvFocusBorderColor : Colors.white,
                width: tvMode ? 2.2 : 1.5,
              );
            }
            return const BorderSide(color: Colors.transparent, width: 1.2);
          }),
          shape: WidgetStateProperty.all(
            RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(8),
            ),
          ),
        ),
      ),
      snackBarTheme: SnackBarThemeData(
        backgroundColor: p.bgCard,
        contentTextStyle: crispUiStyle(
          TextStyle(color: p.textPrimary, fontSize: 13),
        ),
        behavior: SnackBarBehavior.floating,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(6),
          side: BorderSide(color: p.borderStrong),
        ),
      ),
    );
  }
}

extension TvFocusableButtonStyleExt on ButtonStyle {
  /// Preserves this [ButtonStyle]'s unfocused [side] while guaranteeing a
  /// high-contrast `#FFE066` gold focus border when focused via TV remote or keyboard.
  ButtonStyle withTvFocusBorder() {
    final baseSide = side;
    return copyWith(
      side: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.focused)) {
          return BorderSide(
            color: VideoPlatformTheme.isTvMode
                ? VideoPlatformTheme.tvFocusBorderColor
                : VideoPlatformTheme.accent,
            width: VideoPlatformTheme.isTvMode ? 2.2 : 1.5,
          );
        }
        return baseSide?.resolve(states);
      }),
    );
  }
}
