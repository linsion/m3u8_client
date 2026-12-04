import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:m3u8_client/models/models.dart';
import 'package:m3u8_client/services/api_client.dart';
import 'package:m3u8_client/state/app_state.dart';
import 'package:m3u8_client/ui/screens/login_screen.dart';
import 'package:m3u8_client/ui/screens/settings_screen.dart';
import 'package:m3u8_client/ui/screens/telegram_screen.dart';
import 'package:m3u8_client/ui/screens/terminal_screen.dart';
import 'package:m3u8_client/ui/theme.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xterm/xterm.dart';

class _FakeServerSftpApi extends ApiClient {
  _FakeServerSftpApi() : super(const ServerConfig());

  final List<String> requestedPaths = [];

  @override
  Future<FileDirectoryListing> fetchFiles({String path = ''}) async {
    requestedPaths.add(path);
    if (path == '' || path == '.') {
      return const FileDirectoryListing(
        path: '',
        parent: '',
        root: '/data/media',
        entries: [
          FileEntry(
            name: 'movies',
            path: 'movies',
            isDir: true,
            isMp4: false,
            size: 0,
            modTime: '2026-12-05 01:00',
            ext: '',
          ),
        ],
      );
    }
    if (path == 'movies') {
      return const FileDirectoryListing(
        path: 'movies',
        parent: '',
        root: '/data/media',
        entries: [
          FileEntry(
            name: 'action',
            path: 'movies/action',
            isDir: true,
            isMp4: false,
            size: 0,
            modTime: '2026-12-05 01:01',
            ext: '',
          ),
          FileEntry(
            name: 'demo.mp4',
            path: 'movies/demo.mp4',
            isDir: false,
            isMp4: true,
            size: 1024,
            modTime: '2026-12-05 01:02',
            ext: '.mp4',
          ),
        ],
      );
    }
    if (path == 'movies/action') {
      return const FileDirectoryListing(
        path: 'movies/action',
        parent: 'movies',
        root: '/data/media',
        entries: [
          FileEntry(
            name: 'clip.mp4',
            path: 'movies/action/clip.mp4',
            isDir: false,
            isMp4: true,
            size: 2048,
            modTime: '2026-12-05 01:03',
            ext: '.mp4',
          ),
        ],
      );
    }
    throw ApiException('Invalid server path: $path');
  }

  @override
  Future<WebSocket> connectTerminalWebSocket() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    unawaited(
      server.first.then((req) async {
        final ws = await WebSocketTransformer.upgrade(req);
        ws.listen((_) {}, onDone: () => server.close(force: true));
      }),
    );
    return WebSocket.connect('ws://127.0.0.1:${server.port}');
  }
}

void main() {
  testWidgets('the login badge uses the installed package version', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    PackageInfo.setMockInitialValues(
      appName: '流光视频',
      packageName: 'com.linsion.m3u8Client',
      version: '9.8.7',
      buildNumber: '654',
      buildSignature: '',
    );
    final state = AppState();
    addTearDown(state.dispose);
    await tester.runAsync(state.initialize);

    await tester.pumpWidget(MaterialApp(home: LoginScreen(appState: state)));
    expect(find.text('v9.8.7'), findsOneWidget);
    expect(state.appFullVersion, 'v9.8.7 (Build 654)');
  });

  testWidgets(
    'mobile SettingsScreen shows concise short version without build suffix or overflow',
    (tester) async {
      tester.view.physicalSize = const Size(360, 780);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      SharedPreferences.setMockInitialValues({});
      PackageInfo.setMockInitialValues(
        appName: '流光视频',
        packageName: 'com.linsion.m3u8Client',
        version: '1.4.3+4002063-arm64',
        buildNumber: '4002063',
        buildSignature: '',
      );
      final state = AppState();
      addTearDown(state.dispose);
      await tester.runAsync(state.initialize);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SettingsScreen(
              appState: state,
              previousTabLabel: '媒体库',
              onBackToPrevious: () {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(state.appShortVersion, 'v1.4.3');
      expect(find.text('v1.4.3'), findsOneWidget);
      expect(find.textContaining('Build 4002063'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Streamer server terminal SFTP navigates into subdirectories and back up via up-arrow button',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      SharedPreferences.setMockInitialValues({});
      final fakeApi = _FakeServerSftpApi();
      final state = AppState(customApi: fakeApi);
      addTearDown(state.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: TerminalScreen(appState: state),
          ),
        ),
      );
      await tester.pump();

      await tester.runAsync(() async {
        await tester.tap(find.text('连接「流光服务端终端」'));
        await Future<void>.delayed(const Duration(milliseconds: 120));
      });
      await tester.pumpAndSettle();

      // Root directory lists 'movies'
      expect(find.text('movies'), findsOneWidget);

      // Enter 'movies' directory
      await tester.tap(find.text('movies'));
      await tester.pumpAndSettle();
      expect(find.text('action'), findsOneWidget);
      expect(find.text('demo.mp4'), findsOneWidget);

      // Enter nested 'action' directory
      await tester.tap(find.text('action'));
      await tester.pumpAndSettle();
      expect(find.text('clip.mp4'), findsOneWidget);

      // Click up-arrow once -> returns to 'movies'
      await tester.tap(find.byTooltip('返回上级目录 (..)'));
      await tester.pumpAndSettle();
      expect(find.text('demo.mp4'), findsOneWidget);

      // Click up-arrow again -> returns to server root ('') without throwing Invalid server path: /
      await tester.tap(find.byTooltip('返回上级目录 (..)'));
      await tester.pumpAndSettle();
      expect(find.text('movies'), findsOneWidget);
      expect(fakeApi.requestedPaths.contains('/'), isFalse);

      await tester.runAsync(() async {
        await tester.tap(find.text('断开'));
        await Future<void>.delayed(const Duration(milliseconds: 100));
      });
      await tester.pump();
    },
  );

  testWidgets(
    'Local system shell connects with interactive PTY and responds to terminal user input',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      SharedPreferences.setMockInitialValues({});
      final state = AppState(customApi: _FakeServerSftpApi());
      addTearDown(state.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: TerminalScreen(appState: state),
          ),
        ),
      );
      await tester.pump();

      await tester.runAsync(() async {
        await tester.tap(find.text('本机系统 Shell'));
        await Future<void>.delayed(const Duration(milliseconds: 450));
      });
      await tester.pump();

      final termView = tester.widget<TerminalView>(find.byType(TerminalView));
      expect(termView.focusNode?.hasFocus, isTrue);

      await tester.runAsync(() async {
        termView.terminal.textInput('echo LOCAL_SHELL_OK_7788\r');
        for (var i = 0; i < 20; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 100));
          final text = termView.terminal.buffer.getText();
          if (text.contains('LOCAL_SHELL_OK_7788')) break;
        }
      });
      await tester.pump();

      expect(
        termView.terminal.buffer.getText(),
        contains('LOCAL_SHELL_OK_7788'),
      );

      // Disconnect cleanly before disposal
      await tester.runAsync(() async {
        await tester.tap(find.text('断开'));
        await Future<void>.delayed(const Duration(milliseconds: 100));
      });
      await tester.pump();
    },
  );

  testWidgets(
    'TelegramScreen group member count eliminates leavers, emoji pin duplicates, self double-counting, and respects official totalCount',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      SharedPreferences.setMockInitialValues({});
      final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final fakeApi = _FakeGroupMemberApi(nowSec: nowSec);
      final state = AppState(customApi: fakeApi);
      addTearDown(state.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: VideoPlatformTheme.buildTheme(),
          home: Scaffold(
            body: TelegramScreen(appState: state),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 80));
      await tester.pump(const Duration(milliseconds: 80));

      // Group 1 ('channel:8801', no server /members endpoint):
      // Active members should be exactly 3: 阿杰, 林夕, and current user ('林总' / '默认账号' merged into 1)!
      // Must NOT count:
      //  - '路人甲' (spoke earlier then "👋 路人甲 退出了群组")
      //  - '📌 阿杰' (duplicate from "📌 阿杰 置顶了一条消息")
      //  - '影视交流群' (anonymous group title post)
      //  - duplicate self ('默认账号' + '林总')
      expect(find.text('成员 (3)'), findsOneWidget);
      expect(find.textContaining('3 位成员'), findsWidgets);

      // Switch to Group 2 ('channel:8802') where server provides authoritative totalCount = 528 (with 2 returned page items + 1 historical leaver in messages)
      await tester.tap(find.text('千人超级群'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 80));
      await tester.pump(const Duration(milliseconds: 80));

      expect(find.text('成员 (528)'), findsOneWidget);
      expect(find.textContaining('528 位成员'), findsWidgets);
    },
  );
}

class _FakeGroupMemberApi extends ApiClient {
  _FakeGroupMemberApi({required this.nowSec}) : super(const ServerConfig());

  final int nowSec;

  @override
  Future<({String activeId, List<TelegramAccount> accounts})>
      fetchTelegramAccounts() async {
    return (
      activeId: 'acc_test_grp',
      accounts: const [
        TelegramAccount(
          id: 'acc_test_grp',
          name: '默认账号',
          username: 'lin_boss',
          userId: '777001',
        ),
      ],
    );
  }

  @override
  Future<TelegramAuthStatus> fetchTelegramStatus([String? accountId]) async {
    return const TelegramAuthStatus(configured: true, authorized: true);
  }

  @override
  Future<List<TelegramFolder>> fetchTelegramFolders([String? accountId]) async {
    return const [TelegramFolder(key: '0', title: '全部会话')];
  }

  @override
  Future<({List<TelegramChat> chats, String nextCursor})> fetchTelegramChats({
    required String accountId,
    String folder = '0',
    String cursor = '',
    int limit = 50,
  }) async {
    return (
      chats: [
        TelegramChat(
          peer: 'channel:8801',
          title: '影视交流群',
          kind: '超级群',
          date: nowSec - 5,
          topMessageId: 10,
        ),
        TelegramChat(
          peer: 'channel:8802',
          title: '千人超级群',
          kind: '超级群',
          date: nowSec - 10,
          topMessageId: 20,
          memberCount: 528,
        ),
      ],
      nextCursor: '',
    );
  }

  @override
  Future<({List<TelegramMessage> messages, int nextOffset})>
      fetchTelegramMessages({
    required String accountId,
    required String peer,
    int offsetId = 0,
    int limit = 50,
    bool markRead = false,
  }) async {
    if (peer == 'channel:8801') {
      return (
        messages: [
          TelegramMessage(
            id: 1,
            date: nowSec - 500,
            sender: '路人甲',
            text: '我先水一句',
            outgoing: false,
          ),
          TelegramMessage(
            id: 2,
            date: nowSec - 400,
            sender: '',
            text: '👋 路人甲 退出了群组',
            outgoing: false,
          ),
          TelegramMessage(
            id: 3,
            date: nowSec - 300,
            sender: '阿杰',
            text: '大家好',
            outgoing: false,
          ),
          TelegramMessage(
            id: 4,
            date: nowSec - 250,
            sender: '',
            text: '📌 阿杰 置顶了一条消息',
            outgoing: false,
          ),
          TelegramMessage(
            id: 5,
            date: nowSec - 200,
            sender: '影视交流群',
            text: '群公告：文明发言',
            outgoing: false,
          ),
          TelegramMessage(
            id: 6,
            date: nowSec - 150,
            sender: '林总',
            text: '欢迎大家',
            outgoing: true,
          ),
          TelegramMessage(
            id: 7,
            date: nowSec - 100,
            sender: '林夕',
            text: '收到！',
            outgoing: false,
            replyToId: 6,
            replyToSender: '林总',
          ),
        ],
        nextOffset: 0,
      );
    }
    return (
      messages: [
        TelegramMessage(
          id: 20,
          date: nowSec - 50,
          sender: '旧成员已退群',
          text: '以前发过的消息',
          outgoing: false,
        ),
      ],
      nextOffset: 0,
    );
  }

  @override
  Future<({List<TelegramGroupParticipant> members, int totalCount})>
      fetchTelegramGroupMembers({
    required String accountId,
    required String peer,
    int limit = 200,
    int offset = 0,
  }) async {
    if (peer == 'channel:8802') {
      return (
        members: const [
          TelegramGroupParticipant(
            peer: 'user:777001',
            name: '林总',
            username: 'lin_boss',
            isCreatorOrAdmin: true,
          ),
          TelegramGroupParticipant(
            peer: 'user:777002',
            name: '阿杰',
            isOnline: true,
          ),
        ],
        totalCount: 528,
      );
    }
    return (members: const <TelegramGroupParticipant>[], totalCount: 0);
  }
}
