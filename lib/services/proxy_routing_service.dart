import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:http/io_client.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/models.dart';
import 'api_client.dart';
import 'desktop_config_backup_service.dart';
import 'm3u8_ad_remover.dart';
import 'modern_proxy_protocols.dart';

/// Default subscription URL requested by the user.
const String kDefaultLiangxinSubscriptionUrl =
    'https://liangxin.xyz/api/v1/liangxin?OwO=7f2829c9267eb9c6d1f4d4b467a0e9fc';

/// Proxy selection strategy when proxy is enabled.
enum ProxySelectionMode {
  /// User manually locks a specific proxy node.
  manual,

  /// System automatically benchmarks nodes and switches to the fastest reachable node.
  autoFastest,
}

/// Request scenarios across the application that can be routed independently.
enum RequestScenario {
  /// VOD catalog, category browsing, detail & aggregated search APIs
  vodApi,

  /// VOD video stream playback (.m3u8 / .mp4) & ad-stripping segment fetches
  vodStream,

  /// Live TV playlist fetching, health check & live channel playback
  liveStream,

  /// Telegram account sync, chat messages, avatars, media streaming & notifications
  telegram,

  /// Primary backend server APIs (login, settings, downloads, media library, 115)
  backendApi,

  /// Subscription updates, DoH lookups & external webpage video extraction
  externalWeb,
}

extension RequestScenarioMeta on RequestScenario {
  String get label {
    switch (this) {
      case RequestScenario.vodApi:
        return '影视点播目录与搜索';
      case RequestScenario.vodStream:
        return '点播视频流播放';
      case RequestScenario.liveStream:
        return '电视直播源与频道流';
      case RequestScenario.telegram:
        return 'Telegram 消息与媒体';
      case RequestScenario.backendApi:
        return '主服务端控制接口';
      case RequestScenario.externalWeb:
        return '订阅更新与网页嗅探';
    }
  }

  String get subtitle {
    switch (this) {
      case RequestScenario.vodApi:
        return '片源分类列表、影视详情、多站聚合搜索请求';
      case RequestScenario.vodStream:
        return '点播 M3U8/MP4 视频流播放及去广告切片拉取';
      case RequestScenario.liveStream:
        return 'IPTV 节目单拉取、频道测速与直播流播放';
      case RequestScenario.telegram:
        return 'Telegram 会话列表、高清头像、视频播放与实时通知';
      case RequestScenario.backendApi:
        return '主服务器认证、下载工作台、媒体库文件与 115 网盘';
      case RequestScenario.externalWeb:
        return '代理机场订阅更新、DoH 域名解析与外部网页视频嗅探';
    }
  }
}

/// How requests in a specific [RequestScenario] should be routed.
enum ScenarioRouteMode {
  /// Follow global `proxyEnabled` switch (uses active/fastest node when enabled, direct when off).
  followGlobal,

  /// Always connect directly from the client device without any proxy.
  direct,

  /// Always route through the selected/fastest proxy node (even if global switch is off, or when enabled).
  proxyNode,

  /// Route via the backend server relay (`/api/vod/proxy`, `/api/vod/list`, etc.).
  serverRelay,

  /// Smart split-tunneling: overseas/restricted domains use proxy node; domestic/LAN/IPv6 go direct with fallback.
  smartAuto,
}

extension ScenarioRouteModeMeta on ScenarioRouteMode {
  String get label {
    switch (this) {
      case ScenarioRouteMode.followGlobal:
        return '跟随全局开关';
      case ScenarioRouteMode.direct:
        return '强制直连';
      case ScenarioRouteMode.proxyNode:
        return '走代理节点';
      case ScenarioRouteMode.serverRelay:
        return '服务端中转';
      case ScenarioRouteMode.smartAuto:
        return '智能分流';
    }
  }

  String get shortBadge {
    switch (this) {
      case ScenarioRouteMode.followGlobal:
        return '跟随全局';
      case ScenarioRouteMode.direct:
        return '直连';
      case ScenarioRouteMode.proxyNode:
        return '代理节点';
      case ScenarioRouteMode.serverRelay:
        return '服务端中转';
      case ScenarioRouteMode.smartAuto:
        return '智能分流';
    }
  }

  String get description {
    switch (this) {
      case ScenarioRouteMode.followGlobal:
        return '全局代理开启时走当前/最快节点，关闭时直连';
      case ScenarioRouteMode.direct:
        return '始终由本机直接发起网络请求，不经过任何代理';
      case ScenarioRouteMode.proxyNode:
        return '强制通过订阅代理节点（或本场景指定节点）转发';
      case ScenarioRouteMode.serverRelay:
        return '通过后端主服务器代理接口中转请求与视频流';
      case ScenarioRouteMode.smartAuto:
        return '海外/受限域名自动走代理节点，国内 CDN 与局域网直连';
    }
  }
}

/// Per-scenario routing configuration.
class ScenarioRuleConfig {
  final RequestScenario scenario;
  final ScenarioRouteMode mode;

  /// Optional specific proxy node ID bound to this scenario.
  /// If empty/null, uses the global active node (manual selection or auto-fastest).
  final String? specificNodeId;

  const ScenarioRuleConfig({
    required this.scenario,
    this.mode = ScenarioRouteMode.followGlobal,
    this.specificNodeId,
  });

  ScenarioRuleConfig copyWith({
    ScenarioRouteMode? mode,
    String? specificNodeId,
    bool clearSpecificNode = false,
  }) {
    return ScenarioRuleConfig(
      scenario: scenario,
      mode: mode ?? this.mode,
      specificNodeId:
          clearSpecificNode ? null : (specificNodeId ?? this.specificNodeId),
    );
  }

  Map<String, dynamic> toJson() => {
        'scenario': scenario.name,
        'mode': mode.name,
        if (specificNodeId != null && specificNodeId!.isNotEmpty)
          'specificNodeId': specificNodeId,
      };

  factory ScenarioRuleConfig.fromJson(
    RequestScenario scenario,
    Map<String, dynamic> json,
  ) {
    final modeStr = (json['mode'] ?? 'followGlobal').toString();
    final mode = ScenarioRouteMode.values.firstWhere(
      (m) => m.name == modeStr,
      orElse: () => ScenarioRouteMode.followGlobal,
    );
    final nodeId = (json['specificNodeId'] ?? '').toString().trim();
    return ScenarioRuleConfig(
      scenario: scenario,
      mode: mode,
      specificNodeId: nodeId.isEmpty ? null : nodeId,
    );
  }
}

/// Represents a proxy subscription source (e.g. V2Board / Clash / Base64 subscription link).
class ProxySubscription {
  final String id;
  final String name;
  final String url;
  final bool enabled;
  final int autoUpdateHours;
  final int lastUpdatedAtMs;
  final int nodeCount;
  final int? uploadBytes;
  final int? downloadBytes;
  final int? totalBytes;
  final int? expireTimestampSec;
  final String lastError;
  final String customUserAgent;

  const ProxySubscription({
    required this.id,
    required this.name,
    required this.url,
    this.enabled = true,
    this.autoUpdateHours = 12,
    this.lastUpdatedAtMs = 0,
    this.nodeCount = 0,
    this.uploadBytes,
    this.downloadBytes,
    this.totalBytes,
    this.expireTimestampSec,
    this.lastError = '',
    this.customUserAgent = '',
  });

  double? get usedTrafficRatio {
    final total = totalBytes;
    if (total == null || total <= 0) return null;
    final used = (uploadBytes ?? 0) + (downloadBytes ?? 0);
    return (used / total).clamp(0.0, 1.0);
  }

  String get formattedTrafficSummary {
    final total = totalBytes;
    if (total == null || total <= 0) return '';
    final used = (uploadBytes ?? 0) + (downloadBytes ?? 0);
    return '${_formatBytes(used)} / ${_formatBytes(total)}';
  }

  static String _formatBytes(int bytes) {
    if (bytes <= 0) return '0 B';
    const kb = 1024.0;
    const mb = kb * 1024;
    const gb = mb * 1024;
    const tb = gb * 1024;
    if (bytes >= tb) return '${(bytes / tb).toStringAsFixed(2)} TB';
    if (bytes >= gb) return '${(bytes / gb).toStringAsFixed(2)} GB';
    if (bytes >= mb) return '${(bytes / mb).toStringAsFixed(1)} MB';
    return '${(bytes / kb).toStringAsFixed(0)} KB';
  }

  ProxySubscription copyWith({
    String? id,
    String? name,
    String? url,
    bool? enabled,
    int? autoUpdateHours,
    int? lastUpdatedAtMs,
    int? nodeCount,
    int? uploadBytes,
    int? downloadBytes,
    int? totalBytes,
    int? expireTimestampSec,
    String? lastError,
    String? customUserAgent,
  }) {
    return ProxySubscription(
      id: id ?? this.id,
      name: name ?? this.name,
      url: url ?? this.url,
      enabled: enabled ?? this.enabled,
      autoUpdateHours: autoUpdateHours ?? this.autoUpdateHours,
      lastUpdatedAtMs: lastUpdatedAtMs ?? this.lastUpdatedAtMs,
      nodeCount: nodeCount ?? this.nodeCount,
      uploadBytes: uploadBytes ?? this.uploadBytes,
      downloadBytes: downloadBytes ?? this.downloadBytes,
      totalBytes: totalBytes ?? this.totalBytes,
      expireTimestampSec: expireTimestampSec ?? this.expireTimestampSec,
      lastError: lastError ?? this.lastError,
      customUserAgent: customUserAgent ?? this.customUserAgent,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'url': url,
        'enabled': enabled,
        'autoUpdateHours': autoUpdateHours,
        'lastUpdatedAtMs': lastUpdatedAtMs,
        'nodeCount': nodeCount,
        if (uploadBytes != null) 'uploadBytes': uploadBytes,
        if (downloadBytes != null) 'downloadBytes': downloadBytes,
        if (totalBytes != null) 'totalBytes': totalBytes,
        if (expireTimestampSec != null)
          'expireTimestampSec': expireTimestampSec,
        'lastError': lastError,
        'customUserAgent': customUserAgent,
      };

  factory ProxySubscription.fromJson(Map<String, dynamic> json) {
    return ProxySubscription(
      id: (json['id'] ?? '').toString(),
      name: (json['name'] ?? '代理订阅').toString(),
      url: (json['url'] ?? '').toString(),
      enabled: json['enabled'] != false,
      autoUpdateHours:
          int.tryParse((json['autoUpdateHours'] ?? 12).toString()) ?? 12,
      lastUpdatedAtMs:
          int.tryParse((json['lastUpdatedAtMs'] ?? 0).toString()) ?? 0,
      nodeCount: int.tryParse((json['nodeCount'] ?? 0).toString()) ?? 0,
      uploadBytes: json['uploadBytes'] != null
          ? int.tryParse(json['uploadBytes'].toString())
          : null,
      downloadBytes: json['downloadBytes'] != null
          ? int.tryParse(json['downloadBytes'].toString())
          : null,
      totalBytes: json['totalBytes'] != null
          ? int.tryParse(json['totalBytes'].toString())
          : null,
      expireTimestampSec: json['expireTimestampSec'] != null
          ? int.tryParse(json['expireTimestampSec'].toString())
          : null,
      lastError: (json['lastError'] ?? '').toString(),
      customUserAgent: (json['customUserAgent'] ?? '').toString(),
    );
  }
}

/// Represents an individual proxy node (parsed from a subscription, synced from server, or added manually).
class ProxyNode {
  final String id;
  final String subscriptionId; // 'manual', 'server', or subscription ID
  final String name;
  final String protocol; // ss, ssr, trojan, vmess, vless, socks5, http, https, hysteria2, tuic, anytls
  final String server;
  final int port;
  final String username;
  final String password;
  final String cipher;
  final String sni;
  final bool skipCertVerify;
  final String network; // tcp, ws, grpc, h2, quic
  final String wsPath;
  final String wsHost;
  final bool tls;
  final String obfs; // salamander, http, tls, ''
  final String obfsPassword;
  final String alpn;
  final String portHopping; // e.g. '20000-50000' for HY2 mport/ports
  final String publicKey; // pbk for VLESS Reality
  final String shortId; // sid for VLESS Reality
  final String flow; // xtls-rprx-vision for VLESS
  final String grpcServiceName;
  final int alterId;
  final String rawUri;
  final bool enabled;
  final bool favorite;
  /// Real end-to-end proxy tunnel HTTP round-trip latency in ms (`null` = untested, `-1` = timeout/error, `>0` = verified tunnel RTT).
  final int? latencyMs;
  /// Raw entry-hop TCP/TLS/QUIC handshake ping in ms (for reference only; never used alone to claim tunnel connectivity).
  final int? tcpPingMs;
  /// Measured real proxy tunnel transfer throughput in KB/s (`>0` when verified).
  final int? speedKbps;
  final int lastTestedAtMs;

  const ProxyNode({
    required this.id,
    this.subscriptionId = 'manual',
    required this.name,
    required this.protocol,
    required this.server,
    required this.port,
    this.username = '',
    this.password = '',
    this.cipher = 'aes-256-gcm',
    this.sni = '',
    this.skipCertVerify = true,
    this.network = 'tcp',
    this.wsPath = '',
    this.wsHost = '',
    this.tls = false,
    this.obfs = '',
    this.obfsPassword = '',
    this.alpn = '',
    this.portHopping = '',
    this.publicKey = '',
    this.shortId = '',
    this.flow = '',
    this.grpcServiceName = '',
    this.alterId = 0,
    this.rawUri = '',
    this.enabled = true,
    this.favorite = false,
    this.latencyMs,
    this.tcpPingMs,
    this.speedKbps,
    this.lastTestedAtMs = 0,
  });

  /// Detects informational/fake subscription nodes such as `"剩余流量：..."`, `"套餐到期：..."`, `"官网：..."`.
  bool get isInfoNode {
    final lowerName = name.toLowerCase();
    const infoKeywords = [
      '剩余流量',
      '套餐到期',
      '距离下次重置',
      '过期时间',
      '到期时间',
      '官网',
      '网址',
      '防失联',
      '群组',
      '公告',
      '流量重置',
      '请更新订阅',
      '不支持',
      '推荐客户端',
      '内核版本',
      '版本过低',
    ];
    for (final kw in infoKeywords) {
      if (lowerName.contains(kw)) return true;
    }
    final h = server.trim().toLowerCase();
    if (h == '0.0.0.0' || port <= 1) {
      return true;
    }
    return false;
  }

  /// Returns true if this node's protocol and security parameters are natively
  /// supported by the built-in [LocalProxyTunnelBridge] & [ModernProxyProtocols].
  bool get isSupportedByClientTunnel {
    if (isInfoNode) return false;
    final p = protocol.toLowerCase().trim();
    if (p == 'hysteria2' ||
        p == 'hy2' ||
        p == 'tuic' ||
        p == 'vless' ||
        p == 'vmess' ||
        p == 'trojan' ||
        p == 'anytls' ||
        p == 'socks5' ||
        p == 'socks' ||
        p == 'http' ||
        p == 'https') {
      return true;
    }
    if (p == 'ss' || p == 'shadowsocks') {
      return LocalProxyTunnelBridge._resolveSsCipherSpec(cipher).supported ||
          ModernProxyProtocols.isShadowsocksCipherSupported(cipher);
    }
    return false;
  }

  bool get isQuicProtocol {
    final p = protocol.toLowerCase().trim();
    return p == 'hysteria2' || p == 'hy2' || p == 'tuic' || p == 'hysteria';
  }

  bool get isReachable =>
      isSupportedByClientTunnel && latencyMs != null && latencyMs! > 0;
  bool get isTimeout => latencyMs != null && latencyMs! < 0;

  /// Composite ranking score (lower is better) combining real end-to-end tunnel TTFB (`latencyMs`)
  /// and real tunnel transfer throughput (`speedKbps`).
  int get effectiveScore {
    if (!isReachable) return 999999;
    final baseLatency = latencyMs!;
    final kbps = speedKbps ?? 0;
    if (kbps <= 0) return baseLatency;
    // Reward high real throughput (up to -180ms bonus) and penalize congested tunnels (< 150 KB/s)
    if (kbps < 120) {
      return baseLatency + 350;
    }
    final speedBonus = (kbps ~/ 18).clamp(0, 180);
    return (baseLatency - speedBonus).clamp(1, 99999);
  }

  String get speedLabel {
    final kbps = speedKbps;
    if (kbps == null || kbps <= 0) return '';
    if (kbps >= 1024) {
      return '${(kbps / 1024.0).toStringAsFixed(1)} MB/s';
    }
    return '$kbps KB/s';
  }

  String get protocolBadge {
    switch (protocol.toLowerCase()) {
      case 'ss':
      case 'shadowsocks':
        return 'SS';
      case 'ssr':
        return 'SSR';
      case 'trojan':
        return 'Trojan';
      case 'vmess':
        return 'VMess';
      case 'vless':
        return publicKey.trim().isNotEmpty ? 'VLESS+R' : 'VLESS';
      case 'socks5':
      case 'socks':
        return 'SOCKS5';
      case 'http':
        return 'HTTP';
      case 'https':
        return 'HTTPS';
      case 'hysteria2':
      case 'hy2':
        return 'HY2';
      case 'hysteria':
      case 'hy':
        return 'HY1';
      case 'tuic':
        return 'TUIC';
      case 'anytls':
        return 'AnyTLS';
      default:
        return protocol.toUpperCase();
    }
  }

  /// Auto-detects country/region flag from node name or server host.
  String get regionFlag {
    final text = '$name $server'.toUpperCase();
    if (text.contains('香港') ||
        text.contains('HK') ||
        text.contains('HONGKONG') ||
        text.contains('HONG KONG')) {
      return '🇭🇰';
    }
    if (text.contains('日本') ||
        text.contains('JP') ||
        text.contains('JAPAN') ||
        text.contains('TOKYO') ||
        text.contains('OSAKA') ||
        text.contains('东京') ||
        text.contains('大阪')) {
      return '🇯🇵';
    }
    if (text.contains('新加坡') ||
        text.contains('狮城') ||
        text.contains('SG') ||
        text.contains('SINGAPORE')) {
      return '🇸🇬';
    }
    if (text.contains('台湾') ||
        text.contains('台北') ||
        text.contains('TW') ||
        text.contains('TAIWAN')) {
      return '🇹🇼';
    }
    if (text.contains('美国') ||
        text.contains('US') ||
        text.contains('USA') ||
        text.contains('洛杉矶') ||
        text.contains('圣何塞') ||
        text.contains('硅谷') ||
        text.contains('西雅图')) {
      return '🇺🇸';
    }
    if (text.contains('韩国') ||
        text.contains('首尔') ||
        text.contains('KR') ||
        text.contains('KOREA')) {
      return '🇰🇷';
    }
    if (text.contains('英国') ||
        text.contains('伦敦') ||
        text.contains('UK') ||
        text.contains('GB')) {
      return '🇬🇧';
    }
    if (text.contains('德国') ||
        text.contains('法兰克福') ||
        text.contains('DE') ||
        text.contains('GERMANY')) {
      return '🇩🇪';
    }
    if (text.contains('法国') || text.contains('FR') || text.contains('FRANCE')) {
      return '🇫🇷';
    }
    if (text.contains('加拿大') || text.contains('CA') || text.contains('CANADA')) {
      return '🇨🇦';
    }
    if (text.contains('澳大利亚') ||
        text.contains('澳洲') ||
        text.contains('AU') ||
        text.contains('SYDNEY')) {
      return '🇦🇺';
    }
    if (text.contains('俄罗斯') || text.contains('RU') || text.contains('MOSCOW')) {
      return '🇷🇺';
    }
    if (text.contains('印度') || text.contains('IN') || text.contains('MUMBAI')) {
      return '🇮🇳';
    }
    if (text.contains('马来西亚') || text.contains('MY')) {
      return '🇲🇾';
    }
    if (text.contains('泰国') || text.contains('TH')) {
      return '🇹🇭';
    }
    if (text.contains('土耳其') || text.contains('TR')) {
      return '🇹🇷';
    }
    return '🌐';
  }

  String get regionCategory {
    final f = regionFlag;
    switch (f) {
      case '🇭🇰':
        return '香港';
      case '🇯🇵':
        return '日本';
      case '🇸🇬':
        return '新加坡';
      case '🇹🇼':
        return '台湾';
      case '🇺🇸':
        return '美国';
      case '🇰🇷':
        return '韩国';
      default:
        return '其他地区';
    }
  }

  String get displayTitle {
    final trimmed = name.trim();
    if (trimmed.isEmpty) return '$regionFlag $server:$port';
    // Avoid doubling the flag if name already contains it
    if (trimmed.contains(regionFlag) && regionFlag != '🌐') {
      return trimmed;
    }
    return '$regionFlag $trimmed';
  }

  String get latencyLabel {
    if (latencyMs == null) return '未测速';
    if (latencyMs! < 0) return '超时';
    final spd = speedLabel;
    return spd.isNotEmpty ? '$latencyMs ms · $spd' : '$latencyMs ms';
  }

  String toShareUri() {
    if (rawUri.trim().isNotEmpty && rawUri.contains('://')) {
      return rawUri.trim();
    }
    final tag = Uri.encodeComponent(name.isEmpty ? '$server:$port' : name);
    switch (protocol.toLowerCase()) {
      case 'ss':
        final userInfo = '${cipher.isEmpty ? "aes-256-gcm" : cipher}:$password';
        final b64 =
            base64Url.encode(utf8.encode(userInfo)).replaceAll('=', '');
        return 'ss://$b64@$server:$port#$tag';
      case 'trojan':
        final pwd = Uri.encodeComponent(password);
        final effectiveSni = sni.isNotEmpty ? sni : server;
        return 'trojan://$pwd@$server:$port?sni=$effectiveSni&allowInsecure=${skipCertVerify ? 1 : 0}#$tag';
      case 'vmess':
        final vmessMap = {
          'v': '2',
          'ps': name,
          'add': server,
          'port': port.toString(),
          'id': password,
          'aid': '0',
          'scy': cipher.isEmpty ? 'auto' : cipher,
          'net': network.isEmpty ? 'tcp' : network,
          'type': 'none',
          'host': wsHost,
          'path': wsPath,
          'tls': tls ? 'tls' : '',
          'sni': sni,
        };
        final b64 = base64Encode(utf8.encode(jsonEncode(vmessMap)));
        return 'vmess://$b64';
      case 'vless':
        final effectiveSni = sni.isNotEmpty ? sni : server;
        final sec = publicKey.isNotEmpty ? 'reality' : (tls ? 'tls' : 'none');
        final extras = <String>[
          'security=$sec',
          'sni=${Uri.encodeQueryComponent(effectiveSni)}',
          'type=${Uri.encodeQueryComponent(network)}',
          if (flow.isNotEmpty) 'flow=${Uri.encodeQueryComponent(flow)}',
          if (publicKey.isNotEmpty) 'pbk=${Uri.encodeQueryComponent(publicKey)}',
          if (shortId.isNotEmpty) 'sid=${Uri.encodeQueryComponent(shortId)}',
          if (wsPath.isNotEmpty) 'path=${Uri.encodeQueryComponent(wsPath)}',
          if (wsHost.isNotEmpty) 'host=${Uri.encodeQueryComponent(wsHost)}',
          if (grpcServiceName.isNotEmpty)
            'serviceName=${Uri.encodeQueryComponent(grpcServiceName)}',
        ];
        return 'vless://${Uri.encodeComponent(password)}@$server:$port?${extras.join('&')}#$tag';
      case 'hysteria2':
      case 'hy2':
        final effectiveSni = sni.isNotEmpty ? sni : server;
        final qp = <String>[
          'sni=${Uri.encodeQueryComponent(effectiveSni)}',
          'insecure=${skipCertVerify ? 1 : 0}',
          if (obfs.isNotEmpty) 'obfs=${Uri.encodeQueryComponent(obfs)}',
          if (obfsPassword.isNotEmpty)
            'obfs-password=${Uri.encodeQueryComponent(obfsPassword)}',
          if (portHopping.isNotEmpty)
            'mport=${Uri.encodeQueryComponent(portHopping)}',
          if (alpn.isNotEmpty) 'alpn=${Uri.encodeQueryComponent(alpn)}',
        ];
        return 'hy2://${Uri.encodeComponent(password)}@$server:$port?${qp.join('&')}#$tag';
      case 'tuic':
        final effectiveSni = sni.isNotEmpty ? sni : server;
        final userPart = username.isNotEmpty
            ? '${Uri.encodeComponent(username)}:${Uri.encodeComponent(password)}'
            : Uri.encodeComponent(password);
        return 'tuic://$userPart@$server:$port?sni=${Uri.encodeQueryComponent(effectiveSni)}&alpn=${Uri.encodeQueryComponent(alpn.isEmpty ? "h3" : alpn)}&allow_insecure=${skipCertVerify ? 1 : 0}#$tag';
      case 'anytls':
        final effectiveSni = sni.isNotEmpty ? sni : server;
        return 'anytls://${Uri.encodeComponent(password)}@$server:$port?sni=${Uri.encodeQueryComponent(effectiveSni)}&insecure=${skipCertVerify ? 1 : 0}#$tag';
      case 'socks5':
        final auth = username.isNotEmpty
            ? '${Uri.encodeComponent(username)}:${Uri.encodeComponent(password)}@'
            : '';
        return 'socks5://$auth$server:$port#$tag';
      case 'http':
      case 'https':
      default:
        final scheme = protocol.toLowerCase() == 'https' ? 'https' : 'http';
        final auth = username.isNotEmpty
            ? '${Uri.encodeComponent(username)}:${Uri.encodeComponent(password)}@'
            : '';
        return '$scheme://$auth$server:$port#$tag';
    }
  }

  ProxyNode copyWith({
    String? id,
    String? subscriptionId,
    String? name,
    String? protocol,
    String? server,
    int? port,
    String? username,
    String? password,
    String? cipher,
    String? sni,
    bool? skipCertVerify,
    String? network,
    String? wsPath,
    String? wsHost,
    bool? tls,
    String? obfs,
    String? obfsPassword,
    String? alpn,
    String? portHopping,
    String? publicKey,
    String? shortId,
    String? flow,
    String? grpcServiceName,
    int? alterId,
    String? rawUri,
    bool? enabled,
    bool? favorite,
    int? latencyMs,
    int? tcpPingMs,
    int? speedKbps,
    bool clearLatency = false,
    int? lastTestedAtMs,
  }) {
    return ProxyNode(
      id: id ?? this.id,
      subscriptionId: subscriptionId ?? this.subscriptionId,
      name: name ?? this.name,
      protocol: protocol ?? this.protocol,
      server: server ?? this.server,
      port: port ?? this.port,
      username: username ?? this.username,
      password: password ?? this.password,
      cipher: cipher ?? this.cipher,
      sni: sni ?? this.sni,
      skipCertVerify: skipCertVerify ?? this.skipCertVerify,
      network: network ?? this.network,
      wsPath: wsPath ?? this.wsPath,
      wsHost: wsHost ?? this.wsHost,
      tls: tls ?? this.tls,
      obfs: obfs ?? this.obfs,
      obfsPassword: obfsPassword ?? this.obfsPassword,
      alpn: alpn ?? this.alpn,
      portHopping: portHopping ?? this.portHopping,
      publicKey: publicKey ?? this.publicKey,
      shortId: shortId ?? this.shortId,
      flow: flow ?? this.flow,
      grpcServiceName: grpcServiceName ?? this.grpcServiceName,
      alterId: alterId ?? this.alterId,
      rawUri: rawUri ?? this.rawUri,
      enabled: enabled ?? this.enabled,
      favorite: favorite ?? this.favorite,
      latencyMs: clearLatency ? null : (latencyMs ?? this.latencyMs),
      tcpPingMs: clearLatency ? null : (tcpPingMs ?? this.tcpPingMs),
      speedKbps: clearLatency ? null : (speedKbps ?? this.speedKbps),
      lastTestedAtMs: lastTestedAtMs ?? this.lastTestedAtMs,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'subscriptionId': subscriptionId,
        'name': name,
        'protocol': protocol,
        'server': server,
        'port': port,
        'username': username,
        'password': password,
        'cipher': cipher,
        'sni': sni,
        'skipCertVerify': skipCertVerify,
        'network': network,
        'wsPath': wsPath,
        'wsHost': wsHost,
        'tls': tls,
        if (obfs.isNotEmpty) 'obfs': obfs,
        if (obfsPassword.isNotEmpty) 'obfsPassword': obfsPassword,
        if (alpn.isNotEmpty) 'alpn': alpn,
        if (portHopping.isNotEmpty) 'portHopping': portHopping,
        if (publicKey.isNotEmpty) 'publicKey': publicKey,
        if (shortId.isNotEmpty) 'shortId': shortId,
        if (flow.isNotEmpty) 'flow': flow,
        if (grpcServiceName.isNotEmpty) 'grpcServiceName': grpcServiceName,
        if (alterId > 0) 'alterId': alterId,
        'rawUri': rawUri,
        'enabled': enabled,
        'favorite': favorite,
        if (latencyMs != null) 'latencyMs': latencyMs,
        if (tcpPingMs != null) 'tcpPingMs': tcpPingMs,
        if (speedKbps != null) 'speedKbps': speedKbps,
        'lastTestedAtMs': lastTestedAtMs,
      };

  factory ProxyNode.fromJson(Map<String, dynamic> json) {
    var proto = (json['protocol'] ?? 'http').toString().toLowerCase().trim();
    if (proto == 'hy2') proto = 'hysteria2';
    return ProxyNode(
      id: (json['id'] ?? '').toString(),
      subscriptionId: (json['subscriptionId'] ?? 'manual').toString(),
      name: (json['name'] ?? '未命名节点').toString(),
      protocol: proto,
      server: (json['server'] ?? '').toString(),
      port: int.tryParse((json['port'] ?? 1080).toString()) ?? 1080,
      username: (json['username'] ?? '').toString(),
      password: (json['password'] ?? '').toString(),
      cipher: (json['cipher'] ?? 'aes-256-gcm').toString(),
      sni: (json['sni'] ?? '').toString(),
      skipCertVerify: json['skipCertVerify'] != false,
      network: (json['network'] ?? 'tcp').toString(),
      wsPath: (json['wsPath'] ?? '').toString(),
      wsHost: (json['wsHost'] ?? '').toString(),
      tls: json['tls'] == true,
      obfs: (json['obfs'] ?? '').toString(),
      obfsPassword: (json['obfsPassword'] ?? '').toString(),
      alpn: (json['alpn'] ?? '').toString(),
      portHopping: (json['portHopping'] ?? '').toString(),
      publicKey: (json['publicKey'] ?? '').toString(),
      shortId: (json['shortId'] ?? '').toString(),
      flow: (json['flow'] ?? '').toString(),
      grpcServiceName: (json['grpcServiceName'] ?? '').toString(),
      alterId: int.tryParse((json['alterId'] ?? 0).toString()) ?? 0,
      rawUri: (json['rawUri'] ?? '').toString(),
      enabled: json['enabled'] != false,
      favorite: json['favorite'] == true,
      latencyMs: json['latencyMs'] != null
          ? int.tryParse(json['latencyMs'].toString())
          : null,
      tcpPingMs: json['tcpPingMs'] != null
          ? int.tryParse(json['tcpPingMs'].toString())
          : null,
      speedKbps: json['speedKbps'] != null
          ? int.tryParse(json['speedKbps'].toString())
          : null,
      lastTestedAtMs:
          int.tryParse((json['lastTestedAtMs'] ?? 0).toString()) ?? 0,
    );
  }
}

/// Multi-format parser for V2Board / Xboard / Clash / Mihomo / Base64 / URI / SIP008 proxy subscriptions.
class ProxySubscriptionParser {
  /// Parse `subscription-userinfo` HTTP header:
  /// e.g. `upload=1024; download=20480; total=107374182400; expire=1893456000`
  static ({
    int? upload,
    int? download,
    int? total,
    int? expire,
  }) parseUserInfoHeader(Map<String, String> headers) {
    String? raw;
    headers.forEach((k, v) {
      if (k.toLowerCase() == 'subscription-userinfo') {
        raw = v;
      }
    });
    if (raw == null || raw!.trim().isEmpty) {
      return (upload: null, download: null, total: null, expire: null);
    }
    int? upload;
    int? download;
    int? total;
    int? expire;
    for (final part in raw!.split(';')) {
      final eq = part.indexOf('=');
      if (eq <= 0) continue;
      final key = part.substring(0, eq).trim().toLowerCase();
      final val = int.tryParse(part.substring(eq + 1).trim());
      if (val == null) continue;
      if (key == 'upload') upload = val;
      if (key == 'download') download = val;
      if (key == 'total') total = val;
      if (key == 'expire') expire = val;
    }
    return (upload: upload, download: download, total: total, expire: expire);
  }

  static String? _tryDecodeBase64Text(String input) {
    final cleaned = input.replaceAll(RegExp(r'\s+'), '');
    if (cleaned.isEmpty) return null;
    try {
      var normalized = cleaned.replaceAll('-', '+').replaceAll('_', '/');
      final mod = normalized.length % 4;
      if (mod > 0) {
        normalized += '=' * (4 - mod);
      }
      final bytes = base64Decode(normalized);
      final text = utf8.decode(bytes, allowMalformed: true).trim();
      if (text.isNotEmpty) return text;
    } catch (_) {}
    return null;
  }

  /// Parse raw subscription body (Base64, Clash YAML, URI list, or SIP008 JSON)
  /// into a list of [ProxyNode]s.
  static List<ProxyNode> parseSubscriptionContent(
    String rawBody, {
    required String subscriptionId,
  }) {
    final trimmed = rawBody.trim();
    if (trimmed.isEmpty) return const [];

    // Reject HTML error pages (e.g. Cloudflare / Laravel 403)
    if (trimmed.startsWith('<!DOCTYPE') ||
        trimmed.toLowerCase().startsWith('<html')) {
      return const [];
    }

    // 1. Check if it's Clash YAML containing `proxies:`
    if (trimmed.contains('proxies:') ||
        RegExp(r'^\s*-\s*\{\s*name\s*:', multiLine: true).hasMatch(trimmed)) {
      final clashNodes = _parseClashYaml(trimmed, subscriptionId);
      if (clashNodes.isNotEmpty) return clashNodes;
    }

    // 2. Check if it's JSON (SIP008 or array of proxy objects)
    if (trimmed.startsWith('{') || trimmed.startsWith('[')) {
      final jsonNodes = _parseJsonProxies(trimmed, subscriptionId);
      if (jsonNodes.isNotEmpty) return jsonNodes;
    }

    // 3. Check if it's plain-text proxy URIs
    if (trimmed.contains('://')) {
      final uriNodes = _parseUriLines(trimmed, subscriptionId);
      if (uriNodes.isNotEmpty) return uriNodes;
    }

    // 4. Try Base64 decoding
    final decoded = _tryDecodeBase64Text(trimmed);
    if (decoded != null && decoded != trimmed) {
      if (decoded.contains('proxies:')) {
        final clashNodes = _parseClashYaml(decoded, subscriptionId);
        if (clashNodes.isNotEmpty) return clashNodes;
      }
      if (decoded.startsWith('{') || decoded.startsWith('[')) {
        final jsonNodes = _parseJsonProxies(decoded, subscriptionId);
        if (jsonNodes.isNotEmpty) return jsonNodes;
      }
      final uriNodes = _parseUriLines(decoded, subscriptionId);
      if (uriNodes.isNotEmpty) return uriNodes;
    }

    return const [];
  }

  static List<ProxyNode> _parseUriLines(
    String content,
    String subscriptionId,
  ) {
    final nodes = <ProxyNode>[];
    final lines = const LineSplitter().convert(content);
    for (var i = 0; i < lines.length; i++) {
      final line = lines[i].trim();
      if (line.isEmpty || line.startsWith('#') || line.startsWith('//')) {
        continue;
      }
      final parsed = parseSingleProxyUri(
        line,
        subscriptionId: subscriptionId,
        indexHint: i,
      );
      if (parsed != null && parsed.server.isNotEmpty && parsed.port > 0) {
        nodes.add(parsed);
      }
    }
    return nodes;
  }

  static String _safeDecodeUriComponent(String raw) {
    if (raw.isEmpty || !raw.contains('%')) return raw;
    try {
      return Uri.decodeComponent(raw);
    } catch (_) {
      return raw.replaceAllMapped(RegExp(r'%([0-9A-Fa-f]{2})'), (m) {
        final code = int.tryParse(m.group(1)!, radix: 16);
        return code != null ? String.fromCharCode(code) : m.group(0)!;
      });
    }
  }

  static Map<String, String> _safeSplitQuery(String query) {
    if (query.isEmpty) return const {};
    final out = <String, String>{};
    for (final seg in query.split('&')) {
      if (seg.isEmpty) continue;
      final eq = seg.indexOf('=');
      if (eq < 0) {
        out[_safeDecodeUriComponent(seg).trim()] = '1';
      } else {
        final k = _safeDecodeUriComponent(seg.substring(0, eq)).trim();
        final v = _safeDecodeUriComponent(seg.substring(eq + 1)).trim();
        if (k.isNotEmpty) out[k] = v;
      }
    }
    return out;
  }

  static ({int port, String portHopping}) _extractPortAndHopping(String rawPort) {
    final trimmed = rawPort.trim();
    if (trimmed.isEmpty) return (port: 0, portHopping: '');
    final direct = int.tryParse(trimmed);
    if (direct != null && direct > 0 && direct <= 65535) {
      return (port: direct, portHopping: '');
    }
    // Supports port hopping specifications such as `20000-50000` or `443,20000-40000`
    final firstNum = RegExp(r'(\d{1,5})').firstMatch(trimmed);
    final basePort = firstNum != null ? (int.tryParse(firstNum.group(1)!) ?? 443) : 443;
    return (
      port: (basePort > 0 && basePort <= 65535) ? basePort : 443,
      portHopping: trimmed,
    );
  }

  /// Parse a single proxy URI (`ss://`, `ssr://`, `trojan://`, `vmess://`, `vless://`, `socks5://`, `http://`, `hy2://`, `hysteria2://`, `tuic://`, `anytls://`).
  static ProxyNode? parseSingleProxyUri(
    String rawUri, {
    String subscriptionId = 'manual',
    int indexHint = 0,
  }) {
    final trimmed = rawUri.trim();
    final schemeIdx = trimmed.indexOf('://');
    if (schemeIdx <= 0) return null;
    final scheme = trimmed.substring(0, schemeIdx).toLowerCase();

    try {
      switch (scheme) {
        case 'ss':
          return _parseSsUri(trimmed, subscriptionId, indexHint);
        case 'ssr':
          return _parseSsrUri(trimmed, subscriptionId, indexHint);
        case 'vmess':
          return _parseVmessUri(trimmed, subscriptionId, indexHint);
        case 'trojan':
          return _parseTrojanOrVlessUri(
            trimmed,
            protocol: 'trojan',
            subscriptionId: subscriptionId,
            indexHint: indexHint,
          );
        case 'vless':
          return _parseTrojanOrVlessUri(
            trimmed,
            protocol: 'vless',
            subscriptionId: subscriptionId,
            indexHint: indexHint,
          );
        case 'hysteria2':
        case 'hy2':
        case 'hysteria':
          return _parseTrojanOrVlessUri(
            trimmed,
            protocol: 'hysteria2',
            subscriptionId: subscriptionId,
            indexHint: indexHint,
          );
        case 'tuic':
          return _parseTrojanOrVlessUri(
            trimmed,
            protocol: 'tuic',
            subscriptionId: subscriptionId,
            indexHint: indexHint,
          );
        case 'anytls':
          return _parseTrojanOrVlessUri(
            trimmed,
            protocol: 'anytls',
            subscriptionId: subscriptionId,
            indexHint: indexHint,
          );
        case 'socks5':
        case 'socks':
        case 'http':
        case 'https':
          return _parseStandardHttpOrSocksUri(
            trimmed,
            protocol: scheme == 'socks' ? 'socks5' : scheme,
            subscriptionId: subscriptionId,
            indexHint: indexHint,
          );
        default:
          return null;
      }
    } catch (_) {
      return null;
    }
  }

  static ProxyNode? _parseSsUri(
    String uriStr,
    String subscriptionId,
    int indexHint,
  ) {
    var body = uriStr.substring(5).trim();
    String name = '';
    final hashIdx = body.indexOf('#');
    if (hashIdx >= 0) {
      name = _safeDecodeUriComponent(body.substring(hashIdx + 1).trim());
      body = body.substring(0, hashIdx).trim();
    }

    // Parse optional SIP002 `?plugin=obfs-local;obfs=http;obfs-host=...` or `v2ray-plugin;mode=websocket;...`
    String obfs = '';
    String obfsHost = '';
    String network = 'tcp';
    bool tls = false;
    String wsPath = '';
    String wsHost = '';
    String sni = '';
    final queryIdx = body.indexOf('?');
    if (queryIdx >= 0) {
      final qp = _safeSplitQuery(body.substring(queryIdx + 1));
      body = body.substring(0, queryIdx).trim();
      final pluginRaw = qp['plugin'] ?? '';
      if (pluginRaw.isNotEmpty) {
        final pluginSegs = pluginRaw.split(';');
        final pName = pluginSegs.first.toLowerCase();
        final pMap = <String, String>{};
        for (final s in pluginSegs.skip(1)) {
          final eq = s.indexOf('=');
          if (eq < 0) {
            pMap[s.trim().toLowerCase()] = 'true';
          } else {
            pMap[s.substring(0, eq).trim().toLowerCase()] =
                s.substring(eq + 1).trim();
          }
        }
        if (pName.contains('v2ray') || pMap['mode'] == 'websocket') {
          network = 'ws';
          tls = pMap.containsKey('tls') && pMap['tls'] != 'false';
          wsHost = pMap['host'] ?? '';
          wsPath = pMap['path'] ?? '/';
          sni = pMap['sni'] ?? wsHost;
        } else if (pName.contains('obfs') || pMap.containsKey('obfs')) {
          obfs = (pMap['obfs'] ?? 'http').toLowerCase();
          obfsHost = pMap['obfs-host'] ?? pMap['host'] ?? '';
          wsHost = obfsHost;
          if (obfs == 'tls') {
            tls = true;
            sni = obfsHost;
          }
        }
      }
    }

    String cipher = 'aes-256-gcm';
    String password = '';
    String server = '';
    int port = 0;

    if (body.contains('@')) {
      final atIdx = body.lastIndexOf('@');
      final userPart = body.substring(0, atIdx);
      final hostPart = body.substring(atIdx + 1).replaceFirst(RegExp(r'/+$'), '');
      final String decodedUser;
      if (userPart.contains(':')) {
        decodedUser = _safeDecodeUriComponent(userPart);
      } else {
        decodedUser =
            _tryDecodeBase64Text(userPart) ?? _safeDecodeUriComponent(userPart);
      }
      final colonIdx = decodedUser.indexOf(':');
      if (colonIdx > 0) {
        cipher = decodedUser.substring(0, colonIdx).trim();
        password = decodedUser.substring(colonIdx + 1);
      } else {
        password = decodedUser;
      }
      final hp = _splitHostPort(hostPart);
      server = hp.host;
      port = hp.port;
    } else {
      final decodedAll = _tryDecodeBase64Text(body);
      if (decodedAll == null) return null;
      final atIdx = decodedAll.lastIndexOf('@');
      if (atIdx <= 0) return null;
      final userPart = decodedAll.substring(0, atIdx);
      final hostPart =
          decodedAll.substring(atIdx + 1).replaceFirst(RegExp(r'/+$'), '');
      final colonIdx = userPart.indexOf(':');
      if (colonIdx > 0) {
        cipher = userPart.substring(0, colonIdx).trim();
        password = userPart.substring(colonIdx + 1);
      }
      final hp = _splitHostPort(hostPart);
      server = hp.host;
      port = hp.port;
    }

    if (server.isEmpty || port <= 0) return null;
    return ProxyNode(
      id: _buildStableNodeId(subscriptionId, 'ss', server, port, name, indexHint),
      subscriptionId: subscriptionId,
      name: name.isNotEmpty ? name : 'SS $server:$port',
      protocol: 'ss',
      server: server,
      port: port,
      password: password,
      cipher: cipher,
      network: network,
      tls: tls,
      sni: sni,
      wsHost: wsHost,
      wsPath: wsPath,
      obfs: obfs,
      obfsPassword: obfsHost,
      rawUri: uriStr,
    );
  }

  static ProxyNode? _parseSsrUri(
    String uriStr,
    String subscriptionId,
    int indexHint,
  ) {
    final b64 = uriStr.substring(6).trim();
    final decoded = _tryDecodeBase64Text(b64);
    if (decoded == null) return null;
    final parts = decoded.split('/?');
    final mainSegs = parts[0].split(':');
    if (mainSegs.length < 6) return null;
    final server = mainSegs[0].trim();
    final port = int.tryParse(mainSegs[1].trim()) ?? 0;
    final ssrProto = mainSegs[2].trim().toLowerCase();
    final cipher = mainSegs[3].trim();
    final ssrObfs = mainSegs[4].trim().toLowerCase();
    final password = _tryDecodeBase64Text(mainSegs[5].trim()) ?? mainSegs[5];
    String name = 'SSR $server:$port';
    if (parts.length > 1) {
      final params = _safeSplitQuery(parts[1]);
      if (params['remarks'] != null) {
        name = _tryDecodeBase64Text(params['remarks']!) ?? name;
      }
    }
    if (server.isEmpty || port <= 0) return null;
    // Plain origin SSR (`origin` + `plain`) is wire-compatible with Shadowsocks!
    final effectiveProto =
        (ssrProto == 'origin' && (ssrObfs == 'plain' || ssrObfs == 'http_simple'))
            ? 'ss'
            : 'ssr';
    return ProxyNode(
      id: _buildStableNodeId(
          subscriptionId, effectiveProto, server, port, name, indexHint),
      subscriptionId: subscriptionId,
      name: name,
      protocol: effectiveProto,
      server: server,
      port: port,
      password: password,
      cipher: cipher,
      obfs: ssrObfs == 'http_simple' ? 'http' : '',
      rawUri: uriStr,
    );
  }

  static ProxyNode? _parseVmessUri(
    String uriStr,
    String subscriptionId,
    int indexHint,
  ) {
    final rawAfterScheme = uriStr.substring(8).trim();
    final decoded = _tryDecodeBase64Text(rawAfterScheme);
    if (decoded == null) {
      // Fallback: standard URL-style `vmess://uuid@host:port?...#name`
      return _parseTrojanOrVlessUri(
        uriStr,
        protocol: 'vmess',
        subscriptionId: subscriptionId,
        indexHint: indexHint,
      );
    }
    final json = jsonDecode(decoded);
    if (json is! Map) return null;
    final server = (json['add'] ?? json['server'] ?? '').toString().trim();
    final port = int.tryParse((json['port'] ?? 0).toString()) ?? 0;
    if (server.isEmpty || port <= 0) return null;
    final name = (json['ps'] ?? json['name'] ?? 'VMess $server:$port')
        .toString()
        .trim();
    final uuid = (json['id'] ?? json['uuid'] ?? '').toString().trim();
    final aid = int.tryParse((json['aid'] ?? json['alterId'] ?? 0).toString()) ?? 0;
    final scy = (json['scy'] ?? json['cipher'] ?? 'auto').toString().trim();
    final net = (json['net'] ?? json['network'] ?? 'tcp').toString().trim();
    final tlsStr = (json['tls'] ?? '').toString().toLowerCase();
    final tls = tlsStr == 'tls' || tlsStr == 'true' || tlsStr == '1';
    final sni = (json['sni'] ?? json['host'] ?? '').toString().trim();
    final wsHost = (json['host'] ?? '').toString().trim();
    final wsPath = (json['path'] ?? '').toString().trim();
    final alpn = (json['alpn'] ?? '').toString().trim();
    final grpcSvc = net == 'grpc' ? wsPath.replaceFirst(RegExp(r'^/+'), '') : '';

    return ProxyNode(
      id: _buildStableNodeId(
          subscriptionId, 'vmess', server, port, name, indexHint),
      subscriptionId: subscriptionId,
      name: name,
      protocol: 'vmess',
      server: server,
      port: port,
      password: uuid,
      cipher: scy.isEmpty ? 'auto' : scy,
      network: net.isEmpty ? 'tcp' : net,
      tls: tls,
      sni: sni,
      wsHost: wsHost,
      wsPath: wsPath,
      alpn: alpn,
      grpcServiceName: grpcSvc,
      alterId: aid,
      rawUri: uriStr,
    );
  }

  /// Tolerant parser for `hy2://`, `hysteria2://`, `tuic://`, `vless://`, `trojan://`, `anytls://`
  /// that cleanly handles unencoded spaces/emojis/`|` in `#fragment`, `user:pass` credentials,
  /// and port-hopping syntax (`host:20000-50000`).
  static ProxyNode? _parseTrojanOrVlessUri(
    String uriStr, {
    required String protocol,
    required String subscriptionId,
    required int indexHint,
  }) {
    final schemeEnd = uriStr.indexOf('://');
    if (schemeEnd <= 0) return null;
    var rest = uriStr.substring(schemeEnd + 3).trim();

    String fragment = '';
    final hashIdx = rest.indexOf('#');
    if (hashIdx >= 0) {
      fragment = _safeDecodeUriComponent(rest.substring(hashIdx + 1).trim());
      rest = rest.substring(0, hashIdx).trim();
    }

    Map<String, String> qp = const {};
    final qIdx = rest.indexOf('?');
    if (qIdx >= 0) {
      qp = _safeSplitQuery(rest.substring(qIdx + 1));
      rest = rest.substring(0, qIdx).trim();
    }

    // Strip trailing `/` from authority (`hy2://pass@host:443/`)
    final slashIdx = rest.indexOf('/');
    if (slashIdx >= 0) {
      rest = rest.substring(0, slashIdx).trim();
    }

    String rawUserInfo = '';
    String hostPortPart = rest;
    final atIdx = rest.lastIndexOf('@');
    if (atIdx >= 0) {
      rawUserInfo = rest.substring(0, atIdx);
      hostPortPart = rest.substring(atIdx + 1);
    }

    String server = '';
    int port = 443;
    String portHopping = (qp['mport'] ?? qp['ports'] ?? '').trim();

    if (hostPortPart.startsWith('[')) {
      final closeB = hostPortPart.indexOf(']');
      if (closeB <= 0) return null;
      server = hostPortPart.substring(1, closeB).trim();
      final after = hostPortPart.substring(closeB + 1).trim();
      if (after.startsWith(':')) {
        final ph = _extractPortAndHopping(after.substring(1));
        port = ph.port > 0 ? ph.port : 443;
        if (ph.portHopping.isNotEmpty && portHopping.isEmpty) {
          portHopping = ph.portHopping;
        }
      }
    } else {
      final colonIdx = hostPortPart.lastIndexOf(':');
      if (colonIdx > 0) {
        server = hostPortPart.substring(0, colonIdx).trim();
        final ph = _extractPortAndHopping(hostPortPart.substring(colonIdx + 1));
        port = ph.port > 0 ? ph.port : 443;
        if (ph.portHopping.isNotEmpty && portHopping.isEmpty) {
          portHopping = ph.portHopping;
        }
      } else {
        server = hostPortPart.trim();
      }
    }
    if (server.isEmpty || port <= 0) return null;

    String username = '';
    String password = _safeDecodeUriComponent(rawUserInfo);
    if (protocol == 'tuic') {
      final colon = rawUserInfo.indexOf(':');
      if (colon >= 0) {
        username = _safeDecodeUriComponent(rawUserInfo.substring(0, colon));
        password = _safeDecodeUriComponent(rawUserInfo.substring(colon + 1));
      } else {
        username = password;
        password = qp['password'] ?? qp['token'] ?? '';
      }
    } else if (protocol == 'hysteria2' && password.isEmpty) {
      password = (qp['auth'] ?? qp['password'] ?? '').trim();
    }

    final name = fragment.isNotEmpty
        ? fragment
        : '${protocol.toUpperCase()} $server:$port';
    final sni =
        (qp['sni'] ?? qp['peer'] ?? qp['servername'] ?? '').trim();
    final insecureRaw = (qp['insecure'] ??
            qp['allowInsecure'] ??
            qp['allow_insecure'] ??
            qp['skip-cert-verify'] ??
            '')
        .toLowerCase();
    final skipCertVerify = insecureRaw.isEmpty
        ? true
        : (insecureRaw == '1' || insecureRaw == 'true');
    final network = (qp['type'] ?? qp['net'] ?? 'tcp').trim().toLowerCase();
    final wsPath = (qp['path'] ?? '').trim();
    final wsHost = (qp['host'] ?? '').trim();
    final security = (qp['security'] ?? 'tls').toLowerCase();
    final publicKey = (qp['pbk'] ?? qp['publicKey'] ?? '').trim();
    final shortId = (qp['sid'] ?? qp['shortId'] ?? '').trim();
    final flow = (qp['flow'] ?? '').trim();
    final grpcSvc = (qp['serviceName'] ?? qp['grpc-service-name'] ?? '').trim();
    final obfs = (qp['obfs'] ?? '').trim();
    final obfsPassword =
        (qp['obfs-password'] ?? qp['obfsParam'] ?? '').trim();
    final alpn = (qp['alpn'] ?? '').trim();

    return ProxyNode(
      id: _buildStableNodeId(
          subscriptionId, protocol, server, port, name, indexHint),
      subscriptionId: subscriptionId,
      name: name,
      protocol: protocol,
      server: server,
      port: port,
      username: username,
      password: password,
      sni: sni,
      skipCertVerify: skipCertVerify,
      network: network.isEmpty ? 'tcp' : network,
      wsPath: wsPath,
      wsHost: wsHost,
      tls: security != 'none',
      obfs: obfs,
      obfsPassword: obfsPassword,
      alpn: alpn,
      portHopping: portHopping,
      publicKey: publicKey,
      shortId: shortId,
      flow: flow,
      grpcServiceName: grpcSvc,
      rawUri: uriStr,
    );
  }

  static ProxyNode? _parseStandardHttpOrSocksUri(
    String uriStr, {
    required String protocol,
    required String subscriptionId,
    required int indexHint,
  }) {
    final uri = Uri.tryParse(uriStr);
    if (uri == null || uri.host.isEmpty) return null;
    final server = uri.host;
    final port = uri.hasPort
        ? uri.port
        : (protocol == 'socks5' ? 1080 : (protocol == 'https' ? 443 : 8080));
    final name = uri.fragment.isNotEmpty
        ? _safeDecodeUriComponent(uri.fragment)
        : '${protocol.toUpperCase()} $server:$port';
    String username = '';
    String password = '';
    if (uri.userInfo.isNotEmpty) {
      final userInfo = uri.userInfo;
      final colon = userInfo.indexOf(':');
      if (colon >= 0) {
        username = _safeDecodeUriComponent(userInfo.substring(0, colon));
        password = _safeDecodeUriComponent(userInfo.substring(colon + 1));
      } else {
        final decodedB64 = _tryDecodeBase64Text(userInfo);
        if (decodedB64 != null && decodedB64.contains(':')) {
          final c2 = decodedB64.indexOf(':');
          username = decodedB64.substring(0, c2);
          password = decodedB64.substring(c2 + 1);
        } else {
          username = _safeDecodeUriComponent(userInfo);
        }
      }
    }
    return ProxyNode(
      id: _buildStableNodeId(
          subscriptionId, protocol, server, port, name, indexHint),
      subscriptionId: subscriptionId,
      name: name,
      protocol: protocol,
      server: server,
      port: port,
      username: username,
      password: password,
      tls: protocol == 'https',
      rawUri: uriStr,
    );
  }

  static ({String host, int port}) _splitHostPort(String raw) {
    final trimmed = raw.trim();
    if (trimmed.startsWith('[')) {
      final closeBracket = trimmed.indexOf(']');
      if (closeBracket > 0) {
        final host = trimmed.substring(1, closeBracket);
        final rest = trimmed.substring(closeBracket + 1);
        final port = rest.startsWith(':')
            ? (int.tryParse(rest.substring(1)) ?? 0)
            : 0;
        return (host: host, port: port);
      }
    }
    final colon = trimmed.lastIndexOf(':');
    if (colon <= 0) return (host: trimmed, port: 0);
    return (
      host: trimmed.substring(0, colon).trim(),
      port: int.tryParse(trimmed.substring(colon + 1).trim()) ?? 0,
    );
  }

  static List<ProxyNode> _parseClashYaml(
    String yamlText,
    String subscriptionId,
  ) {
    final nodes = <ProxyNode>[];
    final lines = const LineSplitter().convert(yamlText);
    bool inProxiesSection = false;
    Map<String, String>? currentBlockItem;
    int blockBaseIndent = -1;
    String activeSubSection = '';
    int subSectionIndent = -1;

    void flushBlockItem(int indexHint) {
      if (currentBlockItem != null && currentBlockItem!.isNotEmpty) {
        final node = _clashMapToNode(
          currentBlockItem!,
          subscriptionId: subscriptionId,
          indexHint: indexHint,
        );
        if (node != null) nodes.add(node);
        currentBlockItem = null;
        activeSubSection = '';
      }
    }

    for (var i = 0; i < lines.length; i++) {
      final rawLine = lines[i];
      final trimmed = rawLine.trim();
      if (trimmed.isEmpty || trimmed.startsWith('#')) continue;

      if (RegExp(r'^proxies\s*:').hasMatch(trimmed)) {
        inProxiesSection = true;
        continue;
      }
      if (inProxiesSection &&
          !rawLine.startsWith(' ') &&
          !rawLine.startsWith('\t') &&
          !trimmed.startsWith('-') &&
          trimmed.contains(':')) {
        flushBlockItem(i);
        inProxiesSection = false;
        continue;
      }

      // Inline flow map: `- { name: "HK 01", type: hysteria2, server: 1.2.3.4, port: 443, ... }`
      final inlineMatch =
          RegExp(r'^-\s*\{(.+)\}\s*$').firstMatch(trimmed);
      if (inlineMatch != null) {
        flushBlockItem(i);
        final map = _parseInlineYamlFlowMap(inlineMatch.group(1)!);
        final node = _clashMapToNode(
          map,
          subscriptionId: subscriptionId,
          indexHint: i,
        );
        if (node != null) nodes.add(node);
        continue;
      }

      if (!inProxiesSection) continue;

      final indent = rawLine.length - rawLine.trimLeft().length;
      if (trimmed.startsWith('- ')) {
        flushBlockItem(i);
        currentBlockItem = <String, String>{};
        blockBaseIndent = indent + 2;
        activeSubSection = '';
        final firstKv = trimmed.substring(2).trim();
        _parseYamlKeyValueInto(firstKv, currentBlockItem!);
      } else if (currentBlockItem != null) {
        if (trimmed.startsWith('- ') && activeSubSection == 'alpn') {
          final itemVal = trimmed
              .substring(2)
              .trim()
              .replaceAll('"', '')
              .replaceAll("'", '');
          final prev = currentBlockItem!['alpn'] ?? '';
          currentBlockItem!['alpn'] = prev.isEmpty ? itemVal : '$prev,$itemVal';
          continue;
        }
        if (!trimmed.contains(':')) continue;
        if (indent <= blockBaseIndent) {
          activeSubSection = '';
        }
        final colonIdx = trimmed.indexOf(':');
        final k = trimmed.substring(0, colonIdx).trim();
        final v = trimmed.substring(colonIdx + 1).trim();
        if (v.isEmpty) {
          activeSubSection = k;
          subSectionIndent = indent;
          continue;
        }
        if (v.startsWith('{') && v.endsWith('}')) {
          final subMap =
              _parseInlineYamlFlowMap(v.substring(1, v.length - 1));
          subMap.forEach((sk, sv) {
            currentBlockItem![sk] = sv;
            currentBlockItem!['$k.$sk'] = sv;
          });
          continue;
        }
        _parseYamlKeyValueInto(trimmed, currentBlockItem!);
        if (activeSubSection.isNotEmpty && indent > subSectionIndent) {
          currentBlockItem!['$activeSubSection.$k'] = currentBlockItem![k] ?? '';
        }
      }
    }
    flushBlockItem(lines.length);
    return nodes;
  }

  static Map<String, String> _parseInlineYamlFlowMap(String inner) {
    final map = <String, String>{};
    final parts = <String>[];
    final sb = StringBuffer();
    bool inSingleQuote = false;
    bool inDoubleQuote = false;
    int braceDepth = 0;

    for (var i = 0; i < inner.length; i++) {
      final ch = inner[i];
      if (ch == "'" && !inDoubleQuote) {
        inSingleQuote = !inSingleQuote;
      } else if (ch == '"' && !inSingleQuote) {
        inDoubleQuote = !inDoubleQuote;
      } else if (!inSingleQuote && !inDoubleQuote) {
        if (ch == '{' || ch == '[') braceDepth++;
        if (ch == '}' || ch == ']') braceDepth--;
        if (ch == ',' && braceDepth == 0) {
          parts.add(sb.toString());
          sb.clear();
          continue;
        }
      }
      sb.write(ch);
    }
    if (sb.isNotEmpty) parts.add(sb.toString());

    for (final p in parts) {
      final trimmed = p.trim();
      final colonIdx = trimmed.indexOf(':');
      if (colonIdx > 0) {
        final key = trimmed.substring(0, colonIdx).trim();
        final val = trimmed.substring(colonIdx + 1).trim();
        if (val.startsWith('{') && val.endsWith('}')) {
          final nested =
              _parseInlineYamlFlowMap(val.substring(1, val.length - 1));
          nested.forEach((nk, nv) {
            map[nk] = nv;
            map['$key.$nk'] = nv;
          });
          continue;
        }
      }
      _parseYamlKeyValueInto(trimmed, map);
    }
    return map;
  }

  static void _parseYamlKeyValueInto(String line, Map<String, String> target) {
    final colonIdx = line.indexOf(':');
    if (colonIdx <= 0) return;
    final key = line.substring(0, colonIdx).trim();
    var val = line.substring(colonIdx + 1).trim();
    // Strip trailing YAML inline comment ` # ...` when unquoted
    if (!val.startsWith('"') && !val.startsWith("'")) {
      final commentIdx = val.indexOf(' #');
      if (commentIdx >= 0) {
        val = val.substring(0, commentIdx).trim();
      }
    }
    if ((val.startsWith('"') && val.endsWith('"')) ||
        (val.startsWith("'") && val.endsWith("'"))) {
      if (val.length >= 2) {
        val = val.substring(1, val.length - 1);
      }
    } else if (val.startsWith('[') && val.endsWith(']')) {
      val = val
          .substring(1, val.length - 1)
          .split(',')
          .map((e) => e.trim().replaceAll('"', '').replaceAll("'", ''))
          .where((e) => e.isNotEmpty)
          .join(',');
    }
    target[key] = val;
  }

  static ProxyNode? _clashMapToNode(
    Map<String, String> map, {
    required String subscriptionId,
    required int indexHint,
  }) {
    final name = (map['name'] ?? '').trim();
    final server = (map['server'] ?? '').trim();
    final rawPort = (map['port'] ?? map['ports'] ?? '').trim();
    final portInfo = _extractPortAndHopping(rawPort);
    final port = portInfo.port;
    if (server.isEmpty || port <= 0) return null;

    var proto = (map['type'] ?? 'ss').trim().toLowerCase();
    if (proto == 'shadowsocks') proto = 'ss';
    if (proto == 'socks') proto = 'socks5';
    if (proto == 'hy2' || proto == 'hysteria') proto = 'hysteria2';

    String username = (map['username'] ?? '').trim();
    String password =
        (map['password'] ?? map['auth-str'] ?? map['auth_str'] ?? map['uuid'] ?? map['token'] ?? '')
            .trim();
    if (proto == 'tuic') {
      username = (map['uuid'] ?? username).trim();
      password = (map['password'] ?? map['token'] ?? '').trim();
    }

    final cipher = (map['cipher'] ?? (proto == 'vmess' ? 'auto' : 'aes-256-gcm')).trim();
    final sni = (map['sni'] ?? map['servername'] ?? map['peer'] ?? '').trim();
    final skipCert = map['skip-cert-verify'] != 'false';
    var network = (map['network'] ?? 'tcp').trim().toLowerCase();
    final publicKey =
        (map['reality-opts.public-key'] ?? map['public-key'] ?? map['pbk'] ?? '')
            .trim();
    final shortId =
        (map['reality-opts.short-id'] ?? map['short-id'] ?? map['sid'] ?? '')
            .trim();
    final flow = (map['flow'] ?? '').trim();
    final grpcSvc = (map['grpc-opts.grpc-service-name'] ??
            map['grpc-service-name'] ??
            map['serviceName'] ??
            '')
        .trim();

    var obfs = (map['obfs'] ?? map['plugin-opts.mode'] ?? '').trim();
    var obfsPassword = (map['obfs-password'] ??
            map['plugin-opts.host'] ??
            map['obfs-host'] ??
            '')
        .trim();
    final plugin = (map['plugin'] ?? '').trim().toLowerCase();
    if (plugin.contains('v2ray') &&
        (map['plugin-opts.mode'] ?? '').toLowerCase() == 'websocket') {
      network = 'ws';
      obfs = '';
    }

    final tls = map['tls'] == 'true' ||
        map['plugin-opts.tls'] == 'true' ||
        proto == 'trojan' ||
        proto == 'hysteria2' ||
        proto == 'tuic' ||
        proto == 'anytls' ||
        publicKey.isNotEmpty;

    var wsPath = (map['ws-opts.path'] ??
            map['plugin-opts.path'] ??
            map['path'] ??
            map['ws-path'] ??
            '')
        .trim();
    var wsHost = (map['ws-opts.headers.Host'] ??
            map['ws-opts.Host'] ??
            map['plugin-opts.host'] ??
            map['Host'] ??
            map['host'] ??
            '')
        .trim();
    final portHopping = (map['ports'] ?? map['mport'] ?? portInfo.portHopping).trim();
    final alpn = (map['alpn'] ?? '').trim();
    final alterId = int.tryParse((map['alterId'] ?? map['aid'] ?? '0').trim()) ?? 0;

    return ProxyNode(
      id: _buildStableNodeId(
          subscriptionId, proto, server, port, name, indexHint),
      subscriptionId: subscriptionId,
      name: name.isNotEmpty ? name : '${proto.toUpperCase()} $server:$port',
      protocol: proto,
      server: server,
      port: port,
      username: username,
      password: password,
      cipher: cipher,
      sni: sni,
      skipCertVerify: skipCert,
      network: network,
      wsPath: wsPath,
      wsHost: wsHost,
      tls: tls,
      obfs: obfs,
      obfsPassword: obfsPassword,
      alpn: alpn,
      portHopping: portHopping,
      publicKey: publicKey,
      shortId: shortId,
      flow: flow,
      grpcServiceName: grpcSvc,
      alterId: alterId,
    );
  }

  static List<ProxyNode> _parseJsonProxies(
    String jsonText,
    String subscriptionId,
  ) {
    final nodes = <ProxyNode>[];
    try {
      final decoded = jsonDecode(jsonText);
      List<dynamic>? list;
      if (decoded is List) {
        list = decoded;
      } else if (decoded is Map) {
        list = (decoded['servers'] ??
                decoded['proxies'] ??
                decoded['nodes'] ??
                decoded['outbounds'])
            as List?;
      }
      if (list == null) return const [];
      for (var i = 0; i < list.length; i++) {
        final item = list[i];
        if (item is! Map) continue;
        var protocol =
            (item['type'] ?? item['protocol'] ?? 'ss').toString().toLowerCase().trim();
        if (protocol == 'direct' ||
            protocol == 'block' ||
            protocol == 'dns' ||
            protocol == 'selector' ||
            protocol == 'urltest') {
          continue;
        }
        if (protocol == 'shadowsocks') protocol = 'ss';
        if (protocol == 'socks') protocol = 'socks5';
        if (protocol == 'hy2' || protocol == 'hysteria') protocol = 'hysteria2';

        final server =
            (item['server'] ?? item['host'] ?? item['add'] ?? '').toString().trim();
        final port = int.tryParse(
                (item['server_port'] ?? item['port'] ?? 0).toString()) ??
            0;
        if (server.isEmpty || port <= 0) continue;
        final name = (item['tag'] ??
                item['remarks'] ??
                item['name'] ??
                item['ps'] ??
                '节点 ${i + 1}')
            .toString()
            .trim();
        final username = (item['uuid'] ?? item['username'] ?? '').toString().trim();
        final password =
            (item['password'] ?? item['uuid'] ?? item['id'] ?? '').toString();
        final cipher = (item['method'] ??
                item['security'] ??
                item['cipher'] ??
                (protocol == 'vmess' ? 'auto' : 'aes-256-gcm'))
            .toString();

        // Sing-Box nested `tls`, `obfs`, `transport` objects
        bool tls = protocol == 'trojan' ||
            protocol == 'hysteria2' ||
            protocol == 'tuic' ||
            protocol == 'anytls';
        String sni = (item['sni'] ?? item['server_name'] ?? '').toString();
        bool skipCert = true;
        String publicKey = '';
        String shortId = '';
        String alpn = '';
        final tlsMap = item['tls'];
        if (tlsMap is Map) {
          tls = tlsMap['enabled'] == true || tls;
          sni = (tlsMap['server_name'] ?? sni).toString();
          if (tlsMap['insecure'] != null) {
            skipCert = tlsMap['insecure'] == true;
          }
          if (tlsMap['alpn'] is List) {
            alpn = (tlsMap['alpn'] as List).join(',');
          }
          final realityMap = tlsMap['reality'];
          if (realityMap is Map && realityMap['enabled'] == true) {
            publicKey = (realityMap['public_key'] ?? '').toString();
            shortId = (realityMap['short_id'] ?? '').toString();
          }
        }

        String obfs = '';
        String obfsPass = '';
        final obfsObj = item['obfs'];
        if (obfsObj is Map) {
          obfs = (obfsObj['type'] ?? '').toString();
          obfsPass = (obfsObj['password'] ?? '').toString();
        }

        String network = (item['network'] ?? 'tcp').toString();
        String wsPath = '';
        String wsHost = '';
        String grpcSvc = '';
        final transportObj = item['transport'];
        if (transportObj is Map) {
          network = (transportObj['type'] ?? network).toString();
          wsPath = (transportObj['path'] ?? '').toString();
          grpcSvc = (transportObj['service_name'] ?? '').toString();
          final hdrs = transportObj['headers'];
          if (hdrs is Map) {
            wsHost = (hdrs['Host'] ?? hdrs['host'] ?? '').toString();
          }
        }

        String portHopping = '';
        if (item['server_ports'] is List) {
          portHopping = (item['server_ports'] as List)
              .map((e) => e.toString().replaceAll(':', '-'))
              .join(',');
        }

        nodes.add(
          ProxyNode(
            id: _buildStableNodeId(
                subscriptionId, protocol, server, port, name, i),
            subscriptionId: subscriptionId,
            name: name,
            protocol: protocol,
            server: server,
            port: port,
            username: protocol == 'tuic' ? username : '',
            password: password,
            cipher: cipher,
            tls: tls,
            sni: sni,
            skipCertVerify: skipCert,
            alpn: alpn,
            obfs: obfs,
            obfsPassword: obfsPass,
            network: network,
            wsPath: wsPath,
            wsHost: wsHost,
            grpcServiceName: grpcSvc,
            publicKey: publicKey,
            shortId: shortId,
            flow: (item['flow'] ?? '').toString(),
            portHopping: portHopping,
          ),
        );
      }
    } catch (_) {}
    return nodes;
  }

  static String _buildStableNodeId(
    String subId,
    String proto,
    String server,
    int port,
    String name,
    int indexHint,
  ) {
    final raw = '$subId|$proto|$server|$port|$name|$indexHint';
    var hash = 0x811c9dc5;
    for (final code in raw.codeUnits) {
      hash ^= code;
      hash = (hash * 0x01000193) & 0x7fffffff;
    }
    return 'node_${subId}_${hash.toRadixString(16)}';
  }
}

/// Pure-Dart SHA-224 implementation for RFC-compliant Trojan protocol authentication
/// (`hex(SHA224(password)) + "\r\n"`).
class _Sha224 {
  static const List<int> _k = [
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5,
    0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3,
    0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc,
    0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7,
    0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13,
    0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3,
    0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5,
    0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208,
    0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
  ];

  static int _rotr(int x, int n) => ((x & 0xffffffff) >>> n) | ((x << (32 - n)) & 0xffffffff);

  static String hexDigest(String input) {
    final msg = utf8.encode(input);
    final bitLen = msg.length * 8;
    final padLen = ((56 - (msg.length + 1) % 64) + 64) % 64;
    final totalLen = msg.length + 1 + padLen + 8;
    final buf = Uint8List(totalLen);
    buf.setRange(0, msg.length, msg);
    buf[msg.length] = 0x80;
    final bd = ByteData.sublistView(buf);
    bd.setUint32(totalLen - 8, (bitLen ~/ 0x100000000) & 0xffffffff, Endian.big);
    bd.setUint32(totalLen - 4, bitLen & 0xffffffff, Endian.big);

    var h0 = 0xc1059ed8;
    var h1 = 0x367cd507;
    var h2 = 0x3070dd17;
    var h3 = 0xf70e5939;
    var h4 = 0xffc00b31;
    var h5 = 0x68581511;
    var h6 = 0x64f98fa7;
    var h7 = 0xbefa4fa4;

    final w = List<int>.filled(64, 0);
    for (var offset = 0; offset < totalLen; offset += 64) {
      for (var i = 0; i < 16; i++) {
        w[i] = bd.getUint32(offset + i * 4, Endian.big);
      }
      for (var i = 16; i < 64; i++) {
        final s0 = _rotr(w[i - 15], 7) ^ _rotr(w[i - 15], 18) ^ ((w[i - 15] & 0xffffffff) >>> 3);
        final s1 = _rotr(w[i - 2], 17) ^ _rotr(w[i - 2], 19) ^ ((w[i - 2] & 0xffffffff) >>> 10);
        w[i] = (w[i - 16] + s0 + w[i - 7] + s1) & 0xffffffff;
      }

      var a = h0, b = h1, c = h2, d = h3, e = h4, f = h5, g = h6, h = h7;
      for (var i = 0; i < 64; i++) {
        final s1 = _rotr(e, 6) ^ _rotr(e, 11) ^ _rotr(e, 25);
        final ch = (e & f) ^ ((~e & 0xffffffff) & g);
        final temp1 = (h + s1 + ch + _k[i] + w[i]) & 0xffffffff;
        final s0 = _rotr(a, 2) ^ _rotr(a, 13) ^ _rotr(a, 22);
        final maj = (a & b) ^ (a & c) ^ (b & c);
        final temp2 = (s0 + maj) & 0xffffffff;

        h = g;
        g = f;
        f = e;
        e = (d + temp1) & 0xffffffff;
        d = c;
        c = b;
        b = a;
        a = (temp1 + temp2) & 0xffffffff;
      }

      h0 = (h0 + a) & 0xffffffff;
      h1 = (h1 + b) & 0xffffffff;
      h2 = (h2 + c) & 0xffffffff;
      h3 = (h3 + d) & 0xffffffff;
      h4 = (h4 + e) & 0xffffffff;
      h5 = (h5 + f) & 0xffffffff;
      h6 = (h6 + g) & 0xffffffff;
      h7 = (h7 + h) & 0xffffffff;
    }

    final words = [h0, h1, h2, h3, h4, h5, h6];
    final sb = StringBuffer();
    for (final word in words) {
      sb.write(word.toUnsigned(32).toRadixString(16).padLeft(8, '0'));
    }
    return sb.toString();
  }
}

/// Pure-Dart cryptographic primitives for Shadowsocks AEAD (`chacha20-ietf-poly1305`,
/// `aes-128-gcm`, `aes-256-gcm`), `EVP_BytesToKey` (MD5), and `HKDF-SHA1` (`ss-subkey`).
class _SsCrypto {
  static final Random _rng = Random.secure();

  static Uint8List randomBytes(int length) {
    final out = Uint8List(length);
    for (var i = 0; i < length; i++) {
      out[i] = _rng.nextInt(256);
    }
    return out;
  }

  static int _rotl32(int x, int n) =>
      ((x << n) & 0xffffffff) | ((x & 0xffffffff) >>> (32 - n));

  static Uint8List md5(List<int> input) {
    const s = <int>[
      7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22,
      5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20,
      4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23,
      6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21,
    ];
    const k = <int>[
      0xd76aa478, 0xe8c7b756, 0x242070db, 0xc1bdceee,
      0xf57c0faf, 0x4787c62a, 0xa8304613, 0xfd469501,
      0x698098d8, 0x8b44f7af, 0xffff5bb1, 0x895cd7be,
      0x6b901122, 0xfd987193, 0xa679438e, 0x49b40821,
      0xf61e2562, 0xc040b340, 0x265e5a51, 0xe9b6c7aa,
      0xd62f105d, 0x02441453, 0xd8a1e681, 0xe7d3fbc8,
      0x21e1cde6, 0xc33707d6, 0xf4d50d87, 0x455a14ed,
      0xa9e3e905, 0xfcefa3f8, 0x676f02d9, 0x8d2a4c8a,
      0xfffa3942, 0x8771f681, 0x6d9d6122, 0xfde5380c,
      0xa4beea44, 0x4bdecfa9, 0xf6bb4b60, 0xbebfbc70,
      0x289b7ec6, 0xeaa127fa, 0xd4ef3085, 0x04881d05,
      0xd9d4d039, 0xe6db99e5, 0x1fa27cf8, 0xc4ac5665,
      0xf4292244, 0x432aff97, 0xab9423a7, 0xfc93a039,
      0x655b59c3, 0x8f0ccc92, 0xffeff47d, 0x85845dd1,
      0x6fa87e4f, 0xfe2ce6e0, 0xa3014314, 0x4e0811a1,
      0xf7537e82, 0xbd3af235, 0x2ad7d2bb, 0xeb86d391,
    ];

    final bitLen = input.length * 8;
    final padLen = ((56 - (input.length + 1) % 64) + 64) % 64;
    final totalLen = input.length + 1 + padLen + 8;
    final buf = Uint8List(totalLen);
    buf.setRange(0, input.length, input);
    buf[input.length] = 0x80;
    final bd = ByteData.sublistView(buf);
    bd.setUint32(totalLen - 8, bitLen & 0xffffffff, Endian.little);
    bd.setUint32(totalLen - 4, (bitLen ~/ 0x100000000) & 0xffffffff, Endian.little);

    var a0 = 0x67452301;
    var b0 = 0xefcdab89;
    var c0 = 0x98badcfe;
    var d0 = 0x10325476;

    final m = List<int>.filled(16, 0);
    for (var offset = 0; offset < totalLen; offset += 64) {
      for (var i = 0; i < 16; i++) {
        m[i] = bd.getUint32(offset + i * 4, Endian.little);
      }
      var a = a0, b = b0, c = c0, d = d0;
      for (var i = 0; i < 64; i++) {
        int f, g;
        if (i < 16) {
          f = (b & c) | ((~b & 0xffffffff) & d);
          g = i;
        } else if (i < 32) {
          f = (d & b) | ((~d & 0xffffffff) & c);
          g = (5 * i + 1) % 16;
        } else if (i < 48) {
          f = b ^ c ^ d;
          g = (3 * i + 5) % 16;
        } else {
          f = c ^ (b | (~d & 0xffffffff));
          g = (7 * i) % 16;
        }
        final temp = d;
        d = c;
        c = b;
        final sum = (a + f + k[i] + m[g]) & 0xffffffff;
        b = (b + _rotl32(sum, s[i])) & 0xffffffff;
        a = temp;
      }
      a0 = (a0 + a) & 0xffffffff;
      b0 = (b0 + b) & 0xffffffff;
      c0 = (c0 + c) & 0xffffffff;
      d0 = (d0 + d) & 0xffffffff;
    }

    final out = Uint8List(16);
    final outBd = ByteData.sublistView(out);
    outBd.setUint32(0, a0, Endian.little);
    outBd.setUint32(4, b0, Endian.little);
    outBd.setUint32(8, c0, Endian.little);
    outBd.setUint32(12, d0, Endian.little);
    return out;
  }

  /// Standard Shadowsocks `EVP_BytesToKey` password-to-master-key derivation.
  static Uint8List evpBytesToKey(String password, int keyLen) {
    final passBytes = utf8.encode(password);
    final result = <int>[];
    Uint8List? prev;
    while (result.length < keyLen) {
      final blockInput = prev == null ? passBytes : <int>[...prev, ...passBytes];
      prev = md5(blockInput);
      result.addAll(prev);
    }
    return Uint8List.fromList(result.sublist(0, keyLen));
  }

  static Uint8List sha1(List<int> input) {
    final bitLen = input.length * 8;
    final padLen = ((56 - (input.length + 1) % 64) + 64) % 64;
    final totalLen = input.length + 1 + padLen + 8;
    final buf = Uint8List(totalLen);
    buf.setRange(0, input.length, input);
    buf[input.length] = 0x80;
    final bd = ByteData.sublistView(buf);
    bd.setUint32(totalLen - 8, (bitLen ~/ 0x100000000) & 0xffffffff, Endian.big);
    bd.setUint32(totalLen - 4, bitLen & 0xffffffff, Endian.big);

    var h0 = 0x67452301;
    var h1 = 0xefcdab89;
    var h2 = 0x98badcfe;
    var h3 = 0x10325476;
    var h4 = 0xc3d2e1f0;

    final w = List<int>.filled(80, 0);
    for (var offset = 0; offset < totalLen; offset += 64) {
      for (var i = 0; i < 16; i++) {
        w[i] = bd.getUint32(offset + i * 4, Endian.big);
      }
      for (var i = 16; i < 80; i++) {
        w[i] = _rotl32(w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16], 1);
      }
      var a = h0, b = h1, c = h2, d = h3, e = h4;
      for (var i = 0; i < 80; i++) {
        int f, k;
        if (i < 20) {
          f = (b & c) | ((~b & 0xffffffff) & d);
          k = 0x5a827999;
        } else if (i < 40) {
          f = b ^ c ^ d;
          k = 0x6ed9eba1;
        } else if (i < 60) {
          f = (b & c) | (b & d) | (c & d);
          k = 0x8f1bbcdc;
        } else {
          f = b ^ c ^ d;
          k = 0xca62c1d6;
        }
        final temp = (_rotl32(a, 5) + f + e + k + w[i]) & 0xffffffff;
        e = d;
        d = c;
        c = _rotl32(b, 30);
        b = a;
        a = temp;
      }
      h0 = (h0 + a) & 0xffffffff;
      h1 = (h1 + b) & 0xffffffff;
      h2 = (h2 + c) & 0xffffffff;
      h3 = (h3 + d) & 0xffffffff;
      h4 = (h4 + e) & 0xffffffff;
    }

    final out = Uint8List(20);
    final outBd = ByteData.sublistView(out);
    outBd.setUint32(0, h0, Endian.big);
    outBd.setUint32(4, h1, Endian.big);
    outBd.setUint32(8, h2, Endian.big);
    outBd.setUint32(12, h3, Endian.big);
    outBd.setUint32(16, h4, Endian.big);
    return out;
  }

  static Uint8List hmacSha1(Uint8List key, List<int> message) {
    var k = key;
    if (k.length > 64) {
      k = sha1(k);
    }
    final ipad = Uint8List(64);
    final opad = Uint8List(64);
    for (var i = 0; i < 64; i++) {
      final b = i < k.length ? k[i] : 0;
      ipad[i] = b ^ 0x36;
      opad[i] = b ^ 0x5c;
    }
    final inner = sha1(<int>[...ipad, ...message]);
    return sha1(<int>[...opad, ...inner]);
  }

  /// HKDF-SHA1 (`ss-subkey`) derivation per Shadowsocks AEAD specification.
  static Uint8List deriveSsSubkey(Uint8List masterKey, Uint8List salt, int keyLen) {
    final prk = hmacSha1(salt, masterKey);
    final info = ascii.encode('ss-subkey');
    final okm = <int>[];
    Uint8List prev = Uint8List(0);
    var counter = 1;
    while (okm.length < keyLen) {
      prev = hmacSha1(prk, <int>[...prev, ...info, counter]);
      okm.addAll(prev);
      counter++;
    }
    return Uint8List.fromList(okm.sublist(0, keyLen));
  }

  static void _chachaQuarterRound(List<int> s, int a, int b, int c, int d) {
    s[a] = (s[a] + s[b]) & 0xffffffff;
    s[d] = _rotl32(s[d] ^ s[a], 16);
    s[c] = (s[c] + s[d]) & 0xffffffff;
    s[b] = _rotl32(s[b] ^ s[c], 12);
    s[a] = (s[a] + s[b]) & 0xffffffff;
    s[d] = _rotl32(s[d] ^ s[a], 8);
    s[c] = (s[c] + s[d]) & 0xffffffff;
    s[b] = _rotl32(s[b] ^ s[c], 7);
  }

  static Uint8List _chacha20Block(Uint8List key, int counter, Uint8List nonce) {
    final state = List<int>.filled(16, 0);
    state[0] = 0x61707865;
    state[1] = 0x3320646e;
    state[2] = 0x79622d32;
    state[3] = 0x6b206574;
    final keyBd = ByteData.sublistView(key);
    for (var i = 0; i < 8; i++) {
      state[4 + i] = keyBd.getUint32(i * 4, Endian.little);
    }
    state[12] = counter & 0xffffffff;
    final nonceBd = ByteData.sublistView(nonce);
    state[13] = nonceBd.getUint32(0, Endian.little);
    state[14] = nonceBd.getUint32(4, Endian.little);
    state[15] = nonceBd.getUint32(8, Endian.little);

    final working = List<int>.from(state);
    for (var i = 0; i < 10; i++) {
      _chachaQuarterRound(working, 0, 4, 8, 12);
      _chachaQuarterRound(working, 1, 5, 9, 13);
      _chachaQuarterRound(working, 2, 6, 10, 14);
      _chachaQuarterRound(working, 3, 7, 11, 15);
      _chachaQuarterRound(working, 0, 5, 10, 15);
      _chachaQuarterRound(working, 1, 6, 11, 12);
      _chachaQuarterRound(working, 2, 7, 8, 13);
      _chachaQuarterRound(working, 3, 4, 9, 14);
    }

    final out = Uint8List(64);
    final outBd = ByteData.sublistView(out);
    for (var i = 0; i < 16; i++) {
      outBd.setUint32(i * 4, (working[i] + state[i]) & 0xffffffff, Endian.little);
    }
    return out;
  }

  static Uint8List _chacha20Xor(
    Uint8List key,
    int initialCounter,
    Uint8List nonce,
    Uint8List input,
  ) {
    final out = Uint8List(input.length);
    var counter = initialCounter;
    for (var offset = 0; offset < input.length; offset += 64) {
      final block = _chacha20Block(key, counter++, nonce);
      final end = min(offset + 64, input.length);
      for (var i = offset; i < end; i++) {
        out[i] = input[i] ^ block[i - offset];
      }
    }
    return out;
  }

  static Uint8List _poly1305Mac(Uint8List msg, Uint8List otk) {
    final rBytes = Uint8List.fromList(otk.sublist(0, 16));
    rBytes[3] &= 15;
    rBytes[7] &= 15;
    rBytes[11] &= 15;
    rBytes[15] &= 15;
    rBytes[4] &= 252;
    rBytes[8] &= 252;
    rBytes[12] &= 252;

    BigInt leBytesToBigInt(List<int> bytes) {
      var res = BigInt.zero;
      for (var i = bytes.length - 1; i >= 0; i--) {
        res = (res << 8) | BigInt.from(bytes[i]);
      }
      return res;
    }

    final r = leBytesToBigInt(rBytes);
    final s = leBytesToBigInt(otk.sublist(16, 32));
    final p = (BigInt.one << 130) - BigInt.from(5);
    var acc = BigInt.zero;

    for (var offset = 0; offset < msg.length; offset += 16) {
      final end = min(offset + 16, msg.length);
      final chunk = <int>[...msg.sublist(offset, end), 0x01];
      final n = leBytesToBigInt(chunk);
      acc = ((acc + n) * r) % p;
    }
    acc = acc + s;
    final out = Uint8List(16);
    for (var i = 0; i < 16; i++) {
      out[i] = (acc & BigInt.from(0xff)).toInt();
      acc = acc >> 8;
    }
    return out;
  }

  static Uint8List chacha20Poly1305Encrypt(
    Uint8List key,
    Uint8List nonce,
    Uint8List plaintext,
  ) {
    final otk = _chacha20Block(key, 0, nonce).sublist(0, 32);
    final ciphertext = _chacha20Xor(key, 1, nonce, plaintext);
    final padLen = (16 - (ciphertext.length % 16)) % 16;
    final macData = Uint8List(ciphertext.length + padLen + 16);
    macData.setRange(0, ciphertext.length, ciphertext);
    final bd = ByteData.sublistView(macData);
    bd.setUint64(ciphertext.length + padLen, 0, Endian.little);
    bd.setUint64(ciphertext.length + padLen + 8, ciphertext.length, Endian.little);
    final tag = _poly1305Mac(macData, otk);
    final out = Uint8List(ciphertext.length + 16);
    out.setRange(0, ciphertext.length, ciphertext);
    out.setRange(ciphertext.length, out.length, tag);
    return out;
  }

  static Uint8List? chacha20Poly1305Decrypt(
    Uint8List key,
    Uint8List nonce,
    Uint8List ciphertextWithTag,
  ) {
    if (ciphertextWithTag.length < 16) return null;
    final ctLen = ciphertextWithTag.length - 16;
    final ciphertext = ciphertextWithTag.sublist(0, ctLen);
    final tag = ciphertextWithTag.sublist(ctLen);
    final otk = _chacha20Block(key, 0, nonce).sublist(0, 32);
    final padLen = (16 - (ciphertext.length % 16)) % 16;
    final macData = Uint8List(ciphertext.length + padLen + 16);
    macData.setRange(0, ciphertext.length, ciphertext);
    final bd = ByteData.sublistView(macData);
    bd.setUint64(ciphertext.length + padLen, 0, Endian.little);
    bd.setUint64(ciphertext.length + padLen + 8, ciphertext.length, Endian.little);
    final expectedTag = _poly1305Mac(macData, otk);
    var diff = 0;
    for (var i = 0; i < 16; i++) {
      diff |= tag[i] ^ expectedTag[i];
    }
    if (diff != 0) return null;
    return _chacha20Xor(key, 1, nonce, ciphertext);
  }

  // ---------------------------------------------------------------------------
  // Pure-Dart AES-128-GCM / AES-192-GCM / AES-256-GCM (NIST SP 800-38D)
  // ---------------------------------------------------------------------------

  static const List<int> _aesSbox = <int>[
    0x63, 0x7c, 0x77, 0x7b, 0xf2, 0x6b, 0x6f, 0xc5, 0x30, 0x01, 0x67, 0x2b, 0xfe, 0xd7, 0xab, 0x76,
    0xca, 0x82, 0xc9, 0x7d, 0xfa, 0x59, 0x47, 0xf0, 0xad, 0xd4, 0xa2, 0xaf, 0x9c, 0xa4, 0x72, 0xc0,
    0xb7, 0xfd, 0x93, 0x26, 0x36, 0x3f, 0xf7, 0xcc, 0x34, 0xa5, 0xe5, 0xf1, 0x71, 0xd8, 0x31, 0x15,
    0x04, 0xc7, 0x23, 0xc3, 0x18, 0x96, 0x05, 0x9a, 0x07, 0x12, 0x80, 0xe2, 0xeb, 0x27, 0xb2, 0x75,
    0x09, 0x83, 0x2c, 0x1a, 0x1b, 0x6e, 0x5a, 0xa0, 0x52, 0x3b, 0xd6, 0xb3, 0x29, 0xe3, 0x2f, 0x84,
    0x53, 0xd1, 0x00, 0xed, 0x20, 0xfc, 0xb1, 0x5b, 0x6a, 0xcb, 0xbe, 0x39, 0x4a, 0x4c, 0x58, 0xcf,
    0xd0, 0xef, 0xaa, 0xfb, 0x43, 0x4d, 0x33, 0x85, 0x45, 0xf9, 0x02, 0x7f, 0x50, 0x3c, 0x9f, 0xa8,
    0x51, 0xa3, 0x40, 0x8f, 0x92, 0x9d, 0x38, 0xf5, 0xbc, 0xb6, 0xda, 0x21, 0x10, 0xff, 0xf3, 0xd2,
    0xcd, 0x0c, 0x13, 0xec, 0x5f, 0x97, 0x44, 0x17, 0xc4, 0xa7, 0x7e, 0x3d, 0x64, 0x5d, 0x19, 0x73,
    0x60, 0x81, 0x4f, 0xdc, 0x22, 0x2a, 0x90, 0x88, 0x46, 0xee, 0xb8, 0x14, 0xde, 0x5e, 0x0b, 0xdb,
    0xe0, 0x32, 0x3a, 0x0a, 0x49, 0x06, 0x24, 0x5c, 0xc2, 0xd3, 0xac, 0x62, 0x91, 0x95, 0xe4, 0x79,
    0xe7, 0xc8, 0x37, 0x6d, 0x8d, 0xd5, 0x4e, 0xa9, 0x6c, 0x56, 0xf4, 0xea, 0x65, 0x7a, 0xae, 0x08,
    0xba, 0x78, 0x25, 0x2e, 0x1c, 0xa6, 0xb4, 0xc6, 0xe8, 0xdd, 0x74, 0x1f, 0x4b, 0xbd, 0x8b, 0x8a,
    0x70, 0x3e, 0xb5, 0x66, 0x48, 0x03, 0xf6, 0x0e, 0x61, 0x35, 0x57, 0xb9, 0x86, 0xc1, 0x1d, 0x9e,
    0xe1, 0xf8, 0x98, 0x11, 0x69, 0xd9, 0x8e, 0x94, 0x9b, 0x1e, 0x87, 0xe9, 0xce, 0x55, 0x28, 0xdf,
    0x8c, 0xa1, 0x89, 0x0d, 0xbf, 0xe6, 0x42, 0x68, 0x41, 0x99, 0x2d, 0x0f, 0xb0, 0x54, 0xbb, 0x16,
  ];

  static const List<int> _aesRcon = <int>[
    0x00, 0x01, 0x02, 0x04, 0x08, 0x10, 0x20, 0x40, 0x80, 0x1b, 0x36,
  ];

  static ({Uint8List w, int nr}) _aesExpandKey(Uint8List key) {
    final nk = key.length ~/ 4;
    final nr = nk + 6;
    final totalWords = 4 * (nr + 1);
    final w = Uint8List(totalWords * 4);
    w.setRange(0, key.length, key);

    final temp = Uint8List(4);
    for (var i = nk; i < totalWords; i++) {
      final prevOffset = (i - 1) * 4;
      temp[0] = w[prevOffset];
      temp[1] = w[prevOffset + 1];
      temp[2] = w[prevOffset + 2];
      temp[3] = w[prevOffset + 3];

      if (i % nk == 0) {
        final t = temp[0];
        temp[0] = _aesSbox[temp[1]] ^ _aesRcon[i ~/ nk];
        temp[1] = _aesSbox[temp[2]];
        temp[2] = _aesSbox[temp[3]];
        temp[3] = _aesSbox[t];
      } else if (nk > 6 && i % nk == 4) {
        temp[0] = _aesSbox[temp[0]];
        temp[1] = _aesSbox[temp[1]];
        temp[2] = _aesSbox[temp[2]];
        temp[3] = _aesSbox[temp[3]];
      }

      final nkOffset = (i - nk) * 4;
      final curOffset = i * 4;
      w[curOffset] = w[nkOffset] ^ temp[0];
      w[curOffset + 1] = w[nkOffset + 1] ^ temp[1];
      w[curOffset + 2] = w[nkOffset + 2] ^ temp[2];
      w[curOffset + 3] = w[nkOffset + 3] ^ temp[3];
    }
    return (w: w, nr: nr);
  }

  static int _xtime(int x) => ((x << 1) ^ (((x >> 7) & 1) * 0x1b)) & 0xff;

  static Uint8List _aesEncryptBlock(Uint8List w, int nr, Uint8List block16) {
    final s = Uint8List(16);
    for (var i = 0; i < 16; i++) {
      s[i] = block16[i] ^ w[i];
    }

    for (var round = 1; round < nr; round++) {
      for (var i = 0; i < 16; i++) {
        s[i] = _aesSbox[s[i]];
      }
      // ShiftRows
      final t1 = s[1];
      s[1] = s[5];
      s[5] = s[9];
      s[9] = s[13];
      s[13] = t1;

      final t2 = s[2], t6 = s[6];
      s[2] = s[10];
      s[6] = s[14];
      s[10] = t2;
      s[14] = t6;

      final t15 = s[15];
      s[15] = s[11];
      s[11] = s[7];
      s[7] = s[3];
      s[3] = t15;

      // MixColumns
      for (var c = 0; c < 16; c += 4) {
        final a0 = s[c], a1 = s[c + 1], a2 = s[c + 2], a3 = s[c + 3];
        final t = a0 ^ a1 ^ a2 ^ a3;
        s[c] ^= t ^ _xtime(a0 ^ a1);
        s[c + 1] ^= t ^ _xtime(a1 ^ a2);
        s[c + 2] ^= t ^ _xtime(a2 ^ a3);
        s[c + 3] ^= t ^ _xtime(a3 ^ a0);
      }

      // AddRoundKey
      final rkOffset = round * 16;
      for (var i = 0; i < 16; i++) {
        s[i] ^= w[rkOffset + i];
      }
    }

    // Final Round
    for (var i = 0; i < 16; i++) {
      s[i] = _aesSbox[s[i]];
    }
    final t1 = s[1];
    s[1] = s[5];
    s[5] = s[9];
    s[9] = s[13];
    s[13] = t1;

    final t2 = s[2], t6 = s[6];
    s[2] = s[10];
    s[6] = s[14];
    s[10] = t2;
    s[14] = t6;

    final t15 = s[15];
    s[15] = s[11];
    s[11] = s[7];
    s[7] = s[3];
    s[3] = t15;

    final rkOffset = nr * 16;
    for (var i = 0; i < 16; i++) {
      s[i] ^= w[rkOffset + i];
    }
    return s;
  }

  static Uint8List _ghash(Uint8List h, Uint8List ciphertext) {
    final hBd = ByteData.sublistView(h);
    final h0 = hBd.getUint32(0, Endian.big);
    final h1 = hBd.getUint32(4, Endian.big);
    final h2 = hBd.getUint32(8, Endian.big);
    final h3 = hBd.getUint32(12, Endian.big);

    var y0 = 0, y1 = 0, y2 = 0, y3 = 0;

    void gfMulBlock() {
      var z0 = 0, z1 = 0, z2 = 0, z3 = 0;
      var v0 = h0, v1 = h1, v2 = h2, v3 = h3;
      for (var wIdx = 0; wIdx < 4; wIdx++) {
        final word =
            wIdx == 0 ? y0 : (wIdx == 1 ? y1 : (wIdx == 2 ? y2 : y3));
        for (var bit = 31; bit >= 0; bit--) {
          if ((word & (1 << bit)) != 0) {
            z0 ^= v0;
            z1 ^= v1;
            z2 ^= v2;
            z3 ^= v3;
          }
          final lsb = v3 & 1;
          v3 = ((v3 >>> 1) | ((v2 & 1) << 31)) & 0xffffffff;
          v2 = ((v2 >>> 1) | ((v1 & 1) << 31)) & 0xffffffff;
          v1 = ((v1 >>> 1) | ((v0 & 1) << 31)) & 0xffffffff;
          v0 = (v0 >>> 1) & 0xffffffff;
          if (lsb != 0) {
            v0 ^= 0xe1000000;
          }
        }
      }
      y0 = z0;
      y1 = z1;
      y2 = z2;
      y3 = z3;
    }

    final ctLen = ciphertext.length;
    final fullEnd = ctLen & ~15;
    final ctBd = ByteData.sublistView(ciphertext);
    for (var offset = 0; offset < fullEnd; offset += 16) {
      y0 ^= ctBd.getUint32(offset, Endian.big);
      y1 ^= ctBd.getUint32(offset + 4, Endian.big);
      y2 ^= ctBd.getUint32(offset + 8, Endian.big);
      y3 ^= ctBd.getUint32(offset + 12, Endian.big);
      gfMulBlock();
    }
    if (fullEnd < ctLen) {
      final tail = Uint8List(16);
      for (var i = fullEnd; i < ctLen; i++) {
        tail[i - fullEnd] = ciphertext[i];
      }
      final tailBd = ByteData.sublistView(tail);
      y0 ^= tailBd.getUint32(0, Endian.big);
      y1 ^= tailBd.getUint32(4, Endian.big);
      y2 ^= tailBd.getUint32(8, Endian.big);
      y3 ^= tailBd.getUint32(12, Endian.big);
      gfMulBlock();
    }

    // Length block: 64-bit AAD length (0) || 64-bit ciphertext bit length
    final bitLen = ctLen * 8;
    y2 ^= (bitLen ~/ 0x100000000) & 0xffffffff;
    y3 ^= bitLen & 0xffffffff;
    gfMulBlock();

    final out = Uint8List(16);
    final outBd = ByteData.sublistView(out);
    outBd.setUint32(0, y0, Endian.big);
    outBd.setUint32(4, y1, Endian.big);
    outBd.setUint32(8, y2, Endian.big);
    outBd.setUint32(12, y3, Endian.big);
    return out;
  }

  static Uint8List _aesCtrXor(
    Uint8List w,
    int nr,
    Uint8List nonce12,
    int startCounter,
    Uint8List input,
  ) {
    final out = Uint8List(input.length);
    final cb = Uint8List(16);
    cb.setRange(0, 12, nonce12);
    final cbBd = ByteData.sublistView(cb);
    var counter = startCounter;
    for (var offset = 0; offset < input.length; offset += 16) {
      cbBd.setUint32(12, counter & 0xffffffff, Endian.big);
      counter++;
      final ks = _aesEncryptBlock(w, nr, cb);
      final end = min(offset + 16, input.length);
      for (var i = offset; i < end; i++) {
        out[i] = input[i] ^ ks[i - offset];
      }
    }
    return out;
  }

  static Uint8List aesGcmEncrypt(
    Uint8List key,
    Uint8List nonce,
    Uint8List plaintext,
  ) {
    final expanded = _aesExpandKey(key);
    final h = _aesEncryptBlock(expanded.w, expanded.nr, Uint8List(16));
    final j0 = Uint8List(16)..setRange(0, 12, nonce)..[15] = 1;
    final encJ0 = _aesEncryptBlock(expanded.w, expanded.nr, j0);
    final ciphertext = _aesCtrXor(expanded.w, expanded.nr, nonce, 2, plaintext);
    final ghashTag = _ghash(h, ciphertext);
    final out = Uint8List(ciphertext.length + 16);
    out.setRange(0, ciphertext.length, ciphertext);
    for (var i = 0; i < 16; i++) {
      out[ciphertext.length + i] = ghashTag[i] ^ encJ0[i];
    }
    return out;
  }

  static Uint8List? aesGcmDecrypt(
    Uint8List key,
    Uint8List nonce,
    Uint8List ciphertextWithTag,
  ) {
    if (ciphertextWithTag.length < 16) return null;
    final ctLen = ciphertextWithTag.length - 16;
    final ciphertext = ciphertextWithTag.sublist(0, ctLen);
    final tag = ciphertextWithTag.sublist(ctLen);
    final expanded = _aesExpandKey(key);
    final h = _aesEncryptBlock(expanded.w, expanded.nr, Uint8List(16));
    final j0 = Uint8List(16)..setRange(0, 12, nonce)..[15] = 1;
    final encJ0 = _aesEncryptBlock(expanded.w, expanded.nr, j0);
    final ghashTag = _ghash(h, ciphertext);
    var diff = 0;
    for (var i = 0; i < 16; i++) {
      diff |= tag[i] ^ (ghashTag[i] ^ encJ0[i]);
    }
    if (diff != 0) return null;
    return _aesCtrXor(expanded.w, expanded.nr, nonce, 2, ciphertext);
  }
}

/// Abstract bi-directional upstream proxy tunnel (supporting raw TCP/TLS sockets
/// as well as encrypted framed streams like Shadowsocks AEAD).
class _UpstreamTunnel {
  final void Function(List<int> data) send;
  final Stream<Uint8List> stream;
  final void Function() close;
  final int? handshakeRttMs;

  const _UpstreamTunnel({
    required this.send,
    required this.stream,
    required this.close,
    this.handshakeRttMs,
  });

  factory _UpstreamTunnel.fromModern(ModernUpstreamTunnel modern) {
    return _UpstreamTunnel(
      send: modern.send,
      stream: modern.stream,
      close: modern.close,
      handshakeRttMs: modern.handshakeRttMs,
    );
  }
}

class _TelegramLiveStitchBlock {
  final int index;
  final int startOffset;
  final Uint8List buffer;
  int expectedLength;
  int availableEnd;
  bool failed = false;
  bool requestedByPlayer = false;
  int readers = 0;
  void Function()? cancelTransfer;
  Completer<void> _changed = Completer<void>();

  _TelegramLiveStitchBlock(
    this.index,
    this.expectedLength, {
    this.startOffset = 0,
  }) : buffer = Uint8List(expectedLength - startOffset),
       availableEnd = startOffset;

  bool get complete => availableEnd == expectedLength;

  void append(List<int> bytes, int count) {
    final start = availableEnd - startOffset;
    buffer.setRange(start, start + count, bytes);
    availableEnd += count;
    _notify();
  }

  void cancel() {
    if (failed) return;
    failed = true;
    cancelTransfer?.call();
    _notify();
  }

  void _notify() {
    _changed.complete();
    _changed = Completer<void>();
  }

  Future<void> waitForData(int offset) async {
    while (availableEnd <= offset && !failed && !complete) {
      await _changed.future;
    }
  }
}

typedef _TelegramSessionKey = ({String url, String headers, String route});

class _TelegramParallelStitchSession {
  final Uri uri;
  final Map<String, String> headers;
  final List<ProxyNode?> routes;
  final Map<int, _TelegramLiveStitchBlock> blocks = {};
  final Set<_TelegramLiveStitchBlock> transfers = {};
  final Set<Socket> readers = {};

  int totalSize = 0;
  String contentType = 'application/octet-stream';
  Future<bool>? metadata;
  bool rangeUnsupported = false;
  bool closed = false;
  int routeIndex = 0;
  int playhead = 0;
  int playheadOffset = 0;
  int playheadEnd = 0;
  int? alternatePlayhead;
  Socket? playheadReader;
  Timer? lookaheadDelay;
  Timer? idleTimer;

  _TelegramParallelStitchSession(this.uri, this.headers, this.routes);

  void close() {
    closed = true;
    lookaheadDelay?.cancel();
    idleTimer?.cancel();
    for (final block in transfers) {
      block.cancel();
    }
    blocks.clear();
  }
}

/// Local loopback HTTP proxy bridge (`127.0.0.1:<ephemeralPort>`) that allows
/// Dart `HttpClient` and `media_kit` (`libmpv`) to transparently tunnel through
/// HTTP, HTTPS, SOCKS5, Trojan (with SNI), VLESS (WS/TCP), and Shadowsocks AEAD proxy nodes,
/// and provides a pooled keep-alive local HLS/media relay (`/__m3u8_proxy__/...`).
class LocalProxyTunnelBridge {
  ServerSocket? _serverSocket;
  final ProxyNode? Function() _resolveDefaultNode;
  final List<ProxyNode> Function()? _resolveFallbackNodes;
  final List<ProxyNode> Function()? _resolveEmergencyFallbackNodes;
  final void Function(String nodeId, {required bool success, int? rttMs})?
      _onNodeFeedback;
  ({Uri proxyUri, Map<String, String> authHeaders})? Function(
    Uri targetUri,
    Map<String, String> headers,
  )? _resolveServerVodProxy;

  final Map<String, HttpClient> _streamRelayClients =
      <String, HttpClient>{};
  HttpClient? _directRelayHttpClient;

  /// Multi-connection concurrent HLS segment prefetching & parallel chunk state.
  static const int maxConcurrentPrefetchWorkers = 6;
  static const int prefetchLookaheadCount = 8;
  static const int _maxPrefetchCacheSegments = 36;
  static const int _maxPrefetchCacheBytes = 64 * 1024 * 1024;

  static const int _tgBlockSize = 2 * 1024 * 1024;
  static const int _tgMaxWorkersPerSession = 4;
  static const int _tgLookaheadBlocks = 10;
  static const int _tgMaxBehindBlocks = 2;
  // Bound reusable data per playback session, including blocks from both tracks.
  static const int _tgRetainedBlocks = 18;
  static const int _tgDetachedReadLimit = 3;
  static const int _tgForwardReadSlack = 512 * 1024;
  static const Duration _tgLookaheadSettle = Duration(milliseconds: 200);
  static final _contentRangePattern = RegExp(r'^bytes (\d+)-(\d+)/(\d+)$');
  final _tgStitchSessions = <_TelegramSessionKey, _TelegramParallelStitchSession>{};
  final _clientCleanups = <Socket, void Function()>{};
  final _clientDisconnectHandlers = <Socket, void Function()>{};

  Future<int>? _bridgeStart;
  int _preferredPort = 0;
  int _listenerGeneration = 0;
  int _prefetchGeneration = 0;
  final _cancelPrefetches = <void Function()>{};
  final Map<String, void Function()> _inFlightSegmentCancelers =
      <String, void Function()>{};
  int? _lastActiveSegmentIndex;
  String? _playlistScope;
  List<String> _playlistSegmentUrls = <String>[];
  final Map<String, int> _playlistSegmentIndexMap = <String, int>{};
  final LinkedHashMap<String, ({Uint8List bytes, String contentType, int timestampMs})>
      _prefetchedSegmentCache =
      LinkedHashMap<String, ({Uint8List bytes, String contentType, int timestampMs})>();
  int _prefetchedCacheTotalBytes = 0;
  final Map<String, Future<({Uint8List bytes, String contentType})?>>
      _inFlightSegmentFetches =
      <String, Future<({Uint8List bytes, String contentType})?>>{};
  final LinkedHashMap<String, ({Uint8List bytes, int expiresAtMs})>
      _recentVodPlaylistCache =
      LinkedHashMap<String, ({Uint8List bytes, int expiresAtMs})>();
  final Map<String, Completer<Uint8List?>> _inFlightVodPlaylistFetches =
      <String, Completer<Uint8List?>>{};
  final Queue<
      ({
        String url,
        Map<String, String> headers,
        bool forceDirect,
        List<ProxyNode> candidateNodes,
      })> _pendingPrefetchQueue = Queue();
  int _activePrefetchWorkers = 0;
  Timer? _initialPrefetchTimer;
  Uri? _lastPlaylistBaseUri;
  Map<String, String> _lastPlaylistCustomHeaders = const {};
  bool _lastPlaylistForceDirect = false;
  bool _lastPlaylistCleanAds = false;

  int get prefetchedSegmentCount => _prefetchedSegmentCache.length;
  int get activePrefetchWorkerCount => _activePrefetchWorkers;

  LocalProxyTunnelBridge({
    required ProxyNode? Function() resolveDefaultNode,
    List<ProxyNode> Function()? resolveFallbackNodes,
    List<ProxyNode> Function()? resolveEmergencyFallbackNodes,
    void Function(String nodeId, {required bool success, int? rttMs})?
        onNodeFeedback,
    ({Uri proxyUri, Map<String, String> authHeaders})? Function(
      Uri targetUri,
      Map<String, String> headers,
    )? resolveServerVodProxy,
  })  : _resolveDefaultNode = resolveDefaultNode,
        _resolveFallbackNodes = resolveFallbackNodes,
        _resolveEmergencyFallbackNodes = resolveEmergencyFallbackNodes,
        _onNodeFeedback = onNodeFeedback,
        _resolveServerVodProxy = resolveServerVodProxy;

  void setServerVodProxyResolver(
    ({Uri proxyUri, Map<String, String> authHeaders})? Function(
      Uri targetUri,
      Map<String, String> headers,
    )? resolver,
  ) {
    _resolveServerVodProxy = resolver;
  }

  static final Map<String, int> _directFailedHostTimestamps = <String, int>{};
  static const int _directFailedHostTtlMs = 10 * 60 * 1000;

  static String _directHostCacheKey(Uri uri) {
    final auth = uri.authority.toLowerCase().trim();
    return auth.isNotEmpty ? auth : uri.host.toLowerCase().trim();
  }

  static bool _isHostMarkedDirectFailed(Uri uri) {
    final key = _directHostCacheKey(uri);
    if (key.isEmpty) return false;
    final ts = _directFailedHostTimestamps[key];
    if (ts == null) return false;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    if (nowMs - ts > _directFailedHostTtlMs) {
      _directFailedHostTimestamps.remove(key);
      return false;
    }
    return true;
  }

  static void _markHostDirectFailed(Uri uri) {
    final key = _directHostCacheKey(uri);
    if (key.isEmpty || isDomesticCloudOrLanHost(uri.host)) return;
    _directFailedHostTimestamps[key] = DateTime.now().millisecondsSinceEpoch;
  }

  static void _clearHostDirectFailed(Uri uri) {
    final key = _directHostCacheKey(uri);
    if (key.isEmpty) return;
    _directFailedHostTimestamps.remove(key);
  }

  static bool isDomesticCloudOrLanHost(String rawHost) {
    final host = rawHost.toLowerCase().trim();
    if (host.isEmpty ||
        host == 'localhost' ||
        host == '127.0.0.1' ||
        host == '::1') {
      return true;
    }
    if (RegExp(r'^(10\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[0-1])\.)')
        .hasMatch(host)) {
      return true;
    }
    return host.endsWith('.115.com') ||
        host.endsWith('.115cdn.net') ||
        host.endsWith('.115cdn.com') ||
        host.endsWith('.baidupcs.com') ||
        host.endsWith('.aliyundrive.com') ||
        host.endsWith('.alipan.com');
  }

  /// Unwraps backend `/api/vod/proxy?url=...` lines inside an M3U8 playlist back to
  /// their canonical upstream CDN URLs so `M3u8AdRemover` and `_rewriteM3u8PlaylistThroughRelay`
  /// can resolve child variant playlists, strip ad blocks, and route segments through the local relay.
  static String unwrapServerVodProxyLinesInM3u8(String text) {
    if (!text.contains('/api/vod/proxy')) return text;
    final uriAttrRegex = RegExp(
      r'''URI=(?:"([^"]+)"|'([^']+)')''',
      caseSensitive: false,
    );
    String? extractInnerUrl(String raw) {
      final trimmed = raw.trim();
      if (!trimmed.contains('/api/vod/proxy')) return null;
      final parsed = Uri.tryParse(
        trimmed.startsWith('http://') || trimmed.startsWith('https://')
            ? trimmed
            : 'http://localhost${trimmed.startsWith('/') ? '' : '/'}$trimmed',
      );
      final inner = parsed?.queryParameters['url']?.trim();
      if (inner != null &&
          (inner.startsWith('http://') || inner.startsWith('https://'))) {
        return inner;
      }
      return null;
    }

    final lines = const LineSplitter().convert(text);
    final sb = StringBuffer();
    for (final rawLine in lines) {
      final line = rawLine.trim();
      if (line.isEmpty) {
        sb.writeln();
        continue;
      }
      if (line.startsWith('#')) {
        if (line.contains('/api/vod/proxy') && uriAttrRegex.hasMatch(line)) {
          final rewritten = line.replaceAllMapped(uriAttrRegex, (m) {
            final u = (m.group(1) ?? m.group(2) ?? '').trim();
            final inner = extractInnerUrl(u);
            return inner != null ? 'URI="$inner"' : m.group(0)!;
          });
          sb.writeln(rewritten);
        } else {
          sb.writeln(line);
        }
      } else {
        final inner = extractInnerUrl(line);
        sb.writeln(inner ?? line);
      }
    }
    return sb.toString();
  }

  int get port => _serverSocket?.port ?? 0;
  bool get isRunning => _serverSocket != null;

  static final List<({int timestampMs, int bytes})> _downstreamSamples = [];
  static final List<({int timestampMs, int bytes})> _upstreamSamples = [];
  static int totalDownstreamBytes = 0;
  static int totalUpstreamBytes = 0;
  static int activeTunnelConnections = 0;
  static int totalTunnelRequests = 0;
  static ProxyNode? lastActiveTunnelNode;

  static void recordDownstreamBytes(int bytes) {
    if (bytes <= 0) return;
    totalDownstreamBytes += bytes;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    _downstreamSamples.add((timestampMs: nowMs, bytes: bytes));
    if (_downstreamSamples.length > 512) {
      final cutoff = nowMs - 2000;
      _downstreamSamples.removeWhere((s) => s.timestampMs < cutoff);
    }
  }

  static void recordUpstreamBytes(int bytes) {
    if (bytes <= 0) return;
    totalUpstreamBytes += bytes;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    _upstreamSamples.add((timestampMs: nowMs, bytes: bytes));
    if (_upstreamSamples.length > 512) {
      final cutoff = nowMs - 2000;
      _upstreamSamples.removeWhere((s) => s.timestampMs < cutoff);
    }
  }

  static void resetTrafficCounters() {
    totalDownstreamBytes = 0;
    totalUpstreamBytes = 0;
    totalTunnelRequests = 0;
    _downstreamSamples.clear();
    _upstreamSamples.clear();
  }

  /// Returns the real-time downstream transfer speed (in bytes/sec) across
  /// active local proxy tunnels and `/__m3u8_proxy__` stream relays over the last 1.5s.
  static double get recentDownstreamBytesPerSecond {
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final cutoff = nowMs - 1500;
    _downstreamSamples.removeWhere((s) => s.timestampMs < cutoff);
    if (_downstreamSamples.isEmpty) return 0.0;
    var totalBytes = 0;
    for (final s in _downstreamSamples) {
      totalBytes += s.bytes;
    }
    return totalBytes / 1.5;
  }

  /// Returns the real-time upstream transfer speed (in bytes/sec) over the last 1.5s.
  static double get recentUpstreamBytesPerSecond {
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final cutoff = nowMs - 1500;
    _upstreamSamples.removeWhere((s) => s.timestampMs < cutoff);
    if (_upstreamSamples.isEmpty) return 0.0;
    var totalBytes = 0;
    for (final s in _upstreamSamples) {
      totalBytes += s.bytes;
    }
    return totalBytes / 1.5;
  }

  void _clearPlaylistPrefetch() {
    _prefetchGeneration++;
    for (final cancel in _cancelPrefetches) {
      cancel();
    }
    _inFlightSegmentCancelers.clear();
    _lastActiveSegmentIndex = null;
    _playlistScope = null;
    _playlistSegmentUrls = [];
    _playlistSegmentIndexMap.clear();
    _initialPrefetchTimer?.cancel();
    _initialPrefetchTimer = null;
    _pendingPrefetchQueue.clear();
    _inFlightSegmentFetches.clear();
    _prefetchedSegmentCache.clear();
    _prefetchedCacheTotalBytes = 0;
    _recentVodPlaylistCache.clear();
    for (final c in _inFlightVodPlaylistFetches.values) {
      if (!c.isCompleted) c.complete(null);
    }
    _inFlightVodPlaylistFetches.clear();
  }

  void resetSessionState({bool force = false}) {
    _clearPlaylistPrefetch();
    for (final session in _tgStitchSessions.values.toList()) {
      // Active players may belong to another scenario. Their sockets release
      // the old route when they reopen or exit.
      if (force || session.readers.isEmpty) session.close();
    }
    _tgStitchSessions.removeWhere((_, session) => session.closed);
    if (force) {
      for (final cleanup in _clientCleanups.values.toList()) {
        cleanup();
      }
      lastActiveTunnelNode = null;
    }
    for (final hc in _streamRelayClients.values) {
      hc.close(force: force);
    }
    _streamRelayClients.clear();
  }

  static String _stripAdsInBackgroundIsolate(Map<String, String> payload) {
    final text = payload['text'] ?? '';
    final baseUri = Uri.tryParse(payload['baseUri'] ?? '') ?? Uri();
    return M3u8AdRemover.stripAdsFromMediaPlaylist(
      text,
      baseUri: baseUri,
    ).cleanedM3u8;
  }

  /// Returns true if [input] begins with a known image/container magic signature
  /// (PNG, JPEG, GIF, BMP, RIFF/WebP, or ICO) commonly used by TVBox CDNs to disguise MPEG-TS segments.
  static bool _hasDisguisedImageHeaderMagic(List<int> input) {
    if (input.length < 4) return false;
    final b0 = input[0];
    final b1 = input[1];
    final b2 = input[2];
    final b3 = input[3];
    // PNG: 89 50 4E 47
    if (b0 == 0x89 && b1 == 0x50 && b2 == 0x4E && b3 == 0x47) return true;
    // JPEG: FF D8 FF
    if (b0 == 0xFF && b1 == 0xD8 && b2 == 0xFF) return true;
    // GIF: 47 49 46 38 ("GIF8")
    if (b0 == 0x47 && b1 == 0x49 && b2 == 0x46 && b3 == 0x38) return true;
    // BMP: 42 4D ("BM")
    if (b0 == 0x42 && b1 == 0x4D) return true;
    // RIFF/WebP: 52 49 46 46 ("RIFF")
    if (b0 == 0x52 && b1 == 0x49 && b2 == 0x46 && b3 == 0x46) return true;
    // ICO: 00 00 01 00
    if (b0 == 0x00 && b1 == 0x00 && b2 == 0x01 && b3 == 0x00) return true;
    return false;
  }

  /// Strips fake image-bed headers (PNG, JPEG, GIF, BMP, WebP, etc.) prepended by
  /// TVBox VOD CDNs before real MPEG-TS (`0x47` sync byte at 188-byte stride) data.
  /// Never modifies normal TS segments (`input[0] == 0x47`) or AES-128 encrypted TS ciphertext.
  static ({Uint8List bytes, int strippedBytes}) stripDisguisedTsImageHeader(
    Uint8List input,
  ) {
    if (input.isEmpty ||
        input[0] == 0x47 ||
        input.length < 377 ||
        !_hasDisguisedImageHeaderMagic(input)) {
      return (bytes: input, strippedBytes: 0);
    }
    final maxScan = min(input.length - 376, 4096);
    for (var i = 1; i < maxScan; i++) {
      if (input[i] == 0x47 &&
          input[i + 188] == 0x47 &&
          input[i + 376] == 0x47) {
        return (
          bytes: Uint8List.sublistView(input, i),
          strippedBytes: i,
        );
      }
    }
    return (bytes: input, strippedBytes: 0);
  }

  /// Builds a local HTTP stream relay URL (`http://127.0.0.1:<port>/__m3u8_proxy__/...`)
  /// so `libmpv` can play HLS `.m3u8` / `.ts` / `.mp4` streams over plain local HTTP
  /// while [LocalProxyTunnelBridge] fetches, pools, and concurrently prefetches
  /// upstream segments across multiple parallel connections.
  String buildStreamRelayUrl({
    required String targetUrl,
    Map<String, String> headers = const {},
    bool cleanM3u8Ads = false,
    bool forceDirect = false,
    String? preferredNodeId,
    String? forceSuffix,
  }) {
    final p = port;
    if (p <= 0) return targetUrl;
    final encodedUrl = base64Url.encode(utf8.encode(targetUrl));
    final cleanHeaders = <String, String>{};
    headers.forEach((k, v) {
      if (k.trim().isNotEmpty && v.trim().isNotEmpty) {
        cleanHeaders[k.trim()] = v.trim();
      }
    });
    final encodedHeaders = cleanHeaders.isEmpty
        ? ''
        : base64Url.encode(utf8.encode(jsonEncode(cleanHeaders)));
    var lower = targetUrl.toLowerCase();
    if (lower.contains('/api/vod/proxy')) {
      final parsed = Uri.tryParse(targetUrl);
      final innerUrl = parsed?.queryParameters['url']?.trim() ?? '';
      if (innerUrl.isNotEmpty) {
        lower = innerUrl.toLowerCase();
      }
    }
    String suffix = forceSuffix ?? 'stream.bin';
    if (forceSuffix == null) {
      if (lower.contains('.m3u8')) {
        suffix = 'playlist.m3u8';
      } else if (lower.contains('.flv') ||
          lower.contains('douyucdn') ||
          lower.contains('/douyu/') ||
          lower.contains('/huya/') ||
          lower.contains('/yy/') ||
          lower.contains('huya.com') ||
          lower.contains('yy.com')) {
        suffix = 'live.flv';
      } else if (lower.contains('.ts')) {
        suffix = 'segment.ts';
      } else if (lower.contains('.mp4') ||
          lower.contains('.mkv') ||
          lower.contains('.webm') ||
          lower.contains('.m4v') ||
          lower.contains('.mov') ||
          lower.contains('/api/telegram/video')) {
        suffix = 'video.mp4';
      } else if (lower.contains('.key')) {
        suffix = 'enc.key';
      }
    }
    final qp = StringBuffer('u=$encodedUrl');
    if (encodedHeaders.isNotEmpty) {
      qp.write('&h=$encodedHeaders');
    }
    if (cleanM3u8Ads) {
      qp.write('&clean=1');
    }
    if (forceDirect) {
      qp.write('&direct=1');
    } else if (preferredNodeId != null && preferredNodeId.isNotEmpty) {
      qp.write('&nid=${Uri.encodeQueryComponent(preferredNodeId)}');
    }
    return 'http://127.0.0.1:$p/__m3u8_proxy__/$suffix?${qp.toString()}';
  }

  Future<int> ensureStarted() {
    if (_serverSocket != null) return Future.value(_serverSocket!.port);
    return _bridgeStart ??= _startListener(_listenerGeneration);
  }

  Future<int> _startListener(int generation) async {
    try {
      ServerSocket? socket;
      if (_preferredPort > 0) {
        try {
          socket = await ServerSocket.bind(
            InternetAddress.loopbackIPv4,
            _preferredPort,
          );
        } catch (_) {
          socket = null;
        }
      }
      socket ??= await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      if (generation != _listenerGeneration) {
        await socket.close();
        return 0;
      }
      _serverSocket = socket;
      _preferredPort = socket.port;
      socket.listen(
        _handleClientSocket,
        onError: (_) {
          if (identical(_serverSocket, socket)) {
            _serverSocket = null;
          }
        },
        onDone: () {
          if (identical(_serverSocket, socket)) {
            _serverSocket = null;
          }
        },
      );
      return socket.port;
    } catch (_) {
      return 0;
    } finally {
      if (generation == _listenerGeneration) _bridgeStart = null;
    }
  }

  /// Clears static host failure, DNS, and pooled QUIC/TLS session caches across all bridges.
  static void clearTransientNetworkCaches() {
    _directFailedHostTimestamps.clear();
    _inFlightDnsLookups.clear();
    _realEntryIpCache.clear();
    ModernProxyProtocols.clearPooledSessions();
  }

  /// Gracefully closes idle keep-alive sockets in upstream `HttpClient` pools
  /// and evicts idle stitch sessions without destroying active local player sockets
  /// or discarding prefetched `.ts` segments in memory.
  void recycleIdleUpstreamClients() {
    for (final session in _tgStitchSessions.values.toList()) {
      if (session.readers.isEmpty) session.close();
    }
    _tgStitchSessions.removeWhere((_, session) => session.closed);
    for (final hc in _streamRelayClients.values) {
      try {
        hc.close(force: false);
      } catch (_) {}
    }
    _streamRelayClients.clear();
    try {
      _directRelayHttpClient?.close(force: false);
    } catch (_) {}
    _directRelayHttpClient = null;
  }

  /// Verifies that the local loopback listener (`127.0.0.1:<port>`) is alive and accepting
  /// connections, restarting it and optionally recycling idle pooled upstream `HttpClient`s
  /// when returning from prolonged backgrounding or OS sleep.
  Future<int> ensureAliveAndHealthy({bool resetHttpClients = false}) async {
    if (resetHttpClients) {
      recycleIdleUpstreamClients();
    }
    final currentSocket = _serverSocket;
    final currentPort = currentSocket?.port ?? 0;
    if (currentSocket != null && currentPort > 0) {
      try {
        final probe = await Socket.connect(
          InternetAddress.loopbackIPv4,
          currentPort,
          timeout: const Duration(milliseconds: 250),
        );
        probe.destroy();
        return currentPort;
      } catch (_) {
        if (identical(_serverSocket, currentSocket)) {
          _serverSocket = null;
        }
        _listenerGeneration++;
        _bridgeStart = null;
        try {
          await currentSocket.close();
        } catch (_) {}
      }
    }
    return ensureStarted();
  }

  Future<void> stop() async {
    final socket = _serverSocket;
    _serverSocket = null;
    _listenerGeneration++;
    final starting = _bridgeStart;
    _bridgeStart = null;
    for (final cleanup in _clientCleanups.values.toList()) {
      cleanup();
    }
    resetSessionState(force: true);
    _directRelayHttpClient?.close(force: true);
    _directRelayHttpClient = null;
    await socket?.close();
    await starting;
  }

  HttpClient _getOrCreateDirectRelayHttpClient() {
    if (_directRelayHttpClient != null) {
      return _directRelayHttpClient!;
    }
    final hc =
        HttpClient()
          ..idleTimeout = const Duration(seconds: 12)
          ..connectionTimeout = const Duration(seconds: 6)
          ..maxConnectionsPerHost = 12
          ..badCertificateCallback = (cert, host, port) => true;
    _directRelayHttpClient = hc;
    return hc;
  }

  static String _relayNodeKey(ProxyNode node) => jsonEncode([
    node.id,
    node.protocol,
    node.server,
    node.port,
    node.username,
    node.password,
    node.cipher,
    node.sni,
    node.skipCertVerify,
    node.network,
    node.wsPath,
    node.wsHost,
    node.tls,
    node.rawUri,
  ]);

  HttpClient _getOrCreateStreamRelayHttpClient(ProxyNode node) {
    final key = _relayNodeKey(node);
    final existing = _streamRelayClients.remove(key);
    if (existing != null) {
      _streamRelayClients[key] = existing;
      return existing;
    }
    if (_streamRelayClients.length >= 6) {
      final oldestKey = _streamRelayClients.keys.first;
      final removed = _streamRelayClients.remove(oldestKey);
      try {
        removed?.close(force: false);
      } catch (_) {}
    }

    final hc =
        HttpClient()
          ..idleTimeout = const Duration(seconds: 12)
          ..connectionTimeout = const Duration(seconds: 5)
          ..maxConnectionsPerHost = 8
          ..badCertificateCallback = (cert, host, port) => true;

    hc.connectionFactory = (Uri uri, String? proxyHost, int? proxyPort) async {
      final isHttps = uri.scheme == 'https';
      final targetPort = uri.hasPort ? uri.port : (isHttps ? 443 : 80);
      Socket? pendingSocket;
      var cancelled = false;
      final socketFuture = _openPooledProxySocket(
        onSocket: (socket) {
          pendingSocket = socket;
          if (cancelled) socket.destroy();
        },
        node: node,
        targetHost: uri.host,
        targetPort: targetPort,
        isHttps: isHttps,
        timeout: const Duration(milliseconds: 7000),
      );
      return ConnectionTask.fromSocket(socketFuture, () {
        cancelled = true;
        pendingSocket?.destroy();
      });
    };

    _streamRelayClients[key] = hc;
    return hc;
  }

  static Future<Socket> _openPooledProxySocket({
    required void Function(Socket) onSocket,
    required ProxyNode node,
    required String targetHost,
    required int targetPort,
    required bool isHttps,
    required Duration timeout,
  }) async {
    lastActiveTunnelNode = node;
    totalTunnelRequests++;
    final pairServer = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final srvFuture = pairServer.first.then<Socket?>(
      (socket) => socket,
      onError: (Object _, StackTrace __) => null,
    );
    Socket? connectingSocket;
    final Socket srvSide;
    try {
      connectingSocket = await Socket.connect(
        InternetAddress.loopbackIPv4,
        pairServer.port,
        timeout: timeout,
      );
      onSocket(connectingSocket);
      final accepted = await srvFuture.timeout(timeout);
      if (accepted == null) {
        throw const SocketException('Relay listener closed');
      }
      srvSide = accepted;
    } catch (_) {
      connectingSocket?.destroy();
      rethrow;
    } finally {
      await pairServer.close();
    }
    final clientSide = connectingSocket;
    clientSide.setOption(SocketOption.tcpNoDelay, true);
    srvSide.setOption(SocketOption.tcpNoDelay, true);

    activeTunnelConnections++;
    var connectionClosed = false;
    _UpstreamTunnel? activeTunnel;
    var tunnelOpening = false;
    final pendingClientChunks = <Uint8List>[];

    void closeAll() {
      if (connectionClosed) return;
      connectionClosed = true;
      if (activeTunnelConnections > 0) {
        activeTunnelConnections--;
      }
      activeTunnel?.close();
      try {
        srvSide.destroy();
      } catch (_) {}
    }

    srvSide.listen(
      (chunk) {
        if (chunk.isEmpty || connectionClosed) return;
        recordUpstreamBytes(chunk.length);
        if (activeTunnel != null) {
          try {
            activeTunnel!.send(chunk);
          } catch (_) {
            closeAll();
          }
          return;
        }
        if (tunnelOpening) {
          pendingClientChunks.add(Uint8List.fromList(chunk));
          return;
        }
        tunnelOpening = true;
        final firstPayload = Uint8List.fromList(chunk);
        unawaited(() async {
          try {
            final opened = await _openUpstreamTunnel(
              node: node,
              targetHost: targetHost,
              targetPort: targetPort,
              isConnect: true,
              rawHttpHeaderLines: const [],
              initialBodyBytes: firstPayload,
              timeout: timeout,
            );
            if (opened == null || connectionClosed) {
              opened?.close();
              closeAll();
              return;
            }
            activeTunnel = opened;
            for (final queued in pendingClientChunks) {
              opened.send(queued);
            }
            pendingClientChunks.clear();
            opened.stream.listen(
              (rx) {
                if (rx.isEmpty || connectionClosed) return;
                recordDownstreamBytes(rx.length);
                try {
                  srvSide.add(rx);
                } catch (_) {
                  closeAll();
                }
              },
              onDone: closeAll,
              onError: (_) => closeAll(),
            );
          } catch (_) {
            closeAll();
          }
        }());
      },
      onDone: closeAll,
      onError: (_) => closeAll(),
    );

    if (isHttps) {
      try {
        return await SecureSocket.secure(
          clientSide,
          host: targetHost,
          onBadCertificate: (_) => true,
        ).timeout(timeout);
      } catch (_) {
        clientSide.destroy();
        closeAll();
        rethrow;
      }
    }
    return clientSide;
  }

  Future<void> _handleStreamRelayRequest({
    required Socket client,
    required String targetStr,
    required List<String> rawHttpHeaderLines,
    required void Function() cleanup,
  }) async {
    void Function(Uint8List?)? completePlaylistFetchHook;
    try {
      final reqUri = Uri.tryParse(
        targetStr.startsWith('http')
            ? targetStr
            : 'http://127.0.0.1$targetStr',
      );
      final encodedUrl =
          reqUri?.queryParameters['u'] ?? reqUri?.queryParameters['url'] ?? '';
      String targetUrl = '';
      var fallbackRelativeResolved = false;
      if (encodedUrl.isNotEmpty) {
        targetUrl = utf8.decode(
          base64Url.decode(base64Url.normalize(encodedUrl)),
          allowMalformed: true,
        );
      } else if (_lastPlaylistBaseUri != null && reqUri != null) {
        // Fallback safety net: if libmpv ever resolved a relative URI (such as
        // `/__m3u8_proxy__/enc.key` or `/20261120/index.m3u8`) without `?u=...`,
        // resolve it against the last active playlist's base URI instead of returning 400!
        var relPath = reqUri.path;
        if (relPath.startsWith('/__m3u8_proxy__/')) {
          relPath = relPath.substring('/__m3u8_proxy__/'.length);
        }
        if (relPath.isNotEmpty) {
          final relWithQuery =
              reqUri.hasQuery ? '$relPath?${reqUri.query}' : relPath;
          targetUrl = _lastPlaylistBaseUri!.resolve(relWithQuery).toString();
          fallbackRelativeResolved = true;
        }
      }
      if (targetUrl.isEmpty) {
        client.add(latin1.encode('HTTP/1.1 400 Bad Request\r\n\r\n'));
        await client.flush();
        cleanup();
        return;
      }

      var targetUri = Uri.tryParse(targetUrl);
      if (targetUri == null || targetUri.host.isEmpty) {
        client.add(latin1.encode('HTTP/1.1 400 Bad Request\r\n\r\n'));
        await client.flush();
        cleanup();
        return;
      }

      final customHeaders = <String, String>{
        if (fallbackRelativeResolved) ..._lastPlaylistCustomHeaders,
      };
      final encodedHeaders = reqUri?.queryParameters['h'] ?? '';
      if (encodedHeaders.isNotEmpty) {
        try {
          final decodedJson = utf8.decode(
            base64Url.decode(base64Url.normalize(encodedHeaders)),
            allowMalformed: true,
          );
          final map = jsonDecode(decodedJson);
          if (map is Map) {
            map.forEach((k, v) {
              if (k != null && v != null) {
                customHeaders[k.toString()] = v.toString();
              }
            });
          }
        } catch (_) {}
      }

      var preferServerVodProxy = false;
      if (targetUri.path.toLowerCase().startsWith('/api/vod/proxy')) {
        final innerUrl = (targetUri.queryParameters['url'] ?? '').trim();
        final innerUri = Uri.tryParse(innerUrl);
        if (innerUri != null &&
            (innerUri.scheme == 'http' || innerUri.scheme == 'https') &&
            innerUri.host.isNotEmpty) {
          preferServerVodProxy = true;
          final rawHdrParam = (targetUri.queryParameters['headers'] ?? '').trim();
          if (rawHdrParam.isNotEmpty) {
            try {
              final decodedText = rawHdrParam.startsWith('{')
                  ? rawHdrParam
                  : utf8.decode(
                      base64Url.decode(base64Url.normalize(rawHdrParam)),
                      allowMalformed: true,
                    );
              final decodedMap = jsonDecode(decodedText);
              if (decodedMap is Map) {
                decodedMap.forEach((k, v) {
                  if (k != null && v != null) {
                    customHeaders.putIfAbsent(k.toString(), () => v.toString());
                  }
                });
              }
            } catch (_) {}
          }
          customHeaders.removeWhere(
            (k, _) =>
                k.toLowerCase() == 'authorization' ||
                k.toLowerCase() == 'cookie',
          );
          targetUri = innerUri;
          targetUrl = innerUri.toString();
        }
      }

      String? rangeHeader;
      double prewarmStartSec = 0.0;
      for (final line in rawHttpHeaderLines.skip(1)) {
        final lowerLine = line.toLowerCase();
        if (lowerLine.startsWith('range:')) {
          rangeHeader = line.substring(6).trim();
        } else if (lowerLine.startsWith('x-prewarm-start-sec:')) {
          prewarmStartSec =
              double.tryParse(line.substring(20).trim()) ?? 0.0;
        }
      }

      final reqPathLower = reqUri?.path.toLowerCase() ?? '';
      final targetPathLower = targetUri.path.toLowerCase();
      final isExplicitHlsOrFlvAsset =
          reqPathLower.endsWith('/playlist.m3u8') ||
          reqPathLower.endsWith('/segment.ts') ||
          reqPathLower.endsWith('/enc.key') ||
          reqPathLower.endsWith('/live.flv') ||
          targetPathLower.contains('.m3u8') ||
          targetPathLower.endsWith('.ts') ||
          targetPathLower.endsWith('.key') ||
          targetPathLower.endsWith('.flv');
      // libmpv / Lavf sends `Range: bytes=0-` by default on every HTTP GET request.
      // Only strip `bytes=0-` on explicit HLS/FLV assets (`.m3u8`, `.ts`, `enc.key`, `.flv`)
      // so `.ts` segments hit `_prefetchedSegmentCache` in 0ms, while `/video.mp4` and
      // extensionless `/stream.bin` container URLs preserve `Range: bytes=0-` and receive
      // `206 Partial Content` (keeping `libmpv` HTTP seekability `is_streamed = 0` intact!).
      if (rangeHeader != null &&
          rangeHeader.toLowerCase() == 'bytes=0-' &&
          isExplicitHlsOrFlvAsset) {
        rangeHeader = null;
      }

      final cleanAds = (reqUri?.queryParameters['clean'] == '1') ||
          (fallbackRelativeResolved && _lastPlaylistCleanAds);
      final rawForceDirect = (reqUri?.queryParameters['direct'] == '1') ||
          (fallbackRelativeResolved && _lastPlaylistForceDirect);
      final explicitNodeId = reqUri?.queryParameters['nid']?.trim() ?? '';
      final isHead = rawHttpHeaderLines.first.toUpperCase().startsWith('HEAD ');
      final candidateNodes = <ProxyNode>[];
      if (!rawForceDirect) {
        final primary = _resolveDefaultNode();
        if (primary != null) {
          final fallbacks = _resolveFallbackNodes?.call() ?? const <ProxyNode>[];
          final available = {
            primary.id: primary,
            for (final node in fallbacks) node.id: node,
          };
          final explicit =
              (explicitNodeId.isNotEmpty && explicitNodeId == primary.id)
                  ? available[explicitNodeId]
                  : null;
          if (explicit != null) candidateNodes.add(explicit);
          for (final node in available.values) {
            if (candidateNodes.length >= 3) break;
            if (node.id != explicit?.id) candidateNodes.add(node);
          }
        }
      }
      final forceDirect = rawForceDirect || candidateNodes.isEmpty;
      final primary = candidateNodes.firstOrNull;
      final route = primary == null ? 'direct' : _relayNodeKey(primary);
      final playlistScope = jsonEncode([route, customHeaders]);
      final prefetchGeneration = _prefetchGeneration;


      Future<void> discardResponse(HttpClientResponse resp) async {
        await resp.listen(null, onError: (Object _) {}).cancel();
      }

      Future<void> finishClientResponse() async {
        try {
          await client.flush();
          await client.close();
        } catch (_) {}
        cleanup();
      }

      if (!forceDirect && candidateNodes.isEmpty) {
        client.add(latin1.encode('HTTP/1.1 502 Bad Gateway\r\n\r\n'));
        await finishClientResponse();
        return;
      }

      // 1. Purge any stale queued prefetch tasks outside the active playback window
      // (e.g. after the user seeks or resumes at a different timestamp).
      // Defer scheduling lookahead prefetch (`segIndex + 1..N`) until either a cache hit
      // or after the active segment has streamed its initial keyframe bytes (>= 128KB),
      // so the segment currently needed by `libmpv` gets 100% exclusive bandwidth!
      final segIndex = _playlistScope == playlistScope
          ? _playlistSegmentIndexMap[targetUrl]
          : null;
      if (segIndex != null) {
        _initialPrefetchTimer?.cancel();
        _initialPrefetchTimer = null;
        if (_pendingPrefetchQueue.isNotEmpty) {
          _pendingPrefetchQueue.removeWhere((task) {
            final idx = _playlistSegmentIndexMap[task.url];
            return idx == null ||
                idx <= segIndex ||
                idx > segIndex + prefetchLookaheadCount;
          });
        }
        // If the user sought to a new position, immediately abort any stale in-flight
        // segment prefetches outside `[segIndex .. segIndex + prefetchLookaheadCount]`
        // (while keeping `enc.key` and the seek target window intact) so 100% of bandwidth
        // and connection slots serve the seek target segment immediately!
        final prevIdx = _lastActiveSegmentIndex;
        _lastActiveSegmentIndex = segIndex;
        if (prevIdx != null && (segIndex - prevIdx).abs() > 2) {
          final staleUrls = <String>[];
          _inFlightSegmentCancelers.forEach((inFlightUrl, _) {
            final idx = _playlistSegmentIndexMap[inFlightUrl];
            if (idx != null &&
                (idx < segIndex || idx > segIndex + prefetchLookaheadCount)) {
              staleUrls.add(inFlightUrl);
            }
          });
          for (final staleUrl in staleUrls) {
            _inFlightSegmentCancelers.remove(staleUrl)?.call();
            _inFlightSegmentFetches.remove(staleUrl);
          }
        }
      }

      // 2. Check if this segment or AES-128 key (`enc.key`) was already prefetched into
      // memory by our concurrent background worker threads, or is currently in-flight!
      final isKeyAssetRequest = reqPathLower.endsWith('/enc.key');
      if (!isHead && (segIndex != null || isKeyAssetRequest) && rangeHeader == null) {
        final cached = _prefetchedSegmentCache[targetUrl];
        if (cached != null) {
          if (segIndex != null) {
            _scheduleLookaheadPrefetch(
              fromIndex: segIndex + 1,
              count: forceDirect ? prefetchLookaheadCount : 6,
              customHeaders: customHeaders,
              forceDirect: forceDirect,
              candidateNodes: candidateNodes,
            );
          }
          final respHeader = StringBuffer()
            ..write('HTTP/1.1 200 OK\r\n')
            ..write('Content-Type: ${cached.contentType}\r\n')
            ..write('Content-Length: ${cached.bytes.length}\r\n')
            ..write('X-MultiThread-Cache: HIT\r\n')
            ..write('Access-Control-Allow-Origin: *\r\n')
            ..write('Connection: close\r\n\r\n');
          client.add(latin1.encode(respHeader.toString()));
          client.add(cached.bytes);
          await finishClientResponse();
          return;
        }

        final inFlight = _inFlightSegmentFetches[targetUrl];
        if (inFlight != null) {
          final waitMs = forceDirect ? 750 : 1200;
          final awaited = await inFlight.timeout(
            Duration(milliseconds: waitMs),
            onTimeout: () => null,
          );
          if (awaited != null && prefetchGeneration == _prefetchGeneration) {
            if (segIndex != null) {
              _scheduleLookaheadPrefetch(
                fromIndex: segIndex + 1,
                count: forceDirect ? 6 : 4,
                customHeaders: customHeaders,
                forceDirect: forceDirect,
                candidateNodes: candidateNodes,
              );
            }
            final respHeader = StringBuffer()
              ..write('HTTP/1.1 200 OK\r\n')
              ..write('Content-Type: ${awaited.contentType}\r\n')
              ..write('Content-Length: ${awaited.bytes.length}\r\n')
              ..write('X-MultiThread-Cache: INFLIGHT-HIT\r\n')
              ..write('Access-Control-Allow-Origin: *\r\n')
              ..write('Connection: close\r\n\r\n');
            client.add(latin1.encode(respHeader.toString()));
            client.add(awaited.bytes);
            await finishClientResponse();
            return;
          }
        }
      }

      // 2b. Check short-TTL static VOD `#EXT-X-ENDLIST` playlist cache and deduplicate
      // simultaneous playlist pre-warm + libmpv open fetches for 0ms startup!
      final isPlaylistRelayReq =
          !isHead && rangeHeader == null && reqPathLower.endsWith('/playlist.m3u8');
      final playlistCacheKey =
          isPlaylistRelayReq ? '$playlistScope|$cleanAds|$targetUrl' : '';
      if (isPlaylistRelayReq) {
        final nowMs = DateTime.now().millisecondsSinceEpoch;
        final cachedPl = _recentVodPlaylistCache[playlistCacheKey];
        if (cachedPl != null) {
          if (nowMs < cachedPl.expiresAtMs) {
            final respHeader = StringBuffer()
              ..write('HTTP/1.1 200 OK\r\n')
              ..write(
                  'Content-Type: application/vnd.apple.mpegurl; charset=utf-8\r\n')
              ..write('Content-Length: ${cachedPl.bytes.length}\r\n')
              ..write('X-MultiThread-Cache: PLAYLIST-HIT\r\n')
              ..write('Access-Control-Allow-Origin: *\r\n')
              ..write('Cache-Control: no-cache\r\n')
              ..write('Connection: close\r\n\r\n');
            client.add(latin1.encode(respHeader.toString()));
            client.add(cachedPl.bytes);
            await finishClientResponse();
            return;
          } else {
            _recentVodPlaylistCache.remove(playlistCacheKey);
          }
        }
        final existingPlFetch = _inFlightVodPlaylistFetches[playlistCacheKey];
        if (existingPlFetch != null) {
          final sharedBytes = await existingPlFetch.future.timeout(
            const Duration(milliseconds: 3800),
            onTimeout: () => null,
          );
          if (sharedBytes != null && _clientCleanups.containsKey(client)) {
            final respHeader = StringBuffer()
              ..write('HTTP/1.1 200 OK\r\n')
              ..write(
                  'Content-Type: application/vnd.apple.mpegurl; charset=utf-8\r\n')
              ..write('Content-Length: ${sharedBytes.length}\r\n')
              ..write('X-MultiThread-Cache: PLAYLIST-INFLIGHT-HIT\r\n')
              ..write('Access-Control-Allow-Origin: *\r\n')
              ..write('Cache-Control: no-cache\r\n')
              ..write('Connection: close\r\n\r\n');
            client.add(latin1.encode(respHeader.toString()));
            client.add(sharedBytes);
            await finishClientResponse();
            return;
          }
        }
      }
      Completer<Uint8List?>? ownedPlaylistCompleter;
      if (isPlaylistRelayReq &&
          !_inFlightVodPlaylistFetches.containsKey(playlistCacheKey)) {
        ownedPlaylistCompleter = Completer<Uint8List?>();
        _inFlightVodPlaylistFetches[playlistCacheKey] = ownedPlaylistCompleter;
      }
      void completeOwnedPlaylistFetch(Uint8List? bytes) {
        final c = ownedPlaylistCompleter;
        if (c == null) return;
        ownedPlaylistCompleter = null;
        if (identical(_inFlightVodPlaylistFetches[playlistCacheKey], c)) {
          _inFlightVodPlaylistFetches.remove(playlistCacheKey);
        }
        if (!c.isCompleted) {
          c.complete(bytes);
        }
      }
      completePlaylistFetchHook = completeOwnedPlaylistFetch;
      final prevCleanup = _clientCleanups[client];
      if (prevCleanup != null && ownedPlaylistCompleter != null) {
        _clientCleanups[client] = () {
          completeOwnedPlaylistFetch(null);
          prevCleanup();
        };
      }

      final pendingRequests = <void Function()>{};
      void cancelPendingRequests() {
        for (final cancel in pendingRequests) {
          cancel();
        }
      }

      Future<HttpClientResponse> requestUpstream(
        HttpClient hc,
        Uri uri,
        Duration timeout, {
        required bool followRedirects,
        String? activeRange,
      }) async {
        HttpClientRequest? pending;
        var cancelled = false;
        void cancel() {
          cancelled = true;
          pending?.abort();
        }

        pendingRequests.add(cancel);
        try {
          final req = await hc
              .openUrl(isHead ? 'HEAD' : 'GET', uri)
              .then((req) {
                if (cancelled) {
                  unawaited(
                    req.done.then<void>((_) {}, onError: (Object _) {}),
                  );
                  req.abort();
                }
                return req;
              })
              .timeout(timeout);
          if (cancelled) throw const HttpException('Player disconnected');
          pending = req;
          req.followRedirects = followRedirects;
          req.headers.set(
            HttpHeaders.userAgentHeader,
            'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 Chrome/126.0.0.0 Safari/537.36',
          );
          req.headers.set(HttpHeaders.acceptHeader, '*/*');
          customHeaders.forEach((name, value) {
            if (name.toLowerCase() != HttpHeaders.hostHeader) {
              req.headers.set(name, value);
            }
          });
          req.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
          if (activeRange != null && activeRange.isNotEmpty) {
            req.headers.set(HttpHeaders.rangeHeader, activeRange);
          }
          final response = await req.close().timeout(timeout);
          if (cancelled || !_clientCleanups.containsKey(client)) {
            await discardResponse(response);
            throw const HttpException('Player disconnected');
          }
          return response;
        } catch (_) {
          cancel();
          rethrow;
        } finally {
          pendingRequests.remove(cancel);
        }
      }

      Future<({HttpClientResponse resp, Uri finalUri, HttpClient hc})?>
      tryOpenDirect(
        Uri uri, {
        String? activeRange,
        int redirectsRemaining = 5,
        Duration timeout = const Duration(milliseconds: 8000),
        int maxAttempts = 2,
      }) async {
        for (var attempt = 0; attempt < maxAttempts; attempt++) {
          if (!_clientCleanups.containsKey(client)) return null;
          try {
            final hc = _getOrCreateDirectRelayHttpClient();
            final resp = await requestUpstream(
              hc,
              uri,
              timeout,
              followRedirects: false,
              activeRange: activeRange,
            );
            if ((resp.statusCode == 301 ||
                    resp.statusCode == 302 ||
                    resp.statusCode == 303 ||
                    resp.statusCode == 307 ||
                    resp.statusCode == 308) &&
                resp.headers.value(HttpHeaders.locationHeader) != null) {
              final loc =
                  resp.headers.value(HttpHeaders.locationHeader)!.trim();
              await discardResponse(resp);
              if (loc.isNotEmpty && redirectsRemaining > 0) {
                final redirectedUri = uri.resolve(loc);
                return await tryOpenDirect(
                  redirectedUri,
                  activeRange: activeRange,
                  redirectsRemaining: redirectsRemaining - 1,
                  timeout: timeout,
                  maxAttempts: maxAttempts,
                );
              }
            }
            if (resp.statusCode >= 200 && resp.statusCode < 400) {
              var resolvedFinalUri = uri;
              for (final r in resp.redirects) {
                resolvedFinalUri = resolvedFinalUri.resolveUri(r.location);
              }
              return (resp: resp, finalUri: resolvedFinalUri, hc: hc);
            }
            await discardResponse(resp);
            return null;
          } catch (_) {}
        }
        return null;
      }

      Future<({HttpClientResponse resp, Uri finalUri, HttpClient hc})?>
      tryOpenViaServerVodProxy(
        Uri uri, {
        String? activeRange,
        Duration timeout = const Duration(milliseconds: 9500),
      }) async {
        final resolver = _resolveServerVodProxy;
        if (resolver == null) return null;
        final resolved = resolver(uri, customHeaders);
        if (resolved == null) return null;
        if (!_clientCleanups.containsKey(client)) return null;
        HttpClientRequest? pending;
        var cancelled = false;
        void cancel() {
          cancelled = true;
          pending?.abort();
        }

        pendingRequests.add(cancel);
        try {
          final hc = _getOrCreateDirectRelayHttpClient();
          final req = await hc
              .openUrl(isHead ? 'HEAD' : 'GET', resolved.proxyUri)
              .then((r) {
                if (cancelled) {
                  unawaited(
                    r.done.then<void>((_) {}, onError: (Object _) {}),
                  );
                  r.abort();
                }
                return r;
              })
              .timeout(timeout);
          if (cancelled) return null;
          pending = req;
          req.followRedirects = true;
          req.headers.set(
            HttpHeaders.userAgentHeader,
            'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 Chrome/126.0.0.0 Safari/537.36',
          );
          req.headers.set(HttpHeaders.acceptHeader, '*/*');
          req.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
          resolved.authHeaders.forEach((name, value) {
            if (name.toLowerCase() != HttpHeaders.hostHeader &&
                value.trim().isNotEmpty) {
              req.headers.set(name, value.trim());
            }
          });
          if (activeRange != null && activeRange.isNotEmpty) {
            req.headers.set(HttpHeaders.rangeHeader, activeRange);
          }
          final resp = await req.close().timeout(timeout);
          if (cancelled || !_clientCleanups.containsKey(client)) {
            await discardResponse(resp);
            return null;
          }
          if (resp.statusCode >= 200 && resp.statusCode < 400) {
            // Keep logical `finalUri: uri` so relative paths in M3U8 playlists
            // resolve against the upstream CDN origin rather than `/api/vod/proxy`.
            return (resp: resp, finalUri: uri, hc: hc);
          }
          await discardResponse(resp);
          return null;
        } catch (_) {
          cancel();
          return null;
        } finally {
          pendingRequests.remove(cancel);
        }
      }

      Future<({HttpClientResponse resp, Uri finalUri, HttpClient hc})?>
      tryOpenWithNode(
        ProxyNode node,
        Uri uri, {
        String? activeRange,
        int redirectsRemaining = 5,
        Duration timeout = const Duration(milliseconds: 4200),
      }) async {
        for (var attempt = 0; attempt < 2; attempt++) {
          if (!_clientCleanups.containsKey(client)) return null;
          final sw = Stopwatch()..start();
          try {
            final hc = _getOrCreateStreamRelayHttpClient(node);
            final resp = await requestUpstream(
              hc,
              uri,
              timeout,
              followRedirects: false,
              activeRange: activeRange,
            );
            sw.stop();
            if ((resp.statusCode == 301 ||
                    resp.statusCode == 302 ||
                    resp.statusCode == 303 ||
                    resp.statusCode == 307 ||
                    resp.statusCode == 308) &&
                resp.headers.value(HttpHeaders.locationHeader) != null) {
              final loc =
                  resp.headers.value(HttpHeaders.locationHeader)!.trim();
              await discardResponse(resp);
              if (loc.isNotEmpty && redirectsRemaining > 0) {
                final redirectedUri = uri.resolve(loc);
                final rLower = redirectedUri.toString().toLowerCase();
                // If an overseas gateway (e.g. mursor.ottiptv.cc) redirects to a domestic Douyu/Huya/YY CDN (.flv),
                // open the domestic CDN stream directly instead of routing the video stream through the proxy tunnel!
                if (rLower.contains('.flv') ||
                    rLower.contains('douyucdn') ||
                    rLower.contains('huya.com') ||
                    rLower.contains('yy.com')) {
                  final directFollowed = await tryOpenDirect(
                    redirectedUri,
                    activeRange: activeRange,
                  );
                  if (directFollowed != null) return directFollowed;
                }
                return await tryOpenWithNode(
                  node,
                  redirectedUri,
                  activeRange: activeRange,
                  redirectsRemaining: redirectsRemaining - 1,
                  timeout: timeout,
                );
              }
            }
            if (resp.statusCode >= 200 && resp.statusCode < 400) {
              _onNodeFeedback?.call(
                node.id,
                success: true,
                rttMs: sw.elapsedMilliseconds,
              );
              return (resp: resp, finalUri: uri, hc: hc);
            }
            await discardResponse(resp);
            _onNodeFeedback?.call(node.id, success: false);
            return null;
          } catch (_) {
            if (attempt == 1) {
              _onNodeFeedback?.call(node.id, success: false);
            }
          }
        }
        return null;
      }

      Future<({HttpClientResponse resp, Uri finalUri, HttpClient hc})?>
      openTargetUri(Uri uri, {String? overrideRange}) async {
        final activeRange = overrideRange ?? rangeHeader;
        if (preferServerVodProxy) {
          final viaServer = await tryOpenViaServerVodProxy(
            uri,
            activeRange: activeRange,
          );
          if (viaServer != null) return viaServer;
        }

        if (forceDirect) {
          final hasBackupRoute =
              _resolveServerVodProxy != null ||
              (_resolveEmergencyFallbackNodes?.call().isNotEmpty ?? false);
          if (!_isHostMarkedDirectFailed(uri)) {
            final directRes = await tryOpenDirect(
              uri,
              activeRange: activeRange,
              timeout: hasBackupRoute
                  ? const Duration(milliseconds: 4500)
                  : const Duration(milliseconds: 8000),
              maxAttempts: hasBackupRoute ? 1 : 2,
            );
            if (directRes != null) {
              _clearHostDirectFailed(uri);
              return directRes;
            }
            _markHostDirectFailed(uri);
          }

          final viaServer = await tryOpenViaServerVodProxy(
            uri,
            activeRange: activeRange,
          );
          if (viaServer != null) return viaServer;

          final emergencyNodes =
              _resolveEmergencyFallbackNodes?.call() ?? const <ProxyNode>[];
          for (final node in emergencyNodes.take(2)) {
            final res = await tryOpenWithNode(
              node,
              uri,
              activeRange: activeRange,
            );
            if (res != null) return res;
          }
          return null;
        }

        final nodesToTry = candidateNodes;

        // Happy-Eyeballs fast race when opening a stream or segment:
        // if primary node takes > 900ms (or > 1100ms for initial playlist), race the second candidate node in parallel!
        if (nodesToTry.length >= 2) {
          final winnerCompleter =
              Completer<
                ({HttpClientResponse resp, Uri finalUri, HttpClient hc})?
              >();
          var pendingCount = 2;
          Timer? staggerTimer;
          final staggerMs = segIndex == null ? 1050 : 900;

          void handleCandidateResult(
            ({HttpClientResponse resp, Uri finalUri, HttpClient hc})? res,
          ) {
            pendingCount--;
            if (res != null && !winnerCompleter.isCompleted) {
              staggerTimer?.cancel();
              winnerCompleter.complete(res);
              return;
            }
            if (res != null && winnerCompleter.isCompleted) {
              // Release the losing response without reading the rest of its body.
              unawaited(discardResponse(res.resp));
            }
            if (pendingCount <= 0 && !winnerCompleter.isCompleted) {
              winnerCompleter.complete(null);
            }
          }

          unawaited(
            tryOpenWithNode(
              nodesToTry[0],
              uri,
              activeRange: activeRange,
            ).then(handleCandidateResult),
          );
          staggerTimer = Timer(Duration(milliseconds: staggerMs), () {
            if (!winnerCompleter.isCompleted) {
              unawaited(
                tryOpenWithNode(
                  nodesToTry[1],
                  uri,
                  activeRange: activeRange,
                ).then(handleCandidateResult),
              );
            } else {
              pendingCount--;
            }
          });

          final raced = await winnerCompleter.future;
          staggerTimer.cancel();
          if (raced != null) return raced;

          for (final node in nodesToTry.skip(2)) {
            final res = await tryOpenWithNode(
              node,
              uri,
              activeRange: activeRange,
            );
            if (res != null) return res;
          }
          // Last-resort fallback: if all candidate proxy nodes failed or were blocked by a domestic VOD CDN, try direct connection or server VOD proxy
          final directRes = await tryOpenDirect(uri, activeRange: activeRange);
          if (directRes != null) return directRes;
          return await tryOpenViaServerVodProxy(uri, activeRange: activeRange);
        }

        for (final node in nodesToTry) {
          final res = await tryOpenWithNode(
            node,
            uri,
            activeRange: activeRange,
          );
          if (res != null) return res;
        }
        // Last-resort fallback: if all candidate proxy nodes failed or were blocked by a domestic VOD CDN, try direct connection or server VOD proxy
        final directRes = await tryOpenDirect(uri, activeRange: activeRange);
        if (directRes != null) return directRes;
        return await tryOpenViaServerVodProxy(uri, activeRange: activeRange);
      }

      final path = targetUri.path.toLowerCase();
      if (path.endsWith('/api/telegram/video') ||
          path.endsWith('/api/telegram/file-content')) {
        final handled = await _handleTelegramBlockCachedStream(
          client: client,
          key: (url: targetUrl, headers: encodedHeaders, route: route),
          targetUri: targetUri,
          customHeaders: customHeaders,
          rangeHeader: rangeHeader,
          isHead: isHead,
          candidateNodes: candidateNodes,
          finishClientResponse: finishClientResponse,
        );
        if (handled) return;
      }

      if (!_clientCleanups.containsKey(client)) return;
      _clientDisconnectHandlers[client] = cancelPendingRequests;
      final opened = await openTargetUri(targetUri);
      if (!_clientCleanups.containsKey(client)) {
        if (opened != null) await discardResponse(opened.resp);
        return;
      }
      if (opened == null) {
        client.add(latin1.encode('HTTP/1.1 502 Bad Gateway\r\n\r\n'));
        await finishClientResponse();
        return;
      }

      var resp = opened.resp;
      var currentUri = opened.finalUri;
      final isRelaySegment = segIndex != null ||
          reqPathLower.endsWith('/segment.ts') ||
          reqPathLower.endsWith('/enc.key') ||
          reqPathLower.endsWith('/video.mp4') ||
          reqPathLower.endsWith('/live.flv');
      final normalizedRange = rangeHeader?.trim().toLowerCase() ?? '';
      final isNonZeroRangeRequest = normalizedRange.isNotEmpty &&
          !normalizedRange.startsWith('bytes=0-');
      final respContentRange =
          (resp.headers.value('content-range') ?? '').trim().toLowerCase();
      final isNonZeroPartialResponse = resp.statusCode == 206 &&
          respContentRange.isNotEmpty &&
          !respContentRange.startsWith('bytes 0-');
      final respContentTypeLower =
          (resp.headers.value('content-type') ?? '').trim().toLowerCase();
      final isExplicitBinaryContainerType =
          (respContentTypeLower.startsWith('video/') &&
              !respContentTypeLower.contains('mpegurl') &&
              !respContentTypeLower.contains('mp2t')) ||
          (respContentTypeLower.startsWith('audio/') &&
              !respContentTypeLower.contains('mpegurl'));
      final isLikelyM3u8 = !isHead &&
          !isRelaySegment &&
          !isNonZeroRangeRequest &&
          !isNonZeroPartialResponse &&
          !isExplicitBinaryContainerType &&
          (resp.contentLength <= 0 || resp.contentLength <= 2 * 1024 * 1024);

      Uint8List? preBufferedBinaryChunk;
      StreamIterator<List<int>>? activeStreamIterator;

      if (isHead) {
        final headers = StringBuffer('HTTP/1.1 ${resp.statusCode} ${resp.reasonPhrase}\r\n');
        for (final name in ['content-type', 'content-length', 'content-range', 'accept-ranges']) {
          final value = resp.headers.value(name);
          if (value != null) headers.write('$name: $value\r\n');
        }
        headers.write('Connection: close\r\n\r\n');
        client.add(latin1.encode(headers.toString()));
        await resp.drain<void>();
        await finishClientResponse();
        return;
      }

      if (isLikelyM3u8 && (resp.statusCode == 200 || resp.statusCode == 206)) {
        final m3u8Buf = BytesBuilder(copy: false);
        var verifiedM3u8Header = false;
        var verifiedJsonEnvelope = false;
        var abortedAsBinaryStream = false;
        var iter = StreamIterator<List<int>>(
          resp.timeout(const Duration(seconds: 45)),
        );
        _clientDisconnectHandlers[client] = () {
          cancelPendingRequests();
          unawaited(iter.cancel());
        };
        try {
          while (await iter.moveNext().timeout(const Duration(seconds: 8))) {
            final chunk = iter.current;
            if (chunk.isEmpty) continue;
            m3u8Buf.add(chunk);
            recordDownstreamBytes(chunk.length);
            if (!verifiedM3u8Header &&
                !verifiedJsonEnvelope &&
                m3u8Buf.length >= 7) {
              final sample = m3u8Buf.toBytes();
              final headLen = sample.length > 256 ? 256 : sample.length;
              final headText = utf8
                  .decode(sample.sublist(0, headLen), allowMalformed: true)
                  .replaceFirst('\uFEFF', '')
                  .trimLeft();
              if (headText.startsWith('#EXTM3U') ||
                  headText.startsWith('#EXT')) {
                verifiedM3u8Header = true;
              } else if (headText.startsWith('{') &&
                  (resp.contentLength <= 0 || resp.contentLength <= 65536)) {
                verifiedJsonEnvelope = true;
              } else if (headText.startsWith('<!DOCTYPE') ||
                  headText.toLowerCase().startsWith('<html') ||
                  headText.contains('player_aaaa')) {
                // HTML page returned on a non-segment request (e.g. MacCMS wrapper or error page):
                // keep reading up to 256 KB so we can extract `player_aaaa` or reject 404/403 HTML cleanly
                if (m3u8Buf.length >= 256 * 1024) {
                  break;
                }
              } else {
                abortedAsBinaryStream = true;
                break;
              }
            }
            if (m3u8Buf.length > 2 * 1024 * 1024) {
              abortedAsBinaryStream = true;
              break;
            }
          }
        } catch (_) {
          if (!verifiedM3u8Header && !verifiedJsonEnvelope) {
            abortedAsBinaryStream = true;
          }
        }

        if (!_clientCleanups.containsKey(client)) return;

        // If upstream returned a TVBox JSON parser response `{"url": "https://..."}`,
        // unwrap it transparently and open the real media stream!
        if (!abortedAsBinaryStream &&
            verifiedJsonEnvelope &&
            m3u8Buf.length > 0) {
          final jsonBytes = m3u8Buf.takeBytes();
          final jsonText = utf8
              .decode(jsonBytes, allowMalformed: true)
              .replaceFirst('\uFEFF', '')
              .trim();
          Uri? unwrappedStreamUri;
          try {
            final decoded = jsonDecode(jsonText);
            if (decoded is Map<String, dynamic>) {
              final parsed = ResolvedPlayback.fromJson(decoded);
              if (parsed.directUrl.isNotEmpty) {
                unwrappedStreamUri = currentUri.resolve(parsed.directUrl);
                customHeaders.addAll(parsed.headers);
              }
            }
          } catch (_) {}

          if (unwrappedStreamUri != null) {
            final nextOpened = await openTargetUri(
              unwrappedStreamUri,
              overrideRange: '',
            );
            if (!_clientCleanups.containsKey(client)) {
              if (nextOpened != null) await discardResponse(nextOpened.resp);
              return;
            }
            if (nextOpened != null) {
              resp = nextOpened.resp;
              currentUri = nextOpened.finalUri;
              m3u8Buf.clear();
              verifiedM3u8Header = false;
              abortedAsBinaryStream = false;
              iter = StreamIterator<List<int>>(
                resp.timeout(const Duration(seconds: 45)),
              );
              _clientDisconnectHandlers[client] = () {
                cancelPendingRequests();
                unawaited(iter.cancel());
              };
              try {
                while (
                    await iter.moveNext().timeout(const Duration(seconds: 8))) {
                  final chunk = iter.current;
                  if (chunk.isEmpty) continue;
                  m3u8Buf.add(chunk);
                  recordDownstreamBytes(chunk.length);
                  if (!verifiedM3u8Header && m3u8Buf.length >= 7) {
                    final sample = m3u8Buf.toBytes();
                    final headLen = sample.length > 256 ? 256 : sample.length;
                    final headText = utf8
                        .decode(sample.sublist(0, headLen), allowMalformed: true)
                        .replaceFirst('\uFEFF', '')
                        .trimLeft();
                    if (headText.startsWith('#EXTM3U') ||
                        headText.startsWith('#EXT')) {
                      verifiedM3u8Header = true;
                    } else {
                      abortedAsBinaryStream = true;
                      break;
                    }
                  }
                  if (m3u8Buf.length > 2 * 1024 * 1024) {
                    abortedAsBinaryStream = true;
                    break;
                  }
                }
              } catch (_) {
                if (!verifiedM3u8Header) {
                  abortedAsBinaryStream = true;
                }
              }
            } else {
              preBufferedBinaryChunk = jsonBytes;
              activeStreamIterator = iter;
              abortedAsBinaryStream = true;
            }
          } else {
            preBufferedBinaryChunk = jsonBytes;
            activeStreamIterator = iter;
            abortedAsBinaryStream = true;
          }
        }

        if (!_clientCleanups.containsKey(client)) return;
        if (!abortedAsBinaryStream && m3u8Buf.length > 0) {
          final rawBytes = m3u8Buf.takeBytes();
          var text = utf8
              .decode(rawBytes, allowMalformed: true)
              .replaceFirst('\uFEFF', '');
          final trimmedText = text.trimLeft();
          final isHtmlResponse = trimmedText.startsWith('<!DOCTYPE') ||
              trimmedText.toLowerCase().startsWith('<html') ||
              trimmedText.toLowerCase().startsWith('<script') ||
              trimmedText.contains('player_aaaa') ||
              trimmedText.contains('player_data') ||
              trimmedText.contains('var main');
          if (!text.contains('#EXTM3U') && isHtmlResponse) {
            // Try extracting MacCMS `player_aaaa`, `/share/` `var main`, or embedded `.m3u8` URL from HTML wrapper
            final extractedMediaUrl = ApiClient.tryDecryptMacCmsPlayerAaaaUrl(
              text,
              baseUri: currentUri,
            );
            if (extractedMediaUrl != null && extractedMediaUrl.isNotEmpty) {
              final unwrapped = ApiClient.unwrapEmbeddedDirectStreamUrl(
                extractedMediaUrl,
                customHeaders,
              );
              customHeaders.addAll(unwrapped.headers);
              final nextUri = currentUri.resolve(unwrapped.url);
              customHeaders.putIfAbsent(
                'Referer',
                () => '${currentUri.scheme}://${currentUri.authority}/',
              );
              final nextOpened = await openTargetUri(
                nextUri,
                overrideRange: '',
              );
              if (nextOpened != null) {
                final nextBuf = BytesBuilder(copy: false);
                await for (final b
                    in nextOpened.resp.timeout(const Duration(seconds: 8))) {
                  if (b.isEmpty) continue;
                  nextBuf.add(b);
                  recordDownstreamBytes(b.length);
                  if (nextBuf.length > 2 * 1024 * 1024) break;
                }
                final nextText = utf8
                    .decode(nextBuf.takeBytes(), allowMalformed: true)
                    .replaceFirst('\uFEFF', '');
                if (nextText.contains('#EXTM3U')) {
                  currentUri = nextOpened.finalUri;
                  text = unwrapServerVodProxyLinesInM3u8(nextText);
                }
              }
            }
          }
          if (text.contains('#EXTM3U')) {
            text = unwrapServerVodProxyLinesInM3u8(text);
            // Resolve Master Playlist (`#EXT-X-STREAM-INF`) on the same warm keep-alive connection
            // unless it declares separate `#EXT-X-MEDIA:TYPE=AUDIO` renditions with external URIs!
            final hasSeparateAudioRendition = RegExp(
              r'''#EXT-X-MEDIA:[^\r\n]*TYPE=AUDIO[^\r\n]*URI=["'][^"']+["']''',
              caseSensitive: false,
            ).hasMatch(text);
            for (var depth = 0;
                depth < 2 && !hasSeparateAudioRendition;
                depth++) {
              if (!text.contains('#EXT-X-STREAM-INF')) break;
              final variantUri =
                  M3u8AdRemover.extractBestVariantUri(text, currentUri);
              if (variantUri == null) break;
              final nextOpened = await openTargetUri(
                variantUri,
                overrideRange: '',
              );
              if (nextOpened == null) break;
              final nextBuf = BytesBuilder(copy: false);
              var nextTooLarge = false;
              await for (final b
                  in nextOpened.resp.timeout(const Duration(seconds: 8))) {
                if (b.isEmpty) continue;
                nextBuf.add(b);
                recordDownstreamBytes(b.length);
                if (nextBuf.length > 2 * 1024 * 1024) {
                  nextTooLarge = true;
                  break;
                }
              }
              if (nextTooLarge) break;
              final nextBytes = nextBuf.takeBytes();
              final nextText = utf8
                  .decode(nextBytes, allowMalformed: true)
                  .replaceFirst('\uFEFF', '');
              if (!nextText.contains('#EXTM3U')) break;
              currentUri = nextOpened.finalUri;
              text = unwrapServerVodProxyLinesInM3u8(nextText);
            }

            if (cleanAds && text.contains('#EXTINF')) {
              if (text.length > 20000) {
                text = await compute(
                  LocalProxyTunnelBridge._stripAdsInBackgroundIsolate,
                  <String, String>{
                    'text': text,
                    'baseUri': currentUri.toString(),
                  },
                );
              } else {
                final stripped = M3u8AdRemover.stripAdsFromMediaPlaylist(
                  text,
                  baseUri: currentUri,
                );
                text = stripped.cleanedM3u8;
              }
            }

            _lastPlaylistBaseUri = currentUri;
            _lastPlaylistCustomHeaders = Map<String, String>.from(customHeaders);
            _lastPlaylistForceDirect = forceDirect;
            _lastPlaylistCleanAds = cleanAds;

            final rewrittenM3u8 = _rewriteM3u8PlaylistThroughRelay(
              text,
              baseUri: currentUri,
              headers: customHeaders,
              cleanAds: cleanAds,
              forceDirect: forceDirect,
              candidateNodes: candidateNodes,
              playlistScope: playlistScope,
              enablePrefetch: prefetchGeneration == _prefetchGeneration,
              initialStartSeconds: prewarmStartSec,
            );
            final outBytes = Uint8List.fromList(utf8.encode(rewrittenM3u8));
            if (isPlaylistRelayReq && text.contains('#EXT-X-ENDLIST')) {
              _recentVodPlaylistCache.remove(playlistCacheKey);
              while (_recentVodPlaylistCache.length >= 12) {
                _recentVodPlaylistCache.remove(
                  _recentVodPlaylistCache.keys.first,
                );
              }
              _recentVodPlaylistCache[playlistCacheKey] = (
                bytes: outBytes,
                expiresAtMs: DateTime.now().millisecondsSinceEpoch + 15000,
              );
            }
            completeOwnedPlaylistFetch(outBytes);
            final respHeader = StringBuffer()
              ..write('HTTP/1.1 200 OK\r\n')
              ..write(
                  'Content-Type: application/vnd.apple.mpegurl; charset=utf-8\r\n')
              ..write('Content-Length: ${outBytes.length}\r\n')
              ..write('Access-Control-Allow-Origin: *\r\n')
              ..write('Cache-Control: no-cache\r\n')
              ..write('Connection: close\r\n\r\n');
            client.add(latin1.encode(respHeader.toString()));
            client.add(outBytes);
            await finishClientResponse();
            return;
          } else {
            preBufferedBinaryChunk = rawBytes;
            activeStreamIterator = iter;
          }
        } else {
          preBufferedBinaryChunk = m3u8Buf.takeBytes();
          activeStreamIterator = iter;
        }
      }

      // Stream binary segment (.ts, .m4s, .mp4, .flv, .key) directly to libmpv
      var clientClosed = false;
      final body = activeStreamIterator ??
          StreamIterator<List<int>>(resp.timeout(const Duration(seconds: 45)));
      _clientDisconnectHandlers[client] = () {
        clientClosed = true;
        cancelPendingRequests();
        unawaited(body.cancel());
      };

      var strippedHeaderBytes = 0;
      if ((segIndex != null || reqPathLower.endsWith('/segment.ts')) &&
          (rangeHeader == null || rangeHeader.isEmpty)) {
        if (preBufferedBinaryChunk == null) {
          final firstBuf = BytesBuilder(copy: false);
          while (!clientClosed &&
              firstBuf.length < 4096 &&
              await body.moveNext()) {
            if (body.current.isEmpty) continue;
            firstBuf.add(body.current);
            // If the first chunk does NOT begin with a disguised image header magic
            // (PNG/JPEG/GIF/BMP/RIFF/ICO), break immediately with zero extra buffering!
            if (firstBuf.length >= 4 &&
                !_hasDisguisedImageHeaderMagic(firstBuf.toBytes())) {
              break;
            }
          }
          if (firstBuf.length > 0) {
            preBufferedBinaryChunk = firstBuf.takeBytes();
          }
        }
        if (preBufferedBinaryChunk != null &&
            preBufferedBinaryChunk.isNotEmpty) {
          final stripped =
              stripDisguisedTsImageHeader(preBufferedBinaryChunk);
          if (stripped.strippedBytes > 0) {
            preBufferedBinaryChunk = stripped.bytes;
            strippedHeaderBytes = stripped.strippedBytes;
          }
        }
      }

      var contentTypeStr = resp.headers.value('content-type') ?? 'video/mp2t';
      if ((segIndex != null || reqPathLower.endsWith('/segment.ts')) &&
          (strippedHeaderBytes > 0 ||
              contentTypeStr.toLowerCase().startsWith('image/') ||
              contentTypeStr.toLowerCase().startsWith('text/'))) {
        contentTypeStr = 'video/mp2t';
      }
      final isFlvPayload = contentTypeStr.toLowerCase().contains('flv') ||
          currentUri.path.toLowerCase().endsWith('.flv') ||
          reqPathLower.endsWith('.flv');
      final statusReason = resp.statusCode == 206 ? 'Partial Content' : 'OK';
      final effectiveContentLength = resp.contentLength >= strippedHeaderBytes
          ? resp.contentLength - strippedHeaderBytes
          : -1;
      final respHeader = StringBuffer()
        ..write('HTTP/1.1 ${resp.statusCode} $statusReason\r\n')
        ..write('Content-Type: $contentTypeStr\r\n');
      if (effectiveContentLength >= 0) {
        respHeader.write('Content-Length: $effectiveContentLength\r\n');
      }
      final contentRange = resp.headers.value('content-range');
      if (contentRange != null && strippedHeaderBytes == 0) {
        respHeader.write('Content-Range: $contentRange\r\n');
      }
      final acceptRanges = resp.headers.value('accept-ranges');
      if (acceptRanges != null) {
        respHeader.write('Accept-Ranges: $acceptRanges\r\n');
      } else if (resp.statusCode == 206 || contentRange != null) {
        respHeader.write('Accept-Ranges: bytes\r\n');
      }
      respHeader
        ..write('Access-Control-Allow-Origin: *\r\n')
        ..write('Connection: close\r\n\r\n');
      client.add(latin1.encode(respHeader.toString()));

      final shouldCacheSegment = !isFlvPayload &&
          (rangeHeader == null || rangeHeader.isEmpty) &&
          resp.statusCode == 200 &&
          segIndex != null &&
          effectiveContentLength > 0 &&
          effectiveContentLength <= 8 * 1024 * 1024;
      final segmentAccumulator =
          shouldCacheSegment ? BytesBuilder(copy: false) : null;
      var lookaheadTriggeredForProxySeg = false;
      var streamedBytes = 0;

      // On live HTTP-FLV streams (Douyu/Huya/YY), SCDN edge nodes often inject a stale cached
      // timestamp (e.g. dts = 61,075,020 ms) on the initial Audio/Video sequence headers (`pktType == 0`)
      // while actual live audio/video frames (`pktType == 1`) start at dts = 125,580,120 ms (+64,505 seconds!).
      // Normalizing FLV tag timestamps in-flight ensures libmpv's `flvdec` demuxer starts at 0.000s with
      // 100% continuous monotonic timestamps and zero A/V start_time desync!
      final flvBuf = isFlvPayload ? BytesBuilder(copy: false) : null;
      var flvHeaderParsed = false;
      var flvPassThroughRaw = false;
      var flvLastVideoRawDts = -1;
      var flvNormVideoDts = 0;
      var flvLastAudioRawDts = -1;
      var flvNormAudioDts = 0;

      Uint8List normalizeFlvChunk(List<int> incoming) {
        if (!isFlvPayload || flvPassThroughRaw || flvBuf == null) {
          return incoming is Uint8List ? incoming : Uint8List.fromList(incoming);
        }
        flvBuf.add(incoming);
        final buf = flvBuf.takeBytes();
        var cursor = 0;
        final out = BytesBuilder(copy: false);

        if (!flvHeaderParsed) {
          if (buf.length < 13) {
            flvBuf.add(buf);
            return Uint8List(0);
          }
          if (buf[0] != 0x46 || buf[1] != 0x4C || buf[2] != 0x56) {
            flvPassThroughRaw = true;
            return buf;
          }
          final hdrOffset =
              (buf[5] << 24) | (buf[6] << 16) | (buf[7] << 8) | buf[8];
          final firstTagStart = hdrOffset + 4;
          if (hdrOffset < 9 || hdrOffset > 1024) {
            flvPassThroughRaw = true;
            return buf;
          }
          if (buf.length < firstTagStart) {
            flvBuf.add(buf);
            return Uint8List(0);
          }
          out.add(Uint8List.sublistView(buf, 0, firstTagStart));
          cursor = firstTagStart;
          flvHeaderParsed = true;
        }

        while (cursor + 11 <= buf.length) {
          final tagType = buf[cursor];
          final dataSize = (buf[cursor + 1] << 16) |
              (buf[cursor + 2] << 8) |
              buf[cursor + 3];
          if (dataSize < 0 || dataSize > 16 * 1024 * 1024) {
            flvPassThroughRaw = true;
            out.add(Uint8List.sublistView(buf, cursor));
            cursor = buf.length;
            break;
          }
          final totalTagBytes = 11 + dataSize + 4;
          if (cursor + totalTagBytes > buf.length) {
            break;
          }

          final rawDts = (buf[cursor + 4] << 16) |
              (buf[cursor + 5] << 8) |
              buf[cursor + 6] |
              (buf[cursor + 7] << 24);
          var outDts = 0;

          if (tagType == 9 && dataSize >= 2) {
            final pktType = buf[cursor + 12];
            if (pktType == 0) {
              outDts = flvLastVideoRawDts >= 0 ? flvNormVideoDts : 0;
            } else {
              if (flvLastVideoRawDts < 0) {
                flvLastVideoRawDts = rawDts;
                flvNormVideoDts = 0;
              } else {
                var delta = rawDts - flvLastVideoRawDts;
                if (delta <= 0 || delta > 1500) {
                  delta = 40;
                }
                flvLastVideoRawDts = rawDts;
                flvNormVideoDts += delta;
              }
              outDts = flvNormVideoDts;
            }
          } else if (tagType == 8 && dataSize >= 2) {
            final pktType = buf[cursor + 12];
            if (pktType == 0) {
              outDts = flvLastVideoRawDts >= 0 ? flvNormVideoDts : 0;
            } else {
              if (flvLastAudioRawDts < 0) {
                flvLastAudioRawDts = rawDts;
                flvNormAudioDts =
                    flvLastVideoRawDts >= 0 ? flvNormVideoDts : 0;
              } else {
                var aDelta = rawDts - flvLastAudioRawDts;
                if (aDelta <= 0 || aDelta > 1000) {
                  aDelta = 21;
                }
                flvLastAudioRawDts = rawDts;
                flvNormAudioDts += aDelta;
                if (flvLastVideoRawDts >= 0 &&
                    (flvNormAudioDts - flvNormVideoDts).abs() > 1000) {
                  flvNormAudioDts = flvNormVideoDts;
                }
              }
              outDts = flvNormAudioDts;
            }
          } else if (tagType == 18) {
            outDts = flvLastVideoRawDts >= 0 ? flvNormVideoDts : 0;
          } else {
            outDts = flvLastVideoRawDts >= 0 ? flvNormVideoDts : 0;
          }

          buf[cursor + 4] = (outDts >> 16) & 0xFF;
          buf[cursor + 5] = (outDts >> 8) & 0xFF;
          buf[cursor + 6] = outDts & 0xFF;
          buf[cursor + 7] = (outDts >> 24) & 0xFF;

          out.add(Uint8List.sublistView(buf, cursor, cursor + totalTagBytes));
          cursor += totalTagBytes;
        }

        if (cursor < buf.length) {
          flvBuf.add(Uint8List.sublistView(buf, cursor));
        }
        return out.takeBytes();
      }

      Future<void> handleDownstreamChunk(List<int> chunk) async {
        if (chunk.isEmpty) return;
        recordDownstreamBytes(chunk.length);
        streamedBytes += chunk.length;
        final toWrite = isFlvPayload ? normalizeFlvChunk(chunk) : chunk;
        if (toWrite.isNotEmpty) {
          client.add(toWrite);
          await client.flush();
        }
        if (segmentAccumulator != null &&
            segmentAccumulator.length + chunk.length <= 8 * 1024 * 1024) {
          segmentAccumulator.add(chunk);
        }
        if (prefetchGeneration == _prefetchGeneration && segIndex != null &&
            !lookaheadTriggeredForProxySeg &&
            (streamedBytes >= 128 * 1024 ||
                (resp.contentLength > 0 &&
                    streamedBytes * 3 >= resp.contentLength))) {
          lookaheadTriggeredForProxySeg = true;
          _scheduleLookaheadPrefetch(
            fromIndex: segIndex + 1,
            count: forceDirect ? 5 : 4,
            customHeaders: customHeaders,
            forceDirect: forceDirect,
            candidateNodes: candidateNodes,
          );
        }
      }

      try {
        if (preBufferedBinaryChunk != null) {
          await handleDownstreamChunk(preBufferedBinaryChunk);
        }
        while (!clientClosed && await body.moveNext()) {
          await handleDownstreamChunk(body.current);
        }
      } finally {
        await body.cancel();
      }
      if (!clientClosed &&
          prefetchGeneration == _prefetchGeneration &&
          segIndex != null &&
          !lookaheadTriggeredForProxySeg) {
        _scheduleLookaheadPrefetch(
          fromIndex: segIndex + 1,
          count: forceDirect ? 6 : 4,
          customHeaders: customHeaders,
          forceDirect: forceDirect,
          candidateNodes: candidateNodes,
        );
      }
      if (!clientClosed &&
          prefetchGeneration == _prefetchGeneration &&
          segmentAccumulator != null &&
          segmentAccumulator.length == effectiveContentLength) {
        _storePrefetchedSegment(
          targetUrl,
          segmentAccumulator.takeBytes(),
          contentTypeStr,
        );
      }
      await finishClientResponse();
    } catch (_) {
      cleanup();
    } finally {
      completePlaylistFetchHook?.call(null);
    }
  }

  Future<bool> _handleTelegramBlockCachedStream({
    required Socket client,
    required _TelegramSessionKey key,
    required Uri targetUri,
    required Map<String, String> customHeaders,
    required String? rangeHeader,
    required bool isHead,
    required List<ProxyNode> candidateNodes,
    required Future<void> Function() finishClientResponse,
  }) async {
    if (!_tgStitchSessions.containsKey(key) && _tgStitchSessions.length >= 3) {
      for (final oldKey in _tgStitchSessions.keys.toList()) {
        final old = _tgStitchSessions[oldKey]!;
        if (old.readers.isEmpty) {
          _tgStitchSessions.remove(oldKey);
          old.close();
          break;
        }
      }
    }
    final session = _tgStitchSessions.putIfAbsent(
      key,
      () => _TelegramParallelStitchSession(targetUri, customHeaders, [
        ...candidateNodes,
        null,
      ]),
    );
    session.idleTimer?.cancel();
    session.readers.add(client);

    void releaseReader() {
      if (!session.readers.remove(client)) return;
      if (session.playheadReader == client) {
        session.playheadReader = null;
        session.lookaheadDelay?.cancel();
        session.lookaheadDelay = null;
        for (final block in session.transfers) {
          if (block.readers == 0 &&
              _shouldCancelTelegramLookahead(session, block)) {
            block.cancel();
          }
        }
      }
      if (session.readers.isNotEmpty || session.closed) return;
      for (final block in session.transfers) {
        if (_shouldCancelTelegramLookahead(session, block)) block.cancel();
      }
      session.idleTimer = Timer(const Duration(seconds: 5), () {
        if (identical(_tgStitchSessions[key], session)) {
          _tgStitchSessions.remove(key);
        }
        session.close();
      });
    }

    _clientDisconnectHandlers[client] = releaseReader;
    try {
      session.metadata ??= _loadTelegramMetadata(session);
      final hasMetadata = await session.metadata!;
      if (!session.readers.contains(client)) return true;
      if (!hasMetadata || session.closed) {
        if (session.rangeUnsupported && !session.closed) return false;
        client.add(
          latin1.encode(
            'HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n',
          ),
        );
        await finishClientResponse();
        return true;
      }

      final range = _resolveTelegramRange(rangeHeader, session.totalSize);
      if (range == null) {
        client.add(
          latin1.encode(
            'HTTP/1.1 416 Range Not Satisfiable\r\n'
            'Content-Range: bytes */${session.totalSize}\r\n'
            'Content-Length: 0\r\nConnection: close\r\n\r\n',
          ),
        );
        await finishClientResponse();
        return true;
      }

      final contentLength = range.end - range.start + 1;
      final partial = rangeHeader != null;
      final responseHeaders =
          StringBuffer()
            ..write(
              partial
                  ? 'HTTP/1.1 206 Partial Content\r\n'
                  : 'HTTP/1.1 200 OK\r\n',
            )
            ..write('Content-Type: ${session.contentType}\r\n')
            ..write('Content-Length: $contentLength\r\n')
            ..write('Accept-Ranges: bytes\r\n');
      if (partial) {
        responseHeaders.write(
          'Content-Range: bytes ${range.start}-${range.end}/${session.totalSize}\r\n',
        );
      }
      responseHeaders.write(
        'Access-Control-Allow-Origin: *\r\nConnection: close\r\n\r\n',
      );
      client.add(latin1.encode(responseHeaders.toString()));

      if (!isHead) {
        // An open-ended read can be a seek near EOF. Suffix and short bounded
        // reads may probe metadata while a different connection is playing.
        final followsPlayback =
            !partial ||
            rangeHeader.trim().endsWith('-') ||
            contentLength > 2 * _tgBlockSize;
        if (followsPlayback) {
          session.playheadReader = client;
          session.playheadEnd = range.end ~/ _tgBlockSize;
          // A demuxer can issue several short-lived, open-ended ranges for a
          // single frame. Only start speculative transfers once a read settles.
          session.lookaheadDelay?.cancel();
          session.lookaheadDelay = Timer(_tgLookaheadSettle, () {
            session.lookaheadDelay = null;
            _pumpTelegramStitchSession(session);
          });
        }
        var cursor = range.start;
        while (cursor <= range.end &&
            session.readers.contains(client) &&
            !session.closed) {
          final index = cursor ~/ _tgBlockSize;
          final blockStart = index * _tgBlockSize;
          final startOffset = cursor - blockStart;
          if (session.playheadReader == client) {
            if (cursor == range.start && index != session.playhead) {
              // Returning to an already used region or advancing a second track
              // into its next block means the demuxer is alternating between
              // non-interleaved tracks rather than seeking to a new time.
              final cached = session.blocks[index];
              final prevBlock = session.blocks[index - 1];
              final isTrackAlternation =
                  (cached != null &&
                      cached.requestedByPlayer &&
                      !cached.failed) ||
                  (prevBlock != null &&
                      prevBlock.requestedByPlayer &&
                      !prevBlock.failed);
              if ((index - session.playhead).abs() > _tgLookaheadBlocks) {
                session.alternatePlayhead =
                    isTrackAlternation ? session.playhead : null;
              } else if (isTrackAlternation) {
                final previousPlayheadBlock = session.blocks[session.playhead];
                if (previousPlayheadBlock != null &&
                    previousPlayheadBlock.requestedByPlayer &&
                    !previousPlayheadBlock.failed) {
                  session.alternatePlayhead = session.playhead;
                }
              }
            } else if (index - range.start ~/ _tgBlockSize >= 2) {
              session.alternatePlayhead = null;
            }
            session.playhead = index;
            session.playheadOffset = startOffset;
            if (cursor == range.start) _trimTelegramStitchBlocks(session);
          }
          final prevRequestedBlock = session.blocks[index - 1];
          final alignToBlockStart =
              followsPlayback &&
              prevRequestedBlock != null &&
              prevRequestedBlock.requestedByPlayer &&
              !prevRequestedBlock.failed;
          final effectiveStartOffset = alignToBlockStart ? 0 : startOffset;
          final block = _ensureTelegramStitchBlock(
            session,
            index,
            startOffset: effectiveStartOffset,
            readOffset: startOffset,
            prioritizeOffset:
                followsPlayback &&
                cursor == range.start &&
                effectiveStartOffset > 0,
            preserveLaterBlock: !followsPlayback,
          );
          block.readers++;
          if (followsPlayback) block.requestedByPlayer = true;
          if (session.playheadReader == client) {
            _pumpTelegramStitchSession(session);
          } else {
            _evictTelegramBlocks(session);
          }
          try {
            final sliceEnd = min(
              block.expectedLength,
              range.end - blockStart + 1,
            );
            var offset = startOffset;
            while (offset < sliceEnd &&
                session.readers.contains(client) &&
                !session.closed) {
              await block.waitForData(offset);
              if (!session.readers.contains(client) || session.closed) {
                return true;
              }
              final availableEnd = min(sliceEnd, block.availableEnd);
              if (availableEnd <= offset) break;
              client.add(
                Uint8List.sublistView(
                  block.buffer,
                  offset - block.startOffset,
                  availableEnd - block.startOffset,
                ),
              );
              cursor += availableEnd - offset;
              offset = availableEnd;
              if (session.playheadReader == client) {
                _pumpTelegramStitchSession(session);
              }
              await client.flush();
            }
            if (offset < sliceEnd) break;
          } finally {
            block.readers--;
            if (block.readers == 0 &&
                session.blocks[index] != block &&
                !block.complete) {
              block.cancel();
            }
            if (block.requestedByPlayer && !block.complete) {
              _limitTelegramDetachedReads(session);
            }
            if (session.playheadReader == client) {
              _pumpTelegramStitchSession(session);
            }
          }
        }
      }
      await finishClientResponse();
      return true;
    } finally {
      _clientDisconnectHandlers.remove(client);
      releaseReader();
    }
  }

  static ({int start, int end})? _resolveTelegramRange(
    String? header,
    int size,
  ) {
    if (header == null) return (start: 0, end: size - 1);
    final match = RegExp(
      r'^bytes=(\d*)-(\d*)$',
      caseSensitive: false,
    ).firstMatch(header.trim());
    if (match == null) return null;
    final startText = match[1]!;
    final endText = match[2]!;
    if (startText.isEmpty) {
      final suffix = int.tryParse(endText);
      if (suffix == null || suffix <= 0) return null;
      return (start: max(0, size - suffix), end: size - 1);
    }
    final start = int.tryParse(startText);
    final end = endText.isEmpty ? size - 1 : int.tryParse(endText);
    if (start == null || end == null || start >= size || end < start) {
      return null;
    }
    return (start: start, end: min(end, size - 1));
  }

  Future<bool> _loadTelegramMetadata(
    _TelegramParallelStitchSession session,
  ) async {
    final block = _TelegramLiveStitchBlock(0, _tgBlockSize);
    final ready = Completer<bool>();
    session.blocks[0] = block;
    session.transfers.add(block);
    unawaited(_downloadTelegramBlock(session, block, metadataReady: ready));
    final result = await ready.future;
    if (!result && !session.rangeUnsupported) session.metadata = null;
    return result;
  }

  _TelegramLiveStitchBlock _ensureTelegramStitchBlock(
    _TelegramParallelStitchSession session,
    int index, {
    int startOffset = 0,
    int? readOffset,
    bool prioritizeOffset = false,
    bool preserveLaterBlock = false,
  }) {
    final targetReadOffset = readOffset ?? startOffset;
    final existing = session.blocks[index];
    if (existing != null &&
        !existing.failed &&
        targetReadOffset >= existing.startOffset &&
        (!prioritizeOffset ||
            existing.startOffset == targetReadOffset ||
            existing.availableEnd > targetReadOffset ||
            (existing.requestedByPlayer &&
                targetReadOffset - existing.availableEnd <=
                    _tgForwardReadSlack))) {
      session.blocks.remove(index);
      session.blocks[index] = existing;
      return existing;
    }
    final length = min(_tgBlockSize, session.totalSize - index * _tgBlockSize);
    final block = _TelegramLiveStitchBlock(
      index,
      length,
      startOffset: startOffset,
    );
    // A bounded probe before a cached suffix should leave that suffix available.
    if (!preserveLaterBlock ||
        existing == null ||
        existing.failed ||
        startOffset >= existing.startOffset) {
      if (existing != null && existing.readers == 0 && !existing.complete) {
        existing.cancel();
      }
      session.blocks[index] = block;
    }
    session.transfers.add(block);
    unawaited(_downloadTelegramBlock(session, block));
    return block;
  }

  int _trimTelegramStitchBlocks(_TelegramParallelStitchSession session) {
    final last = (session.totalSize - 1) ~/ _tgBlockSize;
    final alternate = session.alternatePlayhead;
    final maxAhead = min(
      session.playheadEnd,
      session.playhead + (alternate == null ? _tgLookaheadBlocks : 1),
    );
    session.blocks.removeWhere((index, block) {
      if (block.readers > 0 ||
          index == session.playhead ||
          (index > session.playhead && index <= maxAhead) ||
          (alternate != null &&
              (index == alternate || index == alternate + 1)) ||
          (block.requestedByPlayer && !block.failed) ||
          (block.complete &&
              (index == 0 ||
                  index == last ||
                  (index >= session.playhead - _tgMaxBehindBlocks &&
                      index < session.playhead)))) {
        return false;
      }
      block.cancel();
      return true;
    });
    _evictTelegramBlocks(session);
    return maxAhead;
  }

  bool _shouldCancelTelegramLookahead(
    _TelegramParallelStitchSession session,
    _TelegramLiveStitchBlock block,
  ) {
    if (block.complete || block.requestedByPlayer) return false;
    final alternate = session.alternatePlayhead;
    return alternate == null ||
        (block.index != alternate + 1 && block.index != session.playhead + 1);
  }

  void _evictTelegramBlocks(_TelegramParallelStitchSession session) {
    var excess = session.blocks.length - _tgRetainedBlocks;
    if (excess <= 0) return;
    final last = (session.totalSize - 1) ~/ _tgBlockSize;
    final alternate = session.alternatePlayhead;
    session.blocks.removeWhere((index, block) {
      if (excess == 0 ||
          block.readers > 0 ||
          index == session.playhead ||
          index == alternate ||
          (block.complete && (index == 0 || index == last))) {
        return false;
      }
      excess--;
      block.cancel();
      return true;
    });
  }

  void _limitTelegramDetachedReads(_TelegramParallelStitchSession session) {
    // Demuxers close and reopen HTTP ranges when alternating between tracks.
    // Keep the most recent demanded blocks filling across these switches.
    var remaining = _tgDetachedReadLimit;
    for (final block in session.blocks.values.toList().reversed) {
      if (block.readers > 0 ||
          !block.requestedByPlayer ||
          block.complete ||
          block.failed) {
        continue;
      }
      if (remaining == 0) {
        block.cancel();
      } else {
        remaining--;
      }
    }
  }

  void _pumpTelegramStitchSession(_TelegramParallelStitchSession session) {
    if (session.closed ||
        session.playheadReader == null ||
        session.totalSize <= 0) {
      return;
    }
    final maxAhead = _trimTelegramStitchBlocks(session);
    if (session.lookaheadDelay != null) return;
    final current = session.blocks[session.playhead];
    if (current == null ||
        current.startOffset > session.playheadOffset ||
        current.availableEnd <
            min(session.playheadOffset + 65536, current.expectedLength)) {
      return;
    }
    for (var index = session.playhead + 1; index <= maxAhead; index++) {
      if (session.transfers.length >= _tgMaxWorkersPerSession) return;
      final block = session.blocks[index];
      if (block == null ||
          (block.complete && !block.requestedByPlayer && block.startOffset > 0)) {
        _ensureTelegramStitchBlock(session, index);
      }
    }
    final alternate = session.alternatePlayhead;
    if (alternate != null &&
        alternate + 1 <= session.playheadEnd &&
        session.transfers.length < _tgMaxWorkersPerSession) {
      final altNext = session.blocks[alternate + 1];
      if (altNext == null ||
          (altNext.complete &&
              !altNext.requestedByPlayer &&
              altNext.startOffset > 0)) {
        _ensureTelegramStitchBlock(session, alternate + 1);
      }
    }
    _evictTelegramBlocks(session);
  }

  Future<void> _downloadTelegramBlock(
    _TelegramParallelStitchSession session,
    _TelegramLiveStitchBlock block, {
    Completer<bool>? metadataReady,
  }) async {
    try {
      final routes = session.routes;
      final firstRoute = session.routeIndex;
      for (var attempt = 0; attempt <= routes.length; attempt++) {
        if (block.failed || block.complete || session.closed) break;
        final routeIndex = (firstRoute + attempt) % routes.length;
        final node = routes[routeIndex];
        final hc =
            node == null
                ? _getOrCreateDirectRelayHttpClient()
                : _getOrCreateStreamRelayHttpClient(node);
        final start = block.index * _tgBlockSize + block.availableEnd;
        final end = block.index * _tgBlockSize + block.expectedLength - 1;
        final timeout = Duration(seconds: node == null ? 6 : 4);
        HttpClientRequest? request;
        StreamIterator<List<int>>? body;
        var cancelled = false;
        block.cancelTransfer = () {
          cancelled = true;
          request?.abort();
          unawaited(body?.cancel() ?? Future<void>.value());
        };
        try {
          final req = await hc
              .getUrl(session.uri)
              .then((req) {
                if (cancelled) {
                  unawaited(
                    req.done.then<void>((_) {}, onError: (Object _) {}),
                  );
                  req.abort();
                }
                return req;
              })
              .timeout(
                timeout,
                onTimeout: () {
                  cancelled = true;
                  throw TimeoutException('Opening Telegram media');
                },
              );
          if (cancelled) break;
          request = req;
          session.headers.forEach((name, value) {
            if (name.toLowerCase() != HttpHeaders.hostHeader) {
              req.headers.set(name, value);
            }
          });
          req.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
          req.headers.set(HttpHeaders.rangeHeader, 'bytes=$start-$end');
          final response = await req.close().timeout(
            timeout,
            onTimeout: () {
              req.abort();
              throw TimeoutException('Opening Telegram media range');
            },
          );
          if (cancelled) {
            await response.listen(null, onError: (Object _) {}).cancel();
            break;
          }
          if (response.statusCode == HttpStatus.ok && session.totalSize == 0) {
            session.rangeUnsupported = true;
            await response.listen(null, onError: (Object _) {}).cancel();
            break;
          }
          final match = _contentRangePattern.firstMatch(
            response.headers.value(HttpHeaders.contentRangeHeader) ?? '',
          );
          if (response.statusCode != HttpStatus.partialContent ||
              match == null) {
            await response.listen(null, onError: (Object _) {}).cancel();
            continue;
          }
          final actualStart = int.tryParse(match[1]!);
          final actualEnd = int.tryParse(match[2]!);
          final total = int.tryParse(match[3]!);
          if (actualStart != start ||
              actualEnd == null ||
              actualEnd < start ||
              actualEnd > end ||
              total == null ||
              total <= actualEnd ||
              (session.totalSize != 0 && total != session.totalSize)) {
            await response.listen(null, onError: (Object _) {}).cancel();
            continue;
          }
          if (session.totalSize == 0) {
            session.totalSize = total;
            session.contentType =
                response.headers.value(HttpHeaders.contentTypeHeader) ??
                (session.uri.path.endsWith('/video')
                    ? 'video/mp4'
                    : 'application/octet-stream');
            block.expectedLength = min(total, _tgBlockSize);
            metadataReady?.complete(true);
          }
          body = StreamIterator(response);
          var remaining = actualEnd - start + 1;
          while (!block.failed &&
              await body.moveNext().timeout(const Duration(seconds: 8))) {
            final chunk = body.current;
            final count = min(remaining, chunk.length);
            if (count <= 0) continue;
            recordDownstreamBytes(count);
            block.append(chunk, count);
            remaining -= count;
            session.routeIndex = routeIndex;
          }
          // A server may cap Range responses. Continue on the same route
          // when the advertised range arrived in full.
          if (!block.failed && !block.complete && remaining == 0) attempt--;
        } catch (_) {
          // Resume at the first missing byte on the next route.
        } finally {
          block.cancelTransfer = null;
          await body?.cancel();
        }
      }
    } finally {
      if (!block.complete) block.cancel();
      if (metadataReady != null && !metadataReady.isCompleted) {
        metadataReady.complete(false);
      }
      session.transfers.remove(block);
      _pumpTelegramStitchSession(session);
    }
  }

  void _registerPlaylistSegments(List<String> segmentUrls) {
    if (segmentUrls.isEmpty) return;
    _playlistSegmentUrls = segmentUrls;
    _playlistSegmentIndexMap.clear();
    for (var i = 0; i < segmentUrls.length; i++) {
      _playlistSegmentIndexMap.putIfAbsent(segmentUrls[i], () => i);
    }
  }

  void _storePrefetchedSegment(
    String url,
    Uint8List bytes,
    String contentType,
  ) {
    if (bytes.isEmpty || bytes.length > 10 * 1024 * 1024) return;
    final existing = _prefetchedSegmentCache.remove(url);
    if (existing != null) {
      _prefetchedCacheTotalBytes -= existing.bytes.length;
    }
    while ((_prefetchedSegmentCache.length >= _maxPrefetchCacheSegments ||
            _prefetchedCacheTotalBytes + bytes.length > _maxPrefetchCacheBytes) &&
        _prefetchedSegmentCache.isNotEmpty) {
      final oldestKey = _prefetchedSegmentCache.keys.first;
      final removed = _prefetchedSegmentCache.remove(oldestKey);
      if (removed != null) {
        _prefetchedCacheTotalBytes -= removed.bytes.length;
      }
    }
    _prefetchedSegmentCache[url] = (
      bytes: bytes,
      contentType: contentType,
      timestampMs: DateTime.now().millisecondsSinceEpoch,
    );
    _prefetchedCacheTotalBytes += bytes.length;
  }

  void _scheduleLookaheadPrefetch({
    required int fromIndex,
    required int count,
    required Map<String, String> customHeaders,
    required bool forceDirect,
    required List<ProxyNode> candidateNodes,
  }) {
    if (_playlistSegmentUrls.isEmpty || fromIndex < 0) return;
    final endExclusive = min(_playlistSegmentUrls.length, fromIndex + count);
    for (var i = fromIndex; i < endExclusive; i++) {
      final segUrl = _playlistSegmentUrls[i];
      if (_prefetchedSegmentCache.containsKey(segUrl) ||
          _inFlightSegmentFetches.containsKey(segUrl) ||
          _pendingPrefetchQueue.any((item) => item.url == segUrl)) {
        continue;
      }
      if (_pendingPrefetchQueue.length >= maxConcurrentPrefetchWorkers * 2) {
        _pendingPrefetchQueue.removeFirst();
      }
      _pendingPrefetchQueue.addLast((
        url: segUrl,
        headers: Map<String, String>.from(customHeaders),
        forceDirect: forceDirect,
        candidateNodes: List<ProxyNode>.from(candidateNodes),
      ));
    }
    _pumpPrefetchWorkers();
  }

  void _pumpPrefetchWorkers() {
    while (_activePrefetchWorkers < maxConcurrentPrefetchWorkers &&
        _pendingPrefetchQueue.isNotEmpty &&
        _serverSocket != null) {
      final task = _pendingPrefetchQueue.removeFirst();
      if (_prefetchedSegmentCache.containsKey(task.url) ||
          _inFlightSegmentFetches.containsKey(task.url)) {
        continue;
      }
      _activePrefetchWorkers++;
      final generation = _prefetchGeneration;
      final future = _prefetchSingleSegment(
        url: task.url,
        customHeaders: task.headers,
        forceDirect: task.forceDirect,
        candidateNodes: task.candidateNodes,
        generation: generation,
      );
      _inFlightSegmentFetches[task.url] = future;
      unawaited(
        future.whenComplete(() {
          if (identical(_inFlightSegmentFetches[task.url], future)) {
            _inFlightSegmentFetches.remove(task.url);
          }
          if (_activePrefetchWorkers > 0) {
            _activePrefetchWorkers--;
          }
          _pumpPrefetchWorkers();
        }),
      );
    }
  }

  void _prefetchKeyAssetImmediately({
    required String url,
    required Map<String, String> customHeaders,
    required bool forceDirect,
    required List<ProxyNode> candidateNodes,
  }) {
    if (_serverSocket == null ||
        _prefetchedSegmentCache.containsKey(url) ||
        _inFlightSegmentFetches.containsKey(url)) {
      return;
    }
    final generation = _prefetchGeneration;
    final future = _prefetchSingleSegment(
      url: url,
      customHeaders: Map<String, String>.from(customHeaders),
      forceDirect: forceDirect,
      candidateNodes: List<ProxyNode>.from(candidateNodes),
      generation: generation,
      isRawAsset: true,
    );
    _inFlightSegmentFetches[url] = future;
    unawaited(
      future.whenComplete(() {
        if (identical(_inFlightSegmentFetches[url], future)) {
          _inFlightSegmentFetches.remove(url);
        }
      }),
    );
  }

  Future<({Uint8List bytes, String contentType})?> _prefetchSingleSegment({
    required String url,
    required Map<String, String> customHeaders,
    required bool forceDirect,
    required List<ProxyNode> candidateNodes,
    required int generation,
    bool isRawAsset = false,
  }) async {
    final uri = Uri.tryParse(url);
    if (uri == null || uri.host.isEmpty) return null;
    var abortedBySeek = false;
    final directAlreadyFailed = forceDirect && _isHostMarkedDirectFailed(uri);
    final routes = forceDirect
        ? (directAlreadyFailed ? <ProxyNode?>[] : <ProxyNode?>[null])
        : [...candidateNodes, null];
    for (final node in routes) {
      if (abortedBySeek || generation != _prefetchGeneration || !isRunning) {
        return null;
      }
      HttpClientRequest? request;
      StreamIterator<List<int>>? body;
      const timeout = Duration(seconds: 6);
      var cancelled = false;
      void cancel() {
        cancelled = true;
        request?.abort();
        if (body != null) unawaited(body.cancel());
      }
      void abortForSeek() {
        abortedBySeek = true;
        cancel();
      }

      _cancelPrefetches.add(cancel);
      if (!isRawAsset) {
        _inFlightSegmentCancelers[url] = abortForSeek;
      }
      try {
        final hc =
            node == null
                ? _getOrCreateDirectRelayHttpClient()
                : _getOrCreateStreamRelayHttpClient(node);
        final openedRequest = await hc
            .getUrl(uri)
            .then((req) {
              if (cancelled) {
                unawaited(req.done.then<void>((_) {}, onError: (Object _) {}));
                req.abort();
              }
              return req;
            })
            .timeout(timeout);
        if (cancelled) return null;
        request = openedRequest;
        customHeaders.forEach((name, value) {
          if (name.toLowerCase() != HttpHeaders.hostHeader) {
            openedRequest.headers.set(name, value);
          }
        });
        openedRequest.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
        final response = await openedRequest.close().timeout(timeout);
        const maxBytes = 8 * 1024 * 1024;
        if (cancelled ||
            response.statusCode != HttpStatus.ok ||
            response.contentLength > maxBytes) {
          if (node == null && response.statusCode >= 400) {
            _markHostDirectFailed(uri);
          }
          await response.listen(null, onError: (Object _) {}).cancel();
          continue;
        }
        final contentType =
            response.headers.value(HttpHeaders.contentTypeHeader) ??
            'video/mp2t';
        final builder = BytesBuilder(copy: false);
        body = StreamIterator(response.timeout(timeout));
        while (!cancelled && await body.moveNext()) {
          final chunk = body.current;
          recordDownstreamBytes(chunk.length);
          if (builder.length + chunk.length > maxBytes) return null;
          builder.add(chunk);
        }
        final rawBytes = builder.takeBytes();
        if (cancelled ||
            generation != _prefetchGeneration ||
            rawBytes.isEmpty ||
            (response.contentLength >= 0 &&
                rawBytes.length != response.contentLength)) {
          continue;
        }
        if (node == null) {
          _clearHostDirectFailed(uri);
        }
        if (isRawAsset) {
          final keyContentType =
              response.headers.value(HttpHeaders.contentTypeHeader) ??
              'application/octet-stream';
          _storePrefetchedSegment(url, rawBytes, keyContentType);
          return (bytes: rawBytes, contentType: keyContentType);
        }
        final stripped = stripDisguisedTsImageHeader(rawBytes);
        final cleanBytes = stripped.bytes;
        final cleanContentType = (stripped.strippedBytes > 0 ||
                contentType.toLowerCase().startsWith('image/') ||
                contentType.toLowerCase().startsWith('text/'))
            ? 'video/mp2t'
            : contentType;
        _storePrefetchedSegment(url, cleanBytes, cleanContentType);
        return (bytes: cleanBytes, contentType: cleanContentType);
      } catch (_) {
        if (node == null && !abortedBySeek) {
          _markHostDirectFailed(uri);
        }
        // Try the next route if the upstream failed.
      } finally {
        _cancelPrefetches.remove(cancel);
        if (identical(_inFlightSegmentCancelers[url], abortForSeek)) {
          _inFlightSegmentCancelers.remove(url);
        }
        cancel();
        await body?.cancel();
      }
    }

    if (abortedBySeek) return null;

    // Fallback prefetch via backend `/api/vod/proxy` when direct/proxy failed
    final srv = _resolveServerVodProxy?.call(uri, customHeaders);
    if (srv != null && generation == _prefetchGeneration && isRunning) {
      HttpClientRequest? request;
      StreamIterator<List<int>>? body;
      const timeout = Duration(seconds: 8);
      var cancelled = false;
      void cancel() {
        cancelled = true;
        request?.abort();
        if (body != null) unawaited(body.cancel());
      }
      void abortForSeek() {
        abortedBySeek = true;
        cancel();
      }

      _cancelPrefetches.add(cancel);
      if (!isRawAsset) {
        _inFlightSegmentCancelers[url] = abortForSeek;
      }
      try {
        final hc = _getOrCreateDirectRelayHttpClient();
        final openedRequest = await hc
            .getUrl(srv.proxyUri)
            .then((req) {
              if (cancelled) {
                unawaited(req.done.then<void>((_) {}, onError: (Object _) {}));
                req.abort();
              }
              return req;
            })
            .timeout(timeout);
        if (cancelled) return null;
        request = openedRequest;
        srv.authHeaders.forEach((name, value) {
          if (name.toLowerCase() != HttpHeaders.hostHeader &&
              value.trim().isNotEmpty) {
            openedRequest.headers.set(name, value.trim());
          }
        });
        openedRequest.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
        final response = await openedRequest.close().timeout(timeout);
        const maxBytes = 8 * 1024 * 1024;
        if (cancelled ||
            response.statusCode != HttpStatus.ok ||
            response.contentLength > maxBytes) {
          await response.listen(null, onError: (Object _) {}).cancel();
          return null;
        }
        final contentType =
            response.headers.value(HttpHeaders.contentTypeHeader) ??
            'video/mp2t';
        final builder = BytesBuilder(copy: false);
        body = StreamIterator(response.timeout(timeout));
        while (!cancelled && await body.moveNext()) {
          final chunk = body.current;
          recordDownstreamBytes(chunk.length);
          if (builder.length + chunk.length > maxBytes) return null;
          builder.add(chunk);
        }
        final rawBytes = builder.takeBytes();
        if (cancelled ||
            generation != _prefetchGeneration ||
            rawBytes.isEmpty ||
            (response.contentLength >= 0 &&
                rawBytes.length != response.contentLength)) {
          return null;
        }
        final stripped = stripDisguisedTsImageHeader(rawBytes);
        final cleanBytes = stripped.bytes;
        final cleanContentType = (stripped.strippedBytes > 0 ||
                contentType.toLowerCase().startsWith('image/') ||
                contentType.toLowerCase().startsWith('text/'))
            ? 'video/mp2t'
            : contentType;
        _storePrefetchedSegment(url, cleanBytes, cleanContentType);
        return (bytes: cleanBytes, contentType: cleanContentType);
      } catch (_) {
        return null;
      } finally {
        _cancelPrefetches.remove(cancel);
        if (identical(_inFlightSegmentCancelers[url], abortForSeek)) {
          _inFlightSegmentCancelers.remove(url);
        }
        cancel();
        await body?.cancel();
      }
    }
    return null;
  }

  String _rewriteM3u8PlaylistThroughRelay(
    String content, {
    required Uri baseUri,
    required Map<String, String> headers,
    required bool cleanAds,
    required String playlistScope,
    required bool enablePrefetch,
    bool forceDirect = false,
    List<ProxyNode> candidateNodes = const <ProxyNode>[],
    double initialStartSeconds = 0.0,
  }) {
    final uriAttrRegex = RegExp(
      r'''URI=(?:"([^"]+)"|'([^']+)')''',
      caseSensitive: false,
    );
    final extinfDurRegex = RegExp(r'^#EXTINF:\s*([0-9]+(?:\.[0-9]+)?)');
    final lines = const LineSplitter().convert(content);
    final sb = StringBuffer();
    final discoveredSegments = <String>[];
    final discoveredSegmentStartSec = <double>[];
    final discoveredKeyUrls = <String>[];
    var cumulativeSec = 0.0;
    var pendingExtinfDur = 0.0;
    final isMediaPlaylist =
        content.contains('#EXT-X-ENDLIST') || content.contains('#EXTINF');

    final preferredNodeId =
        (!forceDirect && candidateNodes.isNotEmpty) ? candidateNodes.first.id : null;
    var expectVariantPlaylist = false;
    var expectMediaSegment = false;
    for (final rawLine in lines) {
      final line = rawLine.trim();
      if (line.isEmpty) continue;
      if (line.startsWith('#')) {
        if (line.startsWith('#EXT-X-STREAM-INF')) {
          expectVariantPlaylist = true;
          expectMediaSegment = false;
        } else if (line.startsWith('#EXTINF')) {
          expectMediaSegment = true;
          expectVariantPlaylist = false;
          final durMatch = extinfDurRegex.firstMatch(line);
          pendingExtinfDur =
              durMatch != null ? (double.tryParse(durMatch.group(1)!) ?? 0.0) : 0.0;
        }
        if (uriAttrRegex.hasMatch(line)) {
          final upperLine = line.toUpperCase();
          final isKeyTag = upperLine.startsWith('#EXT-X-KEY');
          final isMapTag = upperLine.startsWith('#EXT-X-MAP');
          final isMediaRenditionTag = upperLine.startsWith('#EXT-X-MEDIA');
          final rewrittenTag = line.replaceAllMapped(uriAttrRegex, (m) {
            final rawUri = (m.group(1) ?? m.group(2) ?? '').trim();
            if (rawUri.isEmpty) return m.group(0)!;
            final abs = baseUri.resolve(rawUri).toString();
            if (isKeyTag &&
                discoveredKeyUrls.length < 3 &&
                !discoveredKeyUrls.contains(abs)) {
              discoveredKeyUrls.add(abs);
            }
            final relayed = buildStreamRelayUrl(
              targetUrl: abs,
              headers: headers,
              forceDirect: forceDirect,
              preferredNodeId: preferredNodeId,
              forceSuffix: isKeyTag
                  ? 'enc.key'
                  : (isMapTag
                      ? 'video.mp4'
                      : (isMediaRenditionTag ? 'playlist.m3u8' : null)),
            );
            return 'URI="$relayed"';
          });
          sb.writeln(rewrittenTag);
        } else {
          sb.writeln(line);
        }
      } else {
        final abs = baseUri.resolve(line).toString();
        final lowerAbs = abs.toLowerCase();
        String? forcedSuffix;
        if (expectVariantPlaylist || lowerAbs.contains('.m3u8')) {
          forcedSuffix = 'playlist.m3u8';
        } else if (expectMediaSegment || isMediaPlaylist) {
          discoveredSegments.add(abs);
          discoveredSegmentStartSec.add(cumulativeSec);
          cumulativeSec += pendingExtinfDur;
          pendingExtinfDur = 0.0;
          forcedSuffix = (lowerAbs.endsWith('.m4s') || lowerAbs.endsWith('.mp4'))
              ? 'video.mp4'
              : 'segment.ts';
        }
        expectVariantPlaylist = false;
        expectMediaSegment = false;
        final relayed = buildStreamRelayUrl(
          targetUrl: abs,
          headers: headers,
          cleanM3u8Ads: cleanAds,
          forceDirect: forceDirect,
          preferredNodeId: preferredNodeId,
          forceSuffix: forcedSuffix,
        );
        sb.writeln(relayed);
      }
    }

    if (enablePrefetch && discoveredSegments.isNotEmpty) {
      if (_playlistScope != playlistScope ||
          !listEquals(_playlistSegmentUrls, discoveredSegments)) {
        _clearPlaylistPrefetch();
      }
      _playlistScope = playlistScope;
      _registerPlaylistSegments(discoveredSegments);
      // Immediately prefetch `#EXT-X-KEY` (16-byte AES-128 key) at 0ms so `libmpv`
      // hits `_prefetchedSegmentCache` instantaneously without an extra upstream RTT!
      for (final keyUrl in discoveredKeyUrls) {
        _prefetchKeyAssetImmediately(
          url: keyUrl,
          customHeaders: headers,
          forceDirect: forceDirect,
          candidateNodes: candidateNodes,
        );
      }
      var initialFromIndex = 0;
      if (initialStartSeconds > 3.0 &&
          discoveredSegmentStartSec.length == discoveredSegments.length) {
        for (var i = 0; i < discoveredSegmentStartSec.length; i++) {
          if (discoveredSegmentStartSec[i] <= initialStartSeconds) {
            initialFromIndex = i;
          } else {
            break;
          }
        }
      }
      _initialPrefetchTimer?.cancel();
      // Defer initial segment prefetch by 50ms (direct) or 80ms (proxy):
      // - In real playback, `libmpv` requests `seg[0]` (or `seg[seek]`) within 2-5ms,
      //   which cancels this timer so `seg[0]` streams chunk-by-chunk directly to `libmpv`
      //   with 100% exclusive bandwidth (rendering the first keyframe after ~128KB instead
      //   of waiting for the entire `.ts` file to buffer in `_inFlightSegmentFetches`).
      // - When pre-warming a playlist without an immediate segment request, this timer
      //   fires and prefetches `seg[initialFromIndex..N]` in parallel.
      _initialPrefetchTimer = Timer(
        Duration(milliseconds: forceDirect ? 50 : 80),
        () {
          _initialPrefetchTimer = null;
          _scheduleLookaheadPrefetch(
            fromIndex: initialFromIndex,
            count: forceDirect ? prefetchLookaheadCount : 4,
            customHeaders: headers,
            forceDirect: forceDirect,
            candidateNodes: candidateNodes,
          );
        },
      );
    }

    return sb.toString();
  }

  Future<void> _handleClientSocket(Socket client) async {
    try {
      client.setOption(SocketOption.tcpNoDelay, true);
    } catch (_) {}

    final headerBuffer = <int>[];
    final postHeaderQueue = <Uint8List>[];
    bool headerParsed = false;
    bool tunnelReady = false;
    _UpstreamTunnel? activeUpstream;
    Completer<Uint8List?>? firstPayloadWaiter;
    StreamSubscription<Uint8List>? clientSub;

    var closed = false;
    void cleanup() {
      if (closed) return;
      closed = true;
      _clientCleanups.remove(client);
      _clientDisconnectHandlers.remove(client)?.call();
      if (firstPayloadWaiter != null && !firstPayloadWaiter!.isCompleted) {
        firstPayloadWaiter!.complete(null);
      }
      clientSub?.cancel();
      activeUpstream?.close();
      try {
        client.destroy();
      } catch (_) {}
    }

    _clientCleanups[client] = cleanup;

    // Single-subscription listener on `client` (never call `client.listen` twice!)
    clientSub = client.listen(
      (chunk) {
        if (chunk.isEmpty) return;
        recordUpstreamBytes(chunk.length);
        if (tunnelReady && activeUpstream != null) {
          try {
            activeUpstream!.send(chunk);
          } catch (_) {}
          return;
        }
        if (headerParsed) {
          final copy = Uint8List.fromList(chunk);
          if (firstPayloadWaiter != null && !firstPayloadWaiter!.isCompleted) {
            firstPayloadWaiter!.complete(copy);
          } else {
            postHeaderQueue.add(copy);
          }
          return;
        }

        headerBuffer.addAll(chunk);
        final headerEnd = _findHeaderEnd(headerBuffer);
        if (headerEnd < 0) {
          if (headerBuffer.length > 32768) cleanup();
          return;
        }

        headerParsed = true;
        final headerBytes = headerBuffer.sublist(0, headerEnd);
        final remainingBytes =
            Uint8List.fromList(headerBuffer.sublist(headerEnd));
        headerBuffer.clear();

        unawaited(
          _establishAndBridgeClient(
            client: client,
            headerBytes: headerBytes,
            remainingBytes: remainingBytes,
            postHeaderQueue: postHeaderQueue,
            waitForFirstClientPayload: () {
              if (postHeaderQueue.isNotEmpty) {
                return Future.value(postHeaderQueue.removeAt(0));
              }
              firstPayloadWaiter = Completer<Uint8List?>();
              return firstPayloadWaiter!.future.timeout(
                const Duration(milliseconds: 1500),
                onTimeout: () => null,
              );
            },
            onUpstreamReady: (upstream) {
              if (closed) {
                upstream.close();
                return;
              }
              activeUpstream = upstream;
              for (final queued in postHeaderQueue) {
                try {
                  upstream.send(queued);
                } catch (_) {}
              }
              postHeaderQueue.clear();
              tunnelReady = true;
            },
            cleanup: cleanup,
          ),
        );
      },
      onError: (_) => cleanup(),
      onDone: cleanup,
    );
  }

  Future<void> _establishAndBridgeClient({
    required Socket client,
    required List<int> headerBytes,
    required Uint8List remainingBytes,
    required List<Uint8List> postHeaderQueue,
    required Future<Uint8List?> Function() waitForFirstClientPayload,
    required void Function(_UpstreamTunnel upstream) onUpstreamReady,
    required void Function() cleanup,
  }) async {
    final headerText = latin1.decode(headerBytes, allowInvalid: true);
    final lines = headerText.split('\r\n');
    if (lines.isEmpty) {
      cleanup();
      return;
    }

    final firstLineParts = lines.first.split(' ');
    if (firstLineParts.length < 2) {
      cleanup();
      return;
    }
    final method = firstLineParts[0].toUpperCase();
    final targetStr = firstLineParts[1];

    // Check if this is a local HLS / media stream relay request (`/__m3u8_proxy__/...`)
    // or a root-relative path sent directly to our local relay listener (`127.0.0.1:<port>/...`)
    if (method != 'CONNECT' &&
        (targetStr.contains('/__m3u8_proxy__/') ||
            (targetStr.startsWith('/') && _lastPlaylistBaseUri != null))) {
      await _handleStreamRelayRequest(
        client: client,
        targetStr: targetStr,
        rawHttpHeaderLines: lines,
        cleanup: cleanup,
      );
      return;
    }

    String targetHost = '';
    int targetPort = 80;
    final isConnect = method == 'CONNECT';

    if (isConnect) {
      final hp = ProxySubscriptionParser._splitHostPort(targetStr);
      targetHost = hp.host;
      targetPort = hp.port > 0 ? hp.port : 443;
    } else {
      final uri = Uri.tryParse(targetStr);
      if (uri != null && uri.host.isNotEmpty) {
        targetHost = uri.host;
        targetPort = uri.hasPort
            ? uri.port
            : (uri.scheme == 'https' ? 443 : 80);
      } else {
        for (final l in lines.skip(1)) {
          if (l.toLowerCase().startsWith('host:')) {
            final hp = ProxySubscriptionParser._splitHostPort(
              l.substring(5).trim(),
            );
            targetHost = hp.host;
            targetPort = hp.port > 0 ? hp.port : 80;
            break;
          }
        }
      }
    }

    if (targetHost.isEmpty) {
      cleanup();
      return;
    }

    try {
      Uint8List initialClientPayload = remainingBytes;
      if (isConnect) {
        // Immediately acknowledge CONNECT so libmpv / HttpClient sends its TLS ClientHello
        client.add(
          latin1.encode('HTTP/1.1 200 Connection Established\r\n\r\n'),
        );
        if (initialClientPayload.isEmpty) {
          final awaited = await waitForFirstClientPayload();
          if (awaited != null && awaited.isNotEmpty) {
            initialClientPayload = awaited;
          }
        }
      }

      final primaryNode = _resolveDefaultNode();
      _UpstreamTunnel? verifiedTunnel;
      Uint8List? firstUpstreamChunk;

      // Helper to open a proxy node tunnel AND verify that the first response byte arrives
      Future<({_UpstreamTunnel tunnel, Uint8List firstChunk})?>
          tryNodeWithFirstByteVerification(ProxyNode node) async {
        final sw = Stopwatch()..start();
        _UpstreamTunnel? candidate;
        try {
          candidate = await _openUpstreamTunnel(
            node: node,
            targetHost: targetHost,
            targetPort: targetPort,
            isConnect: isConnect,
            rawHttpHeaderLines: lines,
            initialBodyBytes: initialClientPayload,
            timeout: const Duration(milliseconds: 6500),
          );
          if (candidate == null) {
            _onNodeFeedback?.call(node.id, success: false);
            return null;
          }

          // Wait for first response chunk from upstream to prove the tunnel is alive
          final firstChunkCompleter = Completer<Uint8List?>();
          final extraChunks = <Uint8List>[];
          final forwardController = StreamController<Uint8List>();

          candidate.stream.listen(
            (chunk) {
              if (chunk.isEmpty) return;
              if (!firstChunkCompleter.isCompleted) {
                firstChunkCompleter.complete(chunk);
              } else if (!forwardController.isClosed) {
                forwardController.add(chunk);
              }
            },
            onDone: () {
              if (!firstChunkCompleter.isCompleted) {
                firstChunkCompleter.complete(null);
              }
              if (!forwardController.isClosed) {
                forwardController.close();
              }
            },
            onError: (Object e) {
              if (!firstChunkCompleter.isCompleted) {
                firstChunkCompleter.complete(null);
              }
              if (!forwardController.isClosed) {
                forwardController.close();
              }
            },
          );

          final firstChunk = await firstChunkCompleter.future.timeout(
            const Duration(milliseconds: 6500),
            onTimeout: () => null,
          );

          if (firstChunk == null || firstChunk.isEmpty) {
            candidate.close();
            await forwardController.close();
            _onNodeFeedback?.call(node.id, success: false);
            return null;
          }

          // Reject Trojan decoy HTTP 400 responses when client sent a TLS ClientHello (0x16 0x03)
          final isTlsClientHello = isConnect &&
              initialClientPayload.length >= 3 &&
              initialClientPayload[0] == 0x16 &&
              initialClientPayload[1] == 0x03;
          if (isTlsClientHello &&
              firstChunk[0] != 0x16 &&
              firstChunk[0] != 0x14 &&
              firstChunk[0] != 0x15) {
            candidate.close();
            await forwardController.close();
            _onNodeFeedback?.call(node.id, success: false);
            return null;
          }

          sw.stop();
          _onNodeFeedback?.call(
            node.id,
            success: true,
            rttMs: sw.elapsedMilliseconds,
          );

          for (final extra in extraChunks) {
            forwardController.add(extra);
          }
          final wrapped = _UpstreamTunnel(
            send: candidate.send,
            stream: forwardController.stream,
            close: () {
              candidate?.close();
              if (!forwardController.isClosed) {
                forwardController.close();
              }
            },
          );
          return (tunnel: wrapped, firstChunk: firstChunk);
        } catch (_) {
          candidate?.close();
          _onNodeFeedback?.call(node.id, success: false);
          return null;
        }
      }

      if (primaryNode != null) {
        final res = await tryNodeWithFirstByteVerification(primaryNode);
        if (res != null) {
          verifiedTunnel = res.tunnel;
          firstUpstreamChunk = res.firstChunk;
        } else {
          final fallbacks = _resolveFallbackNodes?.call() ?? const <ProxyNode>[];
          for (final backupNode in fallbacks) {
            if (backupNode.id != primaryNode.id && !backupNode.isTimeout) {
              final backupRes =
                  await tryNodeWithFirstByteVerification(backupNode);
              if (backupRes != null) {
                verifiedTunnel = backupRes.tunnel;
                firstUpstreamChunk = backupRes.firstChunk;
                break;
              }
            }
          }
        }
      }

      // If proxy node(s) failed or timed out, replay onto direct connection as last resort
      if (verifiedTunnel == null) {
        verifiedTunnel = await _openDirectFallbackTunnel(
          targetHost: targetHost,
          targetPort: targetPort,
          isConnect: isConnect,
          rawHttpHeaderLines: lines,
          initialBodyBytes: initialClientPayload,
        );
        if (verifiedTunnel == null) {
          cleanup();
          return;
        }
        if (isConnect && initialClientPayload.isNotEmpty) {
          verifiedTunnel.send(initialClientPayload);
        }
      }

      onUpstreamReady(verifiedTunnel);
      if (firstUpstreamChunk != null && firstUpstreamChunk.isNotEmpty) {
        recordDownstreamBytes(firstUpstreamChunk.length);
        client.add(firstUpstreamChunk);
      }

      verifiedTunnel.stream.listen(
        (data) {
          try {
            recordDownstreamBytes(data.length);
            client.add(data);
          } catch (_) {}
        },
        onDone: cleanup,
        onError: (_) => cleanup(),
      );
    } catch (_) {
      cleanup();
    }
  }

  static _UpstreamTunnel _wrapRawSocketBuffered(
    Socket socket, {
    List<int>? initialUnreadBytes,
    int? handshakeRttMs,
  }) {
    final controller = StreamController<Uint8List>();
    if (initialUnreadBytes != null && initialUnreadBytes.isNotEmpty) {
      controller.add(Uint8List.fromList(initialUnreadBytes));
    }
    socket.listen(
      (chunk) {
        if (!controller.isClosed && chunk.isNotEmpty) {
          controller.add(chunk);
        }
      },
      onDone: () {
        if (!controller.isClosed) controller.close();
      },
      onError: (_) {
        if (!controller.isClosed) controller.close();
      },
    );
    return _UpstreamTunnel(
      send: (d) => socket.add(d),
      stream: controller.stream,
      handshakeRttMs: handshakeRttMs,
      close: () {
        try {
          socket.destroy();
        } catch (_) {}
        if (!controller.isClosed) controller.close();
      },
    );
  }

  static int _findHeaderEnd(List<int> buf) {
    for (var i = 0; i <= buf.length - 4; i++) {
      if (buf[i] == 13 &&
          buf[i + 1] == 10 &&
          buf[i + 2] == 13 &&
          buf[i + 3] == 10) {
        return i + 4;
      }
    }
    return -1;
  }

  Future<_UpstreamTunnel?> _openDirectFallbackTunnel({
    required String targetHost,
    required int targetPort,
    required bool isConnect,
    required List<String> rawHttpHeaderLines,
    required List<int> initialBodyBytes,
  }) async {
    try {
      final directSocket = await Socket.connect(
        targetHost,
        targetPort,
        timeout: const Duration(milliseconds: 2800),
      );
      try {
        directSocket.setOption(SocketOption.tcpNoDelay, true);
      } catch (_) {}
      final tunnel = _wrapRawSocketBuffered(directSocket);
      if (!isConnect) {
        final rewrittenHeader =
            _rewriteOriginFormHttpRequest(rawHttpHeaderLines);
        directSocket.add(latin1.encode(rewrittenHeader));
        if (initialBodyBytes.isNotEmpty) {
          directSocket.add(initialBodyBytes);
        }
      }
      return tunnel;
    } catch (_) {
      return null;
    }
  }

  static final Map<String, ({String ip, int expiresAtMs})> _realEntryIpCache =
      {};
  static final Map<String, Future<String>> _inFlightDnsLookups = {};

  /// Returns true if [ip] belongs to a TUN / router Fake-IP range (`198.18.0.0/15`,
  /// `198.20.0.0/14` / `198.21.x.x`, `240.0.0.0/4`) or invalid loopback/zero address.
  static bool isFakeOrBogusIp(String ip) {
    final trimmed = ip.trim();
    if (trimmed.isEmpty) return true;
    return trimmed.startsWith('198.18.') ||
        trimmed.startsWith('198.19.') ||
        trimmed.startsWith('198.20.') ||
        trimmed.startsWith('198.21.') ||
        trimmed.startsWith('240.') ||
        trimmed == '0.0.0.0' ||
        trimmed == '255.255.255.255';
  }

  /// Resolves a proxy server domain name to its real public IP address:
  /// 1. Tries fast system DNS (`<15ms`) first and validates it is not a Fake-IP
  ///    (`198.18.x.x` / `198.21.x.x` / `240.x.x.x` / `127.x.x.x`).
  /// 2. If system DNS fails or returns a Fake-IP, races Alibaba DoH (`223.5.5.5`),
  ///    DNSPod (`119.29.29.29`), and Cloudflare DoH (`1.1.1.1`) concurrently.
  static Future<String> resolveRealEntryIp(
    String host, {
    Duration timeout = const Duration(milliseconds: 2200),
  }) async {
    final clean = host.trim();
    if (clean.isEmpty) return clean;
    if (clean == 'localhost') return '127.0.0.1';
    final unbracketed = (clean.startsWith('[') && clean.endsWith(']'))
        ? clean.substring(1, clean.length - 1)
        : clean;
    if (InternetAddress.tryParse(unbracketed) != null) {
      return unbracketed;
    }

    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final cached = _realEntryIpCache[clean];
    if (cached != null && nowMs < cached.expiresAtMs && cached.ip.isNotEmpty) {
      return cached.ip;
    }

    final inflight = _inFlightDnsLookups[clean];
    if (inflight != null) {
      return inflight;
    }

    final future = _doResolveRealEntryIp(clean, timeout: timeout);
    _inFlightDnsLookups[clean] = future;
    try {
      return await future;
    } finally {
      _inFlightDnsLookups.remove(clean);
    }
  }

  static Future<String> _doResolveRealEntryIp(
    String host, {
    required Duration timeout,
  }) async {
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final sysTimeout = Duration(
      milliseconds: min(timeout.inMilliseconds, 1400),
    );

    // 1. Fast path: System DNS (<15ms on normal networks).
    //    If a local TUN/router Fake-IP is active, lookup immediately returns
    //    198.18.x.x / 198.19.x.x, which is rejected below so we fall through to DoH!
    String? ipv6Fallback;
    try {
      final addrs = await InternetAddress.lookup(host).timeout(sysTimeout);
      for (final a in addrs) {
        if (a.type == InternetAddressType.IPv4 &&
            !isFakeOrBogusIp(a.address) &&
            !a.address.startsWith('127.')) {
          _realEntryIpCache[host] = (
            ip: a.address,
            expiresAtMs: nowMs + 10 * 60 * 1000,
          );
          return a.address;
        }
        if (ipv6Fallback == null &&
            a.type == InternetAddressType.IPv6 &&
            !a.isLoopback &&
            !a.isLinkLocal) {
          ipv6Fallback = a.address;
        }
      }
    } catch (_) {}

    // 2. Concurrent DoH / HTTP-DNS race (bypasses Fake-IP / poisoned ISP DNS)
    final hc = HttpClient()
      ..connectionTimeout = timeout
      ..findProxy = ((_) => 'DIRECT')
      ..badCertificateCallback = (cert, h, p) => true;

    try {
      final winner = Completer<String>();

      Future<void> queryJsonDoh(String url, Map<String, String> headers) async {
        try {
          final req = await hc.getUrl(Uri.parse(url)).timeout(timeout);
          headers.forEach(req.headers.set);
          final resp = await req.close().timeout(timeout);
          if (resp.statusCode == 200) {
            final body = await resp.transform(utf8.decoder).join();
            final decoded = jsonDecode(body);
            if (decoded is Map && decoded['Answer'] is List) {
              for (final ans in decoded['Answer'] as List) {
                if (ans is Map && (ans['type'] == 1 || ans['type'] == 28)) {
                  final candidate = (ans['data'] ?? '').toString().trim();
                  if (InternetAddress.tryParse(candidate) != null &&
                      !isFakeOrBogusIp(candidate) &&
                      !candidate.startsWith('127.')) {
                    if (!winner.isCompleted) winner.complete(candidate);
                    return;
                  }
                }
              }
            }
          }
        } catch (_) {}
      }

      Future<void> queryDnspod() async {
        try {
          final uri = Uri.parse(
            'http://119.29.29.29/d?dn=${Uri.encodeQueryComponent(host)}',
          );
          final req = await hc.getUrl(uri).timeout(timeout);
          final resp = await req.close().timeout(timeout);
          if (resp.statusCode == 200) {
            final body = (await resp.transform(utf8.decoder).join()).trim();
            for (final part in body.split(RegExp(r'[;,]'))) {
              final candidate = part.trim();
              if (InternetAddress.tryParse(candidate) != null &&
                  !isFakeOrBogusIp(candidate) &&
                  !candidate.startsWith('127.')) {
                if (!winner.isCompleted) winner.complete(candidate);
                return;
              }
            }
          }
        } catch (_) {}
      }

      final encHost = Uri.encodeQueryComponent(host);
      final tasks = <Future<void>>[
        queryJsonDoh(
          'https://223.5.5.5/resolve?name=$encHost&type=A',
          const {'Accept': 'application/dns-json'},
        ),
        queryDnspod(),
        queryJsonDoh(
          'https://1.1.1.1/dns-query?name=$encHost&type=A',
          const {'Accept': 'application/dns-json'},
        ),
      ];
      unawaited(
        Future.wait(tasks).whenComplete(() {
          if (!winner.isCompleted) winner.complete('');
        }),
      );

      final resolved = await winner.future.timeout(timeout, onTimeout: () => '');
      if (resolved.isNotEmpty) {
        _realEntryIpCache[host] = (
          ip: resolved,
          expiresAtMs: nowMs + 25 * 60 * 1000,
        );
        return resolved;
      }
    } finally {
      hc.close(force: true);
    }

    if (ipv6Fallback != null && ipv6Fallback.isNotEmpty) {
      _realEntryIpCache[host] = (
        ip: ipv6Fallback,
        expiresAtMs: nowMs + 10 * 60 * 1000,
      );
      return ipv6Fallback;
    }

    return host;
  }

  static ModernProxyNodeConfig _toModernConfig(
    ProxyNode node,
    String connectHost,
  ) {
    return ModernProxyNodeConfig(
      id: node.id,
      protocol: node.protocol,
      server: node.server,
      connectHost: connectHost,
      port: node.port,
      portHopping: node.portHopping,
      username: node.username,
      password: node.password,
      cipher: node.cipher,
      sni: node.sni,
      skipCertVerify: node.skipCertVerify,
      network: node.network,
      wsPath: node.wsPath,
      wsHost: node.wsHost,
      tls: node.tls,
      obfs: node.obfs,
      obfsPassword: node.obfsPassword,
      alpn: node.alpn,
      publicKey: node.publicKey,
      shortId: node.shortId,
      flow: node.flow,
      grpcServiceName: node.grpcServiceName,
      alterId: node.alterId,
    );
  }

  static List<int> _buildInitialTunnelPayload({
    required bool isConnect,
    required List<String> rawHttpHeaderLines,
    required List<int> initialBodyBytes,
  }) {
    if (isConnect) return initialBodyBytes;
    final rewritten = _rewriteOriginFormHttpRequest(rawHttpHeaderLines);
    final hdrBytes = latin1.encode(rewritten);
    if (initialBodyBytes.isEmpty) return hdrBytes;
    return <int>[...hdrBytes, ...initialBodyBytes];
  }

  static Future<_UpstreamTunnel?> _openUpstreamTunnel({
    required ProxyNode node,
    required String targetHost,
    required int targetPort,
    required bool isConnect,
    required List<String> rawHttpHeaderLines,
    required List<int> initialBodyBytes,
    Duration timeout = const Duration(milliseconds: 5500),
  }) async {
    if (!node.isSupportedByClientTunnel) return null;
    final proto = node.protocol.toLowerCase().trim();
    final net = node.network.toLowerCase().trim();

    if (proto == 'hysteria2' || proto == 'hy2') {
      final connectHost = await resolveRealEntryIp(node.server, timeout: timeout);
      final modern = await ModernProxyProtocols.connectHysteria2(
        config: _toModernConfig(node, connectHost),
        targetHost: targetHost,
        targetPort: targetPort,
        initialPayload: _buildInitialTunnelPayload(
          isConnect: isConnect,
          rawHttpHeaderLines: rawHttpHeaderLines,
          initialBodyBytes: initialBodyBytes,
        ),
        timeout: timeout,
      );
      return modern == null ? null : _UpstreamTunnel.fromModern(modern);
    }

    if (proto == 'tuic') {
      final connectHost = await resolveRealEntryIp(node.server, timeout: timeout);
      final modern = await ModernProxyProtocols.connectTuicV5(
        config: _toModernConfig(node, connectHost),
        targetHost: targetHost,
        targetPort: targetPort,
        initialPayload: _buildInitialTunnelPayload(
          isConnect: isConnect,
          rawHttpHeaderLines: rawHttpHeaderLines,
          initialBodyBytes: initialBodyBytes,
        ),
        timeout: timeout,
      );
      return modern == null ? null : _UpstreamTunnel.fromModern(modern);
    }

    if (proto == 'vmess') {
      final connectHost = await resolveRealEntryIp(node.server, timeout: timeout);
      final modern = await ModernProxyProtocols.connectVmess(
        config: _toModernConfig(node, connectHost),
        targetHost: targetHost,
        targetPort: targetPort,
        initialPayload: _buildInitialTunnelPayload(
          isConnect: isConnect,
          rawHttpHeaderLines: rawHttpHeaderLines,
          initialBodyBytes: initialBodyBytes,
        ),
        timeout: timeout,
      );
      return modern == null ? null : _UpstreamTunnel.fromModern(modern);
    }

    if (proto == 'anytls') {
      final connectHost = await resolveRealEntryIp(node.server, timeout: timeout);
      final modern = await ModernProxyProtocols.connectAnyTls(
        config: _toModernConfig(node, connectHost),
        targetHost: targetHost,
        targetPort: targetPort,
        initialPayload: _buildInitialTunnelPayload(
          isConnect: isConnect,
          rawHttpHeaderLines: rawHttpHeaderLines,
          initialBodyBytes: initialBodyBytes,
        ),
        timeout: timeout,
      );
      return modern == null ? null : _UpstreamTunnel.fromModern(modern);
    }

    if (proto == 'trojan') {
      return _connectTrojanUpstream(
        node: node,
        targetHost: targetHost,
        targetPort: targetPort,
        isConnect: isConnect,
        rawHttpHeaderLines: rawHttpHeaderLines,
        initialBodyBytes: initialBodyBytes,
        timeout: timeout,
      );
    }

    if (proto == 'vless') {
      if (node.publicKey.trim().isNotEmpty ||
          node.flow.trim().isNotEmpty ||
          net == 'grpc' ||
          net == 'gun') {
        final connectHost =
            await resolveRealEntryIp(node.server, timeout: timeout);
        final modern = await ModernProxyProtocols.connectVlessAdvanced(
          config: _toModernConfig(node, connectHost),
          targetHost: targetHost,
          targetPort: targetPort,
          initialPayload: _buildInitialTunnelPayload(
            isConnect: isConnect,
            rawHttpHeaderLines: rawHttpHeaderLines,
            initialBodyBytes: initialBodyBytes,
          ),
          timeout: timeout,
        );
        return modern == null ? null : _UpstreamTunnel.fromModern(modern);
      }
      return _connectVlessUpstream(
        node: node,
        targetHost: targetHost,
        targetPort: targetPort,
        isConnect: isConnect,
        rawHttpHeaderLines: rawHttpHeaderLines,
        initialBodyBytes: initialBodyBytes,
        timeout: timeout,
      );
    }

    if (proto == 'ss' || proto == 'shadowsocks') {
      if (!_resolveSsCipherSpec(node.cipher).supported ||
          node.obfs.trim().isNotEmpty ||
          net == 'ws') {
        final connectHost =
            await resolveRealEntryIp(node.server, timeout: timeout);
        final modern =
            await ModernProxyProtocols.connectShadowsocks2022OrStream(
          config: _toModernConfig(node, connectHost),
          targetHost: targetHost,
          targetPort: targetPort,
          initialPayload: _buildInitialTunnelPayload(
            isConnect: isConnect,
            rawHttpHeaderLines: rawHttpHeaderLines,
            initialBodyBytes: initialBodyBytes,
          ),
          timeout: timeout,
        );
        return modern == null ? null : _UpstreamTunnel.fromModern(modern);
      }
      return _connectShadowsocksUpstream(
        node: node,
        targetHost: targetHost,
        targetPort: targetPort,
        isConnect: isConnect,
        rawHttpHeaderLines: rawHttpHeaderLines,
        initialBodyBytes: initialBodyBytes,
        timeout: timeout,
      );
    }

    if (proto == 'socks5' || proto == 'socks') {
      return _connectSocks5Upstream(
        node: node,
        targetHost: targetHost,
        targetPort: targetPort,
        isConnect: isConnect,
        rawHttpHeaderLines: rawHttpHeaderLines,
        initialBodyBytes: initialBodyBytes,
        timeout: timeout,
      );
    }
    if (proto == 'http' || proto == 'https') {
      return _connectHttpProxyUpstream(
        node: node,
        targetHost: targetHost,
        targetPort: targetPort,
        isConnect: isConnect,
        rawHttpHeaderLines: rawHttpHeaderLines,
        initialBodyBytes: initialBodyBytes,
        timeout: timeout,
      );
    }
    return null;
  }

  static Future<_UpstreamTunnel?> _connectHttpProxyUpstream({
    required ProxyNode node,
    required String targetHost,
    required int targetPort,
    required bool isConnect,
    required List<String> rawHttpHeaderLines,
    required List<int> initialBodyBytes,
    required Duration timeout,
  }) async {
    final connectHost = await resolveRealEntryIp(node.server, timeout: timeout);
    final hsSw = Stopwatch()..start();
    final rawSocket = await Socket.connect(
      connectHost,
      node.port,
      timeout: timeout,
    );
    hsSw.stop();
    try {
      rawSocket.setOption(SocketOption.tcpNoDelay, true);
    } catch (_) {}

    final Socket socket;
    if (node.protocol.toLowerCase() == 'https' || node.tls) {
      final sni = node.sni.isNotEmpty ? node.sni : node.server;
      socket = await SecureSocket.secure(
        rawSocket,
        host: sni,
        onBadCertificate: (_) => true,
      ).timeout(timeout);
    } else {
      socket = rawSocket;
    }

    String? authHeader;
    if (node.username.isNotEmpty || node.password.isNotEmpty) {
      final creds =
          base64Encode(utf8.encode('${node.username}:${node.password}'));
      authHeader = 'Proxy-Authorization: Basic $creds';
    }

    if (isConnect) {
      final connectReq = StringBuffer()
        ..write('CONNECT $targetHost:$targetPort HTTP/1.1\r\n')
        ..write('Host: $targetHost:$targetPort\r\n');
      if (authHeader != null) connectReq.write('$authHeader\r\n');
      connectReq.write('\r\n');
      socket.add(latin1.encode(connectReq.toString()));

      final respBuf = <int>[];
      final completer = Completer<bool>();
      final outController = StreamController<Uint8List>();
      var handshakeDone = false;

      socket.listen(
        (chunk) {
          if (handshakeDone) {
            if (!outController.isClosed && chunk.isNotEmpty) {
              outController.add(chunk);
            }
            return;
          }
          respBuf.addAll(chunk);
          final end = _findHeaderEnd(respBuf);
          if (end >= 0) {
            handshakeDone = true;
            final statusLine =
                latin1.decode(respBuf.sublist(0, end), allowInvalid: true).split('\r\n').first;
            final ok = statusLine.contains(' 200 ');
            if (ok && respBuf.length > end) {
              outController.add(Uint8List.fromList(respBuf.sublist(end)));
            }
            if (!completer.isCompleted) {
              completer.complete(ok);
            }
          }
        },
        onError: (_) {
          if (!completer.isCompleted) completer.complete(false);
          if (!outController.isClosed) outController.close();
        },
        onDone: () {
          if (!completer.isCompleted) completer.complete(false);
          if (!outController.isClosed) outController.close();
        },
      );
      final ok = await completer.future.timeout(
        timeout,
        onTimeout: () => false,
      );
      if (!ok) {
        socket.destroy();
        if (!outController.isClosed) await outController.close();
        return null;
      }
      if (initialBodyBytes.isNotEmpty) {
        socket.add(initialBodyBytes);
      }
      return _UpstreamTunnel(
        handshakeRttMs: hsSw.elapsedMilliseconds.clamp(1, 9999),
        send: (d) => socket.add(d),
        stream: outController.stream,
        close: () {
          try {
            socket.destroy();
          } catch (_) {}
          if (!outController.isClosed) outController.close();
        },
      );
    } else {
      final tunnel = _wrapRawSocketBuffered(
        socket,
        handshakeRttMs: hsSw.elapsedMilliseconds.clamp(1, 9999),
      );
      final sb = StringBuffer();
      for (var i = 0; i < rawHttpHeaderLines.length; i++) {
        final l = rawHttpHeaderLines[i];
        if (l.isEmpty) continue;
        sb.write('$l\r\n');
        if (i == 0 && authHeader != null) {
          sb.write('$authHeader\r\n');
        }
      }
      sb.write('\r\n');
      socket.add(latin1.encode(sb.toString()));
      if (initialBodyBytes.isNotEmpty) {
        socket.add(initialBodyBytes);
      }
      return tunnel;
    }
  }

  static Future<_UpstreamTunnel?> _connectSocks5Upstream({
    required ProxyNode node,
    required String targetHost,
    required int targetPort,
    required bool isConnect,
    required List<String> rawHttpHeaderLines,
    required List<int> initialBodyBytes,
    required Duration timeout,
  }) async {
    final connectHost = await resolveRealEntryIp(node.server, timeout: timeout);
    final hsSw = Stopwatch()..start();
    final rawSocket = await Socket.connect(
      connectHost,
      node.port,
      timeout: timeout,
    );
    hsSw.stop();
    try {
      rawSocket.setOption(SocketOption.tcpNoDelay, true);
    } catch (_) {}

    final rxBuffer = <int>[];
    final outController = StreamController<Uint8List>();
    var handshakeFinished = false;
    Completer<void>? waiter;

    rawSocket.listen(
      (chunk) {
        if (handshakeFinished) {
          if (!outController.isClosed && chunk.isNotEmpty) {
            outController.add(chunk);
          }
          return;
        }
        rxBuffer.addAll(chunk);
        if (waiter != null && !waiter!.isCompleted) {
          waiter!.complete();
        }
      },
      onDone: () {
        if (waiter != null && !waiter!.isCompleted) {
          waiter!.completeError(StateError('EOF'));
        }
        if (!outController.isClosed) outController.close();
      },
      onError: (Object e) {
        if (waiter != null && !waiter!.isCompleted) {
          waiter!.completeError(e);
        }
        if (!outController.isClosed) outController.close();
      },
    );

    Future<Uint8List> readExactBytes(int count) async {
      while (rxBuffer.length < count) {
        waiter = Completer<void>();
        await waiter!.future.timeout(timeout);
      }
      final res = Uint8List.fromList(rxBuffer.sublist(0, count));
      rxBuffer.removeRange(0, count);
      return res;
    }

    final hasAuth = node.username.isNotEmpty || node.password.isNotEmpty;
    rawSocket.add(
      hasAuth ? const [0x05, 0x02, 0x00, 0x02] : const [0x05, 0x01, 0x00],
    );
    final greetingResp = await readExactBytes(2);
    if (greetingResp[0] != 0x05) {
      rawSocket.destroy();
      return null;
    }
    if (greetingResp[1] == 0x02) {
      final uBytes = utf8.encode(node.username);
      final pBytes = utf8.encode(node.password);
      rawSocket.add([0x01, uBytes.length, ...uBytes, pBytes.length, ...pBytes]);
      final authResp = await readExactBytes(2);
      if (authResp[1] != 0x00) {
        rawSocket.destroy();
        return null;
      }
    } else if (greetingResp[1] != 0x00) {
      rawSocket.destroy();
      return null;
    }

    final hostBytes = utf8.encode(targetHost);
    final req = <int>[
      0x05,
      0x01, // CONNECT
      0x00,
      0x03, // Domain name
      hostBytes.length,
      ...hostBytes,
      (targetPort >> 8) & 0xff,
      targetPort & 0xff,
    ];
    rawSocket.add(req);
    final connResp = await readExactBytes(4);
    if (connResp[1] != 0x00) {
      rawSocket.destroy();
      return null;
    }
    final atyp = connResp[3];
    if (atyp == 0x01) {
      await readExactBytes(6); // 4B IPv4 + 2B port
    } else if (atyp == 0x04) {
      await readExactBytes(18); // 16B IPv6 + 2B port
    } else if (atyp == 0x03) {
      final lenByte = await readExactBytes(1);
      await readExactBytes(lenByte[0] + 2);
    }

    handshakeFinished = true;
    if (rxBuffer.isNotEmpty) {
      outController.add(Uint8List.fromList(rxBuffer));
      rxBuffer.clear();
    }

    if (!isConnect) {
      final rewritten = _rewriteOriginFormHttpRequest(rawHttpHeaderLines);
      rawSocket.add(latin1.encode(rewritten));
    }
    if (initialBodyBytes.isNotEmpty) {
      rawSocket.add(initialBodyBytes);
    }
    return _UpstreamTunnel(
      handshakeRttMs: hsSw.elapsedMilliseconds.clamp(1, 9999),
      send: (d) => rawSocket.add(d),
      stream: outController.stream,
      close: () {
        try {
          rawSocket.destroy();
        } catch (_) {}
        if (!outController.isClosed) outController.close();
      },
    );
  }

  static Future<_UpstreamTunnel?> _connectTrojanUpstream({
    required ProxyNode node,
    required String targetHost,
    required int targetPort,
    required bool isConnect,
    required List<String> rawHttpHeaderLines,
    required List<int> initialBodyBytes,
    required Duration timeout,
  }) async {
    final sni = node.sni.isNotEmpty
        ? node.sni
        : (node.wsHost.isNotEmpty ? node.wsHost : node.server);

    final hashHex = _Sha224.hexDigest(node.password);
    final hostBytes = utf8.encode(targetHost);
    final trojanHeader = <int>[
      ...latin1.encode(hashHex),
      0x0d,
      0x0a,
      0x01, // CONNECT command
      0x03, // Domain ATYP
      hostBytes.length,
      ...hostBytes,
      (targetPort >> 8) & 0xff,
      targetPort & 0xff,
      0x0d,
      0x0a,
    ];

    if (!isConnect) {
      final rewritten = _rewriteOriginFormHttpRequest(rawHttpHeaderLines);
      trojanHeader.addAll(latin1.encode(rewritten));
    }
    if (initialBodyBytes.isNotEmpty) {
      trojanHeader.addAll(initialBodyBytes);
    }

    final connectHost = await resolveRealEntryIp(node.server, timeout: timeout);
    final net = node.network.toLowerCase().trim();

    if (net == 'grpc' || net == 'gun') {
      final modern = await ModernProxyProtocols.openStreamTransport(
        _toModernConfig(node, connectHost),
        timeout,
      );
      if (modern == null) return null;
      modern.send(Uint8List.fromList(trojanHeader));
      return _UpstreamTunnel.fromModern(modern);
    }

    if (net == 'ws') {
      final hsSw = Stopwatch()..start();
      final hc = HttpClient()
        ..connectionTimeout = timeout
        ..badCertificateCallback = (cert, host, port) => true;
      hc.connectionFactory = (Uri uri, String? proxyHost, int? proxyPort) async {
        final raw = await Socket.connect(
          connectHost,
          node.port,
          timeout: timeout,
        );
        try {
          raw.setOption(SocketOption.tcpNoDelay, true);
        } catch (_) {}
        if (node.tls || uri.scheme == 'wss') {
          final tls = await SecureSocket.secure(
            raw,
            host: sni,
            onBadCertificate: (_) => true,
          ).timeout(timeout);
          return ConnectionTask.fromSocket(Future.value(tls), () {});
        }
        return ConnectionTask.fromSocket(Future.value(raw), () {});
      };

      final wsScheme = node.tls ? 'wss' : 'ws';
      final wsHostHeader = node.wsHost.isNotEmpty ? node.wsHost : sni;
      final normalizedPath = node.wsPath.isEmpty
          ? '/'
          : (node.wsPath.startsWith('/') ? node.wsPath : '/${node.wsPath}');
      final wsUrl = '$wsScheme://$wsHostHeader:${node.port}$normalizedPath';

      final ws = await WebSocket.connect(
        wsUrl,
        headers: {'Host': wsHostHeader},
        customClient: hc,
      ).timeout(timeout);
      hsSw.stop();

      ws.add(Uint8List.fromList(trojanHeader));
      final outController = StreamController<Uint8List>();
      ws.listen(
        (dynamic msg) {
          final List<int> bytes = msg is List<int>
              ? msg
              : (msg is String ? latin1.encode(msg) : const <int>[]);
          if (bytes.isNotEmpty && !outController.isClosed) {
            outController.add(Uint8List.fromList(bytes));
          }
        },
        onDone: () {
          if (!outController.isClosed) outController.close();
          hc.close(force: true);
        },
        onError: (_) {
          if (!outController.isClosed) outController.close();
          hc.close(force: true);
        },
      );

      return _UpstreamTunnel(
        handshakeRttMs: hsSw.elapsedMilliseconds.clamp(1, 9999),
        send: (d) {
          if (d.isEmpty) return;
          try {
            ws.add(Uint8List.fromList(d));
          } catch (_) {}
        },
        stream: outController.stream,
        close: () {
          try {
            ws.close();
          } catch (_) {}
          hc.close(force: true);
          if (!outController.isClosed) outController.close();
        },
      );
    }

    final hsSw = Stopwatch()..start();
    final rawSocket = await Socket.connect(
      connectHost,
      node.port,
      timeout: timeout,
    );
    hsSw.stop();
    try {
      rawSocket.setOption(SocketOption.tcpNoDelay, true);
    } catch (_) {}

    final tlsSocket = await SecureSocket.secure(
      rawSocket,
      host: sni,
      onBadCertificate: (_) => true,
    ).timeout(timeout);
    final tunnel = _wrapRawSocketBuffered(
      tlsSocket,
      handshakeRttMs: hsSw.elapsedMilliseconds.clamp(1, 9999),
    );
    tlsSocket.add(trojanHeader);
    return tunnel;
  }

  static Uint8List? _parseUuidBytes(String uuid) {
    final hex = uuid.replaceAll('-', '').trim();
    if (hex.length != 32) return null;
    final out = Uint8List(16);
    for (var i = 0; i < 16; i++) {
      final byteVal = int.tryParse(hex.substring(i * 2, i * 2 + 2), radix: 16);
      if (byteVal == null) return null;
      out[i] = byteVal;
    }
    return out;
  }

  static Future<_UpstreamTunnel?> _connectVlessUpstream({
    required ProxyNode node,
    required String targetHost,
    required int targetPort,
    required bool isConnect,
    required List<String> rawHttpHeaderLines,
    required List<int> initialBodyBytes,
    required Duration timeout,
  }) async {
    final uuidBytes = _parseUuidBytes(node.password);
    if (uuidBytes == null) return null;

    final hostBytes = utf8.encode(targetHost);
    final vlessHeader = <int>[
      0x00, // VLESS version 0
      ...uuidBytes,
      0x00, // Addons length 0
      0x01, // Command: TCP (1)
      (targetPort >> 8) & 0xff,
      targetPort & 0xff,
      0x02, // Address type: Domain (2) in VLESS
      hostBytes.length,
      ...hostBytes,
    ];

    if (!isConnect) {
      final rewritten = _rewriteOriginFormHttpRequest(rawHttpHeaderLines);
      vlessHeader.addAll(latin1.encode(rewritten));
    }
    if (initialBodyBytes.isNotEmpty) {
      vlessHeader.addAll(initialBodyBytes);
    }

    final sni = node.sni.isNotEmpty
        ? node.sni
        : (node.wsHost.isNotEmpty ? node.wsHost : node.server);
    final connectHost = await resolveRealEntryIp(node.server, timeout: timeout);

    if (node.network.toLowerCase() == 'ws') {
      final hc = HttpClient()
        ..connectionTimeout = timeout
        ..badCertificateCallback = (cert, host, port) => true;
      hc.connectionFactory = (Uri uri, String? proxyHost, int? proxyPort) async {
        final raw = await Socket.connect(
          connectHost,
          node.port,
          timeout: timeout,
        );
        try {
          raw.setOption(SocketOption.tcpNoDelay, true);
        } catch (_) {}
        if (node.tls || uri.scheme == 'wss') {
          final tls = await SecureSocket.secure(
            raw,
            host: sni,
            onBadCertificate: (_) => true,
          ).timeout(timeout);
          return ConnectionTask.fromSocket(Future.value(tls), () {});
        }
        return ConnectionTask.fromSocket(Future.value(raw), () {});
      };

      final wsScheme = node.tls ? 'wss' : 'ws';
      final wsHostHeader = node.wsHost.isNotEmpty ? node.wsHost : sni;
      final normalizedPath = node.wsPath.isEmpty
          ? '/'
          : (node.wsPath.startsWith('/') ? node.wsPath : '/${node.wsPath}');
      final wsUrl = '$wsScheme://$wsHostHeader:${node.port}$normalizedPath';

      final ws = await WebSocket.connect(
        wsUrl,
        headers: {'Host': wsHostHeader},
        customClient: hc,
      ).timeout(timeout);

      ws.add(Uint8List.fromList(vlessHeader));

      final outController = StreamController<Uint8List>();
      var vlessRespHeaderParsed = false;
      final rxBuf = <int>[];

      ws.listen(
        (dynamic msg) {
          final List<int> bytes = msg is List<int>
              ? msg
              : (msg is String ? latin1.encode(msg) : const <int>[]);
          if (bytes.isEmpty) return;
          if (vlessRespHeaderParsed) {
            if (!outController.isClosed) {
              outController.add(Uint8List.fromList(bytes));
            }
            return;
          }
          rxBuf.addAll(bytes);
          if (rxBuf.length < 2) return;
          final addonLen = rxBuf[1];
          if (rxBuf.length < 2 + addonLen) return;
          vlessRespHeaderParsed = true;
          final payload = rxBuf.sublist(2 + addonLen);
          rxBuf.clear();
          if (payload.isNotEmpty && !outController.isClosed) {
            outController.add(Uint8List.fromList(payload));
          }
        },
        onDone: () {
          if (!outController.isClosed) outController.close();
          hc.close(force: true);
        },
        onError: (_) {
          if (!outController.isClosed) outController.close();
          hc.close(force: true);
        },
      );

      return _UpstreamTunnel(
        send: (d) {
          if (d.isEmpty) return;
          try {
            ws.add(Uint8List.fromList(d));
          } catch (_) {}
        },
        stream: outController.stream,
        close: () {
          try {
            ws.close();
          } catch (_) {}
          hc.close(force: true);
          if (!outController.isClosed) outController.close();
        },
      );
    } else {
      final rawSocket = await Socket.connect(
        connectHost,
        node.port,
        timeout: timeout,
      );
      try {
        rawSocket.setOption(SocketOption.tcpNoDelay, true);
      } catch (_) {}
      final Socket socket = node.tls
          ? await SecureSocket.secure(
              rawSocket,
              host: sni,
              onBadCertificate: (_) => true,
            ).timeout(timeout)
          : rawSocket;

      socket.add(Uint8List.fromList(vlessHeader));

      final outController = StreamController<Uint8List>();
      var vlessRespHeaderParsed = false;
      final rxBuf = <int>[];

      socket.listen(
        (chunk) {
          if (chunk.isEmpty) return;
          if (vlessRespHeaderParsed) {
            if (!outController.isClosed) {
              outController.add(chunk);
            }
            return;
          }
          rxBuf.addAll(chunk);
          if (rxBuf.length < 2) return;
          final addonLen = rxBuf[1];
          if (rxBuf.length < 2 + addonLen) return;
          vlessRespHeaderParsed = true;
          final payload = rxBuf.sublist(2 + addonLen);
          rxBuf.clear();
          if (payload.isNotEmpty && !outController.isClosed) {
            outController.add(Uint8List.fromList(payload));
          }
        },
        onDone: () {
          if (!outController.isClosed) outController.close();
        },
        onError: (_) {
          if (!outController.isClosed) outController.close();
        },
      );

      return _UpstreamTunnel(
        send: (d) => socket.add(d),
        stream: outController.stream,
        close: () {
          try {
            socket.destroy();
          } catch (_) {}
          if (!outController.isClosed) outController.close();
        },
      );
    }
  }

  static ({bool supported, bool isAesGcm, int keyLen, int saltLen})
      _resolveSsCipherSpec(String cipher) {
    final c = cipher.toLowerCase().trim();
    // Shadowsocks-2022 (`2022-blake3-*`) and stream ciphers (`chacha20-ietf`,
    // `aes-*-cfb`, `aes-*-ctr`, `rc4-md5`) are handled by ModernProxyProtocols.
    if (c.contains('2022-blake3') || c.startsWith('2022-')) {
      return (supported: false, isAesGcm: false, keyLen: 0, saltLen: 0);
    }
    if (c == 'chacha20-ietf-poly1305' ||
        c == 'chacha20-poly1305' ||
        c == 'aead_chacha20_poly1305') {
      return (supported: true, isAesGcm: false, keyLen: 32, saltLen: 32);
    }
    if (c == 'aes-128-gcm' || c == 'aead_aes_128_gcm') {
      return (supported: true, isAesGcm: true, keyLen: 16, saltLen: 16);
    }
    if (c == 'aes-192-gcm' || c == 'aead_aes_192_gcm') {
      return (supported: true, isAesGcm: true, keyLen: 24, saltLen: 24);
    }
    if (c == 'aes-256-gcm' || c == 'aead_aes_256_gcm' || c.isEmpty) {
      return (supported: true, isAesGcm: true, keyLen: 32, saltLen: 32);
    }
    return (supported: false, isAesGcm: false, keyLen: 0, saltLen: 0);
  }

  static Future<_UpstreamTunnel?> _connectShadowsocksUpstream({
    required ProxyNode node,
    required String targetHost,
    required int targetPort,
    required bool isConnect,
    required List<String> rawHttpHeaderLines,
    required List<int> initialBodyBytes,
    required Duration timeout,
  }) async {
    final spec = _resolveSsCipherSpec(node.cipher);
    if (!spec.supported) {
      return null;
    }

    final connectHost = await resolveRealEntryIp(node.server, timeout: timeout);
    final hsSw = Stopwatch()..start();
    final rawSocket = await Socket.connect(
      connectHost,
      node.port,
      timeout: timeout,
    );
    hsSw.stop();
    try {
      rawSocket.setOption(SocketOption.tcpNoDelay, true);
    } catch (_) {}

    final keyLen = spec.keyLen;
    final saltLen = spec.saltLen;
    final isAesGcm = spec.isAesGcm;
    final masterKey = _SsCrypto.evpBytesToKey(node.password, keyLen);
    final clientSalt = _SsCrypto.randomBytes(saltLen);
    final clientSubkey =
        _SsCrypto.deriveSsSubkey(masterKey, clientSalt, keyLen);
    var clientNonceCounter = 0;

    Uint8List nextNonce(int counter) {
      final n = Uint8List(12);
      final bd = ByteData.sublistView(n);
      bd.setUint32(0, counter & 0xffffffff, Endian.little);
      bd.setUint32(4, (counter ~/ 0x100000000) & 0xffffffff, Endian.little);
      return n;
    }

    Uint8List aeadEncrypt(Uint8List subkey, int nonceIdx, Uint8List plain) {
      return isAesGcm
          ? _SsCrypto.aesGcmEncrypt(subkey, nextNonce(nonceIdx), plain)
          : _SsCrypto.chacha20Poly1305Encrypt(
              subkey,
              nextNonce(nonceIdx),
              plain,
            );
    }

    Uint8List? aeadDecrypt(
      Uint8List subkey,
      int nonceIdx,
      Uint8List cipherWithTag,
    ) {
      return isAesGcm
          ? _SsCrypto.aesGcmDecrypt(subkey, nextNonce(nonceIdx), cipherWithTag)
          : _SsCrypto.chacha20Poly1305Decrypt(
              subkey,
              nextNonce(nonceIdx),
              cipherWithTag,
            );
    }

    Uint8List packAeadChunk(List<int> plain) {
      final out = <int>[];
      for (var offset = 0; offset < plain.length; offset += 0x3fff) {
        final end = min(offset + 0x3fff, plain.length);
        final slice = Uint8List.fromList(plain.sublist(offset, end));
        final lenBytes = Uint8List(2)
          ..[0] = (slice.length >> 8) & 0xff
          ..[1] = slice.length & 0xff;
        final encLen = aeadEncrypt(
          clientSubkey,
          clientNonceCounter++,
          lenBytes,
        );
        final encPayload = aeadEncrypt(
          clientSubkey,
          clientNonceCounter++,
          slice,
        );
        out.addAll(encLen);
        out.addAll(encPayload);
      }
      return Uint8List.fromList(out);
    }

    final hostBytes = utf8.encode(targetHost);
    final targetAddrPayload = <int>[
      0x03, // ATYP Domain
      hostBytes.length,
      ...hostBytes,
      (targetPort >> 8) & 0xff,
      targetPort & 0xff,
    ];
    if (!isConnect) {
      final rewritten = _rewriteOriginFormHttpRequest(rawHttpHeaderLines);
      targetAddrPayload.addAll(latin1.encode(rewritten));
    }
    if (initialBodyBytes.isNotEmpty) {
      targetAddrPayload.addAll(initialBodyBytes);
    }

    final firstPacket = <int>[
      ...clientSalt,
      ...packAeadChunk(targetAddrPayload),
    ];
    rawSocket.add(firstPacket);

    // Buffered single-subscription stream so zero decrypted chunks are dropped!
    final outController = StreamController<Uint8List>();
    final rxBuf = <int>[];
    Uint8List? serverSubkey;
    var serverNonceCounter = 0;
    int? pendingPayloadLen;

    rawSocket.listen(
      (chunk) {
        rxBuf.addAll(chunk);
        if (serverSubkey == null) {
          if (rxBuf.length < saltLen) return;
          final srvSalt = Uint8List.fromList(rxBuf.sublist(0, saltLen));
          rxBuf.removeRange(0, saltLen);
          serverSubkey = _SsCrypto.deriveSsSubkey(masterKey, srvSalt, keyLen);
        }
        while (true) {
          if (pendingPayloadLen == null) {
            if (rxBuf.length < 2 + 16) break;
            final encLen = Uint8List.fromList(rxBuf.sublist(0, 18));
            final decLen = aeadDecrypt(
              serverSubkey!,
              serverNonceCounter++,
              encLen,
            );
            if (decLen == null) {
              rawSocket.destroy();
              if (!outController.isClosed) outController.close();
              return;
            }
            rxBuf.removeRange(0, 18);
            pendingPayloadLen = ((decLen[0] << 8) | decLen[1]) & 0x3fff;
          }
          final need = pendingPayloadLen! + 16;
          if (rxBuf.length < need) break;
          final encPayload = Uint8List.fromList(rxBuf.sublist(0, need));
          rxBuf.removeRange(0, need);
          final decPayload = aeadDecrypt(
            serverSubkey!,
            serverNonceCounter++,
            encPayload,
          );
          pendingPayloadLen = null;
          if (decPayload == null) {
            rawSocket.destroy();
            if (!outController.isClosed) outController.close();
            return;
          }
          if (!outController.isClosed) {
            outController.add(decPayload);
          }
        }
      },
      onDone: () {
        if (!outController.isClosed) outController.close();
      },
      onError: (_) {
        if (!outController.isClosed) outController.close();
      },
    );

    return _UpstreamTunnel(
      handshakeRttMs: hsSw.elapsedMilliseconds.clamp(1, 9999),
      send: (d) {
        if (d.isEmpty) return;
        rawSocket.add(packAeadChunk(d));
      },
      stream: outController.stream,
      close: () {
        try {
          rawSocket.destroy();
        } catch (_) {}
        if (!outController.isClosed) {
          outController.close();
        }
      },
    );
  }

  /// Performs a real end-to-end proxy tunnel connectivity & throughput benchmark
  /// across both UDP/QUIC (`hy2`, `tuic`) and TCP/TLS/Reality (`vmess`, `vless`,
  /// `trojan`, `ss`, `anytls`, `socks5`, `http`) protocols:
  /// 1. Pre-warms DNS resolution (`resolveRealEntryIp`) without opening a dummy
  ///    TCP socket (avoiding false failures on UDP-only QUIC nodes and anti-scan bans).
  /// 2. Stage 1: Probes fast HTTP `204`/`200` over `:80` (`connectivitycheck.gstatic.com`,
  ///    `www.apple.com`).
  /// 3. Stage 2: Falls back to an in-memory TLS 1.3 `GET /generate_204` probe over
  ///    `:443` (`www.gstatic.com`, `cp.cloudflare.com`) so nodes whose exit firewall
  ///    blocks outbound port 80 still pass accurately!
  static Future<({int latencyMs, int tcpPingMs, int speedKbps})>
      probeNodeRealSpeed(ProxyNode node) async {
    if (!node.isSupportedByClientTunnel) {
      return (latencyMs: -1, tcpPingMs: -1, speedKbps: 0);
    }

    // Pre-warm DNS resolution outside the tunnel latency stopwatch
    try {
      await resolveRealEntryIp(
        node.server,
        timeout: const Duration(milliseconds: 2200),
      );
    } catch (_) {}

    int bestHandshakePing = -1;

    // Stage 1: Lightweight HTTP 204 / 200 probe over port 80
    const httpTargets = [
      (host: 'connectivitycheck.gstatic.com', path: '/generate_204'),
      (host: 'www.apple.com', path: '/library/test/success.html'),
    ];

    for (final target in httpTargets) {
      _UpstreamTunnel? tunnel;
      try {
        final totalSw = Stopwatch()..start();
        final reqLines = <String>[
          'GET http://${target.host}${target.path} HTTP/1.1',
          'Host: ${target.host}',
          'User-Agent: Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7)',
          'Accept: */*',
          'Connection: close',
        ];
        final dialSw = Stopwatch()..start();
        tunnel = await _openUpstreamTunnel(
          node: node,
          targetHost: target.host,
          targetPort: 80,
          isConnect: false,
          rawHttpHeaderLines: reqLines,
          initialBodyBytes: const [],
          timeout: const Duration(milliseconds: 4200),
        );
        dialSw.stop();
        if (tunnel == null) continue;

        final hsPing =
            tunnel.handshakeRttMs ?? dialSw.elapsedMilliseconds.clamp(1, 9999);
        if (bestHandshakePing < 0 || hsPing < bestHandshakePing) {
          bestHandshakePing = hsPing;
        }

        final c = Completer<({int ttfbMs, int totalMs, int totalBytes})?>();
        int? ttfbMs;
        int rxBytes = 0;
        final rxHeader = <int>[];
        bool validHttp = false;

        final sub = tunnel.stream.listen(
          (chunk) {
            if (chunk.isEmpty) return;
            ttfbMs ??= totalSw.elapsedMilliseconds.clamp(1, 9999);
            rxBytes += chunk.length;
            if (!validHttp && rxHeader.length < 96) {
              rxHeader.addAll(chunk.take(96 - rxHeader.length));
              final prefix = latin1.decode(rxHeader, allowInvalid: true);
              if (prefix.startsWith('HTTP/1.0 ') ||
                  prefix.startsWith('HTTP/1.1 ')) {
                final firstLine = prefix.split('\r\n').first;
                if (firstLine.contains(' 200 ') ||
                    firstLine.contains(' 204 ') ||
                    firstLine.contains(' 301 ') ||
                    firstLine.contains(' 302 ')) {
                  validHttp = true;
                  if ((firstLine.contains(' 204 ') || rxBytes >= 90) &&
                      !c.isCompleted) {
                    totalSw.stop();
                    c.complete((
                      ttfbMs: ttfbMs!,
                      totalMs: totalSw.elapsedMilliseconds.clamp(1, 9999),
                      totalBytes: max(rxBytes, 512),
                    ));
                  }
                } else {
                  if (!c.isCompleted) c.complete(null);
                }
              }
            } else if (validHttp && rxBytes >= 90 && !c.isCompleted) {
              totalSw.stop();
              c.complete((
                ttfbMs: ttfbMs!,
                totalMs: totalSw.elapsedMilliseconds.clamp(1, 9999),
                totalBytes: max(rxBytes, 512),
              ));
            }
          },
          onDone: () {
            totalSw.stop();
            if (!c.isCompleted) {
              if (validHttp && ttfbMs != null) {
                c.complete((
                  ttfbMs: ttfbMs!,
                  totalMs: totalSw.elapsedMilliseconds.clamp(1, 9999),
                  totalBytes: max(rxBytes, 512),
                ));
              } else {
                c.complete(null);
              }
            }
          },
          onError: (_) {
            if (!c.isCompleted) c.complete(null);
          },
        );

        final res = await c.future.timeout(
          const Duration(milliseconds: 3800),
          onTimeout: () => null,
        );
        await sub.cancel();
        tunnel.close();

        if (res != null) {
          final effectiveRtt = res.ttfbMs;
          final estimatedKbps = ((180000 ~/ max(effectiveRtt, 25)) +
                  (res.totalBytes * 8 ~/ max(res.totalMs, 10)))
              .clamp(64, 25600);
          return (
            latencyMs: effectiveRtt,
            tcpPingMs: bestHandshakePing > 0 ? bestHandshakePing : effectiveRtt,
            speedKbps: estimatedKbps,
          );
        }
      } catch (_) {
        tunnel?.close();
      }
    }

    // Stage 2: Fallback HTTPS `:443` TLS 1.3 probe (succeeds even when exit port 80 is blocked!)
    const httpsTargets = [
      (host: 'www.gstatic.com', path: '/generate_204'),
      (host: 'cp.cloudflare.com', path: '/generate_204'),
    ];

    for (final target in httpsTargets) {
      _UpstreamTunnel? tunnel;
      try {
        final totalSw = Stopwatch()..start();
        final dialSw = Stopwatch()..start();
        tunnel = await _openUpstreamTunnel(
          node: node,
          targetHost: target.host,
          targetPort: 443,
          isConnect: true,
          rawHttpHeaderLines: const [],
          initialBodyBytes: const [],
          timeout: const Duration(milliseconds: 4500),
        );
        dialSw.stop();
        if (tunnel == null) continue;

        final hsPing =
            tunnel.handshakeRttMs ?? dialSw.elapsedMilliseconds.clamp(1, 9999);
        if (bestHandshakePing < 0 || hsPing < bestHandshakePing) {
          bestHandshakePing = hsPing;
        }

        final probeSw = Stopwatch()..start();
        final res = await ModernProxyProtocols.probeHttpsOverTunnel(
          sendRaw: tunnel.send,
          rawStream: tunnel.stream,
          targetHost: target.host,
          path: target.path,
          totalStopwatch: probeSw,
          timeout: const Duration(milliseconds: 4500),
        );
        totalSw.stop();
        tunnel.close();

        if (res != null) {
          // TLS 1.3 + HTTP GET over tunnel takes ~2x tunnel RTT; normalize to 1x HTTP RTT equivalent
          final normalizedRtt =
              max(bestHandshakePing, (res.ttfbMs * 6) ~/ 10).clamp(1, 9999);
          final totalMs = totalSw.elapsedMilliseconds.clamp(1, 9999);
          final estimatedKbps = ((180000 ~/ max(normalizedRtt, 25)) +
                  (res.totalBytes * 8 ~/ max(totalMs, 10)))
              .clamp(64, 25600);
          return (
            latencyMs: normalizedRtt,
            tcpPingMs:
                bestHandshakePing > 0 ? bestHandshakePing : normalizedRtt,
            speedKbps: estimatedKbps,
          );
        }
      } catch (_) {
        tunnel?.close();
      }
    }

    return (latencyMs: -1, tcpPingMs: bestHandshakePing, speedKbps: 0);
  }

  static String _rewriteOriginFormHttpRequest(List<String> lines) {
    final sb = StringBuffer();
    if (lines.isNotEmpty) {
      final parts = lines.first.split(' ');
      if (parts.length >= 3) {
        final uri = Uri.tryParse(parts[1]);
        final pathAndQuery = (uri != null && uri.host.isNotEmpty)
            ? '${uri.path.isEmpty ? "/" : uri.path}${uri.hasQuery ? "?${uri.query}" : ""}'
            : parts[1];
        sb.write('${parts[0]} $pathAndQuery ${parts[2]}\r\n');
      } else {
        sb.write('${lines.first}\r\n');
      }
      for (final l in lines.skip(1)) {
        if (l.isEmpty) continue;
        if (l.toLowerCase().startsWith('proxy-connection:')) continue;
        sb.write('$l\r\n');
      }
    }
    sb.write('\r\n');
    return sb.toString();
  }
}

/// Central manager for Proxy Master Switch, Subscription Management,
/// Manual vs Auto-Fastest Node Switching, and Scenario-based Request Routing.
class ProxyRoutingService extends ChangeNotifier {
  static const _prefProxyEnabledKey = 'm3u8_proxy_enabled_v1';
  static const _prefSelectionModeKey = 'm3u8_proxy_selection_mode_v1';
  static const _prefSelectedNodeIdKey = 'm3u8_proxy_selected_node_id_v1';
  static const _prefSubscriptionsKey = 'm3u8_proxy_subscriptions_v1';
  static const _prefNodesKey = 'm3u8_proxy_nodes_v1';
  static const _prefScenarioRulesKey = 'm3u8_proxy_scenario_rules_v1';
  static const _prefAutoCheckMinutesKey = 'm3u8_proxy_auto_check_minutes_v1';

  bool _proxyEnabled = false;
  ProxySelectionMode _selectionMode = ProxySelectionMode.autoFastest;
  String? _selectedNodeId;
  List<ProxySubscription> _subscriptions = [];
  List<ProxyNode> _nodes = [];
  Map<RequestScenario, ScenarioRuleConfig> _scenarioRules = {
    for (final s in RequestScenario.values)
      s: ScenarioRuleConfig(scenario: s, mode: ScenarioRouteMode.followGlobal),
  };

  bool _isUpdatingSubscriptions = false;
  String? _updatingSubscriptionId;
  bool _isTestingNodes = false;
  String? _testingNodeId;
  String _lastStatusMessage = '';
  bool _lastStatusIsError = false;
  int _autoCheckIntervalMinutes = 10;
  Timer? _autoFastestTimer;
  bool _disposed = false;

  late final LocalProxyTunnelBridge _localBridge;
  final Map<String, LocalProxyTunnelBridge> _nodeBridges = {};
  final Map<String, int> _nodeFailureStreaks = {};
  int _lastAutoSwitchTimestampMs = 0;
  ({Uri proxyUri, Map<String, String> authHeaders})? Function(
    Uri targetUri,
    Map<String, String> headers,
  )? _serverVodProxyResolver;

  ProxyRoutingService() {
    _localBridge = LocalProxyTunnelBridge(
      resolveDefaultNode: () => _proxyEnabled ? activeNode : null,
      resolveFallbackNodes: () =>
          _proxyEnabled ? _resolveCandidateFallbackNodes() : const <ProxyNode>[],
      resolveEmergencyFallbackNodes: _resolveCandidateFallbackNodes,
      onNodeFeedback: _handleNodeRuntimeFeedback,
      resolveServerVodProxy: (u, h) => _serverVodProxyResolver?.call(u, h),
    );
  }

  void attachServerVodProxyResolver(
    ({Uri proxyUri, Map<String, String> authHeaders})? Function(
      Uri targetUri,
      Map<String, String> headers,
    )? resolver,
  ) {
    _serverVodProxyResolver = resolver;
    _localBridge.setServerVodProxyResolver(resolver);
    for (final b in _nodeBridges.values) {
      b.setServerVodProxyResolver(resolver);
    }
  }

  List<ProxyNode> _resolveCandidateFallbackNodes() {
    final reachable = _nodes
        .where((n) => n.enabled && n.isSupportedByClientTunnel && n.isReachable)
        .toList()
      ..sort((a, b) => a.effectiveScore.compareTo(b.effectiveScore));
    final untested = _nodes
        .where(
          (n) =>
              n.enabled &&
              n.isSupportedByClientTunnel &&
              !n.isReachable &&
              !n.isTimeout,
        )
        .toList();
    final timedOut = _nodes
        .where(
          (n) =>
              n.enabled &&
              n.isSupportedByClientTunnel &&
              !n.isInfoNode &&
              !n.isReachable &&
              n.isTimeout,
        )
        .toList();
    return [...reachable, ...untested, ...timedOut];
  }

  /// Returns true if [node] is currently reachable and not failing consecutively.
  /// Used in `autoFastest` mode so we stay locked on the current working IP
  /// and NEVER jump around unless the current IP actually fails repeatedly.
  bool isNodeHealthyAndSmooth(ProxyNode node) {
    if (!node.enabled ||
        !node.isSupportedByClientTunnel ||
        node.isTimeout) {
      return false;
    }
    final streak = _nodeFailureStreaks[node.id] ?? 0;
    if (streak >= 4) return false;
    final lat = node.latencyMs;
    if (lat == null || lat <= 0) return false;
    return true;
  }

  void _ensureAutoSelectedNodeLocked() {
    final allSelectable = _nodes.where((n) => !n.isInfoNode).toList();
    if (allSelectable.isEmpty) return;

    if (_selectionMode == ProxySelectionMode.manual) {
      if (_selectedNodeId != null &&
          _selectedNodeId!.isNotEmpty &&
          allSelectable.any((n) => n.id == _selectedNodeId)) {
        return;
      }
      final supported = allSelectable
          .where((n) => n.enabled && n.isSupportedByClientTunnel)
          .toList();
      final fallbackList = supported.isNotEmpty ? supported : allSelectable;
      _selectedNodeId = (fastestNode ?? fallbackList.first).id;
      return;
    }

    final supportedEnabled = allSelectable
        .where((n) => n.enabled && n.isSupportedByClientTunnel)
        .toList();
    final enabledNodes =
        supportedEnabled.isNotEmpty ? supportedEnabled : allSelectable;

    ProxyNode? currentSelected;
    if (_selectedNodeId != null && _selectedNodeId!.isNotEmpty) {
      for (final n in enabledNodes) {
        if (n.id == _selectedNodeId) {
          currentSelected = n;
          break;
        }
      }
    }
    if (currentSelected != null && isNodeHealthyAndSmooth(currentSelected)) {
      return;
    }
    final fastest = fastestNode;
    if (fastest != null) {
      _selectedNodeId = fastest.id;
    } else if (currentSelected == null ||
        !currentSelected.isSupportedByClientTunnel) {
      _selectedNodeId = enabledNodes.first.id;
    }
  }

  void _handleNodeRuntimeFeedback(
    String nodeId, {
    required bool success,
    int? rttMs,
  }) {
    if (_disposed) return;
    final idx = _nodes.indexWhere((n) => n.id == nodeId);
    if (idx < 0) return;
    final current = _nodes[idx];
    final nowMs = DateTime.now().millisecondsSinceEpoch;

    if (!success) {
      final streak = (_nodeFailureStreaks[nodeId] ?? 0) + 1;
      _nodeFailureStreaks[nodeId] = streak;

      // Require 4 consecutive genuine connection failures AND a 15-second cooldown
      // before marking the node unreachable and switching to a backup node.
      final cooldownElapsed = _lastAutoSwitchTimestampMs == 0 ||
          (nowMs - _lastAutoSwitchTimestampMs >= 15000);
      if (streak >= 4 && cooldownElapsed) {
        _nodes[idx] = current.copyWith(
          latencyMs: -1,
          speedKbps: 0,
          lastTestedAtMs: nowMs,
        );
        if (_selectionMode == ProxySelectionMode.autoFastest &&
            (_selectedNodeId == null || _selectedNodeId == nodeId)) {
          final nextFastest = fastestNode;
          if (nextFastest != null && nextFastest.id != nodeId) {
            _selectedNodeId = nextFastest.id;
            _lastAutoSwitchTimestampMs = nowMs;
            _lastStatusIsError = false;
            _lastStatusMessage =
                '当前节点「${current.displayTitle}」连续连接失败，已自动切换至「${nextFastest.displayTitle}」';
          }
        }
        notifyListeners();
      }
    } else {
      _nodeFailureStreaks[nodeId] = 0;
      // Do NOT mutate `latencyMs` or call `notifyListeners()` if the node already has
      // a valid positive latency! Mutating latency on every HTTP request causes the
      // node list UI and `fastestNode` ranking to jump around continuously.
      if (current.latencyMs == null || current.latencyMs! <= 0) {
        _nodes[idx] = current.copyWith(
          latencyMs: (rttMs ?? 350).clamp(1, 9999),
          lastTestedAtMs: nowMs,
        );
        _ensureAutoSelectedNodeLocked();
        notifyListeners();
      } else {
        _ensureAutoSelectedNodeLocked();
      }
    }
  }

  /// Reports that video playback or streaming is stalling/buffering on the current proxy node.
  /// In `autoFastest` mode, marks the current node as lagging and switches to the next
  /// fastest healthy node (with a 15-second cooldown to prevent rapid oscillation).
  Future<ProxyNode?> reportActiveNodeLag({
    String reason = '视频缓冲卡顿',
  }) async {
    final current = activeNode;
    if (current == null) return null;

    final nowMs = DateTime.now().millisecondsSinceEpoch;
    if (_lastAutoSwitchTimestampMs > 0 &&
        nowMs - _lastAutoSwitchTimestampMs < 15000) {
      return current;
    }

    final idx = _nodes.indexWhere((n) => n.id == current.id);
    if (idx >= 0) {
      _nodeFailureStreaks[current.id] = 4;
      _nodes[idx] = _nodes[idx].copyWith(
        latencyMs: -1,
        speedKbps: 0,
        lastTestedAtMs: nowMs,
      );
    }

    if (_selectionMode == ProxySelectionMode.autoFastest) {
      final nextFastest = fastestNode;
      if (nextFastest != null && nextFastest.id != current.id) {
        _selectedNodeId = nextFastest.id;
        _lastAutoSwitchTimestampMs = nowMs;
        _lastStatusIsError = false;
        _lastStatusMessage =
            '检测到$reason，已从「${current.displayTitle}」切换至「${nextFastest.displayTitle}」';
        notifyListeners();
        await _persistNodes();
        return nextFastest;
      }
    }
    notifyListeners();
    return activeNode;
  }

  Future<int> _ensureBridgeForNode(ProxyNode node) async {
    if (_disposed) return 0;
    if (node.id == activeNode?.id) {
      return _localBridge.ensureStarted();
    }
    var bridge = _nodeBridges[node.id];
    if (bridge == null) {
      bridge = LocalProxyTunnelBridge(
        resolveDefaultNode: () {
          if (!_proxyEnabled) return null;
          final pinned = _scenarioRules.values.any(
            (r) =>
                r.specificNodeId == node.id &&
                r.mode != ScenarioRouteMode.direct &&
                r.mode != ScenarioRouteMode.serverRelay,
          );
          if (!pinned) {
            return activeNode;
          }
          return _nodes.firstWhere(
            (n) => n.id == node.id,
            orElse: () => node,
          );
        },
        resolveFallbackNodes: () =>
            _proxyEnabled ? _resolveCandidateFallbackNodes() : const <ProxyNode>[],
        resolveEmergencyFallbackNodes: _resolveCandidateFallbackNodes,
        onNodeFeedback: _handleNodeRuntimeFeedback,
        resolveServerVodProxy: (u, h) => _serverVodProxyResolver?.call(u, h),
      );
      _nodeBridges[node.id] = bridge;
    }
    return bridge.ensureStarted();
  }

  /// Ensures a dedicated local HTTP CONNECT bridge bound strictly to [nodeId]
  /// (or the current [activeNode] when [nodeId] is empty). Unlike scenario
  /// routing bridges, this works even when the global proxy switch is off so
  /// individual SSH terminal profiles can explicitly opt into a proxy node.
  Future<int> ensurePinnedProxyBridgePort({String nodeId = ''}) async {
    if (_disposed) return 0;
    final cleanId = nodeId.trim();
    final ProxyNode? targetNode = cleanId.isEmpty
        ? activeNode
        : _nodes.where((n) => n.id == cleanId).firstOrNull;
    if (targetNode == null) return 0;
    final bridgeKey = '__pinned__${targetNode.id}';
    var bridge = _nodeBridges[bridgeKey];
    if (bridge == null) {
      bridge = LocalProxyTunnelBridge(
        resolveDefaultNode: () => _nodes.firstWhere(
          (n) => n.id == targetNode.id,
          orElse: () => targetNode,
        ),
        resolveFallbackNodes: () => const <ProxyNode>[],
        resolveEmergencyFallbackNodes: () => const <ProxyNode>[],
        onNodeFeedback: _handleNodeRuntimeFeedback,
        resolveServerVodProxy: (u, h) => _serverVodProxyResolver?.call(u, h),
      );
      _nodeBridges[bridgeKey] = bridge;
    }
    return bridge.ensureStarted();
  }

  int _getBridgePortForNode(ProxyNode node) {
    if (node.id == activeNode?.id && _localBridge.port > 0) {
      return _localBridge.port;
    }
    final specific = _nodeBridges[node.id];
    if (specific != null && specific.port > 0) {
      return specific.port;
    }
    // Kick off async start for next request and fall back to default bridge port
    unawaited(_ensureBridgeForNode(node));
    return _localBridge.port;
  }

  // Getters
  bool get proxyEnabled => _proxyEnabled;
  ProxySelectionMode get selectionMode => _selectionMode;
  String? get selectedNodeId => _selectedNodeId;
  List<ProxySubscription> get subscriptions => List.unmodifiable(_subscriptions);
  List<ProxyNode> get nodes => List.unmodifiable(_nodes);
  Map<RequestScenario, ScenarioRuleConfig> get scenarioRules =>
      Map.unmodifiable(_scenarioRules);
  bool get isUpdatingSubscriptions => _isUpdatingSubscriptions;
  String? get updatingSubscriptionId => _updatingSubscriptionId;
  bool get isTestingNodes => _isTestingNodes;
  String? get testingNodeId => _testingNodeId;
  String get lastStatusMessage => _lastStatusMessage;
  bool get lastStatusIsError => _lastStatusIsError;
  int get autoCheckIntervalMinutes => _autoCheckIntervalMinutes;
  int get localBridgePort => _localBridge.port;
  int get totalInboundBytes => LocalProxyTunnelBridge.totalDownstreamBytes;
  int get totalOutboundBytes => LocalProxyTunnelBridge.totalUpstreamBytes;
  double get currentInboundBytesPerSecond =>
      LocalProxyTunnelBridge.recentDownstreamBytesPerSecond;
  double get currentOutboundBytesPerSecond =>
      LocalProxyTunnelBridge.recentUpstreamBytesPerSecond;
  int get activeTunnelConnections =>
      LocalProxyTunnelBridge.activeTunnelConnections;
  int get totalTunnelRequests => LocalProxyTunnelBridge.totalTunnelRequests;

  void resetTrafficCounters() {
    LocalProxyTunnelBridge.resetTrafficCounters();
    notifyListeners();
  }

  void _resetAllBridgeSessionCaches({bool force = true}) {
    _ipProbeCache.clear();
    LocalProxyTunnelBridge.clearTransientNetworkCaches();
    _localBridge.resetSessionState(force: force);
    for (final b in _nodeBridges.values) {
      b.resetSessionState(force: force);
    }
  }

  /// Ensures all local proxy/relay bridge listeners are alive and healthy,
  /// resetting stale pooled upstream `HttpClient` sockets if [resetHttpClients] is true.
  Future<void> ensureLocalBridgesHealthy({
    bool resetHttpClients = true,
  }) async {
    if (_disposed) return;
    if (resetHttpClients) {
      LocalProxyTunnelBridge.clearTransientNetworkCaches();
      _ipProbeCache.clear();
    }
    await _localBridge.ensureAliveAndHealthy(
      resetHttpClients: resetHttpClients,
    );
    for (final b in _nodeBridges.values.toList()) {
      await b.ensureAliveAndHealthy(resetHttpClients: resetHttpClients);
    }
  }

  final Set<String> _recentPrewarmedUrls = <String>{};

  /// Pre-warms a local [LocalProxyTunnelBridge] M3U8 playlist URL (`/__m3u8_proxy__/playlist.m3u8`)
  /// ahead of `libmpv` initialization (e.g., on poster tap-down/hover or while applying player headers).
  /// Warms the upstream CDN keep-alive TLS socket, resolves Master -> Media playlist + ad-stripping
  /// into `_recentVodPlaylistCache`, prefetches `#EXT-X-KEY` (`enc.key`) in 0ms, and starts prefetching
  /// initial segments from [startSeconds].
  Future<void> prewarmRelayedStream(
    String streamUrl, {
    double startSeconds = 0,
  }) async {
    if (_disposed || Platform.environment.containsKey('FLUTTER_TEST')) return;
    final trimmed = streamUrl.trim();
    if (!trimmed.contains('/__m3u8_proxy__/playlist.m3u8')) return;
    final dedupKey = '$trimmed|${startSeconds.round()}';
    if (!_recentPrewarmedUrls.add(dedupKey)) return;
    Timer(const Duration(seconds: 12), () {
      _recentPrewarmedUrls.remove(dedupKey);
    });
    final uri = Uri.tryParse(trimmed);
    if (uri == null) return;
    final hc = HttpClient()
      ..connectionTimeout = const Duration(seconds: 4)
      ..idleTimeout = const Duration(seconds: 2)
      ..findProxy = ((_) => 'DIRECT');
    try {
      final req = await hc.getUrl(uri).timeout(const Duration(seconds: 4));
      req.headers.set('X-Prewarm-Playlist', '1');
      if (startSeconds > 3) {
        req.headers.set(
          'X-Prewarm-Start-Sec',
          startSeconds.toStringAsFixed(1),
        );
      }
      final resp = await req.close().timeout(const Duration(seconds: 6));
      await resp.drain<void>().timeout(const Duration(seconds: 6));
    } catch (_) {
    } finally {
      hc.close(force: false);
    }
  }

  /// Returns true if [streamUrl] is either not a local [LocalProxyTunnelBridge] URL,
  /// or its loopback port matches an active healthy bridge listener.
  bool isLocalRelayUrlAlive(String streamUrl) {
    final trimmed = streamUrl.trim();
    if (trimmed.isEmpty) return true;
    final uri = Uri.tryParse(trimmed);
    if (uri == null) return true;
    final isLoopback = uri.host == '127.0.0.1' || uri.host == 'localhost';
    if (!isLoopback || !uri.path.contains('/__m3u8_proxy__/')) {
      return true;
    }
    final targetPort = uri.hasPort ? uri.port : 0;
    if (targetPort <= 0) return false;
    if (_localBridge.port == targetPort) return true;
    for (final b in _nodeBridges.values) {
      if (b.port == targetPort) return true;
    }
    return false;
  }

  /// Recovers local proxy tunnel bridges, pooled HTTP relay sockets, and proxy node
  /// health state when the app returns to the foreground after backgrounding or OS sleep.
  Future<void> handleAppResumed({Duration? backgroundDuration}) async {
    if (_disposed) return;
    _nodeFailureStreaks.clear();
    _ipProbeCache.clear();
    LocalProxyTunnelBridge.clearTransientNetworkCaches();

    await ensureLocalBridgesHealthy(resetHttpClients: true);
    _configureAutoFastestTimer();

    final anyScenarioNeedsBridge = _scenarioRules.values.any(
      (r) =>
          r.mode == ScenarioRouteMode.proxyNode ||
          r.mode == ScenarioRouteMode.smartAuto,
    );
    if (_proxyEnabled || anyScenarioNeedsBridge) {
      final current = activeNode;
      final longBackground =
          backgroundDuration != null && backgroundDuration.inSeconds >= 45;
      if (current == null || !current.isReachable || longBackground) {
        if (current != null && current.server.trim().isNotEmpty) {
          unawaited(
            LocalProxyTunnelBridge.resolveRealEntryIp(current.server.trim()),
          );
        }
        if (current == null || !current.isReachable) {
          unawaited(testAllNodesLatency(silent: true));
        } else if (longBackground && !_isTestingNodes) {
          unawaited(testSingleNodeLatency(current.id));
        }
      }
    }
    notifyListeners();
  }

  final Map<String, ({
    String entryIp,
    String exitIp,
    String location,
    String isp,
    int rttMs,
    int updatedAtMs,
  })> _ipProbeCache = {};

  /// Probes and returns the real-time Entry Server IP and Exit Public IP / Geo / ISP
  /// for the given [scenario] (through the active proxy tunnel if routed via proxyNode,
  /// or direct if routed directly).
  Future<({
    String routeLabel,
    bool isUsingProxy,
    String nodeName,
    String protocolBadge,
    String entryHostPort,
    String entryResolvedIp,
    String exitPublicIp,
    String exitLocation,
    String exitIsp,
    int rttMs,
  })> probeScenarioRealTimeIpInfo(
    RequestScenario scenario, {
    bool forceRefresh = false,
  }) async {
    final effective = resolveEffectiveRoute(scenario);
    final node = resolveNodeForScenario(scenario);
    final isProxy = effective == ScenarioRouteMode.proxyNode && node != null;
    final isRelay = effective == ScenarioRouteMode.serverRelay;
    final cacheKey = isProxy
        ? 'node:${node.id}'
        : (isRelay ? 'relay' : 'direct');
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final cached = _ipProbeCache[cacheKey];
    if (!forceRefresh &&
        cached != null &&
        nowMs - cached.updatedAtMs < 25000 &&
        cached.exitIp.isNotEmpty) {
      return (
        routeLabel: isProxy
            ? (selectionMode == ProxySelectionMode.autoFastest
                ? '代理加速 · 自动择优'
                : '代理加速 · 手动锁定')
            : (isRelay ? '服务端代理中转' : '客户端直连模式'),
        isUsingProxy: isProxy || isRelay,
        nodeName: isProxy
            ? node.displayTitle
            : (isRelay ? '主服务端中转 (/api/vod/proxy)' : '本机网络直连 (Direct)'),
        protocolBadge: isProxy
            ? node.protocolBadge
            : (isRelay ? 'HTTP-RELAY' : 'DIRECT'),
        entryHostPort: isProxy ? '${node.server}:${node.port}' : '本机网卡直出',
        entryResolvedIp: cached.entryIp,
        exitPublicIp: cached.exitIp,
        exitLocation: cached.location,
        exitIsp: cached.isp,
        rttMs: cached.rttMs,
      );
    }

    ProxyNode? effectiveNode = node;
    String entryIp = isProxy ? '${node.server}:${node.port}' : '本机直连';
    if (isProxy) {
      final resolvedHost = await LocalProxyTunnelBridge.resolveRealEntryIp(
        node.server,
      );
      entryIp = '$resolvedHost:${node.port}';
    }

    String exitIp = '';
    String location = '';
    String isp = '';
    int rttMs = isProxy ? (node.latencyMs ?? 0) : 0;

    Future<bool> probeWithHttpClient(HttpClient hc) async {
      // 1. Fast JSON GeoIP lookup via ip-api.com (supports Chinese region/ISP names)
      final sw = Stopwatch()..start();
      try {
        final req = await hc
            .getUrl(
              Uri.parse(
                'http://ip-api.com/json/?lang=zh-CN&fields=status,country,regionName,city,isp,org,query',
              ),
            )
            .timeout(const Duration(milliseconds: 4200));
        req.headers.set('User-Agent', 'Mozilla/5.0');
        final resp =
            await req.close().timeout(const Duration(milliseconds: 4200));
        if (resp.statusCode == 200) {
          final body = await resp.transform(utf8.decoder).join();
          sw.stop();
          rttMs = sw.elapsedMilliseconds.clamp(1, 9999);
          final map = jsonDecode(body);
          if (map is Map && map['status'] == 'success') {
            exitIp = (map['query'] ?? '').toString().trim();
            final country = (map['country'] ?? '').toString().trim();
            final region = (map['regionName'] ?? '').toString().trim();
            final city = (map['city'] ?? '').toString().trim();
            final locParts = <String>[
              if (country.isNotEmpty) country,
              if (region.isNotEmpty && region != country) region,
              if (city.isNotEmpty && city != region) city,
            ];
            location = locParts.join(' · ');
            isp = (map['isp'] ?? map['org'] ?? '').toString().trim();
            if (exitIp.isNotEmpty) return true;
          }
        }
      } catch (_) {}

      // 2. Fallback to Cloudflare cdn-cgi/trace if ip-api was blocked or timed out
      final sw2 = Stopwatch()..start();
      try {
        final req = await hc
            .getUrl(Uri.parse('https://www.cloudflare.com/cdn-cgi/trace'))
            .timeout(const Duration(milliseconds: 4200));
        final resp =
            await req.close().timeout(const Duration(milliseconds: 4200));
        if (resp.statusCode == 200) {
          final text = await resp.transform(utf8.decoder).join();
          sw2.stop();
          rttMs = sw2.elapsedMilliseconds.clamp(1, 9999);
          for (final line in text.split('\n')) {
            if (line.startsWith('ip=')) {
              exitIp = line.substring(3).trim();
            } else if (line.startsWith('loc=')) {
              location = line.substring(4).trim();
            } else if (line.startsWith('colo=')) {
              isp = 'Cloudflare ${line.substring(5).trim()}';
            }
          }
          if (exitIp.isNotEmpty) return true;
        }
      } catch (_) {}
      return false;
    }

    if (isProxy) {
      final rule = _scenarioRules[scenario];
      final isManualLock = _selectionMode == ProxySelectionMode.manual ||
          (rule?.specificNodeId != null && rule!.specificNodeId!.isNotEmpty);

      // In manual mode (or when a specific node is locked to this scenario),
      // probe ONLY the user-selected node and never auto-switch back to another node!
      final candidates = isManualLock
          ? <ProxyNode>[node]
          : <ProxyNode>[
              if (node.isSupportedByClientTunnel) node,
              ..._resolveCandidateFallbackNodes().where(
                (n) => n.id != node.id,
              ),
            ];
      for (final candidate in candidates.take(4)) {
        if (!candidate.isSupportedByClientTunnel) {
          continue;
        }
        final proxyHc = _localBridge._getOrCreateStreamRelayHttpClient(
          candidate,
        );
        final ok = await probeWithHttpClient(proxyHc);
        if (ok) {
          _handleNodeRuntimeFeedback(
            candidate.id,
            success: true,
            rttMs: rttMs,
          );
          if (!isManualLock && candidate.id != effectiveNode!.id) {
            effectiveNode = candidate;
            final resolvedHost =
                await LocalProxyTunnelBridge.resolveRealEntryIp(
              candidate.server,
            );
            entryIp = '$resolvedHost:${candidate.port}';
            if (_selectionMode == ProxySelectionMode.autoFastest) {
              _selectedNodeId = candidate.id;
              notifyListeners();
            }
          }
          break;
        } else {
          _handleNodeRuntimeFeedback(candidate.id, success: false);
        }
      }
    } else {
      final hc = HttpClient()
        ..connectionTimeout = const Duration(milliseconds: 4500)
        ..findProxy = ((_) => 'DIRECT')
        ..badCertificateCallback = (cert, host, port) => true;
      try {
        await probeWithHttpClient(hc);
      } finally {
        hc.close(force: true);
      }
    }

    final finalNode = effectiveNode ?? node;
    final finalCacheKey = isProxy && finalNode != null
        ? 'node:${finalNode.id}'
        : cacheKey;

    if (exitIp.isNotEmpty) {
      _ipProbeCache[finalCacheKey] = (
        entryIp: entryIp,
        exitIp: exitIp,
        location: location.isEmpty ? '未知地区' : location,
        isp: isp,
        rttMs: rttMs,
        updatedAtMs: nowMs,
      );
      if (finalCacheKey != cacheKey) {
        _ipProbeCache[cacheKey] = _ipProbeCache[finalCacheKey]!;
      }
    }

    return (
      routeLabel: isProxy
          ? (selectionMode == ProxySelectionMode.autoFastest
              ? '代理加速 · 自动择优'
              : '代理加速 · 手动锁定')
          : (isRelay ? '服务端代理中转' : '客户端直连模式'),
      isUsingProxy: isProxy || isRelay,
      nodeName: isProxy
          ? finalNode!.displayTitle
          : (isRelay ? '主服务端中转 (/api/vod/proxy)' : '本机网络直连 (Direct)'),
      protocolBadge: isProxy
          ? finalNode!.protocolBadge
          : (isRelay ? 'HTTP-RELAY' : 'DIRECT'),
      entryHostPort: isProxy
          ? '${finalNode!.server}:${finalNode.port}'
          : '本机网卡直出',
      entryResolvedIp: entryIp,
      exitPublicIp: exitIp.isEmpty
          ? (isProxy ? '代理连接不可用' : '探测超时')
          : exitIp,
      exitLocation: location.isEmpty
          ? (isProxy ? '请切换可用节点或重新测速' : '本地网络')
          : location,
      exitIsp: isp,
      rttMs: rttMs,
    );
  }

  /// Returns the fastest reachable enabled node ranked by real tunnel
  /// `effectiveScore` (combining real HTTP tunnel TTFB and transfer throughput).
  ProxyNode? get fastestNode {
    final candidates = _nodes
        .where((n) => n.enabled && n.isSupportedByClientTunnel && n.isReachable)
        .toList();
    if (candidates.isEmpty) return null;
    candidates.sort((a, b) => a.effectiveScore.compareTo(b.effectiveScore));
    return candidates.first;
  }

  /// Returns the currently active global proxy node based on [_selectionMode].
  /// In [ProxySelectionMode.autoFastest], keeps the currently locked [_selectedNodeId]
  /// as long as it is healthy and smooth (`isNodeHealthyAndSmooth`), and only switches
  /// to [fastestNode] when the current node is unset, lagging, or unreachable.
  ProxyNode? get activeNode {
    final allSelectable = _nodes.where((n) => !n.isInfoNode).toList();
    if (allSelectable.isEmpty) {
      return _nodes.isEmpty ? null : _nodes.first;
    }

    // In manual mode: always respect the exact node the user selected (even if it previously timed out)
    if (_selectionMode == ProxySelectionMode.manual &&
        _selectedNodeId != null &&
        _selectedNodeId!.isNotEmpty) {
      for (final n in allSelectable) {
        if (n.id == _selectedNodeId) {
          return n;
        }
      }
    }

    final supportedEnabled = allSelectable
        .where((n) => n.enabled && n.isSupportedByClientTunnel)
        .toList();
    final enabledNodes = supportedEnabled.isNotEmpty
        ? supportedEnabled
        : allSelectable.where((n) => n.enabled).toList();
    if (enabledNodes.isEmpty) {
      return allSelectable.first;
    }

    ProxyNode? currentSelected;
    if (_selectedNodeId != null && _selectedNodeId!.isNotEmpty) {
      for (final n in enabledNodes) {
        if (n.id == _selectedNodeId) {
          currentSelected = n;
          break;
        }
      }
    }

    if (_selectionMode == ProxySelectionMode.manual) {
      return currentSelected ?? fastestNode ?? enabledNodes.first;
    }

    // In autoFastest mode: stay locked on `currentSelected` if it is healthy!
    if (currentSelected != null && isNodeHealthyAndSmooth(currentSelected)) {
      return currentSelected;
    }

    // Lock `_selectedNodeId` to `fastestNode` so it does not float when `currentSelected` was dead/unset.
    final next = fastestNode ?? currentSelected ?? enabledNodes.first;
    if (_selectedNodeId != next.id) {
      _selectedNodeId = next.id;
    }
    return next;
  }

  /// Returns the effective proxy node for a given [RequestScenario] when routed via proxy.
  ProxyNode? resolveNodeForScenario(RequestScenario scenario) {
    final rule = _scenarioRules[scenario];
    if (rule?.specificNodeId != null && rule!.specificNodeId!.isNotEmpty) {
      for (final n in _nodes) {
        if (n.id == rule.specificNodeId && !n.isInfoNode) {
          return n;
        }
      }
    }
    return activeNode;
  }

  /// Resolves the effective route action (`direct`, `proxyNode`, `serverRelay`)
  /// for a request under [scenario] targeting [targetUri].
  ScenarioRouteMode resolveEffectiveRoute(
    RequestScenario scenario, {
    Uri? targetUri,
  }) {
    final rule = _scenarioRules[scenario] ??
        ScenarioRuleConfig(scenario: scenario);

    if (rule.mode == ScenarioRouteMode.serverRelay) {
      return ScenarioRouteMode.serverRelay;
    }
    if (rule.mode == ScenarioRouteMode.direct) {
      return ScenarioRouteMode.direct;
    }
    // Master global proxy switch: when disabled, NEVER route through any client proxy node!
    if (!_proxyEnabled) {
      return ScenarioRouteMode.direct;
    }

    switch (rule.mode) {
      case ScenarioRouteMode.direct:
        return ScenarioRouteMode.direct;
      case ScenarioRouteMode.serverRelay:
        return ScenarioRouteMode.serverRelay;
      case ScenarioRouteMode.proxyNode:
      case ScenarioRouteMode.followGlobal:
        return resolveNodeForScenario(scenario) != null
            ? ScenarioRouteMode.proxyNode
            : ScenarioRouteMode.direct;
      case ScenarioRouteMode.smartAuto:
        if (targetUri != null && _shouldBypassProxyInSmartMode(targetUri)) {
          return ScenarioRouteMode.direct;
        }
        return resolveNodeForScenario(scenario) != null
            ? ScenarioRouteMode.proxyNode
            : ScenarioRouteMode.direct;
    }
  }

  bool _shouldBypassProxyInSmartMode(Uri uri) {
    final host = uri.host.toLowerCase().trim();
    if (host.isEmpty) return true;
    if (host == 'localhost' ||
        host == '127.0.0.1' ||
        host == '::1' ||
        host.contains(':')) {
      // Loopback or IPv6 literal streams go direct
      return true;
    }
    if (RegExp(r'^(10\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[0-1])\.)')
        .hasMatch(host)) {
      return true;
    }
    // Common overseas/restricted domains that benefit from proxy
    const proxyKeywords = [
      'telegram',
      't.me',
      'telegra.ph',
      'githubusercontent.com',
      'github.com',
      'google',
      'youtube',
      'youtu.be',
      'liangxin.xyz',
      'TMDB',
      'themoviedb.org',
      'jav',
      'missav',
      'pornhub',
      'xvideos',
      'twitter.com',
      'x.com',
      'discord',
      'cloudflare',
    ];
    for (final kw in proxyKeywords) {
      if (host.contains(kw.toLowerCase())) {
        return false; // Use proxy
      }
    }
    if (host.endsWith('.cn') ||
        host.endsWith('.qq.com') ||
        host.endsWith('.iqiyi.com') ||
        host.endsWith('.youku.com') ||
        host.endsWith('.mgtv.com') ||
        host.endsWith('.bilibili.com') ||
        host.endsWith('.115.com') ||
        host.endsWith('.baidupcs.com') ||
        host.endsWith('.aliyundrive.com')) {
      return true; // Domestic CDNs go direct
    }
    return false;
  }

  int get localBridgePrefetchedSegmentCount =>
      _localBridge.prefetchedSegmentCount;

  /// Resolves a video stream URL into a local HTTP stream relay URL
  /// (`http://127.0.0.1:<port>/__m3u8_proxy__/playlist.m3u8?...`) when [scenario]
  /// is routed via a client proxy node, or in direct mode for VOD M3U8 streams so
  /// [LocalProxyTunnelBridge] can concurrently prefetch `.ts` segments across
  /// multiple parallel connections (`maxConcurrentPrefetchWorkers = 4`).
  Future<String> resolveProxiedStreamUrl(
    RequestScenario scenario,
    String streamUrl, {
    Map<String, String> headers = const {},
    bool cleanM3u8Ads = false,
  }) async {
    final trimmed = streamUrl.trim();
    if (trimmed.isEmpty) return trimmed;
    final uri = Uri.tryParse(trimmed);
    if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
      return trimmed;
    }
    if (uri.path.contains('/__m3u8_proxy__/')) {
      return trimmed;
    }
    final effective = resolveEffectiveRoute(scenario, targetUri: uri);
    if (effective != ScenarioRouteMode.proxyNode) {
      final lowerTrimmed = trimmed.toLowerCase();
      final isDirectFlvLive = scenario == RequestScenario.liveStream &&
          (lowerTrimmed.contains('.flv') ||
              lowerTrimmed.contains('douyucdn') ||
              lowerTrimmed.contains('/douyu/') ||
              lowerTrimmed.contains('/huya/') ||
              lowerTrimmed.contains('/yy/') ||
              lowerTrimmed.contains('huya.com') ||
              lowerTrimmed.contains('yy.com') ||
              lowerTrimmed.contains('ottiptv.cc'));
      if (isDirectFlvLive &&
          !uri.path.toLowerCase().startsWith('/api/vod/proxy')) {
        final directPort = await _localBridge.ensureStarted();
        if (directPort > 0) {
          return _localBridge.buildStreamRelayUrl(
            targetUrl: trimmed,
            headers: headers,
            cleanM3u8Ads: false,
            forceDirect: true,
          );
        }
      }
      if (scenario == RequestScenario.telegram ||
          lowerTrimmed.contains('/api/telegram/video') ||
          lowerTrimmed.contains('/api/telegram/file-content')) {
        final directPort = await _localBridge.ensureStarted();
        if (directPort > 0) {
          return _localBridge.buildStreamRelayUrl(
            targetUrl: trimmed,
            headers: headers,
            cleanM3u8Ads: false,
            forceDirect: true,
          );
        }
      }
      final isDirectOrRelayVodM3u8 = scenario == RequestScenario.vodStream &&
          (effective == ScenarioRouteMode.direct ||
              effective == ScenarioRouteMode.serverRelay ||
              uri.path.toLowerCase().startsWith('/api/vod/proxy')) &&
          uri.host != '127.0.0.1' &&
          uri.host != 'localhost' &&
          (lowerTrimmed.contains('.m3u8') ||
              uri.path.toLowerCase().startsWith('/api/vod/proxy') ||
              cleanM3u8Ads);
      if (isDirectOrRelayVodM3u8) {
        final directPort = await _localBridge.ensureStarted();
        if (directPort > 0) {
          return _localBridge.buildStreamRelayUrl(
            targetUrl: trimmed,
            headers: headers,
            cleanM3u8Ads: cleanM3u8Ads,
            forceDirect: true,
          );
        }
      }
      return trimmed;
    }
    final node = resolveNodeForScenario(scenario);
    if (node == null) {
      final lowerTrimmed = trimmed.toLowerCase();
      if (scenario == RequestScenario.telegram ||
          lowerTrimmed.contains('/api/telegram/video') ||
          lowerTrimmed.contains('/api/telegram/file-content')) {
        final directPort = await _localBridge.ensureStarted();
        if (directPort > 0) {
          return _localBridge.buildStreamRelayUrl(
            targetUrl: trimmed,
            headers: headers,
            cleanM3u8Ads: false,
            forceDirect: true,
          );
        }
      }
      final isDirectOrRelayVodM3u8 = scenario == RequestScenario.vodStream &&
          (effective == ScenarioRouteMode.direct ||
              effective == ScenarioRouteMode.serverRelay ||
              uri.path.toLowerCase().startsWith('/api/vod/proxy')) &&
          uri.host != '127.0.0.1' &&
          uri.host != 'localhost' &&
          (lowerTrimmed.contains('.m3u8') ||
              uri.path.toLowerCase().startsWith('/api/vod/proxy') ||
              cleanM3u8Ads);
      if (isDirectOrRelayVodM3u8) {
        final directPort = await _localBridge.ensureStarted();
        if (directPort > 0) {
          return _localBridge.buildStreamRelayUrl(
            targetUrl: trimmed,
            headers: headers,
            cleanM3u8Ads: cleanM3u8Ads,
            forceDirect: true,
          );
        }
      }
      return trimmed;
    }

    String targetUrlToProxy = trimmed;
    Map<String, String> targetHeadersToProxy = headers;

    // If the stream URL was wrapped as `/api/vod/proxy?url=...` by the backend server,
    // unwrap the real upstream URL so the client proxy node connects directly to the
    // video CDN instead of looping through the overseas proxy back to the backend server.
    if (uri.path.toLowerCase().startsWith('/api/vod/proxy')) {
      final innerUrl = (uri.queryParameters['url'] ?? '').trim();
      final innerUri = Uri.tryParse(innerUrl);
      if (innerUri != null &&
          (innerUri.scheme == 'http' || innerUri.scheme == 'https') &&
          innerUri.host.isNotEmpty &&
          innerUri.host != '127.0.0.1' &&
          innerUri.host != 'localhost') {
        targetUrlToProxy = innerUrl;
        final mergedHeaders = <String, String>{};
        headers.forEach((k, v) {
          if (k.toLowerCase() != 'authorization') {
            mergedHeaders[k] = v;
          }
        });
        final rawHdrParam = (uri.queryParameters['headers'] ?? '').trim();
        if (rawHdrParam.isNotEmpty) {
          try {
            final decodedText = rawHdrParam.startsWith('{')
                ? rawHdrParam
                : utf8.decode(
                    base64Url.decode(base64Url.normalize(rawHdrParam)),
                    allowMalformed: true,
                  );
            final decodedMap = jsonDecode(decodedText);
            if (decodedMap is Map) {
              decodedMap.forEach((k, v) {
                if (k != null && v != null) {
                  mergedHeaders[k.toString()] = v.toString();
                }
              });
            }
          } catch (_) {}
        }
        targetHeadersToProxy = mergedHeaders;
      }
    }

    final port = await _ensureBridgeForNode(node);
    if (port <= 0) return trimmed;

    final bridge = port == _localBridge.port ? _localBridge : _nodeBridges[node.id];
    return bridge?.buildStreamRelayUrl(
      targetUrl: targetUrlToProxy,
      headers: targetHeadersToProxy,
      cleanM3u8Ads: cleanM3u8Ads,
      preferredNodeId: node.id,
    ) ?? trimmed;
  }

  /// Returns an `http://127.0.0.1:<port>` proxy URL for `media_kit` (`libmpv`)
  /// `http-proxy` property when the scenario should use a proxy node, or `''` for direct.
  /// Always routes through [LocalProxyTunnelBridge] so that if the active proxy node
  /// stalls or fails, `LocalProxyTunnelBridge` automatically switches to a backup node
  /// or falls back to direct connection without interrupting video playback.
  Future<String> resolvePlayerHttpProxyUrl(
    RequestScenario scenario, {
    Uri? streamUri,
  }) async {
    if (streamUri != null &&
        (streamUri.path.contains('/__m3u8_proxy__/') ||
            streamUri.host == '127.0.0.1' ||
            streamUri.host == 'localhost')) {
      return '';
    }
    final effective = resolveEffectiveRoute(scenario, targetUri: streamUri);
    if (effective != ScenarioRouteMode.proxyNode) {
      return '';
    }
    final node = resolveNodeForScenario(scenario);
    if (node == null) return '';

    final port = await _ensureBridgeForNode(node);
    if (port > 0) {
      return 'http://127.0.0.1:$port';
    }
    if (node.protocol == 'http' &&
        node.username.isEmpty &&
        node.password.isEmpty) {
      return 'http://${node.server}:${node.port}';
    }
    return '';
  }

  static bool _isDirectLocalOrPeerUri(Uri uri) {
    if (uri.path.startsWith('/api/peer/')) return true;
    final rawHost = uri.host.trim().toLowerCase().replaceAll('[', '').replaceAll(']', '');
    if (rawHost.isEmpty ||
        rawHost == '127.0.0.1' ||
        rawHost == 'localhost' ||
        rawHost == '::1' ||
        rawHost.endsWith('.local')) {
      return true;
    }
    if (rawHost.startsWith('10.') ||
        rawHost.startsWith('192.168.') ||
        rawHost.startsWith('169.254.') ||
        rawHost.startsWith('127.')) {
      return true;
    }
    if (rawHost.startsWith('172.')) {
      final second = int.tryParse(rawHost.split('.').elementAtOrNull(1) ?? '');
      if (second != null && second >= 16 && second <= 31) return true;
    }
    if (rawHost.startsWith('100.')) {
      final second = int.tryParse(rawHost.split('.').elementAtOrNull(1) ?? '');
      if (second != null && second >= 64 && second <= 127) return true;
    }
    if (rawHost.startsWith('fe80:') ||
        rawHost.startsWith('fc') ||
        rawHost.startsWith('fd')) {
      return true;
    }
    return false;
  }

  /// Returns the `HttpClient.findProxy` string (`PROXY host:port` or `DIRECT`)
  /// for a given [RequestScenario] and [uri].
  String resolveFindProxyDirective(RequestScenario scenario, Uri uri) {
    if (_isDirectLocalOrPeerUri(uri)) {
      return 'DIRECT';
    }
    final effective = resolveEffectiveRoute(scenario, targetUri: uri);
    if (effective != ScenarioRouteMode.proxyNode) {
      return 'DIRECT';
    }
    final node = resolveNodeForScenario(scenario);
    if (node == null) return 'DIRECT';

    if (node.protocol == 'http' &&
        node.username.isEmpty &&
        node.password.isEmpty) {
      return 'PROXY ${node.server}:${node.port}; DIRECT';
    }
    final bridgePort = _getBridgePortForNode(node);
    if (bridgePort > 0) {
      return 'PROXY 127.0.0.1:$bridgePort; DIRECT';
    }
    return 'DIRECT';
  }

  /// Initialize persisted proxy subscriptions, nodes, selection mode, and scenario rules.
  Future<void> initialize() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      _proxyEnabled = prefs.getBool(_prefProxyEnabledKey) ?? false;
      final modeStr = prefs.getString(_prefSelectionModeKey) ?? 'autoFastest';
      _selectionMode = ProxySelectionMode.values.firstWhere(
        (m) => m.name == modeStr,
        orElse: () => ProxySelectionMode.autoFastest,
      );
      _selectedNodeId = prefs.getString(_prefSelectedNodeIdKey);
      _autoCheckIntervalMinutes =
          prefs.getInt(_prefAutoCheckMinutesKey) ?? 10;

      final rawSubs = prefs.getString(_prefSubscriptionsKey);
      if (rawSubs != null && rawSubs.isNotEmpty) {
        final decoded = jsonDecode(rawSubs);
        if (decoded is List) {
          _subscriptions = decoded
              .whereType<Map<String, dynamic>>()
              .map(ProxySubscription.fromJson)
              .toList();
        }
      }

      // Ensure the default liangxin.xyz subscription is always pre-configured
      // if no subscriptions exist yet.
      if (_subscriptions.isEmpty) {
        _subscriptions = [
          const ProxySubscription(
            id: 'sub_liangxin_default',
            name: '良心云订阅 (liangxin.xyz)',
            url: kDefaultLiangxinSubscriptionUrl,
            enabled: true,
            autoUpdateHours: 12,
          ),
        ];
        await _saveSubscriptionsToPrefs(prefs);
      }

      final rawNodes = prefs.getString(_prefNodesKey);
      if (rawNodes != null && rawNodes.isNotEmpty) {
        final decoded = jsonDecode(rawNodes);
        if (decoded is List) {
          _nodes = decoded
              .whereType<Map<String, dynamic>>()
              .map(ProxyNode.fromJson)
              .toList();
        }
      }

      final rawRules = prefs.getString(_prefScenarioRulesKey);
      if (rawRules != null && rawRules.isNotEmpty) {
        final decoded = jsonDecode(rawRules);
        if (decoded is Map) {
          for (final s in RequestScenario.values) {
            final item = decoded[s.name];
            if (item is Map) {
              _scenarioRules[s] = ScenarioRuleConfig.fromJson(
                s,
                Map<String, dynamic>.from(item),
              );
            }
          }
        }
      }
    } catch (_) {}

    _ensureAutoSelectedNodeLocked();
    final anyScenarioNeedsBridge = _scenarioRules.values.any(
      (r) =>
          r.mode == ScenarioRouteMode.proxyNode ||
          r.mode == ScenarioRouteMode.smartAuto,
    );
    if (_proxyEnabled || anyScenarioNeedsBridge) {
      await _localBridge.ensureStarted();
      _configureAutoFastestTimer();
      final hasReachableSupported = _nodes.any(
        (n) => n.enabled && n.isSupportedByClientTunnel && n.isReachable,
      );
      if (!hasReachableSupported &&
          _nodes.any((n) => n.enabled && n.isSupportedByClientTunnel)) {
        unawaited(testAllNodesLatency(silent: true));
      }
    }
    notifyListeners();
  }

  void _configureAutoFastestTimer() {
    _autoFastestTimer?.cancel();
    if (!_proxyEnabled ||
        _selectionMode != ProxySelectionMode.autoFastest ||
        _autoCheckIntervalMinutes <= 0) {
      return;
    }
    _autoFastestTimer = Timer.periodic(
      Duration(minutes: _autoCheckIntervalMinutes),
      (_) {
        if (_proxyEnabled && _selectionMode == ProxySelectionMode.autoFastest) {
          final current = activeNode;
          if (current == null || !isNodeHealthyAndSmooth(current)) {
            testAllNodesLatency(silent: true);
          }
        }
      },
    );
  }

  /// Enable or disable the global proxy master switch.
  Future<void> setProxyEnabled(bool enabled) async {
    _proxyEnabled = enabled;
    var rulesReset = false;
    if (!enabled) {
      // Clear any sticky per-scenario `proxyNode` overrides so turning off global proxy truly disables all proxy routing
      for (final s in RequestScenario.values) {
        final cur = _scenarioRules[s];
        if (cur != null &&
            (cur.mode == ScenarioRouteMode.proxyNode ||
                (cur.specificNodeId != null && cur.specificNodeId!.isNotEmpty))) {
          _scenarioRules[s] = ScenarioRuleConfig(
            scenario: s,
            mode: cur.mode == ScenarioRouteMode.proxyNode
                ? ScenarioRouteMode.followGlobal
                : cur.mode,
          );
          rulesReset = true;
        }
      }
    }
    _resetAllBridgeSessionCaches(force: true);
    if (enabled) {
      await _localBridge.ensureStarted();
      _configureAutoFastestTimer();
      // If autoFastest is selected and no node has been benchmarked yet, trigger speed test
      if (_selectionMode == ProxySelectionMode.autoFastest &&
          fastestNode == null &&
          _nodes.isNotEmpty) {
        unawaited(testAllNodesLatency(silent: true));
      }
      _lastStatusMessage = _selectionMode == ProxySelectionMode.autoFastest
          ? '已开启代理（自动切换到最快代理节点）'
          : '已开启代理（当前节点：${activeNode?.displayTitle ?? "未选择"}）';
    } else {
      _autoFastestTimer?.cancel();
      _lastStatusMessage = '已彻底关闭全局代理，所有请求与视频流已恢复直连';
    }
    _lastStatusIsError = false;
    notifyListeners();
    try {
      if (rulesReset) {
        await _persistScenarioRules();
      }
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_prefProxyEnabledKey, enabled);
    } catch (_) {}
  }

  /// Switch between `manual` and `autoFastest` proxy selection modes.
  Future<void> setSelectionMode(ProxySelectionMode mode) async {
    _selectionMode = mode;
    var rulesUpdated = false;
    if (mode == ProxySelectionMode.autoFastest) {
      for (final s in RequestScenario.values) {
        final cur = _scenarioRules[s];
        if (cur != null &&
            cur.specificNodeId != null &&
            cur.specificNodeId!.isNotEmpty) {
          _scenarioRules[s] = cur.copyWith(clearSpecificNode: true);
          rulesUpdated = true;
        }
      }
    }
    _resetAllBridgeSessionCaches(force: true);
    _configureAutoFastestTimer();
    if (mode == ProxySelectionMode.autoFastest) {
      final fastest = fastestNode;
      if (fastest != null) {
        _selectedNodeId = fastest.id;
        _lastStatusMessage =
            '已切换为「自动最快代理」：当前最快 ${fastest.displayTitle} (${fastest.latencyMs} ms)';
      } else if (_nodes.isNotEmpty) {
        _lastStatusMessage = '已切换为「自动最快代理」，正在并发测速选优...';
        unawaited(testAllNodesLatency(silent: true));
      } else {
        _lastStatusMessage = '已切换为「自动最快代理」，请先更新订阅或导入节点';
      }
    } else {
      _lastStatusMessage =
          '已切换为「手动选择代理」：当前锁定 ${activeNode?.displayTitle ?? "未选择"}';
    }
    _lastStatusIsError = false;
    notifyListeners();
    try {
      if (rulesUpdated) {
        await _persistScenarioRules();
      }
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_prefSelectionModeKey, mode.name);
      if (_selectedNodeId != null) {
        await prefs.setString(_prefSelectedNodeIdKey, _selectedNodeId!);
      }
    } catch (_) {}
  }

  /// Manually select a proxy node (and optionally switch to manual mode).
  Future<void> selectNode(
    String nodeId, {
    bool switchToManual = true,
  }) async {
    _selectedNodeId = nodeId;
    _nodeFailureStreaks[nodeId] = 0;

    // Ensure the manually selected node is enabled
    final idx = _nodes.indexWhere((n) => n.id == nodeId);
    if (idx >= 0 && !_nodes[idx].enabled) {
      _nodes[idx] = _nodes[idx].copyWith(enabled: true);
    }

    // Synchronize any scenario rules that had an older specificNodeId pinned
    var rulesUpdated = false;
    for (final s in RequestScenario.values) {
      final r = _scenarioRules[s];
      if (r != null &&
          r.specificNodeId != null &&
          r.specificNodeId!.isNotEmpty &&
          r.specificNodeId != nodeId) {
        _scenarioRules[s] = r.copyWith(specificNodeId: nodeId);
        rulesUpdated = true;
      }
    }

    _resetAllBridgeSessionCaches();
    if (switchToManual) {
      _selectionMode = ProxySelectionMode.manual;
      _configureAutoFastestTimer();
    }
    await _localBridge.ensureStarted();
    final node = activeNode;
    if (node != null) {
      await _ensureBridgeForNode(node);
    }
    _lastStatusIsError = false;
    final speedSuffix =
        (node != null && node.speedLabel.isNotEmpty) ? ' · ${node.speedLabel}' : '';
    _lastStatusMessage = node != null
        ? '已切换代理节点：${node.displayTitle} (${node.protocolBadge}$speedSuffix)'
        : '已更新选中节点';
    notifyListeners();
    // Verify real tunnel connectivity & throughput in background if untested or previously timed out
    if (node != null && (node.latencyMs == null || node.latencyMs! <= 0)) {
      unawaited(testSingleNodeLatency(node.id));
    }
    try {
      if (rulesUpdated) {
        await _persistScenarioRules();
      }
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_prefSelectedNodeIdKey, nodeId);
      if (switchToManual) {
        await prefs.setString(
          _prefSelectionModeKey,
          ProxySelectionMode.manual.name,
        );
      }
    } catch (_) {}
  }

  /// Update routing rule for a specific [RequestScenario].
  Future<void> updateScenarioRule(
    RequestScenario scenario, {
    ScenarioRouteMode? mode,
    String? specificNodeId,
    bool clearSpecificNode = false,
  }) async {
    final current =
        _scenarioRules[scenario] ?? ScenarioRuleConfig(scenario: scenario);
    final updated = current.copyWith(
      mode: mode,
      specificNodeId: specificNodeId,
      clearSpecificNode: clearSpecificNode,
    );
    _scenarioRules[scenario] = updated;
    _resetAllBridgeSessionCaches();
    if (updated.mode == ScenarioRouteMode.proxyNode ||
        updated.mode == ScenarioRouteMode.smartAuto ||
        updated.mode == ScenarioRouteMode.followGlobal) {
      await _localBridge.ensureStarted();
      final specific = resolveNodeForScenario(scenario);
      if (specific != null) {
        await _ensureBridgeForNode(specific);
      }
    }
    _lastStatusIsError = false;
    _lastStatusMessage =
        '已更新「${scenario.label}」路由策略为：${updated.mode.label}';
    notifyListeners();
    await _persistScenarioRules();
  }

  /// Apply a one-click scenario routing preset across all scenarios.
  Future<void> applyScenarioPreset(String presetId) async {
    switch (presetId) {
      case 'smart_recommended':
        _scenarioRules = {
          RequestScenario.vodApi: const ScenarioRuleConfig(
            scenario: RequestScenario.vodApi,
            mode: ScenarioRouteMode.smartAuto,
          ),
          RequestScenario.vodStream: const ScenarioRuleConfig(
            scenario: RequestScenario.vodStream,
            mode: ScenarioRouteMode.smartAuto,
          ),
          RequestScenario.liveStream: const ScenarioRuleConfig(
            scenario: RequestScenario.liveStream,
            mode: ScenarioRouteMode.direct,
          ),
          RequestScenario.telegram: const ScenarioRuleConfig(
            scenario: RequestScenario.telegram,
            mode: ScenarioRouteMode.proxyNode,
          ),
          RequestScenario.backendApi: const ScenarioRuleConfig(
            scenario: RequestScenario.backendApi,
            mode: ScenarioRouteMode.direct,
          ),
          RequestScenario.externalWeb: const ScenarioRuleConfig(
            scenario: RequestScenario.externalWeb,
            mode: ScenarioRouteMode.proxyNode,
          ),
        };
        _lastStatusMessage =
            '已应用「推荐智能分流预设」：Telegram/订阅走代理，点播智能分流，直播与主控直连';
        break;
      case 'all_proxy':
        for (final s in RequestScenario.values) {
          _scenarioRules[s] = ScenarioRuleConfig(
            scenario: s,
            mode: ScenarioRouteMode.proxyNode,
          );
        }
        _lastStatusMessage = '已应用「全场景强制代理」：所有场景请求均通过代理节点转发';
        break;
      case 'follow_global':
        for (final s in RequestScenario.values) {
          _scenarioRules[s] = ScenarioRuleConfig(
            scenario: s,
            mode: ScenarioRouteMode.followGlobal,
          );
        }
        _lastStatusMessage = '已应用「全部跟随全局开关」';
        break;
      case 'telegram_only':
        for (final s in RequestScenario.values) {
          _scenarioRules[s] = ScenarioRuleConfig(
            scenario: s,
            mode: (s == RequestScenario.telegram ||
                    s == RequestScenario.externalWeb)
                ? ScenarioRouteMode.proxyNode
                : ScenarioRouteMode.direct,
          );
        }
        _lastStatusMessage = '已应用「仅 Telegram 与外部嗅探走代理」，其余场景全部直连';
        break;
      case 'server_relay':
        _scenarioRules = {
          RequestScenario.vodApi: const ScenarioRuleConfig(
            scenario: RequestScenario.vodApi,
            mode: ScenarioRouteMode.serverRelay,
          ),
          RequestScenario.vodStream: const ScenarioRuleConfig(
            scenario: RequestScenario.vodStream,
            mode: ScenarioRouteMode.serverRelay,
          ),
          RequestScenario.liveStream: const ScenarioRuleConfig(
            scenario: RequestScenario.liveStream,
            mode: ScenarioRouteMode.serverRelay,
          ),
          RequestScenario.telegram: const ScenarioRuleConfig(
            scenario: RequestScenario.telegram,
            mode: ScenarioRouteMode.followGlobal,
          ),
          RequestScenario.backendApi: const ScenarioRuleConfig(
            scenario: RequestScenario.backendApi,
            mode: ScenarioRouteMode.direct,
          ),
          RequestScenario.externalWeb: const ScenarioRuleConfig(
            scenario: RequestScenario.externalWeb,
            mode: ScenarioRouteMode.followGlobal,
          ),
        };
        _lastStatusMessage = '已应用「服务端中转优先预设」：点播与直播均通过主服务器中转';
        break;
    }
    _resetAllBridgeSessionCaches(force: true);
    _lastStatusIsError = false;
    await _localBridge.ensureStarted();
    notifyListeners();
    await _persistScenarioRules();
  }

  /// Add or update a subscription URL.
  Future<ProxySubscription> upsertSubscription({
    String? id,
    required String name,
    required String url,
    bool enabled = true,
    int autoUpdateHours = 12,
    String customUserAgent = '',
  }) async {
    final cleanUrl = url.trim();
    final cleanName = name.trim().isEmpty ? '代理订阅' : name.trim();
    final targetId = (id != null && id.isNotEmpty)
        ? id
        : 'sub_${DateTime.now().millisecondsSinceEpoch}';

    final idx = _subscriptions.indexWhere((s) => s.id == targetId || s.url == cleanUrl);
    ProxySubscription sub;
    if (idx >= 0) {
      sub = _subscriptions[idx].copyWith(
        name: cleanName,
        url: cleanUrl,
        enabled: enabled,
        autoUpdateHours: autoUpdateHours,
        customUserAgent: customUserAgent,
      );
      _subscriptions[idx] = sub;
    } else {
      sub = ProxySubscription(
        id: targetId,
        name: cleanName,
        url: cleanUrl,
        enabled: enabled,
        autoUpdateHours: autoUpdateHours,
        customUserAgent: customUserAgent,
      );
      _subscriptions.add(sub);
    }
    notifyListeners();
    await _persistSubscriptions();
    return sub;
  }

  /// Delete a subscription and all nodes belonging to it.
  Future<void> deleteSubscription(String subscriptionId) async {
    _subscriptions.removeWhere((s) => s.id == subscriptionId);
    _nodes.removeWhere((n) => n.subscriptionId == subscriptionId);
    if (_selectedNodeId != null &&
        !_nodes.any((n) => n.id == _selectedNodeId)) {
      _selectedNodeId = activeNode?.id;
    }
    _lastStatusIsError = false;
    _lastStatusMessage = '已删除订阅及其关联节点';
    notifyListeners();
    await _persistSubscriptions();
    await _persistNodes();
  }

  /// Fetch and parse a single [ProxySubscription] from its remote URL.
  /// Tries multiple popular proxy client User-Agents and fallback flags (`&flag=clash`, `&flag=v2ray`).
  Future<int> refreshSubscription(
    String subscriptionId, {
    Future<String?> Function(String url)? serverFetchFallback,
  }) async {
    final subIdx = _subscriptions.indexWhere((s) => s.id == subscriptionId);
    if (subIdx < 0) return 0;
    final sub = _subscriptions[subIdx];

    _isUpdatingSubscriptions = true;
    _updatingSubscriptionId = subscriptionId;
    _lastStatusIsError = false;
    _lastStatusMessage = '正在拉取订阅「${sub.name}」...';
    notifyListeners();

    final ioClient = HttpClient()
      ..connectionTimeout = const Duration(seconds: 10)
      ..badCertificateCallback =
          (X509Certificate cert, String host, int port) => true;
    final client = IOClient(ioClient);

    try {
      final baseUri = Uri.parse(sub.url.trim());
      final customUa = sub.customUserAgent.trim();
      final attempts = <({Uri uri, String ua})>[
        if (customUa.isNotEmpty) (uri: baseUri, ua: customUa),
        // Clash.Meta / Mihomo first so V2Board/Xboard/SSPanel return HY2, TUIC,
        // VLESS-Reality, SS-2022, and AnyTLS nodes instead of legacy-only subsets!
        (
          uri: baseUri,
          ua: 'clash-verge/v1.7.7 (Clash.Meta; mihomo/1.18.10)',
        ),
        if (!baseUri.queryParameters.containsKey('flag'))
          (
            uri: baseUri.replace(
              queryParameters: {...baseUri.queryParameters, 'flag': 'meta'},
            ),
            ua: 'mihomo/1.18.10',
          ),
        (
          uri: baseUri,
          ua: 'Shadowrocket/2070 CFNetwork/1496.0.7 Darwin/23.5.0',
        ),
        (
          uri: baseUri,
          ua: 'v2rayNG/1.9.5',
        ),
        (
          uri: baseUri,
          ua: 'sing-box 1.10.0',
        ),
      ];

      bool hasRealRoutableNode(List<ProxyNode> list) {
        return list.any((n) {
          final srv = n.server.trim().toLowerCase();
          return srv.isNotEmpty &&
              srv != '127.0.0.1' &&
              srv != '0.0.0.0' &&
              srv != 'localhost' &&
              srv != '1.1.1.1' &&
              srv != '8.8.8.8';
        });
      }

      List<ProxyNode> parsedNodes = const [];
      Map<String, String> lastHeaders = const {};
      String lastHttpError = '';

      Future<void> runFetchAttempts(IOClient httpClient) async {
        for (final attempt in attempts) {
          try {
            final resp = await httpClient
                .get(
                  attempt.uri,
                  headers: {
                    'User-Agent': attempt.ua,
                    'Accept': '*/*',
                  },
                )
                .timeout(const Duration(seconds: 8));

            lastHeaders = resp.headers;
            final body =
                utf8.decode(resp.bodyBytes, allowMalformed: true).trim();

            if (resp.statusCode >= 200 && resp.statusCode < 300) {
              final nodes = ProxySubscriptionParser.parseSubscriptionContent(
                body,
                subscriptionId: subscriptionId,
              );
              if (nodes.isNotEmpty) {
                if (nodes.length > parsedNodes.length) {
                  parsedNodes = nodes;
                }
                if (hasRealRoutableNode(nodes)) {
                  parsedNodes = nodes;
                  break;
                }
              }
            } else {
              final lower = body.toLowerCase();
              if (lower.contains('token is error')) {
                lastHttpError =
                    'HTTP ${resp.statusCode}: 订阅 Token 无效或已过期 (token is error)';
                break;
              } else if (resp.statusCode == 403) {
                lastHttpError =
                    'HTTP 403: 订阅源拒绝访问或 Token 已失效（也可点击「粘贴导入节点」直接导入）';
              } else {
                lastHttpError = 'HTTP ${resp.statusCode}';
              }
            }
          } catch (e) {
            lastHttpError = e.toString().replaceAll('\n', ' ');
          }
        }
      }

      await runFetchAttempts(client);

      // If direct fetch failed and an active proxy node is available, retry through our local bridge!
      if (parsedNodes.isEmpty && _proxyEnabled && activeNode != null) {
        try {
          final bridgePort = await _localBridge.ensureStarted();
          if (bridgePort > 0) {
            final proxyIo = HttpClient()
              ..connectionTimeout = const Duration(seconds: 10)
              ..findProxy = ((_) => 'PROXY 127.0.0.1:$bridgePort')
              ..badCertificateCallback =
                  (X509Certificate cert, String host, int port) => true;
            final proxyClient = IOClient(proxyIo);
            try {
              await runFetchAttempts(proxyClient);
            } finally {
              proxyClient.close();
            }
          }
        } catch (_) {}
      }

      // Optional fallback via backend server if direct client fetch was blocked
      if (parsedNodes.isEmpty && serverFetchFallback != null) {
        try {
          final fallbackText = await serverFetchFallback(sub.url.trim());
          if (fallbackText != null && fallbackText.isNotEmpty) {
            parsedNodes = ProxySubscriptionParser.parseSubscriptionContent(
              fallbackText,
              subscriptionId: subscriptionId,
            );
          }
        } catch (_) {}
      }

      if (parsedNodes.isEmpty) {
        final errText = lastHttpError.isNotEmpty
            ? lastHttpError
            : '未能从订阅响应中解析出有效代理节点';
        _subscriptions[subIdx] = sub.copyWith(
          lastError: errText,
          lastUpdatedAtMs: DateTime.now().millisecondsSinceEpoch,
        );
        _lastStatusIsError = true;
        _lastStatusMessage =
            '更新「${sub.name}」失败：$errText（可使用「粘贴导入」或检查订阅地址）';
        await _persistSubscriptions();
        return 0;
      }

      final userInfo = ProxySubscriptionParser.parseUserInfoHeader(lastHeaders);
      _mergeSubscriptionNodes(subscriptionId, parsedNodes);

      final updatedSub = sub.copyWith(
        lastUpdatedAtMs: DateTime.now().millisecondsSinceEpoch,
        nodeCount: parsedNodes.length,
        uploadBytes: userInfo.upload ?? sub.uploadBytes,
        downloadBytes: userInfo.download ?? sub.downloadBytes,
        totalBytes: userInfo.total ?? sub.totalBytes,
        expireTimestampSec: userInfo.expire ?? sub.expireTimestampSec,
        lastError: '',
      );
      _subscriptions[subIdx] = updatedSub;
      _lastStatusIsError = false;
      _lastStatusMessage =
          '订阅「${sub.name}」更新成功：共解析 ${parsedNodes.length} 个代理节点，正在自动测速...';

      await _persistSubscriptions();
      await _persistNodes();
      notifyListeners();

      // Automatically benchmark newly fetched nodes
      unawaited(testAllNodesLatency(silent: true));
      return parsedNodes.length;
    } finally {
      client.close();
      _isUpdatingSubscriptions = false;
      _updatingSubscriptionId = null;
      notifyListeners();
    }
  }

  /// Refresh all enabled subscriptions.
  Future<int> refreshAllSubscriptions() async {
    int total = 0;
    for (final s in _subscriptions.where((s) => s.enabled).toList()) {
      total += await refreshSubscription(s.id);
    }
    return total;
  }

  /// Import nodes from pasted raw text (Base64, Clash YAML, or `ss://`/`trojan://`/`vmess://` URI links).
  Future<int> importNodesFromRawText(
    String rawText, {
    String targetSubscriptionId = 'sub_liangxin_default',
  }) async {
    final parsed = ProxySubscriptionParser.parseSubscriptionContent(
      rawText,
      subscriptionId: targetSubscriptionId,
    );
    if (parsed.isEmpty) {
      _lastStatusIsError = true;
      _lastStatusMessage =
          '未识别到有效节点，支持粘贴 Base64、Clash.Meta YAML、Sing-Box JSON 或 hy2:///tuic:///vmess:///vless:///trojan:///ss:///anytls:///socks5:// 节点链接';
      notifyListeners();
      return 0;
    }

    _mergeSubscriptionNodes(targetSubscriptionId, parsed, appendMode: true);
    final subIdx =
        _subscriptions.indexWhere((s) => s.id == targetSubscriptionId);
    if (subIdx >= 0) {
      final countForSub =
          _nodes.where((n) => n.subscriptionId == targetSubscriptionId).length;
      _subscriptions[subIdx] = _subscriptions[subIdx].copyWith(
        nodeCount: countForSub,
        lastUpdatedAtMs: DateTime.now().millisecondsSinceEpoch,
        lastError: '',
      );
      await _persistSubscriptions();
    }
    await _persistNodes();
    _lastStatusIsError = false;
    _lastStatusMessage = '成功导入 ${parsed.length} 个代理节点，正在自动测速...';
    notifyListeners();
    unawaited(testAllNodesLatency(silent: true));
    return parsed.length;
  }

  /// Sync self-hosted proxy services configured on the backend (`/api/proxy`)
  /// into the client proxy node pool so they can be used immediately.
  Future<int> syncNodesFromServerServices(
    List<ProxyServiceConfig> services,
    String serverBaseUrl,
  ) async {
    final serverUri = Uri.tryParse(serverBaseUrl);
    final fallbackHost = (serverUri != null && serverUri.host.isNotEmpty)
        ? serverUri.host
        : '127.0.0.1';

    final synced = <ProxyNode>[];
    for (var i = 0; i < services.length; i++) {
      final s = services[i];
      if (!s.enabled) continue;
      final lh = s.listenHost.trim();
      final host = (lh.isEmpty ||
              lh == '0.0.0.0' ||
              lh == '::' ||
              lh == '127.0.0.1' ||
              lh == 'localhost')
          ? fallbackHost
          : lh;

      synced.add(
        ProxyNode(
          id: 'server_proxy_${s.id}',
          subscriptionId: 'server',
          name: s.name.isNotEmpty ? '服务端 · ${s.name}' : '服务端 ${s.protocolLabel}:${s.port}',
          protocol: s.protocol,
          server: host,
          port: s.port,
          username: s.username,
          password: s.password,
          cipher: s.cipher,
          sni: host,
          skipCertVerify: true,
          tls: s.protocol == 'trojan',
        ),
      );
    }

    _mergeSubscriptionNodes('server', synced);
    await _persistNodes();
    _lastStatusIsError = false;
    _lastStatusMessage = synced.isNotEmpty
        ? '已从服务端同步 ${synced.length} 个自建代理节点，正在测速...'
        : '服务端暂无已启用的代理监听服务';
    notifyListeners();
    if (synced.isNotEmpty) {
      unawaited(testAllNodesLatency(silent: true));
    }
    return synced.length;
  }

  void _mergeSubscriptionNodes(
    String subscriptionId,
    List<ProxyNode> incoming, {
    bool appendMode = false,
  }) {
    final existingByKey = <String, ProxyNode>{};
    for (final n in _nodes) {
      if (n.subscriptionId == subscriptionId) {
        existingByKey['${n.protocol}|${n.server}|${n.port}|${n.name}'] = n;
      }
    }

    final mergedForSub = <ProxyNode>[
      if (appendMode)
        ..._nodes.where((n) => n.subscriptionId == subscriptionId),
    ];

    for (final node in incoming) {
      final key = '${node.protocol}|${node.server}|${node.port}|${node.name}';
      final prev = existingByKey[key];
      final resolvedNode = prev != null
          ? node.copyWith(
              id: prev.id,
              enabled: prev.enabled,
              favorite: prev.favorite,
              latencyMs: prev.latencyMs,
              tcpPingMs: prev.tcpPingMs,
              speedKbps: prev.speedKbps,
              lastTestedAtMs: prev.lastTestedAtMs,
            )
          : node;
      final existingIdx = mergedForSub.indexWhere(
        (e) =>
            '${e.protocol}|${e.server}|${e.port}|${e.name}' == key ||
            e.id == resolvedNode.id,
      );
      if (existingIdx >= 0) {
        mergedForSub[existingIdx] = resolvedNode;
      } else {
        mergedForSub.add(resolvedNode);
      }
    }

    _nodes = [
      ..._nodes.where((n) => n.subscriptionId != subscriptionId),
      ...mergedForSub,
    ];

    if (_selectedNodeId == null ||
        !_nodes.any((n) => n.id == _selectedNodeId)) {
      _selectedNodeId = activeNode?.id;
    }
  }

  /// Manually add or update a single [ProxyNode].
  Future<void> upsertManualNode(
    ProxyNode node, {
    bool testLatency = true,
  }) async {
    final idx = _nodes.indexWhere((n) => n.id == node.id);
    if (idx >= 0) {
      _nodes[idx] = node;
    } else {
      _nodes.insert(0, node);
    }
    _selectedNodeId ??= node.id;
    _lastStatusIsError = false;
    _lastStatusMessage = '已保存代理节点：${node.displayTitle}';
    notifyListeners();
    await _persistNodes();
    if (testLatency) {
      unawaited(testSingleNodeLatency(node.id));
    }
  }

  /// Toggle favorite/pin status of a node.
  Future<void> toggleNodeFavorite(String nodeId) async {
    final idx = _nodes.indexWhere((n) => n.id == nodeId);
    if (idx < 0) return;
    _nodes[idx] = _nodes[idx].copyWith(favorite: !_nodes[idx].favorite);
    notifyListeners();
    await _persistNodes();
  }

  /// Toggle enabled status of a node.
  Future<void> toggleNodeEnabled(String nodeId, bool enabled) async {
    final idx = _nodes.indexWhere((n) => n.id == nodeId);
    if (idx < 0) return;
    _nodes[idx] = _nodes[idx].copyWith(enabled: enabled);
    notifyListeners();
    await _persistNodes();
  }

  /// Delete a single node.
  Future<void> deleteNode(String nodeId) async {
    _nodes.removeWhere((n) => n.id == nodeId);
    if (_selectedNodeId == nodeId) {
      _selectedNodeId = activeNode?.id;
    }
    notifyListeners();
    await _persistNodes();
  }

  /// Remove all unreachable/timeout nodes.
  Future<int> removeUnreachableNodes() async {
    final before = _nodes.length;
    _nodes.removeWhere((n) => n.isTimeout);
    final removed = before - _nodes.length;
    if (_selectedNodeId != null &&
        !_nodes.any((n) => n.id == _selectedNodeId)) {
      _selectedNodeId = activeNode?.id;
    }
    _lastStatusIsError = false;
    _lastStatusMessage = '已清理 $removed 个超时失效节点';
    notifyListeners();
    await _persistNodes();
    return removed;
  }

  /// Benchmark a single proxy node's real end-to-end tunnel latency and transfer speed.
  Future<int> testSingleNodeLatency(String nodeId) async {
    final idx = _nodes.indexWhere((n) => n.id == nodeId);
    if (idx < 0) return -1;
    final node = _nodes[idx];

    _testingNodeId = nodeId;
    notifyListeners();

    final metrics = await _measureNodeMetrics(node);
    final updatedIdx = _nodes.indexWhere((n) => n.id == nodeId);
    if (updatedIdx >= 0) {
      _nodes[updatedIdx] = _nodes[updatedIdx].copyWith(
        latencyMs: metrics.latencyMs,
        tcpPingMs: metrics.tcpPingMs,
        speedKbps: metrics.speedKbps,
        lastTestedAtMs: DateTime.now().millisecondsSinceEpoch,
      );
    }
    _testingNodeId = null;

    if (metrics.latencyMs > 0) {
      _nodeFailureStreaks[nodeId] = 0;
    }

    if (_selectionMode == ProxySelectionMode.autoFastest) {
      final current = _selectedNodeId != null
          ? _nodes.where((n) => n.id == _selectedNodeId).firstOrNull
          : null;
      if (current == null || !isNodeHealthyAndSmooth(current)) {
        final fastest = fastestNode;
        if (fastest != null) {
          _selectedNodeId = fastest.id;
        }
      }
    }
    notifyListeners();
    await _persistNodes();
    return metrics.latencyMs;
  }

  /// Benchmark all enabled proxy nodes concurrently with real end-to-end tunnel HTTP
  /// probing. In [ProxySelectionMode.autoFastest], keeps the current node if it is
  /// healthy and smooth (`isNodeHealthyAndSmooth`), and only switches to [fastestNode]
  /// when no node is selected yet or the current node is lagging/timeout.
  Future<void> testAllNodesLatency({bool silent = false}) async {
    if (_isTestingNodes || _nodes.isEmpty) return;
    _isTestingNodes = true;
    if (!silent) {
      _lastStatusIsError = false;
      _lastStatusMessage =
          '正在对 ${_nodes.length} 个代理节点执行真实隧道连通性与带宽测速...';
    }
    notifyListeners();

    try {
      const batchSize = 8;
      for (var i = 0; i < _nodes.length; i += batchSize) {
        if (_disposed) return;
        final batch = _nodes.skip(i).take(batchSize).toList();
        final results = await Future.wait(
          batch.map((n) async => MapEntry(n.id, await _measureNodeMetrics(n))),
        );
        final nowMs = DateTime.now().millisecondsSinceEpoch;
        for (final entry in results) {
          final idx = _nodes.indexWhere((n) => n.id == entry.key);
          if (idx >= 0) {
            if (entry.value.latencyMs > 0) {
              _nodeFailureStreaks[entry.key] = 0;
            }
            _nodes[idx] = _nodes[idx].copyWith(
              latencyMs: entry.value.latencyMs,
              tcpPingMs: entry.value.tcpPingMs,
              speedKbps: entry.value.speedKbps,
              lastTestedAtMs: nowMs,
            );
          }
        }
        // Only auto-select during batch progress if no healthy node is currently locked
        if (_selectionMode == ProxySelectionMode.autoFastest) {
          final current = _selectedNodeId != null
              ? _nodes.where((n) => n.id == _selectedNodeId).firstOrNull
              : null;
          if (current == null || !isNodeHealthyAndSmooth(current)) {
            final currentFastest = fastestNode;
            if (currentFastest != null) {
              _selectedNodeId = currentFastest.id;
            }
          }
        }
        notifyListeners();
      }

      final fastest = fastestNode;
      if (_selectionMode == ProxySelectionMode.autoFastest && fastest != null) {
        final current = _selectedNodeId != null
            ? _nodes.where((n) => n.id == _selectedNodeId).firstOrNull
            : null;
        if (current != null && isNodeHealthyAndSmooth(current)) {
          // Keep current smooth node — do NOT switch unnecessarily!
          if (!silent) {
            _lastStatusIsError = false;
            final curSpeed =
                current.speedLabel.isNotEmpty ? ' · ${current.speedLabel}' : '';
            _lastStatusMessage =
                '测速完成：当前节点「${current.displayTitle}」(${current.latencyMs} ms$curSpeed) 稳定流畅，保持不切换（备选最快：${fastest.displayTitle}）';
          }
        } else {
          _selectedNodeId = fastest.id;
          if (!silent) {
            _lastStatusIsError = false;
            final speedTag =
                fastest.speedLabel.isNotEmpty ? ' · ${fastest.speedLabel}' : '';
            _lastStatusMessage =
                '真实隧道测速完成，已切换到可用最快节点：${fastest.displayTitle} (${fastest.latencyMs} ms$speedTag)';
          }
        }
      } else if (!silent) {
        final reachableCount = _nodes.where((n) => n.isReachable).length;
        _lastStatusIsError = reachableCount == 0;
        final speedTag = (fastest != null && fastest.speedLabel.isNotEmpty)
            ? ' · ${fastest.speedLabel}'
            : '';
        _lastStatusMessage = reachableCount > 0
            ? '真实隧道测速完成：$reachableCount / ${_nodes.length} 个节点可用，最优 ${fastest?.displayTitle ?? ""} (${fastest?.latencyMs ?? "-"} ms$speedTag)'
            : '真实隧道测速完成：所有节点均无法完成端到端代理请求，请检查网络或更新订阅';
      }
      await _persistNodes();
    } finally {
      _isTestingNodes = false;
      notifyListeners();
    }
  }

  /// Measures a proxy node's real end-to-end tunnel HTTP latency (`latencyMs`),
  /// entry TCP ping (`tcpPingMs`), and effective payload throughput (`speedKbps`).
  Future<({int latencyMs, int tcpPingMs, int speedKbps})> _measureNodeMetrics(
    ProxyNode node,
  ) async {
    return LocalProxyTunnelBridge.probeNodeRealSpeed(node);
  }

  Future<void> _persistSubscriptions() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await _saveSubscriptionsToPrefs(prefs);
    } catch (_) {}
  }

  Future<void> _saveSubscriptionsToPrefs(SharedPreferences prefs) async {
    await prefs.setString(
      _prefSubscriptionsKey,
      jsonEncode(_subscriptions.map((s) => s.toJson()).toList()),
    );
    unawaited(DesktopConfigBackupService.syncBackupNow());
  }

  Future<void> _persistNodes() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _prefNodesKey,
        jsonEncode(_nodes.map((n) => n.toJson()).toList()),
      );
      if (_selectedNodeId != null && _selectedNodeId!.isNotEmpty) {
        await prefs.setString(_prefSelectedNodeIdKey, _selectedNodeId!);
      }
      unawaited(DesktopConfigBackupService.syncBackupNow());
    } catch (_) {}
  }

  Future<void> _persistScenarioRules() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final map = <String, dynamic>{};
      _scenarioRules.forEach((k, v) {
        map[k.name] = v.toJson();
      });
      await prefs.setString(_prefScenarioRulesKey, jsonEncode(map));
      unawaited(DesktopConfigBackupService.syncBackupNow());
    } catch (_) {}
  }

  @override
  void notifyListeners() {
    if (_disposed) return;
    super.notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _autoFastestTimer?.cancel();
    _localBridge.stop();
    for (final b in _nodeBridges.values) {
      b.stop();
    }
    _nodeBridges.clear();
    super.dispose();
  }
}
