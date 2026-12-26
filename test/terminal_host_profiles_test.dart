import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:m3u8_client/models/models.dart';
import 'package:m3u8_client/services/api_client.dart';
import 'package:m3u8_client/services/terminal_network_connector.dart';
import 'package:m3u8_client/state/app_state.dart';
import 'package:m3u8_client/ui/screens/terminal_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _NoopApi extends ApiClient {
  _NoopApi() : super(const ServerConfig());
}

void main() {
  group('TerminalHostProfile serialization & summaries', () {
    test('round-trips notes, DNS, and proxy fields', () {
      const original = TerminalHostProfile(
        id: 'ssh_prod_1',
        name: '生产机-东京',
        group: '生产环境',
        kind: TerminalHostKind.ssh2,
        host: 'tokyo.example.com',
        port: 2222,
        username: 'ops',
        authType: 'password',
        password: 's3cr3t!Password',
        initialSftpPath: '/var/log',
        startupCommand: 'cd /srv/app',
        notes: '主站 API 节点，谨慎重启 nginx',
        useSystemDns: false,
        customDns: '223.5.5.5',
        proxyMode: 'socks5',
        proxyHost: '127.0.0.1',
        proxyPort: 7890,
        proxyUsername: 'proxyuser',
        proxyPassword: 'proxypass',
      );

      final json = original.toJson();
      final decoded = TerminalHostProfile.fromJson(json);

      expect(decoded.id, original.id);
      expect(decoded.name, original.name);
      expect(decoded.group, original.group);
      expect(decoded.host, original.host);
      expect(decoded.port, original.port);
      expect(decoded.username, original.username);
      expect(decoded.password, original.password);
      expect(decoded.notes, original.notes);
      expect(decoded.useSystemDns, isFalse);
      expect(decoded.customDns, '223.5.5.5');
      expect(decoded.proxyMode, 'socks5');
      expect(decoded.proxyHost, '127.0.0.1');
      expect(decoded.proxyPort, 7890);
      expect(decoded.proxyUsername, 'proxyuser');
      expect(decoded.proxyPassword, 'proxypass');
      expect(decoded.usesCustomNetwork, isTrue);
      expect(decoded.dnsSummary, 'DNS: 223.5.5.5');
      expect(decoded.proxySummary, 'SOCKS5 127.0.0.1:7890');
    });

    test('loads legacy JSON without new fields using safe defaults', () {
      final legacy = <String, dynamic>{
        'id': 'ssh_legacy',
        'name': '旧版主机',
        'kind': 'ssh2',
        'host': '192.168.1.50',
        'port': 22,
        'username': 'root',
        'password': 'old',
      };
      final parsed = TerminalHostProfile.fromJson(legacy);
      expect(parsed.notes, isEmpty);
      expect(parsed.useSystemDns, isTrue);
      expect(parsed.customDns, isEmpty);
      expect(parsed.proxyMode, 'none');
      expect(parsed.proxyHost, isEmpty);
      expect(parsed.proxyPort, 1080);
      expect(parsed.usesCustomNetwork, isFalse);
      expect(parsed.dnsSummary, '系统 DNS');
      expect(parsed.proxySummary, '直连');
    });

    test('validates custom DNS input formats', () {
      expect(validateCustomDnsInput(''), isNull);
      expect(validateCustomDnsInput('223.5.5.5'), isNull);
      expect(validateCustomDnsInput('1.1.1.1:5353'), isNull);
      expect(validateCustomDnsInput('[::1]:53'), isNull);
      expect(validateCustomDnsInput('https://dns.alidns.com/resolve'), isNull);
      expect(validateCustomDnsInput('not-an-ip'), isNotNull);
      expect(validateCustomDnsInput('223.5.5.5:99999'), isNotNull);
      expect(validateCustomDnsInput('https://'), isNotNull);
    });
  });

  group('TerminalNetworkConnector transport tests', () {
    test('SOCKS5 proxy handshake with user/pass auth preserves SSH banner',
        () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);

      String? capturedAuthUser;
      String? capturedAuthPass;
      String? capturedTargetHost;
      int? capturedTargetPort;

      server.listen((client) async {
        final buf = <int>[];
        var stage = 0;
        final done = Completer<void>();
        client.listen((chunk) {
          buf.addAll(chunk);
          if (stage == 0 && buf.length >= 4) {
            // Expect greeting: 05 02 00 02
            expect(buf.sublist(0, 4), [0x05, 0x02, 0x00, 0x02]);
            buf.clear();
            stage = 1;
            client.add(const [0x05, 0x02]); // choose user/pass
          } else if (stage == 1 && buf.length >= 2) {
            final uLen = buf[1];
            if (buf.length >= 2 + uLen + 1) {
              final pLen = buf[2 + uLen];
              if (buf.length >= 3 + uLen + pLen) {
                capturedAuthUser = utf8.decode(buf.sublist(2, 2 + uLen));
                capturedAuthPass =
                    utf8.decode(buf.sublist(3 + uLen, 3 + uLen + pLen));
                buf.clear();
                stage = 2;
                client.add(const [0x01, 0x00]); // auth success
              }
            }
          } else if (stage == 2 && buf.length >= 5) {
            // Expect CONNECT with domain ATYP=0x03
            expect(buf[0], 0x05);
            expect(buf[1], 0x01);
            expect(buf[3], 0x03);
            final hLen = buf[4];
            if (buf.length >= 5 + hLen + 2) {
              capturedTargetHost = utf8.decode(buf.sublist(5, 5 + hLen));
              capturedTargetPort =
                  (buf[5 + hLen] << 8) | buf[5 + hLen + 1];
              buf.clear();
              stage = 3;
              // Reply success + immediate SSH banner in the exact same packet
              client.add([
                0x05, 0x00, 0x00, 0x01,
                127, 0, 0, 1,
                0x00, 0x16,
                ...ascii.encode('SSH-2.0-MockOpenSSH\r\n'),
              ]);
              if (!done.isCompleted) done.complete();
            }
          }
        });
        await done.future;
      });

      final sshSocket = await TerminalNetworkConnector.connectViaSocks5Proxy(
        proxyHost: '127.0.0.1',
        proxyPort: server.port,
        targetHost: 'remote.ssh.example',
        targetPort: 2222,
        username: 'u1',
        password: 'p2',
      );
      addTearDown(sshSocket.close);

      final firstChunk = await sshSocket.stream.first;
      expect(ascii.decode(firstChunk), 'SSH-2.0-MockOpenSSH\r\n');
      expect(capturedAuthUser, 'u1');
      expect(capturedAuthPass, 'p2');
      expect(capturedTargetHost, 'remote.ssh.example');
      expect(capturedTargetPort, 2222);
    });

    test('HTTP CONNECT proxy with Basic auth preserves SSH banner', () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);

      String? capturedRequest;
      server.listen((client) {
        final buf = <int>[];
        client.listen((chunk) {
          buf.addAll(chunk);
          final text = latin1.decode(buf);
          if (text.contains('\r\n\r\n') && capturedRequest == null) {
            capturedRequest = text;
            // Reply 200 + immediate banner in same TCP write
            client.add(
              latin1.encode(
                'HTTP/1.1 200 Connection Established\r\n\r\nSSH-2.0-HttpProxy\r\n',
              ),
            );
          }
        });
      });

      final sshSocket = await TerminalNetworkConnector.connectViaHttpProxy(
        proxyHost: '127.0.0.1',
        proxyPort: server.port,
        targetHost: 'bastion.internal',
        targetPort: 22,
        username: 'alice',
        password: 'secret',
      );
      addTearDown(sshSocket.close);

      final firstChunk = await sshSocket.stream.first;
      expect(ascii.decode(firstChunk), 'SSH-2.0-HttpProxy\r\n');
      final expectedToken = base64Encode(utf8.encode('alice:secret'));
      expect(capturedRequest, contains('CONNECT bastion.internal:22 HTTP/1.1'));
      expect(
        capturedRequest,
        contains('Proxy-Authorization: Basic $expectedToken'),
      );
    });

    test('Direct UDP DNS query resolves A record cleanly', () async {
      final dnsServer =
          await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(dnsServer.close);

      dnsServer.listen((event) {
        if (event != RawSocketEvent.read) return;
        final dg = dnsServer.receive();
        if (dg == null || dg.data.length < 12) return;
        final req = dg.data;
        // Echo transaction ID, set QR=1, RD=1, RA=1, ANCOUNT=1
        final question = req.sublist(12);
        final resp = Uint8List.fromList([
          req[0], req[1],
          0x81, 0x80,
          0x00, 0x01, // QDCOUNT=1
          0x00, 0x01, // ANCOUNT=1
          0x00, 0x00,
          0x00, 0x00,
          ...question,
          0xC0, 0x0C, // name pointer to offset 12
          0x00, 0x01, // TYPE A
          0x00, 0x01, // CLASS IN
          0x00, 0x00, 0x00, 0x3C, // TTL 60
          0x00, 0x04, // RDLENGTH 4
          203, 0, 113, 42, // TEST-NET-3 IP
        ]);
        dnsServer.send(resp, dg.address, dg.port);
      });

      final ip = await TerminalNetworkConnector.resolveViaUdpDns(
        serverAddress: InternetAddress.loopbackIPv4,
        serverPort: dnsServer.port,
        host: 'demo.example.com',
      );
      expect(ip, '203.0.113.42');
    });
  });

  group('TerminalScreen multi-host saving & manager UI', () {
    testWidgets(
      'displays notes/DNS/proxy badges, manages multiple hosts, clones and persists new profile',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final seeded = [
          const TerminalHostProfile(
            id: 'ssh_a',
            name: '香港入口节点',
            group: '境外节点',
            kind: TerminalHostKind.ssh2,
            host: 'hk.example.com',
            port: 2202,
            username: 'admin',
            password: 'pw1',
            notes: '需要走 DoH 与 SOCKS5',
            useSystemDns: false,
            customDns: '1.1.1.1',
            proxyMode: 'socks5',
            proxyHost: '127.0.0.1',
            proxyPort: 7890,
          ).toJson(),
          const TerminalHostProfile(
            id: 'ssh_b',
            name: '群晖 NAS',
            group: '家庭内网',
            kind: TerminalHostKind.ssh2,
            host: '192.168.1.10',
            port: 22,
            username: 'root',
            password: 'pw2',
            notes: '存储阵列备份机',
          ).toJson(),
        ];

        SharedPreferences.setMockInitialValues({
          'm3u8_terminal_ssh_hosts_v1': jsonEncode(seeded),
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

        // Welcome card shows seeded note & network badges
        expect(find.text('备注：需要走 DoH 与 SOCKS5'), findsOneWidget);
        expect(find.text('DNS: 1.1.1.1'), findsOneWidget);
        expect(find.text('SOCKS5 127.0.0.1:7890'), findsOneWidget);

        // Open host manager dialog
        await tester.tap(find.text('管理终端 (2)'));
        await tester.pumpAndSettle();
        expect(find.text('已保存终端管理 (2)'), findsOneWidget);

        // Search by note text (scope assertions to the manager dialog)
        final dialogFinder = find.byType(AlertDialog);
        await tester.enterText(
          find.descendant(
            of: dialogFinder,
            matching: find.byType(TextField),
          ),
          '备份机',
        );
        await tester.pumpAndSettle();
        expect(
          find.descendant(of: dialogFinder, matching: find.text('群晖 NAS')),
          findsOneWidget,
        );
        expect(
          find.descendant(of: dialogFinder, matching: find.text('香港入口节点')),
          findsNothing,
        );

        // Duplicate filtered host
        await tester.tap(
          find.descendant(of: dialogFinder, matching: find.text('复制')),
        );
        await tester.pumpAndSettle();
        expect(find.text('群晖 NAS (副本)'), findsOneWidget);
        expect(find.text('已保存终端管理 (3)'), findsOneWidget);

        // Add new terminal with custom DNS + HTTP proxy + notes
        await tester.tap(find.text('新增终端'));
        await tester.pumpAndSettle();

        await tester.enterText(
          find.widgetWithText(TextField, '主机名称 (如 阿里云生产服 / 群晖 NAS)'),
          '新加坡跳板机',
        );
        await tester.enterText(
          find.widgetWithText(TextField, '分组标签'),
          '跳板分组',
        );
        await tester.enterText(
          find.widgetWithText(TextField, '主机 IP 或域名'),
          'sg.example.com',
        );
        await tester.enterText(
          find.widgetWithText(TextField, 'SSH 登录密码'),
          'MyPass#99',
        );
        await tester.enterText(
          find.widgetWithText(TextField, '备注信息 (选填)'),
          '中转机到期 2027-01',
        );

        // Turn off "使用系统 DNS"
        await tester.ensureVisible(find.byType(SwitchListTile));
        await tester.tap(find.byType(SwitchListTile));
        await tester.pumpAndSettle();

        await tester.enterText(
          find.widgetWithText(
            TextField,
            '自定义 DNS 服务器 (选填，留空使用内置 DoH)',
          ),
          '223.5.5.5',
        );

        // Select HTTP proxy
        await tester.ensureVisible(find.text('HTTP 代理'));
        await tester.tap(find.text('HTTP 代理'));
        await tester.pumpAndSettle();

        await tester.enterText(
          find.widgetWithText(TextField, '代理地址 / IP'),
          '127.0.0.1',
        );
        await tester.enterText(
          find.widgetWithText(TextField, '代理账号 (选填)'),
          'u',
        );
        await tester.enterText(
          find.widgetWithText(TextField, '代理密码 (选填)'),
          'p',
        );

        await tester.tap(find.text('保存配置'));
        await tester.pumpAndSettle();

        final prefs = await SharedPreferences.getInstance();
        final rawSaved = prefs.getString('m3u8_terminal_ssh_hosts_v1')!;
        final savedList = (jsonDecode(rawSaved) as List)
            .map((e) => TerminalHostProfile.fromJson(
                  Map<String, dynamic>.from(e as Map),
                ))
            .toList();

        expect(savedList.length, 4);
        final sg = savedList.firstWhere((h) => h.name == '新加坡跳板机');
        expect(sg.group, '跳板分组');
        expect(sg.host, 'sg.example.com');
        expect(sg.password, 'MyPass#99');
        expect(sg.notes, '中转机到期 2027-01');
        expect(sg.useSystemDns, isFalse);
        expect(sg.customDns, '223.5.5.5');
        expect(sg.proxyMode, 'http');
        expect(sg.proxyHost, '127.0.0.1');
        expect(sg.proxyPort, 8080);
        expect(sg.proxyUsername, 'u');
        expect(sg.proxyPassword, 'p');
      },
    );
  });
}
