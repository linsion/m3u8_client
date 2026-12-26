import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:m3u8_client/models/models.dart';
import 'package:m3u8_client/services/api_client.dart';
import 'package:m3u8_client/state/app_state.dart';
import 'package:m3u8_client/ui/screens/telegram_screen.dart';
import 'package:m3u8_client/ui/theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

const String _kTinyPngDataUri =
    'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC';

class _ParityTelegramApiClient extends ApiClient {
  _ParityTelegramApiClient() : super(const ServerConfig());

  List<TelegramChat> chats = [];
  List<TelegramFolder> folders = const [
    TelegramFolder(key: '0', title: '全部会话'),
  ];
  final chatsByFolder = <String, List<TelegramChat>>{};
  final userQueries = <String>[];
  final groupMembersByPeer = <String, List<TelegramGroupParticipant>>{};
  final avatarDownloadUrls = <String>[];
  int failNextAvatarStatus = 0;
  Completer<List<TelegramChat>>? pendingDialogs;
  final pendingMessages = <String, Completer<List<TelegramMessage>>>{};
  final historyRequests = <String>[];
  Completer<List<TelegramChat>>? pendingSearch;
  bool failAdd = false;
  final actions = <String>[];

  @override
  Future<List<TelegramChat>> searchTelegramUsers({
    required String accountId,
    required String query,
  }) async {
    userQueries.add('$accountId|$query');
    if (pendingSearch != null) return pendingSearch!.future;
    return const [
      TelegramChat(peer: 'user:9', title: '小明', username: 'alice_test'),
      TelegramChat(peer: 'user:10', title: '好友', contact: true),
      TelegramChat(peer: 'user:11', title: '助手', bot: true),
    ];
  }

  @override
  Future<void> performTelegramConversationAction({
    required String accountId,
    required String peer,
    required String action,
  }) async {
    actions.add('$accountId|$peer|$action');
    if (failAdd) throw const ApiException('添加被拒绝');
  }

  final Map<String, List<TelegramMessage>> messagesByPeer = {};
  final Map<String, TelegramMessage?> pinnedByPeer = {};
  bool enableServerPins = false;
  final Map<String, List<TelegramMessage>> serverPinnedByPeer = {};
  final List<
      ({
        String peer,
        int messageId,
        bool pinned,
        bool silent,
        bool pmOneside,
      })> pinMessageCalls = [];
  final List<String> unpinAllCalls = [];
  final List<({String peer, bool pinned, String folder})> dialogPinCalls = [];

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
      TelegramAccount(id: 'default', name: '官方体验账号', username: 'tg_official'),
    ],
  );

  @override
  Future<TelegramAuthStatus> fetchTelegramStatus([String? accountId]) async =>
      const TelegramAuthStatus(configured: true, authorized: true);

  @override
  Future<List<TelegramFolder>> fetchTelegramFolders([
    String? accountId,
  ]) async => folders;

  @override
  Future<({List<TelegramChat> chats, String nextCursor})> fetchTelegramChats({
    required String accountId,
    String folder = '0',
    String cursor = '',
    int limit = 50,
  }) async {
    final pending = pendingDialogs;
    final folderChats = chatsByFolder[folder] ?? chats;
    return (
      chats: pending == null ? folderChats : await pending.future,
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
    historyRequests.add(peer);
    final pending = pendingMessages.remove(peer);
    return (
      messages: pending == null
          ? List<TelegramMessage>.of(messagesByPeer[peer] ?? const [])
          : await pending.future,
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
    final members = groupMembersByPeer[peer] ?? const [];
    return (members: members, totalCount: members.length);
  }

  @override
  Future<Uint8List> downloadTelegramBytes(String fullUrl) async {
    avatarDownloadUrls.add(fullUrl);
    if (failNextAvatarStatus > 0) {
      final code = failNextAvatarStatus;
      failNextAvatarStatus = 0;
      throw ApiException('下载失败 (HTTP $code)');
    }
    return Uint8List.fromList(
      base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC',
      ),
    );
  }

  @override
  Future<
      ({
        List<TelegramMessage> messages,
        int totalCount,
        int nextOffset,
        bool supportedByServer,
      })> fetchTelegramPinnedMessages({
    required String accountId,
    required String peer,
    int offsetId = 0,
    int limit = 50,
  }) async {
    if (!enableServerPins) {
      return (
        messages: const <TelegramMessage>[],
        totalCount: 0,
        nextOffset: 0,
        supportedByServer: false,
      );
    }
    final list = List<TelegramMessage>.of(serverPinnedByPeer[peer] ?? const [])
      ..sort((a, b) => a.id.compareTo(b.id));
    return (
      messages: list,
      totalCount: list.length,
      nextOffset: 0,
      supportedByServer: true,
    );
  }

  @override
  Future<
      ({
        TelegramMessage? message,
        TelegramMessage? serviceMessage,
        bool syncedOnServer,
      })> setTelegramMessagePinned({
    required String accountId,
    required String peer,
    required int messageId,
    required bool pinned,
    bool silent = false,
    bool pmOneside = false,
  }) async {
    pinMessageCalls.add((
      peer: peer,
      messageId: messageId,
      pinned: pinned,
      silent: silent,
      pmOneside: pmOneside,
    ));
    if (!enableServerPins) {
      return (message: null, serviceMessage: null, syncedOnServer: false);
    }
    final list = serverPinnedByPeer.putIfAbsent(peer, () => []);
    list.removeWhere((m) => m.id == messageId);
    TelegramMessage? target;
    for (final m in (messagesByPeer[peer] ?? const <TelegramMessage>[])) {
      if (m.id == messageId) {
        target = m.copyWith(pinned: pinned);
        break;
      }
    }
    if (pinned && target != null) {
      list.add(target);
      list.sort((a, b) => a.id.compareTo(b.id));
    }
    return (
      message: target,
      serviceMessage: pinned && !silent
          ? TelegramMessage(
              id: 999,
              date: 1700000900,
              sender: '我',
              text: '📌 置顶了一条消息',
              outgoing: true,
              actionType: 'pin_message',
              replyToId: messageId,
            )
          : null,
      syncedOnServer: true,
    );
  }

  @override
  Future<bool> unpinAllTelegramMessages({
    required String accountId,
    required String peer,
    int topicId = 0,
  }) async {
    unpinAllCalls.add(peer);
    if (!enableServerPins) return false;
    serverPinnedByPeer.remove(peer);
    return true;
  }

  @override
  Future<bool> setTelegramDialogPinned({
    required String accountId,
    required String peer,
    required bool pinned,
    String folder = '0',
  }) async {
    dialogPinCalls.add((peer: peer, pinned: pinned, folder: folder));
    if (!enableServerPins) return false;
    chats = chats
        .map((c) => c.peer == peer ? c.copyWith(pinned: pinned) : c)
        .toList();
    return true;
  }
}

void main() {
  group('Telegram dialog tools', () {
    late _ParityTelegramApiClient api;
    late AppState state;

    Finder row(int id) => find.byKey(ValueKey('tg_chat_row_default_user:$id'));
    double top(WidgetTester tester, int id) => tester.getTopLeft(row(id)).dy;

    Future<void> show(WidgetTester tester, {bool mobile = false}) async {
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = mobile ? const Size(390, 720) : const Size(1360, 900);
      addTearDown(tester.view.reset);
      SharedPreferences.setMockInitialValues({});
      TelegramScreen.resetSessionCacheForTest();
      api = _ParityTelegramApiClient()
        ..chats = const [
          TelegramChat(peer: 'user:1', title: '官方', pinned: true, date: 10),
          TelegramChat(
            peer: 'user:2',
            title: '已读',
            username: 'oldname',
            date: 100,
          ),
          TelegramChat(peer: 'user:3', title: '未读', unread: 2, date: 70),
          TelegramChat(peer: 'user:4', title: '较早', date: 40),
        ];
      state = AppState(customApi: api);
      addTearDown(state.dispose);
      await tester.pumpWidget(
        MaterialApp(
          theme: VideoPlatformTheme.buildTheme(),
          home: Scaffold(body: TelegramScreen(appState: state)),
        ),
      );
      await tester.pumpAndSettle();
    }

    // The same text can be present in a sidebar preview. Assert the bubble.
    Finder inPane(String text) => find.descendant(
      of: find.byWidgetPredicate(
        (widget) => widget is ListView && widget.reverse,
      ),
      matching: find.text(text),
    );

    testWidgets('a late first page cannot replace a clicked local pin', (
      tester,
    ) async {
      await show(tester);
      api.messagesByPeer['user:4'] = const [
        TelegramMessage(id: 4, text: '会话四的正文'),
      ];
      await tester.tap(row(4), buttons: kSecondaryMouseButton);
      await tester.pumpAndSettle();
      await tester.tap(find.text('本机置顶（不限数量）'));
      await tester.pumpAndSettle();
      final pending = api.pendingDialogs = Completer<List<TelegramChat>>();
      final refresh = tester
          .widget<RefreshIndicator>(
            find
                .ancestor(of: row(4), matching: find.byType(RefreshIndicator))
                .first,
          )
          .onRefresh();
      await tester.pump();
      await tester.tap(row(4));
      await tester.pump();
      expect(state.activeTelegramWritableChatTitle, '较早');
      pending.complete(api.chats.take(3).toList());
      await refresh;
      await tester.pumpAndSettle();
      expect(find.text('较早'), findsNWidgets(2));
      expect(inPane('会话四的正文'), findsOneWidget);
      expect(api.historyRequests.last, 'user:4');
    });

    testWidgets('switching back ignores history from the previous visit', (
      tester,
    ) async {
      await show(tester);
      final slow = api.pendingMessages['user:2'] =
          Completer<List<TelegramMessage>>();
      api.messagesByPeer['user:2'] = const [
        TelegramMessage(id: 22, text: '本次历史'),
      ];
      await tester.tap(row(2));
      await tester.pump();
      await tester.tap(row(3));
      await tester.pump();
      await tester.tap(row(2));
      await tester.pumpAndSettle();
      expect(inPane('本次历史'), findsOneWidget);
      slow.complete(const [TelegramMessage(id: 21, text: '上次过期历史')]);
      await tester.pumpAndSettle();
      expect(find.text('上次过期历史'), findsNothing);
      expect(inPane('本次历史'), findsOneWidget);
    });

    testWidgets('a user and channel sharing a number open separate windows', (
      tester,
    ) async {
      await show(tester);
      api.learnedTelegramChatMeta['default|channel:3'] = const TelegramChat(
        peer: 'channel:3',
        title: '另一个频道',
        broadcast: true,
      );
      api.messagesByPeer['user:3'] = const [
        TelegramMessage(id: 7, text: '私聊的正文'),
      ];
      await tester.tap(row(3));
      await tester.pumpAndSettle();
      expect(api.historyRequests.last, 'user:3');
      expect(inPane('私聊的正文'), findsOneWidget);
      state.registerTelegramChatTitle('default', 'channel:3', '另一个频道');
      expect(state.resolveTelegramChatTitle('default', 'user:3'), '未读');
      expect(state.resolveTelegramChatTitle('default', 'channel:3'), '另一个频道');
    });

    testWidgets('a live reorder during pointer down keeps the pressed dialog', (
      tester,
    ) async {
      await show(tester);
      api.messagesByPeer['user:3'] = const [
        TelegramMessage(id: 7, text: '已点会话'),
      ];
      final gesture = await tester.startGesture(tester.getCenter(row(3)));
      state.telegramNotifications.injectSseEventForTesting(
        'update',
        jsonEncode({
          'account_id': 'default',
          'peer': 'user:4',
          'new_message': true,
          'message': {'id': 9, 'date': 180, 'text': '实时消息', 'sender': '较早'},
        }),
      );
      await tester.pump();
      await gesture.up();
      await tester.pumpAndSettle();
      expect(api.historyRequests.last, 'user:3');
      expect(inPane('已点会话'), findsOneWidget);
    });

    for (final mobile in [false, true]) {
      testWidgets(
        'reading keeps the active desktop row in place, mobile=$mobile',
        (tester) async {
          await show(tester, mobile: mobile);
          api.messagesByPeer['user:2'] = const [
            TelegramMessage(id: 7, text: '第二个会话正文'),
          ];
          api.messagesByPeer['user:3'] = const [
            TelegramMessage(id: 7, text: '第三个会话正文'),
          ];
          final location = tester.getCenter(row(3));
          await tester.tapAt(location);
          await tester.pumpAndSettle();
          expect(inPane('第三个会话正文'), findsOneWidget);
          expect(state.activeTelegramWritableChatTitle, '未读');
          if (mobile) {
            await tester.tap(find.byTooltip('返回会话列表'));
            await tester.pumpAndSettle();
          }
          expect(tester.getCenter(row(3)), location);
          final nextLocation = tester.getCenter(row(2));
          await tester.tapAt(nextLocation);
          await tester.pumpAndSettle();
          if (!mobile) expect(tester.getCenter(row(2)), nextLocation);
          expect(state.activeTelegramWritableChatTitle, '已读');
          expect(inPane('第三个会话正文'), findsNothing);
          expect(inPane('第二个会话正文'), findsOneWidget);
          expect(api.historyRequests.last, 'user:2');
        },
      );
    }

    testWidgets(
      'reading an old unread dialog keeps it visible in a long desktop list',
      (tester) async {
        await show(tester);
        Future<void> refresh() async {
          final sidebar = find.byKey(
            const PageStorageKey<String>('tg_chat_list_default_0'),
          );
          await tester
              .widget<RefreshIndicator>(
                find
                    .ancestor(
                      of: sidebar,
                      matching: find.byType(RefreshIndicator),
                    )
                    .first,
              )
              .onRefresh();
          await tester.pumpAndSettle();
        }

        api.chats = [
          api.chats.first,
          for (var id = 84; id >= 5; id--)
            TelegramChat(
              peer: 'user:$id',
              title: '对话$id',
              date: id,
              unread: id <= 25 ? 6 : 0,
            ),
        ];
        api.messagesByPeer['user:9'] = const [
          TelegramMessage(id: 91, text: '第九个会话的历史'),
        ];
        await refresh();
        await tester.drag(row(80), const Offset(0, -4500));
        await tester.pumpAndSettle();
        expect(row(9).hitTestable(), findsOneWidget);
        final center = tester.getCenter(row(9));
        final badge = find.descendant(of: row(9), matching: find.text('6'));
        expect(badge, findsOneWidget);
        await tester.tapAt(center);
        await tester.pumpAndSettle();
        expect(inPane('第九个会话的历史'), findsOneWidget);
        expect(row(9).hitTestable(), findsOneWidget);
        expect(tester.getCenter(row(9)), center);
        expect(badge, findsNothing);

        // A server-side unread filter can omit the newly read dialog.
        api.chats.removeWhere((chat) => chat.peer == 'user:9');
        await refresh();
        expect(tester.getCenter(row(9)), center);
        state.telegramNotifications.injectSseEventForTesting(
          'update',
          jsonEncode({
            'account_id': 'default',
            'peer': 'user:84',
            'new_message': true,
            'message': {
              'id': 999,
              'date': 999,
              'text': '新增未读',
              'sender': '对话84',
            },
          }),
        );
        await tester.pumpAndSettle();
        expect(tester.getCenter(row(9)), center);
        expect(inPane('第九个会话的历史'), findsOneWidget);
        expect(badge, findsNothing);
        final nextCenter = tester.getCenter(row(10));
        await tester.tapAt(nextCenter);
        await tester.pumpAndSettle();
        expect(tester.getCenter(row(10)), nextCenter);
        expect(row(9).hitTestable(), findsNothing);
      },
    );

    testWidgets(
      'switching folders clears previous dialog slot and search drops non-matching active chat',
      (tester) async {
        await show(tester);
        api.folders = const [
          TelegramFolder(key: '0', title: '全部会话'),
          TelegramFolder(key: '2', title: '群组'),
        ];
        api.chatsByFolder['2'] = const [
          TelegramChat(peer: 'user:10', title: '群聊A', date: 90),
          TelegramChat(peer: 'user:11', title: '群聊B', date: 80),
        ];
        final sidebar = find.byKey(
          const PageStorageKey<String>('tg_chat_list_default_0'),
        );
        await tester
            .widget<RefreshIndicator>(
              find
                  .ancestor(of: sidebar, matching: find.byType(RefreshIndicator))
                  .first,
            )
            .onRefresh();
        await tester.pumpAndSettle();

        // Click row 3 in folder 0, then switch to folder 2 (which omits user:3).
        await tester.tap(row(3));
        await tester.pumpAndSettle();
        await tester.tap(find.text('群组'));
        await tester.pumpAndSettle();
        expect(row(3), findsNothing);
        expect(row(10), findsOneWidget);

        // Return to folder 0, search by preview, click matching chat, then update preview.
        await tester.tap(find.text('全部会话'));
        await tester.pumpAndSettle();
        api.chats = [
          const TelegramChat(peer: 'user:1', title: '官方', pinned: true, date: 10),
          const TelegramChat(
            peer: 'user:2',
            title: '已读',
            preview: 'alpha_token',
            date: 100,
          ),
          const TelegramChat(peer: 'user:3', title: '未读', unread: 2, date: 70),
        ];
        await tester
            .widget<RefreshIndicator>(
              find
                  .ancestor(of: sidebar, matching: find.byType(RefreshIndicator))
                  .first,
            )
            .onRefresh();
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const ValueKey('tg_dialog_search')),
          'alpha_token',
        );
        await tester.pumpAndSettle();
        expect(row(2), findsOneWidget);
        await tester.tap(row(2));
        await tester.pumpAndSettle();
        state.telegramNotifications.injectSseEventForTesting(
          'update',
          jsonEncode({
            'account_id': 'default',
            'peer': 'user:2',
            'new_message': true,
            'message': {
              'id': 500,
              'date': 500,
              'text': 'completely_different',
              'sender': '已读',
            },
          }),
        );
        await tester.pumpAndSettle();
        expect(row(2), findsNothing);
      },
    );

    testWidgets('custom pins, SSE arrival and strict date ordering', (tester) async {
      await show(tester);
      // Date order is preserved regardless of unread state: pinned(1), read(2,d=100), unread(3,d=70), read(4,d=40).
      expect(top(tester, 1), lessThan(top(tester, 2)));
      expect(top(tester, 2), lessThan(top(tester, 3)));
      expect(top(tester, 3), lessThan(top(tester, 4)));
      await tester.tap(row(2), buttons: kSecondaryMouseButton);
      await tester.pumpAndSettle();
      await tester.tap(find.text('本机置顶（不限数量）'));
      await tester.pumpAndSettle();
      expect(top(tester, 2), lessThan(top(tester, 1)));
      expect(api.dialogPinCalls, isEmpty);
      state.telegramNotifications.injectSseEventForTesting(
        'update',
        jsonEncode({
          'account_id': 'default',
          'peer': 'user:4',
          'new_message': true,
          'message': {'id': 9, 'date': 80, 'text': '新消息', 'sender': '较早'},
        }),
      );
      await tester.pumpAndSettle();
      expect(top(tester, 1), lessThan(top(tester, 4)));
      expect(top(tester, 4), lessThan(top(tester, 3)));
      final selectedY = top(tester, 4);
      await tester.tap(row(4));
      await tester.pumpAndSettle();
      expect(top(tester, 4), selectedY);
      await tester.tap(row(1));
      await tester.pumpAndSettle();
      // Reading user:4 never moves it below user:3 (date 80 > date 70).
      expect(top(tester, 4), lessThan(top(tester, 3)));
      await tester.tap(row(2), buttons: kSecondaryMouseButton);
      await tester.pumpAndSettle();
      await tester.tap(find.text('取消本机置顶'));
      await tester.pumpAndSettle();
      expect(top(tester, 2), lessThan(top(tester, 4)));
      expect(top(tester, 4), lessThan(top(tester, 3)));
      expect(api.dialogPinCalls, isEmpty);
    });

    testWidgets('look up an account, add the contact and open the dialog', (
      tester,
    ) async {
      await show(tester);
      final search = find.byKey(const ValueKey('tg_dialog_search'));
      await tester.enterText(search, '@oldna');
      await tester.pump();
      expect(row(2), findsOneWidget);
      expect(row(3), findsNothing);
      expect(api.userQueries, isEmpty);
      await tester.enterText(search, 'https://t.me/alice_test');
      await tester.pump();
      await tester.tap(find.text('查找 Telegram 账号'));
      await tester.pumpAndSettle();
      expect(api.userQueries, ['default|@alice_test']);
      expect(find.text('添加联系人'), findsOneWidget);
      expect(api.actions, isEmpty);
      await tester.tap(find.text('添加联系人'));
      await tester.pumpAndSettle();
      expect(api.actions, ['default|user:9|add_contact']);
      expect(row(9), findsOneWidget);
      expect(find.text('查找 Telegram 账号'), findsNothing);
    });

    testWidgets(
      'late search results and failed additions stay out of dialogs',
      (tester) async {
        await show(tester);
        final field = find.byKey(const ValueKey('tg_dialog_search'));
        api.pendingSearch = Completer<List<TelegramChat>>();
        await tester.enterText(field, '@first');
        await tester.pump();
        await tester.tap(find.text('查找 Telegram 账号'));
        await tester.pump();
        await tester.enterText(field, '@second');
        api.pendingSearch!.complete(const [
          TelegramChat(peer: 'user:12', title: '旧结果'),
        ]);
        api.pendingSearch = null;
        await tester.pumpAndSettle();
        expect(find.text('旧结果'), findsNothing);
        await tester.tap(find.text('查找 Telegram 账号'));
        await tester.pumpAndSettle();
        api.failAdd = true;
        await tester.tap(find.text('添加联系人'));
        await tester.pumpAndSettle();
        expect(find.textContaining('添加被拒绝'), findsOneWidget);
        expect(find.text('添加联系人'), findsOneWidget);
        await tester.enterText(field, '');
        await tester.pumpAndSettle();
        expect(row(9), findsNothing);
      },
    );

    testWidgets('only full remote reads clear unread badge without reordering', (tester) async {
      await show(tester);
      final notifications = state.telegramNotifications;
      notifications.injectSseEventForTesting(
        'update',
        jsonEncode({
          'account_id': 'default',
          'peer': 'user:4',
          'new_message': true,
          'message': {'id': 9, 'date': 80, 'text': '新消息', 'sender': '较早'},
        }),
      );
      await tester.pumpAndSettle();
      final badge = find.descendant(of: row(4), matching: find.text('1'));
      expect(badge, findsOneWidget);
      for (final id in [8, 9]) {
        notifications.injectSseEventForTesting(
          'update',
          jsonEncode({
            'account_id': 'default',
            'peer': 'user:4',
            'read_max_id': id,
          }),
        );
        await tester.pumpAndSettle();
        expect(badge, id == 8 ? findsOneWidget : findsNothing);
        // Strict date order: user:2 (100) stays above user:4 (80) regardless of unread state.
        expect(top(tester, 2), lessThan(top(tester, 4)));
        expect(top(tester, 4), lessThan(top(tester, 3)));
      }
    });

    testWidgets(
      'group message bubbles upgrade participant avatars to HD by peer and retry transient errors',
      (tester) async {
        await show(tester);
        api.chats = const [
          TelegramChat(
            peer: 'chat:500',
            title: '清晰头像群',
            kind: '群组',
            date: 200,
          ),
        ];
        api.groupMembersByPeer['chat:500'] = const [
          TelegramGroupParticipant(
            peer: 'user:777',
            name: '小明',
            avatar: _kTinyPngDataUri,
            avatarPhotoId: '123456789',
            avatarDcId: 5,
          ),
        ];
        api.messagesByPeer['chat:500'] = const [
          TelegramMessage(
            id: 1,
            sender: 'user:777',
            date: 190,
            text: '群里发消息测试头像清晰度',
          ),
        ];
        api.failNextAvatarStatus = 503;

        final sidebar = find.byKey(
          const PageStorageKey<String>('tg_chat_list_default_0'),
        );
        await tester
            .widget<RefreshIndicator>(
              find
                  .ancestor(of: sidebar, matching: find.byType(RefreshIndicator))
                  .first,
            )
            .onRefresh();
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(const ValueKey('tg_chat_row_default_chat:500')),
        );
        await tester.pumpAndSettle();

        expect(
          api.avatarDownloadUrls.any(
            (u) =>
                u.contains('/api/telegram/avatar') &&
                u.contains('peer=user%3A777') &&
                u.contains('photo_id=123456789') &&
                u.contains('dc_id=5'),
          ),
          isTrue,
        );
        final firstAttempts = api.avatarDownloadUrls.length;
        // Re-mounting the same chat retries after a transient 503 instead of blacklisting forever.
        await tester.pumpWidget(
          MaterialApp(
            theme: VideoPlatformTheme.buildTheme(),
            home: const Scaffold(body: SizedBox.shrink()),
          ),
        );
        await tester.pumpWidget(
          MaterialApp(
            theme: VideoPlatformTheme.buildTheme(),
            home: Scaffold(body: TelegramScreen(appState: state)),
          ),
        );
        await tester.pumpAndSettle();
        expect(api.avatarDownloadUrls.length, greaterThan(firstAttempts));
      },
    );

    testWidgets('mobile search and local pin via long press', (tester) async {
      await show(tester, mobile: true);
      await tester.longPress(row(4));
      await tester.pumpAndSettle();
      await tester.tap(find.text('本机置顶（不限数量）'));
      await tester.pumpAndSettle();
      expect(top(tester, 4), lessThan(top(tester, 1)));
      await tester.tap(find.byTooltip('搜索会话'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('tg_dialog_search')),
        '小明',
      );
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await tester.pumpAndSettle();
      expect(api.userQueries, ['default|小明']);
      expect(find.text('添加联系人'), findsOneWidget);
      await tester.tap(find.byTooltip('关闭搜索'));
      await tester.pumpAndSettle();
      expect(find.text('添加联系人'), findsNothing);
    });
  });

  group('Official Telegram Client Parity Tests', () {
    test(
      'TelegramMessage & TelegramAttachment parse official metadata (forwardedFrom, views, edited, GIF, video_note, resolution)',
      () {
        final msg = TelegramMessage.fromJson({
          'id': 88,
          'text': '📤 [转发自 科技日报]\n最新 AI 进展速览',
          'date': 1700000100,
          'sender': 'Alice',
          'views': 15400,
          'edited': true,
          'attachment': {
            'kind': 'animation',
            'file_name': 'demo.mp4',
            'mime_type': 'video/mp4',
            'width': 1280,
            'height': 720,
            'size': 204800,
          },
        });

        expect(msg.effectiveForwardedFrom, '科技日报');
        expect(msg.bodyTextWithoutForwardPrefix, '最新 AI 进展速览');
        expect(msg.views, 15400);
        expect(msg.formattedViews, '1.5W');
        expect(msg.edited, isTrue);
        expect(msg.attachment, isNotNull);
        expect(msg.attachment!.isGifAnimation, isTrue);
        expect(msg.attachment!.isVideo, isTrue);
        expect(msg.attachment!.resolutionLabel, '1280×720');
        expect(msg.attachment!.formatBadge, 'GIF');

        final roundNote = TelegramAttachment.fromJson(const {
          'kind': 'video_note',
          'mime_type': 'video/mp4',
          'width': 384,
          'height': 384,
          'duration': 12,
        });
        expect(roundNote.isVideoNote, isTrue);
        expect(roundNote.isVideo, isTrue);
      },
    );

    testWidgets(
      'Burst grouping, unread divider, forwarded header, views, rich Markdown (code copy + spoiler), double-tap reply & pin bar work like Official Telegram',
      (WidgetTester tester) async {
        await tester.binding.setSurfaceSize(const Size(1360, 900));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        SharedPreferences.setMockInitialValues({});
        TelegramScreen.resetSessionCacheForTest();

        final api = _ParityTelegramApiClient();
        const peer = 'chat:2002';
        api.chats = const [
          TelegramChat(
            peer: peer,
            title: 'Flutter 技术交流群',
            kind: '群组',
            unread: 2,
            date: 1700000500,
            topMessageId: 104,
            readOnly: false,
          ),
        ];
        api.messagesByPeer[peer] = const [
          TelegramMessage(
            id: 101,
            sender: 'Bob',
            date: 1700000100,
            text: '第一条连发消息',
          ),
          TelegramMessage(
            id: 102,
            sender: 'Bob',
            date: 1700000120,
            text: '第二条连发消息（同一分钟自动合并头像与昵称）',
          ),
          TelegramMessage(
            id: 103,
            sender: 'Carol',
            date: 1700000300,
            forwardedFrom: '官方极客频道',
            views: 2600,
            edited: true,
            text:
                '> 官方引用摘要\n包含 **粗体重点** 与 ||终局隐藏彩蛋||\n```dart\nfinal answer = 42;\n```',
          ),
          TelegramMessage(
            id: 104,
            sender: 'Dave',
            date: 1700000400,
            text: '第二条未读新消息',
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
        await tester.pump(const Duration(milliseconds: 80));

        await tester.tap(find.text('Flutter 技术交流群').first);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 120));

        // 1. Consecutive burst grouping: Bob sent 2 consecutive messages within 20s -> sender header 'Bob' appears only once!
        expect(find.text('第一条连发消息'), findsOneWidget);
        expect(find.text('第二条连发消息（同一分钟自动合并头像与昵称）'), findsOneWidget);
        expect(find.text('Bob'), findsOneWidget);

        // 2. Unread messages divider bar renders right above the 2 unread incoming messages (msg 103 & 104)
        expect(
          find.byKey(const ValueKey('tg_unread_divider_chat:2002')),
          findsOneWidget,
        );
        expect(find.text('2 条未读消息'), findsOneWidget);

        // 3. Forwarded header, views counter & edited indicator render cleanly
        expect(find.text('转发自 官方极客频道'), findsOneWidget);
        expect(find.text('2.6K'), findsOneWidget);
        expect(find.text('已编辑'), findsOneWidget);

        // Double-tap bubble background header -> activates Official Telegram quick-reply banner!
        await tester.tap(find.text('转发自 官方极客频道'));
        await tester.pump(const Duration(milliseconds: 60));
        await tester.tap(find.text('转发自 官方极客频道'));
        await tester.pump();
        expect(find.textContaining('回复 Carol'), findsOneWidget);

        // 4. Official Telegram Rich Markdown: Blockquote + Code block with copy button + Masked Spoiler
        expect(
          find.byKey(const ValueKey('tg_blockquote_103_0')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('tg_code_block_103_0')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('tg_copy_code_103_0')),
          findsOneWidget,
        );
        expect(find.text('DART'), findsOneWidget);
        expect(find.text('final answer = 42;'), findsOneWidget);

        // Spoiler secret must NOT appear in plain text before reveal!
        bool selectableOrRichContainsText(String needle) {
          for (final element in find.byType(SelectableText).evaluate()) {
            final st = element.widget as SelectableText;
            final plain = st.textSpan?.toPlainText() ?? st.data ?? '';
            if (plain.contains(needle)) return true;
          }
          for (final element in find.byType(RichText).evaluate()) {
            final rt = element.widget as RichText;
            if (rt.text.toPlainText().contains(needle)) return true;
          }
          return false;
        }

        expect(selectableOrRichContainsText('终局隐藏彩蛋'), isFalse);
        expect(selectableOrRichContainsText('点击查看剧透'), isTrue);

        // Tap the masked spoiler span inside SelectableText.rich to reveal it!
        bool tappedSpoiler = false;
        for (final element in find.byType(SelectableText).evaluate()) {
          final st = element.widget as SelectableText;
          st.textSpan?.visitChildren((span) {
            if (!tappedSpoiler &&
                span is TextSpan &&
                (span.text ?? '').contains('点击查看剧透') &&
                span.recognizer is TapGestureRecognizer) {
              (span.recognizer as TapGestureRecognizer).onTap?.call();
              tappedSpoiler = true;
              return false;
            }
            return true;
          });
        }
        expect(tappedSpoiler, isTrue);
        await tester.pump();
        expect(selectableOrRichContainsText('终局隐藏彩蛋'), isTrue);

        // 5. Right-click message -> Pin message via Official Telegram Confirm Dialog to Top Pinned Bar
        final msgFinder = find.text('第一条连发消息');
        await tester.tap(msgFinder, buttons: kSecondaryMouseButton);
        await tester.pumpAndSettle();
        expect(find.text('置顶此消息'), findsOneWidget);
        await tester.tap(find.text('置顶此消息'));
        await tester.pumpAndSettle();

        expect(
          find.byKey(const ValueKey('tg_pin_confirm_dialog')),
          findsOneWidget,
        );
        expect(find.text('通知所有群成员'), findsOneWidget);
        await tester.tap(find.byKey(const ValueKey('tg_confirm_pin_btn')));
        await tester.pumpAndSettle();

        expect(
          find.byKey(const ValueKey('tg_pinned_message_bar_chat:2002')),
          findsOneWidget,
        );
        expect(find.text('置顶消息'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('tg_msg_pin_badge_101')),
          findsOneWidget,
        );

        // Unpin via the top bar close button
        await tester.tap(
          find.byKey(const ValueKey('tg_unpin_btn_chat:2002')),
        );
        await tester.pump();
        expect(
          find.byKey(const ValueKey('tg_pinned_message_bar_chat:2002')),
          findsNothing,
        );
      },
    );

    testWidgets(
      'Adaptive aspect-ratio photos, inline single-video stage, magazine album mosaic & lightbox rotate/zoom work cleanly',
      (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(1360, 960);
        addTearDown(tester.view.resetDevicePixelRatio);
        addTearDown(tester.view.resetPhysicalSize);
        SharedPreferences.setMockInitialValues({});
        TelegramScreen.resetSessionCacheForTest();

        // Build a valid 16x32 portrait PNG in memory so binary header parser & MemoryImage both succeed
        final portraitBytes = base64Decode(
          _kTinyPngDataUri.split(',').last,
        );

        final api = _ParityTelegramApiClient();
        const peer = 'channel:7788';
        api.chats = const [
          TelegramChat(
            peer: peer,
            title: '高清影像画廊频道',
            kind: '频道',
            broadcast: true,
            readOnly: true,
            date: 1700000900,
            topMessageId: 308,
          ),
        ];
        api.messagesByPeer[peer] = [
          // Single portrait photo (1080x1920, captionless -> frameless + floating meta overlay)
          const TelegramMessage(
            id: 301,
            date: 1700000600,
            views: 8400,
            text: '',
            attachment: TelegramAttachment(
              kind: 'photo',
              fileName: 'portrait_poster.png',
              mimeType: 'image/png',
              width: 1080,
              height: 1920,
              size: 512000,
              hasThumbnail: true,
              thumbnail: _kTinyPngDataUri,
              url: 'https://t.me/c/7788/301',
            ),
          ),
          // Single landscape photo (1920x1080)
          const TelegramMessage(
            id: 302,
            date: 1700000650,
            text: '超宽横幅剧照',
            attachment: TelegramAttachment(
              kind: 'photo',
              fileName: 'landscape_scene.png',
              mimeType: 'image/png',
              width: 1920,
              height: 1080,
              size: 640000,
              hasThumbnail: true,
              thumbnail: _kTinyPngDataUri,
              url: 'https://t.me/c/7788/302',
            ),
          ),
          // Single HD video bubble with inline player controls
          const TelegramMessage(
            id: 303,
            date: 1700000700,
            text: '4K 预告片',
            attachment: TelegramAttachment(
              kind: 'video',
              fileName: 'trailer_4k.mp4',
              mimeType: 'video/mp4',
              width: 1920,
              height: 1080,
              duration: 95,
              size: 10485760,
              hasThumbnail: true,
              thumbnail: _kTinyPngDataUri,
              url: 'https://t.me/c/7788/303',
            ),
          ),
          // 3-item Official Telegram Album Magazine Mosaic (groupedId = 'alb_3')
          for (int i = 0; i < 3; i++)
            TelegramMessage(
              id: 305 + i,
              groupedId: 'alb_3',
              date: 1700000800,
              text: i == 0 ? '三图杂志排版相册' : '',
              attachment: TelegramAttachment(
                kind: 'photo',
                fileName: 'album_$i.png',
                mimeType: 'image/png',
                width: i == 0 ? 1080 : 1200,
                height: i == 0 ? 1440 : 900,
                size: 256000,
                hasThumbnail: true,
                thumbnail: _kTinyPngDataUri,
                url: 'https://t.me/c/7788/${305 + i}',
              ),
            ),
        ];

        expect(portraitBytes, isNotEmpty);

        final appState = AppState(customApi: api);
        addTearDown(appState.dispose);

        await tester.pumpWidget(
          MaterialApp(
            theme: VideoPlatformTheme.buildTheme(),
            home: Scaffold(body: TelegramScreen(appState: appState)),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 80));

        await tester.tap(find.text('高清影像画廊频道').first);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 150));

        // 1. 3-item Album Magazine Mosaic tiles are rendered together in one album bubble
        expect(find.text('三图杂志排版相册'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('album_tile_channel:7788_305')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('album_tile_channel:7788_306')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('album_tile_channel:7788_307')),
          findsOneWidget,
        );

        final albumHero = tester.getSize(
          find.byKey(const ValueKey('album_tile_channel:7788_305')),
        );
        expect(albumHero.width, greaterThan(400));
        expect(albumHero.height, greaterThan(400));

        // 2. Single Video Bubble shows inline playback trigger ('内嵌播') & fullscreen button
        final inlinePlayBtn = find.byKey(
          const ValueKey('tg_single_inline_play_303'),
        );
        await tester.ensureVisible(inlinePlayBtn);
        await tester.pump();
        expect(inlinePlayBtn, findsOneWidget);
        expect(
          find.byKey(const ValueKey('tg_single_fullscreen_303')),
          findsOneWidget,
        );

        Size mediaSize(int id) =>
            tester.getSize(find.byKey(ValueKey('tg_media_box_$id')));
        expect(mediaSize(303).width, greaterThan(600));
        expect(mediaSize(303).aspectRatio, closeTo(16 / 9, 0.02));

        // 3. Adaptive aspect ratio: Portrait photo (msg 301) has taller/narrower box than Landscape photo (msg 302)
        final floatingMeta301 = find.byKey(
          const ValueKey('tg_media_floating_meta_301'),
        );
        await tester.ensureVisible(floatingMeta301);
        await tester.pump();
        expect(floatingMeta301, findsOneWidget);
        expect(find.text('8.4K'), findsOneWidget);
        expect(mediaSize(301).height, greaterThan(600));
        expect(mediaSize(301).aspectRatio, closeTo(9 / 16, 0.02));
        expect(mediaSize(302).width, greaterThan(600));
        expect(mediaSize(302).aspectRatio, closeTo(16 / 9, 0.02));

        // 4. Open Photo Gallery Lightbox on landscape photo (msg 302) and test 90° rotate + 2.5x zoom toggle
        final landscapeLabel = find.text('landscape_scene.png');
        await tester.ensureVisible(landscapeLabel);
        await tester.pump();
        await tester.tap(landscapeLabel);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 120));

        expect(
          find.byKey(const ValueKey('gallery_photo_302')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('gallery_photo_rot_302_0')),
          findsOneWidget,
        );

        // Rotate 90°
        await tester.tap(find.text('旋转'));
        await tester.pump();
        expect(
          find.byKey(const ValueKey('gallery_photo_rot_302_1')),
          findsOneWidget,
        );
        expect(find.text('旋转 90°'), findsOneWidget);

        // Toggle Zoom 2.5x -> '还原 1:1', then reset back to 1.0x
        await tester.tap(find.text('放大'));
        await tester.pump();
        expect(find.text('还原 1:1'), findsOneWidget);
        final viewerZoomed = tester.widget<InteractiveViewer>(
          find.byKey(const ValueKey('gallery_photo_302')),
        );
        expect(
          viewerZoomed.transformationController!.value.getMaxScaleOnAxis(),
          closeTo(2.5, 0.05),
        );

        final photo = find.byKey(const ValueKey('gallery_photo_302'));
        await tester.drag(photo, const Offset(170, 0));
        await tester.pump();
        expect(photo, findsOneWidget);

        await tester.tap(find.text('还原 1:1'));
        await tester.pump();
        expect(
          viewerZoomed.transformationController!.value.getMaxScaleOnAxis(),
          closeTo(1.0, 0.05),
        );

        await tester.pump(const Duration(milliseconds: 350));
        await tester.dragFrom(const Offset(24, 350), const Offset(170, 5));
        await tester.pump();
        final previous = find.byKey(const ValueKey('gallery_photo_301'));
        expect(previous, findsOneWidget);
        await tester.drag(previous, const Offset(-170, 0));
        await tester.pump();
        expect(photo, findsOneWidget);
        expect(
          find.byKey(const ValueKey('gallery_photo_rot_302_0')),
          findsOneWidget,
        );
        await tester.pump(const Duration(milliseconds: 350));
      },
    );

    testWidgets('mobile photo and video fit the actual message width', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(390, 844);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      SharedPreferences.setMockInitialValues({});
      TelegramScreen.resetSessionCacheForTest();

      const peer = 'channel:7700';
      final api = _ParityTelegramApiClient();
      api.chats = const [
        TelegramChat(
          peer: peer,
          title: '手机预览',
          broadcast: true,
          readOnly: true,
          topMessageId: 2,
        ),
      ];
      api.messagesByPeer[peer] = [
        for (final id in [1, 2])
          TelegramMessage(
            id: id,
            date: 1700000000 + id,
            attachment: TelegramAttachment(
              kind: id == 1 ? 'photo' : 'video',
              mimeType: id == 1 ? 'image/png' : 'video/mp4',
              width: 1920,
              height: 1080,
              thumbnail: _kTinyPngDataUri,
              url: 'https://t.me/c/7700/$id',
            ),
          ),
      ];
      final state = AppState(customApi: api);
      addTearDown(state.dispose);
      await tester.pumpWidget(MaterialApp(
        theme: VideoPlatformTheme.buildTheme(),
        home: Scaffold(body: TelegramScreen(appState: state)),
      ));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      await tester.tap(find.text('手机预览').first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      for (final width in [390.0, 320.0]) {
        tester.view.physicalSize = Size(width, 844);
        await tester.pump();
        for (final id in [1, 2]) {
          final box = tester.getSize(find.byKey(ValueKey('tg_media_box_$id')));
          expect(box.width, inInclusiveRange(width - 40, width));
          expect(box.aspectRatio, closeTo(16 / 9, 0.05));
        }
        expect(tester.takeException(), isNull);
      }
    });

    testWidgets(
      'Native Telegram multi-pinned messages (server sync, cycling, list dialog, silent/pm_oneside options, unpin all) & sidebar dialog pinning work end-to-end',
      (WidgetTester tester) async {
        await tester.binding.setSurfaceSize(const Size(1360, 900));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        SharedPreferences.setMockInitialValues({});
        TelegramScreen.resetSessionCacheForTest();

        final api = _ParityTelegramApiClient()..enableServerPins = true;
        const groupPeer = 'channel:5005';
        const privatePeer = 'user:6006';

        api.chats = const [
          TelegramChat(
            peer: groupPeer,
            title: '核心研发超级群',
            kind: '超级群',
            preview: '欢迎阅读群规',
            date: 1700001000,
            topMessageId: 503,
            pinned: false,
          ),
          TelegramChat(
            peer: privatePeer,
            title: '小王',
            kind: '私聊',
            preview: '晚上见',
            date: 1700000800,
            topMessageId: 601,
            pinned: false,
          ),
        ];

        const msg501 = TelegramMessage(
          id: 501,
          date: 1700000100,
          sender: '群主',
          text: '群规第一条：文明交流',
          pinned: true,
        );
        const msg502 = TelegramMessage(
          id: 502,
          date: 1700000500,
          sender: '管理员',
          text: '本周发版时间表 v1.5.6',
          pinned: true,
        );
        const msg503 = TelegramMessage(
          id: 503,
          date: 1700000900,
          sender: '开发者',
          text: '待置顶的新提案消息',
        );

        api.messagesByPeer[groupPeer] = const [msg501, msg502, msg503];
        api.serverPinnedByPeer[groupPeer] = [msg501, msg502];
        api.messagesByPeer[privatePeer] = const [
          TelegramMessage(
            id: 601,
            date: 1700000800,
            sender: '小王',
            text: '私聊重要地址备忘',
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

        await tester.tap(find.text('核心研发超级群').first);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 120));

        // 1. Existing 2 server-pinned messages load automatically; newest (#2) is active!
        expect(
          find.byKey(const ValueKey('tg_pinned_message_bar_channel:5005')),
          findsOneWidget,
        );
        expect(find.text('置顶消息 #2'), findsOneWidget);
        expect(find.text('2/2'), findsOneWidget);
        expect(find.text('本周发版时间表 v1.5.6'), findsAtLeastNWidgets(2));
        expect(
          find.byKey(const ValueKey('tg_msg_pin_badge_501')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('tg_msg_pin_badge_502')),
          findsOneWidget,
        );

        // 2. Tap top pinned bar -> jumps to #2 and cycles bar display to #1!
        await tester.tap(find.text('置顶消息 #2'));
        await tester.pumpAndSettle();
        expect(find.text('置顶消息 #1'), findsOneWidget);
        expect(find.text('1/2'), findsOneWidget);

        // 3. Pin a 3rd message silently (uncheck '通知所有群成员') -> syncs with silent: true!
        await tester.tap(
          find.text('待置顶的新提案消息').last,
          buttons: kSecondaryMouseButton,
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('置顶此消息'));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('tg_pin_notify_checkbox')));
        await tester.pump();
        await tester.tap(find.byKey(const ValueKey('tg_confirm_pin_btn')));
        await tester.pumpAndSettle();

        expect(api.pinMessageCalls.last.messageId, 503);
        expect(api.pinMessageCalls.last.pinned, isTrue);
        expect(api.pinMessageCalls.last.silent, isTrue);
        expect(find.text('置顶消息 #3'), findsOneWidget);
        expect(find.text('3/3'), findsOneWidget);

        // 4. Open Pinned Messages List Dialog -> Unpin All 3 messages!
        await tester.tap(
          find.byKey(const ValueKey('tg_pinned_list_btn_channel:5005')),
        );
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('tg_pinned_messages_dialog_channel:5005')),
          findsOneWidget,
        );
        expect(find.text('3 条置顶消息'), findsOneWidget);

        await tester.tap(
          find.byKey(const ValueKey('tg_unpin_all_btn_channel:5005')),
        );
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(const ValueKey('tg_confirm_unpin_all_btn')),
        );
        await tester.pumpAndSettle();

        expect(api.unpinAllCalls, contains(groupPeer));
        expect(
          find.byKey(const ValueKey('tg_pinned_message_bar_channel:5005')),
          findsNothing,
        );

        // 5. Right-click private chat '小王' in left sidebar -> '置顶此会话' moves it to top!
        final privateChatRow = find.byKey(
          const ValueKey('tg_chat_row_default_user:6006'),
        );
        await tester.tap(privateChatRow, buttons: kSecondaryMouseButton);
        await tester.pumpAndSettle();
        expect(find.text('置顶此会话'), findsOneWidget);
        await tester.tap(find.text('置顶此会话'));
        await tester.pumpAndSettle();

        expect(api.dialogPinCalls.last.peer, privatePeer);
        expect(api.dialogPinCalls.last.pinned, isTrue);

        // 6. Open private chat '小王' -> Pin message with one-sided pin (uncheck '同时为「小王」置顶')
        await tester.tap(privateChatRow);
        await tester.pumpAndSettle();
        await tester.tap(
          find.text('私聊重要地址备忘').last,
          buttons: kSecondaryMouseButton,
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('置顶此消息'));
        await tester.pumpAndSettle();
        expect(find.text('同时为「小王」置顶'), findsOneWidget);
        await tester.tap(
          find.byKey(const ValueKey('tg_pin_both_sides_checkbox')),
        );
        await tester.pump();
        await tester.tap(find.byKey(const ValueKey('tg_confirm_pin_btn')));
        await tester.pumpAndSettle();

        expect(api.pinMessageCalls.last.peer, privatePeer);
        expect(api.pinMessageCalls.last.pmOneside, isTrue);
        expect(
          find.byKey(const ValueKey('tg_pinned_message_bar_user:6006')),
          findsOneWidget,
        );
      },
    );
  });
}
