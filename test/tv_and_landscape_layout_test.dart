import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:m3u8_client/main.dart';
import 'package:m3u8_client/models/models.dart';
import 'package:m3u8_client/services/api_client.dart';
import 'package:m3u8_client/services/open_music_sources_service.dart';
import 'package:m3u8_client/state/app_state.dart';
import 'package:m3u8_client/ui/widgets/cloud_music_player.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _StubApiClient extends ApiClient {
  _StubApiClient() : super(const ServerConfig());

  @override
  Future<bool> verifyConnection() async => true;

  @override
  Future<List<VodSource>> fetchAllVodSources() async => const [
    VodSource(
      id: 'test_vod',
      name: '测试影院',
      api: 'https://example.test/api.php/provide/vod',
    ),
  ];

  @override
  Future<VodListResponse> fetchVodList(
    VodSource source, {
    String typeId = '',
    int page = 1,
    bool forceRefresh = false,
  }) async {
    return VodListResponse(
      categories: const [
        VodCategory(typeId: '1', typeName: '电影'),
        VodCategory(typeId: '2', typeName: '剧集'),
      ],
      items: List<VodItem>.generate(
        12,
        (i) => VodItem(
          vodId: 'vod_${i + 1}',
          vodName: '测试大片 ${i + 1}',
          vodPic: '',
          vodRemarks: '4K HDR',
          typeName: '电影',
          vodYear: '2026',
          source: source,
        ),
      ),
      page: 1,
      pageCount: 1,
      total: 12,
    );
  }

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
  Future<({String activeId, List<TelegramAccount> accounts})>
  fetchTelegramAccounts() async =>
      (activeId: '', accounts: const <TelegramAccount>[]);

  @override
  Future<TelegramAuthStatus> fetchTelegramStatus([String? accountId]) async =>
      const TelegramAuthStatus(configured: false, authorized: false);

  @override
  Future<List<TelegramFolder>> fetchTelegramFolders([
    String? accountId,
  ]) async => const [];
}

List<FileEntry> _buildSampleTracks(int count) {
  return List<FileEntry>.generate(count, (idx) {
    final numStr = '${idx + 1}'.padLeft(2, '0');
    return FileEntry(
      name: '周杰伦 - 测试无损金曲$numStr.flac',
      path: '/music/周杰伦 - 测试无损金曲$numStr.flac',
      size: 28 * 1024 * 1024,
      modTime: '',
      isDir: false,
      isMp4: false,
      ext: '.flac',
    );
  });
}

int _countOnScreenSongRows(
  WidgetTester tester,
  Size viewportSize, {
  required int totalSongs,
}) {
  int visibleCount = 0;
  for (int i = 1; i <= totalSongs; i++) {
    final numStr = '$i'.padLeft(2, '0');
    final finder = find.text('测试无损金曲$numStr');
    for (final element in finder.evaluate()) {
      final renderBox = element.renderObject;
      if (renderBox is! RenderBox || !renderBox.hasSize) continue;
      final topLeft = renderBox.localToGlobal(Offset.zero);
      final bottomRight = renderBox.localToGlobal(
        Offset(renderBox.size.width, renderBox.size.height),
      );
      // Verify the row is genuinely visible inside the viewport (not clipped off-screen)
      if (bottomRight.dy <= viewportSize.height - 4 &&
          topLeft.dy >= 0 &&
          bottomRight.dx > 0 &&
          topLeft.dx < viewportSize.width) {
        // Distinguish song queue rows (on the right half) from the left turntable title
        if (topLeft.dx > viewportSize.width * 0.30) {
          visibleCount++;
          break;
        }
      }
    }
  }
  return visibleCount;
}

void main() {
  testWidgets(
    'Android TV 960x540 Music Hall shows >= 5 songs simultaneously and supports spatial D-Pad remote navigation without corner-jumping or nested delete focus',
    (tester) async {
      const tvViewport = Size(960, 540);
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = tvViewport;
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);

      final tracks = _buildSampleTracks(12);
      SharedPreferences.setMockInitialValues({
        'm3u8_tv_mode_v1': true,
        'm3u8_default_music_queue_v1': jsonEncode(
          tracks.map((t) => t.toJson()).toList(),
        ),
      });

      final appState = AppState(customApi: _StubApiClient());
      await appState.proxyService.initialize();
      await appState.setTvMode(true);
      await appState.updateServerConfig(
        const ServerConfig(
          baseUrl: 'https://127.0.0.1:59999',
          authMode: AuthMode.none,
        ),
      );
      await appState.telegramNotifications.setSystemNotificationsEnabled(false);
      await appState.telegramNotifications.setSoundEnabled(false);
      await appState.telegramNotifications.setInAppNotificationsEnabled(false);
      addTearDown(appState.dispose);

      final musicCtrl = CloudMusicController(appState: appState);
      musicCtrl.customPlayUrlForTesting = (_, __, ___) async {};
      addTearDown(() async {
        musicCtrl.customPlayUrlForTesting = null;
        await musicCtrl.stopAndClose(clearPersistedQueue: true);
      });

      await tester.pumpWidget(M3u8VideoClientApp(appState: appState));
      await tester.pump(const Duration(milliseconds: 250));
      expect(tester.takeException(), isNull);

      // Start playing the 12-track playlist and navigate to Music Hall tab ('流光音乐') via D-Pad!
      await tester.runAsync(
        () => musicCtrl.playSearchResults(
          tracks: tracks,
          startIndex: 0,
          shuffle: false,
        ),
      );
      // Focus '媒体库' tab in TV header, press D-Pad Right 4 times (媒体库 -> 电视直播 -> 我的片单 -> 本地视频 -> 流光音乐), then press Enter!
      Focus.of(tester.element(find.text('媒体库'))).requestFocus();
      await tester.pump(const Duration(milliseconds: 60));
      for (int step = 0; step < 4; step++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await tester.pump(const Duration(milliseconds: 80));
      }
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump(const Duration(milliseconds: 250));
      expect(tester.takeException(), isNull);

      // 1. Default view must show Playlist Queue with >= 5 songs visible simultaneously on 960x540 TV!
      expect(find.text('队列 (12)'), findsOneWidget);
      final visibleSongsOnTv = _countOnScreenSongRows(
        tester,
        tvViewport,
        totalSongs: 12,
      );
      expect(
        visibleSongsOnTv,
        greaterThanOrEqualTo(5),
        reason:
            'Expected at least 5 song rows visible on 960x540 TV, got $visibleSongsOnTv',
      );

      // 2. Focus Song 01's play InkWell and press D-Pad Down repeatedly:
      //    - Must move row-by-row (01 -> 02 -> 03 -> ... -> 08)
      //    - Must NEVER focus the nested/sibling '从队列移除' IconButton on vertical D-Pad Down/Up
      //    - Must scroll down smoothly to reveal Song 08, then scroll back UP to Song 01 on D-Pad Up!
      // Focus row 02 first
      final row02Focus = Focus.of(tester.element(find.text('02')));
      row02Focus.requestFocus();
      await tester.pump(const Duration(milliseconds: 60));
      expect(row02Focus.hasPrimaryFocus, isTrue);

      // Step Down through songs 02 -> 03 -> 04 -> 05 -> 06 -> 07 -> 08 -> 09 -> 10
      for (int expectedSong = 3; expectedSong <= 10; expectedSong++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 60));
        final primary = FocusManager.instance.primaryFocus;
        expect(primary, isNotNull);
        final focusedCtx = primary!.context;
        expect(focusedCtx, isNotNull);
        final numStr = '$expectedSong'.padLeft(2, '0');
        expect(
          find.descendant(
            of: find.byWidget(focusedCtx!.widget),
            matching: find.text('测试无损金曲$numStr'),
          ),
          findsOneWidget,
          reason:
              'D-Pad Down should step sequentially to 测试无损金曲$numStr without skipping or focusing delete button',
        );
      }

      // Now press D-Pad Right on Song 10 -> moves horizontally to sibling '从队列移除' button
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 80));
      final rightFocusCtx = FocusManager.instance.primaryFocus?.context;
      expect(rightFocusCtx, isNotNull);
      expect(
        find.descendant(
          of: find.byWidget(rightFocusCtx!.widget),
          matching: find.byIcon(Icons.close_rounded),
        ),
        findsOneWidget,
      );

      // Press D-Pad Left -> moves back to Song 10 row
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 80));
      expect(
        find.descendant(
          of: find.byWidget(FocusManager.instance.primaryFocus!.context!.widget),
          matching: find.text('测试无损金曲10'),
        ),
        findsOneWidget,
      );

      // Step Up all the way back from Song 10 -> Song 01 (bidirectional auto-scroll UP!)
      for (int expectedSong = 9; expectedSong >= 1; expectedSong--) {
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 150));
        final numStr = '$expectedSong'.padLeft(2, '0');
        expect(
          find.descendant(
            of: find.byWidget(
              FocusManager.instance.primaryFocus!.context!.widget,
            ),
            matching: find.text('测试无损金曲$numStr'),
          ),
          findsOneWidget,
          reason:
              'D-Pad Up should scroll back up and focus 测试无损金曲$numStr sequentially',
        );
      }

      // 3. Verify pressing D-Pad Up from left/center top toolbar ('选择目录 / 压缩包')
      //    returns to the nearest center/left TV navigation tab and NEVER jumps to far-right 'TV' exit button!
      final pickerBtn = find.text('选择目录 / 压缩包');
      expect(pickerBtn, findsOneWidget);
      final pickerFocus = Focus.of(tester.element(pickerBtn));
      pickerFocus.requestFocus();
      await tester.pump(const Duration(milliseconds: 60));
      expect(pickerFocus.hasPrimaryFocus, isTrue);

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pump(const Duration(milliseconds: 100));
      final headerFocusedRect = FocusManager.instance.primaryFocus!.rect;
      // Must be in the top header (y < 60) and horizontally near the left/center tabs (x < 680), NOT far-right TV exit (> 850)!
      expect(headerFocusedRect.top, lessThan(56.0));
      expect(
        headerFocusedRect.center.dx,
        lessThan(680.0),
        reason:
            'D-Pad Up from left/center content must focus nearest top nav tab, not far-right [TV模式] corner button',
      );
      expect(tester.takeException(), isNull);
      await musicCtrl.stopAndClose(clearPersistedQueue: true);
      await tester.pump(const Duration(milliseconds: 500));
    },
  );

  testWidgets(
    'Phone Landscape (844x390 and 915x412) uses slim left navigation rail, avoids PC desktop chrome, and displays >= 5 songs in Music Hall & dialogs without overflow',
    (tester) async {
      const phoneLandscape = Size(915, 412);
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = phoneLandscape;
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);

      final tracks = _buildSampleTracks(12);
      SharedPreferences.setMockInitialValues({
        'm3u8_tv_mode_v1': false,
        'm3u8_default_music_queue_v1': jsonEncode(
          tracks.map((t) => t.toJson()).toList(),
        ),
      });

      final svc = OpenMusicSourcesService.instance;
      svc.resetForTesting();
      addTearDown(svc.resetForTesting);
      svc.customHttpGetText = (uri, {headers}) async {
        if (uri.host == 'search.kuwo.cn') {
          return "{'HIT':'10','abslist':["
              "{'DC_TARGETID':'3001','SONGNAME':'横屏在线曲目1','ARTIST':'林俊杰','DURATION':'210','MINFO':'format:flac'},"
              "{'DC_TARGETID':'3002','SONGNAME':'横屏在线曲目2','ARTIST':'林俊杰','DURATION':'215','MINFO':'format:flac'}"
              "]}";
        }
        return '[]';
      };

      final appState = AppState(customApi: _StubApiClient());
      await appState.proxyService.initialize();
      await appState.setTvMode(false);
      await appState.updateServerConfig(
        const ServerConfig(
          baseUrl: 'https://127.0.0.1:59999',
          authMode: AuthMode.none,
        ),
      );
      await appState.telegramNotifications.setSystemNotificationsEnabled(false);
      await appState.telegramNotifications.setSoundEnabled(false);
      await appState.telegramNotifications.setInAppNotificationsEnabled(false);
      addTearDown(appState.dispose);

      final musicCtrl = CloudMusicController(appState: appState);
      musicCtrl.customPlayUrlForTesting = (_, __, ___) async {};
      addTearDown(() async {
        musicCtrl.customPlayUrlForTesting = null;
        await musicCtrl.stopAndClose(clearPersistedQueue: true);
      });

      await tester.pumpWidget(M3u8VideoClientApp(appState: appState));
      await tester.pump(const Duration(milliseconds: 250));
      expect(tester.takeException(), isNull);

      // 1. At 915x412 (width >= 860, shortestSide == 412 < 600), MainShell MUST render
      //    the 60dp phone landscape left nav rail and MUST NOT render PC Desktop '命令面板 ⌘K'!
      expect(
        find.byKey(const ValueKey('phone_landscape_nav_rail')),
        findsOneWidget,
      );
      expect(find.text('命令面板 ⌘K'), findsNothing);

      // 2. Also test on tighter 844x390 Phone Landscape viewport:
      tester.view.physicalSize = const Size(844, 390);
      await tester.pump(const Duration(milliseconds: 200));
      expect(tester.takeException(), isNull);
      expect(
        find.byKey(const ValueKey('phone_landscape_nav_rail')),
        findsOneWidget,
      );

      // 3. Switch to Music Hall via left nav rail '音乐' item while playing 12 tracks
      await tester.runAsync(
        () => musicCtrl.playSearchResults(
          tracks: tracks,
          startIndex: 0,
          shuffle: false,
        ),
      );
      await tester.tap(
        find.descendant(
          of: find.byKey(const ValueKey('phone_landscape_nav_rail')),
          matching: find.text('音乐'),
        ),
      );
      await tester.pump(const Duration(milliseconds: 250));
      expect(tester.takeException(), isNull);

      final visibleSongsOnPhoneLandscape = _countOnScreenSongRows(
        tester,
        const Size(844, 390),
        totalSongs: 12,
      );
      expect(
        visibleSongsOnPhoneLandscape,
        greaterThanOrEqualTo(5),
        reason:
            'Expected at least 5 song rows visible on 844x390 Phone Landscape, got $visibleSongsOnPhoneLandscape',
      );

      // 4. Open Music Dialogs on 844x390 Phone Landscape and verify zero RenderFlex overflow!
      await tester.tap(find.text('开源在线音源'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.byType(CloudOnlineMusicBrowserDialog), findsOneWidget);
      expect(find.text('横屏在线曲目1'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.tap(find.byTooltip('关闭'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      await tester.tap(find.text('选择目录 / 压缩包'));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(CloudMusicFolderPickerDialog), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump(const Duration(milliseconds: 250));

      // 5. Switch back to VOD Home ('媒体库') via left nav rail in Phone Landscape -> compact dock + multi-column poster wall without overflow!
      await tester.tap(
        find.descendant(
          of: find.byKey(const ValueKey('phone_landscape_nav_rail')),
          matching: find.text('媒体库'),
        ),
      );
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.byType(CloudMusicBottomDockBar), findsOneWidget);
      expect(find.text('测试大片 1'), findsWidgets);
      expect(tester.takeException(), isNull);
      await musicCtrl.stopAndClose(clearPersistedQueue: true);
      await tester.pump(const Duration(milliseconds: 500));
    },
  );

  testWidgets(
    'TV mode displays persistent gold focus highlight on Music Queue list across playback ticks and defers IME popup on TextField focus until Confirm/OK is pressed',
    (tester) async {
      const tvViewport = Size(960, 540);
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = tvViewport;
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);

      final tracks = _buildSampleTracks(8);
      SharedPreferences.setMockInitialValues({
        'm3u8_tv_mode_v2': true,
        'm3u8_default_music_queue_v1': jsonEncode(
          tracks.map((t) => t.toJson()).toList(),
        ),
      });

      final appState = AppState(customApi: _StubApiClient());
      await appState.proxyService.initialize();
      await appState.setTvMode(true);
      await appState.updateServerConfig(
        const ServerConfig(
          baseUrl: 'https://127.0.0.1:59999',
          authMode: AuthMode.none,
        ),
      );
      await appState.telegramNotifications.setSystemNotificationsEnabled(false);
      await appState.telegramNotifications.setSoundEnabled(false);
      await appState.telegramNotifications.setInAppNotificationsEnabled(false);
      addTearDown(appState.dispose);

      final musicCtrl = CloudMusicController(appState: appState);
      musicCtrl.customPlayUrlForTesting = (_, __, ___) async {};
      addTearDown(() async {
        TvImeGate.lock();
        musicCtrl.customPlayUrlForTesting = null;
        await musicCtrl.stopAndClose(clearPersistedQueue: true);
      });

      await tester.pumpWidget(M3u8VideoClientApp(appState: appState));
      await tester.pump(const Duration(milliseconds: 250));

      await tester.runAsync(
        () => musicCtrl.playSearchResults(
          tracks: tracks,
          startIndex: 0,
          shuffle: false,
        ),
      );
      appState.selectTab(9); // Switch to 流光音乐 (Music Hall)
      await tester.pump(const Duration(milliseconds: 250));

      // 1. Focus the Music Queue search TextField ('在队列中搜歌...'):
      //    IME MUST NOT pop up automatically when focus lands on it!
      final searchFieldFinder = find.byType(TextField).first;
      expect(searchFieldFinder, findsOneWidget);
      final searchEditable = tester.state<EditableTextState>(
        find.descendant(
          of: searchFieldFinder,
          matching: find.byType(EditableText),
        ),
      );
      searchEditable.widget.focusNode.requestFocus();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(searchEditable.widget.focusNode.hasPrimaryFocus, isTrue);
      expect(
        TvImeGate.shouldBlockImeShow(),
        isTrue,
        reason: 'TvImeGate must block auto IME popup when TextField merely receives focus',
      );
      expect(
        tester.testTextInput.isVisible,
        isFalse,
        reason: 'Soft keyboard must NOT pop up immediately when TextField gains focus on TV',
      );
      expect(find.text('按【确定/OK】键弹出输入法'), findsOneWidget);
      expect(find.text('手机扫码快捷输入'), findsNothing);

      // 2. Pressing D-Pad Down from the unactivated TextField moves focus straight into
      //    the Music Queue track list WITHOUT getting trapped inside EditableText!
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump(const Duration(milliseconds: 140));
      expect(searchEditable.widget.focusNode.hasPrimaryFocus, isFalse);

      // Helper to inspect whether track row [i] renders the gold TV focus border (0xFFFFE066)
      bool hasGoldFocusHighlightOnSong(int zeroBasedIdx) {
        final cardFinder = find.byKey(
          ValueKey('music_q_track_${zeroBasedIdx}_${tracks[zeroBasedIdx].path}'),
        );
        if (cardFinder.evaluate().isEmpty) return false;
        final containers = tester.widgetList<Container>(
          find.descendant(
            of: cardFinder,
            matching: find.byType(Container),
          ),
        );
        for (final c in containers) {
          final fg = c.foregroundDecoration;
          if (fg is BoxDecoration && fg.border is Border) {
            final border = fg.border as Border;
            if (border.top.color == const Color(0xFFFFE066) &&
                border.top.width >= 2.0) {
              return true;
            }
          }
        }
        return false;
      }

      // Focus Song #1 explicitly via D-Pad navigation into the track InkWell
      final song1InkWell = find
          .descendant(
            of: find.byKey(ValueKey('music_q_track_0_${tracks[0].path}')),
            matching: find.byType(InkWell),
          )
          .first;
      final song1FocusNode = tester.widget<InkWell>(song1InkWell).focusNode!;
      song1FocusNode.requestFocus();
      await tester.pump(const Duration(milliseconds: 140));

      expect(
        hasGoldFocusHighlightOnSong(0),
        isTrue,
        reason: 'Focused music list row #1 must display bright gold TV highlight border',
      );

      // Simulate multiple live playback position/lyrics notifyListeners() rebuilds!
      // Previously, parent rebuilds wiped local `bool isRowFocused = false;` back to false!
      for (int tick = 0; tick < 5; tick++) {
        // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
        musicCtrl.notifyListeners();
        await tester.pump(const Duration(milliseconds: 60));
      }
      expect(
        hasGoldFocusHighlightOnSong(0),
        isTrue,
        reason: 'Music list row #1 focus highlight must persist across live playback ticks',
      );

      // Step D-Pad Down to Song #2 -> gold highlight transfers cleanly from Song #1 to Song #2!
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump(const Duration(milliseconds: 140));
      expect(hasGoldFocusHighlightOnSong(0), isFalse);
      expect(
        hasGoldFocusHighlightOnSong(1),
        isTrue,
        reason: 'Stepping D-Pad Down must highlight Song #2 with bright gold TV border',
      );

      // 3. Re-focus the TextField and verify pressing Confirm/OK (LogicalKeyboardKey.select)
      //    unlocks TvImeGate and pops up the soft keyboard!
      searchEditable.widget.focusNode.requestFocus();
      await tester.pump(const Duration(milliseconds: 50));
      expect(tester.testTextInput.isVisible, isFalse);
      expect(TvImeGate.shouldBlockImeShow(), isTrue);

      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pump(const Duration(milliseconds: 50));

      expect(
        TvImeGate.shouldBlockImeShow(),
        isFalse,
        reason: 'Pressing Confirm/OK on focused TextField must unlock TvImeGate',
      );
      expect(
        tester.testTextInput.isVisible,
        isTrue,
        reason: 'Pressing Confirm/OK on focused TextField must open the soft keyboard',
      );

      // Pressing Escape/Back closes the soft keyboard and relocks TvImeGate without losing focus
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump(const Duration(milliseconds: 50));
      expect(TvImeGate.shouldBlockImeShow(), isTrue);
      expect(tester.testTextInput.isVisible, isFalse);

      await musicCtrl.stopAndClose(clearPersistedQueue: true);
      await tester.pump(const Duration(milliseconds: 500));
    },
  );

  test(
    'NVIDIA SHIELD TV / Android TV OpenGL ES & SurfaceTexture pipeline guards against Impeller Vulkan black video and swapchain flicker',
    () {
      final manifest =
          File('android/app/src/main/AndroidManifest.xml').readAsStringSync();
      expect(
        manifest,
        contains('io.flutter.embedding.android.EnableImpeller'),
      );
      expect(
        RegExp(
          r'android:name="io\.flutter\.embedding\.android\.EnableImpeller"\s+android:value="false"',
        ).hasMatch(manifest),
        isTrue,
      );

      final mainActivity = File(
        'android/app/src/main/kotlin/com/linsion/m3u8_client/MainActivity.kt',
      ).readAsStringSync();
      expect(
        mainActivity,
        contains('FlutterRenderer.debugForceSurfaceProducerGlTextures = true'),
      );
      expect(mainActivity, contains('--enable-impeller=false'));
      expect(mainActivity, contains('RenderMode.surface'));
    },
  );

  testWidgets(
    'TV M3u8ClientApp (with _TvRemoteKeyInterceptor on 960x540 TV) horizontal D-Pad poster switching never ping-pongs vertical scroll on any frame',
    (tester) async {
      SharedPreferences.setMockInitialValues({'m3u8_tv_mode': true});
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.binding.setSurfaceSize(const Size(960, 540));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final appState = AppState(customApi: _StubApiClient());
      addTearDown(appState.dispose);
      appState.setTvMode(true);
      await appState.connectAndBootstrap();

      await tester.pumpWidget(M3u8VideoClientApp(appState: appState));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      final scrollableState = tester.state<ScrollableState>(
        find.descendant(
          of: find.byType(CustomScrollView),
          matching: find.byType(Scrollable),
        ),
      );
      // Scroll Poster Row #1 comfortably into the 960x540 TV viewport
      scrollableState.position.jumpTo(200.0);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      final firstPosterFinder = find.text('测试大片 1').last;
      final firstPosterFocus = Focus.of(tester.element(firstPosterFinder));
      firstPosterFocus.requestFocus();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      final settledOffset = scrollableState.position.pixels;

      // Step Right, Right, Left, Left and inspect EVERY single 16ms frame to ensure
      // zero 1-frame vertical scroll jump / ping-pong oscillation!
      for (final key in <LogicalKeyboardKey>[
        LogicalKeyboardKey.arrowRight,
        LogicalKeyboardKey.arrowRight,
        LogicalKeyboardKey.arrowLeft,
        LogicalKeyboardKey.arrowLeft,
      ]) {
        await tester.sendKeyEvent(key);
        for (var frame = 0; frame < 12; frame++) {
          await tester.pump(const Duration(milliseconds: 16));
          expect(
            scrollableState.position.pixels,
            closeTo(settledOffset, 0.01),
            reason:
                'Horizontal D-Pad move ($key, frame $frame) must never jump or ping-pong vertical scroll',
          );
        }
      }
    },
  );
}
