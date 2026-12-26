import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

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

  group('AppUpdateService High-Speed Parallel Range Racing & Smooth Speed Estimator', () {
    test('UpdateSpeedEstimator eliminates bursty socket speed swings and computes accurate ETA', () {
      final estimator = UpdateSpeedEstimator();
      const baseTime = 1000000;
      estimator.reset(nowMs: baseTime);

      // Simulate extreme bursty network: 512 KB arrives every 500ms, with 0 B on alternate 250ms ticks
      // True average throughput = 1024 KB/s (1,048,576 B/s).
      final sampledSpeeds = <int>[];
      for (var step = 1; step <= 24; step++) {
        final now = baseTime + (step * 250);
        if (step.isEven) {
          estimator.recordBytes(512 * 1024, nowMs: now);
        }
        final bps = estimator.sampleSpeedBytesPerSec(nowMs: now);
        if (step >= 8) {
          // After 2s warm-up, every single 250ms sample (both burst ticks and 0-byte ticks!)
          // must stay tightly around 1.0 MB/s without 0 <-> 2.8 MB/s oscillation.
          sampledSpeeds.add(bps);
        }
      }

      const targetBps = 1024 * 1024;
      for (final s in sampledSpeeds) {
        expect(s, greaterThan((targetBps * 0.88).round()));
        expect(s, lessThan((targetBps * 1.12).round()));
      }

      final minSample = sampledSpeeds.reduce((a, b) => a < b ? a : b);
      final maxSample = sampledSpeeds.reduce((a, b) => a > b ? a : b);
      // Peak-to-trough fluctuation across burst & quiet ticks is < 10%
      expect((maxSample - minSample) / targetBps, lessThan(0.10));

      final eta = estimator.estimateRemainingSeconds(
        downloadedBytes: 10 * 1024 * 1024,
        totalBytes: 20 * 1024 * 1024,
      );
      expect(eta, inInclusiveRange(9, 11));
    });

    test(
      'races candidate mirrors concurrently, rejects HTML error mirror, downloads via 6 parallel HTTP 206 Ranges, recovers from mid-range fault, and verifies SHA-256',
      () async {
        final prevOverrides = HttpOverrides.current;
        HttpOverrides.global = null;
        addTearDown(() {
          HttpOverrides.global = prevOverrides;
        });

        final tempDir =
            Directory.systemTemp.createTempSync('liuguang_parallel_upd_');
        addTearDown(() {
          if (tempDir.existsSync()) {
            tempDir.deleteSync(recursive: true);
          }
        });

        // Build deterministic 768 KB binary archive payload
        const totalSize = 768 * 1024;
        final payload = Uint8List(totalSize);
        payload[0] = 0x50; // 'P'
        payload[1] = 0x4B; // 'K'
        payload[2] = 0x03;
        payload[3] = 0x04;
        for (var i = 4; i < totalSize; i++) {
          payload[i] = (i * 31 + (i >> 8)) & 0xFF;
        }
        final expectedSha = sha256.convert(payload).toString();
        const pkgName = 'LiuguangVideo-macOS-universal-v1.7.0.zip';

        // 1. Slow origin server (1.5s latency per request)
        var originDownloadHits = 0;
        final slowOrigin =
            await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => slowOrigin.close(force: true));
        slowOrigin.listen((req) async {
          originDownloadHits++;
          await Future<void>.delayed(const Duration(milliseconds: 1500));
          try {
            req.response.statusCode = HttpStatus.ok;
            req.response.contentLength = payload.length;
            req.response.add(payload);
            await req.response.close();
          } catch (_) {}
        });

        // 2. Broken HTML gateway mirror (returns HTTP 200 text/html 502 page)
        final brokenMirror =
            await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => brokenMirror.close(force: true));
        brokenMirror.listen((req) async {
          req.response.statusCode = HttpStatus.ok;
          req.response.headers.contentType = ContentType.html;
          req.response.write('<!DOCTYPE html><html><body>502 Bad Gateway</body></html>');
          await req.response.close();
        });

        // 3. Fast CDN mirror supporting HTTP 206 Partial Content + concurrent connections
        var fastMirrorRangeRequests = 0;
        var activeInFlight = 0;
        var peakConcurrentInFlight = 0;
        var injectedTransientDrop = false;

        final fastMirror =
            await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => fastMirror.close(force: true));
        fastMirror.listen((req) async {
          final rangeHdr = req.headers.value(HttpHeaders.rangeHeader) ?? '';
          final m = RegExp(r'bytes=(\d+)-(\d*)').firstMatch(rangeHdr);
          if (m == null) {
            req.response.statusCode = HttpStatus.ok;
            req.response.contentLength = payload.length;
            req.response.add(payload);
            await req.response.close();
            return;
          }

          final start = int.parse(m.group(1)!);
          final endStr = m.group(2) ?? '';
          final end = endStr.isEmpty
              ? payload.length - 1
              : int.parse(endStr).clamp(start, payload.length - 1);

          if (start > 0) {
            fastMirrorRangeRequests++;
          }
          activeInFlight++;
          if (activeInFlight > peakConcurrentInFlight) {
            peakConcurrentInFlight = activeInFlight;
          }

          try {
            // Simulate one mid-segment TCP drop on a non-probe worker range to test retry resilience
            if (start >= 128 * 1024 && !injectedTransientDrop) {
              injectedTransientDrop = true;
              req.response.statusCode = HttpStatus.internalServerError;
              await req.response.close();
              return;
            }

            final slice = Uint8List.sublistView(payload, start, end + 1);
            req.response.statusCode = HttpStatus.partialContent;
            req.response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
            req.response.headers.set(
              HttpHeaders.contentRangeHeader,
              'bytes $start-$end/${payload.length}',
            );
            req.response.contentLength = slice.length;

            // Stream in 2 halves with slight async yield so concurrent workers overlap in flight
            final mid = slice.length ~/ 2;
            req.response.add(Uint8List.sublistView(slice, 0, mid));
            await req.response.flush();
            await Future<void>.delayed(const Duration(milliseconds: 18));
            req.response.add(Uint8List.sublistView(slice, mid));
            await req.response.close();
          } catch (_) {
          } finally {
            activeInFlight--;
          }
        });

        final originAssetUrl =
            'http://127.0.0.1:${slowOrigin.port}/releases/download/v1.7.0/$pkgName';
        final brokenMirrorPrefix =
            'http://127.0.0.1:${brokenMirror.port}/mirror/';
        final fastMirrorPrefix =
            'http://127.0.0.1:${fastMirror.port}/fastcdn/';

        final progressHistory = <double>[];
        final updater = AppUpdateService(
          overrideCurrentVersion: '1.6.0',
          overridePlatform: AppUpdateTargetPlatform.macos,
          tempDirProvider: () async => tempDir,
          customMirrors: <String>[brokenMirrorPrefix, fastMirrorPrefix],
          maxParallelConnections: 6,
          segmentSizeOverride: 64 * 1024, // 64 KB segments -> 11 worker segments after 64 KB probe
          customTextFetcher: (uri, {bool followRedirects = true, Map<String, String>? headers}) async {
            if (uri.toString().contains('api.github.com')) {
              return (
                statusCode: 200,
                body: jsonEncode({
                  'tag_name': 'v1.7.0',
                  'name': '流光视频 v1.7.0',
                  'body': '多线程并发加速更新测试',
                  'assets': [
                    {
                      'name': pkgName,
                      'browser_download_url': originAssetUrl,
                      'size': payload.length,
                    },
                    {
                      'name': 'SHA256SUMS.txt',
                      'browser_download_url':
                          'https://github.com/linsion/m3u8_client/releases/download/v1.7.0/SHA256SUMS.txt',
                      'size': 96,
                    },
                  ],
                }),
                headers: <String, String>{},
              );
            }
            if (uri.toString().endsWith('SHA256SUMS.txt')) {
              return (
                statusCode: 200,
                body: '$expectedSha  $pkgName\n',
                headers: <String, String>{},
              );
            }
            return (statusCode: 404, body: '', headers: <String, String>{});
          },
        );
        addTearDown(updater.dispose);

        updater.addListener(() {
          if (updater.status == AppUpdateStatus.downloading) {
            progressHistory.add(updater.downloadProgress);
          }
        });

        final rel = await updater.checkForUpdates(manual: true);
        expect(rel, isNotNull);
        expect(rel!.expectedSha256, expectedSha);

        final savedPath = await updater.downloadLatestUpdate();
        expect(savedPath, isNotNull);
        expect(updater.status, AppUpdateStatus.readyToInstall);
        expect(updater.sha256Verified, isTrue);
        expect(updater.activeDownloadThreads, 6);
        expect(updater.activeDownloadRouteLabel, contains('镜像加速'));

        // Confirmed multi-connection concurrency & segment retry on transient failure
        expect(fastMirrorRangeRequests, greaterThanOrEqualTo(11));
        expect(peakConcurrentInFlight, greaterThan(1));
        expect(injectedTransientDrop, isTrue);
        // Slow origin was probed at most once and aborted in favor of the fast mirror
        expect(originDownloadHits, lessThanOrEqualTo(1));

        // Progress was strictly monotonic (never jumped backward even on segment retry!)
        for (var i = 1; i < progressHistory.length; i++) {
          expect(progressHistory[i], greaterThanOrEqualTo(progressHistory[i - 1]));
        }

        // Verify byte-for-byte integrity of assembled multi-part file
        final downloadedBytes = File(savedPath!).readAsBytesSync();
        expect(downloadedBytes.length, payload.length);
        expect(sha256.convert(downloadedBytes).toString(), expectedSha);
      },
    );
  });

  group('Windows Self-Updater Script Generation', () {
    test('PowerShell updater escapes paths, waits cleanly without find/timeout, retries copy, preserves backup and relaunches with cwd', () {
      final script = AppUpdateService.buildWindowsPowerShellUpdateScript(
        currentPid: 22800,
        sourceDirPath: r"C:\Users\O'Brien\AppData\Local\Temp\stage_1",
        appDirPath: r"D:\流光视频\App's",
        exePath: r"D:\流光视频\App's\m3u8_client.exe",
        stageDirPath: r"C:\Users\O'Brien\AppData\Local\Temp\stage_1",
        logPath: r"C:\Users\O'Brien\AppData\Local\Temp\last_win_update.log",
        scriptPath: r"C:\Users\O'Brien\AppData\Local\Temp\apply_22800.ps1",
      );

      // Must never contain the legacy hanging `find /I` or broken `set /aTRIES=0` or `timeout /t`
      expect(script, isNot(contains('find /I')));
      expect(script, isNot(contains('set /aTRIES')));
      expect(script, isNot(contains('timeout /t')));

      // Single quotes properly escaped for PowerShell
      expect(script, contains(r"C:\Users\O''Brien\AppData\Local\Temp\stage_1"));
      expect(script, contains(r"D:\流光视频\App''s\m3u8_client.exe"));

      // Uses native Get-Process wait, Stop-Process fallback, retry loop, backup preservation & Start-Process with WorkingDirectory
      expect(script, contains('Get-Process -Id \$oldPid'));
      expect(script, contains('Stop-Process -Id \$oldPid -Force'));
      expect(script, contains(r'data\shared_preferences_backup.json'));
      expect(
        script,
        contains(r'Start-Process -FilePath $launchExe -WorkingDirectory $appDir'),
      );
      expect(script, contains('Copy-Item -LiteralPath'));
    });

    test('Fallback CMD updater fixes set /a typo and avoids find /I and timeout /t', () {
      final cmd = AppUpdateService.buildWindowsFallbackCmdScript(
        currentPid: 22800,
        sourceDirPath: r'C:\Temp\stage',
        appDirPath: r'D:\流光视频',
        exePath: r'D:\流光视频\m3u8_client.exe',
        stageDirPath: r'C:\Temp\stage',
        logPath: r'C:\Temp\last_win_update.log',
      );

      expect(cmd, contains('set /a TRIES=0'));
      expect(cmd, isNot(contains('set /aTRIES=0')));
      expect(cmd, isNot(contains('find /I')));
      expect(cmd, isNot(contains('timeout /t')));
      expect(cmd, contains('findstr.exe'));
      expect(cmd, contains('PING.EXE'));
      expect(cmd, contains('start "" /D "D:\\流光视频" "D:\\流光视频\\m3u8_client.exe"'));
    });
  });
}
