import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart';
import 'package:m3u8_client/main.dart';
import 'package:m3u8_client/models/models.dart';
import 'package:m3u8_client/services/api_client.dart';
import 'package:m3u8_client/services/m3u8_ad_remover.dart';
import 'package:m3u8_client/services/peer_mesh_service.dart';
import 'package:m3u8_client/services/proxy_routing_service.dart';
import 'package:m3u8_client/services/smb_client_service.dart';
import 'package:m3u8_client/services/telegram_notification_service.dart';
import 'package:m3u8_client/services/tv_platform_service.dart';
import 'package:m3u8_client/state/app_state.dart';
import 'package:m3u8_client/ui/screens/downloads_screen.dart';
import 'package:m3u8_client/ui/screens/library_history_screen.dart';
import 'package:m3u8_client/ui/screens/media_library_screen.dart';
import 'package:m3u8_client/ui/screens/peer_mesh_screen.dart';
import 'package:m3u8_client/ui/screens/proxy_server_screen.dart';
import 'package:m3u8_client/ui/screens/telegram_screen.dart';
import 'package:m3u8_client/ui/screens/vod_detail_player_screen.dart';
import 'package:m3u8_client/ui/theme.dart';
import 'package:m3u8_client/ui/widgets/mobile_edge_swipe_back.dart';
import 'package:m3u8_client/ui/widgets/source_picker_sheet.dart';
import 'package:m3u8_client/ui/widgets/video_115_accelerate_button.dart';
import 'package:m3u8_client/ui/widgets/video_download_speed_badge.dart';
import 'package:m3u8_client/ui/widgets/video_proxy_node_selector.dart';
import 'package:m3u8_client/ui/widgets/video_proxy_stats_overlay.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xterm/xterm.dart';

class _FakeTelegramApiClient extends ApiClient {
  _FakeTelegramApiClient({Completer<void>? sendCompleter})
    : sendCompleter = sendCompleter ?? (Completer<void>()..complete()),
      super(const ServerConfig());

  final Completer<void> sendCompleter;
  bool sendCompleted = false;

  List<TelegramChat> serverChats = [
    const TelegramChat(
      peer: 'user:1001',
      title: '测试好友',
      kind: '私聊',
      preview: '你好',
      date: 1700000000,
      unread: 0,
      readOnly: false,
      topMessageId: 101,
    ),
    const TelegramChat(
      peer: 'user:1002',
      title: '群组伙伴',
      kind: '私聊',
      preview: '早安',
      date: 1699999000,
      unread: 0,
      readOnly: false,
      topMessageId: 201,
    ),
  ];

  final Map<String, List<TelegramMessage>> serverMessagesByPeer = {
    'user:1001': [
      const TelegramMessage(
        id: 101,
        date: 1700000000,
        sender: '测试好友',
        text: '附带测试文件',
        outgoing: false,
        attachment: TelegramAttachment(
          kind: 'file',
          fileName: 'report_2026.pdf',
          size: 2048,
          mimeType: 'application/pdf',
          url: 'https://example.test/api/telegram/file?id=101',
        ),
      ),
    ],
    'user:1002': [
      const TelegramMessage(
        id: 201,
        date: 1699999000,
        sender: '群组伙伴',
        text: '早安',
        outgoing: false,
      ),
    ],
  };

  @override
  Future<({String activeId, List<TelegramAccount> accounts})>
  fetchTelegramAccounts() async {
    return (
      activeId: 'default',
      accounts: const [
        TelegramAccount(id: 'default', name: '测试账号', username: 'tester'),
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
    return (chats: List<TelegramChat>.from(serverChats), nextCursor: '');
  }

  int lastFetchOffsetId = 0;
  bool lastFetchMarkRead = false;
  void Function(int percent, String statusText)? activeUploadProgressCallback;
  String lastResolvedLinkUrl = '';
  bool throwOnResolveLink = false;
  String lastSentText = '';
  String lastSentPeer = '';
  int downloadTelegramBytesCount = 0;
  final Map<int, TelegramFilePreview> filePreviewsByMsgId = {};
  final Map<int, Uint8List> rawFileBytesByMsgId = {};

  @override
  Future<TelegramFilePreview> fetchTelegramFilePreview({
    required String accountId,
    required String peer,
    required int messageId,
    String? entry,
  }) async {
    final p = filePreviewsByMsgId[messageId];
    if (p != null) return p;
    throw const ApiException('服务端未内置该格式预览，由客户端解析');
  }

  @override
  Future<Uint8List> downloadTelegramBytes(String url) async {
    downloadTelegramBytesCount++;
    final uri = Uri.tryParse(url);
    final msgId = int.tryParse(uri?.queryParameters['message_id'] ?? '') ?? 0;
    final customBytes = rawFileBytesByMsgId[msgId];
    if (customBytes != null) return customBytes;
    return Uint8List.fromList([0x25, 0x50, 0x44, 0x46]);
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
    lastFetchOffsetId = offsetId;
    lastFetchMarkRead = markRead;
    final all = List<TelegramMessage>.from(
      serverMessagesByPeer[peer] ?? const <TelegramMessage>[],
    );
    if (offsetId > 0) {
      final filtered = all.where((m) => m.id < offsetId).toList();
      final tail =
          filtered.length > limit
              ? filtered.sublist(filtered.length - limit)
              : filtered;
      return (
        messages: tail,
        nextOffset: tail.isNotEmpty && tail.first.id > 1 ? tail.first.id : 0,
      );
    }
    final tail = all.length > limit ? all.sublist(all.length - limit) : all;
    return (messages: tail, nextOffset: all.length > limit ? tail.first.id : 0);
  }

  @override
  Future<List<TelegramMessage>> sendTelegramFiles({
    required String accountId,
    required String peer,
    required List<TelegramOutgoingFile> files,
    String text = '',
    int replyTo = 0,
    bool asFile = false,
    void Function(int percent, String statusText)? onProgress,
  }) async {
    activeUploadProgressCallback = onProgress;
    onProgress?.call(
      28,
      '正在上传 ${files.first.name} (2.8 MB / 10.0 MB · 5.6 MB/s)...',
    );
    await sendCompleter.future;
    onProgress?.call(100, '发送完成');
    sendCompleted = true;
    return [
      TelegramMessage(
        id: 305,
        date: 1700000090,
        sender: '我',
        text: text,
        outgoing: true,
        replyToId: replyTo,
        attachment: TelegramAttachment(
          kind: 'file',
          name: files.first.name,
          fileName: files.first.name,
          size: files.first.size,
          mimeType: files.first.mimeType,
        ),
      ),
    ];
  }

  @override
  Future<
    ({
      TelegramChat chat,
      List<TelegramMessage> messages,
      int nextOffset,
      int messageId,
    })
  >
  resolveTelegramLink({required String accountId, required String url}) async {
    lastResolvedLinkUrl = url;
    if (throwOnResolveLink) {
      throw Exception('当前账号尚未加入该私有频道');
    }
    final chat = serverChats.first;
    final msgs = serverMessagesByPeer[chat.peer] ?? const <TelegramMessage>[];
    return (
      chat: chat,
      messages: msgs,
      nextOffset: 0,
      messageId: msgs.isNotEmpty ? msgs.first.id : 0,
    );
  }

  int nextSentMessageId = 102;
  final List<int> deletedMessageIds = [];

  @override
  Future<void> deleteTelegramMessages({
    required String accountId,
    required String peer,
    required List<int> messageIds,
    bool revoke = true,
  }) async {
    deletedMessageIds.addAll(messageIds);
    final list = serverMessagesByPeer[peer];
    if (list != null) {
      list.removeWhere((m) => messageIds.contains(m.id));
    }
  }

  @override
  Future<TelegramMessage?> sendTelegramTextMessage({
    required String accountId,
    required String peer,
    required String text,
    int replyTo = 0,
  }) async {
    lastSentPeer = peer;
    lastSentText = text;
    await sendCompleter.future;
    sendCompleted = true;
    final id = nextSentMessageId++;
    final msg = TelegramMessage(
      id: id,
      date: 1700000050 + id,
      sender: '我',
      text: text,
      outgoing: true,
      replyToId: replyTo,
    );
    serverMessagesByPeer.putIfAbsent(peer, () => []).add(msg);
    return msg;
  }

  @override
  Future<void> markTelegramChatRead({
    required String accountId,
    required String peer,
    int maxId = 0,
  }) async {}

  @override
  Future<void> sendTelegramTyping({
    required String accountId,
    required String peer,
    required bool active,
  }) async {}

  @override
  Future<bool> verifyConnection() async => true;

  @override
  Future<List<VodSource>> fetchAllVodSources() async => const [];

  List<LibraryItem> serverLibraryHistory = [];
  List<LibraryItem> serverLibraryFavorites = [];
  final List<String> deletedServerHistoryKeys = [];
  Map<String, dynamic> mockServerSettingsRaw = {};

  @override
  Future<({List<LibraryItem> favorites, List<LibraryItem> history})>
  fetchLibrary() async => (
    favorites: List<LibraryItem>.from(serverLibraryFavorites),
    history: List<LibraryItem>.from(serverLibraryHistory),
  );

  @override
  Future<void> upsertLibraryItem(String kind, LibraryItem item) async {
    if (kind == 'history' &&
        allowHistoryWriteGuard != null &&
        !allowHistoryWriteGuard!()) {
      return;
    }
    if (kind == 'history') {
      serverLibraryHistory.removeWhere(
        (h) => h.source == item.source && h.vodId == item.vodId,
      );
      serverLibraryHistory.insert(0, item);
    } else {
      serverLibraryFavorites.removeWhere(
        (f) => f.source == item.source && f.vodId == item.vodId,
      );
      serverLibraryFavorites.insert(0, item);
    }
  }

  @override
  Future<void> deleteLibraryItem(
    String kind, {
    String? source,
    String? vodId,
  }) async {
    if (kind == 'history') {
      deletedServerHistoryKeys.add('${source ?? ""}|${vodId ?? ""}');
      serverLibraryHistory.removeWhere(
        (h) =>
            (source == null || h.source == source) &&
            (vodId == null || h.vodId == vodId),
      );
    }
  }

  @override
  Future<VodDetail> fetchVodDetail(VodSource source, String vodId) async {
    return VodDetail(
      vodId: vodId,
      vodName: '星际穿越 4K HDR 导演剪辑超长版',
      vodPic: '',
      typeName: '科幻',
      vodRemarks: '第01集',
      playGroups: const [
        PlayGroup(
          name: '超清线路1',
          episodes: [
            Episode(
              title: '第01集',
              rawUrl: 'https://example.test/video/ep1.mp4',
              groupName: '超清线路1',
              index: 0,
            ),
          ],
        ),
      ],
    );
  }

  @override
  Future<ResolvedPlayback> resolveVodPlayback(
    VodSource source, {
    required String playGroup,
    required String episodeUrl,
    bool forceServerResolve = false,
  }) async {
    return ResolvedPlayback(
      directUrl: episodeUrl,
      proxyUrl: episodeUrl,
      serverProxyUrl: episodeUrl,
      headers: const {},
      parseVia: '测试直连',
      backendProxyPlayback: false,
    );
  }

  @override
  Future<List<DownloadTask>> fetchDownloadTasks() async => const [];

  int created115TasksCount = 0;

  @override
  Future<String?> createDownloadTask({
    required String url,
    required String name,
    Map<String, String>? headers,
    String? telegramAccountId,
    Map<String, dynamic>? videoContext,
    bool forceDuplicate = false,
  }) async {
    created115TasksCount++;
    return 'task_115_$created115TasksCount';
  }

  @override
  Future<void> uploadTaskTo115(String id) async {}

  @override
  Future<ServerSettings> fetchServerSettings() async =>
      ServerSettings(Map<String, dynamic>.from(mockServerSettingsRaw));

  @override
  Future<void> saveServerSettings(Map<String, dynamic> settings) async {
    mockServerSettingsRaw = Map<String, dynamic>.from(settings);
  }

  @override
  Future<
    ({List<ProxyServiceConfig> services, List<ProxyRuntimeStatus> statuses})
  >
  fetchProxyConfig() async => (
    services: const <ProxyServiceConfig>[],
    statuses: const <ProxyRuntimeStatus>[],
  );

  @override
  Future<Map<String, dynamic>> fetch115Status() async => const {
    'logged_in': false,
  };
}

class _PlaybackIndicatorPlayer extends PlatformPlayer {
  _PlaybackIndicatorPlayer()
    : super(configuration: const PlayerConfiguration());

  void showPosition(Media media, Duration position, {bool buffering = false}) {
    state = state.copyWith(
      playlist: Playlist([media]),
      position: position,
      buffering: buffering,
    );
    positionController.add(position);
  }

  @override
  Future<void> open(Playable playable, {bool play = true}) async {}

  @override
  Future<void> stop({bool synchronized = true}) async {}

  @override
  Future<void> play({bool synchronized = true}) async {}

  @override
  Future<void> pause({bool synchronized = true}) async {}

  @override
  Future<void> playOrPause({
    bool notify = true,
    bool synchronized = true,
  }) async {}

  @override
  Future<void> seek(Duration duration, {bool synchronized = true}) async {}

  @override
  Future<void> setRate(double rate, {bool synchronized = true}) async {}

  @override
  Future<void> setVolume(double volume, {bool synchronized = true}) async {}

  @override
  Future<void> dispose({bool synchronized = true}) async {
    await super.dispose();
  }
}

void main() {
  testWidgets('115 playback turns green only after its media starts', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final platform = _PlaybackIndicatorPlayer();
    final player = Player(platformPlayer: platform);
    final focus = FocusNode();
    final api = ApiClient(const ServerConfig());
    final normal = Media('https://example.test/original.mp4');
    final accelerated = Media(
      'http://127.0.0.1:41415/115_stream.mp4',
      start: const Duration(seconds: 12),
    );
    Future<void> showButton(String? url) => tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Video115AccelerateButton(
            api: api,
            player: player,
            selected115Url: url,
            focusNode: focus,
            downloadUrlBuilder: () => normal.uri,
            videoNameBuilder: () => 'Video',
            onResolved: (_) {},
          ),
        ),
      ),
    );
    final status = find.text('115 播放中');

    platform.showPosition(normal, const Duration(seconds: 12));
    await showButton(accelerated.uri);
    expect(status, findsNothing);
    platform.showPosition(
      accelerated,
      const Duration(seconds: 12),
      buffering: true,
    );
    await tester.pump();
    expect(status, findsNothing);
    platform.showPosition(accelerated, const Duration(milliseconds: 12300));
    await tester.pumpAndSettle();
    expect(tester.widget<Text>(status).style?.color, const Color(0xFF6EE7B7));

    focus.requestFocus();
    await tester.pumpAndSettle();
    expect(tester.widget<Text>(status).style?.color, const Color(0xFF6EE7B7));
    await showButton(null);
    expect(status, findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
    focus.dispose();
    await player.dispose();
  });

  test(
    'VodDetail.parsePlayGroups parses multi-line CMS play urls accurately',
    () {
      final groups = VodDetail.parsePlayGroups(
        r'hnzym3u8$$$hnm3u8',
        r'第01集$https://example.com/1.m3u8#第02集$https://example.com/2.m3u8$$$第01集$https://example.com/b1.m3u8',
      );
      expect(groups.length, 2);
      expect(groups.first.name, 'hnzym3u8');
      expect(groups.first.episodes.length, 2);
      expect(groups.first.episodes.first.title, '第01集');
      expect(groups.first.episodes.first.rawUrl, 'https://example.com/1.m3u8');
    },
  );

  test('ApiClient.parseLivePlaylistText parses M3U and TVBox TXT playlists', () {
    final api = ApiClient(const ServerConfig());
    const m3u = '''
#EXTM3U
#EXTINF:-1 tvg-name="CCTV1" group-title="央视频道",CCTV-1综合
http://example.com/cctv1_a.m3u8
#EXTINF:-1 tvg-name="CCTV1" group-title="央视频道",CCTV-1综合
http://example.com/cctv1_b.m3u8
#EXTINF:-1 group-title="一起看",周星星
https://live.ottiptv.cc/huya/11342412
''';
    final channels = api.parseLivePlaylistText(
      m3u,
      defaultHeaders: const {'User-Agent': 'okHttp/Mod-1.5.0.0'},
    );
    expect(channels.length, 2);
    expect(channels.first.name, 'CCTV-1综合');
    expect(channels.first.group, '央视频道');
    expect(channels.first.urls.length, 2);
    expect(channels.last.headers['User-Agent'], 'okHttp/Mod-1.5.0.0');

    const txt = '''
卫视频道,#genre#
湖南卫视,http://example.com/hn1.m3u8#http://[2409:8087:7000:20:1000::22]:6060/yinhe/2/ch00000090990000001155/index.m3u8?\$IPV6
''';
    final txtChannels = api.parseLivePlaylistText(txt);
    expect(txtChannels.length, 1);
    expect(txtChannels.first.group, '卫视频道');
    expect(txtChannels.first.name, '湖南卫视');
    expect(txtChannels.first.urls.length, 2);
    expect(
      txtChannels.first.urls.last,
      'http://[2409:8087:7000:20:1000::22]:6060/yinhe/2/ch00000090990000001155/index.m3u8',
    );
  });

  testWidgets('MainShell requires password login when unauthenticated', (
    WidgetTester tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final appState = AppState();
    await tester.pumpWidget(M3u8VideoClientApp(appState: appState));
    expect(find.text('登录进入'), findsOneWidget);
  });

  test(
    'AppState.initialize restores saved password without re-prompting',
    () async {
      SharedPreferences.setMockInitialValues({
        'm3u8_server_config_v1': jsonEncode(
          const ServerConfig(
            baseUrl: 'https://jp2.linsionwinwin.top:8081',
            authMode: AuthMode.password,
            secret: 'saved_pwd_123',
          ).toJson(),
        ),
      });
      final appState = AppState();
      await appState.initialize();
      expect(appState.isAuthenticated, isTrue);
      expect(appState.serverConfig.secret, 'saved_pwd_123');
      appState.dispose();
    },
  );

  test(
    'ApiClient.resolveVodPlayback resolves direct m3u8 URLs locally in 0ms',
    () async {
      final api = ApiClient(const ServerConfig(preferDirectPlayback: true));
      const src = VodSource(
        id: 'cms_0',
        name: '测试源',
        api: 'https://example.com/api.php/provide/vod/',
      );
      final resolved = await api.resolveVodPlayback(
        src,
        playGroup: 'm3u8',
        episodeUrl: 'https://cdn.example.com/2026/index.m3u8',
      );
      expect(resolved.directUrl, 'https://cdn.example.com/2026/index.m3u8');
      expect(resolved.backendProxyPlayback, isFalse);
    },
  );

  test(
    'AppState.setThemeId updates VideoPlatformTheme palette and persists',
    () async {
      SharedPreferences.setMockInitialValues({});
      final appState = AppState();
      await appState.initialize();
      expect(appState.themeId, 'ocean_dark');

      await appState.setThemeId('cinema_red');
      expect(appState.themeId, 'cinema_red');
      expect(VideoPlatformTheme.currentPalette.id, 'cinema_red');

      await appState.setThemeId('daylight_clean');
      expect(VideoPlatformTheme.isDark, isFalse);
      appState.dispose();
    },
  );

  test(
    'M3u8AdRemover.stripAdsFromMediaPlaylist strips discontinuity ad blocks',
    () {
      const sampleM3u8 = '''
#EXTM3U
#EXT-X-VERSION:3
#EXT-X-TARGETDURATION:10
#EXTINF:10.0,
0001.ts
#EXTINF:10.0,
0002.ts
#EXTINF:10.0,
0003.ts
#EXTINF:10.0,
0004.ts
#EXTINF:10.0,
0005.ts
#EXTINF:10.0,
0006.ts
#EXTINF:10.0,
0007.ts
#EXTINF:10.0,
0008.ts
#EXTINF:10.0,
0009.ts
#EXTINF:10.0,
0010.ts
#EXT-X-DISCONTINUITY
#EXTINF:5.0,
https://ad-cdn.example.org/promo/ad01.ts
#EXTINF:5.0,
https://ad-cdn.example.org/promo/ad02.ts
#EXTINF:5.0,
https://ad-cdn.example.org/promo/ad03.ts
#EXT-X-DISCONTINUITY
#EXTINF:10.0,
0011.ts
#EXTINF:10.0,
0012.ts
#EXT-X-ENDLIST
''';
      final res = M3u8AdRemover.stripAdsFromMediaPlaylist(
        sampleM3u8,
        baseUri: Uri.parse('https://vod.example.com/2026/ep1/index.m3u8'),
      );
      expect(res.removedSegments, 3);
      expect(res.removedSeconds, 15.0);
      expect(res.cleanedM3u8.contains('ad-cdn.example.org'), isFalse);
      expect(
        res.cleanedM3u8.contains('https://vod.example.com/2026/ep1/0001.ts'),
        isTrue,
      );
      expect(
        res.cleanedM3u8.contains('https://vod.example.com/2026/ep1/0012.ts'),
        isTrue,
      );
    },
  );

  testWidgets(
    'TerminalView cursor coordinates match active input row and column',
    (WidgetTester tester) async {
      final terminal = Terminal(maxLines: 1000);
      final viewKey = GlobalKey<TerminalViewState>();
      terminal.write('流光交互式系统终端\r\n');
      terminal.write('第二行说明文字\r\n');
      terminal.write('[root@instance data]# ls -la');

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 800,
              height: 400,
              child: TerminalView(
                terminal,
                key: viewKey,
                cursorType: TerminalCursorType.verticalBar,
                alwaysShowCursor: true,
                textScaler: TextScaler.noScaling,
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      final state = viewKey.currentState!;
      final rect = state.cursorRect;
      final cell = state.renderTerminal.cellSize;
      expect(terminal.buffer.cursorY, 2);
      expect(terminal.buffer.cursorX, 28);
      expect(rect.left, closeTo(28 * cell.width, 0.5));
      expect(rect.top, closeTo((2 * cell.height).truncateToDouble(), 1.0));
    },
  );

  test(
    'AppState.clearLibraryKind clears history and progress across restarts',
    () async {
      SharedPreferences.setMockInitialValues({});
      final state1 = AppState();
      await state1.initialize();

      const src = VodSource(
        id: 'custom_0',
        name: '测试源',
        api: 'https://example.com/api.php/provide/vod/',
        isTvBox: false,
        customIndex: 0,
      );
      const detail = VodDetail(vodId: '1001', vodName: '测试影片');

      await state1.recordWatchHistory(
        source: src,
        detail: detail,
        episodeTitle: '第1集',
        lineName: 'm3u8',
        positionSeconds: 120,
        durationSeconds: 1200,
      );
      await state1.saveVodProgress(
        sourceKey: src.id,
        vodId: detail.vodId,
        groupIndex: 0,
        episodeIndex: 0,
        episodeName: '第1集',
        positionSeconds: 120,
        durationSeconds: 1200,
      );
      expect(state1.history.length, 1);
      expect(state1.getVodProgress(src.id, detail.vodId), isNotNull);

      await state1.clearLibraryKind('history');
      expect(state1.history, isEmpty);
      expect(state1.getVodProgress(src.id, detail.vodId), isNull);

      // Simulate app restart
      final state2 = AppState();
      await state2.initialize();
      expect(state2.history, isEmpty);
      expect(state2.getVodProgress(src.id, detail.vodId), isNull);
    },
  );

  test(
    'TelegramChat, TelegramAccount, and TelegramMessage parse and preserve avatar and HD photo info',
    () {
      const sampleDataUri = 'data:image/jpeg;base64,/9j/4AAQSkZJRg==';
      final chat = TelegramChat.fromJson({
        'peer': 'channel:2616447968',
        'title': '节点通告',
        'kind': '频道',
        'avatar': sampleDataUri,
        'avatar_photo_id': '6260266222834357099',
        'avatar_dc_id': 5,
        'unread': 3,
      });
      expect(chat.avatar, sampleDataUri);
      expect(chat.avatarPhotoId, '6260266222834357099');
      expect(chat.avatarDcId, 5);
      expect(chat.hasSharpAvatar, isTrue);

      final updated = chat.copyWith(unread: 0);
      expect(updated.avatar, sampleDataUri);
      expect(updated.avatarPhotoId, '6260266222834357099');
      expect(updated.avatarDcId, 5);
      expect(updated.hasSharpAvatar, isTrue);
      expect(updated.unread, 0);

      final client = ApiClient(
        const ServerConfig(baseUrl: 'https://jp2.linsionwinwin.top:8081'),
      );
      final hdUrl = client.buildTelegramAvatarUrl(
        accountId: 'default',
        peer: chat.peer,
        photoId: chat.avatarPhotoId,
        dcId: chat.avatarDcId,
      );
      expect(
        hdUrl,
        'https://jp2.linsionwinwin.top:8081/api/telegram/avatar?account_id=default&peer=channel%3A2616447968&photo_id=6260266222834357099&dc_id=5',
      );

      final account = TelegramAccount.fromJson({
        'id': 'default',
        'name': 'Fly',
        'user_id': 8327940121,
        'avatar': sampleDataUri,
      });
      expect(account.avatar, sampleDataUri);

      final msg = TelegramMessage.fromJson({
        'id': 42,
        'sender': 'Telegram',
        'sender_avatar': sampleDataUri,
        'text': 'Hello',
        'silent': true,
      });
      expect(msg.senderAvatar, sampleDataUri);
      expect(msg.silent, isTrue);
    },
  );

  test(
    'TelegramNotificationService notifies unmuted messages and suppresses muted or silent ones',
    () async {
      SharedPreferences.setMockInitialValues({});
      final api = ApiClient(
        const ServerConfig(baseUrl: 'https://jp2.linsionwinwin.top:8081'),
      );
      String activeReadingPeer = '';
      final service = TelegramNotificationService(
        apiProvider: () => api,
        isReadingPeer:
            (accId, peer) => accId == 'default' && peer == activeReadingPeer,
        resolveChatTitle:
            (accId, peer) => peer == 'channel:1001' ? '影视更新频道' : '',
        onOpenNotification: (_, __, ___) {},
      );
      await service.setSystemNotificationsEnabled(false);

      const acc = TelegramAccount(id: 'default', name: '主账号', userId: '888888');
      final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;

      // 1. Normal unmuted incoming message -> should notify
      service.handleNotificationEventForTest(
        acc,
        TelegramNotificationEvent.fromJson({
          'account_id': 'default',
          'peer': 'channel:1001',
          'new_message': true,
          'notification_muted': false,
          'message': {
            'id': 101,
            'date': nowSec,
            'sender': '小编',
            'text': '4K 新片已发布',
            'outgoing': false,
            'silent': false,
          },
        }),
      );
      expect(service.totalUnreadNotificationCount, 1);
      expect(service.pendingNotifications.first.title, '影视更新频道');
      expect(service.pendingNotifications.first.preview, '小编：4K 新片已发布');

      // 2. Silent message (`silent: true`) -> must NOT notify or increment count
      service.handleNotificationEventForTest(
        acc,
        TelegramNotificationEvent.fromJson({
          'account_id': 'default',
          'peer': 'channel:2002',
          'chat_title': '静默推送群',
          'new_message': true,
          'notification_muted': false,
          'message': {
            'id': 202,
            'date': nowSec,
            'sender': 'Bot',
            'text': '这条是静默消息',
            'outgoing': false,
            'silent': true,
          },
        }),
      );
      expect(service.totalUnreadNotificationCount, 1);
      expect(
        service.pendingNotifications.any((n) => n.peer == 'channel:2002'),
        isFalse,
      );

      // 3. Muted chat (`notification_muted: true`) -> must NOT notify and must dismiss existing pending for that peer
      service.handleNotificationEventForTest(
        acc,
        TelegramNotificationEvent.fromJson({
          'account_id': 'default',
          'peer': 'channel:3003',
          'chat_title': '已静音大群',
          'new_message': true,
          'notification_muted': true,
          'message': {
            'id': 303,
            'date': nowSec,
            'sender': 'UserA',
            'text': '静音群消息不应提醒',
            'outgoing': false,
            'silent': false,
          },
        }),
      );
      expect(
        service.pendingNotifications.any((n) => n.peer == 'channel:3003'),
        isFalse,
      );

      // 4. Local mute toggle on channel:1001 -> dismisses existing and blocks future notifications
      await service.toggleLocalPeerMute('default', 'channel:1001');
      expect(service.totalUnreadNotificationCount, 0);
      service.handleNotificationEventForTest(
        acc,
        TelegramNotificationEvent.fromJson({
          'account_id': 'default',
          'peer': 'channel:1001',
          'new_message': true,
          'notification_muted': false,
          'message': {
            'id': 102,
            'date': nowSec,
            'sender': '小编',
            'text': '第二条消息',
            'outgoing': false,
            'silent': false,
          },
        }),
      );
      expect(service.totalUnreadNotificationCount, 0);

      // 5. Currently reading peer -> does not notify
      activeReadingPeer = 'user:5005';
      service.handleNotificationEventForTest(
        acc,
        TelegramNotificationEvent.fromJson({
          'account_id': 'default',
          'peer': 'user:5005',
          'chat_title': 'Alice',
          'new_message': true,
          'notification_muted': false,
          'message': {
            'id': 501,
            'date': nowSec,
            'sender': 'Alice',
            'text': '正在阅读中的会话不弹窗',
            'outgoing': false,
            'silent': false,
          },
        }),
      );
      expect(service.totalUnreadNotificationCount, 0);
      service.dispose();
    },
  );

  test(
    'ProxySubscriptionParser parses Base64, Clash YAML, and URI subscriptions',
    () {
      final ssUser = base64Url
          .encode(utf8.encode('aes-256-gcm:pass123'))
          .replaceAll('=', '');
      final vmessJson = base64Encode(
        utf8.encode(
          jsonEncode({
            'v': '2',
            'ps': '日本 IPLC 01',
            'add': 'jp1.liangxin.xyz',
            'port': '443',
            'id': '11111111-2222-3333-4444-555555555555',
            'net': 'ws',
            'tls': 'tls',
            'sni': 'jp1.liangxin.xyz',
          }),
        ),
      );
      final rawUriList = [
        'ss://$ssUser@hk1.liangxin.xyz:8388#%E9%A6%99%E6%B8%AF%20BGP%2001',
        'trojan://secretpass@sg1.liangxin.xyz:443?sni=sg1.liangxin.xyz&allowInsecure=1#%E6%96%B0%E5%8A%A0%E5%9D%A1%2001',
        'vmess://$vmessJson',
        'socks5://user:pwd@127.0.0.1:1080#%E6%9C%AC%E5%9C%B0SOCKS5',
      ].join('\n');

      final b64Payload = base64Encode(utf8.encode(rawUriList));
      final parsedFromB64 = ProxySubscriptionParser.parseSubscriptionContent(
        b64Payload,
        subscriptionId: 'sub_liangxin_default',
      );
      expect(parsedFromB64.length, 4);
      expect(parsedFromB64[0].protocol, 'ss');
      expect(parsedFromB64[0].name, '香港 BGP 01');
      expect(parsedFromB64[0].regionFlag, '🇭🇰');
      expect(parsedFromB64[1].protocol, 'trojan');
      expect(parsedFromB64[1].regionFlag, '🇸🇬');
      expect(parsedFromB64[2].protocol, 'vmess');
      expect(parsedFromB64[2].regionFlag, '🇯🇵');
      expect(parsedFromB64[3].protocol, 'socks5');

      const clashYaml = '''
proxies:
  - { name: "🇭🇰 香港 IEPL 01", type: ss, server: hk.liangxin.xyz, port: 8388, cipher: aes-256-gcm, password: " secret " }
  - name: "🇺🇸 美国 GIA 02"
    type: trojan
    server: us.liangxin.xyz
    port: 443
    password: "trojan_password"
    sni: us.liangxin.xyz
''';
      final parsedFromClash = ProxySubscriptionParser.parseSubscriptionContent(
        clashYaml,
        subscriptionId: 'sub_liangxin_default',
      );
      expect(parsedFromClash.length, 2);
      expect(parsedFromClash[0].protocol, 'ss');
      expect(parsedFromClash[0].server, 'hk.liangxin.xyz');
      expect(parsedFromClash[1].protocol, 'trojan');
      expect(parsedFromClash[1].server, 'us.liangxin.xyz');

      final userInfo = ProxySubscriptionParser.parseUserInfoHeader({
        'Subscription-Userinfo':
            'upload=1073741824; download=4294967296; total=107374182400; expire=1893456000',
      });
      expect(userInfo.upload, 1073741824);
      expect(userInfo.download, 4294967296);
      expect(userInfo.total, 107374182400);
      expect(userInfo.expire, 1893456000);
    },
  );

  test(
    'ProxyRoutingService supports enable toggle, liangxin subscription, manual vs autoFastest, and scenario routing',
    () async {
      SharedPreferences.setMockInitialValues({});
      final proxySvc = ProxyRoutingService();
      await proxySvc.initialize();

      // 1. Default liangxin.xyz subscription is pre-configured
      expect(proxySvc.subscriptions, isNotEmpty);
      expect(proxySvc.subscriptions.first.url, kDefaultLiangxinSubscriptionUrl);
      expect(proxySvc.proxyEnabled, isFalse);

      // 2. Import 3 nodes with different latencies
      await proxySvc.upsertManualNode(
        const ProxyNode(
          id: 'node_hk_slow',
          name: '香港节点 A',
          protocol: 'http',
          server: '10.0.0.1',
          port: 8080,
          latencyMs: 260,
        ),
        testLatency: false,
      );
      await proxySvc.upsertManualNode(
        const ProxyNode(
          id: 'node_jp_fast',
          name: '日本节点 B',
          protocol: 'http',
          server: '10.0.0.2',
          port: 8080,
          latencyMs: 38,
        ),
        testLatency: false,
      );
      await proxySvc.upsertManualNode(
        const ProxyNode(
          id: 'node_sg_mid',
          name: '新加坡节点 C',
          protocol: 'http',
          server: '10.0.0.3',
          port: 8080,
          latencyMs: 95,
        ),
        testLatency: false,
      );

      // 3. In autoFastest mode, fastestNode and activeNode automatically resolve to 38ms Japan node
      await proxySvc.setSelectionMode(ProxySelectionMode.autoFastest);
      expect(proxySvc.fastestNode?.id, 'node_jp_fast');
      expect(proxySvc.activeNode?.id, 'node_jp_fast');

      // 4. Switch to manual mode and lock Singapore node
      await proxySvc.selectNode('node_sg_mid', switchToManual: true);
      expect(proxySvc.selectionMode, ProxySelectionMode.manual);
      expect(proxySvc.activeNode?.id, 'node_sg_mid');

      // 5. When proxyEnabled is false, followGlobal scenarios route via direct
      expect(
        proxySvc.resolveEffectiveRoute(RequestScenario.vodApi),
        ScenarioRouteMode.direct,
      );

      // 6. Enable proxy master switch -> followGlobal scenarios now route via proxyNode
      await proxySvc.setProxyEnabled(true);
      expect(proxySvc.proxyEnabled, isTrue);
      expect(
        proxySvc.resolveEffectiveRoute(RequestScenario.vodApi),
        ScenarioRouteMode.proxyNode,
      );
      expect(
        proxySvc.resolveFindProxyDirective(
          RequestScenario.vodApi,
          Uri.parse('https://cms.example.com/api.php/provide/vod/'),
        ),
        'PROXY 10.0.0.3:8080; DIRECT',
      );

      // 7. Scenario-specific routing rules & dedicated node per scenario
      await proxySvc.updateScenarioRule(
        RequestScenario.liveStream,
        mode: ScenarioRouteMode.direct,
      );
      await proxySvc.updateScenarioRule(
        RequestScenario.telegram,
        mode: ScenarioRouteMode.proxyNode,
        specificNodeId: 'node_jp_fast',
      );
      await proxySvc.updateScenarioRule(
        RequestScenario.vodStream,
        mode: ScenarioRouteMode.smartAuto,
      );

      expect(
        proxySvc.resolveEffectiveRoute(RequestScenario.liveStream),
        ScenarioRouteMode.direct,
      );
      expect(
        proxySvc.resolveNodeForScenario(RequestScenario.telegram)?.id,
        'node_jp_fast',
      );
      // Smart mode: domestic .cn bypasses proxy, overseas domain uses proxy
      expect(
        proxySvc.resolveEffectiveRoute(
          RequestScenario.vodStream,
          targetUri: Uri.parse('https://cdn.qq.com/stream.m3u8'),
        ),
        ScenarioRouteMode.direct,
      );
      expect(
        proxySvc.resolveEffectiveRoute(
          RequestScenario.vodStream,
          targetUri: Uri.parse(
            'https://raw.githubusercontent.com/demo/live.m3u8',
          ),
        ),
        ScenarioRouteMode.proxyNode,
      );

      proxySvc.dispose();
    },
  );

  testWidgets(
    'ProxyServerScreen renders subscriptions and saves subscription dialog cleanly',
    (WidgetTester tester) async {
      SharedPreferences.setMockInitialValues({});
      final appState = AppState();
      await appState.proxyService.initialize();
      await appState.setThemeId('daylight_clean');

      await tester.pumpWidget(
        MaterialApp(
          theme: VideoPlatformTheme.buildTheme(),
          home: Scaffold(body: ProxyServerScreen(appState: appState)),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.text('代理订阅源管理'), findsOneWidget);
      expect(find.text('1 个订阅'), findsOneWidget);
      expect(find.textContaining('良心云'), findsWidgets);

      // Open 新增订阅链接 dialog, focus & enter a 2nd subscription URL, and save
      await tester.tap(find.text('新增订阅链接'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      final textFields = find.descendant(
        of: find.byType(AlertDialog),
        matching: find.byType(TextField),
      );
      await tester.tap(textFields.at(0));
      await tester.pump();
      await tester.enterText(textFields.at(0), '备用机场订阅');
      await tester.tap(textFields.at(1));
      await tester.pump();
      await tester.enterText(textFields.at(1), 'https://example.com/sub2');
      await tester.pump();

      await tester.tap(find.text('保存并拉取订阅'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pump(const Duration(milliseconds: 350));

      expect(find.text('2 个订阅'), findsOneWidget);
      expect(find.text('备用机场订阅'), findsOneWidget);
      expect(find.text('https://example.com/sub2'), findsOneWidget);

      // Simulate desktop mouse hover & click on the edit subscription icon button
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      await tester.pump();

      final editBtn = find.byIcon(Icons.edit_outlined).first;
      await mouse.moveTo(tester.getCenter(editBtn));
      await tester.pump(const Duration(milliseconds: 100));
      await tester.tap(editBtn);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      final editSaveBtn = find.text('保存并拉取订阅');
      await mouse.moveTo(tester.getCenter(editSaveBtn));
      await tester.pump();
      await tester.tap(editSaveBtn);
      await tester.pump();
      await mouse.moveTo(const Offset(200, 200));
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pump(const Duration(milliseconds: 350));

      expect(find.text('2 个订阅'), findsOneWidget);
      expect(find.text('备用机场订阅'), findsOneWidget);

      await mouse.removePointer();
      appState.dispose();
    },
  );

  test(
    'ProxyNode filters info nodes and fastestNode ranks by real tunnel effectiveScore',
    () async {
      SharedPreferences.setMockInitialValues({});
      final svc = ProxyRoutingService();
      await svc.initialize();

      // Fake informational node with misleading 5ms ping must never be chosen
      await svc.upsertManualNode(
        const ProxyNode(
          id: 'node_info_fake',
          name: '剩余流量：888 GB',
          protocol: 'ss',
          server: '1.1.1.1',
          port: 443,
          latencyMs: 5,
          tcpPingMs: 5,
          speedKbps: 5000,
        ),
        testLatency: false,
      );

      // Relay node with low entry TCP ping (15ms) but congested outbound tunnel (850ms, 30 KB/s)
      await svc.upsertManualNode(
        const ProxyNode(
          id: 'node_congested_relay',
          name: '香港中转-拥塞节点',
          protocol: 'trojan',
          server: '2.2.2.2',
          port: 443,
          tcpPingMs: 15,
          latencyMs: 850,
          speedKbps: 30,
        ),
        testLatency: false,
      );

      // Fast real tunnel node (180ms tunnel TTFB, 2400 KB/s throughput)
      await svc.upsertManualNode(
        const ProxyNode(
          id: 'node_real_fast',
          name: '日本BGP-高速节点',
          protocol: 'ss',
          server: '3.3.3.3',
          port: 8388,
          tcpPingMs: 42,
          latencyMs: 180,
          speedKbps: 2400,
        ),
        testLatency: false,
      );

      await svc.setSelectionMode(ProxySelectionMode.autoFastest);
      expect(
        svc.nodes.firstWhere((n) => n.id == 'node_info_fake').isInfoNode,
        isTrue,
      );
      expect(svc.fastestNode?.id, 'node_real_fast');
      expect(svc.activeNode?.id, 'node_real_fast');
      expect(svc.fastestNode?.speedLabel, '2.3 MB/s');

      svc.dispose();
    },
  );

  test(
    'Sticky autoFastest keeps current smooth node and only switches when lagging or stalled',
    () async {
      SharedPreferences.setMockInitialValues({});
      final svc = ProxyRoutingService();
      await svc.initialize();

      // Node A: currently smooth & healthy (120ms, 1500 KB/s)
      await svc.upsertManualNode(
        const ProxyNode(
          id: 'node_smooth_current',
          name: '新加坡-稳定节点A',
          protocol: 'ss',
          server: '10.10.0.1',
          port: 8388,
          tcpPingMs: 35,
          latencyMs: 120,
          speedKbps: 1500,
        ),
        testLatency: false,
      );

      await svc.setSelectionMode(ProxySelectionMode.autoFastest);
      // Lock onto node_smooth_current in autoFastest mode
      await svc.selectNode('node_smooth_current', switchToManual: false);
      expect(svc.selectionMode, ProxySelectionMode.autoFastest);
      expect(svc.activeNode?.id, 'node_smooth_current');

      // Node B arrives with an even faster score (45ms, 3800 KB/s)
      await svc.upsertManualNode(
        const ProxyNode(
          id: 'node_faster_candidate',
          name: '日本-超快节点B',
          protocol: 'ss',
          server: '10.10.0.2',
          port: 8388,
          tcpPingMs: 20,
          latencyMs: 45,
          speedKbps: 3800,
        ),
        testLatency: false,
      );

      // fastestNode is Node B, but activeNode MUST stay on Node A because Node A is smooth (not lagging)!
      expect(svc.fastestNode?.id, 'node_faster_candidate');
      expect(svc.activeNode?.id, 'node_smooth_current');

      // Now simulate playback lag / buffering on the current node -> immediately fails over to Node B!
      await svc.reportActiveNodeLag(reason: '视频缓冲卡顿');
      expect(svc.activeNode?.id, 'node_faster_candidate');

      svc.dispose();
    },
  );

  test(
    'LocalProxyTunnelBridge /__m3u8_proxy__ HLS stream relay resolves M3U8 and streams TS segments via pooled proxy client',
    () async {
      final prevHttpOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = prevHttpOverrides);
      // 1. Start a mock origin HLS server
      final originServer = await HttpServer.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      final originPort = originServer.port;
      originServer.listen((HttpRequest req) async {
        if (req.uri.path == '/master.m3u8') {
          req.response.headers.contentType = ContentType(
            'application',
            'vnd.apple.mpegurl',
            charset: 'utf-8',
          );
          req.response.write(
            '#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=2000000\n/sub/index.m3u8\n',
          );
          await req.response.close();
        } else if (req.uri.path == '/sub/index.m3u8') {
          req.response.headers.contentType = ContentType(
            'application',
            'vnd.apple.mpegurl',
            charset: 'utf-8',
          );
          req.response.write(
            '#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:4\n#EXTINF:4.0,\nseg001.ts\n#EXT-X-ENDLIST\n',
          );
          await req.response.close();
        } else if (req.uri.path == '/sub/seg001.ts') {
          req.response.headers.contentType = ContentType('video', 'mp2t');
          req.response.add(List<int>.filled(1024, 0x47));
          await req.response.close();
        } else {
          req.response.statusCode = 404;
          await req.response.close();
        }
      });

      // 2. Start a mock SOCKS5 proxy node that forwards to originServer
      final socksServer = await ServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      final activeSocksSockets = <Socket>[];
      socksServer.listen((Socket client) async {
        activeSocksSockets.add(client);
        final rx = <int>[];
        var stage = 0;
        Socket? upstream;
        client.listen((chunk) async {
          try {
            if (stage == 2 && upstream != null) {
              upstream!.add(chunk);
              return;
            }
            rx.addAll(chunk);
            if (stage == 0 && rx.length >= 3) {
              rx.clear();
              stage = 1;
              client.add(const [0x05, 0x00]);
            } else if (stage == 1 && rx.length >= 7) {
              final hostLen = rx[4];
              if (rx.length >= 5 + hostLen + 2) {
                final host = utf8.decode(rx.sublist(5, 5 + hostLen));
                final port = (rx[5 + hostLen] << 8) | rx[5 + hostLen + 1];
                rx.removeRange(0, 5 + hostLen + 2);
                try {
                  upstream = await Socket.connect(host, port);
                  activeSocksSockets.add(upstream!);
                } catch (_) {
                  client.destroy();
                  return;
                }
                stage = 2;
                client.add(const [0x05, 0x00, 0x00, 0x01, 127, 0, 0, 1, 0, 0]);
                if (rx.isNotEmpty) {
                  upstream!.add(List<int>.from(rx));
                  rx.clear();
                }
                upstream!.listen(
                  (d) => client.add(d),
                  onDone: () => client.destroy(),
                  onError: (_) => client.destroy(),
                );
              }
            }
          } catch (_) {
            client.destroy();
          }
        }, onError: (_) => client.destroy());
      });

      SharedPreferences.setMockInitialValues({});
      final svc = ProxyRoutingService();
      await svc.initialize();
      await svc.upsertManualNode(
        ProxyNode(
          id: 'node_local_socks',
          name: '本地测试SOCKS5',
          protocol: 'socks5',
          server: '127.0.0.1',
          port: socksServer.port,
          latencyMs:
              1120, // > 950ms should still be considered healthy and locked!
          speedKbps: 500,
        ),
        testLatency: false,
      );
      await svc.setSelectionMode(ProxySelectionMode.autoFastest);
      await svc.setProxyEnabled(true);

      expect(svc.isNodeHealthyAndSmooth(svc.activeNode!), isTrue);
      expect(svc.selectedNodeId, 'node_local_socks');

      final masterUrl = 'http://127.0.0.1:$originPort/master.m3u8';
      final relayedUrl = await svc.resolveProxiedStreamUrl(
        RequestScenario.vodStream,
        masterUrl,
        headers: const {'Referer': 'https://vod.example.com/'},
        cleanM3u8Ads: true,
      );
      expect(relayedUrl, contains('/__m3u8_proxy__/playlist.m3u8'));

      // Fetch the relayed M3U8 playlist
      final hc = HttpClient();
      final m3u8Req = await hc.getUrl(Uri.parse(relayedUrl));
      final m3u8Resp = await m3u8Req.close();
      expect(m3u8Resp.statusCode, 200);
      final m3u8Text = await utf8.decoder.bind(m3u8Resp).join();
      expect(m3u8Text, contains('#EXTINF:4.0,'));
      expect(m3u8Text, contains('/__m3u8_proxy__/segment.ts'));

      // Extract the rewritten segment URL and fetch it through the relay
      final segLine = m3u8Text
          .split('\n')
          .map((l) => l.trim())
          .firstWhere((l) => l.startsWith('http://127.0.0.1:'));
      final segReq = await hc.getUrl(Uri.parse(segLine));
      final segResp = await segReq.close();
      expect(segResp.statusCode, 200);
      final segBytes = await segResp.fold<List<int>>(
        <int>[],
        (a, b) => a..addAll(b),
      );
      expect(segBytes.length, 1024);
      expect(segBytes.first, 0x47);

      hc.close(force: true);
      svc.dispose();
      for (final s in activeSocksSockets) {
        s.destroy();
      }
      await socksServer.close();
      await originServer.close(force: true);
    },
  );

  test(
    'TelegramMessage parses selection/inline buttons and TelegramChat tracks readOutboxMaxId for sent files',
    () {
      // 1. Parse message with 2D inline keyboard buttons (callback, url, text, unsupported)
      final msg = TelegramMessage.fromJson({
        'id': 801,
        'date': 1700000100,
        'sender': 'ResourceBot',
        'text': '请选择清晰度或打开链接：',
        'outgoing': false,
        'reply_to_id': 799,
        'text_links': [
          {'offset': 0, 'length': 5, 'url': 'https://t.me/example_channel/12'},
        ],
        'buttons': [
          [
            {'text': '🎬 4K HDR', 'kind': 'callback', 'token': 'cb_4k'},
            {'text': '📺 1080P', 'kind': 'callback', 'token': 'cb_1080p'},
          ],
          [
            {'text': '🔗 打开直链', 'kind': 'url', 'url': 'https://example.com/dl'},
            {'text': '下一页', 'kind': 'text', 'token': 'txt_next'},
            {'text': '支付按钮', 'kind': 'buy'},
          ],
        ],
      });

      expect(msg.id, 801);
      expect(msg.replyToId, 799);
      expect(msg.links, contains('https://t.me/example_channel/12'));
      expect(msg.hasButtons, isTrue);
      expect(msg.buttons.length, 2);
      expect(msg.buttons[0].length, 2);
      expect(msg.buttons[0][0].text, '🎬 4K HDR');
      expect(msg.buttons[0][0].kind, 'callback');
      expect(msg.buttons[0][0].token, 'cb_4k');
      expect(msg.buttons[0][0].isInteractive, isTrue);
      expect(msg.buttons[0][0].isSupported, isTrue);

      expect(msg.buttons[1][0].isUrl, isTrue);
      expect(msg.buttons[1][0].url, 'https://example.com/dl');
      expect(msg.buttons[1][1].kind, 'text');
      expect(msg.buttons[1][1].isInteractive, isTrue);
      expect(msg.buttons[1][2].isSupported, isFalse);

      // 2. Parse button callback action response with updated message
      final actionRes = TelegramButtonActionResult.fromJson({
        'notice': '已切换至 4K HDR 资源列表',
        'alert': true,
        'url': 'https://t.me/example_channel/99',
        'message': {
          'id': 801,
          'date': 1700000105,
          'sender': 'ResourceBot',
          'text': '已选择：🎬 4K HDR',
          'buttons': [
            [
              {'text': '✅ 4K HDR (当前)', 'kind': 'callback', 'token': 'cb_4k'},
            ],
          ],
        },
      });
      expect(actionRes.notice, '已切换至 4K HDR 资源列表');
      expect(actionRes.alert, isTrue);
      expect(actionRes.url, 'https://t.me/example_channel/99');
      expect(actionRes.message?.text, '已选择：🎬 4K HDR');
      expect(actionRes.message?.buttons.first.first.text, '✅ 4K HDR (当前)');

      // 3. Sent file message without text caption + read_outbox_max_id tracking
      final sentFileMsg = TelegramMessage.fromJson({
        'id': 950,
        'date': 1700000200,
        'text': '',
        'outgoing': true,
        'attachment': {
          'kind': 'file',
          'file_name': 'archive_2026.zip',
          'size': 10485760,
          'mime_type': 'application/zip',
        },
      });
      expect(sentFileMsg.outgoing, isTrue);
      expect(sentFileMsg.text, isEmpty);
      expect(sentFileMsg.attachment?.displayName, 'archive_2026.zip');

      // Before recipient reads (read_outbox_max_id = 900 < 950)
      final chatUnread = TelegramChat.fromJson({
        'peer': 'user:12345',
        'title': 'Alice',
        'read_outbox_max_id': 900,
      });
      expect(chatUnread.readOutboxMaxId, 900);
      expect(sentFileMsg.id <= chatUnread.readOutboxMaxId, isFalse);

      // After SSE read_outbox_max_id update (read_outbox_max_id = 950 >= 950)
      final sseEvent = TelegramNotificationEvent.fromJson({
        'account_id': 'default',
        'peer': 'user:12345',
        'read_outbox_max_id': 950,
      });
      expect(sseEvent.readOutboxMaxId, 950);
      final chatRead = chatUnread.copyWith(
        readOutboxMaxId: sseEvent.readOutboxMaxId,
      );
      expect(sentFileMsg.id <= chatRead.readOutboxMaxId, isTrue);
    },
  );

  test(
    'TelegramAttachment parses official music metadata vs voice messages and builds file-content URL',
    () {
      // 1. Music track with explicit ID3 title & performer
      final musicWithId3 = TelegramAttachment.fromJson({
        'kind': 'audio',
        'file_name': 'track01.mp3',
        'title': '夜曲',
        'performer': '周杰伦',
        'duration': 226,
        'size': 9437184,
        'mime_type': 'audio/mpeg',
        'has_thumbnail': true,
      });
      expect(musicWithId3.isAudio, isTrue);
      expect(musicWithId3.isMusic, isTrue);
      expect(musicWithId3.isVoiceMessage, isFalse);
      expect(musicWithId3.musicTitle, '夜曲');
      expect(musicWithId3.musicPerformer, '周杰伦');
      expect(musicWithId3.hasThumbnail, isTrue);

      // 2. Music file without ID3 tags but with "Artist - Title.flac" filename
      final musicFromFilename = TelegramAttachment.fromJson({
        'kind': 'file',
        'file_name': '陈奕迅 - 富士山下.flac',
        'duration': 259,
        'size': 28311552,
        'mime_type': 'audio/flac',
      });
      expect(musicFromFilename.isAudio, isTrue);
      expect(musicFromFilename.isMusic, isTrue);
      expect(musicFromFilename.isVoiceMessage, isFalse);
      expect(musicFromFilename.musicTitle, '富士山下');
      expect(musicFromFilename.musicPerformer, '陈奕迅');

      // 3. Telegram voice note (.ogg without title/performer)
      final voiceNote = TelegramAttachment.fromJson({
        'kind': 'audio',
        'file_name': 'audio_2026-11-14_13-20-00.ogg',
        'duration': 12,
        'size': 49152,
        'mime_type': 'audio/ogg',
      });
      expect(voiceNote.isAudio, isTrue);
      expect(voiceNote.isVoiceMessage, isTrue);
      expect(voiceNote.isMusic, isFalse);

      // 4. Streaming endpoint URL (/api/telegram/file-content)
      final client = ApiClient(
        const ServerConfig(baseUrl: 'https://jp2.linsionwinwin.top:8081'),
      );
      expect(
        client.buildTelegramFileContentUrl(
          accountId: 'default',
          peer: 'channel:10086',
          messageId: 512,
        ),
        'https://jp2.linsionwinwin.top:8081/api/telegram/file-content?account_id=default&peer=channel%3A10086&message_id=512',
      );
    },
  );

  test(
    'TVBox spider items, inline @Referer headers, and fallback categories parse accurately',
    () {
      // 1. TVBox recommendation item with `vod_id: null` (e.g. `csp_DouDouGuard`)
      final doudouResp = VodListResponse.fromJson({
        'code': 0,
        'list': [
          {
            'vod_id': null,
            'vod_name': '后会友期',
            'vod_pic':
                'https://img3.doubanio.com/view/photo/s_ratio_poster/public/p2936933522.jpg@Referer=https://api.douban.com/@User-Agent=Mozilla/5.0',
            'vod_remarks': '豆瓣 8.4',
          },
        ],
        'class': [
          {'type_id': '热播电影', 'type_name': '热播电影'},
          {'type_id': '热播剧集', 'type_name': '热播剧集'},
        ],
      });
      expect(doudouResp.items.length, 1);
      expect(doudouResp.items.first.vodId, 'msearch:后会友期');
      expect(doudouResp.items.first.isSearchJumpItem, isTrue);
      expect(doudouResp.categories.length, 2);

      // 2. Inline `@Referer=` and `@User-Agent=` header extraction
      final split = ApiClient.splitTvboxUrlAndHeaders(
        doudouResp.items.first.vodPic,
      );
      expect(
        split.cleanUrl,
        'https://img3.doubanio.com/view/photo/s_ratio_poster/public/p2936933522.jpg',
      );
      expect(split.headers['Referer'], 'https://api.douban.com/');
      expect(split.headers['User-Agent'], 'Mozilla/5.0');

      // 3. Fallback category extraction when `class` is omitted on direct `ac=detail`
      final detailOnlyResp = VodListResponse.fromJson({
        'code': 1,
        'list': [
          {
            'vod_id': 1001,
            'vod_name': '测试动作片',
            'type_id': 6,
            'type_name': '动作片',
          },
          {
            'vod_id': 1002,
            'vod_name': '测试欧美剧',
            'type_id': 15,
            'type_name': '欧美剧',
          },
        ],
      });
      expect(detailOnlyResp.categories.length, 2);
      expect(detailOnlyResp.categories.first.typeName, '动作片');
      expect(detailOnlyResp.categories.last.typeName, '欧美剧');

      // 4. VodDetail.parsePlayGroups preserves raw URLs that contain `$` after `://`
      final groups = VodDetail.parsePlayGroups(
        '专线',
        r'第01集$https://cdn.example.com/v1/play$hd.m3u8#https://cdn.example.com/v1/ep2$sd.m3u8',
      );
      expect(groups.length, 1);
      expect(groups.first.episodes.length, 2);
      expect(groups.first.episodes[0].title, '第01集');
      expect(
        groups.first.episodes[0].rawUrl,
        r'https://cdn.example.com/v1/play$hd.m3u8',
      );
      expect(groups.first.episodes[1].title, '第 2 集');
      expect(
        groups.first.episodes[1].rawUrl,
        r'https://cdn.example.com/v1/ep2$sd.m3u8',
      );
    },
  );

  test(
    'VideoDownloadSpeedBadge formats download speed and LocalProxyTunnelBridge tracks downstream throughput',
    () {
      expect(VideoDownloadSpeedBadge.formatBytesPerSecond(0), '↓ 0 KB/s');
      expect(
        VideoDownloadSpeedBadge.formatBytesPerSecond(512 * 1024),
        '↓ 512 KB/s',
      );
      expect(
        VideoDownloadSpeedBadge.formatBytesPerSecond(2.5 * 1024 * 1024),
        '↓ 2.50 MB/s',
      );
      expect(
        VideoDownloadSpeedBadge.formatBytesPerSecond(15.4 * 1024 * 1024),
        '↓ 15.4 MB/s',
      );

      LocalProxyTunnelBridge.recordDownstreamBytes(300 * 1024);
      expect(
        LocalProxyTunnelBridge.recentDownstreamBytesPerSecond,
        greaterThan(100 * 1024),
      );
    },
  );

  testWidgets(
    'VideoProxyNodeSelector dropdown switches proxy nodes and direct mode on video playback screen',
    (WidgetTester tester) async {
      SharedPreferences.setMockInitialValues({});
      final svc = ProxyRoutingService();
      await svc.initialize();
      await svc.upsertManualNode(
        const ProxyNode(
          id: 'node_jp_1',
          name: '日本高速节点01',
          protocol: 'vless',
          server: '127.0.0.1',
          port: 10001,
          latencyMs: 58,
        ),
        testLatency: false,
      );
      await svc.upsertManualNode(
        const ProxyNode(
          id: 'node_sg_2',
          name: '新加坡专线节点02',
          protocol: 'ss',
          server: '127.0.0.1',
          port: 10002,
          latencyMs: 85,
        ),
        testLatency: false,
      );

      String? lastSwitchNotice;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Center(
              child: VideoProxyNodeSelector(
                proxyService: svc,
                scenario: RequestScenario.vodStream,
                onProxyChanged: (msg) => lastSwitchNotice = msg,
              ),
            ),
          ),
        ),
      );

      // Initially proxy is disabled -> shows "代理: 直连"
      expect(find.text('代理: 直连'), findsOneWidget);

      // Open dropdown menu and select "新加坡专线节点02"
      await tester.tap(find.byType(VideoProxyNodeSelector));
      await tester.pumpAndSettle();
      expect(find.textContaining('日本高速节点01'), findsWidgets);
      expect(find.textContaining('新加坡专线节点02'), findsOneWidget);

      await tester.tap(find.textContaining('新加坡专线节点02'));
      await tester.pumpAndSettle();

      expect(svc.proxyEnabled, isTrue);
      expect(svc.activeNode?.id, 'node_sg_2');
      expect(lastSwitchNotice, contains('新加坡专线节点02'));
      expect(find.textContaining('新加坡专线节点02'), findsOneWidget);

      svc.dispose();
    },
  );

  test(
    'LocalProxyTunnelBridge concurrently prefetches HLS segments across multiple connections',
    () async {
      SharedPreferences.setMockInitialValues({});
      final prevHttpOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = prevHttpOverrides);
      final fetchedSegmentsOnOrigin = <String>[];
      final originServer = await HttpServer.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      final originPort = originServer.port;

      originServer.listen((HttpRequest req) async {
        if (req.uri.path == '/vod/index.m3u8') {
          req.response.headers.contentType = ContentType(
            'application',
            'vnd.apple.mpegurl',
            charset: 'utf-8',
          );
          req.response.write(
            '#EXTM3U\n'
            '#EXT-X-VERSION:3\n'
            '#EXT-X-TARGETDURATION:4\n'
            '#EXTINF:4.0,\n'
            'seg_0.ts\n'
            '#EXTINF:4.0,\n'
            'seg_1.ts\n'
            '#EXTINF:4.0,\n'
            'seg_2.ts\n'
            '#EXTINF:4.0,\n'
            'seg_3.ts\n'
            '#EXTINF:4.0,\n'
            'seg_4.ts\n'
            '#EXT-X-ENDLIST\n',
          );
          await req.response.close();
          return;
        }
        if (req.uri.path.endsWith('.ts')) {
          fetchedSegmentsOnOrigin.add(req.uri.path);
          final payload = List<int>.filled(2048, 0x47);
          req.response.headers.contentType = ContentType('video', 'mp2t');
          req.response.contentLength = payload.length;
          req.response.add(payload);
          await req.response.close();
          return;
        }
        req.response.statusCode = 404;
        await req.response.close();
      });

      final bridge = LocalProxyTunnelBridge(resolveDefaultNode: () => null);
      addTearDown(bridge.stop);
      expect(await bridge.ensureStarted(), greaterThan(0));

      final m3u8Url = 'http://127.0.0.1:$originPort/vod/index.m3u8';
      final relayedUrl = bridge.buildStreamRelayUrl(
        targetUrl: m3u8Url,
        forceDirect: true,
      );
      expect(relayedUrl, contains('/__m3u8_proxy__/playlist.m3u8'));
      expect(relayedUrl, contains('direct=1'));

      final hc = HttpClient();
      final m3u8Req = await hc.getUrl(Uri.parse(relayedUrl));
      final m3u8Resp = await m3u8Req.close();
      expect(m3u8Resp.statusCode, 200);
      final m3u8Text = await utf8.decoder.bind(m3u8Resp).join();
      final segUrls =
          m3u8Text
              .split('\n')
              .map((l) => l.trim())
              .where((l) => l.startsWith('http://127.0.0.1:'))
              .toList();
      expect(segUrls.length, 5);

      // Wait briefly for the 4 concurrent prefetch workers to finish downloading seg_0..seg_3
      for (var i = 0; i < 20; i++) {
        if (bridge.prefetchedSegmentCount >= 4) break;
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
      expect(bridge.prefetchedSegmentCount, greaterThanOrEqualTo(4));
      expect(fetchedSegmentsOnOrigin.length, greaterThanOrEqualTo(4));

      // Request seg_0 from the local relay -> should be served immediately from memory cache!
      final seg0Req = await hc.getUrl(Uri.parse(segUrls[0]));
      final seg0Resp = await seg0Req.close();
      expect(seg0Resp.statusCode, 200);
      expect(seg0Resp.headers.value('x-multithread-cache'), 'HIT');
      final seg0Bytes = await seg0Resp.fold<List<int>>(
        <int>[],
        (a, b) => a..addAll(b),
      );
      expect(seg0Bytes.length, 2048);

      hc.close(force: true);
      await originServer.close(force: true);
    },
  );

  test(
    'resolveVodPlayback resolves direct TVBox m3u8 in 0ms and probeVodStreamPlayableFast detects playability',
    () async {
      final prevHttpOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = prevHttpOverrides);
      final originServer = await HttpServer.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      originServer.listen((HttpRequest req) async {
        if (req.uri.path == '/fast/stream.m3u8') {
          req.response.statusCode = 200;
          req.response.write('#EXTM3U\n');
          await req.response.close();
          return;
        }
        req.response.statusCode = 404;
        await req.response.close();
      });

      final api = ApiClient(
        ServerConfig(
          baseUrl: 'http://127.0.0.1:${originServer.port}',
          preferDirectPlayback: true,
        ),
      );
      const tvboxSource = VodSource(
        id: 'tvbox_0_2',
        name: '玩偶哥哥',
        api: 'csp_WoGG',
        isTvBox: true,
        tvboxSiteIndex: 2,
        tvboxSourceIndex: 0,
        tvboxType:
            3, // Spider source whose detail already returned a direct .m3u8 URL
      );

      final streamUrl =
          'http://127.0.0.1:${originServer.port}/fast/stream.m3u8@Referer=https://example.com/';
      final sw = Stopwatch()..start();
      final resolved = await api.resolveVodPlayback(
        tvboxSource,
        playGroup: '线路1',
        episodeUrl: streamUrl,
      );
      sw.stop();

      expect(sw.elapsedMilliseconds, lessThan(30));
      expect(
        resolved.directUrl,
        'http://127.0.0.1:${originServer.port}/fast/stream.m3u8',
      );
      expect(resolved.headers['Referer'], 'https://example.com/');

      final fastOk = await api.probeVodStreamPlayableFast(
        resolved.directUrl,
        resolved.headers,
      );
      expect(fastOk.ok, isTrue);

      final deadProbe = await api.probeVodStreamPlayableFast(
        'http://127.0.0.1:${originServer.port}/dead/404.m3u8',
        const {},
      );
      expect(deadProbe.ok, isFalse);

      await originServer.close(force: true);
    },
  );

  testWidgets(
    'MobileEdgeSwipeBack triggers onBack when swiping right from left edge and ignores center swipes',
    (WidgetTester tester) async {
      int backCount = 0;
      await tester.binding.setSurfaceSize(const Size(390, 844));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(
        MaterialApp(
          home: MobileEdgeSwipeBack(
            onBack: () => backCount++,
            child: const Scaffold(body: Center(child: Text('Test Content'))),
          ),
        ),
      );

      // 1. Swiping from center (x = 180) should NOT trigger back
      await tester.timedDragFrom(
        const Offset(180, 400),
        const Offset(120, 0),
        const Duration(milliseconds: 180),
      );
      await tester.pumpAndSettle();
      expect(backCount, 0);

      // 2. Swiping right from left edge (x = 12 -> +100px) SHOULD trigger back
      await tester.timedDragFrom(
        const Offset(12, 400),
        const Offset(100, 0),
        const Duration(milliseconds: 180),
      );
      await tester.pumpAndSettle();
      expect(backCount, 1);
    },
  );

  test(
    'TelegramChat computes conversationActionType and conversationActionLabel accurately',
    () {
      final channelChat = TelegramChat.fromJson(const {
        'peer': 'channel:100123',
        'title': '测试频道',
        'kind': '频道',
        'broadcast': true,
      });
      expect(channelChat.conversationActionType, 'leave');
      expect(channelChat.conversationActionLabel, '退出频道');

      final supergroupChat = TelegramChat.fromJson(const {
        'peer': 'channel:100456',
        'title': '测试超级群',
        'kind': '超级群',
        'broadcast': false,
      });
      expect(supergroupChat.conversationActionType, 'leave');
      expect(supergroupChat.conversationActionLabel, '退出超级群');

      final groupChat = TelegramChat.fromJson(const {
        'peer': 'chat:789',
        'title': '普通群组',
        'kind': '群组',
      });
      expect(groupChat.conversationActionType, 'leave');
      expect(groupChat.conversationActionLabel, '退出群组');

      final friendChat = TelegramChat.fromJson(const {
        'peer': 'user:42',
        'title': '好友A',
        'contact': true,
        'self': false,
      });
      expect(friendChat.conversationActionType, 'delete_chat');
      expect(friendChat.conversationActionLabel, '删除对话');

      final selfChat = TelegramChat.fromJson(const {
        'peer': 'user:1',
        'title': '收藏夹',
        'self': true,
      });
      expect(selfChat.conversationActionType, 'clear_history');
      expect(selfChat.conversationActionLabel, '清空记录');
    },
  );

  test(
    'ProxyRoutingService switches nodes immediately for existing relay URLs and forces direct when proxy is disabled',
    () async {
      final prevHttpOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = prevHttpOverrides);
      final originServer = await HttpServer.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      final originPort = originServer.port;
      originServer.listen((HttpRequest req) async {
        if (req.uri.path == '/live/index.m3u8') {
          req.response.headers.contentType = ContentType(
            'application',
            'vnd.apple.mpegurl',
            charset: 'utf-8',
          );
          req.response.write(
            '#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:4\n#EXTINF:4.0,\nseg01.ts\n#EXT-X-ENDLIST\n',
          );
          await req.response.close();
        } else if (req.uri.path == '/live/seg01.ts') {
          req.response.headers.contentType = ContentType('video', 'mp2t');
          req.response.add(List<int>.filled(512, 0x47));
          await req.response.close();
        } else {
          req.response.statusCode = 404;
          await req.response.close();
        }
      });

      var socks1Hits = 0;
      var socks2Hits = 0;
      final activeTestSockets = <Socket>[];

      Future<ServerSocket> startMockSocks(void Function() onHit) async {
        final srv = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
        srv.listen((Socket client) async {
          activeTestSockets.add(client);
          final rx = <int>[];
          var stage = 0;
          Socket? upstream;
          client.listen((chunk) async {
            try {
              if (stage == 2 && upstream != null) {
                upstream!.add(chunk);
                return;
              }
              rx.addAll(chunk);
              if (stage == 0 && rx.length >= 3) {
                rx.clear();
                stage = 1;
                client.add(const [0x05, 0x00]);
              } else if (stage == 1 && rx.length >= 7) {
                final hostLen = rx[4];
                if (rx.length >= 5 + hostLen + 2) {
                  final host = utf8.decode(rx.sublist(5, 5 + hostLen));
                  final port = (rx[5 + hostLen] << 8) | rx[5 + hostLen + 1];
                  rx.removeRange(0, 5 + hostLen + 2);
                  onHit();
                  try {
                    upstream = await Socket.connect(host, port);
                    activeTestSockets.add(upstream!);
                  } catch (_) {
                    client.destroy();
                    return;
                  }
                  stage = 2;
                  client.add(const [
                    0x05,
                    0x00,
                    0x00,
                    0x01,
                    127,
                    0,
                    0,
                    1,
                    0,
                    0,
                  ]);
                  if (rx.isNotEmpty) {
                    upstream!.add(List<int>.from(rx));
                    rx.clear();
                  }
                  upstream!.listen(
                    (d) => client.add(d),
                    onDone: () => client.destroy(),
                    onError: (_) => client.destroy(),
                  );
                }
              }
            } catch (_) {
              client.destroy();
            }
          }, onError: (_) => client.destroy());
        });
        return srv;
      }

      final socks1 = await startMockSocks(() => socks1Hits++);
      final socks2 = await startMockSocks(() => socks2Hits++);

      SharedPreferences.setMockInitialValues({});
      final svc = ProxyRoutingService();
      await svc.initialize();
      await svc.upsertManualNode(
        ProxyNode(
          id: 'node_socks_1',
          name: '节点1',
          protocol: 'socks5',
          server: '127.0.0.1',
          port: socks1.port,
          latencyMs: 60,
          speedKbps: 1200,
        ),
        testLatency: false,
      );
      await svc.upsertManualNode(
        ProxyNode(
          id: 'node_socks_2',
          name: '节点2',
          protocol: 'socks5',
          server: '127.0.0.1',
          port: socks2.port,
          latencyMs: 45,
          speedKbps: 2000,
        ),
        testLatency: false,
      );

      // 1. Lock node_socks_1 via scenario rule + manual selection (simulating VideoProxyNodeSelector)
      await svc.setProxyEnabled(true);
      await svc.updateScenarioRule(
        RequestScenario.vodStream,
        mode: ScenarioRouteMode.proxyNode,
        specificNodeId: 'node_socks_1',
      );
      await svc.selectNode('node_socks_1', switchToManual: true);

      final playlistUrl = 'http://127.0.0.1:$originPort/live/index.m3u8';
      final relayedPlaylistUrl = await svc.resolveProxiedStreamUrl(
        RequestScenario.vodStream,
        playlistUrl,
      );
      expect(relayedPlaylistUrl, contains('nid=node_socks_1'));

      final hc = HttpClient();
      final m3u8Req = await hc.getUrl(Uri.parse(relayedPlaylistUrl));
      final m3u8Resp = await m3u8Req.close();
      final m3u8Text = await utf8.decoder.bind(m3u8Resp).join();
      expect(socks1Hits, greaterThanOrEqualTo(1));
      expect(socks2Hits, 0);

      final segUrlWithOldNid = m3u8Text
          .split('\n')
          .map((l) => l.trim())
          .firstWhere((l) => l.startsWith('http://127.0.0.1:'));
      expect(segUrlWithOldNid, contains('nid=node_socks_1'));

      // 2. Switch to node_socks_2 -> even existing segment URLs with `nid=node_socks_1`
      // MUST immediately route through node_socks_2 instead of staying on node_socks_1!
      final socks1BeforeSwitch = socks1Hits;
      await svc.selectNode('node_socks_2', switchToManual: true);
      expect(
        svc.resolveNodeForScenario(RequestScenario.vodStream)?.id,
        'node_socks_2',
      );

      final segReq2 = await hc.getUrl(Uri.parse(segUrlWithOldNid));
      final segResp2 = await segReq2.close();
      expect(segResp2.statusCode, 200);
      await segResp2.drain<void>();
      expect(socks2Hits, greaterThanOrEqualTo(1));
      expect(socks1Hits, socks1BeforeSwitch);

      // 3. Switch to autoFastest mode -> clears specificNodeId locks so fastestNode takes effect
      await svc.setSelectionMode(ProxySelectionMode.autoFastest);
      expect(
        svc.scenarioRules[RequestScenario.vodStream]?.specificNodeId,
        isNull,
      );
      expect(
        svc.resolveNodeForScenario(RequestScenario.vodStream)?.id,
        'node_socks_2',
      );

      // 4. Turn OFF global proxy -> existing `/__m3u8_proxy__/` URLs MUST immediately
      // connect DIRECT without hitting either proxy node!
      await svc.setProxyEnabled(false);
      final socks1BeforeOff = socks1Hits;
      final socks2BeforeOff = socks2Hits;

      final segReqDirect = await hc.getUrl(Uri.parse(segUrlWithOldNid));
      final segRespDirect = await segReqDirect.close();
      expect(segRespDirect.statusCode, 200);
      final directBytes = await segRespDirect.fold<List<int>>(
        <int>[],
        (a, b) => a..addAll(b),
      );
      expect(directBytes.length, 512);
      expect(socks1Hits, socks1BeforeOff);
      expect(socks2Hits, socks2BeforeOff);

      hc.close(force: true);
      svc.dispose();
      for (final s in activeTestSockets) {
        s.destroy();
      }
      await socks1.close();
      await socks2.close();
      await originServer.close(force: true);
    },
  );

  test(
    'Direct VOD M3U8 routes through local multi-thread prefetch relay and awaits in-flight segments cleanly',
    () async {
      final prevHttpOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = prevHttpOverrides);
      var seg0FetchCount = 0;
      final originServer = await HttpServer.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      final originPort = originServer.port;
      originServer.listen((HttpRequest req) async {
        if (req.uri.path == '/vod/direct.m3u8') {
          req.response.headers.contentType = ContentType(
            'application',
            'vnd.apple.mpegurl',
            charset: 'utf-8',
          );
          req.response.write(
            '#EXTM3U\n'
            '#EXT-X-VERSION:3\n'
            '#EXT-X-TARGETDURATION:4\n'
            '#EXTINF:4.0,\n'
            'seg_0.ts\n'
            '#EXTINF:4.0,\n'
            'seg_1.ts\n'
            '#EXT-X-ENDLIST\n',
          );
          await req.response.close();
          return;
        }
        if (req.uri.path == '/vod/seg_0.ts') {
          seg0FetchCount++;
          // Simulate a 320ms network transfer (previously timed out at 180ms and caused duplicate fetch!)
          await Future<void>.delayed(const Duration(milliseconds: 320));
          final payload = List<int>.filled(4096, 0x47);
          req.response.headers.contentType = ContentType('video', 'mp2t');
          req.response.contentLength = payload.length;
          req.response.add(payload);
          await req.response.close();
          return;
        }
        if (req.uri.path == '/vod/seg_1.ts') {
          final payload = List<int>.filled(4096, 0x47);
          req.response.headers.contentType = ContentType('video', 'mp2t');
          req.response.contentLength = payload.length;
          req.response.add(payload);
          await req.response.close();
          return;
        }
        req.response.statusCode = 404;
        await req.response.close();
      });

      SharedPreferences.setMockInitialValues({});
      final svc = ProxyRoutingService();
      await svc.initialize();
      expect(svc.proxyEnabled, isFalse);

      final rawM3u8Url = 'http://127.0.0.1:$originPort/vod/direct.m3u8';
      // Even with proxy disabled (direct mode), VOD M3U8 with remote host routes through local relay
      // Test with localhost replacement via buildStreamRelayUrl + resolveProxiedStreamUrl on external domain
      final externalM3u8 = 'https://cdn.qq.com/vod/index.m3u8';
      final relayedExternal = await svc.resolveProxiedStreamUrl(
        RequestScenario.vodStream,
        externalM3u8,
        cleanM3u8Ads: true,
      );
      expect(relayedExternal, contains('/__m3u8_proxy__/playlist.m3u8'));
      expect(relayedExternal, contains('direct=1'));

      final bridge = LocalProxyTunnelBridge(resolveDefaultNode: () => null);
      addTearDown(bridge.stop);
      await bridge.ensureStarted();
      final localRelayed = bridge.buildStreamRelayUrl(
        targetUrl: rawM3u8Url,
        forceDirect: true,
      );

      final hc = HttpClient();
      final m3u8Req = await hc.getUrl(Uri.parse(localRelayed));
      final m3u8Resp = await m3u8Req.close();
      final m3u8Text = await utf8.decoder.bind(m3u8Resp).join();
      final segUrls =
          m3u8Text
              .split('\n')
              .map((l) => l.trim())
              .where((l) => l.startsWith('http://127.0.0.1:'))
              .toList();
      expect(segUrls.length, 2);

      // Wait 70ms so the initial prefetch timer starts fetching seg_0 in-flight
      await Future<void>.delayed(const Duration(milliseconds: 70));

      // Request seg_0 while it is in-flight (320ms duration) -> should await the in-flight fetch
      // and return `INFLIGHT-HIT` without opening a duplicate download!
      final seg0Req = await hc.getUrl(Uri.parse(segUrls[0]));
      final seg0Resp = await seg0Req.close();
      expect(seg0Resp.statusCode, 200);
      expect(
        seg0Resp.headers.value('x-multithread-cache'),
        anyOf('INFLIGHT-HIT', 'HIT'),
      );
      final seg0Bytes = await seg0Resp.fold<List<int>>(
        <int>[],
        (a, b) => a..addAll(b),
      );
      expect(seg0Bytes.length, 4096);
      expect(seg0FetchCount, 1);

      hc.close(force: true);
      svc.dispose();
      await originServer.close(force: true);
    },
  );

  testWidgets(
    'TelegramScreen optimistic send shows message immediately before background send completes and saved local files show clickable directory path',
    (WidgetTester tester) async {
      final sendCompleter = Completer<void>();
      final fakeApi = _FakeTelegramApiClient(sendCompleter: sendCompleter);

      SharedPreferences.setMockInitialValues({
        'm3u8_tg_saved_local_paths_v1': jsonEncode({
          'default|user:1001|101': '/Users/tester/Downloads/report_2026.pdf',
        }),
      });

      final appState = AppState(customApi: fakeApi);
      appState.updateTelegramReadingContext(
        isTelegramViewActive: true,
        isAppForeground: true,
      );

      await tester.binding.setSurfaceSize(const Size(1280, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(
        MaterialApp(
          home: MediaQuery(
            data: const MediaQueryData(size: Size(1280, 800)),
            child: Scaffold(body: TelegramScreen(appState: appState)),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.text('测试好友'), findsWidgets);
      if (find.text('report_2026.pdf').evaluate().isEmpty) {
        await tester.tap(find.text('测试好友').first);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(find.text('report_2026.pdf'), findsOneWidget);

      // 1. Verify the downloaded local file path and "打开目录" button are displayed on the message bubble!
      expect(
        find.text('/Users/tester/Downloads/report_2026.pdf'),
        findsOneWidget,
      );
      expect(find.text('打开目录'), findsOneWidget);

      // 2. Enter text in the compose input and click Send -> should IMMEDIATELY clear input
      // and display the optimistic message bubble with '发送中...' before the network call finishes!
      final composeFinder = find.byWidgetPredicate(
        (w) =>
            w is TextField &&
            (w.decoration?.hintText?.contains('撰写消息') ?? false),
      );
      expect(composeFinder, findsOneWidget);

      await tester.enterText(composeFinder, '这是一条乐观发送的测试消息');
      await tester.pump();

      await tester.tap(find.byIcon(Icons.send_rounded));
      await tester.pump();

      // Immediately after tapping Send (0ms elapsed, background request still in flight):
      expect(fakeApi.sendCompleted, isFalse);
      final composeWidget = tester.widget<TextField>(composeFinder);
      expect(composeWidget.controller?.text, isEmpty);
      expect(find.text('这是一条乐观发送的测试消息'), findsWidgets);
      expect(find.text('发送中...'), findsOneWidget);

      // Complete the background network send -> optimistic status transitions to '已发送'
      sendCompleter.complete();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(fakeApi.sendCompleted, isTrue);
      expect(find.text('这是一条乐观发送的测试消息'), findsWidgets);
      expect(find.text('发送中...'), findsNothing);
      expect(find.text('已发送'), findsOneWidget);

      // 3. Verify "删除对话" / "退出群组" is NOT shown in the bottom send bar and is collapsed by default in the top header
      expect(find.text('删除对话'), findsNothing);
      expect(find.byTooltip('展开删除对话'), findsOneWidget);

      await tester.tap(find.byTooltip('展开删除对话'));
      await tester.pump();
      expect(find.text('删除对话'), findsOneWidget);
      expect(find.byTooltip('折叠删除对话'), findsOneWidget);

      await tester.tap(find.byTooltip('折叠删除对话'));
      await tester.pump();
      expect(find.text('删除对话'), findsNothing);

      appState.dispose();
    },
  );

  testWidgets(
    'TelegramScreen receives incoming messages in real time via SSE even when account userId is empty and via fast live polling',
    (WidgetTester tester) async {
      SharedPreferences.setMockInitialValues({});
      final fakeApi = _FakeTelegramApiClient();

      final appState = AppState(customApi: fakeApi);
      appState.updateTelegramReadingContext(
        isTelegramViewActive: true,
        isAppForeground: true,
      );

      await tester.binding.setSurfaceSize(const Size(1280, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(
        MaterialApp(
          home: MediaQuery(
            data: const MediaQueryData(size: Size(1280, 800)),
            child: Scaffold(body: TelegramScreen(appState: appState)),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pump(const Duration(milliseconds: 50));

      // 1. Even though TelegramAccount.userId is empty (''), 'default' account MUST be registered
      // in TelegramNotificationService so the SSE notification stream connects immediately.
      await appState.telegramNotifications.refreshAccountsAndConnect();
      expect(
        appState.telegramNotifications.registeredAccountIdsForTesting,
        contains('default'),
      );

      // 2. Inject a real-time SSE message frame for the active chat ('user:1001')
      final ssePayload = jsonEncode({
        'type': 'new_message',
        'account_id': 'default',
        'peer': 'user:1001',
        'chat_title': '测试好友',
        'new_message': true,
        'message_id': 105,
        'message': {
          'id': 105,
          'date': 1700000100,
          'sender': '测试好友',
          'text': 'SSE实时推送的新消息立即到达',
          'outgoing': false,
        },
        'chat': {
          'peer': 'user:1001',
          'title': '测试好友',
          'kind': '私聊',
          'preview': 'SSE实时推送的新消息立即到达',
          'date': 1700000100,
          'unread': 0,
          'top_message_id': 105,
        },
      });
      appState.telegramNotifications.injectSseEventForTesting(
        'update',
        ssePayload,
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));

      expect(find.text('SSE实时推送的新消息立即到达'), findsWidgets);

      // 3. Simulate a message arriving on the server without an embedded SSE message payload
      // and verify the 2.2s fast polling timer picks it up automatically.
      fakeApi.serverMessagesByPeer['user:1001']!.add(
        const TelegramMessage(
          id: 106,
          date: 1700000200,
          sender: '测试好友',
          text: '高频轮询兜底同步的新消息',
          outgoing: false,
        ),
      );
      await tester.pump(const Duration(milliseconds: 2300));
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.text('高频轮询兜底同步的新消息'), findsWidgets);

      // 4. Inject a real-time SSE message with raw 'user:1001' / ':user:1001' sender and verify
      // it immediately resolves to the real username ('测试好友') without ever displaying 'user:1001'
      final rawSenderSsePayload = jsonEncode({
        'type': 'new_message',
        'account_id': 'default',
        'peer': 'user:1001',
        'chat_title': 'user:1001',
        'new_message': true,
        'message_id': 107,
        'message': {
          'id': 107,
          'date': 1700000300,
          'sender': ':user:1001',
          'text': '短消息更新不带用户实体',
          'outgoing': false,
        },
      });
      appState.telegramNotifications.injectSseEventForTesting(
        'update',
        rawSenderSsePayload,
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));

      expect(find.text('短消息更新不带用户实体'), findsWidgets);
      expect(find.text('user:1001'), findsNothing);
      expect(find.text(':user:1001'), findsNothing);
      expect(find.text('测试好友'), findsWidgets);

      // 5. Inject a missed call / service message ('[服务消息]' in 1-on-1 user chat) and verify
      // it renders as a Call Card ('未接来电 / 语音通话') and updates the chat preview
      final missedCallSsePayload = jsonEncode({
        'type': 'new_message',
        'account_id': 'default',
        'peer': 'user:1001',
        'chat_title': 'user:1001',
        'new_message': true,
        'message_id': 108,
        'message': {
          'id': 108,
          'date': 1700000400,
          'sender': '',
          'text': '[服务消息]',
          'outgoing': false,
        },
      });
      appState.telegramNotifications.injectSseEventForTesting(
        'update',
        missedCallSsePayload,
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));

      expect(find.textContaining('未接来电'), findsWidgets);

      appState.dispose();
    },
  );

  testWidgets(
    'PlayerVolumeControl and VideoDownloadSpeedBadge render visibly and adjust volume / mute state interactively',
    (WidgetTester tester) async {
      SharedPreferences.setMockInitialValues({});
      GlobalVideoVolumeController.instance.resetForTest();
      addTearDown(GlobalVideoVolumeController.instance.resetForTest);
      final fakePlayer = _FakeMediaKitPlayer(initialVolume: 80.0);
      addTearDown(fakePlayer.dispose);

      LocalProxyTunnelBridge.recordDownstreamBytes(512 * 1024);

      double? callbackVolume;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Center(
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  VideoDownloadSpeedBadge(player: fakePlayer, compact: true),
                  const SizedBox(width: 8),
                  PlayerVolumeControl(
                    player: fakePlayer,
                    compact: true,
                    showPercentage: true,
                    onVolumeChanged: (val) => callbackVolume = val,
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 50));

      // 1. Speed badge and volume control (80%) are both visible
      expect(find.byType(VideoDownloadSpeedBadge), findsOneWidget);
      expect(find.byType(PlayerVolumeControl), findsOneWidget);
      expect(find.text('80%'), findsOneWidget);
      expect(find.byIcon(Icons.volume_up_rounded), findsOneWidget);

      // 2. Tap mute button -> mutes to 0%
      await tester.tap(find.byIcon(Icons.volume_up_rounded));
      await tester.pump();
      expect(fakePlayer.currentVolume, 0.0);
      expect(callbackVolume, 0.0);
      expect(find.text('0%'), findsOneWidget);
      expect(find.byIcon(Icons.volume_off_rounded), findsOneWidget);

      // 3. Tap unmute button -> restores previous 80% volume
      await tester.tap(find.byIcon(Icons.volume_off_rounded));
      await tester.pump();
      expect(fakePlayer.currentVolume, 80.0);
      expect(callbackVolume, 80.0);
      expect(find.text('80%'), findsOneWidget);

      // 4. Floating speed badge supports hiding (collapsing), restoring, and closing
      expect(find.byIcon(Icons.remove_rounded), findsOneWidget);
      await tester.tap(find.byIcon(Icons.remove_rounded));
      await tester.pump();
      expect(find.byIcon(Icons.chevron_left_rounded), findsOneWidget);

      await tester.tap(find.byIcon(Icons.chevron_left_rounded));
      await tester.pump();
      expect(find.byIcon(Icons.close_rounded), findsOneWidget);

      await tester.tap(find.byIcon(Icons.close_rounded));
      await tester.pump();
      expect(find.byIcon(Icons.speed_rounded), findsNothing);
    },
  );

  test(
    'TVBox link parser and stream relay handle dollar URLs, stringified headers, multi-quality lists, MacCMS player_aaaa, 302 redirected extensionless M3U8s, and disguised image-bed TS segments',
    () async {
      final prevHttpOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = prevHttpOverrides);

      // 1. splitTvboxUrlAndHeaders preserves '$' inside URL path/query while stripping title prefix and live comment labels
      final dollarInPath = ApiClient.splitTvboxUrlAndHeaders(
        r'正片$//cdn.example.com/v1/play$hd.m3u8?a=1&amp;b=2$3#{"User-Agent":"TVBox/1.0","Referer":"https://ref.example.com/"}',
      );
      expect(
        dollarInPath.cleanUrl,
        r'https://cdn.example.com/v1/play$hd.m3u8?a=1&b=2$3',
      );
      expect(dollarInPath.headers['User-Agent'], 'TVBox/1.0');
      expect(dollarInPath.headers['Referer'], 'https://ref.example.com/');

      final liveCommentSuffix = ApiClient.splitTvboxUrlAndHeaders(
        r'http://[2409:8087:1::1]/ott/1.m3u8$IPV6|User-Agent=okhttp/3.15',
      );
      expect(liveCommentSuffix.cleanUrl, 'http://[2409:8087:1::1]/ott/1.m3u8');
      expect(liveCommentSuffix.headers['User-Agent'], 'okhttp/3.15');

      // 2. ResolvedPlayback.fromJson parses stringified JSON headers and multi-quality URL lists
      final multiQualityResolved = ResolvedPlayback.fromJson({
        'parse': 0,
        'url': [
          '4K臻彩',
          '//cdn.example.com/4k/index.m3u8?token=1&amp;k=2',
          '1080P',
          'https://cdn.example.com/1080p/index.m3u8',
        ],
        'header':
            '{"User-Agent":"Mozilla/5.0","Referer":"https://spider.example.com/"}',
      });
      expect(
        multiQualityResolved.directUrl,
        'https://cdn.example.com/4k/index.m3u8?token=1&k=2',
      );
      expect(multiQualityResolved.headers['User-Agent'], 'Mozilla/5.0');
      expect(
        multiQualityResolved.headers['Referer'],
        'https://spider.example.com/',
      );

      // 3. VodDetail.fromJson supports custom vod_play_note delimiter and newline-separated episodes
      final customNoteDetail = VodDetail.fromJson({
        'vod_id': '8899',
        'vod_name': '测试剧集',
        'vod_play_from': r'极速专线$$备用专线',
        'vod_play_note': r'$$',
        'vod_play_url':
            '第1集\$https://cdn.example.com/ep1.m3u8\n第2集\$https://cdn.example.com/ep2.m3u8\$\$第1集\$https://bak.example.com/ep1.m3u8',
      });
      expect(customNoteDetail.playGroups.length, 2);
      expect(customNoteDetail.playGroups[0].episodes.length, 2);
      expect(
        customNoteDetail.playGroups[0].episodes[1].rawUrl,
        'https://cdn.example.com/ep2.m3u8',
      );

      // 3b. VodDetail.parsePlayGroups prioritizes direct .m3u8 play groups over HTML /share/ play groups
      final shareVsM3u8Groups = VodDetail.parsePlayGroups(
        r'hnm3u8$$$hnzym3u8',
        r'第01集$https://hn.bfvvs.com/play/12345/share/abc#第02集$https://hn.bfvvs.com/play/12346/share/def$$$第01集$https://hn.bfvvs.com/play/12345/index.m3u8#第02集$https://hn.bfvvs.com/play/12346/index.m3u8',
      );
      expect(shareVsM3u8Groups.length, 2);
      expect(shareVsM3u8Groups.first.name, 'hnzym3u8');
      expect(
        shareVsM3u8Groups.first.episodes.first.rawUrl,
        'https://hn.bfvvs.com/play/12345/index.m3u8',
      );

      // 4. Mock server for wrapper unwrapping, MacCMS player_aaaa encrypt:2, 302 redirected extensionless M3U8, and PNG-disguised TS segment
      final originServer = await HttpServer.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      final port = originServer.port;
      addTearDown(() => originServer.close(force: true));

      // Create a 3-packet MPEG-TS payload (3 * 188 = 564 bytes, each starting with 0x47)
      // prepended with an 8-byte fake PNG signature (89 50 4E 47 0D 0A 1A 0A)
      final fakePngHeader = <int>[
        0x89,
        0x50,
        0x4E,
        0x47,
        0x0D,
        0x0A,
        0x1A,
        0x0A,
      ];
      final realTsPayload = List<int>.generate(
        188 * 3,
        (i) => (i % 188 == 0) ? 0x47 : (i & 0xFF),
      );
      final disguisedSegmentBytes = <int>[...fakePngHeader, ...realTsPayload];

      originServer.listen((HttpRequest req) async {
        if (req.uri.path == '/vodplay/1001-1-1.html') {
          final targetM3u8 = 'http://127.0.0.1:$port/tvbox/redirect_entry';
          final enc2 = base64.encode(
            utf8.encode(Uri.encodeComponent(targetM3u8)),
          );
          req.response.headers.contentType = ContentType.html;
          req.response.write(
            '<html><body><script>var player_aaaa={"flag":"play","encrypt":2,"url":"$enc2"};</script></body></html>',
          );
          await req.response.close();
          return;
        }
        if (req.uri.path == '/tvbox/redirect_entry') {
          req.response.statusCode = HttpStatus.found;
          req.response.headers.set(
            HttpHeaders.locationHeader,
            'http://127.0.0.1:$port/hls/2026/extensionless_stream?token=ok',
          );
          await req.response.close();
          return;
        }
        if (req.uri.path == '/hls/2026/extensionless_stream') {
          // Extensionless M3U8 with UTF-8 BOM, text/plain Content-Type, relative AES-128 key, and relative .jpg disguised segment.
          // Simulate VOD CDNs (like hn.bfvvs.com / senlin / ffzy) that return 206 Partial Content whenever Range is forwarded.
          if (req.headers.value(HttpHeaders.rangeHeader) != null) {
            req.response.statusCode = HttpStatus.partialContent;
          }
          req.response.headers.contentType = ContentType.text;
          req.response.write(
            '\uFEFF#EXTM3U\n'
            '#EXT-X-VERSION:3\n'
            '#EXT-X-TARGETDURATION:4\n'
            '#EXT-X-KEY:METHOD=AES-128,URI="enc.key",IV=0x00000000000000000000000000000000\n'
            '#EXTINF:4.0,\n'
            'disguised_seg01.jpg\n'
            '#EXT-X-ENDLIST\n',
          );
          await req.response.close();
          return;
        }
        if (req.uri.path == '/hls/2026/enc.key') {
          req.response.headers.contentType = ContentType(
            'application',
            'octet-stream',
          );
          req.response.add(List<int>.filled(16, 0x41));
          await req.response.close();
          return;
        }
        if (req.uri.path == '/hls/2026/disguised_seg01.jpg') {
          req.response.headers.contentType = ContentType('image', 'png');
          req.response.contentLength = disguisedSegmentBytes.length;
          req.response.add(disguisedSegmentBytes);
          await req.response.close();
          return;
        }
        req.response.statusCode = HttpStatus.notFound;
        await req.response.close();
      });

      final api = ApiClient(
        ServerConfig(
          baseUrl: 'http://127.0.0.1:$port',
          preferDirectPlayback: true,
        ),
      );
      const tvboxSource = VodSource(
        id: 'tvbox_0_1',
        name: '测试TVBox源',
        api: 'csp_Test',
        isTvBox: true,
        tvboxSiteIndex: 1,
        tvboxSourceIndex: 0,
        tvboxType: 3,
      );

      // 4a. Wrapper URL (`?url=http://...m3u8`) is unwrapped in 0ms instead of feeding HTML wrapper to libmpv
      final wrappedResolved = await api.resolveVodPlayback(
        tvboxSource,
        playGroup: '线路1',
        episodeUrl:
            'https://player.example.com/dplayer/?url=http://127.0.0.1:$port/direct/video.m3u8',
      );
      expect(
        wrappedResolved.directUrl,
        'http://127.0.0.1:$port/direct/video.m3u8',
      );
      expect(wrappedResolved.headers['Referer'], 'https://player.example.com/');

      // 4b. MacCMS HTML page (`/vodplay/1001-1-1.html`) with `player_aaaa` (`encrypt: 2`)
      // is automatically decrypted & resolved on the client when `/api/vod/play` returns 404
      final htmlResolved = await api.resolveVodPlayback(
        tvboxSource,
        playGroup: '线路1',
        episodeUrl: 'http://127.0.0.1:$port/vodplay/1001-1-1.html',
      );
      expect(
        htmlResolved.directUrl,
        'http://127.0.0.1:$port/tvbox/redirect_entry',
      );

      // 4c. Route the resolved redirect_entry through LocalProxyTunnelBridge:
      // It should follow the 302 redirect to `/hls/2026/extensionless_stream`, recognize `\uFEFF#EXTM3U`,
      // resolve relative `disguised_seg01.jpg` against `/hls/2026/`, rewrite it to `/__m3u8_proxy__/segment.ts`,
      // and strip the 8-byte fake PNG header so the segment starts with `0x47`!
      final bridge = LocalProxyTunnelBridge(resolveDefaultNode: () => null);
      addTearDown(bridge.stop);
      await bridge.ensureStarted();

      final relayedMaster = bridge.buildStreamRelayUrl(
        targetUrl: htmlResolved.directUrl,
        headers: htmlResolved.headers,
        forceDirect: true,
      );

      final hc = HttpClient();
      addTearDown(() => hc.close(force: true));
      final m3u8Req = await hc.getUrl(Uri.parse(relayedMaster));
      // Simulate libmpv / Lavf always sending `Range: bytes=0-`
      m3u8Req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-');
      final m3u8Resp = await m3u8Req.close();
      expect(m3u8Resp.statusCode, 200);
      final m3u8Text = await utf8.decoder.bind(m3u8Resp).join();
      expect(m3u8Text, contains('#EXTINF:4.0,'));
      expect(m3u8Text, contains('/__m3u8_proxy__/enc.key?'));
      expect(m3u8Text, contains('/__m3u8_proxy__/segment.ts?'));

      final keyLine = m3u8Text
          .split('\n')
          .map((l) => l.trim())
          .firstWhere((l) => l.startsWith('#EXT-X-KEY:'));
      final keyUrl = RegExp(r'URI="([^"]+)"').firstMatch(keyLine)!.group(1)!;
      final keyReq = await hc.getUrl(Uri.parse(keyUrl));
      keyReq.headers.set(HttpHeaders.rangeHeader, 'bytes=0-');
      final keyResp = await keyReq.close();
      expect(keyResp.statusCode, 200);
      final keyBytes = await keyResp.fold<List<int>>(
        <int>[],
        (a, b) => a..addAll(b),
      );
      expect(keyBytes.length, 16);

      final segRelayUrl = m3u8Text
          .split('\n')
          .map((l) => l.trim())
          .firstWhere((l) => l.startsWith('http://127.0.0.1:'));
      final segReq = await hc.getUrl(Uri.parse(segRelayUrl));
      segReq.headers.set(HttpHeaders.rangeHeader, 'bytes=0-');
      final segResp = await segReq.close();
      expect(segResp.statusCode, 200);
      expect(segResp.headers.contentType?.mimeType, 'video/mp2t');
      final segBytes = await segResp.fold<List<int>>(
        <int>[],
        (a, b) => a..addAll(b),
      );
      expect(segBytes.length, realTsPayload.length);
      expect(segBytes[0], 0x47);
      expect(segBytes[188], 0x47);
      expect(segBytes[376], 0x47);
    },
  );

  testWidgets(
    'MainShell preserves previous screen state when visiting Proxy or Settings and returns via back button',
    (WidgetTester tester) async {
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      SharedPreferences.setMockInitialValues({});
      final appState = AppState(customApi: _FakeTelegramApiClient());
      await appState.proxyService.initialize();
      await appState.updateServerConfig(
        const ServerConfig(
          baseUrl: 'https://127.0.0.1:59999',
          authMode: AuthMode.none,
        ),
      );
      addTearDown(appState.dispose);

      await tester.pumpWidget(M3u8VideoClientApp(appState: appState));
      await tester.pump(const Duration(milliseconds: 100));

      // Switch to Tab 2 (下载工作台)
      appState.onNavigateToTab?.call(2);
      await tester.pump(const Duration(milliseconds: 100));

      // Enter text in the Download screen's URL input field to verify state preservation
      final downloadTextFields = find.descendant(
        of: find.byType(DownloadsScreen),
        matching: find.byType(TextField),
      );
      expect(downloadTextFields, findsWidgets);
      await tester.enterText(
        downloadTextFields.first,
        'https://example.com/preserved_task.m3u8',
      );
      await tester.pump();
      expect(
        find.text('https://example.com/preserved_task.m3u8'),
        findsOneWidget,
      );

      // Navigate to Proxy screen (Tab 6)
      appState.onNavigateToTab?.call(6);
      await tester.pump(const Duration(milliseconds: 100));

      // Verify Proxy screen shows the "返回 下载工作台" button and DownloadsScreen is still alive (offstage)
      final proxyBackBtn = find.byKey(
        const ValueKey('proxy_back_to_previous_btn'),
      );
      expect(proxyBackBtn, findsOneWidget);
      expect(find.text('返回 下载工作台'), findsOneWidget);
      expect(find.byType(DownloadsScreen, skipOffstage: false), findsOneWidget);

      // Click "返回 下载工作台" button on Proxy screen
      await tester.tap(proxyBackBtn);
      await tester.pump(const Duration(milliseconds: 100));

      // Verify we returned to DownloadsScreen and our typed text was preserved!
      expect(find.byType(DownloadsScreen), findsOneWidget);
      expect(
        find.text('https://example.com/preserved_task.m3u8'),
        findsOneWidget,
      );

      // Navigate to Settings screen (Tab 8)
      appState.onNavigateToTab?.call(8);
      await tester.pump(const Duration(milliseconds: 100));

      final settingsBackBtn = find.byKey(
        const ValueKey('settings_back_to_previous_btn'),
      );
      expect(settingsBackBtn, findsOneWidget);
      expect(find.text('返回 下载工作台'), findsOneWidget);

      // Click "返回 下载工作台" button on Settings screen
      await tester.tap(settingsBackBtn);
      await tester.pump(const Duration(milliseconds: 100));

      // Verify we returned to DownloadsScreen and our typed text is still preserved!
      expect(find.byType(DownloadsScreen), findsOneWidget);
      expect(
        find.text('https://example.com/preserved_task.m3u8'),
        findsOneWidget,
      );

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    },
  );

  testWidgets(
    'SourcePickerDialog renders redesigned source cards with latency speed test, sorting, and pin support',
    (WidgetTester tester) async {
      tester.view.physicalSize = const Size(1280, 840);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      const sources = <VodSource>[
        VodSource(
          id: 'custom_0',
          name: '量子资源',
          api: 'https://cj.lziapi.com/api.php/provide/vod/',
          isTvBox: false,
          customIndex: 0,
        ),
        VodSource(
          id: 'tvbox_0_1',
          name: '玩偶哥哥',
          api: 'csp_WoggGuard',
          isTvBox: true,
          tvboxType: 3,
          tvboxSiteIndex: 1,
          tvboxSourceIndex: 0,
          tvboxSourceName: '饭太硬',
        ),
      ];

      VodSource? picked;
      await tester.pumpWidget(
        MaterialApp(
          theme: VideoPlatformTheme.buildTheme(),
          home: Scaffold(
            body: SourcePickerDialog(
              sources: sources,
              selectedSource: sources.first,
              onSelect: (s) => picked = s,
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.text('切换片源站点'), findsOneWidget);
      expect(find.text('共 2 个站点'), findsOneWidget);
      expect(find.text('量子资源'), findsOneWidget);
      expect(find.text('玩偶哥哥'), findsOneWidget);
      expect(find.text('当前使用'), findsOneWidget);
      expect(find.text('CMS JSON'), findsOneWidget);
      expect(find.text('Spider JAR'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('source_picker_batch_test_btn')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('source_picker_sort_speed_btn')),
        findsOneWidget,
      );

      // Trigger single-source speed test on the first card
      final speedButtons = find.text('点击测速');
      expect(speedButtons, findsNWidgets(2));
      await tester.tap(speedButtons.first);
      await tester.pump(const Duration(milliseconds: 200));

      expect(find.text('160ms'), findsOneWidget);
      expect(find.text('极速'), findsOneWidget);

      // Tap the fastest pick button
      final pickFastestBtn = find.byKey(
        const ValueKey('source_picker_pick_fastest_btn'),
      );
      expect(pickFastestBtn, findsOneWidget);
      await tester.tap(pickFastestBtn);
      await tester.pumpAndSettle();
      expect(picked?.id, 'custom_0');
    },
  );

  testWidgets(
    'SourcePickerDialog mobile compact layout has zero overflow and clickable buttons',
    (WidgetTester tester) async {
      tester.view.physicalSize = const Size(375, 812);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      const sources = <VodSource>[
        VodSource(
          id: 'custom_0',
          name: '量子资源',
          api: 'https://cj.lziapi.com/api.php/provide/vod/',
          isTvBox: false,
          customIndex: 0,
        ),
        VodSource(
          id: 'tvbox_0_1',
          name: '玩偶哥哥',
          api: 'csp_WoggGuard',
          isTvBox: true,
          tvboxType: 3,
          tvboxSiteIndex: 1,
          tvboxSourceIndex: 0,
          tvboxSourceName: '饭太硬',
        ),
      ];

      VodSource? mobilePicked;
      await tester.pumpWidget(
        MaterialApp(
          theme: VideoPlatformTheme.buildTheme(),
          home: Scaffold(
            body: SourcePickerDialog(
              sources: sources,
              selectedSource: sources.first,
              onSelect: (s) => mobilePicked = s,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      // Tap sort button on mobile
      await tester.tap(
        find.byKey(const ValueKey('source_picker_sort_speed_btn')),
      );
      await tester.pumpAndSettle();
      expect(find.text('已按速度排序'), findsOneWidget);

      // Tap the second source card on mobile
      await tester.tap(find.text('玩偶哥哥'));
      await tester.pumpAndSettle();
      expect(mobilePicked?.id, 'tvbox_0_1');
    },
  );

  testWidgets(
    'watchHistoryEnabled toggle disables watch history and progress recording',
    (WidgetTester tester) async {
      SharedPreferences.setMockInitialValues({});
      final appState = AppState(customApi: _FakeTelegramApiClient());
      addTearDown(appState.dispose);

      expect(appState.watchHistoryEnabled, isTrue);

      const testSource = VodSource(
        id: 'source_1',
        name: '测试源',
        api: 'https://example.com/api.php/provide/vod/',
      );
      const detail1 = VodDetail(
        vodId: 'vod_101',
        vodName: '测试电影A',
        vodPic: 'https://example.com/a.jpg',
        typeName: '科幻',
        vodRemarks: 'HD',
      );
      await appState.recordWatchHistory(
        source: testSource,
        detail: detail1,
        episodeTitle: '第1集',
        lineName: 'hnm3u8',
        positionSeconds: 120,
        durationSeconds: 3600,
      );
      expect(appState.history.length, 1);

      // Turn off watch history recording
      await appState.setWatchHistoryEnabled(false);
      expect(appState.watchHistoryEnabled, isFalse);

      const detail2 = VodDetail(
        vodId: 'vod_202',
        vodName: '无痕观看电影B',
        vodPic: 'https://example.com/b.jpg',
        typeName: '动作',
        vodRemarks: '4K',
      );
      await appState.recordWatchHistory(
        source: testSource,
        detail: detail2,
        episodeTitle: '第1集',
        lineName: 'hnm3u8',
        positionSeconds: 300,
        durationSeconds: 5400,
      );
      await appState.saveVodProgress(
        sourceKey: testSource.librarySourceKey,
        vodId: 'vod_202',
        groupIndex: 0,
        episodeIndex: 0,
        episodeName: '第1集',
        positionSeconds: 300,
        durationSeconds: 5400,
      );

      // Neither history nor getVodProgress should record detail2 while disabled
      expect(appState.history.length, 1);
      expect(appState.history.first.vodId, 'vod_101');
      expect(
        appState.getVodProgress(testSource.librarySourceKey, 'vod_202'),
        isNull,
      );

      // Render LibraryHistoryScreen and verify the incognito banner & quick toggle button
      await tester.pumpWidget(
        MaterialApp(
          theme: VideoPlatformTheme.buildTheme(),
          home: Scaffold(body: LibraryHistoryScreen(appState: appState)),
        ),
      );
      await tester.pump(const Duration(milliseconds: 100));

      expect(find.text('记录已关闭'), findsOneWidget);
      expect(find.textContaining('当前已关闭观看历史记录（无痕观看模式）'), findsOneWidget);

      // Click '重新开启' in the banner
      await tester.tap(find.text('重新开启'));
      await tester.pump(const Duration(milliseconds: 100));

      expect(appState.watchHistoryEnabled, isTrue);
      expect(find.text('记录已开启'), findsOneWidget);
    },
  );

  test(
    'LocalProxyTunnelBridge.unwrapServerVodProxyLinesInM3u8 unwraps server proxy URLs in playlists and keys',
    () {
      const wrappedM3u8 = '''
#EXTM3U
#EXT-X-VERSION:3
#EXT-X-KEY:METHOD=AES-128,URI="/api/vod/proxy?url=https%3A%2F%2Ftsbfask.com%3A65%2F20261121%2Fkey.key&headers=abc"
#EXTINF:3.0,
/api/vod/proxy?url=https%3A%2F%2Fukzyvod3.ukubf5.com%2F20261121%2Fseg001.ts&headers=abc
''';
      final unwrapped = LocalProxyTunnelBridge.unwrapServerVodProxyLinesInM3u8(
        wrappedM3u8,
      );
      expect(
        unwrapped,
        contains('URI="https://tsbfask.com:65/20261121/key.key"'),
      );
      expect(
        unwrapped,
        contains('https://ukzyvod3.ukubf5.com/20261121/seg001.ts'),
      );
      expect(unwrapped.contains('/api/vod/proxy'), isFalse);
    },
  );

  test(
    'SmbClientService.sniffContainerMimeType detects Matroska/RMVB disguised inside .mp4 files',
    () {
      // Matroska EBML magic header: 1A 45 DF A3 (as in 69号特工詹森之丹麦馅饼 1973 中文字幕.mp4)
      final mkvHeader = Uint8List.fromList([
        0x1A,
        0x45,
        0xDF,
        0xA3,
        0xA3,
        0x42,
        0x86,
        0x81,
        0x01,
        0x42,
        0xF7,
        0x81,
        0x01,
        0x42,
        0xF2,
        0x81,
      ]);
      expect(
        SmbClientService.sniffContainerMimeType(mkvHeader),
        'video/x-matroska',
      );

      // Standard MP4 ftyp box at offset 4
      final mp4Header = Uint8List.fromList([
        0x00,
        0x00,
        0x00,
        0x18,
        0x66,
        0x74,
        0x79,
        0x70,
        0x69,
        0x73,
        0x6F,
        0x6D,
        0x00,
        0x00,
        0x02,
        0x00,
      ]);
      expect(SmbClientService.sniffContainerMimeType(mp4Header), 'video/mp4');
    },
  );

  testWidgets(
    'TelegramScreen displays official Group Members count in header and renders Group Members drawer tab',
    (WidgetTester tester) async {
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      SharedPreferences.setMockInitialValues({});
      final fakeApi = _FakeTelegramApiClient();
      final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      fakeApi.serverChats = [
        TelegramChat(
          peer: 'channel:9001',
          title: '流光4K影迷交流群',
          kind: '超级群',
          preview: '大家晚上好',
          date: nowSec,
          unread: 0,
          readOnly: false,
          broadcast: false,
          topMessageId: 503,
        ),
      ];
      fakeApi.serverMessagesByPeer['channel:9001'] = [
        // Older message (#450) outside the initial 50-message window (454..503)
        TelegramMessage(
          id: 450,
          date: nowSec - 600,
          sender: '老群主陈哥',
          text: '建群第一天历史消息',
          outgoing: false,
        ),
        for (int id = 454; id <= 500; id++)
          TelegramMessage(
            id: id,
            date: nowSec - (510 - id),
            sender: '阿杰',
            text: '日常讨论 #$id',
            outgoing: false,
          ),
        TelegramMessage(
          id: 501,
          date: nowSec - 60,
          sender: '阿杰',
          text: '求推荐一部丹麦老电影',
          outgoing: false,
        ),
        TelegramMessage(
          id: 502,
          date: nowSec - 30,
          sender: '林夕',
          text: '69号特工詹森已经修复可以正常播放了',
          outgoing: false,
        ),
        TelegramMessage(
          id: 503,
          date: nowSec - 10,
          sender: '我',
          text: '收到！',
          outgoing: true,
        ),
      ];

      final appState = AppState(customApi: fakeApi);
      addTearDown(appState.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: VideoPlatformTheme.buildTheme(),
          home: Scaffold(body: TelegramScreen(appState: appState)),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pump(const Duration(milliseconds: 50));

      // Refresh the chat list so the newly configured group chat replaces any static session cache
      await tester.tap(find.byIcon(Icons.refresh_rounded).first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pump(const Duration(milliseconds: 50));

      // Header subtitle and action button initially show 3 group members from the latest 50 messages (阿杰, 林夕, 测试账号/我)
      expect(find.textContaining('3 位成员'), findsWidgets);
      expect(find.text('成员 (3)'), findsOneWidget);

      // Click the '成员 (3)' button in the top header to open the official Group Info & Members panel
      // Opening the members panel automatically deep-scans older message pages and discovers '老群主陈哥' (#450)!
      await tester.tap(find.text('成员 (3)'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pump(const Duration(milliseconds: 200));

      expect(find.text('群组资料与成员'), findsOneWidget);
      expect(find.text('共享媒体 (0)'), findsOneWidget);
      expect(find.text('阿杰'), findsWidgets);
      expect(find.text('林夕'), findsWidgets);
      expect(find.text('老群主陈哥'), findsWidgets);
      expect(find.textContaining('4 位成员'), findsWidgets);
    },
  );

  testWidgets(
    'PeerMeshScreen renders remote desktop, remote control, file transfer, and chat tabs',
    (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 820));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      SharedPreferences.setMockInitialValues({});
      final appState = AppState();
      addTearDown(appState.dispose);

      final node = PeerDeviceNode.fromJson({
        'deviceId': 'peer_test_mac',
        'deviceName': '书房 Mac mini',
        'platform': 'macos',
        'host': '192.168.1.66',
        'port': 18190,
        'isTv': false,
        'activeTabIndex': 0,
        'activeTabName': '影视片库',
        'nowPlayingTitle': '星际穿越 4K',
        'isPlaying': true,
        'supportsDesktopCapture': true,
        'lastSeenAtMs': DateTime.now().millisecondsSinceEpoch,
      });
      expect(node.deviceName, '书房 Mac mini');
      expect(node.platformLabel, 'macOS');
      expect(node.isOnline, isTrue);
      expect(node.connectionModeLabel, '局域网直连');

      final wanNode = node.copyWith(isLanReachable: false);
      expect(wanNode.connectionModeLabel, '跨网云端互通');

      final code1 = PeerMeshService.deriveDefaultPairingCode(
        serverBaseUrl: 'https://jp2.linsionwinwin.top:8081/',
        serverSecret: 'my_secret',
      );
      final code2 = PeerMeshService.deriveDefaultPairingCode(
        serverBaseUrl: 'https://jp2.linsionwinwin.top:8081',
        serverSecret: 'my_secret',
      );
      expect(code1, equals(code2));
      expect(code1, startsWith('LG-'));

      final key32 = Uint8List.fromList(List<int>.generate(32, (i) => i + 7));
      const sampleJson =
          '{"wanKind":"presence","deviceName":"5G 手机客户端","platform":"ios"}';
      final encrypted = PeerMeshService.encryptWanPayload(sampleJson, key32);
      final decrypted = PeerMeshService.decryptWanPayload(encrypted, key32);
      expect(decrypted, equals(sampleJson));

      final wrongKey = Uint8List.fromList(List<int>.generate(32, (i) => i + 9));
      expect(PeerMeshService.decryptWanPayload(encrypted, wrongKey), isNull);

      final chatMsg = PeerChatMessage.fromJson({
        'id': 'msg_1',
        'senderId': 'peer_test_mac',
        'senderName': '书房 Mac mini',
        'senderPlatform': 'macos',
        'targetId': 'all',
        'text': '测试跨端消息与视频链接 https://example.com/live.m3u8',
        'type': 'text',
        'timestampMs': DateTime.now().millisecondsSinceEpoch,
      });
      expect(chatMsg.senderName, '书房 Mac mini');
      expect(chatMsg.text, contains('https://example.com/live.m3u8'));

      await tester.pumpWidget(
        MaterialApp(
          theme: VideoPlatformTheme.buildTheme('midnight_cyan'),
          home: PeerMeshScreen(appState: appState),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.text('显示桌面 & 远控画面'), findsOneWidget);
      expect(find.text('遥控播控 & 投屏'), findsOneWidget);
      expect(find.text('传输文件 & 远端库'), findsOneWidget);
      expect(find.text('发送消息 & 聊天'), findsOneWidget);

      await tester.tap(find.text('传输文件 & 远端库'));
      await tester.pump();
      expect(find.textContaining('文件传输队列'), findsOneWidget);

      await tester.tap(find.text('发送消息 & 聊天'));
      await tester.pump();
      expect(find.text('发送'), findsOneWidget);
    },
  );

  testWidgets(
    'TelegramScreen resolves quote replies (including off-screen messages & self sender), jumps to quoted message on tap, keeps pinned chats stable, preserves notifications when unfocused, and handles Telegram links in-app',
    (WidgetTester tester) async {
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      SharedPreferences.setMockInitialValues({});
      final fakeApi = _FakeTelegramApiClient();
      final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;

      // Configure 2 pinned chats at the top and 1 unpinned active group below them
      fakeApi.serverChats = [
        TelegramChat(
          peer: 'channel:7001',
          title: '置顶群组A',
          kind: '超级群',
          preview: '置顶内容1',
          date: nowSec - 300,
          unread: 0,
          pinned: true,
          topMessageId: 100,
        ),
        TelegramChat(
          peer: 'user:7002',
          title: '置顶好友B',
          kind: '私聊',
          preview: '置顶内容2',
          date: nowSec - 400,
          unread: 0,
          pinned: true,
          topMessageId: 200,
        ),
        TelegramChat(
          peer: 'channel:7003',
          title: '普通讨论群C',
          kind: '超级群',
          preview: '最新讨论',
          date: nowSec - 10,
          unread: 0,
          pinned: false,
          topMessageId: 360,
        ),
      ];

      // Create 55 messages in channel:7003 so message #301 is outside the initial 50-message window (311..360)
      final groupMessages = <TelegramMessage>[
        TelegramMessage(
          id: 301,
          date: nowSec - 600,
          sender: '收藏夹',
          text: '这是很早之前发送的一条原消息内容_301',
          outgoing: true,
        ),
        for (int id = 302; id <= 359; id++)
          TelegramMessage(
            id: id,
            date: nowSec - (365 - id),
            sender: '群友_$id',
            text: '普通历史消息 #$id',
            outgoing: false,
          ),
        // Message #360 replies to #301 (which is older than the initial 50 messages!)
        TelegramMessage(
          id: 360,
          date: nowSec - 2,
          sender: '小王',
          text: '我引用回复一下301号消息',
          outgoing: false,
          replyToId: 301,
          links: const ['https://t.me/c/7003/301'],
        ),
      ];
      fakeApi.serverMessagesByPeer['channel:7003'] = groupMessages;

      final appState = AppState(customApi: fakeApi);
      await appState.telegramNotifications.setSystemNotificationsEnabled(false);
      appState.updateTelegramReadingContext(
        isTelegramViewActive: true,
        isAppForeground: true,
      );
      addTearDown(appState.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: VideoPlatformTheme.buildTheme(),
          home: Scaffold(body: TelegramScreen(appState: appState)),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pump(const Duration(milliseconds: 50));

      // Refresh so our fakeApi chats replace any static session cache
      await tester.tap(find.byIcon(Icons.refresh_rounded).first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      // 1. Verify pinned chats are rendered above unpinned chat
      final pinAPos = tester.getTopLeft(find.text('置顶群组A').first);
      final pinBPos = tester.getTopLeft(find.text('置顶好友B').first);
      final unpinnedCPos = tester.getTopLeft(find.text('普通讨论群C').first);
      expect(pinAPos.dy, lessThan(pinBPos.dy));
      expect(pinBPos.dy, lessThan(unpinnedCPos.dy));

      // 2. Inject a real-time SSE message for unpinned chat 'channel:7003'
      // and verify it NEVER jumps above '置顶群组A' or '置顶好友B'!
      appState.telegramNotifications.injectSseEventForTesting(
        'update',
        jsonEncode({
          'type': 'new_message',
          'account_id': 'default',
          'peer': 'channel:7003',
          'chat_title': '普通讨论群C',
          'new_message': true,
          'notification_muted': false,
          'message_id': 361,
          'message': {
            'id': 361,
            'date': nowSec + 5,
            'sender': '小李',
            'text': '新来的普通群消息',
            'outgoing': false,
          },
        }),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 30));

      final pinAPosAfter = tester.getTopLeft(find.text('置顶群组A').first);
      final pinBPosAfter = tester.getTopLeft(find.text('置顶好友B').first);
      final unpinnedCPosAfter = tester.getTopLeft(find.text('普通讨论群C').first);
      expect(pinAPosAfter.dy, lessThan(pinBPosAfter.dy));
      expect(pinBPosAfter.dy, lessThan(unpinnedCPosAfter.dy));

      // 3. Open '普通讨论群C' and verify message #360 automatically fetches off-screen replied-to message #301,
      // displays its original content ('这是很早之前发送的一条原消息内容_301'), and resolves outgoing '收藏夹' sender to '回复 测试账号'!
      await tester.tap(find.text('普通讨论群C').first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));
      await tester.pump(const Duration(milliseconds: 60));

      expect(find.text('我引用回复一下301号消息'), findsOneWidget);
      expect(find.textContaining('这是很早之前发送的一条原消息内容_301'), findsWidgets);
      expect(find.text('回复 测试账号'), findsOneWidget);
      expect(find.text('回复 收藏夹'), findsNothing);

      // 4. Tap the reply quote banner -> jumps to and loads/highlights message #301 in the conversation
      final quoteBannerFinder = find.byKey(
        const ValueKey('tg_reply_quote_channel:7003_360_301'),
      );
      expect(quoteBannerFinder, findsOneWidget);
      await tester.tap(quoteBannerFinder);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pump(const Duration(milliseconds: 250));

      expect(find.text('这是很早之前发送的一条原消息内容_301'), findsWidgets);
      // Verify the "正在定位原消息 #301..." loading HUD banner is automatically dismissed once located
      expect(find.textContaining('正在定位原消息'), findsNothing);

      // 5. Simulate window losing focus (`isAppForeground: false`) while 'channel:7003' is open:
      // Incoming SSE message MUST create a notification and MUST NOT be auto-dismissed by _onRealtimeNotificationEvent!
      appState.updateTelegramReadingContext(isAppForeground: false);
      appState.telegramNotifications.injectSseEventForTesting(
        'update',
        jsonEncode({
          'type': 'new_message',
          'account_id': 'default',
          'peer': 'channel:7003',
          'chat_title': '普通讨论群C',
          'new_message': true,
          'notification_muted': false,
          'message_id': 362,
          'message': {
            'id': 362,
            'date': nowSec + 15,
            'sender': '小张',
            'text': '后台窗口收到的重要通知消息',
            'outgoing': false,
            'silent': false,
          },
        }),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(
        appState.telegramNotifications.totalUnreadNotificationCount,
        greaterThanOrEqualTo(1),
      );
      expect(
        appState.telegramNotifications.pendingNotifications.any(
          (n) =>
              n.peer == 'channel:7003' && n.preview.contains('后台窗口收到的重要通知消息'),
        ),
        isTrue,
      );

      // 6. Verify a single silent message does NOT permanently mute the group for subsequent normal messages
      appState.telegramNotifications.injectSseEventForTesting(
        'update',
        jsonEncode({
          'type': 'new_message',
          'account_id': 'default',
          'peer': 'channel:7003',
          'chat_title': '普通讨论群C',
          'new_message': true,
          'notification_muted': false,
          'message_id': 363,
          'message': {
            'id': 363,
            'date': nowSec + 20,
            'sender': 'Bot',
            'text': '单条静默消息',
            'outgoing': false,
            'silent': true,
          },
        }),
      );
      expect(
        appState.telegramNotifications.isServerPeerMuted(
          'default',
          'channel:7003',
        ),
        isFalse,
      );

      // Clean up pending highlight timer before ending test
      await tester.pump(const Duration(milliseconds: 2700));
    },
  );

  testWidgets(
    'TelegramScreen renders inline clickable text_links and labeled corresponding link chips for message contents and auto-triggers bot /start parameters',
    (WidgetTester tester) async {
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      SharedPreferences.setMockInitialValues({});
      final fakeApi = _FakeTelegramApiClient();
      final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;

      fakeApi.serverChats = [
        TelegramChat(
          peer: 'user:8512861139',
          title: 'fjxgjjbot',
          kind: '机器人',
          preview: '/start',
          date: nowSec - 20,
          unread: 0,
          readOnly: false,
          topMessageId: 801,
        ),
        TelegramChat(
          peer: 'channel:2246105365',
          title: '漫画与短剧资源频道',
          kind: '频道',
          preview: '【Zking】剑星同人Ⅲ',
          date: nowSec - 5,
          unread: 0,
          broadcast: true,
          readOnly: true,
          topMessageId: 17926,
        ),
      ];

      final msg1 = TelegramMessage.fromJson({
        'id': 17925,
        'date': nowSec - 10,
        'sender': '漫画与短剧资源频道',
        'text':
            '【Zking】剑星同人Ⅲ\n标签: #3d #Zking #剑星同人\n\n[点我进入在线观看]\n\nPDF原档下载 (点击跳转)\n\n原档压缩包下载 (点击跳转)',
        'outgoing': false,
        'text_links': [
          {
            'offset': 35,
            'length': 10,
            'url': 'https://telegra.ph/Zking剑星同人--目录-11-25',
          },
          {
            'offset': 47,
            'length': 14,
            'url':
                'https://t.me/fjxgjjbot?start=6ead51bd-2962-4f13-8a80-b12a483eafc3',
          },
          {
            'offset': 63,
            'length': 14,
            'url':
                'https://t.me/fjxgjjbot?start=f8dff6db-3ad1-4398-b490-a001695c0db2',
          },
        ],
        'links': [
          'https://telegra.ph/Zking剑星同人--目录-11-25',
          'https://t.me/fjxgjjbot?start=6ead51bd-2962-4f13-8a80-b12a483eafc3',
          'https://t.me/fjxgjjbot?start=f8dff6db-3ad1-4398-b490-a001695c0db2',
        ],
      });

      final msg2 = TelegramMessage.fromJson({
        'id': 17926,
        'date': nowSec - 5,
        'sender': '漫画与短剧资源频道',
        'text': '母上攻略 第二季5\n\n目录 导航首页\n\n传送门 第二季4\n\n简介：黄豆版\n\n#母上攻略 #AI短剧',
        'outgoing': false,
        'text_links': [
          {'offset': 11, 'length': 2, 'url': 'https://t.me/jinqinzhiyuan/30'},
          {'offset': 20, 'length': 3, 'url': 'https://t.me/muzizhiyuan/487'},
        ],
      });

      expect(msg1.textLinks.length, 3);
      expect(msg2.textLinks.length, 2);

      fakeApi.serverMessagesByPeer['channel:2246105365'] = [msg1, msg2];
      fakeApi.serverMessagesByPeer['user:8512861139'] = [
        TelegramMessage(
          id: 801,
          date: nowSec - 20,
          sender: 'fjxgjjbot',
          text: '欢迎使用资源分发机器人',
          outgoing: false,
        ),
      ];

      final appState = AppState(customApi: fakeApi);
      await appState.telegramNotifications.setSystemNotificationsEnabled(false);
      appState.updateTelegramReadingContext(
        isTelegramViewActive: true,
        isAppForeground: true,
      );
      addTearDown(appState.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: VideoPlatformTheme.buildTheme(),
          home: Scaffold(body: TelegramScreen(appState: appState)),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      await tester.tap(find.byIcon(Icons.refresh_rounded).first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      // Open '漫画与短剧资源频道'
      await tester.tap(find.text('漫画与短剧资源频道').first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));

      // 1. Verify labeled link chips show the corresponding content text + target hint
      expect(find.textContaining('点我进入在线观看 · telegra.ph'), findsOneWidget);
      expect(
        find.textContaining('PDF原档下载 (点击跳转) · @fjxgjjbot'),
        findsOneWidget,
      );
      expect(
        find.textContaining('原档压缩包下载 (点击跳转) · @fjxgjjbot'),
        findsOneWidget,
      );
      expect(
        find.textContaining('目录 导航首页 · @jinqinzhiyuan/30'),
        findsOneWidget,
      );
      expect(
        find.textContaining('传送门 第二季4 · @muzizhiyuan/487'),
        findsOneWidget,
      );

      // 2. Tap 'PDF原档下载 (点击跳转) · @fjxgjjbot' chip -> resolves bot link and automatically sends '/start 6ead51bd-2962-4f13-8a80-b12a483eafc3'
      final pdfBotChip = find.byKey(const ValueKey('tg_msg_link_chip_17925_1'));
      expect(pdfBotChip, findsOneWidget);
      await tester.tap(pdfBotChip);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 80));

      expect(
        fakeApi.lastResolvedLinkUrl,
        'https://t.me/fjxgjjbot?start=6ead51bd-2962-4f13-8a80-b12a483eafc3',
      );
      expect(fakeApi.lastSentPeer, 'user:8512861139');
      expect(
        fakeApi.lastSentText,
        '/start 6ead51bd-2962-4f13-8a80-b12a483eafc3',
      );
      await tester.pump(const Duration(seconds: 8));
    },
  );

  testWidgets(
    'TelegramScreen local file download does not show bottom SnackBar, updates icon to check_circle_rounded, and clicking again opens location instead of re-downloading',
    (WidgetTester tester) async {
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      SharedPreferences.setMockInitialValues({});
      final fakeApi = _FakeTelegramApiClient();
      final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      fakeApi.serverChats = [
        TelegramChat(
          peer: 'user:1888',
          title: '下载测试会话',
          kind: '私聊',
          preview: '附带测试文件',
          date: nowSec,
          unread: 0,
          readOnly: false,
          topMessageId: 109,
        ),
      ];
      fakeApi.serverMessagesByPeer['user:1888'] = [
        TelegramMessage(
          id: 109,
          date: nowSec,
          sender: '下载测试会话',
          text: '附带测试文件',
          outgoing: false,
          attachment: const TelegramAttachment(
            kind: 'file',
            fileName: 'report_2026.pdf',
            size: 2048,
            mimeType: 'application/pdf',
            url: 'https://example.test/api/telegram/file?id=109',
          ),
        ),
      ];
      final appState = AppState(customApi: fakeApi);
      await appState.telegramNotifications.setSystemNotificationsEnabled(false);
      appState.updateTelegramReadingContext(
        isTelegramViewActive: true,
        isAppForeground: true,
      );
      addTearDown(appState.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: VideoPlatformTheme.buildTheme(),
          home: Scaffold(body: TelegramScreen(appState: appState)),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      await tester.tap(find.byIcon(Icons.refresh_rounded).first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      await tester.tap(find.text('下载测试会话').first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      // Verify the file card 'report_2026.pdf' is visible with its download button
      expect(find.text('report_2026.pdf'), findsOneWidget);
      final dlBtn = find.byTooltip('下载保存到本机电脑');
      expect(dlBtn, findsOneWidget);
      expect(fakeApi.downloadTelegramBytesCount, 0);

      // Tap the local download button
      await tester.tap(dlBtn);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      // 1. Download executed once
      expect(fakeApi.downloadTelegramBytesCount, 1);

      // 2. No bottom SnackBar toast is popped up
      expect(find.byType(SnackBar), findsNothing);

      // 3. The download icon has switched to the green success check icon (Icons.check_circle_rounded)
      expect(find.byKey(const ValueKey('file_l_true_false')), findsOneWidget);
      final iconWidget = tester.widget<Icon>(
        find.byKey(const ValueKey('file_l_true_false')),
      );
      expect(iconWidget.icon, Icons.check_circle_rounded);

      // 4. Tapping the success icon button again opens the file location and does NOT re-download
      final openBtn = find.ancestor(
        of: find.byKey(const ValueKey('file_l_true_false')),
        matching: find.byType(IconButton),
      );
      expect(openBtn, findsOneWidget);
      await tester.tap(openBtn);
      await tester.pump();
      await tester.pump(const Duration(seconds: 3));
      expect(fakeApi.downloadTelegramBytesCount, 1);
    },
  );

  testWidgets(
    'TelegramScreen file preview supports common formats including CSV table view, JSON formatting, PDF, Office/Archive, and local byte fallback',
    (WidgetTester tester) async {
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      SharedPreferences.setMockInitialValues({});
      final fakeApi = _FakeTelegramApiClient();
      final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      fakeApi.serverChats = [
        TelegramChat(
          peer: 'user:1999',
          title: '多格式文件预览会话',
          kind: '私聊',
          preview: '常见文件格式预览测试',
          date: nowSec,
          unread: 0,
          readOnly: false,
          topMessageId: 2203,
        ),
      ];
      fakeApi.serverMessagesByPeer['user:1999'] = [
        TelegramMessage(
          id: 2201,
          date: nowSec - 20,
          sender: '多格式文件预览会话',
          text: '财务报表 CSV',
          outgoing: false,
          attachment: const TelegramAttachment(
            kind: 'file',
            fileName: 'finance_2026.csv',
            size: 1024,
            mimeType: 'text/csv',
            url: 'https://example.test/api/telegram/file?id=2201',
          ),
        ),
        TelegramMessage(
          id: 2202,
          date: nowSec - 10,
          sender: '多格式文件预览会话',
          text: '服务端未解析的 Dart 源码文件',
          outgoing: false,
          attachment: const TelegramAttachment(
            kind: 'file',
            fileName: 'player_engine.dart',
            size: 512,
            mimeType: 'application/octet-stream',
            url: 'https://example.test/api/telegram/file?id=2202',
          ),
        ),
        TelegramMessage(
          id: 2203,
          date: nowSec,
          sender: '多格式文件预览会话',
          text: 'Excel 表格与 PDF 文档',
          outgoing: false,
          attachment: const TelegramAttachment(
            kind: 'file',
            fileName: 'manual_guide.pdf',
            size: 4096,
            mimeType: 'application/pdf',
            url: 'https://example.test/api/telegram/file?id=2203',
          ),
        ),
      ];

      fakeApi.filePreviewsByMsgId[2201] = const TelegramFilePreview(
        name: 'finance_2026.csv',
        size: 1024,
        encoding: 'UTF-8',
        kind: 'text',
        text: '季度,营收,增长率\n2026-Q1,1280万,+18.5%\n2026-Q2,1560万,+21.8%',
      );
      fakeApi.rawFileBytesByMsgId[2202] = Uint8List.fromList(
        utf8.encode(
          'void initPlayerEngine() {\n  print("Hello Telegram Preview");\n}',
        ),
      );
      fakeApi.rawFileBytesByMsgId[2203] = Uint8List.fromList(
        latin1.encode(
          '%PDF-1.4\n1 0 obj << /Type /Page >> endobj\nstream\n(Telegram PDF Inline Preview Text) Tj\nendstream\n',
        ),
      );

      final appState = AppState(customApi: fakeApi);
      await appState.telegramNotifications.setSystemNotificationsEnabled(false);
      appState.updateTelegramReadingContext(
        isTelegramViewActive: true,
        isAppForeground: true,
      );
      addTearDown(appState.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: VideoPlatformTheme.buildTheme(),
          home: Scaffold(body: TelegramScreen(appState: appState)),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      await tester.tap(find.byIcon(Icons.refresh_rounded).first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      await tester.tap(find.text('多格式文件预览会话').first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      // All 3 files show '点击预览' and preview icon button
      expect(find.text('finance_2026.csv'), findsOneWidget);
      expect(find.text('player_engine.dart'), findsOneWidget);
      expect(find.text('manual_guide.pdf'), findsOneWidget);
      expect(find.byTooltip('在线预览文件内容'), findsNWidgets(3));

      // 1. Tap 'finance_2026.csv' to open interactive DataTable CSV preview
      await tester.tap(find.text('finance_2026.csv'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.byType(DataTable), findsOneWidget);
      expect(find.text('2026-Q1'), findsOneWidget);
      expect(find.text('1560万'), findsOneWidget);
      // Close dialog
      await tester.tap(find.byIcon(Icons.close_rounded).last);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      // 2. Tap 'player_engine.dart' -> server throws, client fallback downloads bytes and decodes UTF-8 code
      await tester.tap(find.text('player_engine.dart'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.text('DART'), findsOneWidget);
      expect(find.textContaining('Hello Telegram Preview'), findsOneWidget);
      await tester.tap(find.byIcon(Icons.close_rounded).last);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      // 3. Tap 'manual_guide.pdf' -> client fallback extracts PDF text stream and page summary
      await tester.tap(find.text('manual_guide.pdf'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.text('PDF'), findsOneWidget);
      expect(
        find.textContaining('Telegram PDF Inline Preview Text'),
        findsOneWidget,
      );
      await tester.tap(find.byIcon(Icons.close_rounded).last);
      await tester.pump();
    },
  );

  testWidgets(
    'PeerMeshScreen File Transfer always displays 打开接收文件夹 and invokes native pickFiles on 选择文件发送',
    (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 820));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      SharedPreferences.setMockInitialValues({});

      const nativeChannel = MethodChannel(
        'com.linsion.m3u8_client/native_utils',
      );
      int pickFilesCalls = 0;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(nativeChannel, (MethodCall call) async {
            if (call.method == 'pickFiles') {
              pickFilesCalls++;
              return <Map<String, dynamic>>[];
            }
            if (call.method == 'revealFileInFinder') {
              return true;
            }
            return null;
          });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(nativeChannel, null);
      });

      final appState = AppState();
      addTearDown(appState.dispose);

      // Inject a synthetic LAN peer so the File Transfer tab renders active controls
      PeerMeshService.instance.upsertPeerForTesting(
        PeerDeviceNode(
          deviceId: 'peer_win_test',
          deviceName: 'Windows-Workstation',
          platform: 'windows',
          host: '192.168.1.88',
          port: 9529,
          lastSeenAt: DateTime.now(),
          isLanReachable: true,
        ),
      );
      addTearDown(() {
        PeerMeshService.instance.removePeerForTesting('peer_win_test');
      });

      await tester.pumpWidget(
        MaterialApp(
          theme: VideoPlatformTheme.buildTheme(),
          home: Scaffold(body: PeerMeshScreen(appState: appState)),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      // Switch to 传输文件 & 远端库 tab
      await tester.tap(find.text('传输文件 & 远端库'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      // Verify 打开接收文件夹 button is always present (both top bar and transfer queue header)
      expect(find.text('打开接收文件夹'), findsWidgets);
      expect(find.text('选择文件发送'), findsOneWidget);

      // Tap 选择文件发送 -> should invoke native system file picker ('pickFiles')
      await tester.tap(find.text('选择文件发送'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(pickFilesCalls, 1);
    },
  );

  testWidgets(
    'DownloadsScreen and TelegramScreen display 115云下载 across download entry points',
    (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 820));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      SharedPreferences.setMockInitialValues({});

      final fakeApi = _FakeTelegramApiClient();
      fakeApi.serverChats = [
        const TelegramChat(
          peer: 'user:1998',
          title: '115云下载会话',
          kind: '私聊',
          preview: '分享一个文档附件',
          date: 1700001600,
          unread: 0,
          readOnly: false,
          topMessageId: 2301,
        ),
      ];
      fakeApi.serverMessagesByPeer['user:1998'] = [
        const TelegramMessage(
          id: 2301,
          date: 1700001600,
          sender: '115云下载会话',
          outgoing: false,
          text: '分享一个文档附件与直链 https://example.com/video_demo.mp4',
          links: ['https://example.com/video_demo.mp4'],
          attachment: TelegramAttachment(
            kind: 'file',
            name: 'archive_bundle.zip',
            fileName: 'archive_bundle.zip',
            size: 4096,
            mimeType: 'application/zip',
            url: 'https://example.com/archive_bundle.zip',
          ),
        ),
      ];

      final appState = AppState(customApi: fakeApi);
      await appState.telegramNotifications.setSystemNotificationsEnabled(false);
      addTearDown(appState.dispose);

      // 1. Verify DownloadsScreen create task dialog & batch import dialog include 115云下载 / 批量115云下载
      await tester.pumpWidget(
        MaterialApp(
          theme: VideoPlatformTheme.buildTheme(),
          home: Scaffold(body: DownloadsScreen(appState: appState)),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      await tester.tap(find.text('新建 / 嗅探'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.text('115云下载'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));

      await tester.tap(find.text('批量导入'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.text('批量115云下载'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));

      // 2. Verify TelegramScreen file card displays 115云下载 button
      await tester.pumpWidget(
        MaterialApp(
          theme: VideoPlatformTheme.buildTheme(),
          home: Scaffold(body: TelegramScreen(appState: appState)),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      await tester.tap(find.byIcon(Icons.refresh_rounded).first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      await tester.tap(find.text('115云下载会话').first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.text('archive_bundle.zip'), findsOneWidget);
      expect(find.byTooltip('115云下载'), findsWidgets);

      // 3. Verify message link chip has 115云下载 button and clicking it transitions to 已存115 ✓
      final link115Btn = find.byKey(const ValueKey('tg_msg_link_115_2301_0'));
      expect(link115Btn, findsOneWidget);
      expect(
        find.descendant(of: link115Btn, matching: find.text('115云下载')),
        findsOneWidget,
      );

      await tester.tap(link115Btn);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(
        find.descendant(of: link115Btn, matching: find.text('已存115 ✓')),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: link115Btn,
          matching: find.byIcon(Icons.check_circle_rounded),
        ),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'PeerMeshScreen Remote Desktop defaults to full system desktop capture with 显示系统桌面 and 自动隐藏远端本应用',
    (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 820));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      SharedPreferences.setMockInitialValues({});

      const nativeChannel = MethodChannel(
        'com.linsion.m3u8_client/native_utils',
      );
      int captureCalls = 0;
      int minimizeCalls = 0;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(nativeChannel, (MethodCall call) async {
            if (call.method == 'captureDesktopScreenJpeg') {
              captureCalls++;
              return <String, dynamic>{
                'bytes': Uint8List.fromList(<int>[0xFF, 0xD8, 0xFF, 0xD9]),
                'width': 1920,
                'height': 1080,
              };
            }
            if (call.method == 'minimizeAppWindow') {
              minimizeCalls++;
              return true;
            }
            if (call.method == 'checkDesktopPermissions') {
              return <String, dynamic>{
                'screenCapture': true,
                'accessibility': true,
              };
            }
            return null;
          });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(nativeChannel, null);
      });

      final frame = await PeerMeshService.instance.captureLocalScreenFrame(
        mode: 'desktop',
      );
      expect(captureCalls, 1);
      expect(frame, isNotNull);
      expect(frame!.actualMode, 'desktop');
      expect(frame.width, 1920);
      expect(frame.height, 1080);

      final minOk = await PeerMeshService.instance.minimizeLocalAppWindow();
      expect(minOk, isTrue);
      expect(minimizeCalls, 1);

      final appState = AppState();
      addTearDown(appState.dispose);

      PeerMeshService.instance.upsertPeerForTesting(
        PeerDeviceNode(
          deviceId: 'peer_rdp_test',
          deviceName: 'Remote-Desktop-PC',
          platform: 'windows',
          host: '192.168.1.99',
          port: 18190,
          lastSeenAt: DateTime.now(),
          isLanReachable: true,
        ),
      );
      addTearDown(() {
        PeerMeshService.instance.removePeerForTesting('peer_rdp_test');
      });

      await tester.pumpWidget(
        MaterialApp(
          theme: VideoPlatformTheme.buildTheme(),
          home: Scaffold(body: PeerMeshScreen(appState: appState)),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.text('显示系统桌面'), findsOneWidget);
      expect(find.text('自动隐藏远端本应用'), findsOneWidget);
      expect(find.text('🖥️ 控制整个系统桌面/设备'), findsOneWidget);
    },
  );

  testWidgets(
    'TelegramScreen supports voice message recording & sending, speech-to-text input, and in-app voice call console',
    (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 820));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      SharedPreferences.setMockInitialValues({});

      const nativeChannel = MethodChannel(
        'com.linsion.m3u8_client/native_utils',
      );
      int startRecordCalls = 0;
      int stopRecordCalls = 0;
      int sttCalls = 0;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(nativeChannel, (MethodCall call) async {
            if (call.method == 'startVoiceRecording') {
              startRecordCalls++;
              return <String, dynamic>{
                'ok': true,
                'path': '/tmp/voice_test.m4a',
                'mimeType': 'audio/mp4',
              };
            }
            if (call.method == 'stopVoiceRecording') {
              stopRecordCalls++;
              final wavBytes = NativeUtilsChannelHub.buildValidPcmWavBytes(
                durationSeconds: 3,
              );
              return <String, dynamic>{
                'ok': true,
                'path': '/tmp/voice_test.wav',
                'name': 'voice_2026-11-26_09-30-00.wav',
                'mimeType': 'audio/wav',
                'duration': 3,
                'size': wavBytes.length,
                'bytes': wavBytes,
              };
            }
            if (call.method == 'cancelVoiceRecording') {
              return true;
            }
            if (call.method == 'recognizeVoiceToText') {
              sttCalls++;
              return <String, dynamic>{'ok': true, 'text': '你好，这是语音转文字测试内容'};
            }
            return null;
          });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(nativeChannel, null);
      });

      final fakeApi = _FakeTelegramApiClient();
      fakeApi.serverChats = [
        const TelegramChat(
          peer: 'user:3001',
          title: '语音通话与语音发送好友',
          kind: '私聊',
          preview: '在线可通话',
          date: 1700002000,
          unread: 0,
          readOnly: false,
          topMessageId: 3101,
        ),
      ];
      fakeApi.serverMessagesByPeer['user:3001'] = [
        const TelegramMessage(
          id: 3101,
          date: 1700002000,
          sender: '语音通话与语音发送好友',
          outgoing: false,
          text: '我们可以语音聊天或直接打语音电话',
        ),
      ];

      final appState = AppState(customApi: fakeApi);
      await appState.telegramNotifications.setSystemNotificationsEnabled(false);
      addTearDown(appState.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: VideoPlatformTheme.buildTheme(),
          home: Scaffold(body: TelegramScreen(appState: appState)),
        ),
      );
      for (int i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }

      await tester.tap(find.byIcon(Icons.refresh_rounded).first);
      for (int i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }

      await tester.tap(find.text('语音通话与语音发送好友').first);
      for (int i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }

      // 1. Test Voice-to-Text (`语音转文字`)
      final voiceBtn = find.byKey(const ValueKey('tg_voice_record_btn'));
      expect(voiceBtn, findsOneWidget);
      await tester.tap(voiceBtn);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 120));

      expect(startRecordCalls, 1);
      expect(
        find.byKey(const ValueKey('tg_voice_recording_bar')),
        findsOneWidget,
      );

      await tester.tap(find.byKey(const ValueKey('tg_voice_to_text_btn')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(sttCalls, 1);
      expect(find.text('你好，这是语音转文字测试内容'), findsWidgets);

      // 2. Test Voice Message Recording & Direct Sending (`发送语音`)
      await tester.tap(voiceBtn);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 120));
      expect(startRecordCalls, 2);

      await tester.tap(find.byKey(const ValueKey('tg_send_voice_btn')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 150));

      expect(stopRecordCalls, 2);

      // 3. Test In-App Telegram Voice Call Console (`发起 Telegram 语音通话`)
      final callBtn = find.byKey(const ValueKey('tg_voice_call_btn'));
      expect(callBtn, findsOneWidget);
      await tester.tap(callBtn);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(
        find.byKey(const ValueKey('tg_voice_call_dialog')),
        findsOneWidget,
      );
      expect(find.text('Telegram 实时语音通话'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('tg_call_push_chunk_btn')),
        findsOneWidget,
      );

      // Hang up the call
      await tester.tap(find.byKey(const ValueKey('tg_call_hangup_btn')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.byKey(const ValueKey('tg_voice_call_dialog')), findsNothing);
    },
  );

  testWidgets(
    'TelegramScreen supports editing already-sent outgoing messages in place (only 1 message, not 2) and @mention autocomplete in compose box',
    (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 820));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final fakeApi = _FakeTelegramApiClient();
      fakeApi.nextSentMessageId = 5200;
      fakeApi.serverChats = const [
        TelegramChat(
          peer: 'chat:5001',
          title: '技术讨论群',
          kind: '群组',
          preview: '大家下午好',
          date: 1700003000,
          unread: 0,
          readOnly: false,
          topMessageId: 5102,
        ),
      ];
      fakeApi.serverMessagesByPeer['chat:5001'] = [
        const TelegramMessage(
          id: 5101,
          date: 1700002900,
          sender: '张工程师',
          outgoing: false,
          text: '请问新版客户端什么时候发布？',
        ),
        const TelegramMessage(
          id: 5102,
          date: 1700003000,
          sender: '我',
          outgoing: true,
          text: '预计今天下午三点发布初版',
        ),
      ];

      final appState = AppState(customApi: fakeApi);
      await appState.telegramNotifications.setSystemNotificationsEnabled(false);
      addTearDown(appState.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: VideoPlatformTheme.buildTheme(),
          home: Scaffold(body: TelegramScreen(appState: appState)),
        ),
      );
      for (int i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }

      await tester.tap(find.byIcon(Icons.refresh_rounded).first);
      for (int i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }

      await tester.tap(find.text('技术讨论群').first);
      for (int i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }

      expect(find.text('预计今天下午三点发布初版'), findsWidgets);

      // 1. Click "编辑" on the already-sent outgoing message (id: 5102)
      final editBtn = find.byKey(const ValueKey('tg_msg_edit_btn_5102'));
      expect(editBtn, findsOneWidget);
      await tester.tap(editBtn);
      await tester.pump();

      // Verify editing banner appears and compose box is pre-filled with original message text
      expect(
        find.byKey(const ValueKey('tg_editing_message_banner')),
        findsOneWidget,
      );
      final composeField = find.byKey(const ValueKey('tg_compose_text_field'));
      expect(composeField, findsOneWidget);
      expect(
        tester.widget<TextField>(composeField).controller?.text,
        '预计今天下午三点发布初版',
      );

      // Modify the text and click the Send / Save Edit button
      await tester.enterText(composeField, '预计今天下午五点正式发布新版');
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('tg_send_message_btn')));
      for (int i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }

      // Verify the editing banner closed, old message 5102 was revoked, and ONLY 1 updated message is shown (old text is gone!)
      expect(
        find.byKey(const ValueKey('tg_editing_message_banner')),
        findsNothing,
      );
      expect(fakeApi.deletedMessageIds, contains(5102));
      expect(find.text('预计今天下午三点发布初版'), findsNothing);
      expect(find.text('预计今天下午五点正式发布新版'), findsWidgets);
      expect(find.text('已编辑'), findsOneWidget);

      // 2. Test @mention autocomplete in the compose input box
      await tester.tap(find.byKey(const ValueKey('tg_compose_mention_btn')));
      await tester.pump();

      expect(
        find.byKey(const ValueKey('tg_mention_autocomplete_bar')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('tg_mention_item_张工程师')),
        findsOneWidget,
      );

      // Select "@张工程师" from the mention popup
      await tester.tap(find.byKey(const ValueKey('tg_mention_item_张工程师')));
      await tester.pump();

      expect(
        find.byKey(const ValueKey('tg_mention_autocomplete_bar')),
        findsNothing,
      );
      expect(tester.widget<TextField>(composeField).controller?.text, '@张工程师 ');

      // Also test typing "@张" directly in the input box triggers @mention autocomplete
      await tester.enterText(composeField, '你好 @张');
      await tester.pump();
      expect(
        find.byKey(const ValueKey('tg_mention_autocomplete_bar')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const ValueKey('tg_mention_item_张工程师')));
      await tester.pump();
      expect(
        tester.widget<TextField>(composeField).controller?.text,
        '你好 @张工程师 ',
      );
    },
  );

  testWidgets(
    'TelegramScreen renders AnimatedSticker.tgs Lottie vector stickers, interactive preview dialog, and compose TGS sticker picker',
    (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 820));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final fakeApi = _FakeTelegramApiClient();
      final presetTgsBytes = TelegramBuiltinTgsStickers.presets.first.tgsBytes;
      final parsedComp = TelegramTgsLottieComposition.tryParseBytes(
        presetTgsBytes,
      );
      expect(parsedComp, isNotNull);
      expect(parsedComp!.hasDrawableShapes, isTrue);

      fakeApi.rawFileBytesByMsgId[6101] = presetTgsBytes;
      fakeApi.serverChats = const [
        TelegramChat(
          peer: 'user:6001',
          title: '表情包测试好友',
          kind: '私聊',
          preview: '[动态贴纸]',
          date: 1700004000,
          unread: 0,
          readOnly: false,
          topMessageId: 6101,
        ),
      ];
      fakeApi.serverMessagesByPeer['user:6001'] = [
        TelegramMessage(
          id: 6101,
          date: 1700004000,
          sender: '表情包测试好友',
          outgoing: false,
          text: '',
          attachment: TelegramAttachment(
            kind: 'file',
            name: 'AnimatedSticker.tgs',
            fileName: 'AnimatedSticker.tgs',
            mimeType: 'application/x-tgsticker',
            size: presetTgsBytes.length,
            url: 'https://example.test/api/telegram/file?message_id=6101',
          ),
        ),
      ];

      final appState = AppState(customApi: fakeApi);
      await appState.telegramNotifications.setSystemNotificationsEnabled(false);
      addTearDown(appState.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: VideoPlatformTheme.buildTheme(),
          home: Scaffold(body: TelegramScreen(appState: appState)),
        ),
      );
      for (int i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }

      await tester.tap(find.byIcon(Icons.refresh_rounded).first);
      for (int i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }

      await tester.tap(find.text('表情包测试好友').first);
      for (int i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }

      // 1. Verify AnimatedSticker.tgs renders as an animated sticker card in the chat bubble
      expect(
        find.byKey(const ValueKey('tg_sticker_card_6101')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('tg_animated_sticker_view_6101')),
        findsOneWidget,
      );
      expect(find.text('动态贴纸 · AnimatedSticker.tgs'), findsOneWidget);

      // 2. Tap zoom button to open the interactive AnimatedSticker.tgs preview dialog
      await tester.tap(find.byKey(const ValueKey('tg_sticker_zoom_btn_6101')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 150));

      expect(
        find.byKey(const ValueKey('tg_sticker_preview_dialog')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('tg_sticker_dialog_play_pause_btn')),
        findsOneWidget,
      );

      // Close preview dialog
      await tester.tap(find.byIcon(Icons.close_rounded).last);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(
        find.byKey(const ValueKey('tg_sticker_preview_dialog')),
        findsNothing,
      );

      // 3. Open the Emoji & Sticker Panel and switch to the "✨ 贴纸" (AnimatedSticker.tgs) tab
      await tester.tap(
        find.byIcon(Icons.sentiment_satisfied_alt_rounded).first,
      );
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('tg_emoji_tab_tgs_stickers')));
      await tester.pump();

      expect(
        find.byKey(const ValueKey('tg_animated_stickers_grid')),
        findsOneWidget,
      );
      final thumbsUpPreset = find.byKey(
        const ValueKey('tg_builtin_tgs_sticker_thumbs_up'),
      );
      expect(thumbsUpPreset, findsOneWidget);

      // Tap the preset animated TGS sticker to send it
      await tester.tap(thumbsUpPreset);
      for (int i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(fakeApi.sendCompleted, isTrue);
    },
  );

  testWidgets(
    'SourcePickerDialog in Android TV mode allows D-Pad Right navigation from source tile to speed test and pin buttons',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      const src1 = VodSource(
        id: 'src_1',
        name: '量子资源',
        api: 'https://cj.lziapi.com/api.php/provide/vod/',
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SourcePickerDialog(
              sources: const [src1],
              selectedSource: src1,
              onSelect: (_) {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Initial focus is on the selected source tile; press D-Pad Right to focus the speed test button
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      final testBtnFinder = find.byKey(
        const ValueKey('source_picker_test_btn_src_1'),
      );
      expect(testBtnFinder, findsOneWidget);

      // Press D-Pad Right again to move focus from speed test button to the pin button
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      final pinBtnFinder = find.byKey(
        const ValueKey('source_picker_pin_btn_src_1'),
      );
      expect(pinBtnFinder, findsOneWidget);

      // Press Enter / Select on the pin button to pin the source
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(find.byIcon(Icons.push_pin_rounded), findsWidgets);
    },
  );

  testWidgets(
    'MobileEdgeSwipeBack triggers onBack on left-edge horizontal swipe gesture across screen widths',
    (tester) async {
      bool didTriggerBack = false;
      await tester.pumpWidget(
        MaterialApp(
          home: MobileEdgeSwipeBack(
            onBack: () {
              didTriggerBack = true;
            },
            child: const Scaffold(body: SizedBox.expand()),
          ),
        ),
      );

      // Start touch inside the left edge zone (x = 12) and swipe right by 90px
      await tester.timedDragFrom(
        const Offset(12, 300),
        const Offset(90, 0),
        const Duration(milliseconds: 120),
      );
      await tester.pumpAndSettle();

      expect(didTriggerBack, isTrue);
    },
  );

  testWidgets(
    'Mobile PeerMeshScreen File Transfer integrates Local Video Media Library for file picking and receive folder location',
    (WidgetTester tester) async {
      // Simulate iPhone mobile portrait screen size
      await tester.binding.setSurfaceSize(const Size(390, 844));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      SharedPreferences.setMockInitialValues({});

      // Prepare temporary local video library directory & sample video file
      final tempRoot = Directory.systemTemp.createTempSync('peer_mobile_lib_');
      final sampleVideo = File(
        '${tempRoot.path}${Platform.pathSeparator}mobile_clip.mp4',
      );
      sampleVideo.writeAsBytesSync(List<int>.filled(256, 7));
      final customRecvDir = Directory(
        '${tempRoot.path}${Platform.pathSeparator}custom_recv_box',
      );
      customRecvDir.createSync(recursive: true);
      addTearDown(() async {
        await PeerMeshService.instance.setCustomReceiveDirectory('');
        if (tempRoot.existsSync()) {
          tempRoot.deleteSync(recursive: true);
        }
      });

      await PeerMeshService.instance.setCustomReceiveDirectory(
        customRecvDir.path,
      );

      final appState = AppState();
      int? navigatedTab;
      appState.onNavigateToTab = (idx) => navigatedTab = idx;
      addTearDown(appState.dispose);

      PeerMeshService.instance.upsertPeerForTesting(
        PeerDeviceNode(
          deviceId: 'peer_mobile_target',
          deviceName: '客厅 Apple TV',
          platform: 'apple_tv',
          host: '192.168.1.99',
          port: 19999,
          lastSeenAt: DateTime.now(),
          isLanReachable: true,
        ),
      );
      addTearDown(() {
        PeerMeshService.instance.removePeerForTesting('peer_mobile_target');
      });

      await tester.pumpWidget(
        MaterialApp(
          theme: VideoPlatformTheme.buildTheme(),
          home: Scaffold(body: PeerMeshScreen(appState: appState)),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      // Switch to 传输文件 & 远端库 on mobile viewport (scroll horizontal tab bar into view first)
      await tester.ensureVisible(find.text('传输文件 & 远端库'));
      await tester.pump();
      await tester.tap(find.text('传输文件 & 远端库'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.text('从视频资料库选择'), findsOneWidget);
      expect(find.text('接收位置设置'), findsOneWidget);
      expect(find.textContaining('custom_recv_box'), findsOneWidget);

      // Tap 资料库查看 -> jumps AppState to MediaLibraryScreen (tab 3) with target dir
      await tester.tap(find.text('资料库查看'));
      await tester.pump();
      expect(navigatedTab, 3);
      final jumpTarget = appState.consumePendingMediaLibraryJumpTarget();
      expect(jumpTarget, isNotNull);
      expect(jumpTarget!.dirPath, customRecvDir.path);

      // Open 从视频资料库选择 dialog -> switch to 互联接收目录 / navigate up to tempRoot -> see mobile_clip.mp4
      await tester.tap(find.text('从视频资料库选择'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(find.text('从视频资料库选择文件发送'), findsOneWidget);
      await tester.tap(find.text('互联接收目录'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      await tester.tap(find.byTooltip('返回上一级目录'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(find.text('mobile_clip.mp4'), findsOneWidget);
      await tester.tap(find.text('mobile_clip.mp4'));
      await tester.pump();
      expect(find.text('发送已选 (1)'), findsOneWidget);

      await tester.tap(find.text('取消'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      // Open 接收位置设置 dialog and confirm setting directory
      await tester.tap(find.text('接收位置设置'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('设置接收文件与本地视频资料库位置'), findsOneWidget);
      await tester.tap(find.text('设为接收与共享位置'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
    },
  );

  testWidgets(
    'Cross-platform openLocalFile and MediaLibraryScreen / DownloadsScreen support opening local files and associated software',
    (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 820));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      SharedPreferences.setMockInitialValues({});

      final tempDir = Directory.systemTemp.createTempSync('open_local_test_');
      final samplePdf = File(
        '${tempDir.path}${Platform.pathSeparator}manual_doc.pdf',
      );
      samplePdf.writeAsBytesSync(List<int>.filled(128, 3));
      addTearDown(() {
        if (tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
      });

      const nativeChannel = MethodChannel(
        'com.linsion.m3u8_client/native_utils',
      );
      final recordedCalls = <Map<String, dynamic>>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(nativeChannel, (MethodCall call) async {
            if (call.method == 'openLocalFile') {
              final args = Map<String, dynamic>.from(call.arguments as Map);
              recordedCalls.add(args);
              return true;
            }
            if (call.method == 'pickFiles') {
              return <Map<String, dynamic>>[
                {'name': 'manual_doc.pdf', 'path': samplePdf.path, 'size': 128},
              ];
            }
            return null;
          });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(nativeChannel, null);
      });

      final appState = AppState();
      addTearDown(appState.dispose);

      // 1. Verify DownloadsScreen displays 打开本地文件 button
      await tester.pumpWidget(
        MaterialApp(
          theme: VideoPlatformTheme.buildTheme(),
          home: Scaffold(body: DownloadsScreen(appState: appState)),
        ),
      );
      await tester.pump();
      expect(find.text('打开本地文件'), findsOneWidget);

      // 2. Verify MediaLibraryScreen displays 打开本地文件, opens action sheet for non-media PDF, and invokes openLocalFile (default & chooser)
      await tester.pumpWidget(
        MaterialApp(
          theme: VideoPlatformTheme.buildTheme(),
          home: Scaffold(body: MediaLibraryScreen(appState: appState)),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.text('打开本地文件'), findsOneWidget);
      await tester.tap(find.text('打开本地文件'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(find.text('用默认软件打开'), findsOneWidget);
      expect(find.text('选择关联软件打开'), findsOneWidget);

      await tester.tap(find.text('选择关联软件打开'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(recordedCalls.length, 1);
      expect(recordedCalls.first['path'], samplePdf.path);
      expect(recordedCalls.first['showChooser'], isTrue);

      final okDefault = await NativeUtilsChannelHub.openLocalFile(
        samplePdf.path,
        showAppChooser: false,
      );
      expect(okDefault, isTrue);
      expect(recordedCalls.length, 2);
      expect(recordedCalls.last['showChooser'], isFalse);
    },
  );

  testWidgets(
    'Watch history stays strictly unrecorded across local playback, server auto-log refresh, and cross-device settings when watchHistoryEnabled is false',
    (WidgetTester tester) async {
      SharedPreferences.setMockInitialValues({});
      final fakeApi = _FakeTelegramApiClient();
      final appState = AppState(customApi: fakeApi);
      addTearDown(appState.dispose);

      const src = VodSource(
        id: 'custom_0',
        name: '量子资源',
        api: 'https://example.test/api.php/provide/vod/',
      );
      const oldDetail = VodDetail(
        vodId: 'vod_old_1',
        vodName: '旧记录影片',
        vodPic: '',
        typeName: '剧情',
        vodRemarks: 'HD',
      );

      // 1. Record 1 pre-existing watch history item while enabled
      await appState.recordWatchHistory(
        source: src,
        detail: oldDetail,
        episodeTitle: '第01集',
        lineName: '线路A',
        positionSeconds: 95,
        durationSeconds: 3600,
      );
      expect(appState.history, hasLength(1));
      expect(fakeApi.serverLibraryHistory, hasLength(1));

      // 2. Disable watch history via LibraryHistoryScreen toggle switch (verify single clean toggle on both tabs)
      await tester.pumpWidget(
        MaterialApp(
          theme: VideoPlatformTheme.buildTheme(),
          home: Scaffold(body: LibraryHistoryScreen(appState: appState)),
        ),
      );
      await tester.pump(const Duration(milliseconds: 100));

      // Tap directly at the center of the Switch inside library_watch_history_toggle_btn
      await tester.tapAt(tester.getCenter(find.byType(Switch)));
      await tester.pump(const Duration(milliseconds: 100));
      expect(appState.watchHistoryEnabled, isFalse);
      expect(find.text('记录已关闭'), findsOneWidget);

      // Switch to Tab 1 ('我的收藏') and confirm the toggle badge remains visible and says '记录已关闭'
      await tester.tap(find.textContaining('我的收藏'));
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('记录已关闭'), findsOneWidget);

      // 3. Direct API upsertLibraryItem('history', ...) is physically blocked by allowHistoryWriteGuard
      final blockedItem = LibraryItem(
        source: src.librarySourceKey,
        vodId: 'vod_blocked_2',
        title: '不应记录的影片',
        poster: '',
        remark: '4K',
        episode: '第02集',
        line: '线路A',
        position: 200,
        duration: 4000,
        updated: DateTime.now().millisecondsSinceEpoch + 1000,
      );
      await fakeApi.upsertLibraryItem('history', blockedItem);
      expect(
        fakeApi.serverLibraryHistory.any((h) => h.vodId == 'vod_blocked_2'),
        isFalse,
      );

      // 4. Even if backend server / another device inserted a new history item on server after disabling,
      //    refreshLibrary() rejects it, preserves only pre-incognito snapshot, and deletes the intruder from server!
      final intruderTs = DateTime.now().millisecondsSinceEpoch + 5000;
      fakeApi.serverLibraryHistory.insert(
        0,
        LibraryItem(
          source: src.librarySourceKey,
          vodId: 'vod_server_intruder_3',
          title: '服务端自动写入的无痕影片',
          poster: '',
          remark: 'HD',
          episode: '第03集',
          line: '线路B',
          position: 500,
          duration: 3600,
          updated: intruderTs,
        ),
      );
      await appState.refreshLibrary();
      await tester.pump(const Duration(milliseconds: 50));

      expect(appState.history.map((h) => h.vodId).toList(), ['vod_old_1']);
      expect(
        fakeApi.deletedServerHistoryKeys,
        contains('${src.librarySourceKey}|vod_server_intruder_3'),
      );
      expect(appState.findHistoryItem(src, 'vod_old_1'), isNull);
      expect(appState.getVodProgress(src.id, 'vod_old_1'), isNull);
    },
  );

  testWidgets(
    'Mobile VodDetailPlayerScreen renders 115 accelerate button cleanly on 360x780 and 320x640 without AppBar or stage layout overflow',
    (WidgetTester tester) async {
      SharedPreferences.setMockInitialValues({});
      final fakeApi = _FakeTelegramApiClient();
      final appState = AppState(customApi: fakeApi);
      addTearDown(appState.dispose);

      const src = VodSource(
        id: 'custom_0',
        name: '量子资源',
        api: 'https://example.test/api.php/provide/vod/',
      );

      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(360, 780);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);

      final testPlatform1 = _PlaybackIndicatorPlayer();
      await tester.pumpWidget(
        MaterialApp(
          theme: VideoPlatformTheme.buildTheme(),
          home: VodDetailPlayerScreen(
            appState: appState,
            source: src,
            vodId: 'vod_mobile_115',
            initialTitle: '星际穿越 4K HDR 导演剪辑超长版',
            initialPoster: '',
            testPlayer: Player(platformPlayer: testPlatform1),
          ),
        ),
      );
      for (int i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 80));
      }
      expect(tester.takeException(), isNull);

      // Verify exactly 1 clean Video115AccelerateButton on portrait mobile (in the quick action row, not triply stacked/crushed)
      final btnFinder = find.byType(Video115AccelerateButton);
      expect(btnFinder, findsOneWidget);

      final btnSize = tester.getSize(btnFinder);
      expect(btnSize.width, greaterThanOrEqualTo(85.0));
      expect(btnSize.height, lessThanOrEqualTo(40.0));

      // Verify AppBar title still has generous readable width on 360px phone
      final appBarTitleSize = tester.getSize(
        find.descendant(
          of: find.byType(AppBar),
          matching: find.textContaining('星际穿越'),
        ),
      );
      expect(appBarTitleSize.width, greaterThan(90.0));

      // Unmount first player before mounting second
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 100));

      // Also test ultra-narrow 320x640 phone at 1.2x font scale with watchHistoryEnabled=false: zero overflow & zero history recorded!
      await appState.setWatchHistoryEnabled(false);
      final testPlatform2 = _PlaybackIndicatorPlayer();
      tester.view.physicalSize = const Size(320, 640);
      await tester.pumpWidget(
        MaterialApp(
          theme: VideoPlatformTheme.buildTheme(),
          builder:
              (context, child) => MediaQuery(
                data: MediaQuery.of(
                  context,
                ).copyWith(textScaler: const TextScaler.linear(1.2)),
                child: child!,
              ),
          home: VodDetailPlayerScreen(
            key: const ValueKey('narrow_320_player'),
            appState: appState,
            source: src,
            vodId: 'vod_incognito_mobile',
            initialTitle: '星际穿越 4K HDR 导演剪辑超长版',
            initialPoster: '',
            testPlayer: Player(platformPlayer: testPlatform2),
          ),
        ),
      );
      for (int i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 80));
      }
      expect(tester.takeException(), isNull);

      // Simulate playback progress ticks while watchHistoryEnabled == false, then exit player
      testPlatform2.showPosition(
        Media('https://example.test/video/ep1.mp4'),
        const Duration(seconds: 120),
      );
      await tester.pump(const Duration(seconds: 6));
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 100));

      expect(appState.history, isEmpty);
      expect(fakeApi.serverLibraryHistory, isEmpty);
    },
  );

  testWidgets(
    'Remote Desktop supports LGF1 binary frame codec, 30/60 FPS presets, zero-delay hardware mouse down/drag/up/right_click, and direct physical keyboard passthrough',
    (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 820));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      SharedPreferences.setMockInitialValues({});

      // 1. Verify zero-Base64 'LGF1' 16-byte binary frame encoder/decoder & fast static-frame digest
      final samplePng = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==',
      );
      final packet = PeerMeshService.encodeBinaryScreenFrame(
        imageBytes: samplePng,
        actualMode: 'desktop',
        mimeType: 'image/png',
        width: 1920,
        height: 1080,
        seq: 42,
        sentAtMs: 12345,
      );
      expect(packet.length, 16 + samplePng.length);
      final decoded = PeerMeshService.tryDecodeBinaryScreenFrame(packet);
      expect(decoded, isNotNull);
      expect(decoded!.mode, 'desktop');
      expect(decoded.mimeType, 'image/png');
      expect(decoded.width, 1920);
      expect(decoded.height, 1080);
      expect(decoded.seq, 42);
      expect(decoded.sentAtLowMs, 12345);
      expect(decoded.bytes, equals(samplePng));
      expect(
        PeerMeshService.computeFastFrameDigest(samplePng),
        equals(
          PeerMeshService.computeFastFrameDigest(Uint8List.fromList(samplePng)),
        ),
      );

      // 2. Verify live Remote Desktop canvas zero-delay hardware mouse & physical keyboard passthrough
      final sentCommands = <Map<String, dynamic>>[];
      final mesh = PeerMeshService.instance;
      mesh.customFetchScreenForTesting =
          (_) async => (
            bytes: samplePng,
            captureMode: 'desktop',
            width: 1920,
            height: 1080,
          );
      mesh.customControlInterceptorForTesting = (_, payload) async {
        sentCommands.add(Map<String, dynamic>.from(payload));
        return true;
      };
      addTearDown(() {
        mesh.customFetchScreenForTesting = null;
        mesh.customControlInterceptorForTesting = null;
        mesh.removePeerForTesting('peer_fast_lan');
      });

      mesh.upsertPeerForTesting(
        PeerDeviceNode(
          deviceId: 'peer_fast_lan',
          deviceName: 'MacStudio-LAN',
          platform: 'macos',
          host: '192.168.1.50',
          port: 18190,
          lastSeenAt: DateTime.now(),
          // Route via HTTP/test hook deterministically in FakeAsync widget test
          isLanReachable: false,
        ),
      );

      final appState = AppState();
      addTearDown(appState.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: VideoPlatformTheme.buildTheme(),
          home: Scaffold(body: PeerMeshScreen(appState: appState)),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      // Default FPS is now 30 FPS 高刷 (with 60 FPS 极速 available)
      expect(find.text('30 FPS 高刷'), findsOneWidget);

      // Connect desktop stream -> mounts interactive canvas immediately
      await tester.tap(find.text('连接桌面'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));

      final ivFinder = find.byType(InteractiveViewer);
      expect(ivFinder, findsOneWidget);
      final center = tester.getCenter(ivFinder);

      sentCommands.clear();
      // Hardware mouse left down -> drag -> up (0ms gesture arena delay!)
      final mouseGesture = await tester.createGesture(
        kind: PointerDeviceKind.mouse,
        buttons: kPrimaryMouseButton,
      );
      await mouseGesture.down(center);
      await tester.pump();
      expect(
        sentCommands.any((c) => c['action'] == 'mouse' && c['type'] == 'down'),
        isTrue,
      );

      await tester.pump(const Duration(milliseconds: 30));
      await mouseGesture.moveBy(const Offset(40, 25));
      await tester.pump(const Duration(milliseconds: 30));
      expect(
        sentCommands.any((c) => c['action'] == 'mouse' && c['type'] == 'drag'),
        isTrue,
      );

      await mouseGesture.up();
      await tester.pump();
      expect(
        sentCommands.any((c) => c['action'] == 'mouse' && c['type'] == 'up'),
        isTrue,
      );

      // Hardware mouse right-click -> immediate 'right_click'
      final rightMouse = await tester.createGesture(
        kind: PointerDeviceKind.mouse,
        buttons: kSecondaryMouseButton,
      );
      await rightMouse.down(center);
      await rightMouse.up();
      await tester.pump();
      expect(
        sentCommands.any(
          (c) => c['action'] == 'mouse' && c['type'] == 'right_click',
        ),
        isTrue,
      );

      // Physical keyboard direct passthrough while canvas is focused ('a' + Enter + Backspace)
      sentCommands.clear();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyA, character: 'a');
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyA);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.backspace);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.backspace);
      await tester.pump();

      expect(
        sentCommands.any((c) => c['action'] == 'text' && c['text'] == 'a'),
        isTrue,
      );
      expect(
        sentCommands.any((c) => c['action'] == 'key' && c['key'] == 'enter'),
        isTrue,
      );
      expect(
        sentCommands.any(
          (c) => c['action'] == 'key' && c['key'] == 'backspace',
        ),
        isTrue,
      );

      // Stop stream cleanly so periodic timer is cancelled before tearDown
      await tester.tap(find.text('停止远控'));
      await tester.pump();
    },
  );

  testWidgets(
    'Cross-network interconnection supports LGW2 ChaCha20 binary stream encryption, IPv6/HTTPS/STUN/Invite tokens, high-clarity 1920P/2560P presets, and pipelined P2P/WAN push streaming',
    (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1360, 840));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      SharedPreferences.setMockInitialValues({});

      // 1. Verify LGW2 ChaCha20 binary encryption/decryption & tamper rejection
      final key32 = Uint8List.fromList(
        List<int>.generate(32, (i) => (i * 7 + 13) & 0xFF),
      );
      final samplePng = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==',
      );
      final lgf1 = PeerMeshService.encodeBinaryScreenFrame(
        imageBytes: samplePng,
        actualMode: 'desktop',
        mimeType: 'image/png',
        width: 2560,
        height: 1440,
        seq: 77,
      );
      final encryptedBin = PeerMeshService.encryptWanBinary(
        lgf1,
        key32,
        payloadKind: 0x02,
      );
      final decryptedBin = PeerMeshService.decryptWanBinary(
        encryptedBin,
        key32,
      );
      expect(decryptedBin, isNotNull);
      expect(decryptedBin!.kind, 0x02);
      expect(decryptedBin.bytes, equals(lgf1));

      final tampered = Uint8List.fromList(encryptedBin);
      tampered[tampered.length - 1] ^= 0xFF;
      expect(PeerMeshService.decryptWanBinary(tampered, key32), isNull);

      // 2. Verify IPv6 bracketed endpoints, HTTPS/WSS tunnel endpoints & connection labels
      final v6Spec = PeerMeshService.parseEndpointSpec(
        '[240e:3a1:8888::66]:18190',
      );
      expect(v6Spec, isNotNull);
      expect(v6Spec!.host, '240e:3a1:8888::66');
      expect(v6Spec.port, 18190);
      expect(v6Spec.scheme, 'http');

      final bareV6Spec = PeerMeshService.parseEndpointSpec('240e:3a1:8888::99');
      expect(bareV6Spec, isNotNull);
      expect(bareV6Spec!.host, '240e:3a1:8888::99');
      expect(bareV6Spec.port, 18190);

      final httpsSpec = PeerMeshService.parseEndpointSpec(
        'https://my-mac.example.com',
      );
      expect(httpsSpec, isNotNull);
      expect(httpsSpec!.scheme, 'https');
      expect(httpsSpec.host, 'my-mac.example.com');
      expect(httpsSpec.port, 443);

      final v6Node = PeerDeviceNode(
        deviceId: 'peer_v6',
        deviceName: '异地 5G Mac',
        platform: 'macos',
        host: '240e:3a1:8888::66',
        port: 18190,
        directPathType: 'ipv6',
        lastSeenAt: DateTime.now(),
        isLanReachable: true,
      );
      expect(v6Node.baseUrl, 'http://[240e:3a1:8888::66]:18190');
      expect(v6Node.wsUrl, 'ws://[240e:3a1:8888::66]:18190/api/peer/ws');
      expect(v6Node.connectionModeLabel, '跨网 IPv6 直连');

      final p2pNode = v6Node.copyWith(
        host: '203.0.113.55',
        isLanReachable: false,
        directPathType: 'p2p_udp',
      );
      expect(p2pNode.connectionModeLabel, '跨网 P2P 直连');

      // 3. Verify RFC 5389 STUN XOR-MAPPED-ADDRESS response parser (203.0.113.42:54321)
      // Port 54321 (0xD431) ^ 0x2112 = 0xF523; IP 203.0.113.42 (CB.00.71.2A) ^ 21.12.A4.42 = EA.12.D5.68
      final stunPkt = Uint8List.fromList([
        0x01, 0x01, 0x00, 0x0C, // Binding Success Response, length 12
        0x21, 0x12, 0xA4, 0x42, // Magic Cookie
        0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, // Transaction ID
        0x00, 0x20, 0x00, 0x08, // XOR-MAPPED-ADDRESS, length 8
        0x00, 0x01, 0xF5, 0x23, // Reserved, IPv4 (0x01), X-Port
        0xEA, 0x12, 0xD5, 0x68, // X-Address
      ]);
      final parsedStun = PeerMeshService.tryParseStunBindingResponse(stunPkt);
      expect(parsedStun, isNotNull);
      expect(parsedStun!.ip, '203.0.113.42');
      expect(parsedStun.port, 54321);

      // 4. Verify lgpeer:// Cross-Network Invite Token round-trip
      final mesh = PeerMeshService.instance;
      final inviteToken = mesh.buildCrossNetworkInviteCode();
      expect(inviteToken, startsWith('lgpeer://'));
      final parsedInvite = PeerMeshService.parseCrossNetworkInviteCode(
        inviteToken,
      );
      expect(parsedInvite, isNotNull);
      expect(parsedInvite!['code'], equals(mesh.pairingCode));

      // 5. Verify PeerMeshScreen Cross-Network Push Stream + 1920P/2560P Clarity + Fast Control
      int lastRequestedMaxWidth = 0;
      int lastRequestedQuality = 0;
      bool lastAutoSharpen = false;
      bool streamClosed = false;
      void Function(
        ({
          Uint8List bytes,
          String mode,
          int width,
          int height,
          int seq,
          String transport,
        }),
      )?
      pushFrameCallback;
      void Function(int rttMs, String transport)? pushRttCallback;
      final sentCrossNetControls = <Map<String, dynamic>>[];

      mesh.customCrossNetworkStreamForTesting = ({
        required peer,
        required mode,
        required maxWidth,
        required quality,
        required fps,
        required autoSharpen,
        required minimizeApp,
        required onFrame,
        onRttUpdate,
      }) {
        lastRequestedMaxWidth = maxWidth;
        lastRequestedQuality = quality;
        lastAutoSharpen = autoSharpen;
        pushFrameCallback = onFrame;
        pushRttCallback = onRttUpdate;
        return PeerCrossNetworkStreamHandle(
          peerId: peer.deviceId,
          updateParams: ({
            required mode,
            required maxWidth,
            required quality,
            required fps,
            required autoSharpen,
          }) {
            lastRequestedMaxWidth = maxWidth;
            lastRequestedQuality = quality;
            lastAutoSharpen = autoSharpen;
          },
          close: () {
            streamClosed = true;
          },
        );
      };
      mesh.customControlInterceptorForTesting = (_, payload) async {
        sentCrossNetControls.add(Map<String, dynamic>.from(payload));
        return true;
      };
      addTearDown(() {
        mesh.customCrossNetworkStreamForTesting = null;
        mesh.customControlInterceptorForTesting = null;
        mesh.removePeerForTesting('peer_wan_remote');
      });

      mesh.upsertPeerForTesting(
        PeerDeviceNode(
          deviceId: 'peer_wan_remote',
          deviceName: '公司异地工作站',
          platform: 'windows',
          host: '203.0.113.88',
          port: 18190,
          supportsDesktopCapture: true,
          lastSeenAt: DateTime.now(),
          isLanReachable: false,
          directPathType: 'p2p_udp',
        ),
      );

      final appState = AppState();
      addTearDown(appState.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: VideoPlatformTheme.buildTheme(),
          home: Scaffold(body: PeerMeshScreen(appState: appState)),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      // Default clarity is now crisp 1920P @ Q78 with 智能锐化 enabled!
      expect(find.text('1920P 原画'), findsOneWidget);
      expect(find.text('高清均衡'), findsOneWidget);
      expect(find.text('智能锐化'), findsOneWidget);

      // Start Cross-Network stream
      await tester.tap(find.text('连接桌面'));
      await tester.pump();
      expect(lastRequestedMaxWidth, 1920);
      expect(lastRequestedQuality, 78);
      expect(lastAutoSharpen, isTrue);
      expect(pushFrameCallback, isNotNull);

      // Push a simulated 2560x1440 P2P UDP binary frame + 24ms RTT update
      pushRttCallback?.call(24, 'p2p_udp');
      pushFrameCallback?.call((
        bytes: samplePng,
        mode: 'desktop',
        width: 2560,
        height: 1440,
        seq: 1,
        transport: 'p2p_udp',
      ));
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.textContaining('[跨网 P2P 直连]'), findsOneWidget);
      expect(find.textContaining('24ms'), findsOneWidget);

      // An older frame arriving on the relay cannot rewind the UDP canvas.
      final firstSession = pushFrameCallback!;
      firstSession((
        bytes: samplePng,
        mode: 'desktop',
        width: 1280,
        height: 720,
        seq: 0,
        transport: 'wan',
      ));
      await tester.pump();
      expect(find.textContaining('2560x1440'), findsOneWidget);
      expect(find.textContaining('[跨网 P2P 直连]'), findsOneWidget);

      // Upgrade resolution to 2560P 2K超清 and clarity to 超清锐利 (Q88)
      await tester.ensureVisible(find.text('1920P 原画'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('1920P 原画'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('2560P 2K超清').last);
      await tester.pumpAndSettle();
      expect(lastRequestedMaxWidth, 2560);

      await tester.ensureVisible(find.text('高清均衡'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('高清均衡'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('超清锐利').last);
      await tester.pumpAndSettle();
      expect(lastRequestedQuality, 88);

      // Stop stream cleanly
      await tester.tap(find.text('停止远控'));
      await tester.pump();
      expect(streamClosed, isTrue);
      expect(find.byType(InteractiveViewer), findsNothing);

      await tester.tap(find.text('连接桌面'));
      await tester.pump();
      firstSession((
        bytes: samplePng,
        mode: 'desktop',
        width: 1280,
        height: 720,
        seq: 2,
        transport: 'wan',
      ));
      await tester.pump();
      expect(find.byType(InteractiveViewer), findsNothing);
      await tester.tap(find.text('停止远控'));
      await tester.pump();
    },
  );

  testWidgets(
    'Remote Desktop supports multi-monitor LGF1 displayCount metadata, Immersive Wide Canvas, 3840P 4K preset, and Trackpad 2-finger pan-scroll',
    (WidgetTester tester) async {
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      // 1. Verify LGF1 multi-monitor metadata encoding/decoding & legacy backward compatibility
      final multiMonPacket = PeerMeshService.encodeBinaryScreenFrame(
        imageBytes: Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xD9]),
        actualMode: 'desktop',
        mimeType: 'image/jpeg',
        width: 3840,
        height: 1080,
        seq: 42,
        displayCount: 3,
        displayIndex: 1,
      );
      final decodedMulti = PeerMeshService.tryDecodeBinaryScreenFrame(
        multiMonPacket,
      );
      expect(decodedMulti, isNotNull);
      expect(decodedMulti!.width, 3840);
      expect(decodedMulti.height, 1080);
      expect(decodedMulti.displayCount, 3);
      expect(decodedMulti.displayIndex, 1);

      final legacyPacket = Uint8List.fromList(multiMonPacket);
      legacyPacket[5] = 0; // Legacy v1.4.6 reserved zero byte
      final decodedLegacy = PeerMeshService.tryDecodeBinaryScreenFrame(
        legacyPacket,
      );
      expect(decodedLegacy!.displayCount, 1);
      expect(decodedLegacy.displayIndex, -1);

      // 2. Verify captureLocalScreenFrame forwards displayIndex and accepts List<int> bytes + displayCount
      final mesh = PeerMeshService.instance;
      int? capturedChannelDisplayIndex;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(NativeUtilsChannelHub.channel, (
            MethodCall call,
          ) async {
            if (call.method == 'captureDesktopScreenJpeg') {
              final args = call.arguments as Map;
              capturedChannelDisplayIndex = args['displayIndex'] as int?;
              return <String, dynamic>{
                'bytes': <int>[0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0xFF, 0xD9],
                'width': 2560,
                'height': 1440,
                'displayCount': 2,
                'displayIndex': capturedChannelDisplayIndex ?? -1,
              };
            }
            return null;
          });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(NativeUtilsChannelHub.channel, null);
      });

      final localCap = await mesh.captureLocalScreenFrame(
        mode: 'desktop',
        maxWidth: 2560,
        quality: 88,
        displayIndex: 1,
      );
      expect(capturedChannelDisplayIndex, 1);
      expect(localCap, isNotNull);
      expect(localCap!.actualMode, 'desktop');
      expect(localCap.displayCount, 2);
      expect(localCap.width, 2560);

      // 3. Verify Immersive Wide Canvas, 3840P 4K preset, and Trackpad 2-finger remote scroll
      final tinyPng = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==',
      );
      int lastRequestedMaxWidth = 1920;
      final sentControls = <Map<String, dynamic>>[];

      mesh.customCrossNetworkStreamForTesting = ({
        required peer,
        required mode,
        required maxWidth,
        required quality,
        required fps,
        required autoSharpen,
        required minimizeApp,
        required onFrame,
        onRttUpdate,
      }) {
        lastRequestedMaxWidth = maxWidth;
        scheduleMicrotask(() {
          onFrame((
            bytes: tinyPng,
            mode: 'desktop',
            width: 2560,
            height: 1440,
            seq: 1,
            transport: 'p2p_udp',
          ));
        });
        return PeerCrossNetworkStreamHandle(
          peerId: peer.deviceId,
          updateParams: ({
            required mode,
            required maxWidth,
            required quality,
            required fps,
            required autoSharpen,
          }) {
            lastRequestedMaxWidth = maxWidth;
          },
          close: () {},
        );
      };
      mesh.customControlInterceptorForTesting = (_, payload) async {
        sentControls.add(Map<String, dynamic>.from(payload));
        return true;
      };
      addTearDown(() {
        mesh.customCrossNetworkStreamForTesting = null;
        mesh.customControlInterceptorForTesting = null;
        mesh.removePeerForTesting('peer_win_dual_mon');
      });

      mesh.upsertPeerForTesting(
        PeerDeviceNode(
          deviceId: 'peer_win_dual_mon',
          deviceName: 'Win11-Workstation',
          platform: 'windows',
          host: '198.51.100.42',
          port: 18190,
          supportsDesktopCapture: true,
          lastSeenAt: DateTime.now(),
          isLanReachable: false,
          directPathType: 'p2p_udp',
        ),
      );

      final appState = AppState();
      addTearDown(appState.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: VideoPlatformTheme.buildTheme(),
          home: Scaffold(body: PeerMeshScreen(appState: appState)),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      // Connect remote desktop
      await tester.tap(find.text('连接桌面'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));

      // Initially sidebar & bottom dock are visible
      expect(
        find.byKey(const ValueKey('desktop_peer_peer_win_dual_mon')),
        findsOneWidget,
      );
      expect(find.text('左键单击'), findsOneWidget);

      // Toggle 沉浸宽屏 -> hides left 280px sidebar & bottom virtual mouse dock
      final enterImmersiveChip = find.widgetWithText(FilterChip, '沉浸宽屏');
      await tester.ensureVisible(enterImmersiveChip);
      await tester.pumpAndSettle();
      await tester.tap(enterImmersiveChip);
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('desktop_peer_peer_win_dual_mon')),
        findsNothing,
      );
      expect(find.text('左键单击'), findsNothing);
      expect(find.widgetWithText(FilterChip, '退出沉浸'), findsOneWidget);

      // Select 3840P 4K原画 resolution preset
      await tester.ensureVisible(find.text('1920P 原画'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('1920P 原画'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('3840P 4K原画').last);
      await tester.pumpAndSettle();
      expect(lastRequestedMaxWidth, 3840);

      // Simulate MacBook/Windows Precision Trackpad 2-finger pan -> dispatches remote 'scroll'
      final ivCenter = tester.getCenter(find.byType(InteractiveViewer));
      final trackpad = TestPointer(77, PointerDeviceKind.trackpad);
      await tester.sendEventToBinding(trackpad.panZoomStart(ivCenter));
      await tester.sendEventToBinding(
        trackpad.panZoomUpdate(ivCenter, pan: const Offset(0, -48), scale: 1.0),
      );
      await tester.sendEventToBinding(trackpad.panZoomEnd());
      await tester.pump(const Duration(milliseconds: 30));
      expect(
        sentControls.any(
          (c) =>
              c['action'] == 'mouse' &&
              c['type'] == 'scroll' &&
              (c['deltaY'] as num) < 0,
        ),
        isTrue,
      );

      // Exit immersive mode & stop stream cleanly
      final exitImmersiveChip = find.widgetWithText(FilterChip, '退出沉浸');
      await tester.ensureVisible(exitImmersiveChip);
      await tester.pumpAndSettle();
      await tester.tap(exitImmersiveChip);
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('desktop_peer_peer_win_dual_mon')),
        findsOneWidget,
      );

      await tester.tap(find.text('停止远控'));
      await tester.pump();
    },
  );

  testWidgets(
    'TelegramScreen renders inline base64 photo thumbnails when network image load fails and ApiClient exposes AppHttpOverrides + imageAuthHeaders',
    (WidgetTester tester) async {
      final api = ApiClient(
        const ServerConfig(
          baseUrl: 'https://jp2.linsionwinwin.top:8081',
          authMode: AuthMode.password,
          secret: 'secret123',
        ),
      );
      expect(api.imageAuthHeaders['Accept'], 'image/*,*/*;q=0.8');
      expect(api.imageAuthHeaders['Cookie'], 'access_token=auth_secret123');
      final overrides = AppHttpOverrides(() => api);
      final client = overrides.createHttpClient(null);
      client.close(force: true);

      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      // 1x1 valid transparent PNG data URI
      const pngDataUri =
          'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==';

      SharedPreferences.setMockInitialValues({});
      final fakeApi = _FakeTelegramApiClient();
      final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      fakeApi.serverChats = [
        TelegramChat(
          peer: 'channel:99001',
          title: '图片加载测试频道',
          kind: '频道',
          preview: '[图片]',
          date: nowSec,
          broadcast: true,
        ),
      ];
      fakeApi.serverMessagesByPeer['channel:99001'] = [
        TelegramMessage(
          id: 501,
          text: '测试图片消息',
          date: nowSec,
          attachment: const TelegramAttachment(
            kind: 'photo',
            fileName: 'sample.jpg',
            mimeType: 'image/jpeg',
            size: 65536,
            hasThumbnail: true,
            thumbnail: pngDataUri,
            url: 'https://t.me/c/99001/501',
          ),
        ),
      ];

      TelegramScreen.resetSessionCacheForTest();
      final appState = AppState(customApi: fakeApi);
      addTearDown(appState.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: VideoPlatformTheme.buildTheme(),
          home: Scaffold(body: TelegramScreen(appState: appState)),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      await tester.tap(find.byIcon(Icons.refresh_rounded).first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      await tester.tap(find.text('图片加载测试频道').first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 80));

      expect(find.text('测试图片消息'), findsOneWidget);
      // Even when Flutter's test HTTP client blocks Image.network with HTTP 400,
      // _TelegramAttachmentImage renders the inline data:image/... preview via MemoryImage
      // rather than falling back to the empty Icons.image_outlined placeholder.
      final memoryImages = tester
          .widgetList<Image>(find.byType(Image))
          .where((img) => img.image is MemoryImage)
          .toList();
      expect(memoryImages, isNotEmpty);
      expect(find.byIcon(Icons.image_outlined), findsNothing);
    },
  );

  testWidgets(
    'VodDetailPlayerScreen paused playback does not reload or re-seek when minimized and restored to foreground',
    (WidgetTester tester) async {
      SharedPreferences.setMockInitialValues({});
      final fakeApi = _FakeVodM3u8ResumeApiClient();
      final appState = AppState(customApi: fakeApi);
      addTearDown(appState.dispose);

      // Ensure real loopback relay socket starts cleanly so `.m3u8` routes via `127.0.0.1:<port>/__m3u8_proxy__/`
      await tester.runAsync(() async {
        await appState.proxyService.ensureLocalBridgesHealthy();
      });

      const src = VodSource(
        id: 'custom_0',
        name: '量子资源',
        api: 'https://example.test/api.php/provide/vod/',
      );

      final recordingPlatform = _RecordingVodLifecyclePlayer();
      final player = Player(platformPlayer: recordingPlatform);

      await tester.pumpWidget(
        MaterialApp(
          theme: VideoPlatformTheme.buildTheme(),
          home: VodDetailPlayerScreen(
            appState: appState,
            source: src,
            vodId: 'vod_pause_minimize_resume',
            initialTitle: '星际穿越',
            initialPoster: '',
            testPlayer: player,
          ),
        ),
      );

      for (int i = 0; i < 8; i++) {
        await tester.pump(const Duration(milliseconds: 60));
      }
      expect(tester.takeException(), isNull);
      expect(recordingPlatform.openCalls.length, 1);
      expect(
        recordingPlatform.openCalls.single.uri,
        contains('127.0.0.1:'),
      );
      expect(
        recordingPlatform.openCalls.single.uri,
        contains('/__m3u8_proxy__/'),
      );
      expect(
        appState.proxyService.isLocalRelayUrlAlive(
          recordingPlatform.openCalls.single.uri,
        ),
        isTrue,
      );

      // Simulate VOD playing at 12:34 of 01:00:00 and user pausing playback
      recordingPlatform.simulatePlaybackProgress(
        position: const Duration(minutes: 12, seconds: 34),
        duration: const Duration(hours: 1),
        playing: true,
      );
      await tester.pump(const Duration(milliseconds: 50));

      await player.pause();
      await tester.pump(const Duration(milliseconds: 50));
      expect(player.state.playing, isFalse);

      final opensBeforeMinimize = recordingPlatform.openCalls.length;
      final seeksBeforeMinimize = recordingPlatform.seekCalls.length;
      final epochBeforeMinimize = appState.networkResumeEpoch;

      // Simulate app minimize -> 45s background -> restore to foreground
      await appState.handleAppLifecycleStateChanged(false);
      await tester.runAsync(() async {
        await appState.handleAppLifecycleStateChanged(
          true,
          simulatedBackgroundDuration: const Duration(seconds: 45),
        );
      });
      await tester.pump(const Duration(milliseconds: 100));

      expect(appState.networkResumeEpoch, epochBeforeMinimize + 1);
      // Verify paused VOD stream did NOT reload and did NOT re-seek!
      expect(recordingPlatform.openCalls.length, opensBeforeMinimize);
      expect(recordingPlatform.seekCalls.length, seeksBeforeMinimize);
      expect(player.state.playing, isFalse);
      expect(
        player.state.position,
        const Duration(minutes: 12, seconds: 34),
      );

      await tester.pump(const Duration(seconds: 2));
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 100));
    },
  );

  test(
    'VOD fast startup: list response seeds 0ms detail cache, and LocalProxyTunnelBridge caches VOD playlist, prefetches enc.key at 0ms, and honors X-Prewarm-Start-Sec',
    () async {
      final prevHttpOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = prevHttpOverrides);

      var detailIdsQueryCount = 0;
      var playlistFetchCount = 0;
      var keyFetchCount = 0;
      final fetchedSegments = <String>[];

      final origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => origin.close(force: true));
      final port = origin.port;

      origin.listen((HttpRequest req) async {
        final path = req.uri.path;
        if (path == '/api.php/provide/vod/' || path == '/api/vod/list') {
          final ac = req.uri.queryParameters['ac'] ?? '';
          final ids = req.uri.queryParameters['ids'] ?? '';
          if (ids.isNotEmpty) {
            detailIdsQueryCount++;
          }
          if (ac == 'list') {
            req.response.headers.contentType = ContentType.json;
            req.response.write(
              jsonEncode({
                'code': 1,
                'class': [
                  {'type_id': 1, 'type_name': '电影'},
                ],
                'list': [],
              }),
            );
          } else {
            req.response.headers.contentType = ContentType.json;
            req.response.write(
              jsonEncode({
                'code': 1,
                'page': 1,
                'pagecount': 1,
                'total': 1,
                'list': [
                  {
                    'vod_id': '9901',
                    'vod_name': '瞬时秒开测试片',
                    'vod_pic': '',
                    'type_id': 1,
                    'type_name': '电影',
                    'vod_play_from': 'lz_m3u8',
                    'vod_play_url':
                        '正片\$http://127.0.0.1:$port/hls/index.m3u8',
                  },
                ],
              }),
            );
          }
          await req.response.close();
          return;
        }
        if (path == '/hls/index.m3u8') {
          playlistFetchCount++;
          req.response.headers.contentType = ContentType(
            'application',
            'vnd.apple.mpegurl',
          );
          req.response.write(
            '#EXTM3U\n'
            '#EXT-X-VERSION:3\n'
            '#EXT-X-TARGETDURATION:10\n'
            '#EXT-X-KEY:METHOD=AES-128,URI="secret.key"\n'
            '#EXTINF:10.0,\nseg_0.ts\n'
            '#EXTINF:10.0,\nseg_1.ts\n'
            '#EXTINF:10.0,\nseg_2.ts\n'
            '#EXTINF:10.0,\nseg_3.ts\n'
            '#EXTINF:10.0,\nseg_4.ts\n'
            '#EXT-X-ENDLIST\n',
          );
          await req.response.close();
          return;
        }
        if (path == '/hls/secret.key') {
          keyFetchCount++;
          req.response.headers.contentType = ContentType.binary;
          req.response.add(List<int>.generate(16, (i) => i + 1));
          await req.response.close();
          return;
        }
        if (path.startsWith('/hls/seg_')) {
          fetchedSegments.add(path);
          final payload = Uint8List(376);
          payload[0] = 0x47;
          payload[188] = 0x47;
          req.response.headers.contentType = ContentType('video', 'mp2t');
          req.response.contentLength = payload.length;
          req.response.add(payload);
          await req.response.close();
          return;
        }
        req.response.statusCode = HttpStatus.notFound;
        await req.response.close();
      });

      final api = ApiClient(
        ServerConfig(
          baseUrl: 'http://127.0.0.1:$port',
          preferDirectPlayback: true,
        ),
      );
      final cmsSource = VodSource(
        id: 'fast_cms_1',
        name: '极速资源',
        api: 'http://127.0.0.1:$port/api.php/provide/vod/',
      );

      // 1. Fetching catalog list pre-seeds `_vodDetailCache` from `ac=detail` list items:
      final listResp = await api.fetchVodList(cmsSource, page: 1);
      expect(listResp.items.length, 1);
      final cachedDetail = api.peekCachedVodDetail(cmsSource, '9901');
      expect(cachedDetail, isNotNull);
      expect(cachedDetail!.playGroups.first.episodes.first.title, '正片');
      final fetchedDetail = await api.fetchVodDetail(cmsSource, '9901');
      expect(fetchedDetail.vodName, '瞬时秒开测试片');
      expect(detailIdsQueryCount, 0); // 0 extra detail HTTP requests!

      // 2. Pre-warming relayed M3U8 at `startSec = 25s` caches playlist, prefetches `enc.key` at 0ms,
      // and starts segment prefetch from `seg_2.ts` (20s..30s) rather than `seg_0.ts`!
      final bridge = LocalProxyTunnelBridge(resolveDefaultNode: () => null);
      addTearDown(bridge.stop);
      await bridge.ensureStarted();

      final relayedM3u8 = bridge.buildStreamRelayUrl(
        targetUrl: 'http://127.0.0.1:$port/hls/index.m3u8',
        forceDirect: true,
      );
      final hc = HttpClient();
      addTearDown(() => hc.close(force: true));

      final prewarmReq = await hc.getUrl(Uri.parse(relayedM3u8));
      prewarmReq.headers.set('X-Prewarm-Playlist', '1');
      prewarmReq.headers.set('X-Prewarm-Start-Sec', '25.0');
      final prewarmResp = await prewarmReq.close();
      expect(prewarmResp.statusCode, 200);
      final m3u8Text = await utf8.decoder.bind(prewarmResp).join();

      // Wait briefly for `enc.key` + lookahead from `seg_2.ts` to prefetch
      for (var i = 0; i < 25; i++) {
        if (keyFetchCount >= 1 && fetchedSegments.length >= 2) break;
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(keyFetchCount, 1);
      expect(fetchedSegments, contains('/hls/seg_2.ts'));
      expect(fetchedSegments, isNot(contains('/hls/seg_0.ts')));

      // Second request (simulating `libmpv` opening `playlist.m3u8` + `enc.key`) hits RAM cache in 0ms!
      final mpvPlReq = await hc.getUrl(Uri.parse(relayedM3u8));
      mpvPlReq.headers.set(HttpHeaders.rangeHeader, 'bytes=0-');
      final mpvPlResp = await mpvPlReq.close();
      expect(mpvPlResp.statusCode, 200);
      expect(mpvPlResp.headers.value('x-multithread-cache'), 'PLAYLIST-HIT');
      await mpvPlResp.drain<void>();
      expect(playlistFetchCount, 1);

      final keyLine = m3u8Text
          .split('\n')
          .firstWhere((l) => l.startsWith('#EXT-X-KEY:'));
      final keyUrlMatch = RegExp(r'URI="([^"]+)"').firstMatch(keyLine);
      expect(keyUrlMatch, isNotNull);
      final mpvKeyReq = await hc.getUrl(Uri.parse(keyUrlMatch!.group(1)!));
      mpvKeyReq.headers.set(HttpHeaders.rangeHeader, 'bytes=0-');
      final mpvKeyResp = await mpvKeyReq.close();
      expect(mpvKeyResp.statusCode, 200);
      expect(mpvKeyResp.headers.value('x-multithread-cache'), 'HIT');
      final keyBytes = await mpvKeyResp.fold<List<int>>(
        <int>[],
        (a, b) => a..addAll(b),
      );
      expect(keyBytes.length, 16);
      expect(keyFetchCount, 1);
    },
  );

  testWidgets(
    'Video115AccelerateButton maintains high text-to-background contrast across all dark and light themes',
    (WidgetTester tester) async {
      SharedPreferences.setMockInitialValues({});
      final fakeApi = _FakeTelegramApiClient();
      final testPlayer = Player(platformPlayer: _PlaybackIndicatorPlayer());
      addTearDown(testPlayer.dispose);

      double wcagContrast(Color a, Color b) {
        final l1 = a.computeLuminance();
        final l2 = b.computeLuminance();
        final lighter = l1 > l2 ? l1 : l2;
        final darker = l1 > l2 ? l2 : l1;
        return (lighter + 0.05) / (darker + 0.05);
      }

      for (final preset in VideoPlatformTheme.presets) {
        for (final overlayStyle in const [false, true]) {
          final themeData = VideoPlatformTheme.buildTheme(preset.id);
          final surfaceBackdrop =
              overlayStyle ? Colors.black : VideoPlatformTheme.bgPrimary;

          await tester.pumpWidget(
            MaterialApp(
              theme: themeData,
              home: Scaffold(
                backgroundColor: surfaceBackdrop,
                body: Center(
                  child: Video115AccelerateButton(
                    api: fakeApi,
                    downloadUrlBuilder: () => 'https://example.test/v.m3u8',
                    videoNameBuilder: () => '测试视频',
                    player: testPlayer,
                    overlayStyle: overlayStyle,
                    onResolved: (_) {},
                  ),
                ),
              ),
            ),
          );
          await tester.pump();

          final animContainer = tester.widget<AnimatedContainer>(
            find.descendant(
              of: find.byType(Video115AccelerateButton),
              matching: find.byType(AnimatedContainer),
            ),
          );
          final boxDeco = animContainer.decoration as BoxDecoration;
          final rawBg = boxDeco.color ?? surfaceBackdrop;
          final effectiveBg = Color.alphaBlend(rawBg, surfaceBackdrop);

          final textWidget = tester.widget<Text>(
            find.descendant(
              of: find.byType(Video115AccelerateButton),
              matching: find.byType(Text),
            ),
          );
          final fgColor = textWidget.style!.color!;
          final ratio = wcagContrast(fgColor, effectiveBg);
          expect(
            ratio,
            greaterThan(4.5),
            reason:
                'Theme ${preset.id} (overlayStyle=$overlayStyle) had insufficient contrast ($ratio) between fg=$fgColor and bg=$effectiveBg',
          );
        }
      }
      VideoPlatformTheme.setTheme('ocean_dark');
    },
  );

  testWidgets(
    'Notification window is freely movable and traffic windows auto-place in unoccupied blank areas without overlapping controls',
    (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 820));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      SharedPreferences.setMockInitialValues({});

      final fakeApi = _FakeTelegramApiClient();
      final appState = AppState(customApi: fakeApi);
      await appState.proxyService.initialize();
      await appState.updateServerConfig(
        const ServerConfig(
          baseUrl: 'https://127.0.0.1:59999',
          authMode: AuthMode.none,
        ),
      );
      await appState.telegramNotifications.setSystemNotificationsEnabled(false);
      await appState.telegramNotifications.setSoundEnabled(false);
      await appState.telegramNotifications.setInAppNotificationsEnabled(true);
      addTearDown(appState.dispose);

      await tester.pumpWidget(M3u8VideoClientApp(appState: appState));
      await tester.pump(const Duration(milliseconds: 100));

      // Inject an incoming Telegram notification while on VOD Home (Tab 0)
      appState.updateTelegramReadingContext(
        isTelegramViewActive: false,
        isAppForeground: true,
      );
      appState.telegramNotifications.notifyFromPolledMessage(
        accountId: 'default',
        peer: 'user:9009',
        chatTitle: '测试好友',
        message: TelegramMessage(
          id: 8801,
          date: DateTime.now().millisecondsSinceEpoch ~/ 1000,
          sender: '测试好友',
          text: '可拖动悬浮消息通知测试',
          outgoing: false,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 260));

      expect(find.text('可拖动悬浮消息通知测试'), findsOneWidget);
      final notifDragHandle = find.text('消息通知 (可拖动)');
      expect(notifDragHandle, findsOneWidget);

      // 1. Verify GlobalFloatingSpeedBadge auto-placed in an unoccupied blank area:
      // neither covering the 56px top header, nor the 56..114px sub-header toolbar, nor the notification card!
      final speedBadgeFinder = find.byType(GlobalFloatingSpeedBadge);
      expect(speedBadgeFinder, findsOneWidget);
      final speedRect = tester.getRect(speedBadgeFinder);
      final notifCardRect = tester.getRect(find.text('可拖动悬浮消息通知测试'));
      expect(speedRect.overlaps(notifCardRect), isFalse);
      final subHeaderToolbarRect = const Rect.fromLTWH(196, 56, 1280 - 196, 58);
      expect(speedRect.overlaps(subHeaderToolbarRect), isFalse);

      // 2. Drag the notification window across the screen and verify its coordinates move!
      final initialHandleTopLeft = tester.getTopLeft(notifDragHandle);
      await tester.drag(notifDragHandle, const Offset(-260, 150));
      await tester.pump(const Duration(milliseconds: 50));
      final movedHandleTopLeft = tester.getTopLeft(notifDragHandle);
      expect(
        movedHandleTopLeft.dx,
        closeTo(initialHandleTopLeft.dx - 260, 25.0),
      );
      expect(
        movedHandleTopLeft.dy,
        closeTo(initialHandleTopLeft.dy + 150, 25.0),
      );

      // 3. Verify VideoProxyStatsDetailPanel ("代理实时 IP 与流量监控" traffic window) auto-places in
      // upper-right blank video area (clear of top 64px bar, left 320px channel drawer, and bottom 114px controls)
      // and can be dragged freely across the full 1280px stage width!
      await tester.pumpWidget(
        MaterialApp(
          theme: VideoPlatformTheme.buildTheme(),
          home: Scaffold(
            body: Stack(
              children: [
                const SizedBox.expand(),
                VideoProxyStatsDetailPanel(
                  proxyService: appState.proxyService,
                  scenario: RequestScenario.vodStream,
                  onClose: () {},
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 50));

      final statsTitleFinder = find.text('代理实时 IP 与流量监控');
      expect(statsTitleFinder, findsOneWidget);
      final statsTopLeft = tester.getTopLeft(statsTitleFinder);
      expect(statsTopLeft.dx, greaterThan(800.0)); // Upper-right unoccupied area
      expect(statsTopLeft.dy, greaterThanOrEqualTo(68.0)); // Below top bar

      await tester.drag(statsTitleFinder, const Offset(-500, 120));
      await tester.pump(const Duration(milliseconds: 50));
      final draggedStatsTopLeft = tester.getTopLeft(statsTitleFinder);
      expect(draggedStatsTopLeft.dx, closeTo(statsTopLeft.dx - 500, 25.0));
      expect(draggedStatsTopLeft.dy, closeTo(statsTopLeft.dy + 120, 25.0));
    },
  );

  testWidgets(
    'Adjusting video volume on any video player immediately syncs to all active and future videos and persists across sessions',
    (WidgetTester tester) async {
      SharedPreferences.setMockInitialValues({});
      GlobalVideoVolumeController.instance.resetForTest();
      addTearDown(GlobalVideoVolumeController.instance.resetForTest);

      final videoPlayerA = _FakeMediaKitPlayer(initialVolume: 100.0);
      final videoPlayerB = _FakeMediaKitPlayer(initialVolume: 100.0);
      final videoPlayerC = _FakeMediaKitPlayer(initialVolume: 100.0);
      final musicPlayer = _FakeMediaKitPlayer(initialVolume: 90.0);
      addTearDown(() async {
        GlobalVideoVolumeController.instance.detachVideoPlayer(videoPlayerA);
        GlobalVideoVolumeController.instance.detachVideoPlayer(videoPlayerB);
        GlobalVideoVolumeController.instance.detachVideoPlayer(videoPlayerC);
        await videoPlayerA.dispose();
        await videoPlayerB.dispose();
        await videoPlayerC.dispose();
        await musicPlayer.dispose();
      });

      GlobalVideoVolumeController.instance.attachVideoPlayer(videoPlayerA);
      GlobalVideoVolumeController.instance.attachVideoPlayer(videoPlayerB);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                PlayerVolumeControl(
                  key: const ValueKey('vol_a'),
                  player: videoPlayerA,
                  showPercentage: true,
                ),
                PlayerVolumeControl(
                  key: const ValueKey('vol_b'),
                  player: videoPlayerB,
                  showPercentage: true,
                ),
                PlayerVolumeControl(
                  key: const ValueKey('vol_music'),
                  player: musicPlayer,
                  showPercentage: true,
                  syncGlobalVideoVolume: false,
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pump();

      // 1. Adjust volume on Video A's slider to 35% -> Video B immediately becomes 35%, while music stays 90%!
      final sliderA = tester.widget<Slider>(
        find.descendant(
          of: find.byKey(const ValueKey('vol_a')),
          matching: find.byType(Slider),
        ),
      );
      sliderA.onChanged!(35.0);
      await tester.pump();

      expect(videoPlayerA.currentVolume, closeTo(35.0, 0.1));
      expect(videoPlayerB.currentVolume, closeTo(35.0, 0.1));
      expect(musicPlayer.currentVolume, closeTo(90.0, 0.1));
      expect(find.text('35%'), findsNWidgets(2));
      expect(find.text('90%'), findsOneWidget);

      // 2. Open a brand-new Video C (whose native Player starts at 100%) -> immediately inherits 35%!
      GlobalVideoVolumeController.instance.attachVideoPlayer(videoPlayerC);
      expect(videoPlayerC.currentVolume, closeTo(35.0, 0.1));

      // 3. Mute on Video B -> Video A, B, and C all mute to 0%; unmuting on a newly mounted Video C control restores 35%!
      await tester.tap(
        find.descendant(
          of: find.byKey(const ValueKey('vol_b')),
          matching: find.byIcon(Icons.volume_down_rounded),
        ),
      );
      await tester.pump();
      expect(videoPlayerA.currentVolume, 0.0);
      expect(videoPlayerB.currentVolume, 0.0);
      expect(videoPlayerC.currentVolume, 0.0);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: PlayerVolumeControl(
              key: const ValueKey('vol_c'),
              player: videoPlayerC,
              showPercentage: true,
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('0%'), findsOneWidget);

      // Unmute on Video C -> restores 35% across all attached video players!
      await tester.tap(find.byIcon(Icons.volume_off_rounded));
      await tester.pump();
      expect(videoPlayerA.currentVolume, closeTo(35.0, 0.1));
      expect(videoPlayerB.currentVolume, closeTo(35.0, 0.1));
      expect(videoPlayerC.currentVolume, closeTo(35.0, 0.1));
      expect(find.text('35%'), findsOneWidget);

      // 4. Simulate app restart: reset in-memory controller and reload from SharedPreferences -> restores 35%!
      GlobalVideoVolumeController.instance.resetForTest();
      await GlobalVideoVolumeController.instance.ensureLoaded();
      expect(GlobalVideoVolumeController.instance.hasExplicitVolume, isTrue);
      expect(
        GlobalVideoVolumeController.instance.effectiveVolume,
        closeTo(35.0, 0.1),
      );
    },
  );
}

class _FakeVodM3u8ResumeApiClient extends _FakeTelegramApiClient {
  @override
  Future<VodDetail> fetchVodDetail(VodSource source, String vodId) async {
    return VodDetail(
      vodId: vodId,
      vodName: '星际穿越',
      vodPic: '',
      typeName: '科幻',
      vodRemarks: '正片',
      playGroups: const [
        PlayGroup(
          name: '超清M3U8',
          episodes: [
            Episode(
              title: '正片',
              rawUrl: 'https://example.test/vod/interstellar/index.m3u8',
              groupName: '超清M3U8',
              index: 0,
            ),
          ],
        ),
      ],
    );
  }
}

class _RecordingVodLifecyclePlayer extends _PlaybackIndicatorPlayer {
  final List<Media> openCalls = <Media>[];
  final List<Duration> seekCalls = <Duration>[];

  @override
  Future<void> open(Playable playable, {bool play = true}) async {
    if (playable is Media) {
      openCalls.add(playable);
      state = state.copyWith(
        playlist: Playlist([playable]),
        playing: play,
        completed: false,
      );
      playingController.add(play);
    }
  }

  void simulatePlaybackProgress({
    required Duration position,
    required Duration duration,
    required bool playing,
  }) {
    state = state.copyWith(
      position: position,
      duration: duration,
      playing: playing,
      completed: false,
      width: 1920,
      height: 1080,
    );
    widthController.add(1920);
    heightController.add(1080);
    durationController.add(duration);
    positionController.add(position);
    playingController.add(playing);
  }

  @override
  Future<void> play({bool synchronized = true}) async {
    state = state.copyWith(playing: true);
    playingController.add(true);
  }

  @override
  Future<void> pause({bool synchronized = true}) async {
    state = state.copyWith(playing: false);
    playingController.add(false);
  }

  @override
  Future<void> seek(Duration duration, {bool synchronized = true}) async {
    seekCalls.add(duration);
    state = state.copyWith(position: duration);
    positionController.add(duration);
  }
}

class _FakePlayerStream implements PlayerStream {
  _FakePlayerStream(this.volume);

  @override
  final Stream<double> volume;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeMediaKitPlayer implements Player {
  _FakeMediaKitPlayer({double initialVolume = 100.0})
    : currentVolume = initialVolume {
    _state = PlayerState(volume: initialVolume);
    _stream = _FakePlayerStream(_volumeController.stream);
  }

  double currentVolume;
  late PlayerState _state;
  late final PlayerStream _stream;
  final StreamController<double> _volumeController =
      StreamController<double>.broadcast();

  @override
  PlayerState get state => _state;

  @override
  PlayerStream get stream => _stream;

  @override
  PlatformPlayer? get platform => null;

  @override
  Future<void> setVolume(double volume) async {
    currentVolume = volume;
    _state = _state.copyWith(volume: volume);
    if (!_volumeController.isClosed) {
      _volumeController.add(volume);
    }
  }

  @override
  Future<void> dispose() async {
    await _volumeController.close();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
