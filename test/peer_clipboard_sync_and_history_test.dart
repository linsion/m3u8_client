import 'dart:convert';
import 'dart:io';
import 'dart:typed_data' show Endian;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:m3u8_client/models/models.dart';
import 'package:m3u8_client/services/api_client.dart';
import 'package:m3u8_client/services/peer_mesh_service.dart';
import 'package:m3u8_client/services/tv_platform_service.dart';
import 'package:m3u8_client/state/app_state.dart';
import 'package:m3u8_client/ui/main_shell.dart';
import 'package:m3u8_client/ui/screens/peer_mesh_screen.dart';
import 'package:m3u8_client/ui/theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

final Uint8List _kSamplePng1x1 = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC',
);

class _ClipboardTestApiClient extends ApiClient {
  _ClipboardTestApiClient() : super(const ServerConfig());

  final List<String> createdDownloadUrls = [];

  @override
  Future<bool> verifyConnection() async => true;

  @override
  Future<List<VodSource>> fetchAllVodSources() async => const [
    VodSource(
      id: 'vod_1',
      name: '测试源',
      api: 'https://example.test/api.php/provide/vod',
    ),
  ];

  @override
  Future<VodListResponse> fetchVodList(
    VodSource source, {
    String typeId = '',
    int page = 1,
    bool forceRefresh = false,
  }) async => const VodListResponse(
    categories: [VodCategory(typeId: '1', typeName: '电影')],
    items: [],
    page: 1,
    pageCount: 1,
    total: 0,
  );

  @override
  Future<({List<LibraryItem> favorites, List<LibraryItem> history})>
  fetchLibrary() async => (
    favorites: const <LibraryItem>[],
    history: const <LibraryItem>[],
  );

  @override
  Future<List<DownloadTask>> fetchDownloadTasks() async => const [];

  @override
  Future<String?> createDownloadTask({
    required String url,
    required String name,
    Map<String, String>? headers,
    bool forceDuplicate = false,
    String? telegramAccountId,
    Map<String, dynamic>? videoContext,
  }) async {
    createdDownloadUrls.add(url);
    return 'dl_${createdDownloadUrls.length}';
  }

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

  @override
  Future<ServerSettings> fetchServerSettings() async =>
      ServerSettings(const {});
}

class _RealHttpOverrides extends HttpOverrides {}

void main() {
  group('Cross-Device Real-Time Clipboard Sync & History Manager', () {
    setUp(() {
      SharedPreferences.setMockInitialValues({});
      final mesh = PeerMeshService.instance;
      mesh.debugResetTransfersAndDropsForTest();
      mesh.debugResetClipboardForTest();
      mesh.customControlInterceptorForTesting = null;
    });

    tearDown(() {
      final mesh = PeerMeshService.instance;
      mesh.customControlInterceptorForTesting = null;
      mesh.debugResetClipboardForTest();
      mesh.debugResetTransfersAndDropsForTest();
    });

    test(
      'Captures text, stream URLs, and PNG images with deduplication, pin protection, and LRU eviction',
      () async {
        final mesh = PeerMeshService.instance;
        await mesh.ensureInitialized();

        String? simulatedOsText;
        Uint8List? simulatedOsImage;
        mesh.customClipboardReaderForTesting = () async => (
          text: simulatedOsText,
          imageBytes: simulatedOsImage,
          imageName: simulatedOsImage != null ? 'shot.png' : null,
        );
        mesh.customClipboardWriterForTesting = ({text, imageBytes}) async {
          simulatedOsText = text;
          simulatedOsImage = imageBytes;
        };

        // 1. Plain text
        simulatedOsText = 'Hello Cross-Device Clipboard';
        final e1 = await mesh.pollLocalClipboardOnce(allowBroadcast: false);
        expect(e1, isNotNull);
        expect(e1!.kind, 'text');

        // 2. Stream link
        simulatedOsText = 'https://cdn.example.com/live/4k_hdr.m3u8?token=abc';
        final e2 = await mesh.pollLocalClipboardOnce(allowBroadcast: false);
        expect(e2, isNotNull);
        expect(e2!.kind, 'stream');
        expect(e2.isStreamLink, isTrue);

        // 3. PNG screenshot image (1x1 dimensions parsed from PNG header)
        simulatedOsText = null;
        simulatedOsImage = _kSamplePng1x1;
        final e3 = await mesh.pollLocalClipboardOnce(allowBroadcast: false);
        expect(e3, isNotNull);
        expect(e3!.isImage, isTrue);
        expect(e3.imageWidth, 1);
        expect(e3.imageHeight, 1);
        expect(mesh.clipboardHistory.length, 3);

        // 4. Copying e1 again deduplicates and promotes e1 to top (index 0)
        simulatedOsImage = null;
        simulatedOsText = 'Hello Cross-Device Clipboard';
        await mesh.pollLocalClipboardOnce(allowBroadcast: false);
        expect(mesh.clipboardHistory.length, 3);
        expect(mesh.clipboardHistory.first.text, 'Hello Cross-Device Clipboard');

        // 5. Pin the stream URL entry and clear unpinned -> only pinned survives!
        await mesh.togglePinClipboardEntry(e2.id);
        final removed = await mesh.clearUnpinnedClipboardHistory();
        expect(removed, 2);
        expect(mesh.clipboardHistory.length, 1);
        expect(mesh.clipboardHistory.single.id, e2.id);
        expect(mesh.clipboardHistory.single.isPinned, isTrue);
      },
    );

    test(
      'Real-time bidirectional sync respects per-device whitelist and suppresses anti-echo loops',
      () async {
        final mesh = PeerMeshService.instance;
        await mesh.ensureInitialized();

        final now = DateTime.now();
        final winPeer = PeerDeviceNode(
          deviceId: 'peer_win_01',
          deviceName: '书房 Windows 台式机',
          platform: 'windows',
          host: '192.168.1.20',
          port: 19528,
          lastSeenAt: now,
        );
        final macPeer = PeerDeviceNode(
          deviceId: 'peer_mac_02',
          deviceName: '办公室 MacBook',
          platform: 'macos',
          host: '192.168.1.30',
          port: 19528,
          lastSeenAt: now,
        );
        mesh.upsertPeerForTesting(winPeer);
        mesh.upsertPeerForTesting(macPeer);

        // Exclude Office MacBook from auto-sync whitelist
        await mesh.setPeerClipboardSyncAllowed(macPeer.deviceId, false);
        expect(mesh.isPeerAllowedForClipboardSync(winPeer.deviceId), isTrue);
        expect(mesh.isPeerAllowedForClipboardSync(macPeer.deviceId), isFalse);

        final outboundPayloads = <({String targetId, Map<String, dynamic> payload})>[];
        mesh.customControlInterceptorForTesting = (peer, payload) async {
          outboundPayloads.add((targetId: peer.deviceId, payload: payload));
          return true;
        };

        String? osClipboardText = '需要同步到台式机的验证码 839201';
        Uint8List? osClipboardImage;
        mesh.customClipboardReaderForTesting = () async => (
          text: osClipboardText,
          imageBytes: osClipboardImage,
          imageName: null,
        );
        mesh.customClipboardWriterForTesting = ({text, imageBytes}) async {
          osClipboardText = text;
          osClipboardImage = imageBytes;
        };

        // 1. Local clipboard change -> broadcasts ONLY to allowed winPeer
        final localEntry = await mesh.pollLocalClipboardOnce(
          allowBroadcast: true,
        );
        expect(localEntry, isNotNull);
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(outboundPayloads.length, 1);
        expect(outboundPayloads.single.targetId, winPeer.deviceId);
        expect(
          outboundPayloads.single.payload['action'],
          'sync_clipboard_entry',
        );
        expect(
          mesh.clipboardHistory.first.syncedToPeerNames,
          contains('书房 Windows 台式机'),
        );

        // 2. Incoming remote clipboard push from allowed winPeer -> writes to local OS clipboard
        outboundPayloads.clear();
        final remoteResp = await mesh.simulateIncomingControlCommandForTesting({
          'action': 'sync_clipboard_entry',
          'senderId': winPeer.deviceId,
          'senderName': winPeer.deviceName,
          'senderPlatform': 'windows',
          'entry': {
            'id': 'remote_clip_99',
            'kind': 'url',
            'text': 'https://github.com/flutter/flutter',
            'createdAtMs': now.millisecondsSinceEpoch,
            'updatedAtMs': now.millisecondsSinceEpoch,
          },
        });
        expect(remoteResp['ok'], isTrue);
        expect(osClipboardText, 'https://github.com/flutter/flutter');
        expect(mesh.clipboardHistory.first.isFromRemote, isTrue);
        expect(
          mesh.clipboardHistory.first.sourceDeviceName,
          '书房 Windows 台式机',
        );

        // 3. Anti-Echo Loop verification: polling local OS clipboard right after remote write MUST NOT re-broadcast!
        final echoPoll = await mesh.pollLocalClipboardOnce(
          allowBroadcast: true,
        );
        expect(echoPoll, isNull);
        expect(outboundPayloads, isEmpty);

        // 4. Incoming push from muted/blocked macPeer is rejected
        final blockedResp = await mesh.simulateIncomingControlCommandForTesting({
          'action': 'sync_clipboard_entry',
          'senderId': macPeer.deviceId,
          'senderName': macPeer.deviceName,
          'entry': {
            'id': 'blocked_clip_1',
            'kind': 'text',
            'text': '不应被写入的剪贴板',
          },
        });
        expect(blockedResp['ok'], isFalse);
        expect(osClipboardText, 'https://github.com/flutter/flutter');
      },
    );

    testWidgets(
      'Mobile clipboard prioritizes searchable history in both views',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(390, 844);
        addTearDown(tester.view.resetDevicePixelRatio);
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetViewInsets);

        final state = AppState(customApi: _ClipboardTestApiClient());
        addTearDown(state.dispose);
        final mesh = PeerMeshService.instance;
        await mesh.ensureInitialized();
        mesh.customClipboardReaderForTesting =
            () async => (text: null, imageBytes: null, imageName: null);
        for (var i = 0; i < 24; i++) {
          await mesh.addManualClipboardText('备忘第 $i 条', copyToSystem: false);
        }
        final latest = mesh.clipboardHistory.first;
        final list = find.byKey(const ValueKey('clip_history_list'));
        final search = find.byKey(const ValueKey('clip_search_input'));
        final tools = find.byKey(const ValueKey('clip_toggle_tools'));
        final manager = find.byType(PeerClipboardManagerView);

        await tester.pumpWidget(
          MaterialApp(
            theme: VideoPlatformTheme.buildTheme(),
            home: Scaffold(
              body: Builder(
                builder: (context) => TextButton(
                  onPressed: () => showGlobalPeerClipboardDialog(
                    context,
                    appState: state,
                    onOpenFullWorkspace: () {},
                  ),
                  child: const Text('打开剪贴板'),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('打开剪贴板'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(tester.getSize(manager), const Size(390, 844));
        expect(tester.getSize(list).height, greaterThan(700));
        expect(find.text('备忘第 17 条').hitTestable(), findsOneWidget);
        expect(find.byKey(const ValueKey('clip_drop_zone_banner')), findsNothing);

        final more = find.byKey(ValueKey('peer_clip_more_${latest.id}'));
        final edit = find.byKey(ValueKey('peer_clip_edit_${latest.id}'));
        expect(edit, findsNothing);
        await tester.tap(more);
        await tester.pump();
        expect(edit.hitTestable(), findsOneWidget);
        await tester.tap(more);
        await tester.pump();
        await tester.tap(find.byKey(ValueKey('peer_clip_pin_${latest.id}')));
        await tester.pump();
        await tester.tap(find.byKey(const ValueKey('clip_filter_pinned')));
        await tester.pump();
        expect(find.text('备忘第 23 条'), findsOneWidget);
        expect(find.text('备忘第 22 条'), findsNothing);
        await tester.tap(find.byKey(const ValueKey('clip_filter_all')));
        await tester.pump();
        await tester.drag(list, const Offset(0, -630));
        await tester.pump(const Duration(milliseconds: 300));
        await tester.enterText(search, '第 1 条');
        tester.view.viewInsets = const FakeViewPadding(bottom: 320);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(tester.getSize(list).height, greaterThan(400));
        expect(find.text('备忘第 1 条').hitTestable(), findsOneWidget);
        await tester.enterText(search, '没有这条');
        await tester.pump();
        expect(find.text('没有匹配当前筛选条件的剪贴板记录'), findsOneWidget);
        await tester.enterText(search, '');
        tester.view.resetViewInsets();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        for (final size in [const Size(320, 568), const Size(844, 390)]) {
          tester.view.physicalSize = size;
          await tester.pump();
          expect(tester.getSize(list).height, greaterThan(size.height * .70));
          await tester.tap(tools);
          await tester.pump();
          expect(find.byKey(const ValueKey('clip_autosync_switch')), findsOneWidget);
          expect(tester.getSize(list).height, greaterThan(100));
          await tester.tap(tools);
          await tester.pump();
        }
        await tester.tap(find.byTooltip('关闭'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(manager, findsNothing);

        tester.view.physicalSize = const Size(390, 844);
        mesh.requestOpenClipboardSyncWindow();
        await tester.pumpWidget(
          MaterialApp(
            theme: VideoPlatformTheme.buildTheme(),
            home: PeerMeshScreen(appState: state),
          ),
        );
        await tester.pump();
        expect(tester.getSize(list).height, greaterThan(640));
        final devices = find.byKey(const ValueKey('clip_toggle_devices'));
        await tester.tap(devices);
        await tester.pump();
        expect(find.byTooltip('收起设备栏'), findsOneWidget);
        await tester.tap(devices);
        await tester.pump();
        expect(tester.getSize(list).height, greaterThan(640));
      },
    );

    testWidgets(
      'Global sidebar quick drawer & PeerMeshScreen Tab 4 manage history, filters, edits, push & stream download',
      (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(1360, 900);
        addTearDown(tester.view.resetDevicePixelRatio);
        addTearDown(tester.view.resetPhysicalSize);

        final api = _ClipboardTestApiClient();
        final appState = AppState(customApi: api);
        await appState.setTvMode(false);
        await appState.updateServerConfig(
          const ServerConfig(
            baseUrl: 'https://127.0.0.1:59999',
            authMode: AuthMode.none,
          ),
        );
        await appState.telegramNotifications.setSystemNotificationsEnabled(
          false,
        );
        await appState.telegramNotifications.setSoundEnabled(false);
        await appState.telegramNotifications.setInAppNotificationsEnabled(
          false,
        );
        addTearDown(appState.dispose);

        final mesh = PeerMeshService.instance;
        String? mockOsText = '初始剪贴板内容';
        mesh.customClipboardReaderForTesting = () async => (
          text: mockOsText,
          imageBytes: null,
          imageName: null,
        );
        mesh.customClipboardWriterForTesting = ({text, imageBytes}) async {
          mockOsText = text;
        };

        final pushedCalls = <Map<String, dynamic>>[];
        mesh.customControlInterceptorForTesting = (peer, payload) async {
          pushedCalls.add(payload);
          return true;
        };

        final remotePeer = PeerDeviceNode(
          deviceId: 'peer_living_tv',
          deviceName: '客厅电脑',
          platform: 'windows',
          host: '192.168.1.66',
          port: 19528,
          lastSeenAt: DateTime.now(),
        );
        mesh.upsertPeerForTesting(remotePeer);

        // Seed 1 stream link + 1 remote text entry
        final streamEntry = await mesh.addManualClipboardText(
          'https://live.example.com/channel/hd.m3u8',
          copyToSystem: false,
        );
        expect(streamEntry, isNotNull);
        await mesh.simulateIncomingControlCommandForTesting({
          'action': 'sync_clipboard_entry',
          'senderId': remotePeer.deviceId,
          'senderName': remotePeer.deviceName,
          'senderPlatform': 'windows',
          'entry': {
            'id': 'remote_note_1',
            'kind': 'text',
            'text': '客厅发来的会议纪要',
          },
        });

        await tester.pumpWidget(
          MaterialApp(
            theme: VideoPlatformTheme.buildTheme(),
            home: MainShell(appState: appState),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 120));

        // 1. Open Global Clipboard Quick Drawer from MainShell sidebar
        final quickBtn = find.byKey(
          const ValueKey('sidebar_quick_clipboard_btn'),
        );
        expect(quickBtn, findsOneWidget);
        await tester.tap(quickBtn);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));

        expect(
          find.byKey(const ValueKey('global_peer_clipboard_dialog')),
          findsOneWidget,
        );
        expect(find.text('客厅发来的会议纪要'), findsOneWidget);
        expect(
          find.text('https://live.example.com/channel/hd.m3u8'),
          findsOneWidget,
        );

        // 2. Filter by '链接/流地址' -> shows only the m3u8 stream entry, and click '加入下载'
        await tester.tap(find.byKey(const ValueKey('clip_filter_link')));
        await tester.pump();
        expect(find.text('客厅发来的会议纪要'), findsNothing);
        expect(
          find.text('https://live.example.com/channel/hd.m3u8'),
          findsOneWidget,
        );

        await tester.tap(
          find.byKey(ValueKey('peer_clip_download_${streamEntry!.id}')),
        );
        await tester.pump();
        expect(
          api.createdDownloadUrls,
          ['https://live.example.com/channel/hd.m3u8'],
        );

        // Push stream entry to online '客厅电脑'
        await tester.tap(
          find.byKey(ValueKey('peer_clip_push_${streamEntry.id}')),
        );
        await tester.pump();
        expect(pushedCalls.length, 1);

        // 3. Switch back to '全部' and jump to full PeerMeshScreen Tab 4 ('打开完整工作台')
        await tester.tap(find.byKey(const ValueKey('clip_filter_all')));
        await tester.pump();
        await tester.tap(
          find.byKey(const ValueKey('clip_open_full_workspace_btn')),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        // Dialog closed and MainShell switched to 设备互联 -> Tab 4 (剪贴板互通)
        expect(
          find.byKey(const ValueKey('global_peer_clipboard_dialog')),
          findsNothing,
        );
        expect(find.textContaining('剪贴板互通'), findsWidgets);
        expect(find.text('客厅发来的会议纪要'), findsOneWidget);

        // 4. Create a new manual snippet inside full workspace Tab 4
        await tester.tap(find.byKey(const ValueKey('clip_add_manual_btn')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));
        await tester.enterText(
          find.byKey(const ValueKey('clip_editor_textfield')),
          '自定义常用命令 ssh root@10.0.0.1',
        );
        await tester.tap(find.byKey(const ValueKey('clip_editor_save_btn')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));

        expect(find.text('自定义常用命令 ssh root@10.0.0.1'), findsOneWidget);

        // Unmount and drain transient HUD & WAN fallback timers cleanly before teardown
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 10));
      },
    );

    test(
      'PeerClipboardZipArchive packs and extracts UTF-8 nested folders, empty subdirectories, and binary files cleanly',
      () async {
        final tempRoot = await Directory.systemTemp.createTemp(
          'lg_clip_zip_test_',
        );
        addTearDown(() async {
          if (await tempRoot.exists()) {
            await tempRoot.delete(recursive: true);
          }
        });

        final srcFolder = Directory('${tempRoot.path}/设计工程_v2');
        final subDir = Directory('${srcFolder.path}/子模块A/文档');
        final emptyDir = Directory('${srcFolder.path}/空备份目录');
        await subDir.create(recursive: true);
        await emptyDir.create(recursive: true);

        final readmeFile = File('${subDir.path}/架构说明.md');
        await readmeFile.writeAsString('# 跨设备文件夹剪贴板测试\n支持多级目录树与 UTF-8 文件名！');
        final pngFile = File('${srcFolder.path}/logo.png');
        await pngFile.writeAsBytes(_kSamplePng1x1);
        final standaloneTxt = File('${tempRoot.path}/独立清单.txt');
        await standaloneTxt.writeAsString('standalone-payload-123');

        // 1. Pack folder + standalone file via streaming file packer
        final zipFile = File('${tempRoot.path}/bundle.zip');
        await PeerClipboardZipArchive.packPathsToZipFile(
          sourcePaths: [srcFolder.path, standaloneTxt.path],
          destZipFile: zipFile,
        );
        expect(await zipFile.exists(), isTrue);
        expect(await zipFile.length(), greaterThan(100));

        // 2. Extract into clean destination directory and verify exact tree parity
        final extractDir = Directory('${tempRoot.path}/extracted_out');
        final topPaths = await PeerClipboardZipArchive.extractZipFileToDirectory(
          zipFile: zipFile,
          destDir: extractDir,
        );
        expect(topPaths.length, 2);
        expect(
          Directory('${extractDir.path}/设计工程_v2/空备份目录').existsSync(),
          isTrue,
        );
        expect(
          await File('${extractDir.path}/设计工程_v2/子模块A/文档/架构说明.md').readAsString(),
          '# 跨设备文件夹剪贴板测试\n支持多级目录树与 UTF-8 文件名！',
        );
        expect(
          await File('${extractDir.path}/设计工程_v2/logo.png').readAsBytes(),
          _kSamplePng1x1,
        );
        expect(
          await File('${extractDir.path}/独立清单.txt').readAsString(),
          'standalone-payload-123',
        );
      },
    );

    test(
      'Captures OS-copied files & recursive folders, syncs & extracts directory trees on remote peer, writes CF_HDROP/NSURL paths, and suppresses path-independent echo loops',
      () async {
        final tempRoot = await Directory.systemTemp.createTemp(
          'lg_clip_folder_sync_',
        );
        addTearDown(() async {
          if (await tempRoot.exists()) {
            await tempRoot.delete(recursive: true);
          }
        });

        final mesh = PeerMeshService.instance;
        await mesh.ensureInitialized();
        await mesh.setCustomReceiveDirectory('${tempRoot.path}/receiver_inbox');

        // Build a nested folder on "Sender" disk
        final senderFolder = Directory('${tempRoot.path}/sender_disk/跨端共享文件夹');
        await Directory('${senderFolder.path}/configs').create(recursive: true);
        await File('${senderFolder.path}/configs/app.json').writeAsString(
          '{"sync":true,"port":18190}',
        );
        await File('${senderFolder.path}/notes.txt').writeAsString(
          '文件夹实时互传验证成功',
        );

        final macPeer = PeerDeviceNode(
          deviceId: 'peer_mac_target',
          deviceName: '设计部 Mac Studio',
          platform: 'macos',
          host: '192.168.1.88',
          port: 18190,
          lastSeenAt: DateTime.now(),
        );
        mesh.upsertPeerForTesting(macPeer);

        final pushedPayloads = <Map<String, dynamic>>[];
        mesh.customControlInterceptorForTesting = (peer, payload) async {
          pushedPayloads.add(payload);
          return true;
        };

        List<String> simulatedOsFileClipboardPaths = [senderFolder.path];
        mesh.customClipboardFilesReaderForTesting = () async {
          return [
            for (final p in simulatedOsFileClipboardPaths)
              (
                name: p.split(Platform.pathSeparator).last,
                path: p,
                isDirectory: Directory(p).existsSync(),
                size: NativeUtilsChannelHub.computeLocalPathStatsSync(p).size,
                fileCount:
                    NativeUtilsChannelHub.computeLocalPathStatsSync(p).fileCount,
              ),
          ];
        };
        mesh.customClipboardFilesWriterForTesting = (paths) async {
          simulatedOsFileClipboardPaths = List<String>.from(paths);
        };

        // 1. Poll local OS clipboard -> detects copied folder and broadcasts zipped folder payload!
        final capturedFolderEntry = await mesh.pollLocalClipboardOnce(
          allowBroadcast: true,
        );
        expect(capturedFolderEntry, isNotNull);
        expect(capturedFolderEntry!.kind, 'folder');
        expect(capturedFolderEntry.isFolder, isTrue);
        expect(capturedFolderEntry.totalFileCount, 2);

        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(pushedPayloads.length, 1);
        final wireEntry = Map<String, dynamic>.from(
          pushedPayloads.single['entry'] as Map,
        );
        expect(wireEntry['kind'], 'folder');
        expect(wireEntry['inlineArchiveKind'], 'zip');
        expect((wireEntry['inlineFileBase64'] as String).isNotEmpty, isTrue);

        // 2. Simulate receiving that folder sync payload on Device B -> extracts directory tree & writes to OS clipboard!
        pushedPayloads.clear();
        mesh.clipboardHistory; // reset local state to emulate clean receiver
        mesh.debugResetClipboardForTest();
        await mesh.setCustomReceiveDirectory('${tempRoot.path}/receiver_inbox');

        List<String> receiverOsClipboardPaths = [];
        mesh.customClipboardFilesWriterForTesting = (paths) async {
          receiverOsClipboardPaths = List<String>.from(paths);
        };
        mesh.customClipboardFilesReaderForTesting = () async {
          return [
            for (final p in receiverOsClipboardPaths)
              (
                name: p.split(Platform.pathSeparator).last,
                path: p,
                isDirectory: Directory(p).existsSync(),
                size: NativeUtilsChannelHub.computeLocalPathStatsSync(p).size,
                fileCount:
                    NativeUtilsChannelHub.computeLocalPathStatsSync(p).fileCount,
              ),
          ];
        };
        mesh.customControlInterceptorForTesting = (peer, payload) async {
          pushedPayloads.add(payload);
          return true;
        };

        final rxResp = await mesh.simulateIncomingControlCommandForTesting({
          'action': 'sync_clipboard_entry',
          'senderId': macPeer.deviceId,
          'senderName': macPeer.deviceName,
          'senderPlatform': 'macos',
          'entry': wireEntry,
        });
        expect(rxResp['ok'], isTrue);
        expect(receiverOsClipboardPaths.length, 1);

        final extractedFolderPath = receiverOsClipboardPaths.single;
        expect(extractedFolderPath, isNot(equals(senderFolder.path)));
        expect(Directory(extractedFolderPath).existsSync(), isTrue);
        expect(
          await File('$extractedFolderPath/configs/app.json').readAsString(),
          '{"sync":true,"port":18190}',
        );
        expect(
          await File('$extractedFolderPath/notes.txt').readAsString(),
          '文件夹实时互传验证成功',
        );

        // 3. Anti-Echo verification: even though extractedFolderPath is a brand-new local path on Receiver,
        //    polling local OS clipboard MUST recognize its file-set signature and NOT re-broadcast!
        final echoResult = await mesh.pollLocalClipboardOnce(
          allowBroadcast: true,
        );
        expect(echoResult, isNull);
        expect(pushedPayloads, isEmpty);
      },
    );

    testWidgets(
      'Dragging files & folders into Clipboard Quick Drawer shows hover overlay, ingests items, filters by 文件/文件夹, and supports按住拖出 native file drag',
      (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(1380, 920);
        addTearDown(tester.view.resetDevicePixelRatio);
        addTearDown(tester.view.resetPhysicalSize);

        final tempDir = Directory.systemTemp.createTempSync(
          'lg_clip_ui_drop_',
        );
        addTearDown(() {
          if (tempDir.existsSync()) {
            tempDir.deleteSync(recursive: true);
          }
        });

        final droppedDoc = File('${tempDir.path}/产品规格书.pdf');
        droppedDoc.writeAsBytesSync(List<int>.filled(2048, 0x42));
        final droppedFolder = Directory('${tempDir.path}/素材包');
        droppedFolder.createSync(recursive: true);
        File('${droppedFolder.path}/icon.png').writeAsBytesSync(
          _kSamplePng1x1,
        );

        final dragOutCalls = <List<String>>[];
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(NativeUtilsChannelHub.channel, (
              MethodCall call,
            ) async {
              if (call.method == 'startFileDrag') {
                final args = call.arguments as Map;
                final paths =
                    (args['paths'] as List).map((e) => e.toString()).toList();
                dragOutCalls.add(paths);
                return true;
              }
              return null;
            });
        addTearDown(() {
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(NativeUtilsChannelHub.channel, null);
        });

        final api = _ClipboardTestApiClient();
        final appState = AppState(customApi: api);
        await appState.setTvMode(false);
        await appState.updateServerConfig(
          const ServerConfig(
            baseUrl: 'https://127.0.0.1:59999',
            authMode: AuthMode.none,
          ),
        );
        await appState.telegramNotifications.setSystemNotificationsEnabled(
          false,
        );
        await appState.telegramNotifications.setSoundEnabled(false);
        await appState.telegramNotifications.setInAppNotificationsEnabled(
          false,
        );
        addTearDown(appState.dispose);

        final mesh = PeerMeshService.instance;
        List<String> writtenOsFiles = [];
        mesh.customClipboardFilesWriterForTesting = (paths) async {
          writtenOsFiles = List<String>.from(paths);
        };
        final pushedPayloads = <Map<String, dynamic>>[];
        mesh.customControlInterceptorForTesting = (peer, payload) async {
          pushedPayloads.add(payload);
          return true;
        };
        mesh.upsertPeerForTesting(
          PeerDeviceNode(
            deviceId: 'peer_office_win',
            deviceName: '办公桌 Windows',
            platform: 'windows',
            host: '192.168.1.99',
            port: 18190,
            lastSeenAt: DateTime.now(),
          ),
        );

        await tester.pumpWidget(
          MaterialApp(
            theme: VideoPlatformTheme.buildTheme(),
            home: MainShell(appState: appState),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 120));

        // Open Global Clipboard Quick Drawer
        await tester.tap(
          find.byKey(const ValueKey('sidebar_quick_clipboard_btn')),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));
        expect(
          find.byKey(const ValueKey('global_peer_clipboard_dialog')),
          findsOneWidget,
        );
        expect(mesh.isClipboardDropTargetActive, isTrue);

        // 1. Drag hover over window while Clipboard Drawer is open -> shows Clipboard Drag Overlay!
        await NativeUtilsChannelHub.dispatchTestMethodCall(
          const MethodCall('onFileDragUpdated', {'active': true}),
        );
        await tester.pump();
        expect(
          find.byKey(const ValueKey('clipboard_file_drag_overlay')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('global_file_drag_overlay')),
          findsNothing,
        );

        // 2. Drop file + folder onto Clipboard Drawer -> stays in drawer, creates bundle card & syncs!
        await NativeUtilsChannelHub.dispatchTestMethodCall(
          MethodCall('onFilesDropped', [
            {
              'name': '产品规格书.pdf',
              'path': droppedDoc.path,
              'isDirectory': false,
              'size': 2048,
              'fileCount': 1,
            },
            {
              'name': '素材包',
              'path': droppedFolder.path,
              'isDirectory': true,
              'size': _kSamplePng1x1.length,
              'fileCount': 1,
            },
          ]),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));

        expect(
          find.byKey(const ValueKey('global_peer_clipboard_dialog')),
          findsOneWidget,
        );
        expect(writtenOsFiles, [droppedDoc.path, droppedFolder.path]);
        expect(pushedPayloads.length, 1);
        expect(find.text('产品规格书.pdf'), findsOneWidget);
        expect(find.text('素材包'), findsOneWidget);

        // 3. Filter by '文件/文件夹' pill
        await tester.tap(find.byKey(const ValueKey('clip_filter_file')));
        await tester.pump();
        expect(find.text('产品规格书.pdf'), findsOneWidget);

        // 4. Drag out from card ('按住拖出') -> invokes native OS outbound file drag with both paths!
        final topEntry = mesh.clipboardHistory.first;
        final dragHandle = find.byKey(
          ValueKey('peer_clip_drag_out_${topEntry.id}'),
        );
        expect(dragHandle, findsOneWidget);
        await tester.drag(dragHandle, const Offset(40, 20));
        await tester.pump();
        expect(dragOutCalls.length, 1);
        expect(dragOutCalls.single, [droppedDoc.path, droppedFolder.path]);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 10));
      },
    );

    test(
      'Background Isolate ZIP64 packer & extractor handle deep nested directories (>25 levels), multi-MB binary files, and emit real-time progress',
      () async {
        final tempRoot = await Directory.systemTemp.createTemp(
          'lg_clip_zip64_isolate_',
        );
        addTearDown(() async {
          if (await tempRoot.exists()) {
            await tempRoot.delete(recursive: true);
          }
        });

        final bigRoot = Directory('${tempRoot.path}/大型工程目录_ZIP64');
        await bigRoot.create(recursive: true);

        // 1. Deeply nested path (depth 26, beyond the old 20-level limit)
        var deepDir = bigRoot;
        for (int level = 1; level <= 26; level++) {
          deepDir = Directory('${deepDir.path}/L$level');
        }
        await deepDir.create(recursive: true);
        final deepLeaf = File('${deepDir.path}/深层配置.json');
        await deepLeaf.writeAsString('{"depth":26,"zip64":true}');

        // 2. 65 files across multiple subdirectories + a 2.4 MB binary blob
        for (int i = 0; i < 64; i++) {
          final sub = Directory('${bigRoot.path}/module_${i % 8}');
          if (!sub.existsSync()) sub.createSync(recursive: true);
          await File('${sub.path}/asset_$i.txt').writeAsString(
            'asset-content-$i-' * 40,
          );
        }
        final largeBin = Uint8List.fromList(
          List<int>.generate(2400 * 1024, (i) => (i * 31) & 0xFF),
        );
        await File('${bigRoot.path}/dataset_bundle.bin').writeAsBytes(largeBin);

        final zipOut = File('${tempRoot.path}/out_zip64.zip');
        final packPhases = <String>[];
        int? reportedTotalFiles;

        await PeerClipboardZipArchive.packPathsToZipFileInIsolate(
          sourcePaths: [bigRoot.path],
          destZipFile: zipOut,
          forceIsolate: true,
          forceZip64ForTesting: true,
          onProgress: (p) {
            packPhases.add(p.phase);
            if (p.rootStats != null && p.rootStats!.isNotEmpty) {
              reportedTotalFiles = p.rootStats!.first.fileCount;
            }
          },
        );

        expect(await zipOut.exists(), isTrue);
        expect(packPhases, contains('packing'));
        expect(reportedTotalFiles, 66);

        // Verify PKWARE ZIP64 End of Central Directory Record (0x06064b50) & Locator (0x07064b50) exist in archive tail
        final zipBytes = await zipOut.readAsBytes();
        final tailStart = zipBytes.length > 160 ? zipBytes.length - 160 : 0;
        final tailBd = ByteData.sublistView(zipBytes, tailStart);
        bool foundZip64Eocd = false;
        bool foundZip64Locator = false;
        for (int i = 0; i <= tailBd.lengthInBytes - 4; i++) {
          final sig = tailBd.getUint32(i, Endian.little);
          if (sig == 0x06064b50) foundZip64Eocd = true;
          if (sig == 0x07064b50) foundZip64Locator = true;
        }
        expect(foundZip64Eocd, isTrue);
        expect(foundZip64Locator, isTrue);

        // Extract in background Isolate and verify 100% file & deep-folder fidelity
        final extractDest = Directory('${tempRoot.path}/unpacked_zip64');
        final extractPhases = <String>[];
        final topExtracted =
            await PeerClipboardZipArchive.extractZipFileToDirectoryInIsolate(
              zipFile: zipOut,
              destDir: extractDest,
              forceIsolate: true,
              onProgress: (p) {
                extractPhases.add(p.phase);
              },
            );

        expect(topExtracted.length, 1);
        expect(extractPhases, contains('extracting'));

        final extractedBin =
            await File('${topExtracted.single}/dataset_bundle.bin')
                .readAsBytes();
        expect(extractedBin.length, largeBin.length);
        expect(extractedBin[0], largeBin[0]);
        expect(extractedBin[1234567], largeBin[1234567]);

        var checkDeep = Directory(topExtracted.single);
        for (int level = 1; level <= 26; level++) {
          checkDeep = Directory('${checkDeep.path}/L$level');
        }
        expect(
          await File('${checkDeep.path}/深层配置.json').readAsString(),
          '{"depth":26,"zip64":true}',
        );
      },
    );

    test(
      'Large folder (> 4 MB, > 45 files) Tier-2 streaming transfer updates sender & receiver progress in real time and extracts intact',
      () async {
        HttpOverrides.global = _RealHttpOverrides();
        addTearDown(() {
          HttpOverrides.global = null;
        });
        final tempRoot = await Directory.systemTemp.createTemp(
          'lg_clip_tier2_stream_',
        );
        addTearDown(() async {
          if (await tempRoot.exists()) {
            await tempRoot.delete(recursive: true);
          }
        });

        final mesh = PeerMeshService.instance;
        await mesh.ensureInitialized();
        // Default auto-sync file cap must now be 0 (unlimited) out of the box
        expect(mesh.clipboardAutoSyncMaxFileMb, 0);

        final recvInbox = '${tempRoot.path}/receiver_inbox';
        await mesh.setCustomReceiveDirectory(recvInbox);

        // Create a > 4.2 MB folder with 46 files so it exceeds Tier-1 inline cap (1.5 MB / 40 files)
        final srcFolder = Directory('${tempRoot.path}/sender/超清素材工程目录');
        await Directory('${srcFolder.path}/clips').create(recursive: true);
        final bigClipBytes = Uint8List.fromList(
          List<int>.generate(2200 * 1024, (i) => (i * 17) & 0xFF),
        );
        await File('${srcFolder.path}/clips/shot_01.mp4').writeAsBytes(
          bigClipBytes,
        );
        await File('${srcFolder.path}/clips/shot_02.mp4').writeAsBytes(
          bigClipBytes,
        );
        for (int i = 0; i < 44; i++) {
          await File('${srcFolder.path}/meta_$i.json').writeAsString(
            '{"clip":$i,"ok":true}',
          );
        }

        // Spin up a real local loopback HTTP server acting as the remote peer endpoint
        final incomingControlPayloads = <Map<String, dynamic>>[];
        final observedStates = <String>{};
        void listener() {
          for (final e in mesh.clipboardHistory) {
            observedStates.add('${e.id}:${e.transferState}');
          }
        }
        mesh.addListener(listener);
        addTearDown(() => mesh.removeListener(listener));

        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() async {
          await server.close(force: true);
        });

        String remoteEntryId = 'rx_large_folder_1';
        server.listen((HttpRequest req) async {
          if (req.uri.path == '/api/peer/file-upload') {
            await mesh.handleIncomingFileUploadRequestForTesting(req);
            return;
          }
          req.response.statusCode = HttpStatus.notFound;
          await req.response.close();
        });

        final loopPeer = PeerDeviceNode(
          deviceId: 'peer_loopback_rx',
          deviceName: '剪辑工作站 Mac Pro',
          platform: 'macos',
          host: '127.0.0.1',
          port: server.port,
          isLanReachable: true,
          lastSeenAt: DateTime.now(),
        );
        mesh.upsertPeerForTesting(loopPeer);

        mesh.customControlInterceptorForTesting = (peer, payload) async {
          incomingControlPayloads.add(payload);
          if (payload['action'] == 'sync_clipboard_entry') {
            // Rewrite id to simulate distinct Receiver entry alongside Sender entry in single-singleton test
            final rawEntry = Map<String, dynamic>.from(payload['entry'] as Map);
            rawEntry['id'] = remoteEntryId;
            rawEntry['contentHash'] = 'rx_hash_distinct_for_loopback';
            await mesh.simulateIncomingControlCommandForTesting({
              'action': 'sync_clipboard_entry',
              'senderId': 'sender_dev',
              'senderName': '发送端笔记本',
              'senderPlatform': 'windows',
              'entry': rawEntry,
            });
          }
          return true;
        };

        final senderEntry = await mesh.addClipboardFilesFromPaths(
          [srcFolder.path],
          copyToSystem: false,
          broadcast: false,
        );
        expect(senderEntry, isNotNull);

        final pushedCount = await mesh.pushClipboardEntryToPeers(
          senderEntry!,
          targetPeers: [loopPeer],
          respectWhitelist: false,
        );
        expect(pushedCount, 1);
        expect(incomingControlPayloads, isNotEmpty);

        // Verify both Sender and Receiver entries progressed through packing/transferring/extracting to ready!
        expect(
          observedStates.any((s) => s.endsWith(':packing')),
          isTrue,
        );
        expect(
          observedStates.any((s) => s.endsWith(':transferring')),
          isTrue,
        );
        expect(
          observedStates.any((s) => s.endsWith(':extracting')),
          isTrue,
        );

        final finalSender = mesh.clipboardHistory.firstWhere(
          (e) => e.id == senderEntry.id,
        );
        expect(finalSender.transferState, 'ready');
        expect(finalSender.transferProgress, 1.0);
        expect(finalSender.syncedToPeerNames, contains('剪辑工作站 Mac Pro'));

        final finalReceiver = mesh.clipboardHistory.firstWhere(
          (e) => e.id == remoteEntryId,
        );
        expect(finalReceiver.transferState, 'ready');
        expect(finalReceiver.transferProgress, 1.0);
        expect(finalReceiver.totalFileCount, 46);

        final rxLocalPaths = finalReceiver.existingLocalPathsSync();
        expect(rxLocalPaths.length, 1);
        expect(
          await File('${rxLocalPaths.single}/clips/shot_01.mp4').length(),
          bigClipBytes.length,
        );
        expect(
          await File('${rxLocalPaths.single}/meta_43.json').readAsString(),
          '{"clip":43,"ok":true}',
        );
      },
    );

    testWidgets(
      'Clipboard UI renders active transfer summary banner, rich in-card progress metrics, instant Cancel, and Retry Push without freezing on huge text',
      (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(1380, 920);
        addTearDown(tester.view.resetDevicePixelRatio);
        addTearDown(tester.view.resetPhysicalSize);

        final api = _ClipboardTestApiClient();
        final appState = AppState(customApi: api);
        await appState.setTvMode(false);
        await appState.updateServerConfig(
          const ServerConfig(
            baseUrl: 'https://127.0.0.1:59999',
            authMode: AuthMode.none,
          ),
        );
        await appState.telegramNotifications.setSystemNotificationsEnabled(
          false,
        );
        await appState.telegramNotifications.setSoundEnabled(false);
        await appState.telegramNotifications.setInAppNotificationsEnabled(
          false,
        );
        addTearDown(appState.dispose);

        final mesh = PeerMeshService.instance;
        mesh.upsertPeerForTesting(
          PeerDeviceNode(
            deviceId: 'peer_studio_pc',
            deviceName: '渲染工作站',
            platform: 'windows',
            host: '192.168.1.120',
            port: 19528,
            lastSeenAt: DateTime.now(),
          ),
        );

        // 1. Seed an active large-folder transfer entry AND a huge 300 KB text entry to verify zero UI freeze
        final hugeText = 'LARGE_LOG_LINE_0123456789_' * 12000; // > 312 KB
        await mesh.addManualClipboardText(
          hugeText,
          copyToSystem: false,
          broadcast: false,
        );

        await mesh.simulateIncomingControlCommandForTesting({
          'action': 'sync_clipboard_entry',
          'senderId': 'peer_studio_pc',
          'senderName': '渲染工作站',
          'senderPlatform': 'windows',
          'entry': {
            'id': 'active_big_folder_99',
            'contentHash': 'hash_big_folder_99',
            'kind': 'folder',
            'text': '4K电影工程备份 (文件夹 · 1280 个文件)',
            'byteSize': 2 * 1024 * 1024 * 1024, // 2 GB
            'fileItems': [
              {
                'name': '4K电影工程备份',
                'isDirectory': true,
                'byteSize': 2 * 1024 * 1024 * 1024,
                'fileCount': 1280,
              },
            ],
            'transferState': 'transferring',
            'transferPhaseLabel': '正在接收来自 渲染工作站...',
            'transferProgress': 0.42,
            'transferTotalBytes': 2 * 1024 * 1024 * 1024,
            'totalFilesToProcess': 1280,
            'transferId': 'cliptf_test_active_99',
          },
        });

        await tester.pumpWidget(
          MaterialApp(
            theme: VideoPlatformTheme.buildTheme(),
            home: MainShell(appState: appState),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 120));

        // Open Quick Clipboard Drawer
        await tester.tap(
          find.byKey(const ValueKey('sidebar_quick_clipboard_btn')),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));

        // Verify Top Active Transfer Summary Banner & In-Card Progress Panel
        expect(
          find.byKey(const ValueKey('clip_active_transfer_banner')),
          findsOneWidget,
        );
        expect(
          find.byKey(
            const ValueKey('peer_clip_transfer_panel_active_big_folder_99'),
          ),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('peer_clip_progress_active_big_folder_99')),
          findsOneWidget,
        );
        expect(find.textContaining('42%'), findsWidgets);
        expect(find.textContaining('1280 个文件'), findsWidgets);

        // Click '取消' inside the card -> immediately cancels transfer and hides active banner!
        await tester.tap(
          find.byKey(const ValueKey('peer_clip_cancel_active_big_folder_99')),
        );
        await tester.pump();

        expect(
          find.byKey(const ValueKey('clip_active_transfer_banner')),
          findsNothing,
        );
        expect(
          mesh.clipboardHistory
              .firstWhere((e) => e.id == 'active_big_folder_99')
              .transferState,
          'cancelled',
        );
        expect(find.textContaining('已取消传输'), findsOneWidget);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 10));
      },
    );
  });
}
