import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:m3u8_client/main.dart';
import 'package:m3u8_client/models/models.dart';
import 'package:m3u8_client/services/api_client.dart';
import 'package:m3u8_client/state/app_state.dart';
import 'package:m3u8_client/ui/theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _MinimalApiClient extends ApiClient {
  _MinimalApiClient() : super(const ServerConfig());

  @override
  Future<bool> verifyConnection() async => true;

  @override
  Future<List<VodSource>> fetchAllVodSources() async => const [];

  @override
  Future<({List<LibraryItem> favorites, List<LibraryItem> history})>
  fetchLibrary() async => (
    favorites: const <LibraryItem>[],
    history: const <LibraryItem>[],
  );

  @override
  Future<List<DownloadTask>> fetchDownloadTasks() async => const [];

  @override
  Future<List<LiveSource>> fetchLiveSources() async => const [];

  @override
  Future<({String activeId, List<TelegramAccount> accounts})>
  fetchTelegramAccounts() async =>
      (activeId: '', accounts: const <TelegramAccount>[]);

  @override
  Future<TelegramAuthStatus> fetchTelegramStatus([String? accountId]) async =>
      const TelegramAuthStatus(configured: false, authorized: false);

  @override
  Future<List<TelegramFolder>> fetchTelegramFolders([
    String? accountId,
  ]) async => const [];

  @override
  Future<ServerSettings> fetchServerSettings() async =>
      ServerSettings(const {});
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'VideoPlatformTheme configures Microsoft YaHei, zh_CN CJK shaping locale, and zero fractional letterSpacing on Windows',
    () {
      final winTheme = VideoPlatformTheme.buildTheme(
        'ocean_dark',
        false,
        TargetPlatform.windows,
      );

      final stylesToCheck = <TextStyle?>[
        winTheme.textTheme.displayMedium,
        winTheme.textTheme.headlineSmall,
        winTheme.textTheme.titleLarge,
        winTheme.textTheme.titleMedium,
        winTheme.textTheme.titleSmall,
        winTheme.textTheme.bodyLarge,
        winTheme.textTheme.bodyMedium,
        winTheme.textTheme.bodySmall,
        winTheme.textTheme.labelLarge,
        winTheme.textTheme.labelMedium,
        winTheme.textTheme.labelSmall,
        winTheme.appBarTheme.titleTextStyle,
        winTheme.dialogTheme.titleTextStyle,
        winTheme.dialogTheme.contentTextStyle,
        winTheme.inputDecorationTheme.hintStyle,
        winTheme.chipTheme.labelStyle,
        winTheme.snackBarTheme.contentTextStyle,
        winTheme.filledButtonTheme.style?.textStyle?.resolve(const {}),
      ];

      for (final style in stylesToCheck) {
        expect(style, isNotNull);
        expect(style!.fontFamily, 'Microsoft YaHei');
        expect(
          style.fontFamilyFallback,
          containsAll(<String>['Microsoft YaHei', 'Microsoft YaHei UI', '微软雅黑']),
        );
        expect(style.locale, const Locale('zh', 'CN'));
        expect(style.letterSpacing, 0.0);
      }
    },
  );

  test(
    'WindowsPixelSnapTextScaler snaps fractional font sizes and fractional Windows DPI scales (100% / 125% / 150% / 175%) to exact integer physical ppem',
    () {
      const sampleSizes = <double>[
        10.5,
        11.0,
        11.5,
        12.0,
        12.5,
        13.0,
        13.5,
        14.0,
        15.5,
        16.5,
        18.0,
      ];
      const windowsDpiScales = <double>[1.0, 1.25, 1.5, 1.75, 2.0];

      for (final dpr in windowsDpiScales) {
        final scaler = WindowsPixelSnapTextScaler(
          baseScaler: TextScaler.noScaling,
          devicePixelRatio: dpr,
        );
        for (final size in sampleSizes) {
          final logicalOut = scaler.scale(size);
          final physicalPpem = logicalOut * dpr;
          expect(
            (physicalPpem - physicalPpem.roundToDouble()).abs(),
            lessThan(1e-9),
            reason:
                'fontSize=$size at Windows DPR=$dpr must hit integer physical ppem, got $physicalPpem',
          );
        }
      }
    },
  );

  testWidgets(
    'M3u8VideoClientApp activates WindowsPixelSnapTextScaler and Microsoft YaHei DefaultTextStyle when running on TargetPlatform.windows at 125% DPI',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      addTearDown(() {
        debugDefaultTargetPlatformOverride = null;
      });

      tester.view.devicePixelRatio = 1.25;
      tester.view.physicalSize = const Size(1600, 1000);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);

      SharedPreferences.setMockInitialValues({'m3u8_tv_mode_v1': false});
      final appState = AppState(customApi: _MinimalApiClient());
      await appState.proxyService.initialize();
      await appState.setTvMode(false);
      await appState.updateServerConfig(
        const ServerConfig(
          baseUrl: 'https://127.0.0.1:59999',
          authMode: AuthMode.none,
        ),
      );
      await appState.telegramNotifications.setSystemNotificationsEnabled(false);
      await appState.telegramNotifications.setSoundEnabled(false);
      await appState.telegramNotifications.setInAppNotificationsEnabled(false);
      addTearDown(appState.dispose);

      await tester.pumpWidget(M3u8VideoClientApp(appState: appState));
      await tester.pump(const Duration(milliseconds: 250));
      expect(tester.takeException(), isNull);

      final ctx = tester.element(find.byType(Text).first);
      final scaler = MediaQuery.textScalerOf(ctx);
      expect(scaler, isA<WindowsPixelSnapTextScaler>());
      // At 125% DPI, 12.5 logical -> 15.625 -> snapped to 16.0 physical px (12.8 logical)
      expect(scaler.scale(12.5) * 1.25, closeTo(16.0, 1e-9));

      final defaultStyle = DefaultTextStyle.of(ctx).style;
      expect(defaultStyle.fontFamily, 'Microsoft YaHei');
      expect(defaultStyle.locale, const Locale('zh', 'CN'));
      expect(defaultStyle.letterSpacing, 0.0);
      expect(VideoPlatformTheme.monospaceFontFamily, 'Consolas');

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 25));
    },
  );

  test(
    'VideoPlatformTheme prefers bundled Noto Sans SC on Windows when dynamically loaded',
    () {
      VideoPlatformTheme.setWindowsBundledFontLoadedForTest(true);
      addTearDown(
        () => VideoPlatformTheme.setWindowsBundledFontLoadedForTest(false),
      );

      final winTheme = VideoPlatformTheme.buildTheme(
        'daylight_clean',
        false,
        TargetPlatform.windows,
      );
      expect(
        winTheme.textTheme.bodyMedium?.fontFamily,
        VideoPlatformTheme.windowsBundledFontFamily,
      );
      expect(
        winTheme.textTheme.bodyMedium?.fontFamilyFallback,
        containsAll(<String>[
          'Noto Sans SC',
          'Microsoft YaHei',
          'Segoe UI Emoji',
          'Segoe UI Symbol',
        ]),
      );
      expect(
        winTheme.textTheme.bodyMedium?.locale,
        const Locale('zh', 'CN'),
      );
      expect(winTheme.textTheme.bodyMedium?.letterSpacing, 0.0);
    },
  );
}
