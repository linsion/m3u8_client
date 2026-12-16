import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:m3u8_client/models/models.dart';
import 'package:m3u8_client/services/api_client.dart';
import 'package:m3u8_client/services/peer_mesh_service.dart';
import 'package:m3u8_client/state/app_state.dart';
import 'package:m3u8_client/ui/main_shell.dart';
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
  });
}
