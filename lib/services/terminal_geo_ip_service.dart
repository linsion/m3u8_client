import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'terminal_network_connector.dart';

/// Cached geographic location metadata for a terminal host IP or domain.
class TerminalGeoInfo {
  final String queryHost;
  final String resolvedIp;
  final String country;
  final String countryCode;
  final String region;
  final String city;
  final String isp;
  final String location;
  final bool isPrivate;
  final int fetchedAtMs;

  const TerminalGeoInfo({
    required this.queryHost,
    this.resolvedIp = '',
    this.country = '',
    this.countryCode = '',
    this.region = '',
    this.city = '',
    this.isp = '',
    required this.location,
    this.isPrivate = false,
    required this.fetchedAtMs,
  });

  bool get isValid => location.trim().isNotEmpty;

  /// Converts a 2-letter ISO country code (e.g. `CN`, `JP`, `US`) to its flag emoji.
  String get flagEmoji {
    if (isPrivate) return '';
    final cc = countryCode.trim().toUpperCase();
    if (cc.length != 2) return '';
    final c0 = cc.codeUnitAt(0);
    final c1 = cc.codeUnitAt(1);
    if (c0 < 0x41 || c0 > 0x5A || c1 < 0x41 || c1 > 0x5A) return '';
    return String.fromCharCodes([0x1F1E6 + (c0 - 0x41), 0x1F1E6 + (c1 - 0x41)]);
  }

  /// Compact text for terminal list chips and dropdown items.
  /// Windows' `Segoe UI Emoji` intentionally omits color country-flag glyphs,
  /// so fall back to `[CC]` (e.g. `[JP]`) on Windows instead of rendering broken
  /// regional indicator boxes.
  String get compactLabel {
    final loc = location.trim();
    if (loc.isEmpty) return '';
    if (!isPrivate && Platform.isWindows) {
      final cc = countryCode.trim().toUpperCase();
      if (cc.length == 2) return '[$cc] $loc';
    }
    final flag = flagEmoji;
    return flag.isNotEmpty ? '$flag $loc' : loc;
  }

  String get tooltipText {
    final lines = <String>[
      '归属地：$location',
      if (resolvedIp.isNotEmpty) '解析 IP：$resolvedIp',
      if (isp.isNotEmpty) '运营商：$isp',
    ];
    return lines.join('\n');
  }

  Map<String, dynamic> toJson() => {
        'queryHost': queryHost,
        'resolvedIp': resolvedIp,
        'country': country,
        'countryCode': countryCode,
        'region': region,
        'city': city,
        'isp': isp,
        'location': location,
        'isPrivate': isPrivate,
        'fetchedAtMs': fetchedAtMs,
      };

  factory TerminalGeoInfo.fromJson(Map<String, dynamic> json) {
    return TerminalGeoInfo(
      queryHost: (json['queryHost'] ?? '').toString(),
      resolvedIp: (json['resolvedIp'] ?? '').toString(),
      country: (json['country'] ?? '').toString(),
      countryCode: (json['countryCode'] ?? '').toString(),
      region: (json['region'] ?? '').toString(),
      city: (json['city'] ?? '').toString(),
      isp: (json['isp'] ?? '').toString(),
      location: (json['location'] ?? '').toString(),
      isPrivate: json['isPrivate'] == true,
      fetchedAtMs: int.tryParse((json['fetchedAtMs'] ?? 0).toString()) ?? 0,
    );
  }
}

/// Resolves and caches geographic location for SSH / backend terminal hosts
/// by IP address or domain name.
class TerminalGeoIpService extends ChangeNotifier {
  TerminalGeoIpService._();

  static final TerminalGeoIpService instance = TerminalGeoIpService._();

  static const String prefCacheKey = 'm3u8_terminal_geo_cache_v1';
  static const int _cacheTtlMs = 24 * 60 * 60 * 1000; // 24 hours
  static const int _failureCooldownMs = 10 * 60 * 1000; // 10 minutes
  static const int _maxCacheEntries = 200;

  final Map<String, TerminalGeoInfo> _cache = <String, TerminalGeoInfo>{};
  final Map<String, int> _failedAtMs = <String, int>{};
  final Map<String, Future<TerminalGeoInfo?>> _inFlight =
      <String, Future<TerminalGeoInfo?>>{};
  bool _cacheLoaded = false;

  @visibleForTesting
  Future<TerminalGeoInfo?> Function(
    String host, {
    required bool useSystemDns,
    required String customDns,
  })? customLookupForTesting;

  @visibleForTesting
  void resetCacheForTesting() {
    _cache.clear();
    _failedAtMs.clear();
    _inFlight.clear();
    _cacheLoaded = true;
    notifyListeners();
  }

  static String cacheKeyFor(
    String host, {
    bool useSystemDns = true,
    String customDns = '',
  }) {
    final cleanHost = _stripHostBrackets(host.trim().toLowerCase());
    final dnsPart = useSystemDns ? 'sys' : customDns.trim().toLowerCase();
    return '$cleanHost|$dnsPart';
  }

  static String _stripHostBrackets(String raw) {
    if (raw.startsWith('[') && raw.endsWith(']') && raw.length > 2) {
      return raw.substring(1, raw.length - 1);
    }
    return raw;
  }

  /// Synchronously identifies loopback, LAN, link-local, CGNAT, and Fake-IP hosts.
  static TerminalGeoInfo? classifyLocalOrPrivateHost(String rawHost) {
    final clean = _stripHostBrackets(rawHost.trim().toLowerCase());
    if (clean.isEmpty) return null;
    final nowMs = DateTime.now().millisecondsSinceEpoch;

    if (clean == 'localhost' || clean == '::1' || clean.endsWith('.localhost')) {
      return TerminalGeoInfo(
        queryHost: rawHost.trim(),
        resolvedIp: clean == '::1' ? '::1' : '127.0.0.1',
        location: '本机回环',
        isPrivate: true,
        fetchedAtMs: nowMs,
      );
    }

    if (clean.endsWith('.local')) {
      return TerminalGeoInfo(
        queryHost: rawHost.trim(),
        location: '局域网',
        isPrivate: true,
        fetchedAtMs: nowMs,
      );
    }

    final ip = InternetAddress.tryParse(clean);
    if (ip == null) return null;

    if (ip.type == InternetAddressType.IPv4) {
      final b = ip.rawAddress;
      if (b[0] == 127) {
        return TerminalGeoInfo(
          queryHost: rawHost.trim(),
          resolvedIp: ip.address,
          location: '本机回环',
          isPrivate: true,
          fetchedAtMs: nowMs,
        );
      }
      if (b[0] == 10 ||
          (b[0] == 172 && b[1] >= 16 && b[1] <= 31) ||
          (b[0] == 192 && b[1] == 168)) {
        return TerminalGeoInfo(
          queryHost: rawHost.trim(),
          resolvedIp: ip.address,
          location: '局域网',
          isPrivate: true,
          fetchedAtMs: nowMs,
        );
      }
      if (b[0] == 169 && b[1] == 254) {
        return TerminalGeoInfo(
          queryHost: rawHost.trim(),
          resolvedIp: ip.address,
          location: '链路本地',
          isPrivate: true,
          fetchedAtMs: nowMs,
        );
      }
      if (b[0] == 100 && b[1] >= 64 && b[1] <= 127) {
        return TerminalGeoInfo(
          queryHost: rawHost.trim(),
          resolvedIp: ip.address,
          location: '虚拟内网',
          isPrivate: true,
          fetchedAtMs: nowMs,
        );
      }
      if (b[0] == 198 && (b[1] == 18 || b[1] == 19)) {
        return TerminalGeoInfo(
          queryHost: rawHost.trim(),
          resolvedIp: ip.address,
          location: 'Fake-IP (代理)',
          isPrivate: true,
          fetchedAtMs: nowMs,
        );
      }
    } else if (ip.type == InternetAddressType.IPv6) {
      final b = ip.rawAddress;
      if (ip.isLoopback) {
        return TerminalGeoInfo(
          queryHost: rawHost.trim(),
          resolvedIp: ip.address,
          location: '本机回环',
          isPrivate: true,
          fetchedAtMs: nowMs,
        );
      }
      if (ip.isLinkLocal) {
        return TerminalGeoInfo(
          queryHost: rawHost.trim(),
          resolvedIp: ip.address,
          location: '链路本地',
          isPrivate: true,
          fetchedAtMs: nowMs,
        );
      }
      if ((b[0] & 0xFE) == 0xFC) {
        return TerminalGeoInfo(
          queryHost: rawHost.trim(),
          resolvedIp: ip.address,
          location: '局域网 (IPv6)',
          isPrivate: true,
          fetchedAtMs: nowMs,
        );
      }
    }
    return null;
  }

  Future<void> ensureCacheLoaded() async {
    if (_cacheLoaded) return;
    _cacheLoaded = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(prefCacheKey);
      if (raw == null || raw.isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      var loaded = false;
      decoded.forEach((k, v) {
        if (v is Map) {
          final info = TerminalGeoInfo.fromJson(Map<String, dynamic>.from(v));
          if (info.isValid && nowMs - info.fetchedAtMs < _cacheTtlMs) {
            _cache[k.toString()] = info;
            loaded = true;
          }
        }
      });
      if (loaded) notifyListeners();
    } catch (_) {}
  }

  Future<void> _persistCache() async {
    try {
      if (_cache.length > _maxCacheEntries) {
        final entries = _cache.entries.toList()
          ..sort((a, b) => b.value.fetchedAtMs.compareTo(a.value.fetchedAtMs));
        _cache
          ..clear()
          ..addEntries(entries.take(_maxCacheEntries));
      }
      final prefs = await SharedPreferences.getInstance();
      final encoded = <String, dynamic>{
        for (final e in _cache.entries) e.key: e.value.toJson(),
      };
      await prefs.setString(prefCacheKey, jsonEncode(encoded));
    } catch (_) {}
  }

  /// Synchronously returns cached or private/LAN location if available.
  TerminalGeoInfo? peek(
    String host, {
    bool useSystemDns = true,
    String customDns = '',
  }) {
    final clean = host.trim();
    if (clean.isEmpty) return null;
    final priv = classifyLocalOrPrivateHost(clean);
    if (priv != null) return priv;
    final key = cacheKeyFor(
      clean,
      useSystemDns: useSystemDns,
      customDns: customDns,
    );
    return _cache[key];
  }

  /// Returns true if a lookup is currently running for [host].
  bool isLoading(
    String host, {
    bool useSystemDns = true,
    String customDns = '',
  }) {
    final key = cacheKeyFor(
      host,
      useSystemDns: useSystemDns,
      customDns: customDns,
    );
    return _inFlight.containsKey(key);
  }

  /// Resolves geographic location for [host] (IP or domain).
  /// Uses memory & SharedPreferences cache unless [forceRefresh] is true.
  Future<TerminalGeoInfo?> lookup(
    String host, {
    bool useSystemDns = true,
    String customDns = '',
    bool forceRefresh = false,
  }) async {
    final clean = host.trim();
    if (clean.isEmpty) return null;

    final priv = classifyLocalOrPrivateHost(clean);
    if (priv != null) return priv;

    await ensureCacheLoaded();
    final key = cacheKeyFor(
      clean,
      useSystemDns: useSystemDns,
      customDns: customDns,
    );
    final nowMs = DateTime.now().millisecondsSinceEpoch;

    if (!forceRefresh) {
      final cached = _cache[key];
      if (cached != null && nowMs - cached.fetchedAtMs < _cacheTtlMs) {
        return cached;
      }
      final failedTs = _failedAtMs[key];
      if (failedTs != null && nowMs - failedTs < _failureCooldownMs) {
        return cached;
      }
    }

    final inflight = _inFlight[key];
    if (inflight != null) return inflight;

    final future = _performLookup(
      clean,
      useSystemDns: useSystemDns,
      customDns: customDns,
    );
    _inFlight[key] = future;
    notifyListeners();
    try {
      final result = await future;
      if (result != null && result.isValid) {
        _failedAtMs.remove(key);
        _cache[key] = result;
        unawaited(_persistCache());
      } else {
        _failedAtMs[key] = DateTime.now().millisecondsSinceEpoch;
      }
      return result;
    } finally {
      _inFlight.remove(key);
      notifyListeners();
    }
  }

  Future<TerminalGeoInfo?> _performLookup(
    String host, {
    required bool useSystemDns,
    required String customDns,
  }) async {
    final hook = customLookupForTesting;
    if (hook != null) {
      return hook(
        host,
        useSystemDns: useSystemDns,
        customDns: customDns,
      );
    }

    // Avoid launching real DNS/HTTP timeout timers in Flutter widget tests
    // unless a test explicitly installs [customLookupForTesting].
    if (Platform.environment.containsKey('FLUTTER_TEST')) {
      return null;
    }

    final unbracketed = _stripHostBrackets(host);
    String targetIp = unbracketed;
    if (InternetAddress.tryParse(unbracketed) == null) {
      final resolved = await _resolveDomainToIp(
        unbracketed,
        useSystemDns: useSystemDns,
        customDns: customDns,
      );
      if (resolved != null && resolved.isNotEmpty) {
        final privResolved = classifyLocalOrPrivateHost(resolved);
        if (privResolved != null && !privResolved.location.startsWith('Fake-IP')) {
          return TerminalGeoInfo(
            queryHost: host,
            resolvedIp: resolved,
            location: privResolved.location,
            isPrivate: true,
            fetchedAtMs: DateTime.now().millisecondsSinceEpoch,
          );
        }
        // If system DNS returned a Fake-IP, bypass it via DoH so GeoIP still works.
        if (privResolved != null && privResolved.location.startsWith('Fake-IP')) {
          final dohIp = await _resolveDomainToIp(
            unbracketed,
            useSystemDns: false,
            customDns: '',
          );
          targetIp = (dohIp != null && dohIp.isNotEmpty) ? dohIp : unbracketed;
        } else {
          targetIp = resolved;
        }
      }
    }

    final encoded = Uri.encodeComponent(targetIp);
    final hc = HttpClient()
      ..connectionTimeout = const Duration(seconds: 4)
      ..badCertificateCallback = (_, __, ___) => true;
    try {
      // 1. Primary: ip-api.com (Chinese region/city/ISP names)
      final fromIpApi = await _queryIpApi(
        hc,
        queryHost: host,
        target: encoded,
        fallbackIp: InternetAddress.tryParse(targetIp) != null ? targetIp : '',
      );
      if (fromIpApi != null) return fromIpApi;

      // 2. Fallback: ipwho.is (HTTPS, Chinese region/city/ISP names)
      return await _queryIpWhoIs(
        hc,
        queryHost: host,
        target: encoded,
        fallbackIp: InternetAddress.tryParse(targetIp) != null ? targetIp : '',
      );
    } finally {
      hc.close(force: true);
    }
  }

  Future<String?> _resolveDomainToIp(
    String domain, {
    required bool useSystemDns,
    required String customDns,
  }) async {
    try {
      if (!useSystemDns) {
        return await TerminalNetworkConnector.resolveHost(
          domain,
          useSystemDns: false,
          customDns: customDns,
          timeout: const Duration(seconds: 4),
        );
      }
      final addrs = await InternetAddress.lookup(domain)
          .timeout(const Duration(seconds: 3));
      final ipv4 = addrs
          .where((a) => a.type == InternetAddressType.IPv4)
          .firstOrNull;
      return (ipv4 ?? addrs.firstOrNull)?.address;
    } catch (_) {
      return null;
    }
  }

  static String formatLocationParts({
    required String country,
    required String region,
    required String city,
  }) {
    final c = country.trim();
    final r = region.trim();
    final ci = city.trim();
    final parts = <String>[
      if (c.isNotEmpty) c,
      if (r.isNotEmpty && r != c) r,
      if (ci.isNotEmpty && ci != r && ci != c) ci,
    ];
    return parts.join(' · ');
  }

  Future<TerminalGeoInfo?> _queryIpApi(
    HttpClient hc, {
    required String queryHost,
    required String target,
    required String fallbackIp,
  }) async {
    try {
      final uri = Uri.parse(
        'http://ip-api.com/json/$target?lang=zh-CN&fields=status,country,countryCode,regionName,city,isp,org,query',
      );
      final req = await hc.getUrl(uri).timeout(const Duration(seconds: 4));
      req.headers.set('User-Agent', 'Mozilla/5.0');
      final resp = await req.close().timeout(const Duration(seconds: 4));
      if (resp.statusCode != 200) {
        await resp.drain<void>();
        return null;
      }
      final body = await resp.transform(utf8.decoder).join();
      final decoded = jsonDecode(body);
      if (decoded is Map && decoded['status'] == 'success') {
        final country = (decoded['country'] ?? '').toString().trim();
        final countryCode = (decoded['countryCode'] ?? '').toString().trim();
        final region = (decoded['regionName'] ?? '').toString().trim();
        final city = (decoded['city'] ?? '').toString().trim();
        final isp = (decoded['isp'] ?? decoded['org'] ?? '').toString().trim();
        final ip = (decoded['query'] ?? fallbackIp).toString().trim();
        final loc = formatLocationParts(
          country: country,
          region: region,
          city: city,
        );
        if (loc.isNotEmpty) {
          return TerminalGeoInfo(
            queryHost: queryHost,
            resolvedIp: ip,
            country: country,
            countryCode: countryCode,
            region: region,
            city: city,
            isp: isp,
            location: loc,
            fetchedAtMs: DateTime.now().millisecondsSinceEpoch,
          );
        }
      }
    } catch (_) {}
    return null;
  }

  Future<TerminalGeoInfo?> _queryIpWhoIs(
    HttpClient hc, {
    required String queryHost,
    required String target,
    required String fallbackIp,
  }) async {
    try {
      final uri = Uri.parse('https://ipwho.is/$target?lang=zh-CN');
      final req = await hc.getUrl(uri).timeout(const Duration(seconds: 4));
      req.headers.set('User-Agent', 'Mozilla/5.0');
      final resp = await req.close().timeout(const Duration(seconds: 4));
      if (resp.statusCode != 200) {
        await resp.drain<void>();
        return null;
      }
      final body = await resp.transform(utf8.decoder).join();
      final decoded = jsonDecode(body);
      if (decoded is Map && decoded['success'] == true) {
        final country = (decoded['country'] ?? '').toString().trim();
        final countryCode = (decoded['country_code'] ?? '').toString().trim();
        final region = (decoded['region'] ?? '').toString().trim();
        final city = (decoded['city'] ?? '').toString().trim();
        final conn = decoded['connection'];
        final isp = conn is Map
            ? (conn['isp'] ?? conn['org'] ?? '').toString().trim()
            : '';
        final ip = (decoded['ip'] ?? fallbackIp).toString().trim();
        final loc = formatLocationParts(
          country: country,
          region: region,
          city: city,
        );
        if (loc.isNotEmpty) {
          return TerminalGeoInfo(
            queryHost: queryHost,
            resolvedIp: ip,
            country: country,
            countryCode: countryCode,
            region: region,
            city: city,
            isp: isp,
            location: loc,
            fetchedAtMs: DateTime.now().millisecondsSinceEpoch,
          );
        }
      }
    } catch (_) {}
    return null;
  }
}
