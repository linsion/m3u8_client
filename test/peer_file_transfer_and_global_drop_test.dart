import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data' show BytesBuilder;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:m3u8_client/main.dart';
import 'package:m3u8_client/models/models.dart';
import 'package:m3u8_client/services/api_client.dart';
import 'package:m3u8_client/services/peer_mesh_service.dart';
import 'package:m3u8_client/services/tv_platform_service.dart';
import 'package:m3u8_client/state/app_state.dart';
import 'package:m3u8_client/ui/screens/telegram_screen.dart';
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
        VodCategory(typeId: '2', typeName: '电视剧'),
      ],
      items: const [
        VodItem(
          vodId: 'm1',
          vodName: '测试电影 1',
          typeName: '电影',
          vodRemarks: '4K HDR',
        ),
        VodItem(
          vodId: 'm2',
          vodName: '测试电影 2',
          typeName: '电影',
          vodRemarks: '1080P',
        ),
      ],
      page: 1,
      pageCount: 1,
      total: 2,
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

  @override
  Future<ServerSettings> fetchServerSettings() async =>
      ServerSettings(const {});
}

class _TelegramAuthorizedStubApiClient extends _StubApiClient {
  final List<({String peer, List<String> fileNames})> sentFileCalls = [];

  final List<TelegramChat> chats = const [
    TelegramChat(
      peer: 'user:1001',
      title: '测试好友',
      kind: '私聊',
      preview: '你好',
      date: 1700000010,
      readOnly: false,
      topMessageId: 101,
    ),
    TelegramChat(
      peer: 'self',
      title: '收藏夹 (Saved Messages)',
      kind: '收藏夹',
      self: true,
      readOnly: false,
      date: 1700000005,
      topMessageId: 50,
    ),
    TelegramChat(
      peer: 'channel:9001',
      title: '只读资讯频道',
      kind: '频道',
      broadcast: true,
      readOnly: true,
      date: 1700000001,
      topMessageId: 88,
    ),
  ];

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
  }) async => (chats: chats, nextCursor: '');

  @override
  Future<({List<TelegramMessage> messages, int nextOffset})>
  fetchTelegramMessages({
    required String accountId,
    required String peer,
    int offsetId = 0,
    int limit = 50,
    bool markRead = false,
  }) async => (messages: const <TelegramMessage>[], nextOffset: 0);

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
    sentFileCalls.add((
      peer: peer,
      fileNames: files.map((f) => f.name).toList(),
    ));
    onProgress?.call(100, '发送完成');
    return [
      TelegramMessage(
        id: 500 + sentFileCalls.length,
        date: 1700000100,
        sender: '我',
        text: text,
        outgoing: true,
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
}

/// Global HttpOverrides simulating an active blackhole proxy (`127.0.0.1:1`)
/// to prove `PeerMeshService` explicitly bypasses global proxy hijacking.
class _BlackholeProxyHttpOverrides extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) {
    return super.createHttpClient(context)
      ..findProxy = ((_) => 'PROXY 127.0.0.1:1');
  }
}

class _RealHttpOverrides extends HttpOverrides {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    HttpOverrides.global = null;
    SharedPreferences.setMockInitialValues({});
    PeerMeshService.instance.debugResetTransfersAndDropsForTest();
    TelegramScreen.resetSessionCacheForTest();
  });

  test(
    'sendFileToPeer bypasses global proxy hijacking, fails over across candidateIps, and supports resending completed transfers',
    () async {
      final prevOverrides = HttpOverrides.current;
      HttpOverrides.global = _BlackholeProxyHttpOverrides();
      final tempDir = await Directory.systemTemp.createTemp('peer_tx_test_');
      final receivedUploads = <Uint8List>[];

      final receiverServer = await HttpServer.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      receiverServer.listen((HttpRequest req) async {
        if (req.method == 'POST' && req.uri.path == '/api/peer/file-upload') {
          final builder = BytesBuilder(copy: false);
          await for (final chunk in req) {
            builder.add(chunk);
          }
          final data = builder.takeBytes();
          receivedUploads.add(data);
          req.response
            ..statusCode = HttpStatus.ok
            ..headers.contentType = ContentType.json
            ..write(jsonEncode({'ok': true, 'size': data.length}));
          await req.response.close();
          return;
        }
        req.response.statusCode = HttpStatus.notFound;
        await req.response.close();
      });

      try {
        final payloadBytes = Uint8List.fromList(
          List<int>.generate(600 * 1024, (i) => (i * 31 + 7) & 0xFF),
        );
        final localApkFile = File('${tempDir.path}/test-app.apk');
        await localApkFile.writeAsBytes(payloadBytes);

        // Primary host points to an unreachable closed port/IP structure, while
        // candidateIps contains the actual reachable 127.0.0.1 receiver endpoint!
        // Wait: closed loopback port fails fast in <5ms while verifying multi-IP failover.
        final closedProbe = await ServerSocket.bind(
          InternetAddress.loopbackIPv4,
          0,
        );
        final closedPort = closedProbe.port;
        await closedProbe.close();

        // First test failure when target is genuinely offline, then resend after online!
        final offlinePeer = PeerDeviceNode(
          deviceId: 'android_phone_1',
          deviceName: '流光客户端 (Android)',
          platform: 'android',
          host: '127.0.0.1',
          port: closedPort,
          lastSeenAt: DateTime.now(),
          isLanReachable: true,
        );
        PeerMeshService.instance.debugUpsertPeerForTest(offlinePeer);

        final failedTask = await PeerMeshService.instance.sendFileToPeer(
          peer: offlinePeer,
          fileName: 'LiuguangVideo-Android-arm64-v8a-v1.5.1.apk',
          localFilePath: localApkFile.path,
        );
        expect(failedTask.status, 'failed');
        expect(failedTask.canResend, isTrue);
        expect(PeerMeshService.instance.transfers.length, 1);

        // Peer comes online on receiverServer.port (with primary host unreachable
        // 0.0.0.0 so candidateIps=['127.0.0.1'] failover is exercised!)
        final onlinePeer = offlinePeer.copyWith(
          host: '0.0.0.0',
          port: receiverServer.port,
          candidateIps: const ['127.0.0.1'],
          isLanReachable: true,
          lastSeenAt: DateTime.now(),
        );
        PeerMeshService.instance.debugUpsertPeerForTest(onlinePeer);

        // 1. Resend failed task -> retries in-place and completes!
        final retriedTask = await PeerMeshService.instance.resendTransfer(
          failedTask,
        );
        expect(retriedTask, same(failedTask));
        expect(failedTask.status, 'completed');
        expect(failedTask.progress, 1.0);
        expect(failedTask.transferredBytes, payloadBytes.length);
        expect(failedTask.canResend, isTrue);
        expect(PeerMeshService.instance.transfers.length, 1);
        expect(receivedUploads.length, 1);
        expect(receivedUploads.first, equals(payloadBytes));

        // 2. Resend completed task -> creates a new transfer at top while preserving completed record!
        final resentCompletedTask = await PeerMeshService.instance
            .resendTransfer(failedTask);
        expect(resentCompletedTask, isNotNull);
        expect(resentCompletedTask, isNot(same(failedTask)));
        expect(resentCompletedTask!.status, 'completed');
        expect(resentCompletedTask.transferredBytes, payloadBytes.length);
        expect(PeerMeshService.instance.transfers.length, 2);
        expect(receivedUploads.length, 2);
        expect(receivedUploads.last, equals(payloadBytes));
      } finally {
        HttpOverrides.global = prevOverrides;
        await receiverServer.close(force: true);
        await tempDir.delete(recursive: true);
      }
    },
  );

  test(
    'cancelTransfer immediately aborts stalled/in-progress upload, notifies remote /api/peer/file-cancel, and allows resending',
    () async {
      final firstChunkArrived = Completer<void>();
      final remoteCancelNotified = Completer<String>();
      bool stallUpload = true;
      int completedUploads = 0;

      final receiverServer = await HttpServer.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      receiverServer.listen((HttpRequest req) async {
        if (req.method == 'POST' && req.uri.path == '/api/peer/file-cancel') {
          final body = await utf8.decoder.bind(req).join();
          final map = jsonDecode(body) as Map<String, dynamic>;
          if (!remoteCancelNotified.isCompleted) {
            remoteCancelNotified.complete((map['transferId'] ?? '').toString());
          }
          req.response
            ..statusCode = HttpStatus.ok
            ..write('{"ok":true}');
          await req.response.close();
          return;
        }
        if (req.method == 'POST' && req.uri.path == '/api/peer/file-upload') {
          if (stallUpload) {
            // Read one chunk, then stall response to simulate slow/congested link
            final sub = req.listen(
              (_) {
                if (!firstChunkArrived.isCompleted) {
                  firstChunkArrived.complete();
                }
              },
              onError: (_) {},
              cancelOnError: true,
            );
            await Future<void>.delayed(const Duration(seconds: 10));
            await sub.cancel();
            return;
          }
          await req.drain<void>();
          completedUploads++;
          req.response
            ..statusCode = HttpStatus.ok
            ..headers.contentType = ContentType.json
            ..write('{"ok":true}');
          await req.response.close();
          return;
        }
        req.response.statusCode = HttpStatus.notFound;
        await req.response.close();
      });

      try {
        final peer = PeerDeviceNode(
          deviceId: 'android_tv_cancel_test',
          deviceName: '客厅电视 (Android TV)',
          platform: 'android',
          host: '127.0.0.1',
          port: receiverServer.port,
          isTv: true,
          lastSeenAt: DateTime.now(),
          isLanReachable: true,
        );
        PeerMeshService.instance.debugUpsertPeerForTest(peer);

        // 2 MB payload ensures multiple 256 KB flush boundaries
        final bigBytes = Uint8List(2 * 1024 * 1024);
        final sendFuture = PeerMeshService.instance.sendFileToPeer(
          peer: peer,
          fileName: 'big_video.mp4',
          rawBytes: bigBytes,
        );

        await firstChunkArrived.future.timeout(const Duration(seconds: 3));
        final activeTask = PeerMeshService.instance.transfers.first;
        expect(activeTask.status, 'transferring');

        // Cancel immediately while upload is stalled!
        final sw = Stopwatch()..start();
        PeerMeshService.instance.cancelTransfer(activeTask.id);
        expect(activeTask.status, 'cancelled');
        expect(activeTask.isCancelled, isTrue);

        final finishedTask = await sendFuture.timeout(
          const Duration(seconds: 2),
        );
        sw.stop();
        expect(finishedTask.status, 'cancelled');
        expect(sw.elapsedMilliseconds, lessThan(1500));

        final cancelledWireId = await remoteCancelNotified.future.timeout(
          const Duration(seconds: 2),
        );
        expect(cancelledWireId, isNotEmpty);

        // Now un-stall server and verify resending a cancelled task succeeds!
        stallUpload = false;
        final resent = await PeerMeshService.instance.resendTransfer(
          finishedTask,
        );
        expect(resent!.status, 'completed');
        expect(completedUploads, 1);
      } finally {
        await receiverServer.close(force: true);
      }
    },
  );

  testWidgets(
    'Dragging and dropping files onto the app from any tab (e.g. Home Tab 0) shows overlay, jumps to Device File Transfer window, and sends files',
    (tester) async {
      const desktopViewport = Size(1280, 820);
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = desktopViewport;
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);

      SharedPreferences.setMockInitialValues({'m3u8_tv_mode_v1': false});

      HttpServer? receiverServer;
      final receivedNames = <String>[];
      await tester.runAsync(() async {
        receiverServer = await HttpServer.bind(
          InternetAddress.loopbackIPv4,
          0,
        );
        receiverServer!.listen((HttpRequest req) async {
          if (req.method == 'POST' && req.uri.path == '/api/peer/file-upload') {
            final name = Uri.decodeComponent(
              req.headers.value('x-file-name') ?? '',
            );
            await req.drain<void>();
            receivedNames.add(name);
            req.response
              ..statusCode = HttpStatus.ok
              ..headers.contentType = ContentType.json
              ..write('{"ok":true}');
            await req.response.close();
            return;
          }
          req.response.statusCode = HttpStatus.ok;
          req.response.write('{"files":[]}');
          await req.response.close();
        });
      });
      addTearDown(() async {
        await tester.runAsync(() async {
          await receiverServer?.close(force: true);
        });
      });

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

      PeerMeshService.instance.debugUpsertPeerForTest(
        PeerDeviceNode(
          deviceId: 'phone_drop_target',
          deviceName: '流光客户端 (Android)',
          platform: 'android',
          host: '127.0.0.1',
          port: receiverServer!.port,
          lastSeenAt: DateTime.now(),
          isLanReachable: true,
        ),
      );

      await tester.pumpWidget(M3u8VideoClientApp(appState: appState));
      await tester.pump(const Duration(milliseconds: 250));
      expect(tester.takeException(), isNull);

      // Initially on Home Tab 0 ('影视片库'), File Transfer Queue is NOT on screen
      expect(
        find.byKey(const ValueKey('peer_file_transfer_queue_card')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('global_file_drag_overlay')),
        findsNothing,
      );

      // 1. Simulate dragging a file over the app window
      await NativeUtilsChannelHub.dispatchTestMethodCall(
        const MethodCall('onFileDragUpdated', {'active': true}),
      );
      await tester.pump();
      expect(
        find.byKey(const ValueKey('global_file_drag_overlay')),
        findsOneWidget,
      );
      expect(find.text('松开鼠标发送文件'), findsOneWidget);

      // 2. Drop the file anywhere on the app window!
      final sampleBytes = Uint8List.fromList(utf8.encode('APK_BINARY_CONTENT'));
      await tester.runAsync(() async {
        await NativeUtilsChannelHub.dispatchTestMethodCall(
          MethodCall('onFilesDropped', [
            {
              'name': 'LiuguangVideo-Android-arm64-v8a-v1.5.1.apk',
              'size': sampleBytes.length,
              'bytes': sampleBytes,
            },
          ]),
        );
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      // Verify overlay closed AND app automatically jumped to Device File Transfer window
      // and automatically queued the dropped APK for sending!
      expect(
        find.byKey(const ValueKey('global_file_drag_overlay')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('peer_file_transfer_queue_card')),
        findsOneWidget,
      );
      expect(PeerMeshService.instance.transfers, isNotEmpty);
      final droppedTask = PeerMeshService.instance.transfers.first;
      expect(
        droppedTask.fileName,
        'LiuguangVideo-Android-arm64-v8a-v1.5.1.apk',
      );
      expect(
        find.text('[发送] LiuguangVideo-Android-arm64-v8a-v1.5.1.apk'),
        findsOneWidget,
      );

      // Tap '取消发送' button in UI to verify widget cancellation & '已取消' + '重新发送' buttons!
      await tester.tap(
        find.byKey(ValueKey('cancel_transfer_btn_${droppedTask.id}')),
      );
      await tester.pump();
      expect(droppedTask.status, 'cancelled');
      expect(find.text('已取消'), findsOneWidget);
      expect(
        find.byKey(ValueKey('resend_transfer_btn_${droppedTask.id}')),
        findsOneWidget,
      );

      // Resend in real async zone (with real dart:io HttpClient bypassing testWidgets mock image HttpClient)
      await tester.runAsync(() async {
        await HttpOverrides.runWithHttpOverrides(
          () => PeerMeshService.instance.resendTransfer(droppedTask),
          _RealHttpOverrides(),
        );
      });
      await tester.pump(const Duration(milliseconds: 100));

      expect(
        receivedNames,
        contains('LiuguangVideo-Android-arm64-v8a-v1.5.1.apk'),
      );
      expect(
        find.text('[发送] LiuguangVideo-Android-arm64-v8a-v1.5.1.apk'),
        findsOneWidget,
      );
      expect(find.text('已完成'), findsOneWidget);
      // Verify '重新发送' button is rendered on completed upload too!
      expect(find.text('重新发送'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 25));
    },
  );

  testWidgets(
    'When multiple devices are online, dropping files opens device picker dialog instead of blindly auto-sending, supporting single-device and multi-device selection',
    (tester) async {
      const desktopViewport = Size(1280, 820);
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = desktopViewport;
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);

      SharedPreferences.setMockInitialValues({'m3u8_tv_mode_v1': false});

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

      // Register 2 online devices!
      PeerMeshService.instance.debugUpsertPeerForTest(
        PeerDeviceNode(
          deviceId: 'phone_peer_1',
          deviceName: '流光手机 (Android)',
          platform: 'android',
          host: '127.0.0.1',
          port: 59101,
          lastSeenAt: DateTime.now(),
          isLanReachable: true,
        ),
      );
      PeerMeshService.instance.debugUpsertPeerForTest(
        PeerDeviceNode(
          deviceId: 'tv_peer_2',
          deviceName: '客厅电视 (Android TV)',
          platform: 'android',
          host: '127.0.0.1',
          port: 59102,
          isTv: true,
          lastSeenAt: DateTime.now(),
          isLanReachable: true,
        ),
      );

      await tester.pumpWidget(M3u8VideoClientApp(appState: appState));
      await tester.pump(const Duration(milliseconds: 250));
      expect(tester.takeException(), isNull);

      // 1. Drag over app -> overlay clearly hints multiple devices are online & selectable
      await NativeUtilsChannelHub.dispatchTestMethodCall(
        const MethodCall('onFileDragUpdated', {'active': true}),
      );
      await tester.pump();
      expect(
        find.byKey(const ValueKey('global_file_drag_overlay')),
        findsOneWidget,
      );
      expect(
        find.text('检测到 2 台设备在线，松开鼠标后可选择接收设备'),
        findsOneWidget,
      );

      // 2. Drop file -> jumps to Device File Transfer, does NOT auto-send yet, and pops up picker dialog!
      final sampleBytes = Uint8List.fromList(utf8.encode('MULTI_PEER_PAYLOAD'));
      await NativeUtilsChannelHub.dispatchTestMethodCall(
        MethodCall('onFilesDropped', [
          {
            'name': 'demo_clip.mp4',
            'size': sampleBytes.length,
            'bytes': sampleBytes,
          },
        ]),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      expect(
        find.byKey(const ValueKey('drop_multi_peer_picker_dialog')),
        findsOneWidget,
      );
      expect(
        PeerMeshService.instance.transfers,
        isEmpty,
        reason: 'Must wait for user device choice when 2+ devices are online',
      );
      expect(PeerMeshService.instance.pendingDroppedFiles, hasLength(1));
      expect(
        find.byKey(const ValueKey('drop_peer_option_phone_peer_1')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('drop_peer_option_tv_peer_2')),
        findsOneWidget,
      );

      // 3. Click '发送' specifically on the 2nd device ('客厅电视 (Android TV)')
      await tester.tap(
        find.byKey(const ValueKey('drop_send_single_tv_peer_2')),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 150));

      expect(
        find.byKey(const ValueKey('drop_multi_peer_picker_dialog')),
        findsNothing,
      );
      expect(PeerMeshService.instance.transfers, hasLength(1));
      expect(
        PeerMeshService.instance.transfers.first.peerId,
        'tv_peer_2',
      );
      expect(
        PeerMeshService.instance.transfers.first.peerName,
        '客厅电视 (Android TV)',
      );

      // 4. Drop another file, select ALL 2 devices, and confirm simultaneous multi-device send!
      await NativeUtilsChannelHub.dispatchTestMethodCall(
        MethodCall('onFilesDropped', [
          {
            'name': 'broadcast_apk.apk',
            'size': sampleBytes.length,
            'bytes': sampleBytes,
          },
        ]),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(
        find.byKey(const ValueKey('drop_multi_peer_picker_dialog')),
        findsOneWidget,
      );

      await tester.tap(
        find.byKey(const ValueKey('drop_peer_picker_toggle_all_btn')),
      );
      await tester.pump();
      expect(find.text('同时发送给 2 台设备'), findsOneWidget);

      await tester.tap(
        find.byKey(const ValueKey('confirm_drop_send_selected_peers_btn')),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 150));

      final broadcastTasks =
          PeerMeshService.instance.transfers
              .where((t) => t.fileName == 'broadcast_apk.apk')
              .toList();
      expect(broadcastTasks, hasLength(2));
      expect(
        broadcastTasks.map((t) => t.peerId).toSet(),
        equals({'phone_peer_1', 'tv_peer_2'}),
      );

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 25));
    },
  );

  testWidgets(
    'TV remote Back button navigates level-by-level (content -> category/top -> main nav bar -> previous tab / exit dialog) instead of jumping straight to main nav bar',
    (tester) async {
      const tvViewport = Size(1280, 720);
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = tvViewport;
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);

      SharedPreferences.setMockInitialValues({'m3u8_tv_mode_v1': true});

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

      await tester.pumpWidget(M3u8VideoClientApp(appState: appState));
      await tester.pump(const Duration(milliseconds: 300));
      expect(tester.takeException(), isNull);

      bool isMainNavFocused() {
        final label = FocusManager.instance.primaryFocus?.debugLabel ?? '';
        return label.startsWith('SidebarTab_');
      }

      // 1. Select sub-category '电影' (typeId == '1') and move focus down into a poster card ('测试电影 1')
      await tester.tap(find.text('电影').first);
      await tester.pump(const Duration(milliseconds: 200));
      expect(appState.selectedTypeId, '1');

      final posterFocusNode = Focus.of(
        tester.element(find.text('测试电影 1').first),
      );
      posterFocusNode.requestFocus();
      await tester.pump(const Duration(milliseconds: 200));
      expect(posterFocusNode.hasPrimaryFocus, isTrue);
      expect(isMainNavFocused(), isFalse);

      // Press Back #1 from Poster Grid -> must step focus UP to Category Filter Bar FIRST
      // (NOT jump to Main Navigation Bar, and NOT wipe selectedTypeId '1' yet!)
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump(const Duration(milliseconds: 250));
      expect(
        isMainNavFocused(),
        isFalse,
        reason: 'Back #1 from Poster Grid must step to Category Bar, not Main Nav Bar',
      );
      expect(
        appState.selectedTypeId,
        '1',
        reason: 'Back #1 steps focus to Category Bar before resetting sub-category',
      );

      // Press Back #2 from Category Filter Bar (while on '电影') -> resets sub-category to '首页推荐' (''), still not Main Nav Bar!
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump(const Duration(milliseconds: 250));
      expect(appState.selectedTypeId, isEmpty);
      expect(
        isMainNavFocused(),
        isFalse,
        reason: 'Back #2 resets sub-category to Home Recommendation while staying in Category Bar',
      );

      // Press Back #3 from Category Filter Bar (at root '首页推荐') -> NOW steps up to TV Main Navigation Bar!
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump(const Duration(milliseconds: 250));
      expect(
        FocusManager.instance.primaryFocus?.debugLabel,
        'SidebarTab_0',
        reason: 'Back #3 from root Category Bar must step up to Main Navigation Bar Tab 0',
      );

      // 2. Switch to Settings Tab (Tab 8), scroll down into lower settings cards, and test 3-step Back!
      appState.selectTab(8);
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.text('客户端连接与认证'), findsOneWidget);

      final settingsScroll = tester.widget<SingleChildScrollView>(
        find.ancestor(
          of: find.text('客户端连接与认证'),
          matching: find.byType(SingleChildScrollView),
        ),
      );
      settingsScroll.controller!.jumpTo(420);
      await tester.pump(const Duration(milliseconds: 200));
      expect(settingsScroll.controller!.offset, greaterThan(200));

      // Back #1 inside scrolled Settings -> scrolls back to 0 and focuses top of Settings (still on Settings, NOT Main Nav Bar!)
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump(const Duration(milliseconds: 250));
      expect(settingsScroll.controller!.offset, 0.0);
      expect(isMainNavFocused(), isFalse);
      expect(find.text('客户端连接与认证'), findsOneWidget);

      // Back #2 at top of Settings -> steps focus up to TV Main Navigation Bar ('SidebarTab_8'), still on Settings!
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump(const Duration(milliseconds: 250));
      expect(
        FocusManager.instance.primaryFocus?.debugLabel,
        'SidebarTab_8',
        reason: 'Back #2 from top of Settings on TV must focus Settings pill on Main Nav Bar first',
      );
      expect(find.text('客户端连接与认证'), findsOneWidget);

      // Back #3 from TV Main Navigation Bar ('SidebarTab_8') -> returns to previous tab (Tab 0 '媒体库')!
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.text('客户端连接与认证'), findsNothing);
      expect(
        FocusManager.instance.primaryFocus?.debugLabel,
        'SidebarTab_0',
      );

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 25));
    },
  );

  testWidgets(
    'Dragging and dropping files while on Telegram tab routes directly to Telegram Send File (active chat or chat picker on read-only channel) without hijacking to PeerMesh',
    (tester) async {
      const desktopViewport = Size(1280, 820);
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = desktopViewport;
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);

      SharedPreferences.setMockInitialValues({'m3u8_tv_mode_v1': false});

      final tgApi = _TelegramAuthorizedStubApiClient();
      final appState = AppState(customApi: tgApi);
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

      // Even with an online PeerMesh device registered, dropping while on Telegram MUST stay in Telegram!
      PeerMeshService.instance.debugUpsertPeerForTest(
        PeerDeviceNode(
          deviceId: 'phone_peer_bg',
          deviceName: '后台手机 (Android)',
          platform: 'android',
          host: '127.0.0.1',
          port: 59199,
          lastSeenAt: DateTime.now(),
          isLanReachable: true,
        ),
      );

      await tester.pumpWidget(M3u8VideoClientApp(appState: appState));
      await tester.pump(const Duration(milliseconds: 250));

      // Switch to Telegram Tab (Tab 5) and open '测试好友'
      appState.selectTab(5);
      await tester.pump(const Duration(milliseconds: 250));
      await tester.tap(find.text('测试好友').first);
      await tester.pump(const Duration(milliseconds: 200));

      // 1. Hover files over Telegram -> shows Telegram drag overlay, NOT global PeerMesh overlay!
      await NativeUtilsChannelHub.dispatchTestMethodCall(
        const MethodCall('onFileDragUpdated', {'active': true}),
      );
      await tester.pump();
      expect(
        find.byKey(const ValueKey('telegram_file_drag_overlay')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('global_file_drag_overlay')),
        findsNothing,
      );
      expect(find.text('释放鼠标以发送文件至「测试好友」'), findsOneWidget);

      // 2. Drop file onto Telegram active chat -> opens Telegram Send Preview modal and sends via Telegram!
      final docBytes = Uint8List.fromList(utf8.encode('TELEGRAM_DOC_PAYLOAD'));
      await NativeUtilsChannelHub.dispatchTestMethodCall(
        MethodCall('onFilesDropped', [
          {
            'name': 'contract_2026.pdf',
            'size': docBytes.length,
            'bytes': docBytes,
          },
        ]),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 150));

      expect(PeerMeshService.instance.transfers, isEmpty);
      expect(find.text('拖拽发送文件 (1) · 发送至「测试好友」'), findsOneWidget);
      expect(find.text('立即发送'), findsOneWidget);

      await tester.tap(find.text('立即发送'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 150));

      expect(tgApi.sentFileCalls, hasLength(1));
      expect(tgApi.sentFileCalls.first.peer, 'user:1001');
      expect(tgApi.sentFileCalls.first.fileNames, ['contract_2026.pdf']);

      // 3. Switch to read-only channel '只读资讯频道' and drop another file -> opens Telegram target chat picker!
      await tester.tap(find.text('只读资讯频道').first);
      await tester.pump(const Duration(milliseconds: 200));

      await NativeUtilsChannelHub.dispatchTestMethodCall(
        MethodCall('onFilesDropped', [
          {
            'name': 'notes_archive.zip',
            'size': docBytes.length,
            'bytes': docBytes,
          },
        ]),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 150));

      expect(
        find.byKey(const ValueKey('telegram_target_chat_picker_dialog')),
        findsOneWidget,
      );
      expect(find.text('发送文件到 Telegram 会话...'), findsOneWidget);

      await tester.tap(
        find.descendant(
          of: find.byKey(const ValueKey('telegram_target_chat_picker_dialog')),
          matching: find.text('收藏夹 (Saved Messages)'),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      expect(find.text('立即发送'), findsOneWidget);
      await tester.tap(find.text('立即发送'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 150));

      expect(tgApi.sentFileCalls, hasLength(2));
      expect(tgApi.sentFileCalls.last.peer, 'self');
      expect(tgApi.sentFileCalls.last.fileNames, ['notes_archive.zip']);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 25));
    },
  );

  testWidgets(
    'Dragging and dropping files from Home tab when PeerMesh device and Telegram are both online offers Telegram Send File in target picker and forwards dropped files to Telegram',
    (tester) async {
      const desktopViewport = Size(1280, 820);
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = desktopViewport;
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);

      SharedPreferences.setMockInitialValues({'m3u8_tv_mode_v1': false});

      final tgApi = _TelegramAuthorizedStubApiClient();
      final appState = AppState(customApi: tgApi);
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

      // 1 PeerMesh device is online AND Telegram is authorized
      PeerMeshService.instance.debugUpsertPeerForTest(
        PeerDeviceNode(
          deviceId: 'phone_only_1',
          deviceName: '流光手机 (Android)',
          platform: 'android',
          host: '127.0.0.1',
          port: 59188,
          lastSeenAt: DateTime.now(),
          isLanReachable: true,
        ),
      );

      await tester.pumpWidget(M3u8VideoClientApp(appState: appState));
      await tester.pump(const Duration(milliseconds: 300));
      expect(appState.isTelegramAuthorized, isTrue);

      // Drop file while on Home Tab 0 -> must NOT blindly auto-send to PeerMesh ignoring Telegram;
      // opens target picker with BOTH the online PeerMesh device AND 'Telegram 发送文件'!
      final payload = Uint8List.fromList(utf8.encode('CROSS_TARGET_FILE'));
      await NativeUtilsChannelHub.dispatchTestMethodCall(
        MethodCall('onFilesDropped', [
          {
            'name': 'share_video.mp4',
            'size': payload.length,
            'bytes': payload,
          },
        ]),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      expect(
        find.byKey(const ValueKey('drop_multi_peer_picker_dialog')),
        findsOneWidget,
      );
      expect(PeerMeshService.instance.transfers, isEmpty);
      expect(
        find.byKey(const ValueKey('drop_send_via_telegram_btn')),
        findsOneWidget,
      );

      // Click '发至 Telegram' inside the target picker dialog
      await tester.tap(
        find.byKey(const ValueKey('drop_send_via_telegram_btn')),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));

      // Switches to Telegram and opens target chat picker so user chooses recipient
      expect(
        find.byKey(const ValueKey('telegram_target_chat_picker_dialog')),
        findsOneWidget,
      );
      await tester.tap(
        find.descendant(
          of: find.byKey(const ValueKey('telegram_target_chat_picker_dialog')),
          matching: find.text('测试好友'),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      expect(find.text('立即发送'), findsOneWidget);
      await tester.tap(find.text('立即发送'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 150));

      expect(tgApi.sentFileCalls, hasLength(1));
      expect(tgApi.sentFileCalls.first.peer, 'user:1001');
      expect(tgApi.sentFileCalls.first.fileNames, ['share_video.mp4']);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 25));
    },
  );
}
