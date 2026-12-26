import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Serializable snapshot of saved custom SSH2 terminal profiles and deletion
/// tombstones exchanged between devices over PeerMesh (LAN & WAN E2EE).
class TerminalHostSyncSnapshot {
  final List<Map<String, dynamic>> hosts;
  final Map<String, int> tombstones;

  const TerminalHostSyncSnapshot({
    this.hosts = const [],
    this.tombstones = const {},
  });

  Map<String, dynamic> toPayload() => {
        'hosts': hosts,
        'tombstones': tombstones,
      };

  factory TerminalHostSyncSnapshot.fromPayload(Map<String, dynamic> payload) {
    final parsedHosts = <Map<String, dynamic>>[];
    final rawHosts = payload['hosts'];
    if (rawHosts is List) {
      for (final item in rawHosts) {
        if (item is Map) {
          final normalized = TerminalHostSyncService.normalizeHostMap(
            Map<String, dynamic>.from(item),
          );
          if (normalized != null) {
            parsedHosts.add(normalized);
          }
        }
      }
    }

    final parsedTombstones = <String, int>{};
    final rawTombstones = payload['tombstones'];
    if (rawTombstones is Map) {
      rawTombstones.forEach((key, value) {
        final id = key.toString().trim();
        final ts = int.tryParse(value.toString()) ?? 0;
        if (id.isNotEmpty &&
            !TerminalHostSyncService.isBuiltInId(id) &&
            ts > 0) {
          parsedTombstones[id] = ts;
        }
      });
    }

    return TerminalHostSyncSnapshot(
      hosts: parsedHosts,
      tombstones: parsedTombstones,
    );
  }
}

/// Outcome of merging a remote snapshot into the local snapshot.
class TerminalHostMergeResult {
  final TerminalHostSyncSnapshot merged;
  final bool localChanged;
  final bool remoteNeedsUpdate;
  final int addedCount;
  final int updatedCount;
  final int deletedCount;

  const TerminalHostMergeResult({
    required this.merged,
    required this.localChanged,
    required this.remoteNeedsUpdate,
    required this.addedCount,
    required this.updatedCount,
    required this.deletedCount,
  });
}

/// Manages local persistence, LWW + tombstone conflict-free merging, and live
/// change notifications for cross-platform SSH2 terminal host profile syncing.
class TerminalHostSyncService extends ChangeNotifier {
  TerminalHostSyncService._();

  static final TerminalHostSyncService instance = TerminalHostSyncService._();

  static const String prefHostsKey = 'm3u8_terminal_ssh_hosts_v1';
  static const String prefDeletedHostsKey =
      'm3u8_terminal_ssh_hosts_deleted_v1';
  static const String prefAutoSyncEnabledKey = 'm3u8_terminal_sync_enabled_v1';
  static const String prefLastSyncMsKey = 'm3u8_terminal_sync_last_ms_v1';

  /// Tombstones older than 90 days are pruned to keep persisted payloads compact.
  static const int tombstoneRetentionMs = 90 * 24 * 60 * 60 * 1000;

  static const List<String> _syncedDataKeys = <String>[
    'id',
    'name',
    'group',
    'kind',
    'host',
    'port',
    'username',
    'authType',
    'password',
    'privateKeyPem',
    'passphrase',
    'initialSftpPath',
    'startupCommand',
    'notes',
    'useSystemDns',
    'customDns',
    'proxyMode',
    'proxyHost',
    'proxyPort',
    'proxyUsername',
    'proxyPassword',
    'proxyNodeId',
    'updatedAtMs',
  ];

  final ValueNotifier<int> revision = ValueNotifier<int>(0);

  bool _prefsLoaded = false;
  bool _autoSyncEnabled = true;
  int _lastSyncMs = 0;
  bool _isSyncing = false;
  String _lastSyncSummary = '';

  bool get autoSyncEnabled => _autoSyncEnabled;
  int get lastSyncMs => _lastSyncMs;
  bool get isSyncing => _isSyncing;
  String get lastSyncSummary => _lastSyncSummary;

  static bool isBuiltInId(String id) =>
      id == 'builtin_backend_ws' || id == 'builtin_local_shell';

  static Map<String, dynamic>? normalizeHostMap(Map<String, dynamic> raw) {
    final id = (raw['id'] ?? '').toString().trim();
    if (id.isEmpty || isBuiltInId(id)) return null;
    final kind = (raw['kind'] ?? 'ssh2').toString().trim();
    if (kind != 'ssh2') return null;
    final host = (raw['host'] ?? '').toString().trim();
    if (host.isEmpty) return null;

    final updatedAtMs = int.tryParse((raw['updatedAtMs'] ?? 0).toString()) ?? 0;
    final port = (int.tryParse((raw['port'] ?? 22).toString()) ?? 22).clamp(1, 65535);
    final proxyPort =
        (int.tryParse((raw['proxyPort'] ?? 1080).toString()) ?? 1080)
            .clamp(1, 65535);
    final rawDns = raw['useSystemDns'];
    final bool useSystemDns = rawDns is bool
        ? rawDns
        : (rawDns is num
            ? rawDns != 0
            : (rawDns is String
                ? !const {'false', '0', 'no'}
                    .contains(rawDns.trim().toLowerCase())
                : true));

    final rawProxyMode = (raw['proxyMode'] ?? 'none').toString().trim().toLowerCase();
    final String proxyMode = switch (rawProxyMode) {
      'socks5' || 'socks' => 'socks5',
      'http' || 'https' => 'http',
      'appglobal' || 'app_global' || 'global' || 'node' => 'appGlobal',
      _ => 'none',
    };

    return <String, dynamic>{
      'id': id,
      'name': (raw['name'] ?? '').toString(),
      'group': (raw['group'] ?? '默认分组').toString(),
      'kind': 'ssh2',
      'host': host,
      'port': port,
      'username': (raw['username'] ?? 'root').toString(),
      'authType': (raw['authType'] ?? 'password').toString(),
      'password': (raw['password'] ?? '').toString(),
      'privateKeyPem': (raw['privateKeyPem'] ?? '').toString(),
      'passphrase': (raw['passphrase'] ?? '').toString(),
      'initialSftpPath': (raw['initialSftpPath'] ?? '/').toString(),
      'startupCommand': (raw['startupCommand'] ?? '').toString(),
      'notes': (raw['notes'] ?? '').toString(),
      'useSystemDns': useSystemDns,
      'customDns': (raw['customDns'] ?? '').toString(),
      'proxyMode': proxyMode,
      'proxyHost': (raw['proxyHost'] ?? '').toString(),
      'proxyPort': proxyPort,
      'proxyUsername': (raw['proxyUsername'] ?? '').toString(),
      'proxyPassword': (raw['proxyPassword'] ?? '').toString(),
      'proxyNodeId': (raw['proxyNodeId'] ?? '').toString(),
      'updatedAtMs': updatedAtMs > 0 ? updatedAtMs : 0,
    };
  }

  static bool _hostMapsEqual(
    Map<String, dynamic> a,
    Map<String, dynamic> b,
  ) {
    for (final k in _syncedDataKeys) {
      if (a[k] != b[k]) return false;
    }
    return true;
  }

  static Map<String, int> pruneTombstones(
    Map<String, int> input, {
    int? nowMs,
  }) {
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    final cutoff = now - tombstoneRetentionMs;
    final out = <String, int>{};
    input.forEach((id, ts) {
      if (id.isNotEmpty && !isBuiltInId(id) && ts >= cutoff && ts > 0) {
        out[id] = ts;
      }
    });
    return out;
  }

  /// Pure deterministic LWW + tombstone merge between [local] and [remote].
  static TerminalHostMergeResult mergeSnapshots({
    required TerminalHostSyncSnapshot local,
    required TerminalHostSyncSnapshot remote,
    int? nowMs,
  }) {
    final localById = <String, Map<String, dynamic>>{};
    for (final h in local.hosts) {
      final norm = normalizeHostMap(h);
      if (norm != null) {
        localById[norm['id'] as String] = norm;
      }
    }

    final remoteById = <String, Map<String, dynamic>>{};
    for (final h in remote.hosts) {
      final norm = normalizeHostMap(h);
      if (norm != null) {
        remoteById[norm['id'] as String] = norm;
      }
    }

    final localDel = pruneTombstones(local.tombstones, nowMs: nowMs);
    final remoteDel = pruneTombstones(remote.tombstones, nowMs: nowMs);

    final allIds = <String>{
      ...localById.keys,
      ...remoteById.keys,
      ...localDel.keys,
      ...remoteDel.keys,
    };

    final mergedHosts = <Map<String, dynamic>>[];
    final mergedTombstones = <String, int>{};
    bool localChanged = false;
    bool remoteNeedsUpdate = false;
    int addedCount = 0;
    int updatedCount = 0;
    int deletedCount = 0;

    for (final id in allIds) {
      final lHost = localById[id];
      final rHost = remoteById[id];
      final lTs = lHost != null ? (lHost['updatedAtMs'] as int) : -1;
      final rTs = rHost != null ? (rHost['updatedAtMs'] as int) : -1;
      final delTs = max(localDel[id] ?? 0, remoteDel[id] ?? 0);

      Map<String, dynamic>? winner;
      if (lHost != null && rHost != null) {
        // On equal timestamps, keep local to avoid needless churn.
        winner = rTs > lTs ? rHost : lHost;
      } else {
        winner = lHost ?? rHost;
      }

      final winTs = winner != null ? (winner['updatedAtMs'] as int) : -1;

      if (delTs > 0 && (winner == null || delTs >= winTs)) {
        mergedTombstones[id] = delTs;
        if (lHost != null) {
          localChanged = true;
          deletedCount++;
        } else if ((localDel[id] ?? 0) < delTs) {
          localChanged = true;
        }
        if (rHost != null || (remoteDel[id] ?? 0) < delTs) {
          remoteNeedsUpdate = true;
        }
      } else if (winner != null) {
        mergedHosts.add(winner);
        if (lHost == null) {
          localChanged = true;
          addedCount++;
        } else if (!_hostMapsEqual(lHost, winner)) {
          localChanged = true;
          updatedCount++;
        }
        if (rHost == null || !_hostMapsEqual(rHost, winner)) {
          remoteNeedsUpdate = true;
        }
        if (localDel.containsKey(id)) {
          localChanged = true;
        }
        if (remoteDel.containsKey(id)) {
          remoteNeedsUpdate = true;
        }
      }
    }

    // Preserve local ordering first, then append newly merged remote entries
    // sorted by name for stable UI presentation.
    final localOrder = <String, int>{};
    for (var i = 0; i < local.hosts.length; i++) {
      final id = (local.hosts[i]['id'] ?? '').toString();
      if (id.isNotEmpty && !localOrder.containsKey(id)) {
        localOrder[id] = i;
      }
    }
    mergedHosts.sort((a, b) {
      final ai = localOrder[a['id'] as String];
      final bi = localOrder[b['id'] as String];
      if (ai != null && bi != null) return ai.compareTo(bi);
      if (ai != null) return -1;
      if (bi != null) return 1;
      final aName = (a['name'] ?? '').toString();
      final bName = (b['name'] ?? '').toString();
      return aName.compareTo(bName);
    });

    return TerminalHostMergeResult(
      merged: TerminalHostSyncSnapshot(
        hosts: mergedHosts,
        tombstones: mergedTombstones,
      ),
      localChanged: localChanged,
      remoteNeedsUpdate: remoteNeedsUpdate,
      addedCount: addedCount,
      updatedCount: updatedCount,
      deletedCount: deletedCount,
    );
  }

  Future<void> ensureLoaded() async {
    if (_prefsLoaded) return;
    await reloadPreferences();
  }

  Future<void> reloadPreferences() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      _autoSyncEnabled = prefs.getBool(prefAutoSyncEnabledKey) ?? true;
      _lastSyncMs = prefs.getInt(prefLastSyncMsKey) ?? 0;
      _prefsLoaded = true;
      notifyListeners();
    } catch (_) {}
  }

  Future<void> setAutoSyncEnabled(bool enabled) async {
    _autoSyncEnabled = enabled;
    _prefsLoaded = true;
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(prefAutoSyncEnabledKey, enabled);
    } catch (_) {}
  }

  void setSyncing(bool syncing) {
    if (_isSyncing == syncing) return;
    _isSyncing = syncing;
    notifyListeners();
  }

  Future<void> markSynced({
    required String summary,
    int? timestampMs,
  }) async {
    final ts = timestampMs ?? DateTime.now().millisecondsSinceEpoch;
    _lastSyncMs = ts;
    _lastSyncSummary = summary;
    _prefsLoaded = true;
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt(prefLastSyncMsKey, ts);
    } catch (_) {}
  }

  Future<TerminalHostSyncSnapshot> loadLocalSnapshot() async {
    final prefs = await SharedPreferences.getInstance();
    final hosts = <Map<String, dynamic>>[];
    final rawHosts = prefs.getString(prefHostsKey);
    if (rawHosts != null && rawHosts.isNotEmpty) {
      try {
        final decoded = jsonDecode(rawHosts);
        if (decoded is List) {
          for (final item in decoded) {
            if (item is Map) {
              final norm = normalizeHostMap(Map<String, dynamic>.from(item));
              if (norm != null) hosts.add(norm);
            }
          }
        }
      } catch (_) {}
    }

    var tombstones = <String, int>{};
    final rawDel = prefs.getString(prefDeletedHostsKey);
    if (rawDel != null && rawDel.isNotEmpty) {
      try {
        final decoded = jsonDecode(rawDel);
        if (decoded is Map) {
          decoded.forEach((key, value) {
            final id = key.toString().trim();
            final ts = int.tryParse(value.toString()) ?? 0;
            if (id.isNotEmpty && !isBuiltInId(id) && ts > 0) {
              tombstones[id] = ts;
            }
          });
        }
      } catch (_) {}
    }
    tombstones = pruneTombstones(tombstones);

    return TerminalHostSyncSnapshot(
      hosts: hosts,
      tombstones: tombstones,
    );
  }

  Future<void> saveSnapshot(
    TerminalHostSyncSnapshot snapshot, {
    bool bumpRevision = true,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    final cleanTombstones = pruneTombstones(snapshot.tombstones);
    await prefs.setString(prefHostsKey, jsonEncode(snapshot.hosts));
    await prefs.setString(prefDeletedHostsKey, jsonEncode(cleanTombstones));
    if (bumpRevision) {
      revision.value++;
    }
    notifyListeners();
  }

  /// Saves the local host list from [TerminalScreen], recording deletion
  /// tombstones for any IDs in [deletedIds] and clearing tombstones for active IDs.
  Future<TerminalHostSyncSnapshot> saveLocalHosts(
    List<Map<String, dynamic>> rawHosts, {
    Iterable<String> deletedIds = const [],
  }) async {
    final existing = await loadLocalSnapshot();
    final nextTombstones = Map<String, int>.from(existing.tombstones);
    final nowMs = DateTime.now().millisecondsSinceEpoch;

    final normalized = <Map<String, dynamic>>[];
    final activeIds = <String>{};
    for (final raw in rawHosts) {
      final norm = normalizeHostMap(raw);
      if (norm != null) {
        normalized.add(norm);
        final id = norm['id'] as String;
        activeIds.add(id);
        nextTombstones.remove(id);
      }
    }

    for (final delId in deletedIds) {
      final id = delId.trim();
      if (id.isNotEmpty && !isBuiltInId(id) && !activeIds.contains(id)) {
        nextTombstones[id] = nowMs;
      }
    }

    final snapshot = TerminalHostSyncSnapshot(
      hosts: normalized,
      tombstones: pruneTombstones(nextTombstones, nowMs: nowMs),
    );
    await saveSnapshot(snapshot, bumpRevision: false);
    return snapshot;
  }

  /// Applies an incoming remote sync payload using LWW + tombstone resolution.
  /// Bumps [revision] only when local state actually changed so open
  /// `TerminalScreen` instances update seamlessly in real time.
  Future<TerminalHostMergeResult> applyRemoteSnapshot(
    Map<String, dynamic> remotePayload, {
    String sourceName = '',
  }) async {
    final local = await loadLocalSnapshot();
    final remote = TerminalHostSyncSnapshot.fromPayload(remotePayload);
    final result = mergeSnapshots(local: local, remote: remote);

    if (result.localChanged) {
      await saveSnapshot(result.merged, bumpRevision: true);
    }

    final parts = <String>[];
    if (result.addedCount > 0) parts.add('新增 ${result.addedCount}');
    if (result.updatedCount > 0) parts.add('更新 ${result.updatedCount}');
    if (result.deletedCount > 0) parts.add('删除 ${result.deletedCount}');
    final label = sourceName.trim().isEmpty ? '远端设备' : sourceName.trim();
    final summary = parts.isEmpty
        ? '已与「$label」保持一致'
        : '已从「$label」同步：${parts.join('，')}';
    await markSynced(summary: summary);
    return result;
  }

  String formatLastSyncTime() {
    if (_lastSyncMs <= 0) return '尚未同步';
    final dt = DateTime.fromMillisecondsSinceEpoch(_lastSyncMs);
    final diff = DateTime.now().difference(dt);
    if (diff.inSeconds < 60) return '刚刚';
    if (diff.inMinutes < 60) return '${diff.inMinutes} 分钟前';
    if (diff.inHours < 24) return '${diff.inHours} 小时前';
    final mm = dt.month.toString().padLeft(2, '0');
    final dd = dt.day.toString().padLeft(2, '0');
    final hh = dt.hour.toString().padLeft(2, '0');
    final mi = dt.minute.toString().padLeft(2, '0');
    return '$mm-$dd $hh:$mi';
  }
}
