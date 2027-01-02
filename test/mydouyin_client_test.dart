import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:m3u8_client/models/models.dart';
import 'package:m3u8_client/models/mydouyin_models.dart';
import 'package:m3u8_client/services/api_client.dart';
import 'package:m3u8_client/services/mydouyin_service.dart';
import 'package:m3u8_client/state/app_state.dart';
import 'package:m3u8_client/ui/screens/mydouyin_dialogs.dart';
import 'package:m3u8_client/ui/screens/mydouyin_player_screen.dart';
import 'package:m3u8_client/ui/screens/mydouyin_screen.dart';
import 'package:m3u8_client/ui/widgets/video_download_speed_badge.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  http.Response jsonResp(
    Object data, [
    int status = 200,
    Map<String, String> headers = const {},
  ]) {
    return http.Response.bytes(
      utf8.encode(jsonEncode(data)),
      status,
      headers: {
        'content-type': 'application/json; charset=utf-8',
        ...headers,
      },
    );
  }

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('MyDouyin models & parsers', () {
    test('parses ModeInfo, FeedPage, Detail, PlaySession and MarketPlugin', () {
      final mode = MyDouyinModeInfo.fromJson({
        'id': 'fanqie',
        'label': '番茄小说',
        'accentColor': '#F59E0B',
        'ready': true,
        'signedIn': false,
        'capabilities': ['reader'],
      });
      expect(mode.displayLabel, '番茄小说');
      expect(mode.isReaderMode, isTrue);

      final feed = MyDouyinFeedPage.fromJson({
        'hero': {
          'source': 'hongguo',
          'id': 'hg-1',
          'title': '精选短剧',
          'aspect': '3:4',
        },
        'shelves': [
          {
            'id': 'hot',
            'title': '热门',
            'aspect': '16:9',
            'items': [
              {'source': 'bili', 'id': 'BV1xx', 'title': '测试视频', 'durationSec': 125},
            ],
          },
        ],
        'items': [
          {'source': 'douyin', 'id': 'aw-1', 'title': '抖音作品', 'aspect': '9:16', 'isVertical': true},
        ],
        'hasMore': true,
        'nextCursor': 'cur-2',
      });
      expect(feed.hero?.title, '精选短剧');
      expect(feed.shelves.single.items.single.id, 'BV1xx');
      expect(feed.items.single.aspectRatioValue, closeTo(9 / 16, 0.001));
      expect(feed.hasMore, isTrue);
      expect(feed.nextCursor, 'cur-2');

      final session = MyDouyinPlaySession.fromJson({
        'sessionId': 'sess-1',
        'source': 'bili',
        'id': 'BV1xx',
        'title': '测试视频',
        'streamUrl': '/media/proxy/1.mp4',
        'headers': {'Referer': 'https://www.bilibili.com'},
        'qualities': [
          {'id': '80', 'label': '1080P', 'active': true},
        ],
        'subtitles': [
          {'id': 'sub-1', 'label': '中文', 'lang': 'zh', 'url': '/api/v1/subtitle?id=sub-1', 'format': 'vtt'},
        ],
        'danmaku': {
          'supported': true,
          'mode': 'vod',
          'endpoint': '/api/v1/danmaku?source=bili&id=BV1xx',
        },
        'actions': {
          'canLike': true,
          'liked': false,
          'likeCount': 42,
          'canCollect': true,
        },
      });
      expect(session.streamUrl, '/media/proxy/1.mp4');
      expect(session.qualities.single.label, '1080P');
      expect(session.danmaku.supported, isTrue);
      expect(session.actions.likeCount, 42);

      final plugin = MyDouyinMarketPlugin.fromJson({
        'id': 'dongpian',
        'label': '懂片帝',
        'version': '1.2.0',
        'state': 'update_available',
        'installedVersion': '1.1.0',
        'official': true,
      });
      expect(plugin.isInstalled, isTrue);
      expect(plugin.hasUpdate, isTrue);
      expect(plugin.official, isTrue);
    });

    test('parses WebVTT and SRT subtitles cleanly', () {
      const vtt = '''WEBVTT

00:00:01.000 --> 00:00:03.500
<i>你好世界</i>

00:04.000 --> 00:06.200
第二行字幕
''';
      final cues = parseMyDouyinSubtitles(vtt);
      expect(cues, hasLength(2));
      expect(cues[0].text, '你好世界');
      expect(cues[0].start, const Duration(seconds: 1));
      expect(cues[1].end, const Duration(seconds: 6, milliseconds: 200));

      const srt = '''1
00:00:02,000 --> 00:00:05,250
第一句台词
''';
      final srtCues = parseMyDouyinSubtitles(srt);
      expect(srtCues, hasLength(1));
      expect(srtCues[0].text, '第一句台词');
    });

    test('resolves media URLs and formats durations', () {
      expect(myDouyinFormatDuration(65), '01:05');
      expect(myDouyinFormatDuration(3661), '01:01:01');

      final svc = MyDouyinService();
      svc.configureForTest(
        const MyDouyinServerConfig(
          baseUrl: 'http://192.168.1.9:9090',
          authMode: MyDouyinAuthMode.bearer,
          secret: 'tok-xyz',
        ),
      );
      expect(
        svc.resolveMediaUrl('/api/v1/image?url=abc'),
        'http://192.168.1.9:9090/api/v1/image?url=abc&token=tok-xyz',
      );
      expect(
        svc.resolveMediaUrl('/api/v1/danmaku/ws?source=live&roomId=1', forWebSocket: true),
        'ws://192.168.1.9:9090/api/v1/danmaku/ws?source=live&roomId=1&token=tok-xyz',
      );
      // External third-party URLs must not receive token.
      expect(
        svc.resolveMediaUrl('https://cdn.example.com/poster.jpg'),
        'https://cdn.example.com/poster.jpg',
      );
    });
  });

  group('MyDouyinService HTTP flows', () {
    test('authenticates with mydouyin-web gateway cookie and loads modes/feed', () async {
      String? capturedCookie;
      final client = MockClient((req) async {
        final path = req.url.path;
        if (path == '/healthz') {
          return http.Response(jsonEncode({'ok': true, 'version': '0.5.0'}), 200);
        }
        if (path == '/session') {
          return http.Response.bytes(
            utf8.encode('请先登录'),
            401,
            headers: {'x-web-login': 'required'},
          );
        }
        if (path == '/login') {
          final body = jsonDecode(req.body) as Map;
          if (body['password'] == 'secret123') {
            return http.Response(
              '',
              204,
              headers: {'set-cookie': 'mydouyin_web=cookie_abc; Path=/; HttpOnly'},
            );
          }
          return http.Response.bytes(utf8.encode('访问口令错误'), 401);
        }
        capturedCookie = req.headers['cookie'];
        if (path == '/api/v1/modes') {
          return jsonResp({
            'modes': [
              {'id': 'douyin', 'label': '抖音', 'ready': true},
              {'id': 'bili', 'label': '哔哩哔哩', 'ready': true},
            ],
          });
        }
        if (path == '/api/v1/modes/douyin/feed') {
          return jsonResp({
            'items': [
              {'source': 'douyin', 'id': 'v1', 'title': '热门视频 1', 'aspect': '9:16'},
            ],
            'hasMore': false,
          });
        }
        return http.Response('not found', 404);
      });

      final service = MyDouyinService(httpClient: client);
      final ok = await service.connect(
        const MyDouyinServerConfig(
          baseUrl: 'http://127.0.0.1:8080',
          authMode: MyDouyinAuthMode.web,
          secret: 'secret123',
        ),
      );
      expect(ok, isTrue);
      expect(service.serverVersion, '0.5.0');
      expect(service.modes, hasLength(2));
      expect(capturedCookie, 'mydouyin_web=cookie_abc');

      final feed = await service.fetchFeed('douyin');
      expect(feed.items.single.title, '热门视频 1');
    });

    test('connects to direct core API with Bearer token and surfaces JSON errors', () async {
      String? capturedAuth;
      final client = MockClient((req) async {
        capturedAuth = req.headers['authorization'];
        if (req.url.path == '/api/v1/health') {
          if (capturedAuth != 'Bearer good-token') {
            return jsonResp({
              'error': {'status': 401, 'code': 'unauthorized', 'message': 'token 无效'},
            }, 401);
          }
          return jsonResp({'ok': true, 'version': 'tvcore-1'});
        }
        if (req.url.path == '/api/v1/modes') {
          return jsonResp({'modes': []});
        }
        if (req.url.path == '/api/v1/hub/bookmarks') {
          return jsonResp([
            {'source': 'bili', 'id': 'BV9', 'title': '收藏项'},
          ]);
        }
        return http.Response('not found', 404);
      });

      final service = MyDouyinService(httpClient: client);
      final bad = await service.connect(
        const MyDouyinServerConfig(
          baseUrl: 'http://127.0.0.1:9999',
          authMode: MyDouyinAuthMode.bearer,
          secret: 'wrong',
        ),
      );
      expect(bad, isFalse);
      expect(service.errorMessage, contains('token 无效'));

      final good = await service.connect(
        const MyDouyinServerConfig(
          baseUrl: 'http://127.0.0.1:9999',
          authMode: MyDouyinAuthMode.bearer,
          secret: 'good-token',
        ),
      );
      expect(good, isTrue);
      final bookmarks = await service.fetchBookmarks();
      expect(bookmarks.single.title, '收藏项');
    });
  });

  group('MyDouyin widgets', () {
    testWidgets('shows connection setup form when disconnected', (tester) async {
      final service = MyDouyinService(
        httpClient: MockClient((_) async => http.Response('{}', 404)),
      );
      final appState = AppState();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: MyDouyinScreen(appState: appState, service: service),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('MyDouyin 十合一聚合'), findsOneWidget);
      expect(find.text('m3u8_server 托管代理（推荐）'), findsOneWidget);
      expect(find.byKey(const ValueKey('mydouyin_connect_btn')), findsOneWidget);
    });

    test('connects seamlessly via m3u8_server serverProxy mode', () async {
      String? capturedAuth;
      final client = MockClient((req) async {
        capturedAuth = req.headers['authorization'];
        if (req.url.path == '/api/mydouyin/status') {
          return jsonResp({
            'ready': true,
            'running': true,
            'mode': 'external',
            'auth_mode': 'web',
            'version': '0.6.2',
            'binary_found': false,
          });
        }
        if (req.url.path == '/api/mydouyin/proxy/api/v1/modes') {
          return jsonResp({
            'modes': [
              {'id': 'douyin', 'label': '抖音', 'ready': true},
            ],
          });
        }
        return jsonResp({'ok': true});
      });

      final api = ApiClient(
        const ServerConfig(
          baseUrl: 'https://video.example.com:8081',
          authMode: AuthMode.token,
          secret: 'srv-token',
        ),
      );
      final service = MyDouyinService(httpClient: client)..bindServerApi(api);
      final ok = await service.connectViaServerProxy();
      expect(ok, isTrue);
      expect(capturedAuth, 'Bearer srv-token');
      expect(service.serverVersion, '0.6.2');
      expect(service.modes.single.id, 'douyin');
      expect(
        service.resolveMediaUrl('/api/v1/image?url=abc'),
        'https://video.example.com:8081/api/mydouyin/proxy/api/v1/image?url=abc',
      );
    });

    testWidgets('renders connected mode bar, channels, and feed cards', (tester) async {
      final client = MockClient((req) async {
        switch (req.url.path) {
          case '/api/v1/health':
            return jsonResp({'ok': true, 'version': 'tvcore-1'});
          case '/api/v1/modes':
            return jsonResp({
              'modes': [
                {'id': 'douyin', 'label': '抖音', 'ready': true},
                {'id': 'bili', 'label': '哔哩哔哩', 'ready': true},
                {'id': 'fanqie', 'label': '番茄小说', 'ready': true},
              ],
            });
          case '/api/v1/modes/douyin/channels':
            return jsonResp({
              'channels': [
                {'id': 'recommend', 'title': '推荐', 'kind': 'grid'},
                {'id': 'hot', 'title': '热榜', 'kind': 'grid'},
              ],
            });
          case '/api/v1/modes/douyin/feed':
            return jsonResp({
              'items': [
                {'source': 'douyin', 'id': '1', 'title': '测试短视频 A', 'author': '作者甲'},
              ],
              'hasMore': false,
            });
          default:
            return http.Response('{}', 404);
        }
      });

      final service = MyDouyinService(httpClient: client);
      await service.connect(
        const MyDouyinServerConfig(
          baseUrl: 'http://127.0.0.1:9999',
          authMode: MyDouyinAuthMode.bearer,
          secret: 'tok',
        ),
      );
      final appState = AppState();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: MyDouyinScreen(appState: appState, service: service),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('抖音'), findsOneWidget);
      expect(find.text('哔哩哔哩'), findsOneWidget);
      expect(find.text('番茄小说'), findsOneWidget);
      expect(find.text('推荐'), findsOneWidget);
      expect(find.text('测试短视频 A'), findsOneWidget);
    });

    testWidgets('renders MyDouyinReaderScreen chapter paragraphs', (tester) async {
      final client = MockClient((req) async {
        if (req.url.path == '/api/v1/modes/fanqie/chapter') {
          return jsonResp({
            'bookId': 'b-1',
            'bookTitle': '示例小说',
            'itemId': 'c-1',
            'title': '第一章 起风了',
            'index': 0,
            'total': 10,
            'nextId': 'c-2',
            'paragraphs': ['这是第一段正文。', '这是第二段正文。'],
          });
        }
        return http.Response(jsonEncode({'ok': true}), 200);
      });
      final service = MyDouyinService(httpClient: client);
      service.configureForTest(
        const MyDouyinServerConfig(
          baseUrl: 'http://127.0.0.1:9999',
          authMode: MyDouyinAuthMode.bearer,
          secret: 'tok',
        ),
      );

      await tester.pumpWidget(
        MaterialApp(
          home: MyDouyinReaderScreen(
            service: service,
            book: const MyDouyinMediaCard(source: 'fanqie', id: 'b-1', title: '示例小说'),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('第一章 起风了'), findsWidgets);
      expect(find.text('这是第一段正文。'), findsOneWidget);
      expect(find.text('下一章'), findsOneWidget);
    });

    test('parses expanded models (comments, downloads, DMs, tvbox, comic, suggest)', () {
      final comments = MyDouyinCommentPage.fromJson({
        'canPost': true,
        'total': 12,
        'items': [
          {
            'id': 'c1',
            'author': '张三',
            'text': 'Nice video!',
            'likeCount': 8,
            'translatable': true,
          },
        ],
      });
      expect(comments.canPost, isTrue);
      expect(comments.items.single.translatable, isTrue);

      final dl = MyDouyinDownloadItem.fromJson({
        'jobId': 'j1',
        'source': 'bili',
        'id': 'BV1',
        'title': '离线视频',
        'status': 'completed',
        'progress': 1.0,
        'bytesDone': 2097152,
        'bytesTotal': 2097152,
        'fileUrl': '/api/v1/downloads/j1/file',
      });
      expect(dl.isCompleted, isTrue);
      expect(myDouyinFormatBytes(dl.bytesTotal), '2.0 MB');

      final thread = MyDouyinDMThread.fromJson({
        'conversation': {'id': 'conv1', 'name': '好友A', 'unread': 2},
        'messages': [
          {'kind': 'text', 'mine': false, 'text': '你好'},
          {'kind': 'text', 'mine': true, 'text': '收到'},
        ],
      });
      expect(thread.conversation.unread, 2);
      expect(thread.messages, hasLength(2));

      final tv = MyDouyinTVSourcesBundle.fromJson({
        'activeSubId': 's1',
        'subscriptions': [
          {'id': 's1', 'name': '主源', 'url': 'https://example.com/tv.json'},
        ],
        'disks': [
          {'id': 'd1', 'name': 'OpenList', 'url': 'https://pan.example.com', 'type': 'openlist'},
        ],
        'lives': [],
      });
      expect(tv.subscriptions.single.active, isTrue);
      expect(tv.disks.single.name, 'OpenList');

      final suggest = MyDouyinSearchSuggest.fromJson({
        'suggestions': ['Flutter'],
        'hot': ['热搜1'],
        'recent': ['历史1'],
      });
      expect(suggest.hot.single, '热搜1');

      final session = MyDouyinPlaySession.fromJson({
        'source': 'youtube',
        'id': 'yt1',
        'canSetSkip': true,
        'skipSegments': [
          {'id': 'seg1', 'category': 'sponsor', 'action': 'skip', 'startSec': 10, 'endSec': 30},
        ],
      });
      expect(session.canSetSkip, isTrue);
      expect(session.skipSegments.single.endSec, 30);
    });

    testWidgets('renders MyDouyinDownloadsPanel and MyDouyinComicReaderScreen', (tester) async {
      final client = MockClient((req) async {
        if (req.url.path == '/api/v1/downloads') {
          return jsonResp({
            'items': [
              {
                'jobId': 'j1',
                'source': 'bili',
                'id': 'BV1',
                'title': '已缓存视频',
                'status': 'completed',
                'bytesDone': 1048576,
                'bytesTotal': 1048576,
                'fileUrl': '/api/v1/downloads/j1/file',
              },
            ],
          });
        }
        if (req.url.path == '/api/v1/modes/comic/comic/chapter') {
          return jsonResp({
            'bookId': 'cm1',
            'bookTitle': '示例漫画',
            'chapterId': 'ch1',
            'title': '第 1 话',
            'index': 0,
            'total': 5,
            'nextId': 'ch2',
            'pages': [],
          });
        }
        return jsonResp({'ok': true});
      });

      final service = MyDouyinService(httpClient: client);
      service.configureForTest(
        const MyDouyinServerConfig(
          baseUrl: 'http://127.0.0.1:9999',
          authMode: MyDouyinAuthMode.bearer,
          secret: 'tok',
        ),
      );

      final appState = AppState();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: MyDouyinDownloadsPanel(appState: appState, service: service),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.text('已缓存视频'), findsOneWidget);

      await tester.pumpWidget(
        MaterialApp(
          home: MyDouyinComicReaderScreen(
            service: service,
            comic: const MyDouyinMediaCard(source: 'comic', id: 'cm1', title: '示例漫画'),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('第 1 话'), findsOneWidget);
      expect(find.text('下一话'), findsOneWidget);
    });

    test('parses core events, settings, webdav, folders, share friends, and plugin settings', () {
      final ev = MyDouyinCoreEvent.fromJson({
        'type': 'auth.updated',
        'payload': {'mode': 'douyin', 'signedIn': true},
      });
      expect(ev.type, 'auth.updated');

      final folder = MyDouyinCollectFolder.fromJson({
        'id': 'pl-1',
        'title': '稍后观看',
        'private': true,
        'contains': true,
      });
      expect(folder.isPrivate, isTrue);
      expect(folder.contains, isTrue);

      final friend = MyDouyinShareFriend.fromJson({
        'id': 'u1',
        'name': '好友乙',
        'group': false,
      });
      expect(friend.displayName, '好友乙');

      final settings = MyDouyinCoreSettings.fromJson({
        'proxyUrl': 'http://127.0.0.1:7890',
        'tvboxUseProxy': true,
        'danmaku': false,
        'defaultSpeed': 1.5,
      });
      expect(settings.tvboxUseProxy, isTrue);
      expect(settings.danmaku, isFalse);
      expect(settings.defaultSpeed, 1.5);

      final dav = MyDouyinWebDAVView.fromJson({
        'url': 'https://dav.example.com',
        'user': 'admin',
        'passwordSet': true,
        'autoSync': true,
        'syncUp': 3,
        'syncDown': 1,
      });
      expect(dav.passwordSet, isTrue);
      expect(dav.syncUp, 3);

      final pSettings = MyDouyinPluginSettings.fromJson({
        'title': '懂片帝设置',
        'status': '正常',
        'sections': [
          {
            'title': '基础',
            'fields': [
              {
                'key': 'enabled',
                'kind': 'toggle',
                'label': '启用加速',
                'boolValue': true,
                'actionId': 'save_toggle',
              },
            ],
          },
        ],
      });
      expect(pSettings.title, '懂片帝设置');
      expect(pSettings.sections.single.fields.single.boolValue, isTrue);
    });

    testWidgets('renders MyDouyinCoreSettingsPanel and MyDouyinPluginSettingsPanel', (tester) async {
      final client = MockClient((req) async {
        switch (req.url.path) {
          case '/api/v1/settings':
            return jsonResp({
              'proxyUrl': 'http://127.0.0.1:7890',
              'danmaku': true,
              'subtitles': true,
            });
          case '/api/v1/webdav':
            return jsonResp({
              'url': 'https://dav.example.com',
              'user': 'user1',
              'passwordSet': true,
              'autoSync': false,
            });
          case '/api/v1/modes/dongpian/settings':
            return jsonResp({
              'title': '懂片帝配置',
              'status': '已连接',
              'sections': [
                {
                  'title': '网络',
                  'fields': [
                    {
                      'key': 'mirror',
                      'kind': 'text',
                      'label': '镜像地址',
                      'value': 'https://mirror.example.com',
                      'actionId': 'set_mirror',
                      'buttonLabel': '应用',
                    },
                  ],
                },
              ],
            });
          default:
            return jsonResp({'ok': true});
        }
      });

      final service = MyDouyinService(httpClient: client);
      service.configureForTest(
        const MyDouyinServerConfig(
          baseUrl: 'http://127.0.0.1:9999',
          authMode: MyDouyinAuthMode.bearer,
          secret: 'tok',
        ),
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: MyDouyinCoreSettingsPanel(service: service),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('核心设置'), findsOneWidget);
      expect(find.text('WebDAV 同步'), findsOneWidget);
      expect(find.text('默认开启弹幕'), findsOneWidget);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: MyDouyinPluginSettingsPanel(
              service: service,
              modeId: 'dongpian',
              modeLabel: '懂片帝',
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('懂片帝配置'), findsOneWidget);
      expect(find.text('镜像地址'), findsOneWidget);
      expect(find.text('应用'), findsOneWidget);
    });

    test('startPlay auto-recovers once on loopback Connection refused', () async {
      var playAttempts = 0;
      var healthChecks = 0;
      final client = MockClient((req) async {
        if (req.url.path == '/healthz') {
          healthChecks++;
          return jsonResp({'ok': true, 'version': '0.3.47'});
        }
        if (req.url.path == '/api/v1/play') {
          playAttempts++;
          if (playAttempts == 1) {
            throw const SocketException(
              'Connection refused',
              osError: OSError('Connection refused', 61),
            );
          }
          return jsonResp({
            'sessionId': 's-retry',
            'source': 'hongguo',
            'id': 'h1',
            'title': '恢复播放',
            'streamUrl': '/media/s/1/stream.mp4',
          });
        }
        return jsonResp({'ok': true});
      });

      final service = MyDouyinService(httpClient: client);
      service.configureForTest(
        const MyDouyinServerConfig(
          baseUrl: 'http://127.0.0.1:18081',
          authMode: MyDouyinAuthMode.web,
        ),
      );

      final session = await service.startPlay(source: 'hongguo', id: 'h1');
      expect(session.sessionId, 's-retry');
      expect(playAttempts, 2);
      expect(healthChecks, greaterThanOrEqualTo(1));
    });

    testWidgets('shows CCTV H5E encryption notice when playlist contains cdrm', (tester) async {
      final encodedCdrm = base64Url
          .encode(utf8.encode('https://ldcctvwbcdtxy.liveplay.myqcloud.com/ldcctvwbcd/cdrmldcctv5_1_td.m3u8'))
          .replaceAll('=', '');
      final masterM3u8 = '#EXTM3U\n'
          '#EXT-X-STREAM-INF:BANDWIDTH=1800000,RESOLUTION=1280x720\n'
          '/media/s/test/seg.m3u8?u=$encodedCdrm&s=sig\n';
      final client = MockClient((req) async {
        if (req.url.path == '/api/v1/modes/cctv/detail') {
          return jsonResp({
            'card': {'source': 'cctv', 'id': 'cctv5', 'title': 'CCTV-5 体育', 'isLive': true},
            'routes': [],
          });
        }
        if (req.url.path == '/api/v1/play') {
          final body = jsonDecode(req.body) as Map<String, dynamic>;
          final q = (body['quality'] ?? '').toString();
          return jsonResp({
            'sessionId': q == 'audio' ? 'sess-audio' : 'sess-video',
            'source': 'cctv',
            'id': 'cctv5',
            'title': 'CCTV-5 体育',
            'isLive': true,
            'streamUrl': q == 'audio'
                ? '/media/s/audio/stream.m3u8'
                : '/media/s/video/stream.m3u8',
            'qualities': [
              {'id': 'cdn-wsc', 'label': '网宿 · 自适应', 'active': q != 'audio'},
              {'id': 'audio', 'label': '伴音 · 仅声音', 'active': q == 'audio'},
            ],
          });
        }
        if (req.url.path == '/media/s/video/stream.m3u8') {
          return http.Response(masterM3u8, 200);
        }
        return jsonResp({'ok': true});
      });

      final service = MyDouyinService(httpClient: client);
      service.configureForTest(
        const MyDouyinServerConfig(
          baseUrl: 'http://127.0.0.1:9999',
          authMode: MyDouyinAuthMode.bearer,
          secret: 'tok',
        ),
      );

      final appState = AppState();
      await tester.pumpWidget(
        MaterialApp(
          home: MyDouyinPlayerScreen(
            appState: appState,
            service: service,
            testSkipPlayerInit: true,
            card: const MyDouyinMediaCard(
              source: 'cctv',
              id: 'cctv5',
              title: 'CCTV-5 体育',
              isLive: true,
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.text('央视 H5E 加密直播流（暂无法解密视频画面）'), findsOneWidget);
      expect(find.text('切到伴音收听'), findsOneWidget);

      await tester.tap(find.text('切到伴音收听'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.text('央视 H5E 加密直播流（暂无法解密视频画面）'), findsNothing);
    });

    testWidgets('renders official vertical Douyin/Hongguo HUD and advances playlist', (tester) async {
      final client = MockClient((req) async {
        if (req.url.path == '/api/v1/modes/douyin/detail') {
          return jsonResp({
            'card': {
              'source': 'douyin',
              'id': req.url.queryParameters['id'] ?? '',
              'title': req.url.queryParameters['id'] == 'd2' ? '第二条抖音' : '第一条抖音',
              'author': '创作者',
              'isVertical': true,
            },
            'routes': [],
          });
        }
        if (req.url.path == '/api/v1/play') {
          final body = jsonDecode(req.body) as Map<String, dynamic>;
          final id = (body['id'] ?? '').toString();
          return jsonResp({
            'sessionId': 'sess-$id',
            'source': 'douyin',
            'id': id,
            'title': id == 'd2' ? '第二条抖音' : '第一条抖音',
            'author': id == 'd2' ? '作者乙' : '作者甲',
            'isVertical': true,
            'durationSec': 30,
            'streamUrl': '/media/s/$id/stream.mp4',
            'actions': {
              'canLike': true,
              'likeCount': 12345,
              'commentCount': 88,
              'canFollow': true,
            },
          });
        }
        return jsonResp({'ok': true});
      });

      final service = MyDouyinService(httpClient: client);
      service.configureForTest(
        const MyDouyinServerConfig(
          baseUrl: 'http://127.0.0.1:9999',
          authMode: MyDouyinAuthMode.bearer,
          secret: 'tok',
        ),
      );

      final playlist = const [
        MyDouyinMediaCard(source: 'douyin', id: 'd1', title: '第一条抖音', isVertical: true),
        MyDouyinMediaCard(source: 'douyin', id: 'd2', title: '第二条抖音', isVertical: true),
      ];

      await tester.pumpWidget(
        MaterialApp(
          home: MyDouyinPlayerScreen(
            appState: AppState(),
            service: service,
            testSkipPlayerInit: true,
            card: playlist.first,
            playlist: playlist,
            initialPlaylistIndex: 0,
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.text('抖音'), findsOneWidget);
      expect(find.text('@作者甲'), findsOneWidget);
      expect(find.text('1.2w'), findsOneWidget);
      expect(find.text('88'), findsOneWidget);
      expect(find.text('下一个：第二条抖音'), findsOneWidget);

      await tester.tap(find.text('下一个：第二条抖音'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.text('@作者乙'), findsOneWidget);
      expect(find.text('第二条抖音'), findsOneWidget);
    });

    testWidgets('immersive mode does not auto-exit on landscape aspectRatio and supports manual toggle',
        (tester) async {
      final client = MockClient((req) async {
        if (req.url.path == '/api/v1/modes/douyin/detail' ||
            req.url.path == '/api/v1/modes/bili/detail') {
          return jsonResp({
            'card': {
              'source': req.url.path.contains('bili') ? 'bili' : 'douyin',
              'id': 'v1',
              'title': '横屏测试视频',
            },
            'routes': [],
          });
        }
        if (req.url.path == '/api/v1/play') {
          final body = jsonDecode(req.body) as Map<String, dynamic>;
          return jsonResp({
            'sessionId': 's-land',
            'source': body['source'] ?? 'douyin',
            'id': body['id'] ?? 'v1',
            'title': '横屏测试视频',
            'author': 'UP主',
            'isVertical': false,
            'aspectRatio': 1.77,
            'durationSec': 120,
            'streamUrl': '/media/s/land/stream.mp4',
          });
        }
        return jsonResp({'ok': true});
      });

      final service = MyDouyinService(httpClient: client);
      service.configureForTest(
        const MyDouyinServerConfig(
          baseUrl: 'http://127.0.0.1:9999',
          authMode: MyDouyinAuthMode.bearer,
          secret: 'tok',
        ),
      );

      // 1. Douyin video with aspectRatio 1.77 must STAY in immersive mode.
      await tester.pumpWidget(
        MaterialApp(
          home: MyDouyinPlayerScreen(
            appState: AppState(),
            service: service,
            testSkipPlayerInit: true,
            card: const MyDouyinMediaCard(source: 'douyin', id: 'v1', title: '横屏测试视频'),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.byKey(const ValueKey('exit_immersive_mode_btn')), findsOneWidget);

      // 2. Manual switch to classic mode, then back to immersive mode.
      await tester.tap(find.byKey(const ValueKey('exit_immersive_mode_btn')));
      await tester.pump();
      expect(find.byKey(const ValueKey('enter_immersive_mode_btn')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('enter_immersive_mode_btn')));
      await tester.pump();
      expect(find.byKey(const ValueKey('exit_immersive_mode_btn')), findsOneWidget);

      // 3. Landscape Bilibili video starts in classic mode with manual immersive button always visible.
      await tester.pumpWidget(
        MaterialApp(
          home: MyDouyinPlayerScreen(
            key: const ValueKey('bili_player'),
            appState: AppState(),
            service: service,
            testSkipPlayerInit: true,
            card: const MyDouyinMediaCard(source: 'bili', id: 'v1', title: '横屏测试视频'),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.byKey(const ValueKey('enter_immersive_mode_btn')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('enter_immersive_mode_btn')));
      await tester.pump();
      expect(find.byKey(const ValueKey('exit_immersive_mode_btn')), findsOneWidget);
    });

    testWidgets('immersive mode switches videos via mouse wheel with cooldown debounce',
        (tester) async {
      final client = MockClient((req) async {
        if (req.url.path.contains('/detail')) {
          final id = req.url.queryParameters['id'] ?? 'd1';
          return jsonResp({
            'card': {'source': 'douyin', 'id': id, 'title': '视频-$id', 'isVertical': true},
            'routes': [],
          });
        }
        if (req.url.path == '/api/v1/play') {
          final body = jsonDecode(req.body) as Map<String, dynamic>;
          final id = (body['id'] ?? 'd1').toString();
          return jsonResp({
            'sessionId': 'sess-$id',
            'source': 'douyin',
            'id': id,
            'title': '视频-$id',
            'author': '作者-$id',
            'isVertical': true,
            'streamUrl': '/media/s/$id/stream.mp4',
          });
        }
        return jsonResp({'ok': true});
      });

      final service = MyDouyinService(httpClient: client);
      service.configureForTest(
        const MyDouyinServerConfig(
          baseUrl: 'http://127.0.0.1:9999',
          authMode: MyDouyinAuthMode.bearer,
          secret: 'tok',
        ),
      );

      final playlist = const [
        MyDouyinMediaCard(source: 'douyin', id: 'd1', title: '视频-d1', isVertical: true),
        MyDouyinMediaCard(source: 'douyin', id: 'd2', title: '视频-d2', isVertical: true),
        MyDouyinMediaCard(source: 'douyin', id: 'd3', title: '视频-d3', isVertical: true),
      ];

      await tester.pumpWidget(
        MaterialApp(
          home: MyDouyinPlayerScreen(
            appState: AppState(),
            service: service,
            testSkipPlayerInit: true,
            card: playlist.first,
            playlist: playlist,
            initialPlaylistIndex: 0,
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.text('@作者-d1'), findsOneWidget);

      final center = tester.getCenter(find.byType(MyDouyinPlayerScreen));
      final pointer = TestPointer(1, PointerDeviceKind.mouse);
      await tester.sendEventToBinding(pointer.hover(center));

      // Scroll down -> switches from d1 to d2.
      await tester.sendEventToBinding(pointer.scroll(const Offset(0, 120)));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.text('@作者-d2'), findsOneWidget);

      // Immediate second scroll within 650ms cooldown must NOT skip to d3.
      await tester.sendEventToBinding(pointer.scroll(const Offset(0, 120)));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.text('@作者-d2'), findsOneWidget);

      // After cooldown, scroll up -> switches back to d1.
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 680)));
      await tester.sendEventToBinding(pointer.scroll(const Offset(0, -120)));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.text('@作者-d1'), findsOneWidget);
    });

    testWidgets('immersive mode auto-loads more videos via onLoadMore and keeps advancing',
        (tester) async {
      final client = MockClient((req) async {
        if (req.url.path.contains('/detail')) {
          final id = req.url.queryParameters['id'] ?? 'd1';
          return jsonResp({
            'card': {'source': 'douyin', 'id': id, 'title': '视频-$id', 'isVertical': true},
            'routes': [],
          });
        }
        if (req.url.path == '/api/v1/play') {
          final body = jsonDecode(req.body) as Map<String, dynamic>;
          final id = (body['id'] ?? 'd1').toString();
          return jsonResp({
            'sessionId': 'sess-$id',
            'source': 'douyin',
            'id': id,
            'title': '视频-$id',
            'author': '作者-$id',
            'isVertical': true,
            'streamUrl': '/media/s/$id/stream.mp4',
          });
        }
        return jsonResp({'ok': true});
      });

      final service = MyDouyinService(httpClient: client);
      service.configureForTest(
        const MyDouyinServerConfig(
          baseUrl: 'http://127.0.0.1:9999',
          authMode: MyDouyinAuthMode.bearer,
          secret: 'tok',
        ),
      );

      var loadCalls = 0;
      Future<List<MyDouyinMediaCard>> loadMore() async {
        loadCalls++;
        if (loadCalls == 1) {
          return const [
            MyDouyinMediaCard(source: 'douyin', id: 'd1', title: '重复项', isVertical: true),
            MyDouyinMediaCard(source: 'douyin', id: 'd2', title: '视频-d2', isVertical: true),
          ];
        }
        return const [];
      }

      await tester.pumpWidget(
        MaterialApp(
          home: MyDouyinPlayerScreen(
            appState: AppState(),
            service: service,
            testSkipPlayerInit: true,
            card: const MyDouyinMediaCard(source: 'douyin', id: 'd1', title: '视频-d1', isVertical: true),
            playlist: const [
              MyDouyinMediaCard(source: 'douyin', id: 'd1', title: '视频-d1', isVertical: true),
            ],
            initialPlaylistIndex: 0,
            onLoadMore: loadMore,
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      // Prefetch should have appended d2 (deduping d1).
      expect(loadCalls, greaterThanOrEqualTo(1));
      expect(find.text('下一个：视频-d2'), findsOneWidget);

      await tester.tap(find.text('下一个：视频-d2'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.text('@作者-d2'), findsOneWidget);

      // Second load returns empty -> stops trying.
      final callsAfterEmpty = loadCalls;
      expect(callsAfterEmpty, 2);
    });

    testWidgets(
        'TV immersive remote supports Up/Down episode switch, Left/Right seek, and long-press OK button-select mode',
        (tester) async {
      final playedEpisodes = <int>[];
      var likeRequests = 0;

      final client = MockClient((req) async {
        if (req.url.path.contains('/detail')) {
          return jsonResp({
            'card': {
              'source': 'hongguo',
              'id': 'hg-tv',
              'title': 'TV遥控测试',
              'isVertical': true,
            },
            'routes': [
              {
                'id': 'r1',
                'name': '默认线路',
                'episodes': [
                  {'index': 0, 'id': 'ep1', 'title': '第1集'},
                  {'index': 1, 'id': 'ep2', 'title': '第2集'},
                  {'index': 2, 'id': 'ep3', 'title': '第3集'},
                ],
              },
            ],
          });
        }
        if (req.url.path == '/api/v1/play') {
          final body = jsonDecode(req.body) as Map<String, dynamic>;
          final epIdx = (body['episodeIndex'] as num?)?.toInt() ?? 0;
          playedEpisodes.add(epIdx);
          return jsonResp({
            'sessionId': 'sess-tv-$epIdx',
            'source': 'hongguo',
            'id': 'hg-tv',
            'title': 'TV遥控测试 第${epIdx + 1}集',
            'author': '主播',
            'isVertical': true,
            'durationSec': 120,
            'currentEpisodeIndex': epIdx,
            'streamUrl': '/media/s/tv-$epIdx/stream.mp4',
            'actions': {
              'canLike': true,
              'liked': false,
              'likeCount': 12,
              'commentCount': 3,
            },
          });
        }
        if (req.url.path == '/api/v1/play/interact') {
          final body = jsonDecode(req.body) as Map<String, dynamic>;
          if (body['action'] == 'like') {
            likeRequests++;
          }
          return jsonResp({'ok': true});
        }
        return jsonResp({'ok': true});
      });

      final service = MyDouyinService(httpClient: client);
      service.configureForTest(
        const MyDouyinServerConfig(
          baseUrl: 'http://127.0.0.1:9999',
          authMode: MyDouyinAuthMode.bearer,
          secret: 'tok',
        ),
      );
      final appState = AppState();
      await appState.setTvMode(true);

      await tester.pumpWidget(
        MaterialApp(
          home: MyDouyinPlayerScreen(
            appState: appState,
            service: service,
            testSkipPlayerInit: true,
            card: const MyDouyinMediaCard(
              source: 'hongguo',
              id: 'hg-tv',
              title: 'TV遥控测试',
              isVertical: true,
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(playedEpisodes, [0]);
      expect(find.text('TV遥控测试 第1集'), findsOneWidget);
      expect(find.byKey(const ValueKey('immersive_button_select_banner')),
          findsNothing);

      // 1. ArrowDown switches to next episode even when HUD is visible in TV mode.
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(playedEpisodes, [0, 1]);
      expect(find.text('TV遥控测试 第2集'), findsOneWidget);

      // 2. ArrowUp switches back to previous episode.
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(playedEpisodes, [0, 1, 0]);
      expect(find.text('TV遥控测试 第1集'), findsOneWidget);

      // 3. ArrowRight seeks +10s, repeat adds +15s.
      await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      expect(find.byKey(const ValueKey('immersive_seek_osd')), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('immersive_seek_osd')),
          matching: find.text('+10s'),
        ),
        findsOneWidget,
      );
      await tester.sendKeyRepeatEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('immersive_seek_osd')),
          matching: find.text('+25s'),
        ),
        findsOneWidget,
      );
      await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();

      // 4. ArrowLeft rewinds -10s (fresh direction resets delta).
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pump();
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('immersive_seek_osd')),
          matching: find.text('-10s'),
        ),
        findsOneWidget,
      );
      await tester.pump(const Duration(milliseconds: 1300));
      expect(find.byKey(const ValueKey('immersive_seek_osd')), findsNothing);

      // 5. Long-press OK (select >= 500ms) enters button-select mode without clicking Like.
      await tester.sendKeyDownEvent(LogicalKeyboardKey.select);
      await tester.pump(const Duration(milliseconds: 550));
      await tester.sendKeyUpEvent(LogicalKeyboardKey.select);
      await tester.pump();
      expect(find.byKey(const ValueKey('immersive_button_select_banner')),
          findsOneWidget);
      expect(find.text('12'), findsOneWidget); // Not accidentally liked on release!

      // 6. While in button-select mode, ArrowDown/ArrowUp navigate buttons and do NOT switch episode or seek.
      final initialFocus = FocusManager.instance.primaryFocus;
      expect(initialFocus?.debugLabel, 'ImmersiveLikeAction');
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      expect(FocusManager.instance.primaryFocus?.debugLabel, 'ImmersiveCommentAction');
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pump();
      expect(FocusManager.instance.primaryFocus?.debugLabel, 'ImmersiveLikeAction');
      expect(playedEpisodes, [0, 1, 0]);
      expect(find.byKey(const ValueKey('immersive_seek_osd')), findsNothing);

      // 7. Short-press OK activates focused button (Like -> 13).
      await tester.sendKeyDownEvent(LogicalKeyboardKey.select);
      await tester.pump(const Duration(milliseconds: 80));
      await tester.sendKeyUpEvent(LogicalKeyboardKey.select);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(likeRequests, 1);
      expect(find.text('13'), findsOneWidget);

      // 8. Long-press OK exits button-select mode back to playback control mode.
      await tester.sendKeyDownEvent(LogicalKeyboardKey.select);
      await tester.pump(const Duration(milliseconds: 550));
      await tester.sendKeyUpEvent(LogicalKeyboardKey.select);
      await tester.pump();
      expect(find.byKey(const ValueKey('immersive_button_select_banner')),
          findsNothing);

      // 9. ArrowDown again switches episode immediately!
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(playedEpisodes, [0, 1, 0, 1]);

      // 10. Escape also exits button-select mode.
      await tester.sendKeyDownEvent(LogicalKeyboardKey.enter);
      await tester.pump(const Duration(milliseconds: 550));
      await tester.sendKeyUpEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(find.byKey(const ValueKey('immersive_button_select_banner')),
          findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(find.byKey(const ValueKey('immersive_button_select_banner')),
          findsNothing);

      // Drain remaining remote notice timer cleanly.
      await tester.pump(const Duration(milliseconds: 1400));
    });

    testWidgets('short drama auto-plays next episode without manual click on completion',
        (tester) async {
      final completedCtrl = StreamController<bool>.broadcast();
      addTearDown(completedCtrl.close);
      final playedEpisodes = <int>[];

      final client = MockClient((req) async {
        if (req.url.path == '/api/v1/modes/hongguo/detail') {
          return jsonResp({
            'card': {'source': 'hongguo', 'id': 'hg1', 'title': '霸总短剧', 'isVertical': true},
            'routes': [
              {
                'id': 'r1',
                'name': '默认线路',
                'episodes': [
                  {'index': 0, 'id': 'ep1', 'title': '第1集'},
                  {'index': 1, 'id': 'ep2', 'title': '第2集'},
                ],
              },
            ],
          });
        }
        if (req.url.path == '/api/v1/play') {
          final body = jsonDecode(req.body) as Map<String, dynamic>;
          final epIdx = (body['episodeIndex'] as num?)?.toInt() ?? 0;
          playedEpisodes.add(epIdx);
          return jsonResp({
            'sessionId': 'sess-ep-$epIdx',
            'source': 'hongguo',
            'id': 'hg1',
            'title': '霸总短剧 第${epIdx + 1}集',
            'isVertical': true,
            'currentEpisodeIndex': epIdx,
            'streamUrl': '/media/s/ep$epIdx/stream.mp4',
          });
        }
        return jsonResp({'ok': true});
      });

      final service = MyDouyinService(httpClient: client);
      service.configureForTest(
        const MyDouyinServerConfig(
          baseUrl: 'http://127.0.0.1:9999',
          authMode: MyDouyinAuthMode.bearer,
          secret: 'tok',
        ),
      );

      await tester.pumpWidget(
        MaterialApp(
          home: MyDouyinPlayerScreen(
            appState: AppState(),
            service: service,
            testSkipPlayerInit: true,
            testCompletedStream: completedCtrl.stream,
            card: const MyDouyinMediaCard(
              source: 'hongguo',
              id: 'hg1',
              title: '霸总短剧',
              isVertical: true,
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(playedEpisodes, [0]);
      expect(find.text('霸总短剧 第1集'), findsOneWidget);

      // Fire completion event -> should show auto-play notice then automatically load episode 2.
      completedCtrl.add(true);
      await tester.pump(const Duration(milliseconds: 20));
      await tester.pump(const Duration(milliseconds: 20));
      expect(find.text('即将自动播放下一集：第2集'), findsOneWidget);

      await tester.pump(const Duration(milliseconds: 600));
      await tester.pump(const Duration(milliseconds: 50));
      expect(playedEpisodes, [0, 1]);
      expect(find.text('霸总短剧 第2集'), findsOneWidget);
    });

    testWidgets('phone landscape (844x390) renders immersive player and compact header without overflow',
        (tester) async {
      await tester.binding.setSurfaceSize(const Size(844, 390));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final client = MockClient((req) async {
        if (req.url.path == '/api/v1/modes') {
          return jsonResp({
            'modes': [
              {'id': 'douyin', 'label': '抖音'},
            ],
          });
        }
        if (req.url.path.contains('/channels')) {
          return jsonResp({
            'channels': [
              {'id': 'recommend', 'label': '推荐'},
            ],
          });
        }
        if (req.url.path.contains('/feed')) {
          return jsonResp({'items': [], 'hasMore': false});
        }
        if (req.url.path.contains('/detail')) {
          return jsonResp({
            'card': {'source': 'douyin', 'id': 'd1', 'title': '横屏适配测试', 'isVertical': true},
            'routes': [
              {
                'id': 'r1',
                'name': '默认',
                'episodes': [
                  {'index': 0, 'id': 'e1', 'title': '第1集'},
                ],
              },
            ],
          });
        }
        if (req.url.path == '/api/v1/play') {
          return jsonResp({
            'sessionId': 'sess-land',
            'source': 'douyin',
            'id': 'd1',
            'title': '横屏适配测试',
            'author': '创作者',
            'isVertical': true,
            'durationSec': 60,
            'streamUrl': '/media/s/land/stream.mp4',
            'actions': {
              'canLike': true,
              'canFollow': true,
              'likeCount': 123,
              'commentCount': 45,
              'favoriteCount': 67,
              'shareCount': 8,
            },
          });
        }
        return jsonResp({'ok': true});
      });

      final service = MyDouyinService(httpClient: client);
      service.configureForTest(
        const MyDouyinServerConfig(
          baseUrl: 'http://127.0.0.1:9999',
          authMode: MyDouyinAuthMode.bearer,
          secret: 'tok',
        ),
      );

      // 1. Immersive player fits cleanly in 844x390 without overflow.
      await tester.pumpWidget(
        MaterialApp(
          home: MyDouyinPlayerScreen(
            appState: AppState(),
            service: service,
            testSkipPlayerInit: true,
            card: const MyDouyinMediaCard(
              source: 'douyin',
              id: 'd1',
              title: '横屏适配测试',
              isVertical: true,
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(tester.takeException(), isNull);
      expect(find.text('123'), findsOneWidget);
      expect(find.byKey(const ValueKey('immersive_status_pill')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('toggle_system_status_btn')));
      await tester.pump();
      expect(find.byKey(const ValueKey('immersive_status_pill')), findsNothing);
      await tester.tap(find.byKey(const ValueKey('toggle_system_status_btn')));
      await tester.pump();
      expect(find.byKey(const ValueKey('immersive_status_pill')), findsOneWidget);

      // 2. MyDouyinScreen uses compact overflow menu on short landscape screen.
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: MyDouyinScreen(
              appState: AppState(),
              service: service,
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(tester.takeException(), isNull);
      expect(find.byIcon(Icons.more_vert_rounded), findsOneWidget);
    });

    testWidgets(
        'immersive player provides seek, volume, speed, and auto-next controls without overflow',
        (tester) async {
      GlobalVideoVolumeController.instance.resetForTest(volume: 100.0);
      addTearDown(
        () => GlobalVideoVolumeController.instance.resetForTest(volume: 100.0),
      );

      final client = MockClient((req) async {
        if (req.url.path.contains('/detail')) {
          return jsonResp({
            'card': {
              'source': 'hongguo',
              'id': 'hg-ctrl',
              'title': '控制条测试',
              'isVertical': true,
            },
            'routes': [
              {
                'id': 'r1',
                'name': '默认',
                'episodes': [
                  {'index': 0, 'id': 'e1', 'title': '第1集'},
                  {'index': 1, 'id': 'e2', 'title': '第2集'},
                ],
              },
            ],
          });
        }
        if (req.url.path == '/api/v1/play') {
          return jsonResp({
            'sessionId': 'sess-ctrl',
            'source': 'hongguo',
            'id': 'hg-ctrl',
            'title': '控制条测试 第1集',
            'author': '主播',
            'isVertical': true,
            'durationSec': 180,
            'streamUrl': '/media/s/ctrl/stream.mp4',
          });
        }
        return jsonResp({'ok': true});
      });

      final service = MyDouyinService(httpClient: client);
      service.configureForTest(
        const MyDouyinServerConfig(
          baseUrl: 'http://127.0.0.1:9999',
          authMode: MyDouyinAuthMode.bearer,
          secret: 'tok',
        ),
      );

      await tester.pumpWidget(
        MaterialApp(
          home: MyDouyinPlayerScreen(
            appState: AppState(),
            service: service,
            testSkipPlayerInit: true,
            card: const MyDouyinMediaCard(
              source: 'hongguo',
              id: 'hg-ctrl',
              title: '控制条测试',
              isVertical: true,
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(tester.takeException(), isNull);

      expect(find.byKey(const ValueKey('immersive_play_pause_btn')), findsOneWidget);
      expect(find.byKey(const ValueKey('immersive_rewind_btn')), findsOneWidget);
      expect(find.byKey(const ValueKey('immersive_forward_btn')), findsOneWidget);
      expect(find.byKey(const ValueKey('immersive_seek_menu_btn')), findsOneWidget);
      expect(find.byKey(const ValueKey('immersive_volume_btn')), findsOneWidget);
      expect(find.byKey(const ValueKey('immersive_speed_btn')), findsOneWidget);
      expect(find.byKey(const ValueKey('immersive_autonext_btn')), findsOneWidget);

      // Quick +10s seek.
      await tester.tap(find.byKey(const ValueKey('immersive_forward_btn')));
      await tester.pump();
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('immersive_seek_osd')),
          matching: find.text('+10s'),
        ),
        findsOneWidget,
      );

      // Open seek preset sheet and pick +30s.
      await tester.tap(find.byKey(const ValueKey('immersive_seek_menu_btn')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('seek_preset_30')));
      await tester.pumpAndSettle();
      expect(find.text('+40s'), findsOneWidget);

      // Open volume sheet, set 50%, then mute.
      await tester.tap(find.byKey(const ValueKey('immersive_volume_btn')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('volume_preset_50')));
      await tester.pump();
      expect(GlobalVideoVolumeController.instance.effectiveVolume, 50.0);
      await tester.tap(find.byKey(const ValueKey('volume_mute_toggle_btn')));
      await tester.pump();
      expect(GlobalVideoVolumeController.instance.isMuted, isTrue);
      await tester.tap(find.byIcon(Icons.close_rounded));
      await tester.pumpAndSettle();
      expect(find.text('静音'), findsOneWidget);

      // Open speed sheet and pick 2.0x.
      await tester.tap(find.byKey(const ValueKey('immersive_speed_btn')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('speed_preset_2_0')));
      await tester.pumpAndSettle();
      expect(find.text('2.0x'), findsOneWidget);

      // Toggle auto-next pill.
      await tester.tap(find.byKey(const ValueKey('immersive_autonext_btn')));
      await tester.pump();
      expect(find.text('连播:关'), findsOneWidget);

      await tester.pump(const Duration(milliseconds: 1400));
    });
  });
}
