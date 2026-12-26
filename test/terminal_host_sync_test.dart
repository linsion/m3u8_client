import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:m3u8_client/models/models.dart';
import 'package:m3u8_client/services/api_client.dart';
import 'package:m3u8_client/services/peer_mesh_service.dart';
import 'package:m3u8_client/services/terminal_host_sync_service.dart';
import 'package:m3u8_client/state/app_state.dart';
import 'package:m3u8_client/ui/screens/terminal_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _NoopApi extends ApiClient {
  _NoopApi() : super(const ServerConfig());
}

void main() {
  final now = DateTime.now().millisecondsSinceEpoch;

  group('TerminalHostSyncService LWW & tombstone merge', () {
    test('keeps unique hosts from both sides and lets newer updatedAtMs win',
        () {
      final local = TerminalHostSyncSnapshot(
        hosts: [
          TerminalHostProfile(
            id: 'h_shared',
            name: '旧名称',
            kind: TerminalHostKind.ssh2,
            host: '1.1.1.1',
            notes: '旧备注',
            updatedAtMs: now - 5000,
          ).toJson(),
          TerminalHostProfile(
            id: 'h_local_only',
            name: '本地独有',
            kind: TerminalHostKind.ssh2,
            host: '10.0.0.2',
            updatedAtMs: now - 3000,
          ).toJson(),
        ],
      );

      final remote = TerminalHostSyncSnapshot(
        hosts: [
          TerminalHostProfile(
            id: 'h_shared',
            name: '新名称-Win端修改',
            kind: TerminalHostKind.ssh2,
            host: '1.1.1.1',
            notes: '新备注',
            useSystemDns: false,
            customDns: '223.5.5.5',
            proxyMode: 'socks5',
            proxyHost: '127.0.0.1',
            proxyPort: 7890,
            updatedAtMs: now - 1000,
          ).toJson(),
          TerminalHostProfile(
            id: 'h_remote_only',
            name: '手机端新增',
            kind: TerminalHostKind.ssh2,
            host: '10.0.0.3',
            updatedAtMs: now - 2000,
          ).toJson(),
          const TerminalHostProfile(
            id: 'builtin_backend_ws',
            name: '内置忽略',
            kind: TerminalHostKind.backendWs,
          ).toJson(),
        ],
      );

      final res = TerminalHostSyncService.mergeSnapshots(
        local: local,
        remote: remote,
        nowMs: now,
      );

      expect(res.localChanged, isTrue);
      expect(res.remoteNeedsUpdate, isTrue);
      expect(res.addedCount, 1);
      expect(res.updatedCount, 1);
      expect(res.deletedCount, 0);
      expect(res.merged.hosts.length, 3);

      final shared = res.merged.hosts.firstWhere((h) => h['id'] == 'h_shared');
      expect(shared['name'], '新名称-Win端修改');
      expect(shared['notes'], '新备注');
      expect(shared['useSystemDns'], isFalse);
      expect(shared['customDns'], '223.5.5.5');
      expect(shared['proxyMode'], 'socks5');
    });

    test('propagates deletion tombstones and allows newer re-creation', () {
      final local = TerminalHostSyncSnapshot(
        hosts: [
          TerminalHostProfile(
            id: 'h_del',
            name: '待删除',
            kind: TerminalHostKind.ssh2,
            host: '2.2.2.2',
            updatedAtMs: now - 6000,
          ).toJson(),
        ],
      );
      final remoteDeleted = TerminalHostSyncSnapshot(
        tombstones: {'h_del': now - 2000},
      );

      final delRes = TerminalHostSyncService.mergeSnapshots(
        local: local,
        remote: remoteDeleted,
        nowMs: now,
      );
      expect(delRes.localChanged, isTrue);
      expect(delRes.deletedCount, 1);
      expect(delRes.merged.hosts, isEmpty);
      expect(delRes.merged.tombstones['h_del'], now - 2000);

      // Re-creating the same ID with a newer timestamp clears the tombstone.
      final recreated = TerminalHostSyncSnapshot(
        hosts: [
          TerminalHostProfile(
            id: 'h_del',
            name: '重建主机',
            kind: TerminalHostKind.ssh2,
            host: '2.2.2.2',
            updatedAtMs: now - 500,
          ).toJson(),
        ],
      );
      final restoreRes = TerminalHostSyncService.mergeSnapshots(
        local: delRes.merged,
        remote: recreated,
        nowMs: now,
      );
      expect(restoreRes.merged.hosts.length, 1);
      expect(restoreRes.merged.tombstones.containsKey('h_del'), isFalse);
    });

    test('handles legacy updatedAtMs == 0 entries safely', () {
      final local = TerminalHostSyncSnapshot(
        hosts: [
          const TerminalHostProfile(
            id: 'legacy_1',
            name: '旧主机',
            kind: TerminalHostKind.ssh2,
            host: '192.168.1.9',
          ).toJson(),
        ],
      );
      final remote = TerminalHostSyncSnapshot(
        hosts: [
          TerminalHostProfile(
            id: 'legacy_1',
            name: '已编辑主机',
            kind: TerminalHostKind.ssh2,
            host: '192.168.1.9',
            updatedAtMs: now,
          ).toJson(),
        ],
      );
      final res = TerminalHostSyncService.mergeSnapshots(
        local: local,
        remote: remote,
        nowMs: now,
      );
      expect(res.updatedCount, 1);
      expect(res.merged.hosts.single['name'], '已编辑主机');
    });
  });

  group('PeerMeshService bidirectional sync & TerminalScreen UI', () {
    late PeerDeviceNode fakePeer;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      await TerminalHostSyncService.instance.reloadPreferences();
      await TerminalHostSyncService.instance.setAutoSyncEnabled(true);
      fakePeer = PeerDeviceNode(
        deviceId: 'peer_win_test',
        deviceName: 'Windows 办公机',
        platform: 'windows',
        host: '192.168.1.88',
        port: 18190,
        lastSeenAt: DateTime.now(),
        isLanReachable: true,
      );
    });

    tearDown(() {
      PeerMeshService.instance.customControlRpcInterceptorForTesting = null;
      PeerMeshService.instance.removePeerForTesting(fakePeer.deviceId);
    });

    test('syncTerminalHostsWithPeers pulls remote additions and pushes updates back',
        () async {
      final syncSvc = TerminalHostSyncService.instance;
      await syncSvc.saveLocalHosts([
        TerminalHostProfile(
          id: 'h_mac',
          name: 'Mac 保存的服务器',
          kind: TerminalHostKind.ssh2,
          host: '10.10.0.1',
          notes: 'macOS 添加',
          updatedAtMs: now - 1000,
        ).toJson(),
      ]);

      final remoteState = <String, dynamic>{
        'hosts': [
          TerminalHostProfile(
            id: 'h_win',
            name: 'Windows 保存的服务器',
            kind: TerminalHostKind.ssh2,
            host: '10.10.0.2',
            useSystemDns: false,
            customDns: '1.1.1.1',
            proxyMode: 'http',
            proxyHost: '127.0.0.1',
            proxyPort: 8080,
            updatedAtMs: now - 500,
          ).toJson(),
        ],
        'tombstones': <String, int>{},
      };

      final actionsSent = <String>[];
      PeerMeshService.instance.upsertPeerForTesting(fakePeer);
      PeerMeshService.instance.customControlRpcInterceptorForTesting =
          (peer, payload) async {
        final action = (payload['action'] ?? '').toString();
        actionsSent.add(action);
        if (action == 'get_terminal_hosts') {
          return {'ok': true, ...remoteState};
        }
        if (action == 'sync_terminal_hosts') {
          remoteState['hosts'] = payload['hosts'];
          remoteState['tombstones'] = payload['tombstones'];
          return {'ok': true, ...remoteState};
        }
        return {'ok': false};
      };

      final summary =
          await PeerMeshService.instance.syncTerminalHostsWithPeers();
      expect(summary.peersSynced, 1);
      expect(summary.added, 1);
      expect(actionsSent, ['get_terminal_hosts', 'sync_terminal_hosts']);

      final localAfter = await syncSvc.loadLocalSnapshot();
      expect(localAfter.hosts.map((h) => h['id']).toSet(), {'h_mac', 'h_win'});
      final remoteAfterIds = (remoteState['hosts'] as List)
          .map((e) => (e as Map)['id'].toString())
          .toSet();
      expect(remoteAfterIds, {'h_mac', 'h_win'});
    });

    test('incoming control RPC sync_terminal_hosts & get_terminal_hosts work even when remote control is off',
        () async {
      final syncSvc = TerminalHostSyncService.instance;
      await syncSvc.saveLocalHosts([
        TerminalHostProfile(
          id: 'h_existing',
          name: '本机主机',
          kind: TerminalHostKind.ssh2,
          host: '192.168.1.5',
          updatedAtMs: now - 2000,
        ).toJson(),
      ]);

      final getResp = await PeerMeshService.instance
          .simulateIncomingControlCommandForTesting(
        {'action': 'get_terminal_hosts', 'senderName': 'iPhone'},
      );
      expect(getResp['ok'], isTrue);
      expect((getResp['hosts'] as List).length, 1);

      final syncResp = await PeerMeshService.instance
          .simulateIncomingControlCommandForTesting({
        'action': 'sync_terminal_hosts',
        'senderName': 'iPhone',
        'hosts': [
          TerminalHostProfile(
            id: 'h_ios',
            name: 'iOS 新增主机',
            kind: TerminalHostKind.ssh2,
            host: '172.16.0.9',
            notes: '来自 iPhone 同步',
            updatedAtMs: now,
          ).toJson(),
        ],
        'tombstones': <String, int>{},
      });
      expect(syncResp['ok'], isTrue);
      expect(syncResp['added'], 1);

      final localNow = await syncSvc.loadLocalSnapshot();
      expect(
        localNow.hosts.map((h) => h['id']).toSet(),
        {'h_existing', 'h_ios'},
      );
    });

    testWidgets(
      'TerminalScreen host manager triggers sync and updates live from peer',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        SharedPreferences.setMockInitialValues({
          'm3u8_terminal_ssh_hosts_v1': jsonEncode([
            TerminalHostProfile(
              id: 'h_local',
              name: '本地机房主机',
              kind: TerminalHostKind.ssh2,
              host: '10.0.0.10',
              updatedAtMs: now - 3000,
            ).toJson(),
          ]),
        });

        PeerMeshService.instance.upsertPeerForTesting(fakePeer);
        PeerMeshService.instance.customControlRpcInterceptorForTesting =
            (peer, payload) async {
          final action = (payload['action'] ?? '').toString();
          if (action == 'get_terminal_hosts') {
            return {
              'ok': true,
              'hosts': [
                TerminalHostProfile(
                  id: 'h_from_win',
                  name: 'Windows 同步来的主机',
                  kind: TerminalHostKind.ssh2,
                  host: '10.0.0.99',
                  notes: '跨端同步测试',
                  updatedAtMs: now,
                ).toJson(),
              ],
              'tombstones': <String, int>{},
            };
          }
          if (action == 'sync_terminal_hosts') {
            return {'ok': true};
          }
          return {'ok': false};
        };

        final state = AppState(customApi: _NoopApi());
        addTearDown(state.dispose);

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: TerminalScreen(appState: state),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Auto-sync on open pulls the remote host into the welcome card!
        expect(find.text('Windows 同步来的主机'), findsOneWidget);
        expect(find.text('备注：跨端同步测试'), findsOneWidget);

        // Open host manager and verify sync controls + both hosts are visible
        await tester.tap(find.text('管理终端 (2)'));
        await tester.pumpAndSettle();
        expect(find.text('立即同步'), findsOneWidget);
        expect(find.text('自动同步'), findsOneWidget);
        expect(find.text('1 台在线设备 · 刚刚'), findsOneWidget);

        // Delete the synced host and verify tombstone is persisted
        final dialog = find.byType(AlertDialog);
        await tester.tap(
          find.descendant(of: dialog, matching: find.text('删除')).last,
        );
        await tester.pumpAndSettle();

        final snap = await TerminalHostSyncService.instance.loadLocalSnapshot();
        expect(snap.tombstones.containsKey('h_from_win'), isTrue);
      },
    );
  });
}
