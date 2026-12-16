import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:m3u8_client/models/models.dart';
import 'package:m3u8_client/services/api_client.dart';
import 'package:m3u8_client/state/app_state.dart';
import 'package:m3u8_client/ui/screens/telegram_screen.dart';
import 'package:m3u8_client/ui/theme.dart';
import 'package:m3u8_client/ui/widgets/cloud_music_player.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _BotTestTelegramApiClient extends ApiClient {
  _BotTestTelegramApiClient() : super(const ServerConfig());

  List<TelegramChat> chats = [];
  final Map<String, List<TelegramMessage>> messagesByPeer = {};
  final Map<String, List<TelegramGroupParticipant>> membersByPeer = {};
  final List<String> sentTexts = [];
  final List<({String peer, List<int> ids, bool revoke})> deletedBatches = [];
  final List<({String peer, bool blocked})> blockCalls = [];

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
  Future<ServerSettings> fetchServerSettings() async =>
      ServerSettings(const {});

  @override
  Future<({String activeId, List<TelegramAccount> accounts})>
  fetchTelegramAccounts() async => (
    activeId: 'default',
    accounts: const [
      TelegramAccount(id: 'default', name: '测试账号', username: 'tester'),
    ],
  );

  @override
  Future<TelegramAuthStatus> fetchTelegramStatus([String? accountId]) async =>
      const TelegramAuthStatus(configured: true, authorized: true);

  @override
  Future<List<TelegramFolder>> fetchTelegramFolders([
    String? accountId,
  ]) async => const [TelegramFolder(key: '0', title: '全部会话')];

  @override
  Future<({List<TelegramChat> chats, String nextCursor})> fetchTelegramChats({
    required String accountId,
    String folder = '0',
    String cursor = '',
    int limit = 50,
  }) async => (chats: List<TelegramChat>.of(chats), nextCursor: '');

  @override
  Future<({List<TelegramMessage> messages, int nextOffset})>
  fetchTelegramMessages({
    required String accountId,
    required String peer,
    int offsetId = 0,
    int limit = 50,
    bool markRead = false,
  }) async => (
    messages: List<TelegramMessage>.of(messagesByPeer[peer] ?? const []),
    nextOffset: 0,
  );

  @override
  Future<({List<TelegramGroupParticipant> members, int totalCount})>
  fetchTelegramGroupMembers({
    required String accountId,
    required String peer,
    String query = '',
    int offset = 0,
    int limit = 100,
  }) async {
    final list = membersByPeer[peer] ?? const <TelegramGroupParticipant>[];
    return (members: list, totalCount: list.length);
  }

  @override
  Future<void> deleteTelegramMessages({
    required String accountId,
    required String peer,
    required List<int> messageIds,
    bool revoke = true,
  }) async {
    deletedBatches.add((peer: peer, ids: List<int>.of(messageIds), revoke: revoke));
    messagesByPeer[peer]?.removeWhere((m) => messageIds.contains(m.id));
  }

  @override
  Future<bool> setTelegramBotBlocked({
    required String accountId,
    required String peer,
    required bool blocked,
  }) async {
    blockCalls.add((peer: peer, blocked: blocked));
    return true;
  }

  @override
  Future<TelegramMessage?> sendTelegramTextMessage({
    required String accountId,
    required String peer,
    required String text,
    int replyTo = 0,
  }) async {
    sentTexts.add('$peer|$text');
    final msg = TelegramMessage(
      id: 900 + sentTexts.length,
      date: 1700000900 + sentTexts.length,
      sender: '我',
      text: text,
      outgoing: true,
      replyToId: replyTo,
    );
    messagesByPeer.putIfAbsent(peer, () => []).add(msg);
    return msg;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Android TV Music Exit & Lifecycle Cleanup Tests', () {
    setUp(() {
      SharedPreferences.setMockInitialValues({});
    });

    tearDown(() async {
      CloudMusicController.shared.customPlayUrlForTesting = null;
      CloudMusicController.shared.customEndpointResolver = null;
      await CloudMusicController.shared.stopAndClose(
        clearPersistedQueue: true,
        disposePlayer: true,
      );
    });

    test(
      'stopAllAudioForAppExit stops active music, external audio stoppers, and aborts pending async track open',
      () async {
        final ctrl = CloudMusicController.shared;
        final appState = AppState(customApi: _BotTestTelegramApiClient());
        addTearDown(appState.dispose);
        ctrl.bindAppState(appState);

        var externalStoppedCount = 0;
        void externalStopper() {
          externalStoppedCount++;
        }

        CloudMusicController.registerExternalAudioStopper(externalStopper);
        addTearDown(
          () => CloudMusicController.unregisterExternalAudioStopper(
            externalStopper,
          ),
        );

        final openedUrls = <String>[];
        final slowResolverCompleter =
            Completer<({String url, Map<String, String> headers, String subtitle})>();
        var useSlowResolver = false;

        ctrl.customEndpointResolver = (entry) async {
          if (useSlowResolver) {
            return await slowResolverCompleter.future;
          }
          return (
            url: 'http://127.0.0.1:19999/${entry.name}',
            headers: const <String, String>{},
            subtitle: '测试音源',
          );
        };
        ctrl.customPlayUrlForTesting = (track, url, headers) async {
          openedUrls.add(url);
        };

        const trackA = FileEntry(
          name: 'song_a.flac',
          path: '/music/song_a.flac',
          size: 1024000,
          modTime: '',
          isDir: false,
          isMp4: false,
          ext: '.flac',
        );
        const trackB = FileEntry(
          name: 'song_b.mp3',
          path: '/music/song_b.mp3',
          size: 512000,
          modTime: '',
          isDir: false,
          isMp4: false,
          ext: '.mp3',
        );

        await ctrl.playFromDirectory(
          targetTrack: trackA,
          directoryEntries: const [trackA, trackB],
          mounts: const [],
        );
        expect(ctrl.isPlaying, isTrue);
        expect(openedUrls.length, 1);

        // Start switching to trackB where URL resolution hangs until AFTER app exit!
        externalStoppedCount = 0;
        useSlowResolver = true;
        final pendingSwitch = ctrl.playQueueIndex(1);

        // User exits app on Android TV while trackB is still resolving!
        await CloudMusicController.stopAllAudioForAppExit(appState: appState);
        expect(ctrl.isPlaying, isFalse);
        expect(ctrl.isLoadingTrack, isFalse);
        expect(ctrl.hasActiveSession, isFalse);
        expect(externalStoppedCount, 1);
        // Persisted queue and current track are preserved for next launch
        expect(ctrl.queue.length, 2);

        // Now the slow async URL resolution finishes AFTER exit — must NOT start playing!
        slowResolverCompleter.complete((
          url: 'http://127.0.0.1:19999/song_b.mp3',
          headers: const <String, String>{},
          subtitle: '延迟完成',
        ));
        await pendingSwitch;
        expect(ctrl.isPlaying, isFalse);
        expect(openedUrls.length, 1);

        // User re-opens app and explicitly taps Play -> resumes cleanly!
        useSlowResolver = false;
        await ctrl.playQueueIndex(1);
        expect(ctrl.isPlaying, isTrue);
        expect(openedUrls.length, 2);
      },
    );
  });

  group('Telegram Bot Detection, Message Rendering & Delete/Block Dialog Tests', () {
    test(
      'TelegramChat & TelegramMessage accurately detect bots, suppress unsupported placeholder with buttons, and format bot service previews',
      () {
        final botByUsername = TelegramChat.fromJson({
          'peer': 'user:778899',
          'title': '云盘搜片助手',
          'kind': '私聊',
          'username': 'clouddrive_search_bot',
        });
        expect(botByUsername.isBot, isTrue);
        expect(botByUsername.displayKindLabel, '机器人');
        expect(botByUsername.conversationActionType, 'delete_bot');
        expect(botByUsername.conversationActionLabel, '删除对话');

        final normalHuman = TelegramChat.fromJson({
          'peer': 'user:112233',
          'title': 'John Talbot',
          'kind': '私聊',
          'contact': true,
        });
        expect(normalHuman.isBot, isFalse);
        expect(normalHuman.conversationActionType, 'delete_chat');
        expect(normalHuman.conversationActionLabel, '删除对话');

        final botButtonsMsg = TelegramMessage.fromJson({
          'id': 42,
          'date': 1700000123,
          'sender': 'user:778899',
          'text': '[暂不支持的消息类型]',
          'buttons': [
            [
              {'text': '🎬 热门电影', 'kind': 'callback', 'token': 'aa'},
              {'text': '🔍 搜索资源', 'kind': 'url', 'url': 'https://t.me/testbot'},
            ],
            [
              {'text': '🏠 主菜单', 'kind': 'text', 'token': 'bb'},
            ],
          ],
        });
        expect(botButtonsMsg.cleanBodyTextForBubble, isEmpty);
        expect(botButtonsMsg.isStandaloneUnsupportedCard, isFalse);
        expect(botButtonsMsg.hasInlineButtons, isTrue);
        expect(botButtonsMsg.hasReplyKeyboardButtons, isTrue);
        expect(botButtonsMsg.inlineButtonRows.length, 1);
        expect(botButtonsMsg.replyKeyboardRows.length, 1);

        final botServiceMsg = TelegramMessage.fromJson({
          'id': 43,
          'date': 1700000125,
          'sender': 'user:778899',
          'text': '[服务消息]',
          'action': 'service',
        });
        expect(
          botServiceMsg.resolvedPreviewText(
            isPrivateUserChat: true,
            isBotChat: true,
          ),
          '🤖 机器人服务通知',
        );
      },
    );

    testWidgets(
      'Bot chat upgrades from UsersGetUsers, renders service pill & persistent reply keyboard, and deletes + blocks bot via official dialog',
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        TelegramScreen.resetSessionCacheForTest();
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetDevicePixelRatio);
        await tester.binding.setSurfaceSize(const Size(1360, 860));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final api = _BotTestTelegramApiClient()
          ..chats = const [
            // Backend returns `kind: "私聊"` without `bot: true`, matching m3u8_server!
            TelegramChat(
              peer: 'user:556677',
              title: '流光资源导航',
              kind: '私聊',
              preview: '欢迎使用',
              topMessageId: 103,
            ),
            TelegramChat(
              peer: 'user:998877',
              title: '普通好友小明',
              kind: '私聊',
              contact: true,
              preview: '你好',
              topMessageId: 201,
            ),
          ];

        // `/api/telegram/members?peer=user:556677` returns authoritative `bot: true`
        api.membersByPeer['user:556677'] = const [
          TelegramGroupParticipant(
            peer: 'user:556677',
            name: '流光资源导航',
            username: 'liuguang_helper_bot',
            bot: true,
          ),
        ];
        api.messagesByPeer['user:556677'] = [
          const TelegramMessage(
            id: 101,
            date: 1700000100,
            sender: 'user:556677',
            text: '[服务消息]',
            actionType: 'service',
          ),
          const TelegramMessage(
            id: 102,
            date: 1700000110,
            sender: 'user:556677',
            text: '[暂不支持的消息类型]',
            buttons: [
              [
                TelegramMessageButton(
                  text: '🔥 今日榜单',
                  kind: 'callback',
                  token: 'tok1',
                ),
              ],
              [
                TelegramMessageButton(
                  text: '📺 剧集推荐',
                  kind: 'text',
                  token: 'tok2',
                ),
                TelegramMessageButton(
                  text: '⚙️ 个人中心',
                  kind: 'text',
                  token: 'tok3',
                ),
              ],
            ],
          ),
          const TelegramMessage(
            id: 103,
            date: 1700000120,
            sender: 'user:556677',
            text: '可用指令：/start 重新开始，或发送 /vip 查询套餐',
          ),
        ];
        api.messagesByPeer['user:998877'] = const [
          TelegramMessage(
            id: 201,
            date: 1700000200,
            sender: 'user:998877',
            text: '你好呀',
          ),
        ];

        final appState = AppState(customApi: api);
        addTearDown(appState.dispose);

        await tester.pumpWidget(
          MaterialApp(
            theme: VideoPlatformTheme.buildTheme(),
            home: Scaffold(body: TelegramScreen(appState: appState)),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 120));

        await tester.tap(find.text('流光资源导航').first);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));

        // 1. Bot service message is rendered as `🤖 机器人服务通知` (NOT `未接来电`),
        //    and `[暂不支持的消息类型]` is suppressed because buttons exist!
        expect(find.textContaining('🤖 机器人服务通知'), findsOneWidget);
        expect(find.textContaining('未接来电'), findsNothing);
        expect(find.text('[暂不支持的消息类型]'), findsNothing);
        // Voice call button is hidden on bot chats
        expect(find.byKey(const ValueKey('tg_voice_call_btn')), findsNothing);

        // 2. Persistent bottom Reply Keyboard dock & Bot Commands `菜单` button are rendered!
        expect(
          find.byKey(const ValueKey('tg_reply_keyboard_dock')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('tg_bot_commands_menu_btn')),
          findsOneWidget,
        );
        await tester.tap(find.byKey(const ValueKey('tg_reply_kb_btn_0_0')));
        await tester.pump(const Duration(milliseconds: 200));
        expect(api.sentTexts, contains('user:556677|📺 剧集推荐'));

        // 3. Right-click the bot chat row -> click `屏蔽并停止机器人` -> verify Official Blocked Bot bar & `解除屏蔽并重新启动`!
        final botRowTitle = find.text('流光资源导航').first;
        await tester.tap(botRowTitle, buttons: kSecondaryMouseButton);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));

        expect(find.text('屏蔽并停止机器人'), findsOneWidget);
        await tester.tap(find.text('屏蔽并停止机器人'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));

        expect(
          find.byKey(const ValueKey('tg_blocked_bot_bar')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('tg_unblock_restart_bot_btn')),
          findsOneWidget,
        );
        await tester.tap(
          find.byKey(const ValueKey('tg_unblock_restart_bot_btn')),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));
        expect(
          api.blockCalls.any((c) => c.peer == 'user:556677' && !c.blocked),
          isTrue,
        );
        expect(api.sentTexts, contains('user:556677|/start'));

        // 4. Right-click the bot chat row -> click `删除对话` -> verify Official Telegram dialog!
        await tester.tap(botRowTitle, buttons: kSecondaryMouseButton);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));

        expect(find.text('删除对话'), findsWidgets);
        await tester.tap(find.text('删除对话').last);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));

        // Verify exact Official Telegram modal texts & checked `屏蔽机器人`!
        expect(find.text('Telegram'), findsWidgets);
        expect(find.text('您确定要删除此对话吗？'), findsOneWidget);
        expect(find.text('屏蔽机器人'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('tg_delete_dialog_block_bot_checkbox')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('tg_delete_dialog_confirm_btn')),
          findsOneWidget,
        );

        // Confirm `删除` with `屏蔽机器人` checked!
        await tester.tap(
          find.byKey(const ValueKey('tg_delete_dialog_confirm_btn')),
        );
        await tester.pump(const Duration(milliseconds: 300));
        await tester.pump(const Duration(milliseconds: 300));

        expect(api.deletedBatches, isNotEmpty);
        expect(api.deletedBatches.first.peer, 'user:556677');
        expect(
          api.blockCalls.last.peer == 'user:556677' &&
              api.blockCalls.last.blocked,
          isTrue,
        );
        // Deleted bot chat is removed from the dialog list
        expect(find.text('流光资源导航'), findsNothing);
      },
    );
  });
}
