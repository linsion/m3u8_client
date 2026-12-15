import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:m3u8_client/services/app_update_service.dart';
import 'package:m3u8_client/state/app_state.dart';
import 'package:m3u8_client/ui/screens/settings_screen.dart';
import 'package:m3u8_client/ui/theme.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  group('AppUpdateService Version Comparison & SHA256SUMS Parsing', () {
    test('normalizes and compares semantic versions accurately', () {
      expect(AppUpdateService.normalizeVersion('v1.5.0+2070'), '1.5.0');
      expect(AppUpdateService.normalizeVersion('V1.6.2-beta.1+99'), '1.6.2-beta.1');

      expect(AppUpdateService.compareVersions('1.5.1', '1.5.0'), greaterThan(0));
      expect(AppUpdateService.compareVersions('v1.10.0', 'v1.5.9'), greaterThan(0));
      expect(AppUpdateService.compareVersions('1.5.0+2070', '1.5.0+1000'), 0);
      expect(AppUpdateService.compareVersions('1.5.1', '1.5.1-beta.2'), greaterThan(0));
      expect(
        AppUpdateService.compareVersions('1.5.1-beta.2', '1.5.1-beta.1'),
        greaterThan(0),
      );
      expect(AppUpdateService.compareVersions('1.4.9', '1.5.0'), lessThan(0));
    });

    test('parses SHA256SUMS.txt standard and binary-asterisk lines', () {
      const sample = '''
# Release checksums
a3f5c8e1d9b0246813579bdf02468ace13579bdf02468ace13579bdf02468ace  LiuguangVideo-macOS-universal-v1.6.0.zip
b4e6d9f2e0c1357924680ce013579bdf24680ce013579bdf24680ce013579bdf *dist/LiuguangVideo-Windows-x64-v1.6.0.zip
''';
      final parsed = AppUpdateService.parseSha256Sums(sample);
      expect(
        parsed['LiuguangVideo-macOS-universal-v1.6.0.zip'],
        'a3f5c8e1d9b0246813579bdf02468ace13579bdf02468ace13579bdf02468ace',
      );
      expect(
        parsed['LiuguangVideo-Windows-x64-v1.6.0.zip'],
        'b4e6d9f2e0c1357924680ce013579bdf24680ce013579bdf24680ce013579bdf',
      );
    });
  });

  group('AppUpdateService Cross-Platform Asset Selection', () {
    final assets = AppUpdateService.buildDeterministicAssetsForTag('v1.6.0');

    test('matches exact ABI on Android and AndroidTV fallback when ABI absent', () {
      final arm64Pick = AppUpdateService.selectBestAssetForPlatform(
        assets: assets,
        platform: AppUpdateTargetPlatform.android,
        androidAbis: const ['arm64-v8a', 'armeabi-v7a'],
      );
      expect(
        arm64Pick.primary?.name,
        'LiuguangVideo-Android-arm64-v8a-v1.6.0.apk',
      );
      expect(arm64Pick.sha256Sums?.name, 'SHA256SUMS.txt');

      final tvFallbackPick = AppUpdateService.selectBestAssetForPlatform(
        assets: assets,
        platform: AppUpdateTargetPlatform.androidTv,
        androidAbis: const ['mips64'],
      );
      expect(
        tvFallbackPick.primary?.name,
        'LiuguangVideo-AndroidTV-Universal-v1.6.0.apk',
      );
    });

    test('matches macOS .zip with .dmg fallback, Windows .zip, Linux .tar.gz, and iOS .ipa', () {
      final macPick = AppUpdateService.selectBestAssetForPlatform(
        assets: assets,
        platform: AppUpdateTargetPlatform.macos,
      );
      expect(macPick.primary?.name, 'LiuguangVideo-macOS-universal-v1.6.0.zip');
      expect(macPick.fallbackDmg?.name, 'LiuguangVideo-macOS-universal-v1.6.0.dmg');

      final winPick = AppUpdateService.selectBestAssetForPlatform(
        assets: assets,
        platform: AppUpdateTargetPlatform.windows,
      );
      expect(winPick.primary?.name, 'LiuguangVideo-Windows-x64-v1.6.0.zip');

      final linuxPick = AppUpdateService.selectBestAssetForPlatform(
        assets: assets,
        platform: AppUpdateTargetPlatform.linux,
      );
      expect(linuxPick.primary?.name, 'LiuguangVideo-Linux-x64-v1.6.0.tar.gz');

      final iosPick = AppUpdateService.selectBestAssetForPlatform(
        assets: assets,
        platform: AppUpdateTargetPlatform.ios,
      );
      expect(iosPick.primary?.name, 'LiuguangVideo-iOS-v1.6.0-unsigned.ipa');
    });
  });

  group('AppUpdateService End-to-End Check, Redirect Fallback & SHA-256 Download', () {
    test('falls back to /releases/latest 302 redirect when GitHub REST API is 403 rate-limited', () async {
      final updater = AppUpdateService(
        overrideCurrentVersion: '1.5.0',
        overridePlatform: AppUpdateTargetPlatform.windows,
        customTextFetcher: (uri, {bool followRedirects = true, Map<String, String>? headers}) async {
          if (uri.host == 'api.github.com') {
            return (
              statusCode: 403,
              body: '{"message":"API rate limit exceeded"}',
              headers: <String, String>{},
            );
          }
          if (uri.toString().endsWith('/releases/latest')) {
            return (
              statusCode: 302,
              body: '',
              headers: <String, String>{
                'location': 'https://github.com/linsion/m3u8_client/releases/tag/v1.6.2',
              },
            );
          }
          return (statusCode: 404, body: '', headers: <String, String>{});
        },
      );

      final found = await updater.checkForUpdates(manual: true);
      expect(found, isNotNull);
      expect(found!.version, '1.6.2');
      expect(
        found.matchedAsset?.name,
        'LiuguangVideo-Windows-x64-v1.6.2.zip',
      );
      expect(updater.hasUpdate, isTrue);
      expect(updater.status, AppUpdateStatus.updateAvailable);
    });

    test('streams download, verifies valid SHA-256, rejects tampered payload, and invokes installer', () async {
      final tempDir = Directory.systemTemp.createTempSync('liuguang_upd_test_');
      addTearDown(() {
        if (tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
      });

      final goodPayload = utf8.encode('MOCK_BINARY_PACKAGE_PAYLOAD_V1_6_0_VALID');
      final goodHash = sha256.convert(goodPayload).toString();
      var serveTamperedBytes = false;
      const pkgName = 'LiuguangVideo-Linux-x64-v1.6.0.tar.gz';

      String? installedFilePath;
      AppUpdateTargetPlatform? installedPlatform;

      final updater = AppUpdateService(
        overrideCurrentVersion: '1.5.0',
        overridePlatform: AppUpdateTargetPlatform.linux,
        tempDirProvider: () async => tempDir,
        customInstaller: (filePath, release, platform) async {
          installedFilePath = filePath;
          installedPlatform = platform;
          return true;
        },
        customStreamFetcher: (uri) async {
          final bytes = serveTamperedBytes
              ? utf8.encode('TAMPERED_CORRUPT_BINARY_PAYLOAD')
              : goodPayload;
          return (
            statusCode: 200,
            contentLength: bytes.length,
            stream: Stream<List<int>>.fromIterable(<List<int>>[
              bytes.sublist(0, 12),
              bytes.sublist(12),
            ]),
          );
        },
        customTextFetcher: (uri, {bool followRedirects = true, Map<String, String>? headers}) async {
          if (uri.toString().contains('api.github.com')) {
            final mockRelease = {
              'tag_name': 'v1.6.0',
              'name': '流光视频 v1.6.0',
              'body': '- 全平台自动更新功能上线\n- 支持 SHA-256 安全完整性校验',
              'published_at': '2026-12-15T08:00:00Z',
              'html_url': 'https://github.com/linsion/m3u8_client/releases/tag/v1.6.0',
              'assets': [
                {
                  'name': pkgName,
                  'browser_download_url':
                      'https://github.com/linsion/m3u8_client/releases/download/v1.6.0/$pkgName',
                  'size': goodPayload.length,
                },
                {
                  'name': 'SHA256SUMS.txt',
                  'browser_download_url':
                      'https://github.com/linsion/m3u8_client/releases/download/v1.6.0/SHA256SUMS.txt',
                  'size': 96,
                },
              ],
            };
            return (
              statusCode: 200,
              body: jsonEncode(mockRelease),
              headers: <String, String>{},
            );
          }
          if (uri.toString().endsWith('/SHA256SUMS.txt')) {
            return (
              statusCode: 200,
              body: '$goodHash  $pkgName\n',
              headers: <String, String>{},
            );
          }
          return (statusCode: 404, body: '', headers: <String, String>{});
        },
      );

      final rel = await updater.checkForUpdates(manual: true);
      expect(rel, isNotNull);
      expect(rel!.expectedSha256, goodHash);

      // 1. Test tampered payload rejection
      serveTamperedBytes = true;
      final badPath = await updater.downloadLatestUpdate();
      expect(badPath, isNull);
      expect(updater.status, AppUpdateStatus.error);
      expect(updater.errorMessage, contains('SHA-256'));

      // 2. Test valid payload download + SHA-256 pass + customInstaller invocation
      serveTamperedBytes = false;
      final ok = await updater.downloadAndInstall();
      expect(ok, isTrue);
      expect(updater.sha256Verified, isTrue);
      expect(installedPlatform, AppUpdateTargetPlatform.linux);
      expect(installedFilePath, isNotNull);
      expect(File(installedFilePath!).existsSync(), isTrue);
    });
  });

  group('SettingsScreen & AppUpdateDialog Widget Flow', () {
    testWidgets('discovers update from SettingsScreen, displays changelog dialog, and supports skip version', (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 820));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final widgetTempDir = Directory.systemTemp.createTempSync('liuguang_widget_upd_');
      addTearDown(() {
        if (widgetTempDir.existsSync()) {
          widgetTempDir.deleteSync(recursive: true);
        }
      });

      final appState = AppState();
      final updater = AppUpdateService(
        overrideCurrentVersion: '1.5.0',
        overridePlatform: AppUpdateTargetPlatform.macos,
        tempDirProvider: () async => widgetTempDir,
        customTextFetcher: (uri, {bool followRedirects = true, Map<String, String>? headers}) async {
          return (
            statusCode: 200,
            body: jsonEncode({
              'tag_name': 'v1.6.0',
              'name': '流光视频 v1.6.0 正式版',
              'body': '1. 新增全平台一键自动更新与原位重启\n2. 优化 TV 端遥控交互',
              'published_at': '2026-12-15T10:00:00Z',
              'assets': [
                {
                  'name': 'LiuguangVideo-macOS-universal-v1.6.0.zip',
                  'browser_download_url':
                      'https://github.com/linsion/m3u8_client/releases/download/v1.6.0/LiuguangVideo-macOS-universal-v1.6.0.zip',
                  'size': 52428800,
                },
              ],
            }),
            headers: <String, String>{},
          );
        },
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: VideoPlatformTheme.buildDarkTheme(),
          home: Scaffold(
            body: SettingsScreen(
              appState: appState,
              updateService: updater,
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 100));

      expect(find.text('软件自动更新与跨平台升级'), findsOneWidget);

      // Tap banner Check Update button
      await tester.tap(
        find.byKey(const ValueKey('settings_banner_check_update_btn')),
      );
      await tester.pumpAndSettle();

      // AppUpdateDialog pops up with v1.6.0 changelog and macOS badge
      expect(find.text('发现新版本 v1.6.0'), findsOneWidget);
      expect(find.text('macOS 桌面端'), findsWidgets);
      expect(find.textContaining('新增全平台一键自动更新与原位重启'), findsOneWidget);
      expect(find.text('立即下载并自动升级'), findsOneWidget);

      // Tap Skip This Version
      await tester.tap(find.text('跳过此版本'));
      await tester.pumpAndSettle();

      expect(updater.skippedVersion, '1.6.0');
      expect(updater.shouldShowBadge, isFalse);
    });

    test('validateApkStructure rejects HTML mirror pages and truncated APKs while accepting signed APKs', () async {
      final tmp = Directory.systemTemp.createTempSync('liuguang_apk_struct_');
      addTearDown(() {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });

      final htmlFile = File('${tmp.path}/mirror_err.apk')
        ..writeAsStringSync('<!DOCTYPE html><html><body>502 Bad Gateway</body></html>' * 40);
      expect(await AppUpdateService.validateApkStructure(htmlFile), isNotNull);

      final truncatedZip = File('${tmp.path}/truncated.apk')
        ..writeAsBytesSync(<int>[0x50, 0x4B, 0x03, 0x04, ...List<int>.filled(2048, 0x41)]);
      expect(await AppUpdateService.validateApkStructure(truncatedZip), isNotNull);

      // Construct minimal valid ZIP + APK Sig Block 42 + Central Directory + EOCD
      final payload = <int>[
        0x50, 0x4B, 0x03, 0x04,
        ...List<int>.filled(1200, 0x00),
        ...'APK Sig Block 42'.codeUnits,
      ];
      final cdOffset = payload.length;
      final cd = <int>[0x50, 0x4B, 0x01, 0x02, ...List<int>.filled(42, 0x00)];
      final eocd = <int>[
        0x50, 0x4B, 0x05, 0x06,
        0, 0, 0, 0, 1, 0, 1, 0,
        cd.length & 0xFF, (cd.length >> 8) & 0xFF, 0, 0,
        cdOffset & 0xFF, (cdOffset >> 8) & 0xFF, (cdOffset >> 16) & 0xFF, (cdOffset >> 24) & 0xFF,
        0, 0,
      ];
      final validApk = File('${tmp.path}/valid_signed.apk')
        ..writeAsBytesSync(<int>[...payload, ...cd, ...eocd]);
      expect(await AppUpdateService.validateApkStructure(validApk), isNull);
    });
  });
}
