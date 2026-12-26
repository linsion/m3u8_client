import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:m3u8_client/models/models.dart';
import 'package:m3u8_client/services/api_client.dart';
import 'package:m3u8_client/services/telegram_link_preview_service.dart';
import 'package:m3u8_client/state/app_state.dart';
import 'package:m3u8_client/ui/screens/telegram_screen.dart';
import 'package:m3u8_client/ui/theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

const String _kTinyPngDataUri =
    'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC';

class _TestTelegramApiClient extends ApiClient {
  _TestTelegramApiClient({this.accountId = 'acc1'})
      : super(const ServerConfig());

  final String accountId;
  List<TelegramChat> chats = [];
  Map<String, List<TelegramMessage>> messagesByPeer = {};
  Map<String, TelegramGroupParticipant> userProfilesByPeer = {};
  final List<String> fetchedProfilePeers = [];
  final List<String> resolvedUrls = [];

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
            activeId: accountId,
            accounts: [
              TelegramAccount(
                id: accountId,
                name: '测试账号',
                username: 'tester',
                userId: '100',
              ),
            ],
          );

  @override
  Future<TelegramAuthStatus> fetchTelegramStatus([String? accountId]) async =>
      const TelegramAuthStatus(configured: true, authorized: true);

  @override
  Future<List<TelegramFolder>> fetchTelegramFolders([
    String? accountId,
  ]) async =>
      const [TelegramFolder(key: '0', title: '全部会话')];

  @override
  Future<({List<TelegramChat> chats, String nextCursor})> fetchTelegramChats({
    required String accountId,
    String folder = '0',
    String cursor = '',
    int limit = 100,
    bool forceRefresh = false,
  }) async =>
      (chats: List<TelegramChat>.from(chats), nextCursor: '');

  @override
  Future<({List<TelegramMessage> messages, int nextOffset})>
      fetchTelegramMessages({
    required String accountId,
    required String peer,
    int limit = 100,
    int offsetId = 0,
    bool markRead = false,
  }) async =>
      (
        messages: List<TelegramMessage>.from(messagesByPeer[peer] ?? const []),
        nextOffset: 0,
      );

  @override
  Future<TelegramGroupParticipant?> fetchTelegramUserPeerProfile({
    required String accountId,
    required String peer,
    bool forceRefresh = false,
  }) async {
    fetchedProfilePeers.add(peer);
    final prof = userProfilesByPeer[peer];
    learnedTelegramUserProfiles['$accountId|$peer'] = prof;
    return prof;
  }

  @override
  Future<
      ({
        TelegramChat chat,
        int messageId,
        List<TelegramMessage> messages,
        int nextOffset,
      })> resolveTelegramLink({
    required String accountId,
    required String url,
  }) async {
    resolvedUrls.add(url);
    throw const ApiException('Should not be called for tg://user?id= mention');
  }
}

Future<AppState> _createAppState(_TestTelegramApiClient api) async {
  return AppState(customApi: api);
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    TelegramScreen.resetSessionCacheForTest();
    TelegramLinkPreviewService.instance.clearCache();
    TelegramLinkPreviewService.debugFetcher = null;
    TelegramLinkPreviewService.disableNetworkFetch = true;
  });

  tearDown(() {
    TelegramLinkPreviewService.debugFetcher = null;
    TelegramLinkPreviewService.disableNetworkFetch = false;
    TelegramLinkPreviewService.instance.clearCache();
  });

  group('TelegramWebPage model & HTML metadata parser', () {
    test('parses backend web_page, media.webpage, and forwarded_from_peer', () {
      final msg = TelegramMessage.fromJson({
        'id': 10,
        'text': '看看这个项目 https://github.com/flutter/flutter',
        'web_page': {
          'url': 'https://github.com/flutter/flutter',
          'site_name': 'GitHub',
          'title': 'flutter/flutter',
          'description': 'Flutter makes it easy to build beautiful apps.',
          'photo': {'url': 'https://example.com/cover.png'},
          'is_large_image': true,
        },
        'fwd_from': {
          'from_name': 'Flutter 官方频道',
          'from_id': 'channel:999888',
        },
      });
      expect(msg.webPage, isNotNull);
      expect(msg.webPage!.siteName, 'GitHub');
      expect(msg.webPage!.title, 'flutter/flutter');
      expect(msg.webPage!.imageUrl, 'https://example.com/cover.png');
      expect(msg.webPage!.isLargeImage, isTrue);
      expect(msg.links, contains('https://github.com/flutter/flutter'));
      expect(msg.forwardedFrom, 'Flutter 官方频道');
      expect(msg.forwardedFromPeer, 'channel:999888');
    });

    test('parses OpenGraph, reversed attributes, entities & relative URLs', () {
      const html = '''
<html><head>
  <meta content="GitHub" property="og:site_name">
  <meta property="og:title" content="Dart &amp; Flutter &#x27;Preview&#x27;">
  <meta name="description" content="Build fast apps &quot;everywhere&quot;.">
  <meta property="og:image" content="/assets/og-card.png">
  <meta property="og:image:width" content="1200">
  <meta property="og:image:height" content="630">
  <link rel="icon" href="/favicon.ico">
  <title>Fallback Title</title>
</head></html>
''';
      final page = TelegramLinkPreviewService.parseHtmlMetadata(
        html,
        originalUrl: 'https://example.com/post/1',
        resolvedUrl: 'https://example.com/blog/1',
      );
      expect(page, isNotNull);
      expect(page!.siteName, 'GitHub');
      expect(page.title, "Dart & Flutter 'Preview'");
      expect(page.description, 'Build fast apps "everywhere".');
      expect(page.imageUrl, 'https://example.com/assets/og-card.png');
      expect(page.faviconUrl, 'https://example.com/favicon.ico');
      expect(page.isLargeImage, isTrue);
    });

    test('parses Telegram t.me channel preview metadata', () {
      const html = '''
<html><body>
  <img class="tgme_page_photo_image" src="https://cdn.telesco.pe/file/avatar.jpg">
  <div class="tgme_page_title"><span>Flutter 中文社区</span></div>
  <div class="tgme_page_extra">12 345 subscribers</div>
  <div class="tgme_page_description">欢迎加入交流<br/>每日分享源码与技巧</div>
</body></html>
''';
      final page = TelegramLinkPreviewService.parseHtmlMetadata(
        html,
        originalUrl: 'https://t.me/flutter_cn',
      );
      expect(page, isNotNull);
      expect(page!.siteName, 'Telegram');
      expect(page.title, 'Flutter 中文社区');
      expect(page.extra, '12 345 subscribers');
      expect(page.description, contains('欢迎加入交流'));
      expect(page.imageUrl, 'https://cdn.telesco.pe/file/avatar.jpg');
      expect(page.isLargeImage, isFalse);
    });

    test('rejects hollow HTML and non-previewable schemes', () {
      expect(
        TelegramLinkPreviewService.parseHtmlMetadata(
          '<html><body>hi</body></html>',
          originalUrl: 'https://example.com',
        ),
        isNull,
      );
      expect(TelegramLinkPreviewService.normalizeUrl('magnet:?xt=urn:1'), '');
      expect(TelegramLinkPreviewService.normalizeUrl('https://1.2.0.20'), '');
      expect(TelegramLinkPreviewService.normalizeUrl('tg://user?id=42'), '');
      expect(
        TelegramLinkPreviewService.normalizeUrl('https://docs.flutter.dev/#sec'),
        'https://docs.flutter.dev/',
      );
      expect(
        TelegramLinkPreviewService.normalizeUrl('https://docs.flutter.dev/'),
        'https://docs.flutter.dev/',
      );
    });

    test('fetch deduplicates concurrent requests and caches result', () async {
      var calls = 0;
      TelegramLinkPreviewService.debugFetcher = (url) async {
        calls++;
        await Future<void>.delayed(const Duration(milliseconds: 20));
        return TelegramWebPage(
          url: url,
          siteName: 'Example',
          title: 'Cached Page',
        );
      };
      final results = await Future.wait([
        TelegramLinkPreviewService.instance.fetch('https://example.com/x#top'),
        TelegramLinkPreviewService.instance.fetch('https://example.com/x'),
      ]);
      expect(calls, 1);
      expect(results[0]?.title, 'Cached Page');
      expect(results[1]?.title, 'Cached Page');
    });
  });

  group('TelegramScreen link preview card & person tap handling', () {
    testWidgets(
      'renders backend web_page preview and fetches metadata for plain links',
      (tester) async {
        tester.view.physicalSize = const Size(1440, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        TelegramLinkPreviewService.debugFetcher = (url) async {
          if (url == 'https://docs.flutter.dev/') {
            return const TelegramWebPage(
              url: 'https://docs.flutter.dev/',
              siteName: 'Flutter Docs',
              title: 'Flutter documentation',
              description: 'Learn how to build apps for every screen.',
              thumbnail: _kTinyPngDataUri,
            );
          }
          return null;
        };

        final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        final api = _TestTelegramApiClient(accountId: 'acc_preview_test')
          ..chats = [
            TelegramChat(
              peer: 'channel:7001',
              title: '开发者情报',
              kind: '频道',
              broadcast: true,
              readOnly: true,
              date: nowSec,
              topMessageId: 2,
            ),
          ]
          ..messagesByPeer = {
            'channel:7001': [
              TelegramMessage(
                id: 1,
                date: nowSec - 10,
                sender: 'channel:7001',
                text: '官方提供的网页预览 https://github.com/dart-lang/sdk',
                links: const ['https://github.com/dart-lang/sdk'],
                webPage: const TelegramWebPage(
                  url: 'https://github.com/dart-lang/sdk',
                  siteName: 'GitHub',
                  title: 'dart-lang/sdk',
                  description: 'The Dart SDK, including the VM, compilers.',
                  thumbnail: _kTinyPngDataUri,
                ),
              ),
              TelegramMessage(
                id: 2,
                date: nowSec,
                sender: 'channel:7001',
                text: '看看文档 https://docs.flutter.dev/',
                links: const ['https://docs.flutter.dev/'],
              ),
            ],
          };

        final appState = await _createAppState(api);
        addTearDown(appState.dispose);
        await tester.pumpWidget(
          MaterialApp(
            theme: VideoPlatformTheme.buildTheme(),
            home: Scaffold(body: TelegramScreen(appState: appState)),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 80));

        await tester.tap(find.text('开发者情报').first);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 120));

        // 1. Backend web_page card rendered
        expect(find.byKey(const ValueKey('tg_msg_webpage_preview_1')), findsOneWidget);
        expect(find.text('GitHub'), findsOneWidget);
        expect(find.text('dart-lang/sdk'), findsOneWidget);

        // 2. Plain URL card fetched & rendered via TelegramLinkPreviewService
        expect(find.byKey(const ValueKey('tg_msg_webpage_preview_2')), findsOneWidget);
        expect(find.text('Flutter Docs'), findsOneWidget);
        expect(find.text('Flutter documentation'), findsOneWidget);
        expect(
          find.text('Learn how to build apps for every screen.'),
          findsOneWidget,
        );
      },
    );

    testWidgets(
      'tapping group sender name/avatar and tg://user?id mention opens official profile dialog and filters messages',
      (tester) async {
        tester.view.physicalSize = const Size(1440, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        final api = _TestTelegramApiClient(accountId: 'acc_sender_tap_test')
          ..chats = [
            TelegramChat(
              peer: 'chat:5001',
              title: '技术交流群',
              kind: '群组',
              date: nowSec,
              topMessageId: 2,
            ),
          ]
          ..userProfilesByPeer = {
            'user:202': const TelegramGroupParticipant(
              peer: 'user:202',
              name: '李四',
              username: 'lisi_dev',
              bot: false,
            ),
            'user:303': const TelegramGroupParticipant(
              peer: 'user:303',
              name: '小助手Bot',
              username: 'helper_bot',
              bot: true,
            ),
          }
          ..messagesByPeer = {
            'chat:5001': [
              TelegramMessage(
                id: 1,
                date: nowSec - 60,
                sender: 'user:202',
                text: '大家好，请看 @小助手Bot 的说明',
                textLinks: const [
                  TelegramTextLink(
                    offset: 7,
                    length: 7,
                    url: 'tg://user?id=303',
                  ),
                ],
              ),
              TelegramMessage(
                id: 2,
                date: nowSec,
                sender: 'user:404',
                text: '我是另一位群友',
              ),
            ],
          };

        final appState = await _createAppState(api);
        addTearDown(appState.dispose);
        await tester.pumpWidget(
          MaterialApp(
            theme: VideoPlatformTheme.buildTheme(),
            home: Scaffold(body: TelegramScreen(appState: appState)),
          ),
        );
        await tester.pumpAndSettle();
        // Verify chat list loaded
        expect(find.text('技术交流群'), findsWidgets, reason: 'chats=${api.chats.map((c) => c.title).toList()}');
        await tester.tap(find.text('技术交流群').first);
        await tester.pumpAndSettle();

        // 1. Tap sender name of msg 1 -> opens profile dialog & fetches user:202
        final senderNameTap = find.byKey(const ValueKey('tg_msg_sender_name_1'));
        expect(senderNameTap, findsOneWidget);
        await tester.tap(senderNameTap);
        await tester.pumpAndSettle();

        expect(api.fetchedProfilePeers, contains('user:202'));
        expect(find.text('@lisi_dev'), findsOneWidget);
        expect(find.text('发私信给「李四」'), findsOneWidget);
        expect(find.text('在输入框中 @lisi_dev'), findsOneWidget);

        // 2. Click "查看「李四」在当前会话的发言" -> filters to msg 1 only
        await tester.tap(find.text('查看「李四」在当前会话的发言'));
        await tester.pumpAndSettle();

        expect(find.byKey(const ValueKey('tg_msg_sender_name_1')), findsOneWidget);
        expect(find.byKey(const ValueKey('tg_msg_sender_name_2')), findsNothing);

        // 3. Tap sender avatar of msg 1 -> re-opens profile dialog cleanly
        await tester.tap(find.byKey(const ValueKey('tg_msg_sender_avatar_1')));
        await tester.pumpAndSettle();
        expect(find.text('@lisi_dev'), findsOneWidget);

        // Close dialog explicitly
        await tester.tap(
          find.descendant(
            of: find.byType(Dialog),
            matching: find.byIcon(Icons.close_rounded),
          ),
        );
        await tester.pumpAndSettle();

        // Clear search filter
        await tester.tap(find.byIcon(Icons.close_rounded).first);
        await tester.pumpAndSettle();

        // 4. Tap `tg://user?id=303` mention chip -> opens bot profile without calling resolveTelegramLink
        final mentionChip = find.byKey(const ValueKey('tg_msg_link_chip_1_0'));
        expect(mentionChip, findsOneWidget);
        await tester.tap(mentionChip);
        await tester.pumpAndSettle();

        expect(api.resolvedUrls, isEmpty);
        expect(api.fetchedProfilePeers, contains('user:303'));
        expect(find.text('小助手Bot'), findsOneWidget);
        expect(find.text('@helper_bot'), findsOneWidget);
        expect(find.text('机器人'), findsOneWidget);
      },
    );
  });
}
