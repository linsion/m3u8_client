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
    return const VodListResponse(
      categories: [VodCategory(typeId: '1', typeName: '电影')],
      items: [],
      page: 1,
      pageCount: 1,
      total: 0,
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
}
