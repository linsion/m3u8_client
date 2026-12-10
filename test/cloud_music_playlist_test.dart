import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:m3u8_client/models/models.dart';
import 'package:m3u8_client/services/open_music_sources_service.dart';
import 'package:m3u8_client/state/app_state.dart';
import 'package:m3u8_client/ui/widgets/cloud_music_player.dart';
import 'package:shared_preferences/shared_preferences.dart';

FileEntry _track(String name) => FileEntry(
  name: '$name.mp3',
  path: '/$name.mp3',
  size: 1024,
  modTime: '',
  isDir: false,
  isMp4: false,
  ext: '.mp3',
);

void main() {
  testWidgets('mobile playlists support search and independent empty lists', (
    tester,
  ) async {
    final tracks = [_track('Blue Sky'), _track('Artist - Evening Walk')];
    SharedPreferences.setMockInitialValues({
      'm3u8_default_music_queue_v1': jsonEncode(
        tracks.map((track) => track.toJson()).toList(),
      ),
    });

    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 640);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetViewInsets);

    final controller = CloudMusicController();
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(),
        home: Scaffold(
          body: CloudMusicHallBody(
            controller: controller,
            isStandalonePage: true,
          ),
        ),
        builder:
            (context, child) => MediaQuery(
              data: MediaQuery.of(
                context,
              ).copyWith(textScaler: const TextScaler.linear(1.25)),
              child: child!,
            ),
      ),
    );
    await tester.pumpAndSettle();
    expect(controller.queue.map((track) => track.name), [
      'Blue Sky.mp3',
      'Artist - Evening Walk.mp3',
    ]);

    await tester.tap(find.text('播放列表'));
    await tester.pumpAndSettle();
    expect(find.text('Blue Sky'), findsWidgets);
    expect(find.text('Evening Walk'), findsOneWidget);
    expect(find.text('02'), findsOneWidget);
    expect(find.text('MP3'), findsNWidgets(2));
    expect(
      find.text('Artist · 流光服务端 · ${tracks.last.formattedSize}'),
      findsOneWidget,
    );

    tester.view.viewInsets = const FakeViewPadding(bottom: 285);
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'evening');
    await tester.pumpAndSettle();
    expect(find.text('Evening Walk'), findsOneWidget);
    expect(find.text('Blue Sky'), findsNothing);

    tester.view.resetViewInsets();
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('清除搜索'));
    await tester.pumpAndSettle();
    expect(find.text('Blue Sky'), findsWidgets);

    await tester.tap(find.text('列表管理'));
    await tester.pumpAndSettle();
    expect(find.byType(BottomSheet), findsOneWidget);
    await tester.tap(find.text('新建列表'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextFormField), '  通勤音乐  ');
    await tester.tap(find.text('创建'));
    await tester.pumpAndSettle();

    final created = controller.activePlaylist!;
    expect(created.name, '通勤音乐');
    expect(controller.queue, isEmpty);
    expect(controller.currentTrack, isNull);
    expect(find.text('此列表还没有歌曲'), findsOneWidget);
    expect(find.text('添加音乐'), findsOneWidget);
    expect(controller.savedPlaylists.first.tracks.map((track) => track.name), [
      'Blue Sky.mp3',
      'Artist - Evening Walk.mp3',
    ]);

    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('m3u8_active_music_playlist_id_v1'), created.id);
    final saved =
        jsonDecode(prefs.getString('m3u8_saved_music_playlists_v1')!) as List;
    expect(saved.last['tracks'], isEmpty);

    await controller.switchAndPlayPlaylist('default_playlist', autoPlay: false);
    await tester.pumpAndSettle();
    expect(controller.queue, hasLength(2));

    await tester.tap(find.byTooltip('从队列移除').last);
    await tester.pumpAndSettle();
    expect(controller.queue.single.name, 'Blue Sky.mp3');

    await controller.switchAndPlayPlaylist(created.id);
    await controller.refreshAvailableMounts();
    await tester.pumpAndSettle();
    expect(controller.activePlaylistId, created.id);
    expect(controller.queue, isEmpty);
    expect(controller.savedPlaylists.first.tracks.single.name, 'Blue Sky.mp3');

    // Verify saved playlist playback after long background inactivity
    var resolveCount = 0;
    CloudMusicController(
      endpointResolver: (entry) async {
        resolveCount++;
        return (
          url: 'file:///tmp/test_${resolveCount}_${entry.name}',
          headers: const <String, String>{},
          subtitle: '测试音源 #$resolveCount',
        );
      },
    );

    await controller.switchAndPlayPlaylist('default_playlist', autoPlay: false);
    await tester.pumpAndSettle();
    expect(controller.queue.single.name, 'Blue Sky.mp3');

    controller.didChangeAppLifecycleState(AppLifecycleState.paused);
    controller.markResumedFromBackground(
      backgroundDuration: const Duration(minutes: 30),
    );
    expect(controller.needsFreshOpenAfterBackground, isTrue);

    // 1. Tapping the already-active saved playlist in 列表管理 after background resume must trigger playback
    final beforeTapCount = resolveCount;
    await tester.tap(find.text('列表管理'));
    await tester.pumpAndSettle();
    await tester.tap(
      find.descendant(
        of: find.byType(BottomSheet),
        matching: find.text('默认播放列表'),
      ),
    );
    await tester.pump(const Duration(milliseconds: 200));
    expect(resolveCount, greaterThan(beforeTapCount));
    expect(controller.activeStreamUrl, contains('Blue Sky.mp3'));

    // 2. Simulate another long background period, then tap the current track in the saved playlist queue
    final beforeQueueTapCount = resolveCount;
    final previousStreamUrl = controller.activeStreamUrl;
    controller.markResumedFromBackground(
      backgroundDuration: const Duration(minutes: 45),
    );
    expect(controller.needsFreshOpenAfterBackground, isTrue);

    await controller.playQueueIndex(0);
    await tester.pump(const Duration(milliseconds: 200));
    expect(resolveCount, greaterThan(beforeQueueTapCount));
    expect(controller.needsFreshOpenAfterBackground, isFalse);
    expect(controller.activeStreamUrl, isNotEmpty);
    expect(controller.activeStreamUrl, isNot(previousStreamUrl));

    await controller.stopAndClose();
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'Music module searches specified directory by artist or keywords to create playlist and AI categorizes directory tracks into playlists with configured AI API key',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      final appState = AppState();
      addTearDown(appState.dispose);

      // 1. Verify setting and persisting AI API Key in AppState (as used by SettingsScreen)
      await appState.saveAiConfig(
        provider: 'deepseek',
        apiKey: 'sk-test-music-ai-key-123456',
        baseUrl: 'https://api.deepseek.com/v1',
        model: 'deepseek-chat',
      );
      expect(appState.hasAiApiKey, isTrue);
      expect(appState.aiApiKey, 'sk-test-music-ai-key-123456');
      expect(appState.effectiveAiProvider, 'deepseek');
      expect(appState.effectiveAiModel, 'deepseek-chat');

      final prefs = await SharedPreferences.getInstance();
      expect(
        prefs.getString('m3u8_ai_api_key_v1'),
        'sk-test-music-ai-key-123456',
      );

      // 2. Set up fake directory tree for a specified music directory (/华语精选)
      final controller = CloudMusicController(appState: appState);
      controller.customDirectoryLister = (mount, path) async {
        if (path == '/华语精选') {
          return const [
            FileEntry(
              name: '周杰伦',
              path: '/华语精选/周杰伦',
              size: 0,
              modTime: '',
              isDir: true,
              isMp4: false,
              ext: '',
            ),
            FileEntry(
              name: '陈奕迅 - 富士山下 (粤语经典).flac',
              path: '/华语精选/陈奕迅 - 富士山下 (粤语经典).flac',
              size: 32000000,
              modTime: '',
              isDir: false,
              isMp4: false,
              ext: '.flac',
            ),
            FileEntry(
              name: '陈奕迅 - 浮夸 (粤语Live).flac',
              path: '/华语精选/陈奕迅 - 浮夸 (粤语Live).flac',
              size: 35000000,
              modTime: '',
              isDir: false,
              isMp4: false,
              ext: '.flac',
            ),
            FileEntry(
              name: 'Beyond - 海阔天空 (粤语摇滚).flac',
              path: '/华语精选/Beyond - 海阔天空 (粤语摇滚).flac',
              size: 38000000,
              modTime: '',
              isDir: false,
              isMp4: false,
              ext: '.flac',
            ),
          ];
        }
        if (path == '/华语精选/周杰伦') {
          return const [
            FileEntry(
              name: '01. 七里香.flac',
              path: '/华语精选/周杰伦/01. 七里香.flac',
              size: 29000000,
              modTime: '',
              isDir: false,
              isMp4: false,
              ext: '.flac',
            ),
            FileEntry(
              name: '02. 夜曲.flac',
              path: '/华语精选/周杰伦/02. 夜曲.flac',
              size: 27000000,
              modTime: '',
              isDir: false,
              isMp4: false,
              ext: '.flac',
            ),
          ];
        }
        return const [];
      };
      addTearDown(() {
        controller.customDirectoryLister = null;
        controller.customAiCompletionHandler = null;
      });

      const targetDir = SavedMusicFolderItem(
        mountId: 'builtin_server',
        mountName: '流光服务端',
        sourceKind: StorageSourceKind.server,
        path: '/华语精选',
        title: '华语精选',
      );

      // 3. Test searching the specified directory by artist name ('周杰伦') and creating a new playlist
      final jayPlaylist = await controller.searchSourcesAndCreatePlaylist(
        sources: const [targetDir],
        query: '周杰伦',
        playlistName: '周杰伦专场',
        autoPlay: false,
      );
      expect(jayPlaylist, isNotNull);
      expect(jayPlaylist!.name, '周杰伦专场');
      expect(jayPlaylist.tracks.map((t) => t.name).toList(), [
        '01. 七里香.flac',
        '02. 夜曲.flac',
      ]);
      expect(controller.activePlaylistId, jayPlaylist.id);

      // 4. Test searching the specified directory by keyword ('粤语') via CloudMusicSmartPlaylistDialog UI
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1280, 900);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(),
          home: Scaffold(
            body: CloudMusicSmartPlaylistDialog(
              controller: controller,
              initialSources: const [targetDir],
              initialTab: 0,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.enterText(
        find.widgetWithText(TextField, '输入指定人名 (歌手) 或关键词'),
        '粤语',
      );
      await tester.pump();
      await tester.tap(find.text('在指定目录中查找歌曲'));
      await tester.pumpAndSettle();

      // Should find the 3 Cantonese songs in /华语精选
      expect(find.textContaining('共找到 3 首匹配歌曲'), findsOneWidget);
      expect(find.text('富士山下 (粤语经典)'), findsOneWidget);
      expect(find.text('浮夸 (粤语Live)'), findsOneWidget);
      expect(find.text('海阔天空 (粤语摇滚)'), findsOneWidget);

      await tester.tap(find.text('新建播放列表 (3 首)'));
      await tester.pumpAndSettle();

      expect(controller.activePlaylistName, '粤语');
      expect(controller.queue.length, 3);

      // 5. Test AI analysis on the specified directory to automatically categorize and generate playlists
      String capturedAiPrompt = '';
      controller.customAiCompletionHandler = (prompt) async {
        capturedAiPrompt = prompt;
        return '''
```json
{
  "playlists": [
    {
      "name": "AI · 粤语经典金曲",
      "description": "陈奕迅与Beyond粤语代表作",
      "track_ids": [0, 1, 2]
    },
    {
      "name": "AI · 周杰伦华语流行",
      "description": "周杰伦经典主打歌",
      "track_ids": [3, 4]
    }
  ]
}
```
''';
      };

      final aiCreated = await controller.analyzeSourcesAndCreatePlaylistsWithAi(
        sources: const [targetDir],
        dimension: 'genre',
        customInstruction: '按粤语经典与周杰伦华语流行分类',
      );
      expect(capturedAiPrompt, contains('按粤语经典与周杰伦华语流行分类'));
      expect(aiCreated.length, 2);
      expect(aiCreated[0].name, 'AI · 粤语经典金曲');
      expect(aiCreated[0].tracks.length, 3);
      expect(aiCreated[1].name, 'AI · 周杰伦华语流行');
      expect(aiCreated[1].tracks.length, 2);
    },
  );

  testWidgets(
    'Mobile (375x812) CloudMusicSmartPlaylistDialog renders both Keyword and AI tabs without layout overflow',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      final appState = AppState();
      addTearDown(appState.dispose);

      await appState.saveAiConfig(
        provider: 'deepseek',
        apiKey: 'sk-mobile-test-key',
        baseUrl: 'https://api.deepseek.com/v1',
        model: 'deepseek-chat',
      );

      final controller = CloudMusicController(appState: appState);
      controller.customDirectoryLister = (mount, path) async {
        return const [
          FileEntry(
            name: '陈奕迅 - 富士山下.flac',
            path: '/华语精选/陈奕迅 - 富士山下.flac',
            size: 32000000,
            modTime: '',
            isDir: false,
            isMp4: false,
            ext: '.flac',
          ),
          FileEntry(
            name: '周杰伦 - 七里香.flac',
            path: '/华语精选/周杰伦 - 七里香.flac',
            size: 29000000,
            modTime: '',
            isDir: false,
            isMp4: false,
            ext: '.flac',
          ),
        ];
      };
      controller.customAiCompletionHandler = (prompt) async {
        return '''
{
  "playlists": [
    {
      "name": "AI · 华语金曲精选",
      "description": "陈奕迅与周杰伦代表作",
      "track_ids": [0, 1]
    }
  ]
}
''';
      };
      addTearDown(() {
        controller.customDirectoryLister = null;
        controller.customAiCompletionHandler = null;
      });

      const targetDir = SavedMusicFolderItem(
        mountId: 'builtin_server',
        mountName: '流光服务端',
        sourceKind: StorageSourceKind.server,
        path: '/华语精选',
        title: '华语精选',
      );

      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(375, 812);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(),
          home: Scaffold(
            body: CloudMusicSmartPlaylistDialog(
              controller: controller,
              initialSources: const [targetDir],
              initialTab: 1,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      // Toggle inline AI API Key configuration panel on mobile screen
      await tester.tap(find.text('配置 Key'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      // Run AI preview analysis on mobile screen
      await tester.tap(find.text('AI 分析目录并预览分类'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('AI · 华语金曲精选'), findsOneWidget);

      // Switch to Tab 0 (搜人名/关键词建表) on mobile screen
      await tester.tap(find.text('搜人名/关键词建表'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'CloudMusicQuickSearchDialog uses fast native index search without crawling unrelated folders and supports instant play & playlist creation on Desktop and Mobile',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      final appState = AppState();
      addTearDown(appState.dispose);

      final controller = CloudMusicController(
        appState: appState,
        endpointResolver:
            (entry) async => (
              url: 'file:///tmp/${entry.name}',
              headers: const <String, String>{},
              subtitle: '115 网盘直连',
            ),
      );
      await controller.stopAndClose();

      final crawledFolders = <String>[];
      final nativeSearchCalls = <String>[];

      controller.customDirectoryLister = (mount, path) async {
        crawledFolders.add(path);
        if (path == '/音乐库/周杰伦') {
          return const [
            FileEntry(
              name: '01. 夜曲.flac',
              path: '/音乐库/周杰伦/01. 夜曲.flac',
              size: 28000000,
              modTime: '',
              isDir: false,
              isMp4: false,
              ext: '.flac',
              mountId: 'builtin_server',
              sourceKind: StorageSourceKind.server,
            ),
          ];
        }
        return const [
          FileEntry(
            name: '无关文件夹A',
            path: '/音乐库/无关文件夹A',
            size: 0,
            modTime: '',
            isDir: true,
            isMp4: false,
            ext: '',
          ),
        ];
      };

      controller.customMountSearcher = (mount, path, keyword) async {
        nativeSearchCalls.add('${mount.id}:$path:$keyword');
        if (keyword == '周杰伦') {
          return const [
            FileEntry(
              name: '周杰伦 - 晴天.flac',
              path: '/音乐库/单曲/周杰伦 - 晴天.flac',
              size: 31000000,
              modTime: '',
              isDir: false,
              isMp4: false,
              ext: '.flac',
              mountId: 'builtin_server',
              sourceKind: StorageSourceKind.server,
            ),
            FileEntry(
              name: '周杰伦',
              path: '/音乐库/周杰伦',
              size: 0,
              modTime: '',
              isDir: true,
              isMp4: false,
              ext: '',
              mountId: 'builtin_server',
              sourceKind: StorageSourceKind.server,
            ),
          ];
        }
        return const [];
      };

      addTearDown(() {
        controller.customDirectoryLister = null;
        controller.customMountSearcher = null;
        controller.customEndpointResolver = null;
      });

      const rootSource = SavedMusicFolderItem(
        mountId: 'builtin_server',
        mountName: '流光服务端',
        sourceKind: StorageSourceKind.server,
        path: '/音乐库',
        title: '音乐库',
      );

      // 1. Direct fastSearchMusicTracks call must use native search + expand only matched folder (/音乐库/周杰伦), never crawling /音乐库 root!
      final hits = await controller.fastSearchMusicTracks(
        query: '周杰伦',
        sources: const [rootSource],
      );
      expect(nativeSearchCalls, ['builtin_server:/音乐库:周杰伦']);
      expect(crawledFolders, ['/音乐库/周杰伦']);
      expect(hits.map((t) => t.name).toList(), [
        '周杰伦 - 晴天.flac',
        '01. 夜曲.flac',
      ]);

      // 2. Test Desktop Music Hall -> Quick Search button -> live search -> instant play & save playlist
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1280, 900);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(),
          home: Scaffold(
            body: CloudMusicHallBody(
              controller: controller,
              isStandalonePage: true,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('快速搜歌'));
      await tester.pumpAndSettle();
      expect(find.byType(CloudMusicQuickSearchDialog), findsOneWidget);

      await tester.tap(
        find.descendant(
          of: find.byType(CloudMusicQuickSearchDialog),
          matching: find.text('流光服务端'),
        ),
      );
      await tester.pumpAndSettle();

      await tester.enterText(
        find.descendant(
          of: find.byType(CloudMusicQuickSearchDialog),
          matching: find.byType(TextField),
        ),
        '周杰伦',
      );
      await tester.tap(find.text('快速搜索'));
      await tester.pumpAndSettle();

      expect(find.textContaining('找到 2 首歌曲'), findsOneWidget);
      expect(find.text('晴天'), findsOneWidget);
      expect(find.text('夜曲'), findsOneWidget);

      // Tap song to audition/play immediately (use pump since vinyl turntable animation starts spinning!)
      await tester.tap(
        find.descendant(
          of: find.byType(CloudMusicQuickSearchDialog),
          matching: find.text('夜曲'),
        ),
      );
      await tester.pump(const Duration(milliseconds: 250));
      expect(controller.currentTrack?.name, '01. 夜曲.flac');

      // Save search results as playlist
      await tester.tap(find.text('存为歌单'));
      await tester.pump(const Duration(milliseconds: 350));
      expect(controller.activePlaylistName, '周杰伦');
      expect(controller.queue, hasLength(2));
      expect(tester.takeException(), isNull);

      await controller.stopAndClose();
      await tester.pumpAndSettle();

      // 3. Verify Mobile (375x812) Quick Search renders cleanly without overflow
      tester.view.physicalSize = const Size(375, 812);
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(),
          home: Scaffold(
            body: CloudMusicHallBody(
              controller: controller,
              isStandalonePage: true,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byTooltip('快速搜歌'));
      await tester.pumpAndSettle();
      expect(find.byType(CloudMusicQuickSearchDialog), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  test(
    'OpenMusicSourcesService resolves lossless FLAC, live radio, Archive.org, HearThis, OpenSubsonic, and M3U playlists',
    () async {
      SharedPreferences.setMockInitialValues({});
      final svc = OpenMusicSourcesService.instance;
      svc.resetForTesting();
      addTearDown(svc.resetForTesting);

      svc.customHttpGetText = (uri, {headers}) async {
        final host = uri.host;
        final path = uri.path;
        final q = uri.queryParameters;
        if (host == 'music-api.gdstudio.xyz') {
          if (q['types'] == 'search' && q['source'] == 'joox') {
            return jsonEncode([
              {
                'id': 'jx_99',
                'url_id': 'jx_99',
                'name': '七里香',
                'artist': ['周杰伦'],
                'album': '七里香',
                'pic_id': 'pic_jx_99',
                'lyric_id': 'lrc_jx_99',
              },
            ]);
          }
          if (q['types'] == 'url' && q['id'] == 'jx_99') {
            return jsonEncode({
              'url': 'https://cdn.example.com/lossless/jx_99.flac',
              'br': 999,
            });
          }
          if (q['types'] == 'pic' && q['id'] == 'pic_jx_99') {
            return jsonEncode({
              'url': 'https://cdn.example.com/covers/jx_99_500.jpg',
            });
          }
          if (q['types'] == 'lyric' && q['id'] == 'lrc_jx_99') {
            return jsonEncode({
              'lyric': '[00:01.00]窗外的麻雀 在电线杆上多嘴\n[00:05.50]你说这一句 很有夏天的感觉',
            });
          }
        }
        if (host.endsWith('radio-browser.info')) {
          return jsonEncode([
            {
              'stationuuid': 'rb-flac-1',
              'name': 'Radio Paradise Main Mix',
              'url_resolved': 'https://stream.radioparadise.com/flac',
              'codec': 'FLAC',
              'bitrate': 1411,
              'countrycode': 'US',
              'favicon': 'https://radioparadise.com/logo.png',
            },
          ]);
        }
        if (host == 'somafm.com') {
          return jsonEncode({
            'channels': [
              {
                'id': 'groovesalad',
                'title': 'Groove Salad',
                'description': 'Ambient chillout beats',
                'genre': 'ambient|electronica',
                'largeimage': 'https://somafm.com/img/groovesalad.jpg',
              },
            ],
          });
        }
        if (host == 'archive.org' && path == '/advancedsearch.php') {
          return jsonEncode({
            'response': {
              'docs': [
                {
                  'identifier': 'chopin_nocturnes_flac',
                  'title': 'Nocturne Op.9 No.2',
                  'creator': 'Frederic Chopin',
                  'format': ['Flac', 'VBR MP3'],
                },
              ],
            },
          });
        }
        if (host == 'archive.org' &&
            path == '/metadata/chopin_nocturnes_flac') {
          return jsonEncode({
            'files': [
              {'name': '01_nocturne_op9_no2.flac'},
              {'name': '01_nocturne_op9_no2.mp3'},
            ],
          });
        }
        if (host == 'api-v2.hearthis.at') {
          return jsonEncode([
            {
              'id': 'ht_101',
              'title': 'Midnight Synthwave',
              'stream_url': 'https://stream.hearthis.at/ht_101.mp3',
              'artwork_url': 'https://img.hearthis.at/ht_101.jpg',
              'genre': 'Synthwave',
              'user': {'username': 'NeonDJ'},
            },
          ]);
        }
        if (host == 'navidrome.example.com' && path == '/rest/search3.view') {
          expect(q['u'], 'alice');
          expect(q['t'], isNotEmpty);
          expect(q['s'], isNotEmpty);
          return jsonEncode({
            'subsonic-response': {
              'status': 'ok',
              'searchResult3': {
                'song': [
                  {
                    'id': 'sub_77',
                    'title': '渡口',
                    'artist': '蔡琴',
                    'album': '民歌蔡琴',
                    'suffix': 'flac',
                    'size': 32000000,
                    'coverArt': 'cov_77',
                  },
                ],
              },
            },
          });
        }
        if (host == 'open.example.com' && path == '/chill.m3u8') {
          return '#EXTM3U\n'
              '#EXTINF:-1 tvg-logo="https://open.example.com/c1.jpg",久石让 - Summer\n'
              'https://open.example.com/audio/summer.flac\n';
        }
        return '[]';
      };

      final appState = AppState();
      addTearDown(appState.dispose);
      final controller = CloudMusicController(appState: appState);
      controller.customEndpointResolver = null;
      await controller.stopAndClose();

      // 1. JOOX FLAC + Cover + LRC + CloudMusicController.resolveEntryEndpoint
      final jooxSrc = svc.sourceById('online_gd_joox')!;
      final jooxTracks = await svc.searchSource(source: jooxSrc, query: '周杰伦');
      expect(jooxTracks, hasLength(1));
      expect(jooxTracks.first.name, '周杰伦 - 七里香.flac');
      expect(OpenMusicSourcesService.isOnlineTrack(jooxTracks.first), isTrue);

      final resolvedJoox = await controller.resolveEntryEndpoint(
        jooxTracks.first,
      );
      expect(resolvedJoox.url, 'https://cdn.example.com/lossless/jx_99.flac');
      expect(resolvedJoox.subtitle, contains('FLAC 无损直连'));
      expect(
        await svc.resolveTrackCoverUrl(jooxTracks.first),
        'https://cdn.example.com/covers/jx_99_500.jpg',
      );
      expect(await svc.fetchTrackRawLrc(jooxTracks.first), contains('窗外的麻雀'));

      // 2. Radio Browser FLAC Live Station & SomaFM
      final rbTracks = await svc.browseCategory(
        source: svc.sourceById('online_radiobrowser')!,
        categoryId: 'flac',
      );
      expect(rbTracks, hasLength(1));
      expect(OpenMusicSourcesService.isLiveStreamTrack(rbTracks.first), isTrue);
      expect(
        rbTracks.first.rawDownloadUrl,
        'https://stream.radioparadise.com/flac',
      );

      final somaTracks = await svc.browseCategory(
        source: svc.sourceById('online_somafm')!,
        categoryId: 'ambient',
      );
      expect(somaTracks, hasLength(1));
      expect(
        somaTracks.first.rawDownloadUrl,
        'https://ice2.somafm.com/groovesalad-128-mp3',
      );

      // 3. Internet Archive lossless FLAC metadata resolution + HearThis
      final archiveTracks = await svc.searchSource(
        source: svc.sourceById('online_archive')!,
        query: 'chopin',
      );
      expect(archiveTracks, hasLength(1));
      final resolvedArchive = await controller.resolveEntryEndpoint(
        archiveTracks.first,
      );
      expect(
        resolvedArchive.url,
        'https://archive.org/download/chopin_nocturnes_flac/01_nocturne_op9_no2.flac',
      );

      final hearThisTracks = await svc.browseCategory(
        source: svc.sourceById('online_hearthis')!,
        categoryId: 'popular',
      );
      expect(hearThisTracks, hasLength(1));
      expect(hearThisTracks.first.name, 'NeonDJ - Midnight Synthwave.mp3');

      // 4. Custom OpenSubsonic (Navidrome) & Custom M3U Playlist
      final subsonicCfg = OpenMusicSourceConfig.fromJson({
        'id': 'online_custom_navidrome',
        'name': '我的 Navidrome',
        'protocol': 'opensubsonic',
        'base_url': 'https://navidrome.example.com',
        'username': 'alice',
        'password': 'secret',
      });
      await svc.addCustomSource(subsonicCfg);
      final subTracks = await svc.searchSource(
        source: subsonicCfg,
        query: '蔡琴',
      );
      expect(subTracks, hasLength(1));
      expect(subTracks.first.name, '蔡琴 - 渡口.flac');
      final subStream = await controller.resolveEntryEndpoint(subTracks.first);
      expect(
        subStream.url,
        contains('https://navidrome.example.com/rest/stream.view'),
      );
      expect(subStream.url, contains('id=sub_77'));

      final m3uCfg = OpenMusicSourceConfig.fromJson({
        'id': 'online_custom_m3u',
        'name': '纯音精选 M3U',
        'protocol': 'custom_m3u',
        'base_url': 'https://open.example.com/chill.m3u8',
      });
      await svc.addCustomSource(m3uCfg);
      final m3uTracks = await svc.browseCategory(
        source: m3uCfg,
        categoryId: 'all',
      );
      expect(m3uTracks, hasLength(1));
      expect(m3uTracks.first.name, '久石让 - Summer.flac');
      expect(
        m3uTracks.first.rawDownloadUrl,
        'https://open.example.com/audio/summer.flac',
      );
    },
  );

  testWidgets(
    'CloudOnlineMusicBrowserDialog opens from Desktop and compact Mobile without overflow and supports browsing, aggregated search, custom source addition, and saving playlists',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      final svc = OpenMusicSourcesService.instance;
      svc.resetForTesting();
      addTearDown(svc.resetForTesting);

      svc.customHttpGetText = (uri, {headers}) async {
        final q = uri.queryParameters;
        if (uri.host == 'music-api.gdstudio.xyz' && q['types'] == 'search') {
          final src = q['source'] ?? 'joox';
          final kw = q['name'] ?? '周杰伦';
          return jsonEncode([
            {
              'id': '${src}_1',
              'url_id': '${src}_1',
              'name': kw == '晴天' ? '晴天' : '稻香',
              'artist': ['周杰伦'],
              'album': '魔杰座',
              'pic_id': 'p1',
              'lyric_id': 'l1',
            },
          ]);
        }
        if (uri.host.endsWith('radio-browser.info')) {
          return jsonEncode([
            {
              'stationuuid': 'rb_1',
              'name': 'Jazz24 Seattle',
              'url_resolved': 'https://live.example.com/jazz24.mp3',
              'codec': 'MP3',
              'bitrate': 128,
              'countrycode': 'US',
            },
          ]);
        }
        if (uri.host == 'api-v2.hearthis.at') {
          return jsonEncode([
            {
              'id': 'ht_1',
              'title': '晴天 Lo-Fi Remix',
              'stream_url': 'https://stream.hearthis.at/lofi.mp3',
              'user': {'username': 'ChillProducer'},
            },
          ]);
        }
        if (uri.host == 'demo.example.com') {
          return jsonEncode([
            {
              'name': '天空之城',
              'artist': '久石让',
              'url': 'https://demo.example.com/laputa.flac',
            },
          ]);
        }
        return '[]';
      };

      final appState = AppState();
      addTearDown(appState.dispose);
      final controller = CloudMusicController(
        appState: appState,
        endpointResolver:
            (entry) async => (
              url: 'file:///tmp/${entry.name}',
              headers: const <String, String>{},
              subtitle: '在线测试直连',
            ),
      );
      addTearDown(() => controller.customEndpointResolver = null);
      await controller.stopAndClose();

      // 1. Desktop (1280x900): Open Online Music Browser from Music Hall
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1280, 900);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(),
          home: Scaffold(
            body: CloudMusicHallBody(
              controller: controller,
              isStandalonePage: true,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      await tester.tap(find.text('开源在线音源').first);
      await tester.pumpAndSettle();
      expect(find.byType(CloudOnlineMusicBrowserDialog), findsOneWidget);
      expect(find.text('稻香'), findsOneWidget);

      // Run aggregated search across all open sources
      await tester.enterText(
        find.descendant(
          of: find.byType(CloudOnlineMusicBrowserDialog),
          matching: find.byType(TextField),
        ),
        '晴天',
      );
      await tester.tap(find.text('聚合搜全部开源源'));
      await tester.pumpAndSettle();
      expect(find.text('晴天 Lo-Fi Remix'), findsOneWidget);
      expect(tester.takeException(), isNull);

      // Add a custom JSON/M3U open music source via dialog
      await tester.tap(find.text('添加自建音源'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('开源 M3U / JSON 歌单'));
      await tester.pumpAndSettle();
      final addFields = find.descendant(
        of: find.byType(AlertDialog).last,
        matching: find.byType(TextField),
      );
      await tester.enterText(addFields.at(0), '吉卜力无损单');
      await tester.enterText(
        addFields.at(1),
        'https://demo.example.com/list.json',
      );
      await tester.tap(find.text('添加并启用'));
      await tester.pumpAndSettle();
      expect(find.text('天空之城'), findsOneWidget);

      // Save online tracks as a local playlist
      await tester.tap(find.text('存为本地歌单'));
      await tester.pump(const Duration(milliseconds: 350));
      expect(controller.activePlaylistName, contains('吉卜力无损单'));
      expect(controller.queue.first.name, '久石让 - 天空之城.flac');
      expect(tester.takeException(), isNull);

      await controller.stopAndClose();
      await tester.pumpAndSettle();

      // 2. Ultra-compact Mobile (320x640 @ 1.25x text scale): zero overflow!
      tester.view.physicalSize = const Size(320, 640);
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(),
          builder:
              (context, child) => MediaQuery(
                data: MediaQuery.of(
                  context,
                ).copyWith(textScaler: const TextScaler.linear(1.25)),
                child: child!,
              ),
          home: Scaffold(
            body: CloudMusicHallBody(
              controller: controller,
              isStandalonePage: true,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      await tester.tap(find.byTooltip('开源在线音源'));
      await tester.pumpAndSettle();
      expect(find.byType(CloudOnlineMusicBrowserDialog), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'CloudMusicQuickSearchDialog streams fast partial results immediately without blocking on slow mounts, ignores uncommitted IME Pinyin composition, and supports instant stop',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      final appState = AppState();
      addTearDown(appState.dispose);
      final controller = CloudMusicController(appState: appState);
      controller.invalidateMusicSearchCache();
      await controller.stopAndClose();

      final slowMountCompleter = Completer<List<FileEntry>>();
      final searchedKeywords = <String>[];

      controller.customMountSearcher = (mount, path, keyword) async {
        searchedKeywords.add('${mount.id}:$keyword');
        if (mount.id == 'fast_mount') {
          return const [
            FileEntry(
              name: '陈奕迅 - 富士山下.flac',
              path: '/fast/陈奕迅 - 富士山下.flac',
              size: 29000000,
              modTime: '',
              isDir: false,
              isMp4: false,
              ext: '.flac',
              mountId: 'fast_mount',
              sourceKind: StorageSourceKind.server,
            ),
          ];
        }
        return await slowMountCompleter.future;
      };
      addTearDown(() {
        controller.customMountSearcher = null;
        if (!slowMountCompleter.isCompleted) {
          slowMountCompleter.complete(const []);
        }
      });

      const sources = [
        SavedMusicFolderItem(
          mountId: 'fast_mount',
          mountName: '高速115源',
          sourceKind: StorageSourceKind.server,
          path: '/fast',
          title: '高速目录',
        ),
        SavedMusicFolderItem(
          mountId: 'slow_mount',
          mountName: '慢速远程源',
          sourceKind: StorageSourceKind.server,
          path: '/slow',
          title: '慢速目录',
        ),
      ];

      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1280, 900);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(),
          home: Scaffold(
            body: CloudMusicQuickSearchDialog(
              controller: controller,
              initialSources: sources,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 1. Uncommitted Pinyin IME composition (`chen` still underlined) must NOT trigger network search
      final textField = tester.widget<TextField>(find.byType(TextField));
      textField.controller!.value = const TextEditingValue(
        text: 'chen',
        selection: TextSelection.collapsed(offset: 4),
        composing: TextRange(start: 0, end: 4),
      );
      textField.onChanged?.call('chen');
      await tester.pump(const Duration(milliseconds: 500));
      expect(searchedKeywords, isEmpty);

      // 2. Commit '富士山下' and tap 快速搜索: fast_mount result appears IMMEDIATELY even while slow_mount is still pending!
      await tester.enterText(find.byType(TextField), '富士山下');
      await tester.tap(find.text('快速搜索'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(
        find.descendant(of: find.byType(ListView), matching: find.text('富士山下')),
        findsOneWidget,
      );
      expect(find.textContaining('已秒出 1 首歌曲'), findsOneWidget);
      expect(find.text('停止'), findsOneWidget);

      // 3. Tapping 停止 immediately halts the active search indicator while keeping found tracks playable
      await tester.tap(find.text('停止'));
      await tester.pump();
      expect(find.text('停止'), findsNothing);
      expect(
        find.descendant(of: find.byType(ListView), matching: find.text('富士山下')),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'CloudMusicSmartPlaylistDialog (目录搜歌建表) streams fast partial results without blocking on slow sources, shows 115 fast indicator, and supports instant stop',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      final appState = AppState();
      addTearDown(appState.dispose);
      final controller = CloudMusicController(appState: appState);
      controller.invalidateMusicSearchCache();
      await controller.stopAndClose();

      final slowSourceCompleter = Completer<List<FileEntry>>();
      controller.customMountSearcher = (mount, path, keyword) async {
        if (mount.id == 'builtin_115') {
          return const [
            FileEntry(
              name: '周杰伦 - 夜曲.flac',
              path: '8801',
              size: 31000000,
              modTime: '',
              isDir: false,
              isMp4: false,
              ext: '.flac',
              mountId: 'builtin_115',
              sourceKind: StorageSourceKind.cloud115,
              cid115: '800',
              fid115: '8801',
              pickcode115: 'pc_yequ',
            ),
          ];
        }
        return await slowSourceCompleter.future;
      };
      addTearDown(() {
        controller.customMountSearcher = null;
        if (!slowSourceCompleter.isCompleted) {
          slowSourceCompleter.complete(const []);
        }
      });

      const sources = [
        SavedMusicFolderItem(
          mountId: 'builtin_115',
          mountName: '115 网盘直连',
          sourceKind: StorageSourceKind.cloud115,
          path: '800',
          title: '115无损曲库',
        ),
        SavedMusicFolderItem(
          mountId: 'slow_nas',
          mountName: '慢速NAS',
          sourceKind: StorageSourceKind.server,
          path: '/nas_slow',
          title: '慢速目录',
        ),
      ];

      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1280, 900);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(),
          home: Scaffold(
            body: CloudMusicSmartPlaylistDialog(
              controller: controller,
              initialSources: sources,
              initialTab: 0,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Verify 115 fast API indicator badge and quick-toggle chip are rendered
      expect(find.text('⚡ 115快速接口已启用'), findsOneWidget);
      expect(find.text('⚡ 115 全盘秒搜'), findsOneWidget);

      await tester.enterText(
        find.widgetWithText(TextField, '输入指定人名 (歌手) 或关键词'),
        '周杰伦',
      );
      await tester.pump();
      await tester.tap(find.text('在指定目录中查找歌曲'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      // 115 result appears immediately in the list even while slow_nas is still pending!
      expect(find.text('夜曲'), findsOneWidget);
      expect(find.textContaining('已秒出 1 首歌曲'), findsOneWidget);
      expect(find.text('停止'), findsOneWidget);

      // Tap 停止 and immediately create playlist from the 115 result
      await tester.tap(find.text('停止'));
      await tester.pump();
      expect(find.text('新建播放列表 (1 首)'), findsOneWidget);

      await tester.tap(find.text('新建播放列表 (1 首)'));
      await tester.pumpAndSettle();

      expect(controller.activePlaylistName, '周杰伦');
      expect(controller.queue.single.pickcode115, 'pc_yequ');
      expect(tester.takeException(), isNull);
    },
  );

  test(
    'JOOX lossless source recovers seamlessly when GDStudio is blocked (403) using JOOX official charts/singer API + 2000k FLAC direct stream, LRC, and HD covers',
    () async {
      SharedPreferences.setMockInitialValues({});
      final svc = OpenMusicSourcesService.instance;
      svc.resetForTesting();
      addTearDown(svc.resetForTesting);

      svc.customHttpGetText = (uri, {headers}) async {
        final host = uri.host;
        final path = uri.path;
        final q = uri.queryParameters;

        // Simulate GDStudio blocked by Cloudflare 403
        if (host == 'music-api.gdstudio.xyz') {
          throw HttpException('HTTP 403', uri: uri);
        }

        // Official JOOX HK Toplist API (`api.joox.com`)
        if (host == 'api.joox.com' &&
            path == '/web-fcgi-bin/web_toplist_detail') {
          return jsonEncode({
            'code': 0,
            'listName': '粵語熱播榜',
            'songlist': [
              {
                'songid': 'joox_hk_01',
                'name': '富士山下',
                'artist': '陈奕迅',
                'albumname': 'What\'s Going On',
                'albumurl': 'https://image.joox.com/JOOXcover/0/fuji/1000',
                'kbps_map': '{"320":9800000,"flac":45200000}',
              },
            ],
          });
        }

        // Official JOOX Singer Search + Singer Song List + Base64 LRC
        if (host == 'api.joox.com' && path == '/web-fcgi-bin/web_search') {
          return jsonEncode({'code': -2, 'dinfo1': '4558', 'direct': 1});
        }
        if (host == 'api.joox.com' &&
            path == '/web-fcgi-bin/web_album_singer') {
          return jsonEncode({
            'code': 0,
            'songlist': [
              {
                'songid': 'joox_jay_01',
                'songname': base64Encode(utf8.encode('告白气球')),
                'singername': base64Encode(utf8.encode('周杰伦')),
                'albumname': base64Encode(utf8.encode('周杰伦的床边故事')),
                'albummid': 'https://image.joox.com/JOOXcover/0/bedtime/1000',
              },
            ],
          });
        }
        if (host == 'api.joox.com' && path == '/web-fcgi-bin/web_lyric') {
          final b64Lrc = base64Encode(
            utf8.encode('[00:00.00]告白气球 - 周杰伦\n[00:23.59]塞纳河畔 左岸的咖啡'),
          );
          return 'MusicJsonCallback({"code":0,"lyric":"$b64Lrc"})';
        }

        // Lossless 2000k FLAC Direct Catalog (`search.kuwo.cn/r.s` single-quoted JSON!)
        if (host == 'search.kuwo.cn' && path == '/r.s') {
          final pn = int.tryParse(q['pn'] ?? '0') ?? 0;
          if (pn == 0) {
            return "{'HIT':'3600','abslist':["
                "{'DC_TARGETID':'228908','SONGNAME':'晴天','ARTIST':'周杰伦','ALBUM':'叶惠美','DURATION':'269','MINFO':'level:ff,bitrate:2000,format:flac,size:29.5Mb','FORMATS':'ALFLAC|MP3H'},"
                "{'DC_TARGETID':'80403','SONGNAME':'富士山下-《爱情转移》粤语版','ARTIST':'陈奕迅','ALBUM':'What&apos;s&nbsp;Going&nbsp;On','DURATION':'259','MINFO':'level:ff,bitrate:2000,format:flac,size:26.1Mb','FORMATS':'ALFLAC'}"
                "]}";
          }
          return "{'HIT':'3600','abslist':["
              "{'DC_TARGETID':'324244','SONGNAME':'青花瓷','ARTIST':'周杰伦','ALBUM':'我很忙','DURATION':'239','MINFO':'level:ff,bitrate:2000,format:flac,size:25.8Mb','FORMATS':'ALFLAC'}"
              "]}";
        }

        // Lossless 2000k FLAC Stream Resolver (`nmobi.kuwo.cn`)
        if (host == 'nmobi.kuwo.cn' && path == '/mobi.s') {
          final rid = q['rid'] ?? '';
          return jsonEncode({
            'code': 200,
            'data': {
              'bitrate': 2000,
              'duration': 269,
              'format': 'flac',
              'url': 'http://kw-er.kuwo.cn/lossless/$rid.flac',
            },
          });
        }

        // Cover & Timestamped LRC (`m.kuwo.cn`)
        if (host == 'm.kuwo.cn' && path == '/newh5/singles/songinfoandlrc') {
          return jsonEncode({
            'data': {
              'songinfo': {
                'pic': 'http://img1.kwcdn.kuwo.cn/star/albumcover/240/jay.jpg',
              },
              'lrclist': [
                {'time': '0.0', 'lineLyric': '晴天 - 周杰伦'},
                {'time': '28.5', 'lineLyric': '故事的小黄花 从出生那年就飘着'},
              ],
            },
          });
        }

        return '[]';
      };

      final jooxSrc = svc.sourceById('online_gd_joox')!;

      // 1. Search / Category browse succeeds despite GDStudio 403, merging Lossless FLAC + JOOX Official!
      final page1 = await svc.searchSource(
        source: jooxSrc,
        query: '周杰伦',
        page: 1,
      );
      expect(page1.length, greaterThanOrEqualTo(2));
      expect(page1.any((e) => e.name == '周杰伦 - 晴天.flac'), isTrue);
      expect(page1.any((e) => e.name == '周杰伦 - 告白气球.flac'), isTrue);

      // 2. Page 2 fetches new songs (`青花瓷`) instead of repeating page 1!
      final page2 = await svc.searchSource(
        source: jooxSrc,
        query: '周杰伦',
        page: 2,
      );
      expect(page2.any((e) => e.name == '周杰伦 - 青花瓷.flac'), isTrue);

      // 3. JOOX Official Chart (`joox_top_1`) resolves 2000k FLAC stream & JOOX Base64 lyrics!
      final hkChart = await svc.browseCategory(
        source: jooxSrc,
        categoryId: 'joox_top_1',
      );
      expect(hkChart, isNotEmpty);
      expect(hkChart.first.name, '陈奕迅 - 富士山下.flac');
      final hkStream = await svc.resolveOnlineTrackEndpoint(hkChart.first);
      expect(hkStream.url, 'http://kw-er.kuwo.cn/lossless/80403.flac');
      expect(hkStream.subtitle, contains('FLAC 无损直连 (2000kbps)'));

      // 4. Direct FLAC track resolves 500x500 HD cover & formatted LRC; JOOX track resolves Base64 LRC
      final qingtian = page1.firstWhere((e) => e.name.contains('晴天'));
      expect(
        await svc.resolveTrackCoverUrl(qingtian),
        'http://img1.kwcdn.kuwo.cn/star/albumcover/500/jay.jpg',
      );
      expect(
        await svc.fetchTrackRawLrc(qingtian),
        contains('[00:28.50]故事的小黄花'),
      );

      final gaobai = page1.firstWhere((e) => e.name.contains('告白气球'));
      expect(await svc.fetchTrackRawLrc(gaobai), contains('塞纳河畔 左岸的咖啡'));
    },
  );

  testWidgets(
    'CloudOnlineMusicBrowserDialog supports 获取更多 pagination and 换一批 fresh batch loading across music sources',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      final svc = OpenMusicSourcesService.instance;
      svc.resetForTesting();
      addTearDown(svc.resetForTesting);

      int requestedPagesMax = 1;
      bool sawRandomizedCall = false;

      svc.customHttpGetText = (uri, {headers}) async {
        final q = uri.queryParameters;
        if (uri.host == 'search.kuwo.cn') {
          final pn = int.tryParse(q['pn'] ?? '0') ?? 0;
          requestedPagesMax =
              pn + 1 > requestedPagesMax ? pn + 1 : requestedPagesMax;
          if (pn > 0) sawRandomizedCall = true;
          return "{'HIT':'200','abslist':["
              "{'DC_TARGETID':'${1000 + pn}','SONGNAME':'无损曲目P${pn + 1}','ARTIST':'陈奕迅','DURATION':'240','MINFO':'format:flac'}"
              "]}";
        }
        if (uri.host == 'music-api.gdstudio.xyz') {
          throw HttpException('HTTP 403', uri: uri);
        }
        return '[]';
      };

      final appState = AppState();
      addTearDown(appState.dispose);
      final controller = CloudMusicController(appState: appState);
      await controller.stopAndClose();

      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1280, 900);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(),
          home: Scaffold(
            body: CloudOnlineMusicBrowserDialog(controller: controller),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Page 1 loaded cleanly via JOOX lossless fallback
      expect(find.text('无损曲目P1'), findsOneWidget);
      expect(find.text('获取更多'), findsOneWidget);
      expect(find.text('换一批'), findsOneWidget);

      // Tap 获取更多 -> appends Page 2 tracks (`无损曲目P2`) alongside Page 1 (`共 2 首在线直连曲目`)!
      await tester.tap(find.text('获取更多'));
      await tester.pumpAndSettle();
      expect(requestedPagesMax, 2);
      expect(find.text('无损曲目P1'), findsOneWidget);
      expect(find.text('无损曲目P2'), findsOneWidget);
      expect(find.text('共 2 首在线直连曲目'), findsOneWidget);

      // Tap 换一批 -> refreshes with a fresh batch!
      await tester.tap(find.text('换一批'));
      await tester.pumpAndSettle();
      expect(sawRandomizedCall, isTrue);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Android TV D-Pad mode avoids search keyboard popup and supports focus navigation plus cross-platform dock bar launcher',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      final svc = OpenMusicSourcesService.instance;
      svc.resetForTesting();
      addTearDown(svc.resetForTesting);

      svc.customHttpGetText = (uri, {headers}) async {
        final q = uri.queryParameters;
        if (uri.host == 'search.kuwo.cn') {
          final pn = int.tryParse(q['pn'] ?? '0') ?? 0;
          return "{'HIT':'200','abslist':["
              "{'DC_TARGETID':'${2000 + pn}','SONGNAME':'TV无损曲目${pn + 1}','ARTIST':'周杰伦','DURATION':'240','MINFO':'format:flac'}"
              "]}";
        }
        return '[]';
      };

      final appState = AppState();
      addTearDown(appState.dispose);
      final controller = CloudMusicController(appState: appState);
      await controller.stopAndClose();

      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1280, 720);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(),
          home: Scaffold(
            body: CloudOnlineMusicBrowserDialog(
              controller: controller,
              isTvMode: true,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Verify search TextField did NOT steal autofocus on Android TV
      final editable = tester.widget<EditableText>(find.byType(EditableText));
      expect(editable.focusNode.hasFocus, isFalse);
      expect(find.text('TV无损曲目1'), findsOneWidget);

      // Focus the bottom pagination footer via keyboard/D-Pad focus and press Enter to load Page 2
      final loadMoreFinder = find.textContaining('点击获取更多曲目');
      expect(loadMoreFinder, findsOneWidget);
      final footerInkWell = find.ancestor(
        of: loadMoreFinder,
        matching: find.byType(InkWell),
      );
      await tester.tap(footerInkWell.first);
      await tester.pumpAndSettle();
      expect(find.text('TV无损曲目2'), findsOneWidget);

      // Enqueue a track so CloudMusicBottomDockBar is visible, then test Desktop/TV & Mobile dock launchers
      await tester.tap(find.byTooltip('加入播放队列').first);
      await tester.pumpAndSettle();
      expect(controller.queue, isNotEmpty);

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(),
          home: Scaffold(
            bottomNavigationBar: CloudMusicBottomDockBar(
              controller: controller,
              onExpandFullscreen: () {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Wide Desktop / Android TV dock bar shows '开源音源' button and opens dialog
      expect(find.text('开源音源'), findsOneWidget);
      await tester.tap(find.text('开源音源'));
      await tester.pumpAndSettle();
      expect(find.byType(CloudOnlineMusicBrowserDialog), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();

      // Switch to Mobile viewport (390x844) and verify compact dock bar '开源在线音源' button
      tester.view.physicalSize = const Size(390, 844);
      await tester.pumpAndSettle();
      expect(find.byTooltip('开源在线音源'), findsOneWidget);
      await tester.tap(find.byTooltip('开源在线音源'));
      await tester.pumpAndSettle();
      expect(find.byType(CloudOnlineMusicBrowserDialog), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Music playback automatically skips failed tracks (URL resolution or decode errors) without stopping and circuit-breaks if all tracks fail',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      final svc = OpenMusicSourcesService.instance;
      svc.resetForTesting();
      addTearDown(svc.resetForTesting);

      svc.customHttpGetText = (uri, {headers}) async {
        final q = uri.queryParameters;
        if (uri.host == 'nmobi.kuwo.cn' && q['rid'] == 'dead_rid') {
          return '';
        }
        if (uri.host == 'nmobi.kuwo.cn' && q['rid'] == 'bad_codec_rid') {
          return jsonEncode({
            'code': 200,
            'data': {
              'url': 'https://cdn.example.com/corrupt_track.flac',
              'duration': 240,
              'format': 'flac',
              'bitrate': 2000,
            },
          });
        }
        if (uri.host == 'nmobi.kuwo.cn' && q['rid'] == 'good_rid') {
          return jsonEncode({
            'code': 200,
            'data': {
              'url': 'https://cdn.example.com/playable_track.flac',
              'duration': 240,
              'format': 'flac',
              'bitrate': 2000,
            },
          });
        }
        return '[]';
      };

      final appState = AppState();
      addTearDown(appState.dispose);
      final controller = CloudMusicController(appState: appState);
      final origDelay = controller.autoSkipDelay;
      controller.autoSkipDelay = const Duration(milliseconds: 50);
      controller.customPlayUrlForTesting = (track, url, headers) async {
        if (url.contains('corrupt_track')) {
          throw StateError('Decoder failed on corrupt stream');
        }
      };
      addTearDown(() async {
        controller.customPlayUrlForTesting = null;
        controller.autoSkipDelay = origDelay;
        await controller.stopAndClose(clearPersistedQueue: true);
      });
      await controller.stopAndClose(clearPersistedQueue: true);

      FileEntry makeKuwoTrack(String rid, String title) => FileEntry(
        name: '周杰伦 - $title.flac',
        path: 'joox::$rid',
        size: 0,
        modTime: '',
        isDir: false,
        isMp4: false,
        ext: '.flac',
        mountId: 'online_gd_joox',
        rawDownloadUrl: 'online://joox/kw_$rid',
      );

      final t1DeadUrl = makeKuwoTrack('dead_rid', '失效曲目一');
      final t2Corrupt = makeKuwoTrack('bad_codec_rid', '损坏曲目二');
      final t3Playable = makeKuwoTrack('good_rid', '正常播放曲目三');

      // 1. Sequential / repeatAll playback skips both t1 (URL failure) and t2 (decode failure) and plays t3!
      unawaited(
        controller.playSearchResults(
          tracks: [t1DeadUrl, t2Corrupt, t3Playable],
          startIndex: 0,
          shuffle: false,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 80));
      await tester.pump(const Duration(milliseconds: 80));
      await tester.pumpAndSettle();

      expect(controller.currentIndex, 2);
      expect(controller.currentTrack?.name, '周杰伦 - 正常播放曲目三.flac');
      expect(controller.isPlaying, isTrue);
      expect(controller.errorText, isEmpty);

      // 2. Shuffle mode never re-picks already-failed songs and reaches the playable song
      unawaited(
        controller.playSearchResults(
          tracks: [t1DeadUrl, t2Corrupt, t3Playable],
          startIndex: 0,
          shuffle: true,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 80));
      await tester.pump(const Duration(milliseconds: 80));
      await tester.pumpAndSettle();

      expect(controller.currentTrack?.name, '周杰伦 - 正常播放曲目三.flac');
      expect(controller.isPlaying, isTrue);
      expect(controller.errorText, isEmpty);

      // 3. Circuit breaker: if EVERY song in the queue fails, stops cleanly without infinite loop
      final allDead = [
        makeKuwoTrack('dead_rid', '全挂一'),
        makeKuwoTrack('bad_codec_rid', '全挂二'),
      ];
      unawaited(
        controller.playSearchResults(
          tracks: allDead,
          startIndex: 0,
          shuffle: false,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 80));
      await tester.pump(const Duration(milliseconds: 80));
      await tester.pumpAndSettle();

      expect(controller.isPlaying, isFalse);
      expect(controller.isLoadingTrack, isFalse);
      expect(controller.errorText, contains('连续 2 首曲目无法播放，已暂停自动跳转'));
    },
  );
}
