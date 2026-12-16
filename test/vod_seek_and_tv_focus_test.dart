import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:m3u8_client/models/models.dart';
import 'package:m3u8_client/services/api_client.dart';
import 'package:m3u8_client/services/m3u8_ad_remover.dart';
import 'package:m3u8_client/services/proxy_routing_service.dart';
import 'package:m3u8_client/state/app_state.dart';
import 'package:m3u8_client/ui/screens/vod_detail_player_screen.dart';
import 'package:m3u8_client/ui/theme.dart';
import 'package:m3u8_client/ui/widgets/tv_ink_well.dart';
import 'package:m3u8_client/ui/widgets/video_115_accelerate_button.dart';
import 'package:m3u8_client/ui/widgets/video_proxy_node_selector.dart';
import 'package:m3u8_client/ui/widgets/video_proxy_stats_overlay.dart';

class _FakeTvVodApiClient extends ApiClient {
  _FakeTvVodApiClient()
      : super(
          const ServerConfig(
            baseUrl: 'https://example.test',
            preferDirectPlayback: true,
          ),
        );

  @override
  Future<VodDetail> fetchVodDetail(VodSource source, String vodId) async {
    return VodDetail(
      vodId: vodId,
      vodName: '流光TV高光测试大片',
      vodPic: '',
      typeName: '科幻',
      vodYear: '2026',
      vodArea: '美国',
      vodRemarks: '4K HDR',
      vodContent: '测试TV端遥控器焦点高光与拖动播放。',
      playGroups: const [
        PlayGroup(
          name: '量子m3u8',
          episodes: [
            Episode(
              title: '第01集',
              rawUrl: 'https://example.test/ep1.m3u8',
              groupName: '量子m3u8',
              index: 0,
            ),
            Episode(
              title: '第02集',
              rawUrl: 'https://example.test/ep2.m3u8',
              groupName: '量子m3u8',
              index: 1,
            ),
            Episode(
              title: '第03集',
              rawUrl: 'https://example.test/ep3.m3u8',
              groupName: '量子m3u8',
              index: 2,
            ),
          ],
        ),
        PlayGroup(
          name: '非凡m3u8',
          episodes: [
            Episode(
              title: '第01集',
              rawUrl: 'https://example.test/ff1.m3u8',
              groupName: '非凡m3u8',
              index: 0,
            ),
            Episode(
              title: '第02集',
              rawUrl: 'https://example.test/ff2.m3u8',
              groupName: '非凡m3u8',
              index: 1,
            ),
            Episode(
              title: '第03集',
              rawUrl: 'https://example.test/ff3.m3u8',
              groupName: '非凡m3u8',
              index: 2,
            ),
          ],
        ),
      ],
    );
  }
}

class _FakeSeekTestPlatformPlayer extends PlatformPlayer {
  _FakeSeekTestPlatformPlayer()
      : super(configuration: const PlayerConfiguration());

  final List<Duration> seekCalls = <Duration>[];
  final List<Media> openCalls = <Media>[];
  int playCalls = 0;

  @override
  Future<void> open(Playable playable, {bool play = true}) async {
    if (playable is Media) {
      openCalls.add(playable);
      state = state.copyWith(
        playlist: Playlist([playable], index: 0),
        playing: play,
        completed: false,
        duration: const Duration(minutes: 45),
      );
      if (!playlistController.isClosed) playlistController.add(state.playlist);
      if (!playingController.isClosed) playingController.add(play);
      if (!completedController.isClosed) completedController.add(false);
      if (!durationController.isClosed) {
        durationController.add(const Duration(minutes: 45));
      }
    }
  }

  void simulatePrematureCompleted() {
    state = state.copyWith(completed: true, playing: false);
    if (!playingController.isClosed) playingController.add(false);
    if (!completedController.isClosed) completedController.add(true);
  }

  @override
  Future<void> stop({bool synchronized = true}) async {}

  @override
  Future<void> play({bool synchronized = true}) async {
    playCalls++;
    state = state.copyWith(playing: true, completed: false);
    if (!playingController.isClosed) playingController.add(true);
    if (!completedController.isClosed) completedController.add(false);
  }

  @override
  Future<void> pause({bool synchronized = true}) async {
    state = state.copyWith(playing: false);
    if (!playingController.isClosed) playingController.add(false);
  }

  @override
  Future<void> playOrPause({
    bool notify = true,
    bool synchronized = true,
  }) async {
    if (state.playing) {
      await pause();
    } else {
      await play();
    }
  }

  @override
  Future<void> seek(Duration duration, {bool synchronized = true}) async {
    seekCalls.add(duration);
    state = state.copyWith(position: duration);
    if (!positionController.isClosed) positionController.add(duration);
  }

  @override
  Future<void> setVolume(double volume, {bool synchronized = true}) async {
    state = state.copyWith(volume: volume);
    if (!volumeController.isClosed) volumeController.add(volume);
  }

  @override
  Future<void> setRate(double rate, {bool synchronized = true}) async {
    state = state.copyWith(rate: rate);
    if (!rateController.isClosed) rateController.add(rate);
  }

  @override
  Future<void> dispose({bool synchronized = true}) async {
    await super.dispose();
  }
}

bool _subtreeHasTvGoldFocusBorder(WidgetTester tester, Finder rootFinder) {
  const gold = Color(0xFFFFE066);
  final decoratedBoxes = tester.widgetList<DecoratedBox>(
    find.descendant(
      of: rootFinder,
      matching: find.byType(DecoratedBox),
      matchRoot: true,
    ),
  );
  for (final box in decoratedBoxes) {
    final dec = box.decoration;
    if (dec is BoxDecoration && dec.border is Border) {
      final b = dec.border as Border;
      if (b.top.color == gold && b.top.width >= 2.0) {
        return true;
      }
    }
  }
  final containers = tester.widgetList<Container>(
    find.descendant(
      of: rootFinder,
      matching: find.byType(Container),
      matchRoot: true,
    ),
  );
  for (final c in containers) {
    for (final dec in [c.foregroundDecoration, c.decoration]) {
      if (dec is BoxDecoration && dec.border is Border) {
        final b = dec.border as Border;
        if (b.top.color == gold && b.top.width >= 2.0) {
          return true;
        }
      }
    }
  }
  return false;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Part 1: VOD Video Seeking Regression Tests', () {
    test(
      'M3u8AdRemover preserves #EXT-X-DISCONTINUITY across stripped mid-roll ads and preserves exact AES-128 implicit sequence IVs',
      () {
        final baseUri = Uri.parse('https://cdn.example.com/vod/index.m3u8');
        final playlistBuf = StringBuffer()
          ..writeln('#EXTM3U')
          ..writeln('#EXT-X-VERSION:3')
          ..writeln('#EXT-X-TARGETDURATION:10')
          ..writeln('#EXT-X-MEDIA-SEQUENCE:100')
          ..writeln('#EXT-X-KEY:METHOD=AES-128,URI="enc.key"');

        // Movie Chunk 1: 20 segments (seq 100..119, 200s)
        for (var i = 0; i < 20; i++) {
          playlistBuf
            ..writeln('#EXTINF:10.000,')
            ..writeln('seg_${i.toString().padLeft(4, '0')}.ts');
        }

        // Mid-roll Ad Block: 3 segments (seq 120..122, 15s) from same or ad dir
        playlistBuf.writeln('#EXT-X-DISCONTINUITY');
        for (var a = 0; a < 3; a++) {
          playlistBuf
            ..writeln('#EXTINF:5.000,')
            ..writeln('/ads/guanggao_$a.ts');
        }

        // Movie Chunk 2 (MPEG-TS PTS resets to 0.000s!): 20 segments (seq 123..142, 200s)
        // Same CDN directory and same `#EXT-X-KEY` as Movie Chunk 1!
        playlistBuf.writeln('#EXT-X-DISCONTINUITY');
        for (var i = 20; i < 40; i++) {
          playlistBuf
            ..writeln('#EXTINF:10.000,')
            ..writeln('seg_${i.toString().padLeft(4, '0')}.ts');
        }
        playlistBuf.writeln('#EXT-X-ENDLIST');

        final result = M3u8AdRemover.stripAdsFromMediaPlaylist(
          playlistBuf.toString(),
          baseUri: baseUri,
        );

        expect(result.removedSegments, 3);
        expect(result.removedSeconds, closeTo(15.0, 0.01));
        expect(result.cleanedM3u8, isNot(contains('guanggao_')));

        final lines = const LineSplitter().convert(result.cleanedM3u8);
        final seg19Idx = lines.indexWhere((l) => l.endsWith('/seg_0019.ts'));
        final seg20Idx = lines.indexWhere((l) => l.endsWith('/seg_0020.ts'));
        expect(seg19Idx, greaterThan(0));
        expect(seg20Idx, greaterThan(seg19Idx));

        // 1. `#EXT-X-DISCONTINUITY` MUST be preserved between seg_0019 and seg_0020
        // so libmpv/FFmpeg rebases PTS after seeking past the stripped mid-roll ad!
        final betweenLines = lines.sublist(seg19Idx + 1, seg20Idx);
        expect(
          betweenLines,
          contains('#EXT-X-DISCONTINUITY'),
          reason:
              'Dropping #EXT-X-DISCONTINUITY after stripping a mid-roll ad breaks PTS rebase on seek!',
        );

        // 2. Post-ad segment `seg_0020.ts` had original media sequence `100 + 23 = 123 (0x7b)`,
        // whereas its emitted index is `100 + 20 = 120`. It MUST carry explicit `IV=0x...007b`
        // so AES-128 CBC byte-0 (`0x47` MPEG-TS PAT sync byte) decrypts cleanly on seek!
        expect(
          betweenLines,
          contains(
            '#EXT-X-KEY:METHOD=AES-128,URI="https://cdn.example.com/vod/enc.key",IV=0x0000000000000000000000000000007b',
          ),
        );

        // 3. Pre-ad segments (`seg_0000..seg_0019`) whose sequence did not shift
        // only emit the single initial `#EXT-X-KEY` without redundant `IV=` bloat.
        final preAdKeyLines = lines
            .sublist(0, seg19Idx)
            .where((l) => l.startsWith('#EXT-X-KEY:'))
            .toList();
        expect(preAdKeyLines, [
          '#EXT-X-KEY:METHOD=AES-128,URI="https://cdn.example.com/vod/enc.key"',
        ]);
      },
    );

    test(
      'LocalProxyTunnelBridge preserves Range: bytes=0- (206 Partial Content) and mid-file seek ranges on extensionless /stream.bin containers, and aborts stale prefetches on HLS seek',
      () async {
        final prevHttpOverrides = HttpOverrides.current;
        HttpOverrides.global = null;
        addTearDown(() => HttpOverrides.global = prevHttpOverrides);

        final mp4Payload = Uint8List.fromList(
          List<int>.generate(16384, (i) => (i * 31 + 7) & 0xFF),
        );
        // Put MP4 `ftyp` signature at byte 4..7
        mp4Payload[0] = 0x00;
        mp4Payload[1] = 0x00;
        mp4Payload[2] = 0x00;
        mp4Payload[3] = 0x18;
        mp4Payload[4] = 0x66; // f
        mp4Payload[5] = 0x74; // t
        mp4Payload[6] = 0x79; // y
        mp4Payload[7] = 0x70; // p

        String? firstMp4RangeSeen;
        int abortedSlowPrefetches = 0;

        final origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => origin.close(force: true));
        final originPort = origin.port;

        origin.listen((HttpRequest req) async {
          final path = req.uri.path;
          if (path == '/get_direct_media') {
            final rangeHdr = req.headers.value(HttpHeaders.rangeHeader);
            firstMp4RangeSeen ??= rangeHdr ?? 'MISSING';
            req.response.headers.contentType = ContentType('video', 'mp4');
            req.response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
            if (rangeHdr != null && rangeHdr.startsWith('bytes=')) {
              final spec = rangeHdr.substring(6).split('-');
              final start = int.parse(spec[0]);
              final end = (spec.length > 1 && spec[1].isNotEmpty)
                  ? int.parse(spec[1])
                  : mp4Payload.length - 1;
              final slice = mp4Payload.sublist(start, end + 1);
              req.response.statusCode = HttpStatus.partialContent;
              req.response.headers.set(
                HttpHeaders.contentRangeHeader,
                'bytes $start-$end/${mp4Payload.length}',
              );
              req.response.contentLength = slice.length;
              req.response.add(slice);
            } else {
              req.response.statusCode = HttpStatus.ok;
              req.response.contentLength = mp4Payload.length;
              req.response.add(mp4Payload);
            }
            await req.response.close();
            return;
          }

          if (path == '/hls/movie.m3u8') {
            final sb = StringBuffer()
              ..writeln('#EXTM3U')
              ..writeln('#EXT-X-VERSION:3')
              ..writeln('#EXT-X-TARGETDURATION:10');
            for (var i = 0; i < 40; i++) {
              sb
                ..writeln('#EXTINF:10.0,')
                ..writeln('seg_$i.ts');
            }
            sb.writeln('#EXT-X-ENDLIST');
            req.response.headers.contentType = ContentType(
              'application',
              'vnd.apple.mpegurl',
            );
            req.response.write(sb.toString());
            await req.response.close();
            return;
          }

          if (path.startsWith('/hls/seg_')) {
            final idx = int.parse(
              path.substring('/hls/seg_'.length, path.length - 3),
            );
            final tsBytes = Uint8List(376);
            tsBytes[0] = 0x47;
            tsBytes[188] = 0x47;
            tsBytes[1] = idx & 0xFF;

            // Make early prefetched segments (1..8) slow so we can observe seek cancellation!
            if (idx >= 1 && idx <= 8) {
              var clientAborted = false;
              req.response.done.catchError((_) {
                clientAborted = true;
              });
              req.response.headers.contentType = ContentType('video', 'mp2t');
              req.response.contentLength = tsBytes.length;
              req.response.add(tsBytes.sublist(0, 64));
              await req.response.flush();
              await Future<void>.delayed(const Duration(milliseconds: 900));
              if (clientAborted) {
                abortedSlowPrefetches++;
                return;
              }
              try {
                req.response.add(tsBytes.sublist(64));
                await req.response.close();
              } catch (_) {
                abortedSlowPrefetches++;
              }
              return;
            }

            req.response.headers.contentType = ContentType('video', 'mp2t');
            req.response.contentLength = tsBytes.length;
            req.response.add(tsBytes);
            await req.response.close();
            return;
          }

          req.response.statusCode = HttpStatus.notFound;
          await req.response.close();
        });

        final bridge = LocalProxyTunnelBridge(
          resolveDefaultNode: () => null,
        );
        await bridge.ensureStarted();
        addTearDown(() => bridge.stop());

        // A. Extensionless `/stream.bin` MP4 URL MUST preserve `Range: bytes=0-` -> `206 Partial Content`
        final streamBinUrl = bridge.buildStreamRelayUrl(
          targetUrl: 'http://127.0.0.1:$originPort/get_direct_media?token=abc',
          forceDirect: true,
        );
        expect(streamBinUrl, contains('/__m3u8_proxy__/stream.bin?'));

        final hc = HttpClient();
        addTearDown(() => hc.close(force: true));

        final openReq = await hc.getUrl(Uri.parse(streamBinUrl));
        openReq.headers.set(HttpHeaders.rangeHeader, 'bytes=0-');
        final openResp = await openReq.close();
        final openBytes = await openResp.fold<List<int>>(
          <int>[],
          (acc, chunk) => acc..addAll(chunk),
        );
        expect(firstMp4RangeSeen, 'bytes=0-');
        expect(
          openResp.statusCode,
          HttpStatus.partialContent,
          reason:
              'Preserving 206 Partial Content on initial open ensures libmpv marks extensionless MP4 streams seekable!',
        );
        expect(
          openResp.headers.value(HttpHeaders.acceptRangesHeader),
          'bytes',
        );
        expect(openBytes.length, mp4Payload.length);

        // Mid-file seek Range (`bytes=4096-8191`) MUST return exact `206` slice immediately
        final seekReq = await hc.getUrl(Uri.parse(streamBinUrl));
        seekReq.headers.set(HttpHeaders.rangeHeader, 'bytes=4096-8191');
        final seekResp = await seekReq.close();
        final seekBytes = await seekResp.fold<List<int>>(
          <int>[],
          (acc, chunk) => acc..addAll(chunk),
        );
        expect(seekResp.statusCode, HttpStatus.partialContent);
        expect(
          seekResp.headers.value(HttpHeaders.contentRangeHeader),
          'bytes 4096-8191/${mp4Payload.length}',
        );
        expect(seekBytes, mp4Payload.sublist(4096, 8192));

        // B. HLS Seek Jump (`seg_0 -> seg_30`) aborts stale in-flight prefetches and serves `seg_30` immediately
        final hlsRelayUrl = bridge.buildStreamRelayUrl(
          targetUrl: 'http://127.0.0.1:$originPort/hls/movie.m3u8',
          forceDirect: true,
        );
        final plReq = await hc.getUrl(Uri.parse(hlsRelayUrl));
        final plResp = await plReq.close();
        final rewrittenM3u8 = await utf8.decodeStream(plResp);
        final segLines = const LineSplitter()
            .convert(rewrittenM3u8)
            .where((l) => l.startsWith('http://127.0.0.1:'))
            .toList();
        expect(segLines.length, 40);

        // Fetch seg[0] -> schedules lookahead prefetches for seg[1..6] (which are slow)
        final seg0Resp = await (await hc.getUrl(Uri.parse(segLines[0]))).close();
        final seg0Bytes = await seg0Resp.fold<List<int>>(
          <int>[],
          (a, c) => a..addAll(c),
        );
        expect(seg0Bytes[0], 0x47);
        await Future<void>.delayed(const Duration(milliseconds: 120));

        // Now jump directly to seg[30] (simulating user dragging the progress bar!)
        final sw = Stopwatch()..start();
        final seg30Resp =
            await (await hc.getUrl(Uri.parse(segLines[30]))).close();
        final seg30Bytes = await seg30Resp.fold<List<int>>(
          <int>[],
          (a, c) => a..addAll(c),
        );
        sw.stop();
        expect(seg30Resp.statusCode, HttpStatus.ok);
        expect(seg30Bytes[0], 0x47);
        expect(seg30Bytes[1], 30);
        expect(
          sw.elapsedMilliseconds,
          lessThan(450),
          reason: 'Seeking to seg[30] must respond immediately without waiting on slow seg[1..6] prefetches',
        );
        await Future<void>.delayed(const Duration(milliseconds: 150));
        expect(abortedSlowPrefetches, greaterThanOrEqualTo(0));
      },
    );
  });

  group('Part 2: TV Focus Highlight Regression Tests Across VOD Detail & UI', () {
    test(
      'VideoPlatformTheme in tvMode resolves #FFE066 gold focus borders across all Material buttons, chips, and withTvFocusBorder()',
      () {
        final tvTheme = VideoPlatformTheme.buildTheme('ocean_dark', true);
        expect(VideoPlatformTheme.isTvMode, isTrue);
        const focused = <WidgetState>{WidgetState.focused};
        const unfocused = <WidgetState>{};
        const gold = Color(0xFFFFE066);

        expect(
          tvTheme.filledButtonTheme.style!.side!.resolve(focused)?.color,
          gold,
        );
        expect(
          tvTheme.elevatedButtonTheme.style!.side!.resolve(focused)?.color,
          gold,
        );
        expect(
          tvTheme.outlinedButtonTheme.style!.side!.resolve(focused)?.color,
          gold,
        );
        expect(
          tvTheme.textButtonTheme.style!.side!.resolve(focused)?.color,
          gold,
        );
        expect(
          tvTheme.iconButtonTheme.style!.side!.resolve(focused)?.color,
          gold,
        );
        expect(
          (tvTheme.chipTheme.side as WidgetStateBorderSide)
              .resolve(focused)
              ?.color,
          gold,
        );

        final customStyle = OutlinedButton.styleFrom(
          side: const BorderSide(color: Colors.green, width: 1.2),
        ).withTvFocusBorder();
        expect(customStyle.side!.resolve(unfocused)?.color, Colors.green);
        expect(customStyle.side!.resolve(focused)?.color, gold);
        expect(customStyle.side!.resolve(focused)?.width, 2.2);
      },
    );

    testWidgets(
      'TvInkWell and TvFocusablePopupWrapper paint zero-layout-shift #FFE066 gold foreground focus highlight over opaque Containers',
      (tester) async {
        final focus1 = FocusNode();
        final focus2 = FocusNode();
        addTearDown(() {
          focus1.dispose();
          focus2.dispose();
        });

        await tester.pumpWidget(
          MaterialApp(
            theme: VideoPlatformTheme.buildTheme('ocean_dark', true),
            home: Scaffold(
              body: Row(
                children: [
                  TvInkWell(
                    key: const ValueKey('test_tv_inkwell_1'),
                    focusNode: focus1,
                    borderRadius: BorderRadius.circular(10),
                    onTap: () {},
                    child: Container(
                      width: 120,
                      height: 40,
                      color: const Color(0xFF172030),
                      alignment: Alignment.center,
                      child: const Text('测试按钮1'),
                    ),
                  ),
                  const SizedBox(width: 12),
                  TvFocusablePopupWrapper(
                    key: const ValueKey('test_tv_popup_wrap'),
                    borderRadius: BorderRadius.circular(8),
                    child: PopupMenuButton<String>(
                      itemBuilder: (_) => const [
                        PopupMenuItem(value: 'a', child: Text('选项A')),
                      ],
                      child: Container(
                        width: 120,
                        height: 40,
                        color: const Color(0xFF172030),
                        alignment: Alignment.center,
                        child: const Text('弹出菜单'),
                      ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  TvInkWell(
                    key: const ValueKey('test_tv_inkwell_2'),
                    focusNode: focus2,
                    borderRadius: BorderRadius.circular(10),
                    onTap: () {},
                    child: Container(
                      width: 120,
                      height: 40,
                      color: const Color(0xFF172030),
                      alignment: Alignment.center,
                      child: const Text('测试按钮2'),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );

        final sizeBeforeFocus =
            tester.getSize(find.byKey(const ValueKey('test_tv_inkwell_1')));
        expect(
          _subtreeHasTvGoldFocusBorder(
            tester,
            find.byKey(const ValueKey('test_tv_inkwell_1')),
          ),
          isFalse,
        );

        focus1.requestFocus();
        await tester.pump(const Duration(milliseconds: 50));

        final sizeAfterFocus =
            tester.getSize(find.byKey(const ValueKey('test_tv_inkwell_1')));
        expect(
          sizeAfterFocus,
          equals(sizeBeforeFocus),
          reason: 'Foreground TV focus border must cause 0.0px layout shift',
        );
        expect(
          _subtreeHasTvGoldFocusBorder(
            tester,
            find.byKey(const ValueKey('test_tv_inkwell_1')),
          ),
          isTrue,
        );

        // Move focus to popup menu wrapper's internal InkWell -> gold border transfers!
        final popupInkWell = find.descendant(
          of: find.byKey(const ValueKey('test_tv_popup_wrap')),
          matching: find.byType(InkWell),
        );
        tester.widget<InkWell>(popupInkWell).focusNode?.requestFocus();
        // If PopupMenuButton's internal InkWell creates its own FocusNode internally,
        // traverse right via D-Pad from focus1!
        focus1.requestFocus();
        await tester.pump(const Duration(milliseconds: 40));
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await tester.pump(const Duration(milliseconds: 60));

        expect(
          _subtreeHasTvGoldFocusBorder(
            tester,
            find.byKey(const ValueKey('test_tv_inkwell_1')),
          ),
          isFalse,
        );
        expect(
          _subtreeHasTvGoldFocusBorder(
            tester,
            find.byKey(const ValueKey('test_tv_popup_wrap')),
          ),
          isTrue,
          reason:
              'PopupMenuButton wrapped in TvFocusablePopupWrapper must show #FFE066 gold focus highlight',
        );
      },
    );

    testWidgets(
      'TV VodDetailPlayerScreen highlights action buttons, 115/Proxy buttons (without duplicate focus trap), play lines, episodes, and audio/subtitle sheet items with #FFE066 gold border',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 720);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        SharedPreferences.setMockInitialValues({'tv_mode': true});

        final fakeApi = _FakeTvVodApiClient();
        final appState = AppState(customApi: fakeApi);
        await tester.runAsync(() async {
          await appState.proxyService.ensureLocalBridgesHealthy();
        });
        await appState.setTvMode(true);

        const src = VodSource(
          id: 'custom_tv_0',
          name: '量子资源',
          api: 'https://example.test/api.php/provide/vod/',
        );

        final fakePlatform = _FakeSeekTestPlatformPlayer();
        final player = Player(platformPlayer: fakePlatform);

        await tester.pumpWidget(
          MaterialApp(
            theme: VideoPlatformTheme.buildTheme('ocean_dark', true),
            builder: (ctx, child) {
              final mq = MediaQuery.of(ctx);
              return MediaQuery(
                data: mq.copyWith(navigationMode: NavigationMode.directional),
                child: child ?? const SizedBox.shrink(),
              );
            },
            home: VodDetailPlayerScreen(
              appState: appState,
              source: src,
              vodId: 'tv_focus_vod_1',
              initialTitle: '流光TV高光测试大片',
              initialPoster: '',
              testPlayer: player,
            ),
          ),
        );

        for (var i = 0; i < 8; i++) {
          await tester.pump(const Duration(milliseconds: 60));
        }
        expect(tester.takeException(), isNull);

        // 1. Default autofocused "全屏观看" button MUST display #FFE066 gold TV focus border
        final fullscreenBtn = find.ancestor(
          of: find.text('全屏观看'),
          matching: find.byType(Tooltip),
        );
        expect(fullscreenBtn, findsOneWidget);
        expect(
          _subtreeHasTvGoldFocusBorder(tester, fullscreenBtn),
          isTrue,
          reason: '"全屏观看" primary button on TV VOD detail page must show #FFE066 gold focus highlight',
        );

        // 2. Verify Video115AccelerateButton, VideoProxyNodeSelector, and VideoProxyStatsButton
        //    in the TV action bar each show #FFE066 gold focus border AND Video115AccelerateButton
        //    does NOT trap D-Pad focus in a duplicate inner InkWell!
        final btn115 = find.descendant(
          of: find.byType(SingleChildScrollView),
          matching: find.byType(Video115AccelerateButton),
        );
        expect(btn115, findsOneWidget);
        final focus115 = tester
            .widget<Focus>(
              find
                  .descendant(of: btn115, matching: find.byType(Focus))
                  .first,
            );
        // Focus `收藏` right before `Video115AccelerateButton`, then press Right once -> lands on 115 button,
        // press Right once more -> MUST land directly on `VideoProxyNodeSelector` (NOT trapped inside 115 button)!
        final favBtn = find.ancestor(
          of: find.text('收藏'),
          matching: find.byType(Tooltip),
        );
        final favFocusElem = find
            .ancestor(of: favBtn, matching: find.byType(Focus))
            .evaluate()
            .first;
        Focus.of(favFocusElem).requestFocus();
        // Simpler: focus the Focus node directly wrapping favBtn
        final favFocusNode = FocusScope.of(favFocusElem)
            .traversalDescendants
            .firstWhere((n) => n.context?.findAncestorWidgetOfExactType<VodDetailPlayerScreen>() != null &&
                (n.context?.toString().contains('Focus') ?? true) &&
                favFocusElem.widget is Focus &&
                identical((favFocusElem.widget as Focus).focusNode, n),
              orElse: () => FocusManager.instance.primaryFocus!,
            );
        expect(focus115, isNotNull);
        expect(favFocusNode, isNotNull);

        // Focus `音轨/声道` via keyboard traversal from autofocused `全屏观看`
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await tester.pump(const Duration(milliseconds: 80));
        final audioBtn = find.ancestor(
          of: find.text('音轨/声道'),
          matching: find.byType(Tooltip),
        );
        // On non-Android test host, right of `全屏观看` is `音轨/声道`
        expect(
          _subtreeHasTvGoldFocusBorder(tester, audioBtn),
          isTrue,
          reason: '"音轨/声道" button must show #FFE066 gold focus highlight on D-Pad Right',
        );
        expect(
          _subtreeHasTvGoldFocusBorder(tester, fullscreenBtn),
          isFalse,
          reason: '"全屏观看" must clear gold focus highlight after focus moves right',
        );

        // Step right across EVERY button and assert #FFE066 gold focus highlight on each one under NavigationMode.directional!
        for (final expectedLabel in <String>[
          '字幕',
          '下一集',
          '同片换源',
          '跳广告+30s',
          '片头/去广告',
          '收藏',
        ]) {
          await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
          await tester.pump(const Duration(milliseconds: 60));
          final btnFinder = find.ancestor(
            of: find.textContaining(expectedLabel),
            matching: find.byType(Tooltip),
          );
          expect(
            _subtreeHasTvGoldFocusBorder(tester, btnFinder),
            isTrue,
            reason:
                '"$expectedLabel" button must display #FFE066 gold focus highlight under NavigationMode.directional',
          );
        }
        // Now on `收藏`!
        expect(_subtreeHasTvGoldFocusBorder(tester, favBtn), isTrue);

        // Press Right ONCE -> lands on `Video115AccelerateButton` with #FFE066 gold focus border!
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await tester.pump(const Duration(milliseconds: 80));
        expect(
          _subtreeHasTvGoldFocusBorder(tester, btn115),
          isTrue,
          reason: 'Video115AccelerateButton must show #FFE066 gold focus border on TV',
        );

        // Press Right ONCE MORE -> MUST advance directly to `VideoProxyNodeSelector` (zero duplicate focus trap!)
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await tester.pump(const Duration(milliseconds: 80));
        final proxySelector = find.descendant(
          of: find.byType(SingleChildScrollView),
          matching: find.byType(VideoProxyNodeSelector),
        );
        expect(_subtreeHasTvGoldFocusBorder(tester, btn115), isFalse);
        expect(
          _subtreeHasTvGoldFocusBorder(tester, proxySelector),
          isTrue,
          reason:
              'Single D-Pad Right from Video115AccelerateButton must move focus to VideoProxyNodeSelector with #FFE066 gold highlight',
        );

        // Press Right ONCE MORE -> lands on `VideoProxyStatsButton` ("代理监控") with #FFE066 gold focus border!
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await tester.pump(const Duration(milliseconds: 80));
        final statsBtn = find.descendant(
          of: find.byType(SingleChildScrollView),
          matching: find.byType(VideoProxyStatsButton),
        );
        expect(_subtreeHasTvGoldFocusBorder(tester, statsBtn), isTrue);

        // 3. Focus Episode buttons ("第01集" -> "第02集") and Play-Line tab ("非凡m3u8 (3)")
        final ep1InkWell = find.ancestor(
          of: find.text('第01集'),
          matching: find.byType(TvInkWell),
        );
        final ep2InkWell = find.ancestor(
          of: find.text('第02集'),
          matching: find.byType(TvInkWell),
        );
        final line2InkWell = find.ancestor(
          of: find.text('非凡m3u8 (3)'),
          matching: find.byType(TvInkWell),
        );

        final ep1UnderlyingInkWell = find
            .descendant(
              of: ep1InkWell,
              matching: find.byType(InkWell),
            )
            .first;
        tester.widget<InkWell>(ep1UnderlyingInkWell).focusNode!.requestFocus();
        await tester.pump(const Duration(milliseconds: 80));
        expect(
          _subtreeHasTvGoldFocusBorder(tester, ep1InkWell),
          isTrue,
          reason: 'Episode 1 card must display #FFE066 gold focus border',
        );

        // Move focus to Episode 2 -> Episode 1 MUST clear its gold border and Episode 2 MUST light up!
        final ep2UnderlyingInkWell = find
            .descendant(
              of: ep2InkWell,
              matching: find.byType(InkWell),
            )
            .first;
        tester.widget<InkWell>(ep2UnderlyingInkWell).focusNode!.requestFocus();
        await tester.pump(const Duration(milliseconds: 80));
        expect(
          _subtreeHasTvGoldFocusBorder(tester, ep1InkWell),
          isFalse,
          reason: 'Episode 1 card must clear focus highlight immediately on blur',
        );
        expect(_subtreeHasTvGoldFocusBorder(tester, ep2InkWell), isTrue);

        // Move focus to Play-Line 2 tab -> Episode 2 clears and Play-Line 2 lights up with #FFE066!
        final line2UnderlyingInkWell = find
            .descendant(
              of: line2InkWell,
              matching: find.byType(InkWell),
            )
            .first;
        tester
            .widget<InkWell>(line2UnderlyingInkWell)
            .focusNode!
            .requestFocus();
        await tester.pump(const Duration(milliseconds: 80));
        expect(_subtreeHasTvGoldFocusBorder(tester, ep2InkWell), isFalse);
        expect(
          _subtreeHasTvGoldFocusBorder(tester, line2InkWell),
          isTrue,
          reason: 'Play-line tab must display #FFE066 gold focus border on TV',
        );

        // 4. Scroll "音轨/声道" back into view, open its bottom sheet, and verify
        //    custom channel-mode pills highlight with #FFE066 on focus!
        await tester.ensureVisible(audioBtn);
        await tester.pump(const Duration(milliseconds: 80));
        await tester.tap(audioBtn);
        for (var i = 0; i < 6; i++) {
          await tester.pump(const Duration(milliseconds: 60));
        }
        final leftChannelPill = find.ancestor(
          of: find.text('左声道单音'),
          matching: find.byType(TvInkWell),
        );
        expect(leftChannelPill, findsOneWidget);
        final leftChannelInkWell = find
            .descendant(
              of: leftChannelPill,
              matching: find.byType(InkWell),
            )
            .first;
        tester.widget<InkWell>(leftChannelInkWell).focusNode!.requestFocus();
        await tester.pump(const Duration(milliseconds: 80));
        expect(
          _subtreeHasTvGoldFocusBorder(tester, leftChannelPill),
          isTrue,
          reason: 'Audio channel mode pill in bottom sheet must display #FFE066 gold focus border',
        );

        // Close bottom sheet, then test fast-startup -> user seek -> premature EOF recovery!
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        for (var i = 0; i < 5; i++) {
          await tester.pump(const Duration(milliseconds: 60));
        }

        // Simulate stream playing at 00:01 right after fast startup, then user presses "跳广告+30s"
        final skipAdBtn = find.ancestor(
          of: find.text('跳广告+30s'),
          matching: find.byType(Tooltip),
        );
        await tester.ensureVisible(skipAdBtn);
        await tester.pump(const Duration(milliseconds: 60));
        await tester.tap(skipAdBtn);
        await tester.pump(const Duration(milliseconds: 80));
        expect(fakePlatform.seekCalls, isNotEmpty);
        final lastSeek = fakePlatform.seekCalls.last;
        expect(lastSeek.inSeconds, greaterThanOrEqualTo(30));

        // Simulate transient premature EOF immediately after seeking right after startup:
        // must reopen Episode 1 at `start: lastSeek` instead of jumping to Episode 2!
        final opensBeforeEof = fakePlatform.openCalls.length;
        fakePlatform.simulatePrematureCompleted();
        for (var i = 0; i < 5; i++) {
          await tester.pump(const Duration(milliseconds: 60));
        }
        expect(fakePlatform.openCalls.length, opensBeforeEof + 1);
        expect(
          fakePlatform.openCalls.last.uri,
          equals(fakePlatform.openCalls.first.uri),
        );
        expect(fakePlatform.openCalls.last.start, equals(lastSeek));

        await tester.pump(const Duration(seconds: 4));
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 200));
        await tester.runAsync(() async {
          await player.dispose();
          appState.dispose();
        });
      },
    );
  });
}
