import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:m3u8_client/models/models.dart';
import 'package:m3u8_client/services/api_client.dart';
import 'package:m3u8_client/services/terminal_geo_ip_service.dart';
import 'package:m3u8_client/state/app_state.dart';
import 'package:m3u8_client/ui/screens/terminal_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _NoopApi extends ApiClient {
  _NoopApi() : super(const ServerConfig());
}

void main() {
  group('TerminalGeoIpService classification & formatting', () {
    test('classifies loopback, LAN, CGNAT, Fake-IP and public hosts', () {
      expect(
        TerminalGeoIpService.classifyLocalOrPrivateHost('localhost')?.location,
        '本机回环',
      );
      expect(
        TerminalGeoIpService.classifyLocalOrPrivateHost('127.0.0.1')?.location,
        '本机回环',
      );
      expect(
        TerminalGeoIpService.classifyLocalOrPrivateHost('::1')?.location,
        '本机回环',
      );
      expect(
        TerminalGeoIpService.classifyLocalOrPrivateHost('192.168.1.88')
            ?.location,
        '局域网',
      );
      expect(
        TerminalGeoIpService.classifyLocalOrPrivateHost('10.20.30.40')?.location,
        '局域网',
      );
      expect(
        TerminalGeoIpService.classifyLocalOrPrivateHost('172.16.5.4')?.location,
        '局域网',
      );
      expect(
        TerminalGeoIpService.classifyLocalOrPrivateHost('100.64.0.12')?.location,
        '虚拟内网',
      );
      expect(
        TerminalGeoIpService.classifyLocalOrPrivateHost('198.18.0.5')?.location,
        'Fake-IP (代理)',
      );
      expect(
        TerminalGeoIpService.classifyLocalOrPrivateHost('nas.local')?.location,
        '局域网',
      );
      expect(
        TerminalGeoIpService.classifyLocalOrPrivateHost('8.8.8.8'),
        isNull,
      );
      expect(
        TerminalGeoIpService.classifyLocalOrPrivateHost('tokyo.example.com'),
        isNull,
      );
    });

    test('formats location parts without duplication and builds flag emoji', () {
      expect(
        TerminalGeoIpService.formatLocationParts(
          country: '中国',
          region: '香港',
          city: '香港',
        ),
        '中国 · 香港',
      );
      expect(
        TerminalGeoIpService.formatLocationParts(
          country: '日本',
          region: '东京都',
          city: '东京',
        ),
        '日本 · 东京都 · 东京',
      );

      final info = TerminalGeoInfo(
        queryHost: 'tokyo.example.com',
        resolvedIp: '203.0.113.10',
        country: '日本',
        countryCode: 'JP',
        region: '东京都',
        city: '东京',
        isp: 'NTT',
        location: '日本 · 东京',
        fetchedAtMs: DateTime.now().millisecondsSinceEpoch,
      );
      expect(info.flagEmoji, '🇯🇵');
      expect(info.compactLabel, '🇯🇵 日本 · 东京');
      expect(info.tooltipText, contains('解析 IP：203.0.113.10'));
      expect(info.tooltipText, contains('运营商：NTT'));
    });

    test('caches lookup results and respects forceRefresh & DNS options',
        () async {
      SharedPreferences.setMockInitialValues({});
      final svc = TerminalGeoIpService.instance;
      svc.resetCacheForTesting();
      addTearDown(() => svc.customLookupForTesting = null);

      var calls = 0;
      bool? lastUseSystemDns;
      String? lastCustomDns;
      svc.customLookupForTesting = (
        host, {
        required useSystemDns,
        required customDns,
      }) async {
        calls++;
        lastUseSystemDns = useSystemDns;
        lastCustomDns = customDns;
        return TerminalGeoInfo(
          queryHost: host,
          resolvedIp: '203.0.113.20',
          countryCode: 'SG',
          location: '新加坡',
          fetchedAtMs: DateTime.now().millisecondsSinceEpoch,
        );
      };

      final first = await svc.lookup(
        'sg.example.com',
        useSystemDns: false,
        customDns: '223.5.5.5',
      );
      expect(first?.compactLabel, '🇸🇬 新加坡');
      expect(calls, 1);
      expect(lastUseSystemDns, isFalse);
      expect(lastCustomDns, '223.5.5.5');

      // Second lookup hits cache without re-invoking hook
      final second = await svc.lookup(
        'sg.example.com',
        useSystemDns: false,
        customDns: '223.5.5.5',
      );
      expect(second?.location, '新加坡');
      expect(calls, 1);

      // forceRefresh bypasses cache
      await svc.lookup(
        'sg.example.com',
        useSystemDns: false,
        customDns: '223.5.5.5',
        forceRefresh: true,
      );
      expect(calls, 2);
    });
  });

  group('TerminalScreen GeoIP display & search', () {
    setUp(() {
      TerminalGeoIpService.instance.resetCacheForTesting();
      TerminalGeoIpService.instance.customLookupForTesting = (
        host, {
        required useSystemDns,
        required customDns,
      }) async {
        if (host == 'tokyo.example.com') {
          return TerminalGeoInfo(
            queryHost: host,
            resolvedIp: '203.0.113.88',
            country: '日本',
            countryCode: 'JP',
            city: '东京',
            isp: 'IIJ',
            location: '日本 · 东京',
            fetchedAtMs: DateTime.now().millisecondsSinceEpoch,
          );
        }
        return null;
      };
    });

    tearDown(() {
      TerminalGeoIpService.instance.customLookupForTesting = null;
    });

    testWidgets(
      'displays location badges in welcome list and filters by location in host manager',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        SharedPreferences.setMockInitialValues({
          'm3u8_terminal_ssh_hosts_v1': jsonEncode([
            const TerminalHostProfile(
              id: 'ssh_jp',
              name: '东京节点',
              kind: TerminalHostKind.ssh2,
              host: 'tokyo.example.com',
            ).toJson(),
            const TerminalHostProfile(
              id: 'ssh_lan',
              name: '内网开发机',
              kind: TerminalHostKind.ssh2,
              host: '192.168.1.55',
            ).toJson(),
          ]),
        });

        final state = AppState(customApi: _NoopApi());
        addTearDown(state.dispose);

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: TerminalScreen(appState: state),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Welcome card displays local, GeoIP, and (after scrolling) LAN badges
        expect(find.text('本机'), findsWidgets);
        expect(find.text('🇯🇵 日本 · 东京'), findsWidgets);
        await tester.drag(find.byType(ListView).first, const Offset(0, -300));
        await tester.pumpAndSettle();
        expect(find.text('局域网'), findsWidgets);

        // Open host manager and search by location keyword "东京"
        await tester.tap(find.text('管理终端 (2)'));
        await tester.pumpAndSettle();

        final dialog = find.byType(AlertDialog);
        await tester.enterText(
          find.descendant(of: dialog, matching: find.byType(TextField)),
          '日本',
        );
        await tester.pumpAndSettle();

        expect(
          find.descendant(of: dialog, matching: find.text('东京节点')),
          findsOneWidget,
        );
        expect(
          find.descendant(of: dialog, matching: find.text('内网开发机')),
          findsNothing,
        );

        // Edit host and verify inline GeoIP preview button
        await tester.tap(
          find.descendant(of: dialog, matching: find.text('编辑')),
        );
        await tester.pumpAndSettle();

        expect(find.textContaining('203.0.113.88'), findsOneWidget);
        expect(find.textContaining('IIJ'), findsOneWidget);
      },
    );
  });
}
