import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:m3u8_client/models/wechat_models.dart';
import 'package:m3u8_client/state/app_state.dart';
import 'package:m3u8_client/ui/screens/wechat_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('WeChat server-backed models', () {
    test('parses server info and account list items', () {
      final info = WeChatServerInfo.fromJson({
        'backendMode': 'daemon',
        'protocolVersion': 'agent-wechat/4.18.0',
        'daemonAvailable': true,
        'daemonPath': '/opt/m3u8-downloader/wechat-daemon',
        'hubEnabled': false,
      });
      expect(info.backendMode, 'daemon');
      expect(info.daemonAvailable, isTrue);

      final acc = WeChatServerAccount.fromJson({
        'id': 'default',
        'name': '默认微信账号',
        'nickname': '测试号',
      });
      expect(acc.displayName, '测试号');
    });

    test('parses message and room roster payloads', () {
      final msg = WeChatMessage.fromJson({
        'id': 'srv:999',
        'peerId': '12345@chatroom',
        'outgoing': true,
        'text': '收到',
        'kind': 'quote',
        'quoteSender': 'Alice',
        'quoteText': '明天开会',
        'createdAt': 1700000000,
      });
      expect(msg.outgoing, isTrue);
      expect(msg.quoteSender, 'Alice');

      final roster = WeChatRoomRoster.fromJson({
        'roomId': '999@chatroom',
        'version': 7,
        'owner': 'wxid_owner',
        'members': [
          {
            'username': 'wxid_owner',
            'nickname': 'OwnerNick',
            'roomDisplayName': '群主备注',
          },
        ],
      });
      expect(roster.members.first.displayName, '群主备注');
    });
  });

  testWidgets('WeChatScreen renders server-hosted header and hub settings', (
    tester,
  ) async {
    final appState = AppState();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: WeChatScreen(appState: appState)),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('微信客户端'), findsOneWidget);
    expect(find.text('服务端托管微信引擎（agent-wechat 协议）'), findsOneWidget);
    expect(find.text('服务端代理配置：agent-wechat Hub (wx serve)'), findsOneWidget);
  });
}
