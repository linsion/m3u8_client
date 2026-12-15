import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:m3u8_client/models/models.dart';
import 'package:m3u8_client/services/api_client.dart';
import 'package:m3u8_client/services/tv_platform_service.dart';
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
      TelegramScreen.resetSessionCacheForTest();
      addTearDown(TelegramScreen.resetSessionCacheForTest);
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

  testWidgets(
    'TelegramScreen lists non-speaking group members from invites, [服务消息] joins, tg://user mentions, and unnamed user peers',
    (tester) async {
      TelegramScreen.resetSessionCacheForTest();
      addTearDown(TelegramScreen.resetSessionCacheForTest);
      tester.view.physicalSize = const Size(1280, 820);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      SharedPreferences.setMockInitialValues({});
      final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final fakeApi = _FakeSilentMembersAndMuteApi(nowSec: nowSec);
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
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 80));
      }

      // Open the group member drawer via header "成员 (...)" chip
      await tester.tap(find.textContaining('成员 (').first);
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 80));
      }

      // Non-speaking members from outgoing invite ("👤 我 邀请了 沉默小李、潜水老王 加入群组"),
      // generic "[服务消息]" join (`sender: '静默新人'`), and WelcomeBot `tg://user?id=88809` mention (`被艾特静默君`)
      expect(find.text('沉默小李'), findsOneWidget);
      expect(find.text('潜水老王'), findsOneWidget);
      expect(find.text('静默新人'), findsOneWidget);
      expect(find.text('被艾特静默君'), findsOneWidget);
      expect(find.text('未发言'), findsWidgets);
    },
  );

  testWidgets(
    'Muted and ignored Telegram groups preserve mute state across SSE updates and never show blue unread badges',
    (tester) async {
      TelegramScreen.resetSessionCacheForTest();
      addTearDown(TelegramScreen.resetSessionCacheForTest);
      tester.view.physicalSize = const Size(1280, 820);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      SharedPreferences.setMockInitialValues({});
      final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final fakeApi = _FakeSilentMembersAndMuteApi(nowSec: nowSec);
      final state = AppState(customApi: fakeApi);
      addTearDown(state.dispose);

      // Verify TelegramChat.fromJson recognizes mute_until, notify_settings, folder_id=1, and ignored flags
      expect(
        TelegramChat.fromJson({
          'peer': ':channel:9101',
          'title': 'MuteUntil群',
          'mute_until': nowSec + 86400,
        }).muted,
        isTrue,
      );
      expect(
        TelegramChat.fromJson({
          'peer': 'channel:9102',
          'title': 'NotifySettings群',
          'notify_settings': {'mute_until': 2147483647},
        }).muted,
        isTrue,
      );
      expect(
        TelegramChat.fromJson({
          'peer': 'channel:9103',
          'title': '归档群',
          'folder_id': 1,
        }).muted,
        isTrue,
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: VideoPlatformTheme.buildTheme(),
          home: Scaffold(
            body: TelegramScreen(appState: state),
          ),
        ),
      );
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 80));
      }

      // Send an SSE newMessage event WITHOUT notificationMuted=true on an already muted group:
      // it MUST NOT clobber the group's muted state back to unmuted!
      state.telegramNotifications.injectSseEventForTesting(
        'update',
        jsonEncode({
          'account_id': 'acc_mute_test',
          'peer': ':channel:9902',
          'chat_title': '已忽略水群A',
          'new_message': true,
          'notification_muted': false,
          'message': {
            'id': 305,
            'date': nowSec,
            'sender': '群友',
            'text': '新水贴',
            'outgoing': false,
          },
        }),
      );
      await tester.pump(const Duration(milliseconds: 100));

      expect(
        state.telegramNotifications.isPeerMuted('acc_mute_test', 'channel:9902'),
        isTrue,
      );
      // Both muted groups ('channel:9902' via notify_settings and 'channel:9903' via archived folder=1)
      // must render muted gray badges, never bright blue (0xFF3E99EE)!
      final row9902 = find.byKey(
        const ValueKey('tg_chat_row_acc_mute_test_channel:9902'),
      );
      final row9903 = find.byKey(
        const ValueKey('tg_chat_row_acc_mute_test_channel:9903'),
      );
      expect(row9902, findsOneWidget);
      expect(row9903, findsOneWidget);

      bool hasBlueUnreadPill(Finder rowFinder) {
        final containers = tester.widgetList<Container>(
          find.descendant(of: rowFinder, matching: find.byType(Container)),
        );
        for (final c in containers) {
          final dec = c.decoration;
          if (dec is BoxDecoration && dec.color == const Color(0xFF3E99EE)) {
            return true;
          }
        }
        return false;
      }

      expect(hasBlueUnreadPill(row9902), isFalse);
      expect(hasBlueUnreadPill(row9903), isFalse);
    },
  );

  testWidgets(
    'Windows local shell ConPTY mode displays prompt and echoes hardware keystrokes even without active IME connection',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      SharedPreferences.setMockInitialValues({});
      TerminalScreen.debugForceNativeConPtyForTest = true;
      addTearDown(() {
        TerminalScreen.debugForceNativeConPtyForTest = false;
      });

      int startedSessionId = 0;
      final writtenInputs = <String>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(NativeUtilsChannelHub.channel, (call) async {
        if (call.method == 'startLocalPty') {
          final args = Map<String, dynamic>.from(call.arguments as Map);
          startedSessionId = args['sessionId'] as int;
          return <String, dynamic>{
            'ok': true,
            'shell': 'powershell.exe',
          };
        }
        if (call.method == 'writeLocalPty') {
          final args = Map<String, dynamic>.from(call.arguments as Map);
          final sid = args['sessionId'] as int;
          final raw = args['data'] as Uint8List;
          final text = utf8.decode(raw, allowMalformed: true);
          writtenInputs.add(text);
          // Echo back through ConPTY output stream just like Windows PseudoConsole
          unawaited(
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
                .handlePlatformMessage(
              NativeUtilsChannelHub.channel.name,
              const StandardMethodCodec().encodeMethodCall(
                MethodCall('onLocalPtyData', {
                  'sessionId': sid,
                  'data': Uint8List.fromList(utf8.encode(text)),
                }),
              ),
              (_) {},
            ),
          );
          return true;
        }
        if (call.method == 'resizeLocalPty' || call.method == 'closeLocalPty') {
          return true;
        }
        return null;
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(NativeUtilsChannelHub.channel, null);
      });

      final state = AppState(customApi: _FakeServerSftpApi());
      addTearDown(state.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: VideoPlatformTheme.buildTheme(),
          home: Scaffold(
            body: TerminalScreen(appState: state),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('本机系统 Shell').last);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(startedSessionId, greaterThan(0));

      // Deliver initial PowerShell prompt from ConPTY
      await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .handlePlatformMessage(
        NativeUtilsChannelHub.channel.name,
        const StandardMethodCodec().encodeMethodCall(
          MethodCall('onLocalPtyData', {
            'sessionId': startedSessionId,
            'data': Uint8List.fromList(utf8.encode('PS C:\\Users\\Dev> ')),
          }),
        ),
        (_) {},
      );
      await tester.pump();

      // Detach IME connection to simulate Windows focus-token edge case, then press hardware keys 'd', 'i', 'r'
      final termView = tester.widget<TerminalView>(find.byType(TerminalView));
      final viewKey = termView.key as GlobalKey<TerminalViewState>;
      viewKey.currentState?.closeKeyboard();
      expect(viewKey.currentState?.hasInputConnection, isFalse);

      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyD, character: 'd');
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyD);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyI, character: 'i');
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyI);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyR, character: 'r');
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyR);
      await tester.pump();

      expect(writtenInputs.join(), 'dir');
      expect(
        termView.terminal.buffer.getText(),
        contains('PS C:\\Users\\Dev> dir'),
      );

      await tester.tap(find.text('断开'));
      await tester.pump();
    },
  );

  testWidgets(
    'Enabling notifications on a server-muted Telegram conversation overrides server mute & delivers notifications',
    (tester) async {
      TelegramScreen.resetSessionCacheForTest();
      addTearDown(TelegramScreen.resetSessionCacheForTest);
      tester.view.physicalSize = const Size(1280, 820);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      SharedPreferences.setMockInitialValues({});
      final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final fakeApi = _FakeSilentMembersAndMuteApi(nowSec: nowSec);
      final state = AppState(customApi: fakeApi);
      addTearDown(state.dispose);
      await state.telegramNotifications.setSystemNotificationsEnabled(false);

      await tester.pumpWidget(
        MaterialApp(
          theme: VideoPlatformTheme.buildTheme(),
          home: Scaffold(
            body: TelegramScreen(appState: state),
          ),
        ),
      );
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 80));
      }

      final row9902 = find.byKey(
        const ValueKey('tg_chat_row_acc_mute_test_channel:9902'),
      );
      expect(row9902, findsOneWidget);

      bool hasBlueUnreadPill(Finder rowFinder) {
        final containers = tester.widgetList<Container>(
          find.descendant(of: rowFinder, matching: find.byType(Container)),
        );
        for (final c in containers) {
          final dec = c.decoration;
          if (dec is BoxDecoration && dec.color == const Color(0xFF3E99EE)) {
            return true;
          }
        }
        return false;
      }

      // Initially muted on server -> gray unread badge
      expect(hasBlueUnreadPill(row9902), isFalse);

      // Right-click row9902 and click "开启此会话新消息通知"
      await tester.tap(row9902, buttons: kSecondaryMouseButton);
      await tester.pumpAndSettle();
      expect(find.text('开启此会话新消息通知'), findsOneWidget);
      await tester.tap(find.text('开启此会话新消息通知'));
      await tester.pumpAndSettle();

      expect(
        state.telegramNotifications.isPeerLocallyUnmuted(
          'acc_mute_test',
          'channel:9902',
        ),
        isTrue,
      );
      expect(
        state.telegramNotifications.isPeerMuted(
          'acc_mute_test',
          'channel:9902',
        ),
        isFalse,
      );
      // Unread badge immediately switches from gray to active blue!
      expect(hasBlueUnreadPill(row9902), isTrue);

      // Deliver a new SSE message for channel:9902 that STILL carries server `notification_muted: true` and `silent: true`:
      // because the user enabled notifications for this conversation, it MUST notify and MUST NOT re-mute!
      state.telegramNotifications.injectSseEventForTesting(
        'update',
        jsonEncode({
          'account_id': 'acc_mute_test',
          'peer': 'channel:9902',
          'chat_title': '已忽略水群A',
          'new_message': true,
          'notification_muted': true,
          'message': {
            'id': 309,
            'date': nowSec,
            'sender': '频道推送',
            'text': '开启此会话通知后的新消息',
            'outgoing': false,
            'silent': true,
          },
        }),
      );
      await tester.pump(const Duration(milliseconds: 120));

      expect(
        state.telegramNotifications.pendingNotifications.any(
          (n) =>
              TelegramChat.normalizePeerIdentifier(n.peer) == 'channel:9902' &&
              n.preview.contains('开启此会话通知后的新消息'),
        ),
        isTrue,
      );
      expect(hasBlueUnreadPill(row9902), isTrue);
    },
  );

  testWidgets(
    'Subscribed Telegram channels mis-tagged with user/TDLib peers are recognized as channels and can be unsubscribed',
    (tester) async {
      // 1. Unit checks on TelegramChat & TelegramGroupParticipant canonical peer repair
      final misTaggedChannel = TelegramChat.fromJson(const {
        'peer': 'user:2616447968',
        'title': '4K蓝光订阅频道',
        'kind': '频道',
        'broadcast': true,
        'read_only': true,
      });
      expect(misTaggedChannel.peer, 'channel:2616447968');
      expect(misTaggedChannel.effectivePeer, 'channel:2616447968');
      expect(misTaggedChannel.conversationActionType, 'leave');
      expect(misTaggedChannel.conversationActionLabel, '退出频道');

      final readOnlyChannelWithUserPeer = TelegramChat.fromJson(const {
        'peer': 'user:77889900',
        'title': '只读资讯频道',
        'read_only': true,
      });
      expect(readOnlyChannelWithUserPeer.effectivePeer, 'channel:77889900');
      expect(readOnlyChannelWithUserPeer.conversationActionType, 'leave');
      expect(readOnlyChannelWithUserPeer.conversationActionLabel, '退出频道');

      final tdlibChannel = TelegramChat.fromJson(const {
        'peer': '-100192837465',
        'title': 'TDLib频道',
        'broadcast': true,
      });
      expect(tdlibChannel.peer, 'channel:192837465');
      expect(tdlibChannel.conversationActionType, 'leave');
      expect(tdlibChannel.conversationActionLabel, '退出频道');

      final channelParticipant = TelegramGroupParticipant.fromJson(const {
        'id': 2616447968,
        'title': '4K蓝光订阅频道',
        'type': 'channel',
        'broadcast': true,
      });
      expect(channelParticipant.peer, 'channel:2616447968');

      // 2. End-to-end UI unsubscribe test in TelegramScreen
      TelegramScreen.resetSessionCacheForTest();
      addTearDown(TelegramScreen.resetSessionCacheForTest);
      tester.view.physicalSize = const Size(1280, 820);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      SharedPreferences.setMockInitialValues({});
      final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final fakeApi = _FakeSilentMembersAndMuteApi(nowSec: nowSec);
      final state = AppState(customApi: fakeApi);
      addTearDown(state.dispose);

      // Even if user:998877 was registered earlier, registering channel:998877 purges user:998877
      state.registerTelegramChatTitle('acc_mute_test', 'user:998877', '误标好友的订阅频道');
      state.registerTelegramChatTitle('acc_mute_test', 'channel:998877', '误标好友的订阅频道');
      expect(
        state.resolveTelegramUserPeerByTitle('acc_mute_test', '误标好友的订阅频道'),
        isEmpty,
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: VideoPlatformTheme.buildTheme(),
          home: Scaffold(
            body: TelegramScreen(appState: state),
          ),
        ),
      );
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 80));
      }

      final channelRow = find.byKey(
        const ValueKey('tg_chat_row_acc_mute_test_channel:998877'),
      );
      expect(channelRow, findsOneWidget);

      // Right-click the channel row -> must show "退出频道" (never "删除好友")
      await tester.tap(channelRow, buttons: kSecondaryMouseButton);
      await tester.pumpAndSettle();
      expect(find.text('删除好友'), findsNothing);
      expect(find.text('退出频道'), findsOneWidget);

      await tester.tap(find.text('退出频道'));
      await tester.pumpAndSettle();
      expect(find.text('确认退出频道'), findsOneWidget);

      await tester.tap(find.text('确认退出频道'));
      await tester.pumpAndSettle();

      expect(fakeApi.lastConversationActionPeer, 'channel:998877');
      expect(fakeApi.lastConversationActionType, 'leave');
      expect(channelRow, findsNothing);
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
  Future<void> setActiveTelegramAccount(String accountId) async {}

  @override
  Future<void> markTelegramChatRead({
    required String accountId,
    required String peer,
    int maxId = 0,
  }) async {}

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

class _FakeSilentMembersAndMuteApi extends ApiClient {
  _FakeSilentMembersAndMuteApi({required this.nowSec})
      : super(const ServerConfig());

  final int nowSec;
  String lastConversationActionPeer = '';
  String lastConversationActionType = '';

  @override
  Future<void> performTelegramConversationAction({
    required String accountId,
    required String peer,
    required String action,
  }) async {
    lastConversationActionPeer = peer;
    lastConversationActionType = action;
  }

  @override
  Future<({String activeId, List<TelegramAccount> accounts})>
      fetchTelegramAccounts() async {
    return (
      activeId: 'acc_mute_test',
      accounts: const [
        TelegramAccount(
          id: 'acc_mute_test',
          name: '测试主号',
          username: 'tester_main',
          userId: '88800',
        ),
      ],
    );
  }

  @override
  Future<TelegramAuthStatus> fetchTelegramStatus([String? accountId]) async {
    return const TelegramAuthStatus(configured: true, authorized: true);
  }

  @override
  Future<void> setActiveTelegramAccount(String accountId) async {}

  @override
  Future<void> markTelegramChatRead({
    required String accountId,
    required String peer,
    int maxId = 0,
  }) async {}

  @override
  Future<({List<TelegramGroupParticipant> members, int totalCount})>
      fetchTelegramGroupMembers({
    required String accountId,
    required String peer,
    int limit = 200,
    int offset = 0,
  }) async {
    return (members: const <TelegramGroupParticipant>[], totalCount: 0);
  }

  @override
  Future<List<TelegramFolder>> fetchTelegramFolders([String? accountId]) async {
    return const [
      TelegramFolder(key: '0', title: '全部会话'),
      TelegramFolder(key: '1', title: '已归档'),
    ];
  }

  @override
  Future<({List<TelegramChat> chats, String nextCursor})> fetchTelegramChats({
    required String accountId,
    String folder = '0',
    String cursor = '',
    int limit = 50,
  }) async {
    if (folder == '1') {
      return (
        chats: [
          TelegramChat.fromJson({
            'peer': 'channel:9903',
            'title': '已归档忽略群B',
            'kind': '超级群',
            'date': nowSec - 20,
            'unread': 15,
            'top_message_id': 401,
          }),
        ],
        nextCursor: '',
      );
    }
    return (
      chats: [
        TelegramChat(
          peer: 'channel:9901',
          title: '项目核心群',
          kind: '超级群',
          date: nowSec - 2,
          unread: 0,
          topMessageId: 205,
        ),
        TelegramChat.fromJson({
          'peer': 'channel:9902',
          'title': '已忽略水群A',
          'kind': '超级群',
          'date': nowSec - 10,
          'unread': 8,
          'top_message_id': 304,
          'notify_settings': {'mute_until': 2147483647},
        }),
        TelegramChat.fromJson({
          'peer': 'channel:9903',
          'title': '已归档忽略群B',
          'kind': '超级群',
          'date': nowSec - 20,
          'unread': 15,
          'top_message_id': 401,
        }),
        TelegramChat.fromJson({
          'peer': 'user:998877',
          'title': '误标好友的订阅频道',
          'kind': '频道',
          'broadcast': true,
          'read_only': true,
          'date': nowSec - 30,
          'unread': 2,
          'top_message_id': 501,
        }),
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
    if (peer == 'channel:9901') {
      return (
        messages: [
          TelegramMessage(
            id: 201,
            date: nowSec - 300,
            sender: '测试主号',
            text: '👤 测试主号 邀请了 沉默小李、潜水老王 加入群组',
            outgoing: true,
          ),
          TelegramMessage(
            id: 202,
            date: nowSec - 240,
            sender: '静默新人',
            text: '[服务消息]',
            outgoing: false,
          ),
          TelegramMessage(
            id: 203,
            date: nowSec - 180,
            sender: '欢迎机器人',
            text: '欢迎 被艾特静默君 加入本群！',
            outgoing: false,
            textLinks: const [
              TelegramTextLink(
                offset: 3,
                length: 6,
                url: 'tg://user?id=88809',
              ),
            ],
          ),
          TelegramMessage(
            id: 204,
            date: nowSec - 60,
            sender: '测试主号',
            text: '大家都在群里了',
            outgoing: true,
          ),
        ],
        nextOffset: 0,
      );
    }
    return (messages: const <TelegramMessage>[], nextOffset: 0);
  }
}
