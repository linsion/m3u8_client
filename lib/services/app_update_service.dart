import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';

import 'desktop_config_backup_service.dart';
import 'proxy_routing_service.dart';

enum AppUpdateTargetPlatform {
  android,
  androidTv,
  macos,
  windows,
  linux,
  ios,
}

extension AppUpdateTargetPlatformMeta on AppUpdateTargetPlatform {
  String get displayName {
    switch (this) {
      case AppUpdateTargetPlatform.android:
        return 'Android 手机/平板';
      case AppUpdateTargetPlatform.androidTv:
        return 'Android TV 电视端';
      case AppUpdateTargetPlatform.macos:
        return 'macOS 桌面端';
      case AppUpdateTargetPlatform.windows:
        return 'Windows 桌面端';
      case AppUpdateTargetPlatform.linux:
        return 'Linux 桌面端';
      case AppUpdateTargetPlatform.ios:
        return 'iOS / iPadOS';
    }
  }

  bool get supportsSilentInPlaceRestart =>
      this == AppUpdateTargetPlatform.macos ||
      this == AppUpdateTargetPlatform.windows ||
      this == AppUpdateTargetPlatform.linux;
}

enum AppUpdateStatus {
  idle,
  checking,
  upToDate,
  updateAvailable,
  downloading,
  verifying,
  readyToInstall,
  permissionRequired,
  installing,
  error,
}

class ReleaseAssetInfo {
  final String name;
  final String downloadUrl;
  final int sizeBytes;
  final String contentType;

  const ReleaseAssetInfo({
    required this.name,
    required this.downloadUrl,
    required this.sizeBytes,
    this.contentType = '',
  });

  factory ReleaseAssetInfo.fromJson(Map<String, dynamic> json) {
    return ReleaseAssetInfo(
      name: (json['name'] ?? '').toString().trim(),
      downloadUrl: (json['browser_download_url'] ?? '').toString().trim(),
      sizeBytes: int.tryParse((json['size'] ?? 0).toString()) ?? 0,
      contentType: (json['content_type'] ?? '').toString().trim(),
    );
  }

  String get formattedSize {
    if (sizeBytes <= 0) return '大小未知';
    final mb = sizeBytes / (1024 * 1024);
    if (mb >= 1.0) {
      return '${mb.toStringAsFixed(1)} MB';
    }
    final kb = sizeBytes / 1024;
    return '${kb.toStringAsFixed(0)} KB';
  }
}

class AppReleaseInfo {
  final String tagName;
  final String version;
  final String title;
  final String releaseNotes;
  final String htmlUrl;
  final DateTime? publishedAt;
  final bool isPrerelease;
  final List<ReleaseAssetInfo> assets;
  final ReleaseAssetInfo? matchedAsset;
  final ReleaseAssetInfo? fallbackDmgAsset;
  final ReleaseAssetInfo? sha256SumsAsset;
  final String? expectedSha256;

  const AppReleaseInfo({
    required this.tagName,
    required this.version,
    required this.title,
    required this.releaseNotes,
    required this.htmlUrl,
    this.publishedAt,
    this.isPrerelease = false,
    this.assets = const <ReleaseAssetInfo>[],
    this.matchedAsset,
    this.fallbackDmgAsset,
    this.sha256SumsAsset,
    this.expectedSha256,
  });

  AppReleaseInfo copyWith({
    ReleaseAssetInfo? matchedAsset,
    ReleaseAssetInfo? fallbackDmgAsset,
    ReleaseAssetInfo? sha256SumsAsset,
    String? expectedSha256,
  }) {
    return AppReleaseInfo(
      tagName: tagName,
      version: version,
      title: title,
      releaseNotes: releaseNotes,
      htmlUrl: htmlUrl,
      publishedAt: publishedAt,
      isPrerelease: isPrerelease,
      assets: assets,
      matchedAsset: matchedAsset ?? this.matchedAsset,
      fallbackDmgAsset: fallbackDmgAsset ?? this.fallbackDmgAsset,
      sha256SumsAsset: sha256SumsAsset ?? this.sha256SumsAsset,
      expectedSha256: expectedSha256 ?? this.expectedSha256,
    );
  }

  String get displayVersion =>
      version.startsWith('v') ? version : 'v$version';

  String get formattedPublishedDate {
    final dt = publishedAt?.toLocal();
    if (dt == null) return '';
    final y = dt.year.toString().padLeft(4, '0');
    final m = dt.month.toString().padLeft(2, '0');
    final d = dt.day.toString().padLeft(2, '0');
    return '$y-$m-$d';
  }
}

typedef UpdateHttpTextFetcher = Future<({int statusCode, String body, Map<String, String> headers})>
    Function(Uri uri, {bool followRedirects, Map<String, String>? headers});

typedef UpdateHttpStreamFetcher = Future<({int statusCode, int contentLength, Stream<List<int>> stream})>
    Function(Uri uri);

typedef UpdateHttpClientFactory = HttpClient Function(String findProxyDirective);

typedef PlatformInstallerOverride = Future<bool> Function(
  String filePath,
  AppReleaseInfo release,
  AppUpdateTargetPlatform platform,
);

/// Exact millisecond sliding-window + Exponential Moving Average (EMA) bandwidth & ETA estimator.
/// Eliminates the wild speed spikes/drops caused by OS socket buffer coalescing,
/// TLS record framing, and TCP congestion-window sawtooth bursts.
class UpdateSpeedEstimator {
  static const int windowDurationMs = 4000; // 4.0-second exact rolling window
  static const int _coalesceGranularityMs = 20;

  final List<({int timeMs, int bytes})> _samples = <({int timeMs, int bytes})>[];
  int? _startMs;
  int _windowBytes = 0;
  int _totalRecordedBytes = 0;
  double _emaBytesPerSec = 0.0;

  void reset({int? nowMs}) {
    _samples.clear();
    _startMs = nowMs;
    _windowBytes = 0;
    _totalRecordedBytes = 0;
    _emaBytesPerSec = 0.0;
  }

  void _pruneExpired(int nowMs) {
    _startMs ??= nowMs;
    final cutoffMs = nowMs - windowDurationMs;
    var removeCount = 0;
    while (removeCount < _samples.length &&
        _samples[removeCount].timeMs <= cutoffMs) {
      _windowBytes -= _samples[removeCount].bytes;
      removeCount++;
    }
    if (removeCount > 0) {
      _samples.removeRange(0, removeCount);
      if (_windowBytes < 0) _windowBytes = 0;
    }
  }

  void recordBytes(int deltaBytes, {int? nowMs}) {
    if (deltaBytes <= 0) return;
    final t = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    _pruneExpired(t);
    if (_samples.isNotEmpty &&
        (t - _samples.last.timeMs).abs() < _coalesceGranularityMs) {
      final last = _samples.removeLast();
      _samples.add((timeMs: last.timeMs, bytes: last.bytes + deltaBytes));
    } else {
      _samples.add((timeMs: t, bytes: deltaBytes));
    }
    _windowBytes += deltaBytes;
    _totalRecordedBytes += deltaBytes;
  }

  int sampleSpeedBytesPerSec({int? nowMs}) {
    final t = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    _pruneExpired(t);
    if (_startMs == null || _totalRecordedBytes <= 0) return 0;

    final elapsedTotalMs = math.max(1, t - _startMs!);
    final activeWindowMs = math.min(elapsedTotalMs, windowDurationMs);
    final denomMs = math.max(300, activeWindowMs);
    final windowBps = (_windowBytes * 1000.0) / denomMs;

    if (elapsedTotalMs <= 1200 || _emaBytesPerSec <= 0.0) {
      _emaBytesPerSec = windowBps;
    } else if (_windowBytes == 0) {
      _emaBytesPerSec *= 0.65;
      if (_emaBytesPerSec < 512.0) {
        _emaBytesPerSec = 0.0;
      }
    } else {
      _emaBytesPerSec = (_emaBytesPerSec * 0.78) + (windowBps * 0.22);
    }
    return _emaBytesPerSec.round();
  }

  int? estimateRemainingSeconds({
    required int downloadedBytes,
    required int totalBytes,
    int? currentSpeedBps,
  }) {
    if (totalBytes <= 0 || downloadedBytes >= totalBytes) return null;
    final bps = currentSpeedBps ?? _emaBytesPerSec.round();
    if (bps <= 0) return null;
    return ((totalBytes - downloadedBytes) / bps).ceil();
  }
}

class _UpdateDownloadRoute {
  final Uri uri;
  final String findProxyDirective;
  final String label;
  final bool isMirror;

  const _UpdateDownloadRoute({
    required this.uri,
    required this.findProxyDirective,
    required this.label,
    required this.isMirror,
  });
}

class _ProbedUpdateRoute {
  final _UpdateDownloadRoute route;
  final bool supportsRange;
  final int totalBytes;
  final double throughputBps;
  final int latencyMs;
  final Uint8List initialBytes;

  const _ProbedUpdateRoute({
    required this.route,
    required this.supportsRange,
    required this.totalBytes,
    required this.throughputBps,
    required this.latencyMs,
    required this.initialBytes,
  });
}

class _RouteRuntimeStats {
  final _ProbedUpdateRoute probed;
  final HttpClient client;
  int activeWorkers = 0;
  int consecutiveFailures = 0;
  double recentSpeedBps;

  _RouteRuntimeStats({
    required this.probed,
    required this.client,
  }) : recentSpeedBps = math.max(64 * 1024.0, probed.throughputBps);

  double get selectionScore {
    final loadFactor = 1.0 + (activeWorkers * 0.35);
    final penaltyFactor = 1.0 + (consecutiveFailures * 2.5);
    return recentSpeedBps / (loadFactor * penaltyFactor);
  }
}

class _DownloadSegment {
  final int index;
  final int start; // inclusive
  final int end; // inclusive
  bool completed = false;
  int activeAttempts = 0;
  int failedAttempts = 0;
  int inFlightBytes = 0;
  int startedAtMs = 0;

  _DownloadSegment({
    required this.index,
    required this.start,
    required this.end,
  });

  int get length => end - start + 1;
}

class _SerializedRafWriter {
  final RandomAccessFile _raf;
  Future<void> _chain = Future<void>.value();
  bool _closed = false;

  _SerializedRafWriter(this._raf);

  Future<void> writeAt(
    int offset,
    Uint8List bytes, {
    bool Function()? skipIf,
  }) {
    if (bytes.isEmpty || _closed) return _chain;
    final op = _chain.then((_) async {
      if (_closed) return;
      if (skipIf != null && skipIf()) return;
      await _raf.setPosition(offset);
      await _raf.writeFrom(bytes);
    });
    _chain = op.catchError((_) {});
    return op;
  }

  Future<bool> completeSegmentAtomically(
    _DownloadSegment segment,
    Uint8List fullSegmentBytes,
  ) {
    if (_closed) return Future<bool>.value(false);
    final op = _chain.then<bool>((_) async {
      if (_closed || segment.completed) return false;
      segment.completed = true;
      segment.inFlightBytes = 0;
      await _raf.setPosition(segment.start);
      await _raf.writeFrom(fullSegmentBytes);
      return true;
    });
    _chain = op.then((_) {}).catchError((_) {});
    return op;
  }

  Future<void> finalizeAndClose(int expectedLength) {
    final op = _chain.then((_) async {
      if (_closed) return;
      _closed = true;
      await _raf.truncate(expectedLength);
      await _raf.flush();
      await _raf.close();
    });
    _chain = op.catchError((_) {});
    return op;
  }

  Future<void> abortAndClose() {
    _closed = true;
    final op = _chain.then((_) async {
      try {
        await _raf.close();
      } catch (_) {}
    });
    _chain = op.catchError((_) {});
    return op;
  }
}

/// Cross-platform automatic update checker, resilient high-speed multi-connection
/// downloader (Parallel Route Racing + Multi-Thread HTTP Range + Smooth EMA Speed
/// + SHA-256 cryptographic verification), and native self-installer across:
/// Android, Android TV, macOS, Windows, Linux, and iOS/iPadOS.
class AppUpdateService extends ChangeNotifier {
  static const String githubOwner = 'linsion';
  static const String githubRepo = 'm3u8_client';
  static const String githubReleasesHtmlUrl =
      'https://github.com/$githubOwner/$githubRepo/releases';
  static const String githubLatestApiUrl =
      'https://api.github.com/repos/$githubOwner/$githubRepo/releases/latest';
  static const String githubReleasesListApiUrl =
      'https://api.github.com/repos/$githubOwner/$githubRepo/releases?per_page=8';
  static const String githubLatestRedirectUrl =
      'https://github.com/$githubOwner/$githubRepo/releases/latest';

  static const List<String> builtinGithubMirrors = <String>[
    'https://ghfast.top/',
    'https://gh-proxy.com/',
    'https://ghproxy.net/',
    'https://mirror.ghproxy.com/',
  ];

  static const int _kProbeRangeBytes = 65536; // 64 KB bandwidth & magic-header probe
  static const int _kMinParallelFileBytes = 512 * 1024; // >= 512 KB uses parallel ranges
  static const int _kDiskWriteBufferBytes = 256 * 1024; // 256 KB buffered disk flush

  static const MethodChannel _androidUpdaterChannel =
      MethodChannel('com.linsion.m3u8_client/app_updater');

  static const String _prefAutoCheckKey = 'm3u8_auto_check_update_v1';
  static const String _prefAutoDownloadKey = 'm3u8_auto_download_update_v1';
  static const String _prefIncludePrereleaseKey =
      'm3u8_include_prerelease_update_v1';
  static const String _prefSkippedVersionKey = 'm3u8_skipped_update_version_v1';
  static const String _prefUseMirrorAccelerationKey =
      'm3u8_update_mirror_accel_v1';

  static final AppUpdateService instance = AppUpdateService();

  final UpdateHttpTextFetcher? _customTextFetcher;
  final UpdateHttpStreamFetcher? _customStreamFetcher;
  final UpdateHttpClientFactory? _httpClientFactory;
  final PlatformInstallerOverride? _customInstaller;
  final String? _overrideCurrentVersion;
  final AppUpdateTargetPlatform? _overridePlatform;
  final List<String>? _overrideAndroidAbis;
  final Future<Directory> Function()? _tempDirProvider;
  final List<String>? _customMirrors;
  final int maxParallelConnections;
  final int? _segmentSizeOverride;

  AppUpdateService({
    UpdateHttpTextFetcher? customTextFetcher,
    UpdateHttpStreamFetcher? customStreamFetcher,
    UpdateHttpClientFactory? httpClientFactory,
    PlatformInstallerOverride? customInstaller,
    String? overrideCurrentVersion,
    AppUpdateTargetPlatform? overridePlatform,
    List<String>? overrideAndroidAbis,
    Future<Directory> Function()? tempDirProvider,
    List<String>? customMirrors,
    this.maxParallelConnections = 6,
    int? segmentSizeOverride,
  })  : _customTextFetcher = customTextFetcher,
        _customStreamFetcher = customStreamFetcher,
        _httpClientFactory = httpClientFactory,
        _customInstaller = customInstaller,
        _overrideCurrentVersion = overrideCurrentVersion,
        _overridePlatform = overridePlatform,
        _overrideAndroidAbis = overrideAndroidAbis,
        _tempDirProvider = tempDirProvider,
        _customMirrors = customMirrors,
        _segmentSizeOverride = segmentSizeOverride;

  List<String> get _effectiveMirrors => _customMirrors ?? builtinGithubMirrors;

  ProxyRoutingService? proxyService;
  bool isTvMode = false;

  bool _initialized = false;
  bool _autoCheckEnabled = true;
  bool _autoDownloadEnabled = false;
  bool _includePrerelease = false;
  bool _useMirrorAcceleration = true;
  String _skippedVersion = '';

  AppUpdateStatus _status = AppUpdateStatus.idle;
  String _currentVersion = '';
  AppReleaseInfo? _latestRelease;
  String _statusMessage = '';
  String _errorMessage = '';

  double _downloadProgress = 0.0;
  int _downloadedBytes = 0;
  int _totalBytes = 0;
  int _downloadSpeedBytesPerSec = 0;
  int? _estimatedRemainingSeconds;
  String _activeDownloadRouteLabel = '';
  int _activeDownloadThreads = 1;
  String? _downloadedFilePath;
  bool _sha256Verified = false;
  bool _pendingAndroidInstallOnResume = false;
  bool _hasPromptedThisSession = false;
  DateTime? _lastCheckedAt;

  final Set<HttpClient> _activeHttpClients = <HttpClient>{};
  final UpdateSpeedEstimator _speedEstimator = UpdateSpeedEstimator();
  Timer? _downloadUiTicker;
  bool _downloadCancelled = false;

  bool get autoCheckEnabled => _autoCheckEnabled;
  bool get autoDownloadEnabled => _autoDownloadEnabled;
  bool get includePrerelease => _includePrerelease;
  bool get useMirrorAcceleration => _useMirrorAcceleration;
  String get skippedVersion => _skippedVersion;

  AppUpdateStatus get status => _status;
  String get currentVersion => _currentVersion;
  AppReleaseInfo? get latestRelease => _latestRelease;
  String get statusMessage => _statusMessage;
  String get errorMessage => _errorMessage;

  double get downloadProgress => _downloadProgress;
  int get downloadedBytes => _downloadedBytes;
  int get totalBytes => _totalBytes;
  int get downloadSpeedBytesPerSec => _downloadSpeedBytesPerSec;
  int? get estimatedRemainingSeconds => _estimatedRemainingSeconds;
  String get activeDownloadRouteLabel => _activeDownloadRouteLabel;
  int get activeDownloadThreads => _activeDownloadThreads;
  String? get downloadedFilePath => _downloadedFilePath;
  bool get sha256Verified => _sha256Verified;
  bool get hasPromptedThisSession => _hasPromptedThisSession;
  DateTime? get lastCheckedAt => _lastCheckedAt;

  bool get hasUpdate {
    final rel = _latestRelease;
    if (rel == null) return false;
    if (_currentVersion.isEmpty) return false;
    return compareVersions(rel.version, _currentVersion) > 0;
  }

  bool get shouldShowBadge {
    final rel = _latestRelease;
    if (rel == null || !hasUpdate) return false;
    if (_skippedVersion.isNotEmpty &&
        normalizeVersion(rel.version) == normalizeVersion(_skippedVersion)) {
      return false;
    }
    return true;
  }

  void markPromptedThisSession() {
    _hasPromptedThisSession = true;
  }

  Future<void> ensureInitialized() async {
    if (_initialized) return;
    _initialized = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      _autoCheckEnabled = prefs.getBool(_prefAutoCheckKey) ?? true;
      _autoDownloadEnabled = prefs.getBool(_prefAutoDownloadKey) ?? false;
      _includePrerelease = prefs.getBool(_prefIncludePrereleaseKey) ?? false;
      _useMirrorAcceleration =
          prefs.getBool(_prefUseMirrorAccelerationKey) ?? true;
      _skippedVersion = prefs.getString(_prefSkippedVersionKey) ?? '';
    } catch (_) {}

    if (_overrideCurrentVersion != null &&
        _overrideCurrentVersion.trim().isNotEmpty) {
      _currentVersion = normalizeVersion(_overrideCurrentVersion);
    } else {
      try {
        final info = await PackageInfo.fromPlatform();
        _currentVersion = normalizeVersion(info.version);
      } catch (_) {}
    }
    notifyListeners();
  }

  Future<void> setAutoCheckEnabled(bool value) async {
    await ensureInitialized();
    _autoCheckEnabled = value;
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_prefAutoCheckKey, value);
    } catch (_) {}
  }

  Future<void> setAutoDownloadEnabled(bool value) async {
    await ensureInitialized();
    _autoDownloadEnabled = value;
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_prefAutoDownloadKey, value);
    } catch (_) {}
  }

  Future<void> setIncludePrerelease(bool value) async {
    await ensureInitialized();
    _includePrerelease = value;
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_prefIncludePrereleaseKey, value);
    } catch (_) {}
  }

  Future<void> setUseMirrorAcceleration(bool value) async {
    await ensureInitialized();
    _useMirrorAcceleration = value;
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_prefUseMirrorAccelerationKey, value);
    } catch (_) {}
  }

  Future<void> skipVersion(String version) async {
    await ensureInitialized();
    _skippedVersion = normalizeVersion(version);
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_prefSkippedVersionKey, _skippedVersion);
    } catch (_) {}
  }

  Future<void> clearSkippedVersion() async {
    _skippedVersion = '';
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_prefSkippedVersionKey);
    } catch (_) {}
  }

  AppUpdateTargetPlatform resolveTargetPlatform() {
    if (_overridePlatform != null) return _overridePlatform;
    if (Platform.isAndroid) {
      return isTvMode
          ? AppUpdateTargetPlatform.androidTv
          : AppUpdateTargetPlatform.android;
    }
    if (Platform.isMacOS) return AppUpdateTargetPlatform.macos;
    if (Platform.isWindows) return AppUpdateTargetPlatform.windows;
    if (Platform.isLinux) return AppUpdateTargetPlatform.linux;
    if (Platform.isIOS) return AppUpdateTargetPlatform.ios;
    return AppUpdateTargetPlatform.macos;
  }

  Future<List<String>> _getAndroidAbis() async {
    if (_overrideAndroidAbis != null) return _overrideAndroidAbis;
    if (!Platform.isAndroid) return const <String>[];
    try {
      final res =
          await _androidUpdaterChannel.invokeMethod<List<dynamic>>('getDeviceAbis');
      if (res != null) {
        return res
            .map((e) => e.toString().trim())
            .where((s) => s.isNotEmpty)
            .toList();
      }
    } catch (_) {}
    return const <String>[];
  }

  /// Normalizes version strings like `v1.5.0+2070` -> `1.5.0`, `V1.5.1-beta.1` -> `1.5.1-beta.1`.
  static String normalizeVersion(String raw) {
    var s = raw.trim();
    if (s.startsWith('v') || s.startsWith('V')) {
      s = s.substring(1).trim();
    }
    final plusIdx = s.indexOf('+');
    if (plusIdx >= 0) {
      s = s.substring(0, plusIdx).trim();
    }
    return s;
  }

  /// Compares two semantic version strings (`a` vs `b`).
  /// Returns `> 0` if `a > b`, `< 0` if `a < b`, and `0` if equal.
  static int compareVersions(String a, String b) {
    final normA = normalizeVersion(a);
    final normB = normalizeVersion(b);
    if (normA == normB) return 0;
    if (normA.isEmpty) return -1;
    if (normB.isEmpty) return 1;

    final dashA = normA.indexOf('-');
    final coreA = dashA >= 0 ? normA.substring(0, dashA) : normA;
    final preA = dashA >= 0 ? normA.substring(dashA + 1) : '';

    final dashB = normB.indexOf('-');
    final coreB = dashB >= 0 ? normB.substring(0, dashB) : normB;
    final preB = dashB >= 0 ? normB.substring(dashB + 1) : '';

    final partsA =
        coreA.split('.').map((p) => int.tryParse(p.trim()) ?? 0).toList();
    final partsB =
        coreB.split('.').map((p) => int.tryParse(p.trim()) ?? 0).toList();
    final maxLen =
        partsA.length > partsB.length ? partsA.length : partsB.length;

    for (var i = 0; i < maxLen; i++) {
      final va = i < partsA.length ? partsA[i] : 0;
      final vb = i < partsB.length ? partsB[i] : 0;
      if (va != vb) return va.compareTo(vb);
    }

    // Core numeric versions are equal: stable release > pre-release!
    if (preA.isEmpty && preB.isEmpty) return 0;
    if (preA.isEmpty && preB.isNotEmpty) return 1;
    if (preA.isNotEmpty && preB.isEmpty) return -1;

    final segsA = preA.split('.');
    final segsB = preB.split('.');
    final minSegs =
        segsA.length < segsB.length ? segsA.length : segsB.length;
    for (var i = 0; i < minSegs; i++) {
      final na = int.tryParse(segsA[i]);
      final nb = int.tryParse(segsB[i]);
      if (na != null && nb != null) {
        if (na != nb) return na.compareTo(nb);
      } else {
        final cmp = segsA[i].compareTo(segsB[i]);
        if (cmp != 0) return cmp;
      }
    }
    return segsA.length.compareTo(segsB.length);
  }

  /// Parses `SHA256SUMS.txt` lines (`<64-char-hex>  <filename>`) into `{filename: sha256}`.
  static Map<String, String> parseSha256Sums(String content) {
    final map = <String, String>{};
    final reg = RegExp(r'^([a-fA-F0-9]{64})\s+\*?(.+)$');
    for (final rawLine in const LineSplitter().convert(content)) {
      final line = rawLine.trim();
      if (line.isEmpty || line.startsWith('#')) continue;
      final m = reg.firstMatch(line);
      if (m != null) {
        final hash = m.group(1)!.toLowerCase();
        var fileName = m.group(2)!.trim();
        if (fileName.contains('/')) {
          fileName = fileName.split('/').last;
        }
        map[fileName] = hash;
      }
    }
    return map;
  }

  /// Selects the optimal release asset for [platform] and [androidAbis].
  static ({
    ReleaseAssetInfo? primary,
    ReleaseAssetInfo? fallbackDmg,
    ReleaseAssetInfo? sha256Sums,
  }) selectBestAssetForPlatform({
    required List<ReleaseAssetInfo> assets,
    required AppUpdateTargetPlatform platform,
    List<String> androidAbis = const <String>[],
  }) {
    ReleaseAssetInfo? sha256Sums;
    for (final a in assets) {
      final lower = a.name.toLowerCase();
      if (lower == 'sha256sums.txt' || lower.endsWith('sha256sums.txt')) {
        sha256Sums = a;
        break;
      }
    }

    ReleaseAssetInfo? findFirst(bool Function(String lowerName) predicate) {
      for (final a in assets) {
        if (a.downloadUrl.isEmpty) continue;
        if (predicate(a.name.toLowerCase())) return a;
      }
      return null;
    }

    switch (platform) {
      case AppUpdateTargetPlatform.android:
      case AppUpdateTargetPlatform.androidTv:
        // 1. Prefer exact ABI match first so devices download smaller native APK (~50% smaller)
        for (final abi in androidAbis) {
          final lowerAbi = abi.toLowerCase();
          if (lowerAbi.isEmpty) continue;
          final matchedAbi = findFirst(
            (n) => n.endsWith('.apk') && n.contains(lowerAbi),
          );
          if (matchedAbi != null) {
            return (
              primary: matchedAbi,
              fallbackDmg: null,
              sha256Sums: sha256Sums,
            );
          }
        }
        if (platform == AppUpdateTargetPlatform.androidTv) {
          final tvApk = findFirst(
                (n) => n.endsWith('.apk') && n.contains('androidtv'),
              ) ??
              findFirst(
                (n) => n.endsWith('.apk') && n.contains('universal'),
              ) ??
              findFirst((n) => n.endsWith('.apk'));
          return (primary: tvApk, fallbackDmg: null, sha256Sums: sha256Sums);
        } else {
          final phoneApk = findFirst(
                (n) =>
                    n.endsWith('.apk') &&
                    n.contains('android-universal'),
              ) ??
              findFirst(
                (n) =>
                    n.endsWith('.apk') &&
                    !n.contains('androidtv') &&
                    n.contains('universal'),
              ) ??
              findFirst((n) => n.endsWith('.apk'));
          return (primary: phoneApk, fallbackDmg: null, sha256Sums: sha256Sums);
        }

      case AppUpdateTargetPlatform.macos:
        final zipAsset = findFirst(
          (n) =>
              (n.contains('macos') || n.contains('darwin') || n.contains('osx')) &&
              n.endsWith('.zip'),
        );
        final dmgAsset = findFirst(
          (n) =>
              (n.contains('macos') || n.contains('darwin') || n.contains('osx')) &&
              n.endsWith('.dmg'),
        );
        return (
          primary: zipAsset ?? dmgAsset,
          fallbackDmg: dmgAsset,
          sha256Sums: sha256Sums,
        );

      case AppUpdateTargetPlatform.windows:
        final winAsset = findFirst(
              (n) =>
                  (n.contains('windows') || n.contains('win')) &&
                  (n.endsWith('.zip') || n.endsWith('.exe')),
            ) ??
            findFirst((n) => n.endsWith('.exe'));
        return (primary: winAsset, fallbackDmg: null, sha256Sums: sha256Sums);

      case AppUpdateTargetPlatform.linux:
        final linuxAsset = findFirst(
          (n) =>
              n.contains('linux') &&
              (n.endsWith('.tar.gz') ||
                  n.endsWith('.tgz') ||
                  n.endsWith('.appimage') ||
                  n.endsWith('.deb')),
        );
        return (primary: linuxAsset, fallbackDmg: null, sha256Sums: sha256Sums);

      case AppUpdateTargetPlatform.ios:
        final iosAsset = findFirst(
          (n) =>
              n.endsWith('.ipa') &&
              !n.contains('tvos') &&
              !n.contains('appletv'),
        );
        return (primary: iosAsset, fallbackDmg: null, sha256Sums: sha256Sums);
    }
  }

  /// Builds deterministic asset list from a tag (e.g. `v1.5.1`) matching `.github/workflows/release-all.yml`,
  /// used as an ultra-reliable fallback when `api.github.com` is 403 rate-limited!
  static List<ReleaseAssetInfo> buildDeterministicAssetsForTag(String tag) {
    final base =
        'https://github.com/$githubOwner/$githubRepo/releases/download/$tag';
    final names = <String>[
      'LiuguangVideo-Android-arm64-v8a-$tag.apk',
      'LiuguangVideo-Android-armeabi-v7a-$tag.apk',
      'LiuguangVideo-Android-x86_64-$tag.apk',
      'LiuguangVideo-Android-Universal-$tag.apk',
      'LiuguangVideo-AndroidTV-Universal-$tag.apk',
      'LiuguangVideo-macOS-universal-$tag.zip',
      'LiuguangVideo-macOS-universal-$tag.dmg',
      'LiuguangVideo-Windows-x64-$tag.zip',
      'LiuguangVideo-Linux-x64-$tag.tar.gz',
      'LiuguangVideo-iOS-$tag-unsigned.ipa',
      'LiuguangVideo-tvOS-$tag-unsigned.ipa',
      'SHA256SUMS.txt',
    ];
    return names
        .map(
          (n) => ReleaseAssetInfo(
            name: n,
            downloadUrl: '$base/$n',
            sizeBytes: 0,
          ),
        )
        .toList();
  }

  HttpClient _createHttpClient(
    String findProxyStr, {
    Duration connectionTimeout = const Duration(seconds: 10),
    Duration idleTimeout = const Duration(seconds: 30),
    bool autoUncompress = false,
  }) {
    final factory = _httpClientFactory;
    final hc = factory != null ? factory(findProxyStr) : HttpClient();
    hc
      ..connectionTimeout = connectionTimeout
      ..idleTimeout = idleTimeout
      ..maxConnectionsPerHost = math.max(8, maxParallelConnections + 2)
      ..autoUncompress = autoUncompress
      ..userAgent = 'LiuguangVideo-AutoUpdater/1.6'
      ..findProxy = ((_) => findProxyStr);
    return hc;
  }

  HttpClient _registerActiveClient(HttpClient client) {
    _activeHttpClients.add(client);
    return client;
  }

  void _releaseActiveClient(HttpClient? client, {bool force = false}) {
    if (client == null) return;
    _activeHttpClients.remove(client);
    try {
      client.close(force: force);
    } catch (_) {}
  }

  void _closeAllActiveClients({bool force = true}) {
    final snapshot = _activeHttpClients.toList(growable: false);
    _activeHttpClients.clear();
    for (final hc in snapshot) {
      try {
        hc.close(force: force);
      } catch (_) {}
    }
  }

  String _resolveProxyDirective(Uri uri) {
    final proxy = proxyService;
    if (proxy == null) return 'DIRECT';
    try {
      return proxy.resolveFindProxyDirective(RequestScenario.externalWeb, uri);
    } catch (_) {
      return 'DIRECT';
    }
  }

  List<HttpClient> _buildCandidateClients(
    Uri uri, {
    bool autoUncompress = true,
  }) {
    final clients = <HttpClient>[];
    final directive = _resolveProxyDirective(uri);

    if (directive != 'DIRECT') {
      clients.add(
        _createHttpClient(
          directive,
          idleTimeout: const Duration(seconds: 15),
          autoUncompress: autoUncompress,
        ),
      );
    }
    clients.add(
      _createHttpClient(
        'DIRECT',
        idleTimeout: const Duration(seconds: 15),
        autoUncompress: autoUncompress,
      ),
    );
    return clients;
  }

  Future<({int statusCode, String body, Map<String, String> headers})>
      _fetchText(
    Uri uri, {
    bool followRedirects = true,
    Map<String, String>? headers,
  }) async {
    final custom = _customTextFetcher;
    if (custom != null) {
      return custom(
        uri,
        followRedirects: followRedirects,
        headers: headers,
      );
    }

    Object? lastError;
    final clients = _buildCandidateClients(uri);
    try {
      for (final hc in clients) {
        try {
          final req = await hc
              .getUrl(uri)
              .timeout(const Duration(seconds: 12));
          req.followRedirects = followRedirects;
          req.maxRedirects = 5;
          req.headers.set(
            HttpHeaders.acceptHeader,
            'application/vnd.github+json, text/plain, */*',
          );
          headers?.forEach((k, v) => req.headers.set(k, v));
          final resp =
              await req.close().timeout(const Duration(seconds: 15));
          final respHeaders = <String, String>{};
          resp.headers.forEach((name, values) {
            if (values.isNotEmpty) {
              respHeaders[name.toLowerCase()] = values.join(', ');
            }
          });
          final bytes = await consolidateHttpClientResponseBytes(resp)
              .timeout(const Duration(seconds: 20));
          final body = utf8.decode(bytes, allowMalformed: true);
          return (
            statusCode: resp.statusCode,
            body: body,
            headers: respHeaders,
          );
        } catch (e) {
          lastError = e;
        }
      }
    } finally {
      for (final hc in clients) {
        hc.close(force: false);
      }
    }
    throw lastError ?? const SocketException('无法连接更新服务器');
  }

  /// Checks GitHub Releases for a newer version for the current platform.
  /// Returns the discovered [AppReleaseInfo] if a newer version exists, or `null` if up-to-date.
  Future<AppReleaseInfo?> checkForUpdates({
    bool manual = false,
    String? currentVersionOverride,
  }) async {
    await ensureInitialized();
    if (_status == AppUpdateStatus.downloading ||
        _status == AppUpdateStatus.installing) {
      return hasUpdate ? _latestRelease : null;
    }

    if (currentVersionOverride != null &&
        currentVersionOverride.trim().isNotEmpty) {
      _currentVersion = normalizeVersion(currentVersionOverride);
    }
    if (manual) {
      await clearSkippedVersion();
    }

    _status = AppUpdateStatus.checking;
    _errorMessage = '';
    _statusMessage = '正在检查 GitHub 最新版本...';
    notifyListeners();

    try {
      final platform = resolveTargetPlatform();
      final androidAbis = await _getAndroidAbis();

      Map<String, dynamic>? releaseJson;

      // 1. Primary: GitHub Releases REST API
      try {
        final apiUri = Uri.parse(
          _includePrerelease ? githubReleasesListApiUrl : githubLatestApiUrl,
        );
        final res = await _fetchText(apiUri);
        if (res.statusCode >= 200 && res.statusCode < 300) {
          final decoded = jsonDecode(res.body);
          if (decoded is Map<String, dynamic>) {
            releaseJson = decoded;
          } else if (decoded is List) {
            for (final item in decoded) {
              if (item is Map<String, dynamic>) {
                if (item['draft'] == true) continue;
                if (!_includePrerelease && item['prerelease'] == true) {
                  continue;
                }
                releaseJson = item;
                break;
              }
            }
          }
        }
      } catch (_) {}

      AppReleaseInfo? parsedRelease;

      if (releaseJson != null) {
        parsedRelease =
            _parseReleaseMap(releaseJson, platform, androidAbis);
      } else {
        // 2. Fallback: GitHub /releases/latest 302 Redirect Location tag (works even under API 403 rate-limit!)
        parsedRelease =
            await _checkViaLatestRedirectFallback(platform, androidAbis);
      }

      if (parsedRelease == null) {
        throw Exception('未能获取有效的版本发布信息，请检查网络或代理设置');
      }

      // 3. Fetch SHA256SUMS.txt if present so downloads can be cryptographically verified
      if (parsedRelease.matchedAsset != null &&
          parsedRelease.sha256SumsAsset != null) {
        final expected = await _fetchExpectedSha256(
          parsedRelease.sha256SumsAsset!.downloadUrl,
          parsedRelease.matchedAsset!.name,
        );
        if (expected != null && expected.isNotEmpty) {
          parsedRelease = parsedRelease.copyWith(expectedSha256: expected);
        }
      }

      _lastCheckedAt = DateTime.now();
      _latestRelease = parsedRelease;

      final cmp = compareVersions(parsedRelease.version, _currentVersion);
      if (cmp > 0) {
        // Check if this exact package is already downloaded & verified on disk
        final cachedPath = await _findExistingVerifiedDownload(parsedRelease);
        if (cachedPath != null) {
          _downloadedFilePath = cachedPath;
          _downloadProgress = 1.0;
          _sha256Verified = parsedRelease.expectedSha256 != null;
          _status = AppUpdateStatus.readyToInstall;
          _statusMessage =
              '新版本 ${parsedRelease.displayVersion} 已就绪，可立即安装';
          notifyListeners();
          return parsedRelease;
        }

        _downloadedFilePath = null;
        _downloadProgress = 0.0;
        _sha256Verified = false;
        _status = AppUpdateStatus.updateAvailable;
        _statusMessage =
            '发现新版本 ${parsedRelease.displayVersion}（当前 v$_currentVersion）';
        notifyListeners();

        // Trigger silent background download if user enabled auto-download and didn't skip this version
        final isSkipped = !manual &&
            _skippedVersion.isNotEmpty &&
            normalizeVersion(_skippedVersion) ==
                normalizeVersion(parsedRelease.version);
        if (_autoDownloadEnabled &&
            !isSkipped &&
            parsedRelease.matchedAsset != null &&
            platform != AppUpdateTargetPlatform.ios) {
          unawaited(downloadLatestUpdate());
        }
        return parsedRelease;
      } else {
        _status = AppUpdateStatus.upToDate;
        _statusMessage = '当前已是最新版本 (v$_currentVersion)';
        notifyListeners();
        return null;
      }
    } catch (e) {
      _status = AppUpdateStatus.error;
      _errorMessage = e.toString().replaceFirst('Exception: ', '');
      _statusMessage = '检查更新失败：$_errorMessage';
      notifyListeners();
      return null;
    }
  }

  AppReleaseInfo? _parseReleaseMap(
    Map<String, dynamic> json,
    AppUpdateTargetPlatform platform,
    List<String> androidAbis,
  ) {
    final tagName = (json['tag_name'] ?? '').toString().trim();
    if (tagName.isEmpty) return null;
    final cleanVer = normalizeVersion(tagName);
    if (cleanVer.isEmpty) return null;

    final rawAssets = json['assets'];
    final assets = <ReleaseAssetInfo>[];
    if (rawAssets is List) {
      for (final item in rawAssets) {
        if (item is Map<String, dynamic>) {
          final asset = ReleaseAssetInfo.fromJson(item);
          if (asset.name.isNotEmpty && asset.downloadUrl.isNotEmpty) {
            assets.add(asset);
          }
        }
      }
    }
    final effectiveAssets =
        assets.isNotEmpty ? assets : buildDeterministicAssetsForTag(tagName);

    final selection = selectBestAssetForPlatform(
      assets: effectiveAssets,
      platform: platform,
      androidAbis: androidAbis,
    );

    final pubStr = (json['published_at'] ?? '').toString().trim();
    final publishedAt = pubStr.isNotEmpty ? DateTime.tryParse(pubStr) : null;

    return AppReleaseInfo(
      tagName: tagName,
      version: cleanVer,
      title: (json['name'] ?? tagName).toString().trim(),
      releaseNotes: (json['body'] ?? '').toString().trim(),
      htmlUrl: (json['html_url'] ?? '$githubReleasesHtmlUrl/tag/$tagName')
          .toString()
          .trim(),
      publishedAt: publishedAt,
      isPrerelease: json['prerelease'] == true,
      assets: effectiveAssets,
      matchedAsset: selection.primary,
      fallbackDmgAsset: selection.fallbackDmg,
      sha256SumsAsset: selection.sha256Sums,
    );
  }

  Future<AppReleaseInfo?> _checkViaLatestRedirectFallback(
    AppUpdateTargetPlatform platform,
    List<String> androidAbis,
  ) async {
    final candidateUrls = <String>[
      githubLatestRedirectUrl,
      if (_useMirrorAcceleration)
        for (final m in _effectiveMirrors) '$m$githubLatestRedirectUrl',
    ];

    String? detectedTag;
    final tagRegex = RegExp(r'/releases/tag/([^\s/"<>?]+)');

    for (final rawUrl in candidateUrls) {
      try {
        final res =
            await _fetchText(Uri.parse(rawUrl), followRedirects: false);
        final loc = res.headers['location'] ?? '';
        final m = tagRegex.firstMatch(loc) ?? tagRegex.firstMatch(res.body);
        if (m != null) {
          detectedTag = Uri.decodeComponent(m.group(1)!.trim());
          if (detectedTag.isNotEmpty) break;
        }
      } catch (_) {}
    }

    if (detectedTag == null || detectedTag.isEmpty) return null;
    final cleanVer = normalizeVersion(detectedTag);
    if (cleanVer.isEmpty) return null;

    final assets = buildDeterministicAssetsForTag(detectedTag);
    final selection = selectBestAssetForPlatform(
      assets: assets,
      platform: platform,
      androidAbis: androidAbis,
    );

    return AppReleaseInfo(
      tagName: detectedTag,
      version: cleanVer,
      title: '流光视频 (LiuguangVideo) $detectedTag',
      releaseNotes: '发现新版本 $detectedTag，点击立即下载并自动完成升级。',
      htmlUrl: '$githubReleasesHtmlUrl/tag/$detectedTag',
      assets: assets,
      matchedAsset: selection.primary,
      fallbackDmgAsset: selection.fallbackDmg,
      sha256SumsAsset: selection.sha256Sums,
    );
  }

  Future<String?> _fetchExpectedSha256(
    String sha256Url,
    String targetAssetName,
  ) async {
    final urls = _buildDownloadCandidateUrls(sha256Url);
    if (_customTextFetcher != null || urls.length <= 1) {
      for (final u in urls) {
        try {
          final res = await _fetchText(Uri.parse(u));
          if (res.statusCode >= 200 && res.statusCode < 300) {
            final sums = parseSha256Sums(res.body);
            final found = sums[targetAssetName];
            if (found != null && found.length == 64) {
              return found;
            }
          }
        } catch (_) {}
      }
      return null;
    }

    // Parallel race across mirrors & GitHub so blocked direct connections never stall update checks
    final completer = Completer<String?>();
    var remaining = urls.length;
    for (final u in urls) {
      unawaited(() async {
        try {
          final res = await _fetchText(Uri.parse(u));
          if (res.statusCode >= 200 && res.statusCode < 300) {
            final sums = parseSha256Sums(res.body);
            final found = sums[targetAssetName];
            if (found != null && found.length == 64 && !completer.isCompleted) {
              completer.complete(found);
              return;
            }
          }
        } catch (_) {}
        remaining--;
        if (remaining <= 0 && !completer.isCompleted) {
          completer.complete(null);
        }
      }());
    }
    return completer.future;
  }

  bool _canMirrorAssetUrl(String originalUrl) =>
      originalUrl.startsWith('https://github.com/') || _customMirrors != null;

  List<String> _buildDownloadCandidateUrls(String originalUrl) {
    final result = <String>[];
    if (_useMirrorAcceleration && _canMirrorAssetUrl(originalUrl)) {
      for (final mirror in _effectiveMirrors) {
        final mirrored = '$mirror$originalUrl';
        if (!result.contains(mirrored)) {
          result.add(mirrored);
        }
      }
    }
    if (!result.contains(originalUrl)) {
      result.add(originalUrl);
    }
    return result;
  }

  List<_UpdateDownloadRoute> _buildDownloadRoutes(String originalUrl) {
    final routes = <_UpdateDownloadRoute>[];
    final seenKeys = <String>{};

    void addRoute(
      String rawUrl,
      String findProxyDirective,
      String label, {
      required bool isMirror,
    }) {
      final key = '$findProxyDirective|$rawUrl';
      if (seenKeys.add(key)) {
        routes.add(
          _UpdateDownloadRoute(
            uri: Uri.parse(rawUrl),
            findProxyDirective: findProxyDirective,
            label: label,
            isMirror: isMirror,
          ),
        );
      }
    }

    final originUri = Uri.parse(originalUrl);
    final proxyDirective = _resolveProxyDirective(originUri);

    if (_useMirrorAcceleration && _canMirrorAssetUrl(originalUrl)) {
      for (final mirror in _effectiveMirrors) {
        final mirroredUrl = '$mirror$originalUrl';
        final mirrorHost = Uri.tryParse(mirror)?.host ?? '镜像源';
        // Domestic/CDN mirrors connect directly without detouring through an overseas proxy
        addRoute(
          mirroredUrl,
          'DIRECT',
          '镜像加速 ($mirrorHost)',
          isMirror: true,
        );
      }
    }

    if (proxyDirective != 'DIRECT') {
      addRoute(
        originalUrl,
        proxyDirective,
        '代理通道 (GitHub)',
        isMirror: false,
      );
    }

    addRoute(
      originalUrl,
      'DIRECT',
      '官方直连 (GitHub)',
      isMirror: false,
    );

    return routes;
  }

  Future<Directory> _resolveUpdateDirectory() async {
    Directory baseDir;
    if (_tempDirProvider != null) {
      baseDir = await _tempDirProvider();
    } else {
      try {
        baseDir = await getTemporaryDirectory();
      } catch (_) {
        baseDir = Directory.systemTemp;
      }
    }
    final dir = Directory(
      '${baseDir.path}${Platform.pathSeparator}liuguang_updates',
    );
    if (!dir.existsSync()) {
      dir.createSync(recursive: true);
    }
    return dir;
  }

  /// Verifies that an `.apk` file is a complete, non-truncated ZIP archive containing
  /// a valid End-of-Central-Directory (`PK\x05\x06`) and APK Signing Block (`APK Sig Block 42`)
  /// or JAR `META-INF/` signature, preventing truncated downloads or HTML error pages from
  /// triggering Android `INSTALL_PARSE_FAILED_NO_CERTIFICATES`.
  static Future<String?> validateApkStructure(File file) async {
    try {
      if (!await file.exists()) return 'APK 文件不存在';
      final len = await file.length();
      if (len < 1024) {
        return 'APK 文件体积异常 ($len B)，可能下载到了镜像错误页';
      }
      final raf = await file.open(mode: FileMode.read);
      try {
        final head = await raf.read(4);
        if (head.length < 4 ||
            head[0] != 0x50 ||
            head[1] != 0x4B ||
            head[2] != 0x03 ||
            head[3] != 0x04) {
          return '安装包头部非有效 APK/ZIP 格式（可能为镜像网关错误页）';
        }
        final tailReadLen = len < 65558 ? len : 65558;
        await raf.setPosition(len - tailReadLen);
        final tail = await raf.read(tailReadLen);
        int eocdPos = -1;
        for (int i = tail.length - 22; i >= 0; i--) {
          if (tail[i] == 0x50 &&
              tail[i + 1] == 0x4B &&
              tail[i + 2] == 0x05 &&
              tail[i + 3] == 0x06) {
            eocdPos = i;
            break;
          }
        }
        if (eocdPos < 0) {
          return 'APK 尾部目录结构不完整（下载被截断）';
        }
        final cdOffset = tail[eocdPos + 16] |
            (tail[eocdPos + 17] << 8) |
            (tail[eocdPos + 18] << 16) |
            (tail[eocdPos + 19] << 24);
        if (cdOffset <= 0 || cdOffset >= len) {
          return 'APK 中央目录偏移异常';
        }
        bool hasV2SigMagic = false;
        if (cdOffset >= 32) {
          await raf.setPosition(cdOffset - 16);
          final sigMagic = await raf.read(16);
          if (sigMagic.length == 16 &&
              String.fromCharCodes(sigMagic) == 'APK Sig Block 42') {
            hasV2SigMagic = true;
          }
        }
        if (!hasV2SigMagic) {
          // Check Central Directory for v1 META-INF/ signature entry fallback
          final cdInspectLen = (len - cdOffset) < 65536 ? (len - cdOffset) : 65536;
          await raf.setPosition(cdOffset);
          final cdBytes = await raf.read(cdInspectLen);
          final cdLatin = latin1.decode(cdBytes, allowInvalid: true);
          if (!cdLatin.contains('META-INF/')) {
            return 'APK 缺少有效签名块 (NO_CERTIFICATES)';
          }
        }
      } finally {
        await raf.close();
      }
      return null;
    } catch (e) {
      return '校验 APK 结构失败: $e';
    }
  }

  Future<String?> _findExistingVerifiedDownload(AppReleaseInfo release) async {
    final asset = release.matchedAsset;
    if (asset == null) return null;
    try {
      final dir = await _resolveUpdateDirectory();
      final file =
          File('${dir.path}${Platform.pathSeparator}${asset.name}');
      if (!file.existsSync()) return null;
      final len = file.lengthSync();
      if (len <= 0) return null;
      if (asset.sizeBytes > 0 && len != asset.sizeBytes) {
        try {
          file.deleteSync();
        } catch (_) {}
        return null;
      }
      if (release.expectedSha256 != null &&
          release.expectedSha256!.isNotEmpty) {
        final digest = await sha256.bind(file.openRead()).first;
        if (digest.toString().toLowerCase() !=
            release.expectedSha256!.toLowerCase()) {
          try {
            file.deleteSync();
          } catch (_) {}
          return null;
        }
      } else if (asset.sizeBytes <= 0 && !asset.name.toLowerCase().endsWith('.apk')) {
        // Without expectedSha256 or authoritative sizeBytes, never blindly reuse an unverified archive
        return null;
      }
      if (asset.name.toLowerCase().endsWith('.apk')) {
        final structErr = await validateApkStructure(file);
        if (structErr != null) {
          try {
            file.deleteSync();
          } catch (_) {}
          return null;
        }
      }
      return file.path;
    } catch (_) {
      return null;
    }
  }

  void _startDownloadUiTicker() {
    _stopDownloadUiTicker();
    _downloadUiTicker = Timer.periodic(
      const Duration(milliseconds: 250),
      (_) {
        if (_status != AppUpdateStatus.downloading || _downloadCancelled) {
          return;
        }
        _downloadSpeedBytesPerSec = _speedEstimator.sampleSpeedBytesPerSec();
        if (_totalBytes > 0) {
          _downloadProgress = (_downloadedBytes / _totalBytes).clamp(0.0, 1.0);
        }
        _estimatedRemainingSeconds = _speedEstimator.estimateRemainingSeconds(
          downloadedBytes: _downloadedBytes,
          totalBytes: _totalBytes,
          currentSpeedBps: _downloadSpeedBytesPerSec,
        );
        notifyListeners();
      },
    );
  }

  void _stopDownloadUiTicker() {
    _downloadUiTicker?.cancel();
    _downloadUiTicker = null;
  }

  void cancelDownload() {
    _downloadCancelled = true;
    _stopDownloadUiTicker();
    _closeAllActiveClients(force: true);
    if (_status == AppUpdateStatus.downloading ||
        _status == AppUpdateStatus.verifying) {
      _status =
          hasUpdate ? AppUpdateStatus.updateAvailable : AppUpdateStatus.idle;
      _downloadProgress = 0.0;
      _downloadSpeedBytesPerSec = 0;
      _estimatedRemainingSeconds = null;
      _activeDownloadRouteLabel = '';
      _activeDownloadThreads = 1;
      _statusMessage = '已取消更新包下载';
      notifyListeners();
    }
  }

  static ({int start, int end, int? total})? _parseContentRangeHeader(
    String? raw,
  ) {
    if (raw == null || raw.isEmpty) return null;
    final m = RegExp(
      r'bytes\s+(\d+)-(\d+)/(\d+|\*)',
      caseSensitive: false,
    ).firstMatch(raw);
    if (m == null) return null;
    final start = int.tryParse(m.group(1) ?? '');
    final end = int.tryParse(m.group(2) ?? '');
    if (start == null || end == null || end < start) return null;
    final totalGroup = m.group(3) ?? '*';
    final total = totalGroup == '*' ? null : int.tryParse(totalGroup);
    return (start: start, end: end, total: total);
  }

  static bool _isLikelyInvalidMirrorPayload({
    required Uint8List head,
    required String? contentType,
    required String assetName,
    required int discoveredTotalBytes,
  }) {
    final ct = (contentType ?? '').toLowerCase();
    if (ct.contains('text/html') || ct.contains('application/xhtml')) {
      return true;
    }
    if (head.isEmpty) return true;

    final previewLen = math.min(head.length, 96);
    final asciiPreview = latin1
        .decode(head.sublist(0, previewLen), allowInvalid: true)
        .trimLeft()
        .toLowerCase();
    if (asciiPreview.startsWith('<!doctype html') ||
        asciiPreview.startsWith('<html') ||
        asciiPreview.startsWith('<head') ||
        asciiPreview.startsWith('<body') ||
        asciiPreview.startsWith('<script')) {
      return true;
    }

    final lowerName = assetName.toLowerCase();
    if (lowerName.endsWith('.apk') &&
        (discoveredTotalBytes <= 0 || discoveredTotalBytes >= 1024) &&
        head.length >= 4) {
      if (head[0] != 0x50 ||
          head[1] != 0x4B ||
          head[2] != 0x03 ||
          head[3] != 0x04) {
        return true;
      }
    }
    return false;
  }

  Future<_ProbedUpdateRoute?> _probeSingleRoute(
    _UpdateDownloadRoute route,
    ReleaseAssetInfo asset,
  ) async {
    if (_downloadCancelled) return null;
    final hc = _registerActiveClient(
      _createHttpClient(
        route.findProxyDirective,
        connectionTimeout: const Duration(seconds: 4),
        idleTimeout: const Duration(seconds: 8),
        autoUncompress: false,
      ),
    );
    final sw = Stopwatch()..start();
    try {
      final probeEnd = _kProbeRangeBytes - 1;
      final req = await hc
          .getUrl(route.uri)
          .timeout(const Duration(milliseconds: 4200));
      req.followRedirects = true;
      req.maxRedirects = 8;
      req.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
      req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-$probeEnd');

      final resp =
          await req.close().timeout(const Duration(milliseconds: 4800));
      final firstByteLatencyMs = math.max(1, sw.elapsedMilliseconds);

      if (resp.statusCode != 206 && resp.statusCode != 200) {
        return null;
      }

      var supportsRange = false;
      var totalBytes = 0;
      if (resp.statusCode == 206) {
        final cr = _parseContentRangeHeader(
          resp.headers.value(HttpHeaders.contentRangeHeader),
        );
        if (cr != null && cr.start != 0) {
          return null;
        }
        supportsRange = true;
        if (cr?.total != null && cr!.total! > 0) {
          totalBytes = cr.total!;
        } else if (asset.sizeBytes > 0) {
          totalBytes = asset.sizeBytes;
        }
      } else {
        // 200 OK on a ranged request: server ignored Range header
        totalBytes =
            resp.contentLength > 0 ? resp.contentLength : asset.sizeBytes;
        supportsRange = false;
      }

      // Disqualify mirrors serving outdated caches or truncated error pages of wrong length
      if (asset.sizeBytes > 0 &&
          totalBytes > 0 &&
          totalBytes != asset.sizeBytes) {
        return null;
      }

      final builder = BytesBuilder(copy: false);
      final iterator = StreamIterator<List<int>>(resp);
      try {
        while (builder.length < _kProbeRangeBytes) {
          if (_downloadCancelled) return null;
          final hasMore = await iterator
              .moveNext()
              .timeout(const Duration(milliseconds: 4500));
          if (!hasMore) break;
          final chunk = iterator.current;
          if (chunk.isEmpty) continue;
          final needed = _kProbeRangeBytes - builder.length;
          if (chunk.length <= needed) {
            builder.add(chunk);
          } else {
            builder.add(chunk.sublist(0, needed));
            break;
          }
        }
      } finally {
        unawaited(iterator.cancel().catchError((_) {}));
      }

      final initialBytes = builder.takeBytes();
      if (_isLikelyInvalidMirrorPayload(
        head: initialBytes,
        contentType: resp.headers.contentType?.mimeType,
        assetName: asset.name,
        discoveredTotalBytes: totalBytes,
      )) {
        return null;
      }

      final elapsedMs = math.max(1, sw.elapsedMilliseconds);
      final throughputBps = (initialBytes.length * 1000.0) / elapsedMs;

      return _ProbedUpdateRoute(
        route: route,
        supportsRange: supportsRange,
        totalBytes: totalBytes,
        throughputBps: throughputBps,
        latencyMs: firstByteLatencyMs,
        initialBytes: initialBytes,
      );
    } catch (_) {
      return null;
    } finally {
      _releaseActiveClient(hc, force: true);
    }
  }

  /// Concurrently probes all candidate routes (mirrors + proxy + direct),
  /// returning healthy routes ranked by Range capability and real measured throughput.
  Future<List<_ProbedUpdateRoute>> _raceAndProbeRoutes(
    List<_UpdateDownloadRoute> routes,
    ReleaseAssetInfo asset,
  ) async {
    if (routes.isEmpty) return const <_ProbedUpdateRoute>[];
    if (routes.length == 1) {
      final single = await _probeSingleRoute(routes.first, asset);
      return single != null ? <_ProbedUpdateRoute>[single] : const [];
    }

    final valid = <_ProbedUpdateRoute>[];
    final doneCompleter = Completer<void>();
    Timer? graceTimer;
    var pendingCount = routes.length;

    void finishIfReady() {
      if (!doneCompleter.isCompleted) {
        doneCompleter.complete();
      }
    }

    for (final route in routes) {
      unawaited(() async {
        final res = await _probeSingleRoute(route, asset);
        if (res != null && !doneCompleter.isCompleted) {
          valid.add(res);
          // Once a fast Range-capable route wins, allow a short 380ms window to collect
          // top backup mirrors for multi-source cooperative load sharing, then proceed!
          if (res.supportsRange && graceTimer == null) {
            graceTimer = Timer(
              const Duration(milliseconds: 380),
              finishIfReady,
            );
          }
        }
        pendingCount--;
        if (pendingCount <= 0) {
          finishIfReady();
        }
      }());
    }

    try {
      await doneCompleter.future;
    } finally {
      graceTimer?.cancel();
    }

    valid.sort((a, b) {
      if (a.supportsRange != b.supportsRange) {
        return a.supportsRange ? -1 : 1;
      }
      final speedCmp = b.throughputBps.compareTo(a.throughputBps);
      if (speedCmp != 0) return speedCmp;
      return a.latencyMs.compareTo(b.latencyMs);
    });
    return valid;
  }

  int _selectOptimalSegmentSize(int totalBytes, int concurrency) {
    final override = _segmentSizeOverride;
    if (override != null && override > 0) {
      return override;
    }
    final targetSegments = math.max(concurrency * 3, 6);
    final raw = (totalBytes / targetSegments).ceil();
    const minSeg = 512 * 1024; // 512 KB
    const maxSeg = 4 * 1024 * 1024; // 4 MB
    const align = 256 * 1024;
    final clamped = raw.clamp(minSeg, maxSeg);
    return ((clamped + align - 1) ~/ align) * align;
  }

  _RouteRuntimeStats _pickBestHealthyRoute(List<_RouteRuntimeStats> pool) {
    var best = pool.first;
    var bestScore = best.selectionScore;
    for (var i = 1; i < pool.length; i++) {
      final candidate = pool[i];
      final score = candidate.selectionScore;
      if (score > bestScore) {
        best = candidate;
        bestScore = score;
      }
    }
    return best;
  }

  Future<void> _downloadViaParallelRanges({
    required List<_ProbedUpdateRoute> rangeRoutes,
    required int totalBytes,
    required ReleaseAssetInfo asset,
    required File partFile,
  }) async {
    if (await partFile.exists()) {
      await partFile.delete();
    }

    final primaryProbe = rangeRoutes.first;
    final seededBytes = primaryProbe.initialBytes;
    final seededLen = math.min(seededBytes.length, totalBytes);

    final segSize = _selectOptimalSegmentSize(
      totalBytes,
      math.max(1, maxParallelConnections),
    );
    final segments = <_DownloadSegment>[];
    var cursor = seededLen;
    var segIdx = 0;
    while (cursor < totalBytes) {
      final end = math.min(cursor + segSize - 1, totalBytes - 1);
      segments.add(_DownloadSegment(index: segIdx++, start: cursor, end: end));
      cursor = end + 1;
    }

    final workerCount = segments.isEmpty
        ? 1
        : math.min(math.max(1, maxParallelConnections), segments.length);

    _totalBytes = totalBytes;
    _activeDownloadThreads = workerCount;
    _activeDownloadRouteLabel = rangeRoutes.length > 1
        ? '${primaryProbe.route.label} 等多源并发'
        : primaryProbe.route.label;
    _statusMessage =
        '正在高速下载 ${asset.name}（$_activeDownloadRouteLabel · $workerCount 线程）...';

    final raf = await partFile.open(mode: FileMode.write);
    final writer = _SerializedRafWriter(raf);

    // Keep persistent keep-alive clients per healthy Range route so consecutive chunks
    // reuse warm TLS sockets with expanded TCP congestion windows (zero handshake stalls).
    final routePool = <_RouteRuntimeStats>[
      for (final r in rangeRoutes.take(3))
        _RouteRuntimeStats(
          probed: r,
          client: _registerActiveClient(
            _createHttpClient(
              r.route.findProxyDirective,
              connectionTimeout: const Duration(seconds: 8),
              idleTimeout: const Duration(seconds: 30),
              autoUncompress: false,
            ),
          ),
        ),
    ];

    void syncMonotonicProgress() {
      var sumBytes = seededLen;
      for (final s in segments) {
        sumBytes +=
            s.completed ? s.length : math.min(s.length, s.inFlightBytes);
      }
      if (sumBytes > _downloadedBytes) {
        final delta = sumBytes - _downloadedBytes;
        _downloadedBytes = sumBytes;
        _speedEstimator.recordBytes(delta);
        if (_totalBytes > 0) {
          _downloadProgress = (_downloadedBytes / _totalBytes).clamp(0.0, 1.0);
        }
      }
    }

    try {
      if (seededLen > 0) {
        await writer.writeAt(
          0,
          seededLen == seededBytes.length
              ? seededBytes
              : Uint8List.sublistView(seededBytes, 0, seededLen),
        );
        syncMonotonicProgress();
        notifyListeners();
      }

      if (segments.isEmpty) {
        await writer.finalizeAndClose(totalBytes);
        return;
      }

      final pendingQueue = List<_DownloadSegment>.of(segments);
      Object? fatalError;

      bool allSegmentsCompleted() {
        for (final s in segments) {
          if (!s.completed) return false;
        }
        return true;
      }

      _DownloadSegment? findHedgeableStraggler() {
        final nowMs = DateTime.now().millisecondsSinceEpoch;
        _DownloadSegment? candidate;
        var maxRemaining = 0;
        for (final s in segments) {
          if (s.completed || s.activeAttempts != 1) continue;
          final runningMs = nowMs - s.startedAtMs;
          final remainingBytes = s.length - s.inFlightBytes;
          if (runningMs >= 2500 &&
              remainingBytes >= 64 * 1024 &&
              remainingBytes > maxRemaining) {
            candidate = s;
            maxRemaining = remainingBytes;
          }
        }
        return candidate;
      }

      Future<void> executeSegment(
        _DownloadSegment seg, {
        required bool isHedgedDuplicate,
      }) async {
        final routeStat = _pickBestHealthyRoute(routePool);
        routeStat.activeWorkers++;
        final segSw = Stopwatch()..start();

        try {
          final req = await routeStat.client
              .getUrl(routeStat.probed.route.uri)
              .timeout(const Duration(seconds: 8));
          req.followRedirects = true;
          req.maxRedirects = 8;
          req.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
          req.headers.set(
            HttpHeaders.rangeHeader,
            'bytes=${seg.start}-${seg.end}',
          );

          final resp =
              await req.close().timeout(const Duration(seconds: 12));
          if (resp.statusCode != 206) {
            throw HttpException(
              '分段下载返回非 206 状态码 (${resp.statusCode})',
              uri: routeStat.probed.route.uri,
            );
          }
          final cr = _parseContentRangeHeader(
            resp.headers.value(HttpHeaders.contentRangeHeader),
          );
          if (cr != null && cr.start != seg.start) {
            throw HttpException(
              'Content-Range 起始偏移不匹配 (${cr.start} != ${seg.start})',
              uri: routeStat.probed.route.uri,
            );
          }

          final expectedLen = seg.length;
          var attemptReceived = 0;
          var nextDiskOffset = seg.start;
          final writeBuffer = BytesBuilder(copy: false);
          final hedgedFullBuffer =
              isHedgedDuplicate ? BytesBuilder(copy: false) : null;

          final iterator = StreamIterator<List<int>>(resp);
          try {
            while (attemptReceived < expectedLen) {
              if (_downloadCancelled || fatalError != null || seg.completed) {
                return;
              }
              final hasNext = await iterator
                  .moveNext()
                  .timeout(const Duration(seconds: 10));
              if (!hasNext) break;
              final chunk = iterator.current;
              if (chunk.isEmpty) continue;

              final remainingNeeded = expectedLen - attemptReceived;
              final slice = chunk.length <= remainingNeeded
                  ? chunk
                  : chunk.sublist(0, remainingNeeded);

              attemptReceived += slice.length;
              if (attemptReceived > seg.inFlightBytes) {
                seg.inFlightBytes = attemptReceived;
              }
              syncMonotonicProgress();

              if (isHedgedDuplicate) {
                hedgedFullBuffer!.add(slice);
              } else {
                writeBuffer.add(slice);
                if (writeBuffer.length >= _kDiskWriteBufferBytes) {
                  final flushBytes = writeBuffer.takeBytes();
                  final flushOffset = nextDiskOffset;
                  nextDiskOffset += flushBytes.length;
                  await writer.writeAt(
                    flushOffset,
                    flushBytes,
                    skipIf: () => seg.completed || _downloadCancelled,
                  );
                }
              }
            }
          } finally {
            unawaited(iterator.cancel().catchError((_) {}));
          }

          if (_downloadCancelled || fatalError != null || seg.completed) {
            return;
          }
          if (attemptReceived != expectedLen) {
            throw HttpException(
              '分段数据未完整接收 ($attemptReceived / $expectedLen)',
              uri: routeStat.probed.route.uri,
            );
          }

          if (isHedgedDuplicate) {
            await writer.completeSegmentAtomically(
              seg,
              hedgedFullBuffer!.takeBytes(),
            );
          } else {
            if (writeBuffer.length > 0) {
              final tailBytes = writeBuffer.takeBytes();
              await writer.writeAt(
                nextDiskOffset,
                tailBytes,
                skipIf: () => seg.completed || _downloadCancelled,
              );
            }
            seg.completed = true;
            seg.inFlightBytes = 0;
          }

          syncMonotonicProgress();
          final elapsedMs = math.max(1, segSw.elapsedMilliseconds);
          final segSpeedBps = (expectedLen * 1000.0) / elapsedMs;
          routeStat.consecutiveFailures = 0;
          routeStat.recentSpeedBps =
              (routeStat.recentSpeedBps * 0.6) + (segSpeedBps * 0.4);
        } catch (e) {
          routeStat.consecutiveFailures++;
          routeStat.recentSpeedBps =
              math.max(32 * 1024.0, routeStat.recentSpeedBps * 0.55);
          rethrow;
        } finally {
          routeStat.activeWorkers = math.max(0, routeStat.activeWorkers - 1);
        }
      }

      final maxRetriesPerSegment = math.max(4, routePool.length * 2);

      Future<void> runWorker(int workerId) async {
        while (!_downloadCancelled && fatalError == null) {
          if (pendingQueue.isNotEmpty) {
            final seg = pendingQueue.removeAt(0);
            if (seg.completed) continue;
            seg.activeAttempts++;
            seg.startedAtMs = DateTime.now().millisecondsSinceEpoch;
            try {
              await executeSegment(seg, isHedgedDuplicate: false);
            } catch (e) {
              if (_downloadCancelled || seg.completed) continue;
              seg.failedAttempts++;
              if (seg.failedAttempts > maxRetriesPerSegment) {
                fatalError ??= e;
                return;
              }
              pendingQueue.add(seg);
              await Future<void>.delayed(
                Duration(milliseconds: 120 * math.min(4, seg.failedAttempts)),
              );
            } finally {
              seg.activeAttempts = math.max(0, seg.activeAttempts - 1);
            }
            continue;
          }

          if (allSegmentsCompleted()) {
            return;
          }

          // Dynamic tail-acceleration: help slow straggler segments finish fast
          final straggler = findHedgeableStraggler();
          if (straggler != null) {
            straggler.activeAttempts++;
            try {
              await executeSegment(straggler, isHedgedDuplicate: true);
            } catch (_) {
              // Primary worker is still running or will retry on its own
            } finally {
              straggler.activeAttempts =
                  math.max(0, straggler.activeAttempts - 1);
            }
            continue;
          }

          await Future<void>.delayed(const Duration(milliseconds: 120));
        }
      }

      await Future.wait(
        List<Future<void>>.generate(workerCount, runWorker),
      );

      if (_downloadCancelled) {
        await writer.abortAndClose();
        return;
      }
      if (fatalError != null || !allSegmentsCompleted()) {
        throw fatalError ?? Exception('多线程分段下载未能完成所有数据块');
      }

      await writer.finalizeAndClose(totalBytes);
    } catch (_) {
      await writer.abortAndClose();
      rethrow;
    } finally {
      for (final rs in routePool) {
        _releaseActiveClient(rs.client, force: false);
      }
    }
  }

  Future<void> _downloadSingleRouteWithResume({
    required _UpdateDownloadRoute route,
    required ReleaseAssetInfo asset,
    required File partFile,
    Uint8List? preSeededBytes,
    int knownTotalBytes = 0,
  }) async {
    if (await partFile.exists()) {
      await partFile.delete();
    }

    _activeDownloadThreads = 1;
    _activeDownloadRouteLabel = route.label;
    _statusMessage = '正在下载 ${asset.name}（${route.label}）...';

    var currentOffset = 0;
    var expectedTotal = knownTotalBytes > 0 ? knownTotalBytes : asset.sizeBytes;
    if (expectedTotal > 0) {
      _totalBytes = expectedTotal;
    }

    final raf = await partFile.open(mode: FileMode.write);
    try {
      if (preSeededBytes != null && preSeededBytes.isNotEmpty) {
        await raf.setPosition(0);
        await raf.writeFrom(preSeededBytes);
        currentOffset = preSeededBytes.length;
        if (currentOffset > _downloadedBytes) {
          final delta = currentOffset - _downloadedBytes;
          _downloadedBytes = currentOffset;
          _speedEstimator.recordBytes(delta);
        }
      }

      const maxResumeAttempts = 3;
      var resumeAttempt = 0;

      while (!_downloadCancelled) {
        if (expectedTotal > 0 && currentOffset >= expectedTotal) {
          break;
        }
        final hc = _registerActiveClient(
          _createHttpClient(
            route.findProxyDirective,
            connectionTimeout: const Duration(seconds: 12),
            idleTimeout: const Duration(seconds: 25),
            autoUncompress: false,
          ),
        );
        try {
          final req = await hc
              .getUrl(route.uri)
              .timeout(const Duration(seconds: 12));
          req.followRedirects = true;
          req.maxRedirects = 8;
          req.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
          if (currentOffset > 0) {
            req.headers.set(HttpHeaders.rangeHeader, 'bytes=$currentOffset-');
          }

          final resp =
              await req.close().timeout(const Duration(seconds: 20));
          if (resp.statusCode < 200 || resp.statusCode >= 300) {
            throw HttpException('HTTP ${resp.statusCode}', uri: route.uri);
          }

          if (currentOffset > 0 && resp.statusCode == 200) {
            // Server ignored Range resume; restart cleanly from offset 0
            currentOffset = 0;
            await raf.setPosition(0);
            await raf.truncate(0);
          } else {
            await raf.setPosition(currentOffset);
          }

          if (resp.statusCode == 206) {
            final cr = _parseContentRangeHeader(
              resp.headers.value(HttpHeaders.contentRangeHeader),
            );
            if (cr?.total != null && cr!.total! > 0) {
              expectedTotal = cr.total!;
              _totalBytes = expectedTotal;
            }
          } else if (resp.contentLength > 0) {
            expectedTotal = resp.contentLength;
            _totalBytes = expectedTotal;
          }

          final buffer = BytesBuilder(copy: false);
          final iterator = StreamIterator<List<int>>(resp);
          var checkedHeader = currentOffset > 0;
          try {
            while (!_downloadCancelled) {
              final hasMore = await iterator
                  .moveNext()
                  .timeout(const Duration(seconds: 12));
              if (!hasMore) break;
              final chunk = iterator.current;
              if (chunk.isEmpty) continue;

              if (!checkedHeader) {
                checkedHeader = true;
                if (_isLikelyInvalidMirrorPayload(
                  head: Uint8List.fromList(chunk),
                  contentType: resp.headers.contentType?.mimeType,
                  assetName: asset.name,
                  discoveredTotalBytes: expectedTotal,
                )) {
                  throw HttpException('镜像源返回了无效错误页', uri: route.uri);
                }
              }

              buffer.add(chunk);
              currentOffset += chunk.length;
              if (currentOffset > _downloadedBytes) {
                final delta = currentOffset - _downloadedBytes;
                _downloadedBytes = currentOffset;
                _speedEstimator.recordBytes(delta);
                if (_totalBytes > 0) {
                  _downloadProgress =
                      (_downloadedBytes / _totalBytes).clamp(0.0, 1.0);
                }
              }

              if (buffer.length >= _kDiskWriteBufferBytes) {
                await raf.writeFrom(buffer.takeBytes());
              }
            }
          } finally {
            unawaited(iterator.cancel().catchError((_) {}));
          }

          if (buffer.length > 0) {
            await raf.writeFrom(buffer.takeBytes());
          }

          if (_downloadCancelled) return;
          if (expectedTotal > 0 && currentOffset < expectedTotal) {
            throw HttpException(
              '下载连接中断（已接收 $currentOffset / $expectedTotal 字节）',
              uri: route.uri,
            );
          }
          break;
        } catch (e) {
          if (_downloadCancelled) return;
          resumeAttempt++;
          if (resumeAttempt >= maxResumeAttempts || currentOffset <= 0) {
            rethrow;
          }
          await Future<void>.delayed(
            Duration(milliseconds: 250 * resumeAttempt),
          );
        } finally {
          _releaseActiveClient(hc, force: false);
        }
      }

      if (currentOffset <= 0) {
        throw Exception('下载的数据包为空');
      }
      await raf.truncate(currentOffset);
      await raf.flush();
    } finally {
      try {
        await raf.close();
      } catch (_) {}
    }
  }

  Future<String> _verifyAndFinalizePartFile({
    required File partFile,
    required String targetPath,
    required AppReleaseInfo release,
    required ReleaseAssetInfo asset,
  }) async {
    final actualLen = await partFile.length();
    if (actualLen <= 0) {
      throw Exception('下载的数据包为空');
    }

    _status = AppUpdateStatus.verifying;
    _downloadProgress = 1.0;
    _downloadSpeedBytesPerSec = 0;
    _estimatedRemainingSeconds = null;
    _statusMessage = '正在进行 SHA-256 完整性安全校验...';
    notifyListeners();

    if (release.expectedSha256 != null && release.expectedSha256!.isNotEmpty) {
      final digest = await sha256.bind(partFile.openRead()).first;
      final actualHex = digest.toString().toLowerCase();
      final expectedHex = release.expectedSha256!.toLowerCase();
      if (actualHex != expectedHex) {
        try {
          if (await partFile.exists()) await partFile.delete();
        } catch (_) {}
        throw Exception(
          'SHA-256 校验不匹配（期望 ${expectedHex.substring(0, 8)}...，实际 ${actualHex.substring(0, 8)}...）',
        );
      }
      _sha256Verified = true;
    } else if (asset.sizeBytes > 0 && actualLen != asset.sizeBytes) {
      try {
        if (await partFile.exists()) await partFile.delete();
      } catch (_) {}
      throw Exception(
        '下载文件长度不完整（已接收 $actualLen / ${asset.sizeBytes} 字节）',
      );
    }

    if (asset.name.toLowerCase().endsWith('.apk')) {
      final apkStructErr = await validateApkStructure(partFile);
      if (apkStructErr != null) {
        try {
          if (await partFile.exists()) await partFile.delete();
        } catch (_) {}
        throw Exception(apkStructErr);
      }
    }

    final finalFile = File(targetPath);
    if (await finalFile.exists()) {
      await finalFile.delete();
    }
    await partFile.rename(targetPath);

    _downloadedBytes = actualLen;
    _totalBytes = actualLen;
    _downloadedFilePath = targetPath;
    _status = AppUpdateStatus.readyToInstall;
    _statusMessage = _sha256Verified
        ? '下载完成并通过 SHA-256 校验，可立即安装'
        : '安装包下载完成，可立即安装';
    notifyListeners();
    return targetPath;
  }

  /// Downloads the matched release asset using parallel route probing, multi-connection
  /// HTTP Range acceleration, smoothed EMA speed estimation, and SHA-256 verification.
  Future<String?> downloadLatestUpdate() async {
    final release = _latestRelease;
    final asset = release?.matchedAsset;
    if (release == null || asset == null) {
      _status = AppUpdateStatus.error;
      _errorMessage = '当前平台暂无直接安装包，请前往发布页下载';
      _statusMessage = _errorMessage;
      notifyListeners();
      return null;
    }

    if (_status == AppUpdateStatus.downloading) {
      return null;
    }

    // Reuse already verified file if present
    final existing = await _findExistingVerifiedDownload(release);
    if (existing != null) {
      _downloadedFilePath = existing;
      _downloadProgress = 1.0;
      _sha256Verified = release.expectedSha256 != null;
      _status = AppUpdateStatus.readyToInstall;
      _statusMessage = '安装包校验通过，准备安装 ${release.displayVersion}';
      notifyListeners();
      return existing;
    }

    _downloadCancelled = false;
    _status = AppUpdateStatus.downloading;
    _errorMessage = '';
    _downloadProgress = 0.0;
    _downloadedBytes = 0;
    _totalBytes = asset.sizeBytes;
    _downloadSpeedBytesPerSec = 0;
    _estimatedRemainingSeconds = null;
    _activeDownloadRouteLabel = '';
    _activeDownloadThreads = 1;
    _sha256Verified = false;
    _speedEstimator.reset(nowMs: DateTime.now().millisecondsSinceEpoch);
    _statusMessage = _useMirrorAcceleration
        ? '正在智能测速并优选高速下载节点...'
        : '正在下载 ${asset.name}...';
    notifyListeners();

    final updateDir = await _resolveUpdateDirectory();
    final targetPath =
        '${updateDir.path}${Platform.pathSeparator}${asset.name}';
    final partFile = File('$targetPath.part');
    Object? lastError;

    _startDownloadUiTicker();
    try {
      // 1. Custom test stream fetcher path (deterministic unit tests)
      if (_customStreamFetcher != null) {
        final candidateUrls = _buildDownloadCandidateUrls(asset.downloadUrl);
        for (final urlStr in candidateUrls) {
          if (_downloadCancelled) return null;
          final uri = Uri.parse(urlStr);
          IOSink? sink;
          try {
            if (partFile.existsSync()) {
              partFile.deleteSync();
            }
            final res = await _customStreamFetcher(uri);
            if (res.statusCode < 200 || res.statusCode >= 300) {
              throw HttpException('HTTP ${res.statusCode}', uri: uri);
            }
            _totalBytes =
                res.contentLength > 0 ? res.contentLength : asset.sizeBytes;
            _downloadedBytes = 0;
            sink = partFile.openWrite();
            await for (final chunk in res.stream) {
              if (_downloadCancelled) throw Exception('cancelled');
              sink.add(chunk);
              _downloadedBytes += chunk.length;
              _speedEstimator.recordBytes(chunk.length);
              _downloadSpeedBytesPerSec =
                  _speedEstimator.sampleSpeedBytesPerSec();
              if (_totalBytes > 0) {
                _downloadProgress =
                    (_downloadedBytes / _totalBytes).clamp(0.0, 1.0);
              }
              notifyListeners();
            }
            await sink.flush();
            await sink.close();
            sink = null;

            return await _verifyAndFinalizePartFile(
              partFile: partFile,
              targetPath: targetPath,
              release: release,
              asset: asset,
            );
          } catch (e) {
            lastError = e;
            try {
              await sink?.close();
            } catch (_) {}
            if (_downloadCancelled) {
              try {
                if (partFile.existsSync()) partFile.deleteSync();
              } catch (_) {}
              return null;
            }
          }
        }
      } else {
        // 2. Production high-speed multi-route & parallel multi-range engine
        final candidateRoutes = _buildDownloadRoutes(asset.downloadUrl);
        final probedRoutes =
            await _raceAndProbeRoutes(candidateRoutes, asset);
        if (_downloadCancelled) return null;

        final minParallelBytes = _segmentSizeOverride != null
            ? math.max(1024, _segmentSizeOverride * 2)
            : _kMinParallelFileBytes;

        final rangeCapable =
            probedRoutes.where((p) => p.supportsRange && p.totalBytes > 0).toList();
        if (rangeCapable.isNotEmpty &&
            rangeCapable.first.totalBytes >= minParallelBytes &&
            maxParallelConnections > 1) {
          final targetTotal = rangeCapable.first.totalBytes;
          final compatibleRangeRoutes = rangeCapable
              .where((p) => p.totalBytes == targetTotal)
              .toList(growable: false);
          try {
            await _downloadViaParallelRanges(
              rangeRoutes: compatibleRangeRoutes,
              totalBytes: targetTotal,
              asset: asset,
              partFile: partFile,
            );
            if (_downloadCancelled) {
              try {
                if (await partFile.exists()) await partFile.delete();
              } catch (_) {}
              return null;
            }
            return await _verifyAndFinalizePartFile(
              partFile: partFile,
              targetPath: targetPath,
              release: release,
              asset: asset,
            );
          } catch (e) {
            lastError = e;
            if (_downloadCancelled) {
              try {
                if (await partFile.exists()) await partFile.delete();
              } catch (_) {}
              return null;
            }
            // Fall through to resilient single-stream with Range resume across backup routes
            _downloadedBytes = 0;
            _downloadProgress = 0.0;
            _status = AppUpdateStatus.downloading;
          }
        }

        // 3. Resilient single-stream fallback (supports servers without HTTP 206 + Range resume)
        final orderedFallbacks = <({
          _UpdateDownloadRoute route,
          Uint8List? seed,
          int total,
        })>[
          for (final p in probedRoutes)
            (
              route: p.route,
              seed: p.initialBytes,
              total: p.totalBytes,
            ),
          for (final r in candidateRoutes)
            if (!probedRoutes.any(
              (p) =>
                  p.route.uri == r.uri &&
                  p.route.findProxyDirective == r.findProxyDirective,
            ))
              (route: r, seed: null, total: asset.sizeBytes),
        ];

        for (final item in orderedFallbacks) {
          if (_downloadCancelled) return null;
          try {
            _downloadedBytes = 0;
            _downloadProgress = 0.0;
            _status = AppUpdateStatus.downloading;
            await _downloadSingleRouteWithResume(
              route: item.route,
              asset: asset,
              partFile: partFile,
              preSeededBytes: item.seed,
              knownTotalBytes: item.total,
            );
            if (_downloadCancelled) {
              try {
                if (await partFile.exists()) await partFile.delete();
              } catch (_) {}
              return null;
            }
            return await _verifyAndFinalizePartFile(
              partFile: partFile,
              targetPath: targetPath,
              release: release,
              asset: asset,
            );
          } catch (e) {
            lastError = e;
            if (_downloadCancelled) {
              try {
                if (await partFile.exists()) await partFile.delete();
              } catch (_) {}
              return null;
            }
          }
        }
      }
    } finally {
      _stopDownloadUiTicker();
      _closeAllActiveClients(force: false);
    }

    _status = AppUpdateStatus.error;
    _downloadSpeedBytesPerSec = 0;
    _estimatedRemainingSeconds = null;
    _errorMessage = (lastError ?? '网络连接中断')
        .toString()
        .replaceFirst('Exception: ', '');
    _statusMessage = '下载更新失败：$_errorMessage';
    notifyListeners();
    return null;
  }

  /// Downloads (if not yet downloaded) and immediately installs & relaunches on the current platform.
  Future<bool> downloadAndInstall() async {
    await ensureInitialized();
    final release = _latestRelease;
    if (release == null) return false;

    String? pkgPath = _downloadedFilePath;
    if (pkgPath == null || !File(pkgPath).existsSync()) {
      pkgPath = await downloadLatestUpdate();
    }
    if (pkgPath == null) return false;
    return installDownloadedUpdate(filePath: pkgPath);
  }

  /// Applies an already-downloaded update package according to the current OS platform.
  Future<bool> installDownloadedUpdate({String? filePath}) async {
    final release = _latestRelease;
    final path = filePath ?? _downloadedFilePath;
    if (release == null || path == null || path.isEmpty) return false;

    final platform = resolveTargetPlatform();
    if (_customInstaller != null) {
      _status = AppUpdateStatus.installing;
      _statusMessage = '正在执行版本升级...';
      notifyListeners();
      final ok = await _customInstaller(path, release, platform);
      if (ok) {
        _status = AppUpdateStatus.readyToInstall;
        _statusMessage = '已启动安装程序';
      } else {
        _status = AppUpdateStatus.error;
        _errorMessage = '启动安装程序失败';
        _statusMessage = _errorMessage;
      }
      notifyListeners();
      return ok;
    }

    switch (platform) {
      case AppUpdateTargetPlatform.android:
      case AppUpdateTargetPlatform.androidTv:
        return _installAndroidApk(path);
      case AppUpdateTargetPlatform.macos:
        return _installMacOsBundle(path, release);
      case AppUpdateTargetPlatform.windows:
        return _installWindowsArchive(path);
      case AppUpdateTargetPlatform.linux:
        return _installLinuxArchive(path);
      case AppUpdateTargetPlatform.ios:
        return openReleaseInBrowser();
    }
  }

  /// Resumes pending Android APK installation automatically when user returns from Unknown Sources permission settings.
  Future<void> handleAppResumed() async {
    if (!_pendingAndroidInstallOnResume) return;
    if (!Platform.isAndroid) {
      _pendingAndroidInstallOnResume = false;
      return;
    }
    final path = _downloadedFilePath;
    if (path == null || !await File(path).exists()) {
      _pendingAndroidInstallOnResume = false;
      return;
    }
    try {
      final allowed = await _androidUpdaterChannel
              .invokeMethod<bool>('canRequestPackageInstalls') ??
          false;
      if (allowed) {
        _pendingAndroidInstallOnResume = false;
        await _installAndroidApk(path);
      }
    } catch (_) {}
  }

  Future<bool> openAndroidUnknownSourcesSettings() async {
    if (!Platform.isAndroid) return false;
    _pendingAndroidInstallOnResume = true;
    try {
      return await _androidUpdaterChannel
              .invokeMethod<bool>('openUnknownSourcesSettings') ??
          false;
    } catch (_) {
      return false;
    }
  }

  Future<bool> _installAndroidApk(String apkPath) async {
    try {
      final canInstall = await _androidUpdaterChannel
              .invokeMethod<bool>('canRequestPackageInstalls') ??
          true;
      if (!canInstall) {
        _status = AppUpdateStatus.permissionRequired;
        _pendingAndroidInstallOnResume = true;
        _statusMessage = '请先允许「流光视频」安装应用更新，授权返回后将自动调起安装';
        notifyListeners();
        await _androidUpdaterChannel
            .invokeMethod<bool>('openUnknownSourcesSettings');
        return false;
      }

      _status = AppUpdateStatus.installing;
      _statusMessage = '正在调起系统软件包安装程序...';
      notifyListeners();

      final res = await _androidUpdaterChannel
          .invokeMapMethod<String, dynamic>('installApk', {'path': apkPath});
      final ok = res?['ok'] == true;
      if (ok) {
        _pendingAndroidInstallOnResume = false;
        _status = AppUpdateStatus.readyToInstall;
        _statusMessage = '已调起 Android 系统升级确认界面';
        notifyListeners();
        return true;
      }

      final reason = (res?['reason'] ?? 'install_failed').toString();
      if (reason == 'permission_required') {
        _status = AppUpdateStatus.permissionRequired;
        _pendingAndroidInstallOnResume = true;
        _statusMessage = '需要授予「安装未知应用」权限后才能完成升级';
        notifyListeners();
        await _androidUpdaterChannel
            .invokeMethod<bool>('openUnknownSourcesSettings');
        return false;
      }
      if (reason.startsWith('invalid_apk')) {
        try {
          final badFile = File(apkPath);
          if (await badFile.exists()) await badFile.delete();
        } catch (_) {}
        _downloadedFilePath = null;
        _sha256Verified = false;
        throw Exception('安装包校验未通过 ($reason)，已清理损坏缓存，请重新点击下载');
      }
      throw Exception(reason);
    } catch (e) {
      _status = AppUpdateStatus.error;
      _errorMessage = '调起 APK 安装失败：$e';
      _statusMessage = _errorMessage;
      notifyListeners();
      return false;
    }
  }

  /// macOS silent in-place `.app` bundle replacement & automatic relaunch!
  Future<bool> _installMacOsBundle(
    String archivePath,
    AppReleaseInfo release,
  ) async {
    _status = AppUpdateStatus.installing;
    _statusMessage = '正在解压并自动替换 macOS 应用程序包...';
    notifyListeners();

    try {
      // If the downloaded asset is a .dmg rather than .zip, open it in Finder
      if (archivePath.toLowerCase().endsWith('.dmg')) {
        await Process.run('/usr/bin/open', [archivePath]);
        _status = AppUpdateStatus.readyToInstall;
        _statusMessage = '已挂载 DMG 镜像，请将应用拖入 Applications 完成更新';
        notifyListeners();
        return true;
      }

      final exePath = Platform.resolvedExecutable;
      final macOsMarker = '/Contents/MacOS/';
      final markerIdx = exePath.indexOf(macOsMarker);
      if (markerIdx <= 0) {
        throw Exception('当前未运行于标准 .app 应用包内 ($exePath)');
      }
      final targetAppPath = exePath.substring(0, markerIdx);
      if (!targetAppPath.endsWith('.app')) {
        throw Exception('无法定位目标 .app 路径 ($targetAppPath)');
      }

      final updateDir = await _resolveUpdateDirectory();
      final stageDir = Directory(
        '${updateDir.path}/macos_stage_${DateTime.now().millisecondsSinceEpoch}',
      );
      await stageDir.create(recursive: true);

      final dittoRes = await Process.run(
        '/usr/bin/ditto',
        ['-x', '-k', archivePath, stageDir.path],
      );
      if (dittoRes.exitCode != 0) {
        throw Exception('解压更新包失败: ${dittoRes.stderr}');
      }

      Directory? stagedApp;
      await for (final entity
          in stageDir.list(recursive: false, followLinks: false)) {
        if (entity is Directory && entity.path.endsWith('.app')) {
          stagedApp = entity;
          break;
        }
      }
      if (stagedApp == null) {
        throw Exception('更新压缩包内未找到有效的 .app 应用包');
      }

      // Clear Gatekeeper quarantine attributes on the newly extracted .app
      await Process.run('/usr/bin/xattr', ['-cr', stagedApp.path]);

      final currentPid = pid;
      final scriptFile =
          File('${updateDir.path}/apply_macos_update_$currentPid.sh');

      String escSh(String s) => "'${s.replaceAll("'", "'\\''")}'";

      final scriptContent = '''#!/bin/sh
APP_PID=$currentPid
TARGET_APP=${escSh(targetAppPath)}
STAGED_APP=${escSh(stagedApp.path)}
STAGE_DIR=${escSh(stageDir.path)}

i=0
while kill -0 "\$APP_PID" 2>/dev/null && [ \$i -lt 75 ]; do
  sleep 0.2
  i=\$((i + 1))
done

rm -rf "\$TARGET_APP" 2>/dev/null
if mv "\$STAGED_APP" "\$TARGET_APP" 2>/dev/null; then
  xattr -cr "\$TARGET_APP" 2>/dev/null || true
  open "\$TARGET_APP"
else
  /usr/bin/osascript -e "do shell script \\"rm -rf '\$TARGET_APP' && mv '\$STAGED_APP' '\$TARGET_APP' && xattr -cr '\$TARGET_APP'\\" with administrator privileges" && open "\$TARGET_APP"
fi

rm -rf "\$STAGE_DIR" 2>/dev/null || true
rm -f "\$0" 2>/dev/null || true
''';

      await scriptFile.writeAsString(scriptContent, flush: true);
      await Process.run('/bin/chmod', ['+x', scriptFile.path]);

      await Process.start(
        '/bin/sh',
        [scriptFile.path],
        mode: ProcessStartMode.detached,
      );

      await Future<void>.delayed(const Duration(milliseconds: 250));
      exit(0);
    } catch (e) {
      _status = AppUpdateStatus.error;
      _errorMessage = 'macOS 自动升级失败：$e';
      _statusMessage = _errorMessage;
      notifyListeners();
      return false;
    }
  }

  /// Windows x64 in-place directory update & automatic relaunch via detached batch script!
  Future<bool> _installWindowsArchive(String archivePath) async {
    _status = AppUpdateStatus.installing;
    _statusMessage = '正在解压 Windows 更新包并准备自动重启...';
    notifyListeners();

    try {
      if (archivePath.toLowerCase().endsWith('.exe')) {
        await Process.start(
          archivePath,
          const <String>[],
          mode: ProcessStartMode.detached,
        );
        await Future<void>.delayed(const Duration(milliseconds: 250));
        exit(0);
      }

      final exePath = Platform.resolvedExecutable;
      final appDir = File(exePath).parent.path;
      final updateDir = await _resolveUpdateDirectory();
      final stageDir = Directory(
        '${updateDir.path}\\win_stage_${DateTime.now().millisecondsSinceEpoch}',
      );
      await stageDir.create(recursive: true);

      // Prefer built-in Windows 10/11 tar.exe for fast zip extraction, fallback to PowerShell Expand-Archive
      var extracted = false;
      try {
        final tarRes = await Process.run(
          'tar.exe',
          ['-xf', archivePath, '-C', stageDir.path],
        );
        extracted = tarRes.exitCode == 0;
      } catch (_) {}

      if (!extracted) {
        final psRes = await Process.run(
          'powershell',
          [
            '-NoProfile',
            '-ExecutionPolicy',
            'Bypass',
            '-Command',
            "Expand-Archive -LiteralPath '${archivePath.replaceAll("'", "''")}' -DestinationPath '${stageDir.path.replaceAll("'", "''")}' -Force",
          ],
        );
        if (psRes.exitCode != 0) {
          throw Exception('解压更新包失败: ${psRes.stderr}');
        }
      }

      var sourceDir = stageDir;
      final topEntries = await stageDir.list(followLinks: false).toList();
      if (topEntries.length == 1 && topEntries.first is Directory) {
        sourceDir = topEntries.first as Directory;
      }

      // Resolve the Windows PowerShell executable explicitly when available so
      // detached launch never pops up a Windows Terminal window or relies on
      // PATH entries (like Git Bash's `find`).
      final sysRoot = Platform.environment['SystemRoot'] ?? r'C:\Windows';
      final fullPsPath =
          '$sysRoot\\System32\\WindowsPowerShell\\v1.0\\powershell.exe';
      final psExecutable = File(fullPsPath).existsSync()
          ? fullPsPath
          : 'powershell.exe';

      final currentPid = pid;
      final logFilePath = '${updateDir.path}\\last_win_update.log';
      final psFile =
          File('${updateDir.path}\\apply_win_update_$currentPid.ps1');
      final psContent = buildWindowsPowerShellUpdateScript(
        currentPid: currentPid,
        sourceDirPath: sourceDir.path,
        appDirPath: appDir,
        exePath: exePath,
        stageDirPath: stageDir.path,
        logPath: logFilePath,
        scriptPath: psFile.path,
      );

      // Write UTF-8 with BOM so Windows PowerShell 5.1 reads Chinese/Unicode
      // paths (e.g. 流光视频) accurately instead of assuming system ANSI codepage.
      await psFile.writeAsBytes(
        <int>[0xEF, 0xBB, 0xBF, ...utf8.encode(psContent)],
        flush: true,
      );

      // Flush latest desktop config backup before terminating.
      await DesktopConfigBackupService.syncBackupNow();

      var launched = false;
      try {
        await Process.start(
          psExecutable,
          <String>[
            '-NoProfile',
            '-NonInteractive',
            '-ExecutionPolicy',
            'Bypass',
            '-WindowStyle',
            'Hidden',
            '-File',
            psFile.path,
          ],
          mode: ProcessStartMode.detached,
          runInShell: false,
        );
        launched = true;
      } catch (_) {}

      if (!launched) {
        final batFile =
            File('${updateDir.path}\\apply_win_update_$currentPid.cmd');
        final batContent = buildWindowsFallbackCmdScript(
          currentPid: currentPid,
          sourceDirPath: sourceDir.path,
          appDirPath: appDir,
          exePath: exePath,
          stageDirPath: stageDir.path,
          logPath: logFilePath,
        );
        await batFile.writeAsString(batContent, flush: true);
        await Process.start(
          '$sysRoot\\System32\\cmd.exe',
          ['/c', batFile.path],
          mode: ProcessStartMode.detached,
          runInShell: false,
        );
      }

      await Future<void>.delayed(const Duration(milliseconds: 400));
      exit(0);
    } catch (e) {
      _status = AppUpdateStatus.error;
      _errorMessage = 'Windows 自动升级失败：$e';
      _statusMessage = _errorMessage;
      notifyListeners();
      return false;
    }
  }

  /// Generates a hidden, stdin-free PowerShell script that cleanly waits for
  /// [currentPid] to exit, retries copying over locked DLLs/EXEs, preserves
  /// `data\shared_preferences_backup.json`, launches the updated executable
  /// with the correct working directory, and records a diagnostic log.
  @visibleForTesting
  static String buildWindowsPowerShellUpdateScript({
    required int currentPid,
    required String sourceDirPath,
    required String appDirPath,
    required String exePath,
    required String stageDirPath,
    required String logPath,
    required String scriptPath,
  }) {
    String q(String value) => value.replaceAll("'", "''");
    final lines = <String>[
      r'$ErrorActionPreference = "Stop"',
      "\$oldPid = $currentPid",
      "\$sourceDir = '${q(sourceDirPath)}'",
      "\$appDir = '${q(appDirPath)}'",
      "\$exePath = '${q(exePath)}'",
      "\$stageDir = '${q(stageDirPath)}'",
      "\$logPath = '${q(logPath)}'",
      "\$scriptPath = '${q(scriptPath)}'",
      r'function Write-UpdateLog([string]$msg) {',
      r'  try {',
      r'    $ts = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss.fff")',
      r'    Add-Content -LiteralPath $logPath -Value "[$ts] $msg" -Encoding UTF8',
      r'  } catch {}',
      r'}',
      r'Write-UpdateLog "Start update: pid=$oldPid source=$sourceDir target=$appDir exe=$exePath"',
      r'$deadline = (Get-Date).AddSeconds(30)',
      r'while ((Get-Date) -lt $deadline) {',
      r'  $proc = Get-Process -Id $oldPid -ErrorAction SilentlyContinue',
      r'  if (-not $proc) { break }',
      r'  Start-Sleep -Milliseconds 300',
      r'}',
      r'$stillRunning = Get-Process -Id $oldPid -ErrorAction SilentlyContinue',
      r'if ($stillRunning) {',
      r'  Write-UpdateLog "Old process still alive after 30s; forcing stop"',
      r'  try { Stop-Process -Id $oldPid -Force -ErrorAction SilentlyContinue } catch {}',
      r'  Start-Sleep -Milliseconds 500',
      r'}',
      r'Start-Sleep -Milliseconds 500',
      r'$copyOk = $false',
      r'$lastErr = ""',
      r'for ($attempt = 1; $attempt -le 20; $attempt++) {',
      r'  try {',
      r'    $items = Get-ChildItem -LiteralPath $sourceDir -Recurse -Force',
      r'    foreach ($item in $items) {',
      r'      $rel = $item.FullName.Substring($sourceDir.Length).TrimStart("\", "/")',
      r'      if ([string]::IsNullOrEmpty($rel)) { continue }',
      r'      $dest = Join-Path $appDir $rel',
      r'      if ($item.PSIsContainer) {',
      r'        if (-not (Test-Path -LiteralPath $dest)) {',
      r'          New-Item -ItemType Directory -Path $dest -Force | Out-Null',
      r'        }',
      r'      } else {',
      r'        if ($rel -ieq "data\shared_preferences_backup.json" -and (Test-Path -LiteralPath $dest)) {',
      r'          continue',
      r'        }',
      r'        $destParent = Split-Path -Parent $dest',
      r'        if (-not (Test-Path -LiteralPath $destParent)) {',
      r'          New-Item -ItemType Directory -Path $destParent -Force | Out-Null',
      r'        }',
      r'        Copy-Item -LiteralPath $item.FullName -Destination $dest -Force -ErrorAction Stop',
      r'      }',
      r'    }',
      r'    $copyOk = $true',
      r'    Write-UpdateLog "Copy completed on attempt $attempt"',
      r'    break',
      r'  } catch {',
      r'    $lastErr = $_.Exception.Message',
      r'    Write-UpdateLog "Copy attempt $attempt failed: $lastErr"',
      r'    Start-Sleep -Milliseconds 500',
      r'  }',
      r'}',
      r'$launchExe = $exePath',
      r'$exeLeaf = Split-Path -Leaf $exePath',
      r'$expectedInSource = Join-Path $sourceDir $exeLeaf',
      r'if (-not (Test-Path -LiteralPath $expectedInSource)) {',
      r'  $candidateExe = Get-ChildItem -LiteralPath $sourceDir -Filter "*.exe" -File | Where-Object { $_.Name -notmatch "^unins" } | Select-Object -First 1',
      r'  if ($candidateExe) {',
      r'    $launchExe = Join-Path $appDir $candidateExe.Name',
      r'  }',
      r'}',
      r'if (-not $copyOk) {',
      r'  Write-UpdateLog "Update copy failed after retries: $lastErr"',
      r'}',
      r'if (Test-Path -LiteralPath $launchExe) {',
      r'  Write-UpdateLog "Launching updated app: $launchExe (cwd=$appDir)"',
      r'  try {',
      r'    Start-Process -FilePath $launchExe -WorkingDirectory $appDir',
      r'  } catch {',
      r'    Write-UpdateLog "Start-Process failed: $($_.Exception.Message)"',
      r'  }',
      r'} else {',
      r'  Write-UpdateLog "Launch target missing: $launchExe"',
      r'}',
      r'if ($copyOk) {',
      r'  try { Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue } catch {}',
      r'}',
      r'try { Remove-Item -LiteralPath $scriptPath -Force -ErrorAction SilentlyContinue } catch {}',
    ];
    return '${lines.join('\r\n')}\r\n';
  }

  /// Fallback `.cmd` updater used only if `powershell.exe` fails to launch.
  /// Avoids `find /I` (which can hang detached on stdin), `timeout` (which fails
  /// with redirected stdin), and the previous `set /aTRIES=0` typo.
  @visibleForTesting
  static String buildWindowsFallbackCmdScript({
    required int currentPid,
    required String sourceDirPath,
    required String appDirPath,
    required String exePath,
    required String stageDirPath,
    required String logPath,
  }) {
    return <String>[
      '@echo off',
      'chcp 65001 >nul',
      'set /a TRIES=0',
      'set /a COPY_TRIES=0',
      ':WAIT_LOOP',
      '"%SystemRoot%\\System32\\tasklist.exe" /FI "PID eq $currentPid" /FO CSV /NH <NUL 2>NUL | "%SystemRoot%\\System32\\findstr.exe" /L /C:",\\"$currentPid\\"," >NUL',
      'if not errorlevel 1 (',
      '  set /a TRIES+=1',
      '  if %TRIES% LSS 30 (',
      '    "%SystemRoot%\\System32\\PING.EXE" -n 2 127.0.0.1 >NUL',
      '    goto WAIT_LOOP',
      '  )',
      ')',
      '"%SystemRoot%\\System32\\PING.EXE" -n 2 127.0.0.1 >NUL',
      ':COPY_LOOP',
      '"%SystemRoot%\\System32\\xcopy.exe" "$sourceDirPath\\*" "$appDirPath\\" /E /Y /I /Q >>"$logPath" 2>&1',
      'if errorlevel 1 (',
      '  set /a COPY_TRIES+=1',
      '  if %COPY_TRIES% LSS 12 (',
      '    "%SystemRoot%\\System32\\PING.EXE" -n 2 127.0.0.1 >NUL',
      '    goto COPY_LOOP',
      '  )',
      ')',
      'start "" /D "$appDirPath" "$exePath"',
      'rmdir /S /Q "$stageDirPath" >NUL 2>&1',
      'del "%~f0" >NUL 2>&1',
      '',
    ].join('\r\n');
  }

  /// Linux x64 in-place bundle update & automatic relaunch!
  Future<bool> _installLinuxArchive(String archivePath) async {
    _status = AppUpdateStatus.installing;
    _statusMessage = '正在解压 Linux 更新包并准备自动重启...';
    notifyListeners();

    try {
      final exePath = Platform.resolvedExecutable;
      final appDir = File(exePath).parent.path;
      final updateDir = await _resolveUpdateDirectory();
      final stageDir = Directory(
        '${updateDir.path}/linux_stage_${DateTime.now().millisecondsSinceEpoch}',
      );
      await stageDir.create(recursive: true);

      final tarRes = await Process.run(
        'tar',
        ['-xzf', archivePath, '-C', stageDir.path],
      );
      if (tarRes.exitCode != 0) {
        throw Exception('解压 tar.gz 失败: ${tarRes.stderr}');
      }

      var sourceDir = stageDir;
      final topEntries = await stageDir.list(followLinks: false).toList();
      if (topEntries.length == 1 && topEntries.first is Directory) {
        sourceDir = topEntries.first as Directory;
      }

      final currentPid = pid;
      final scriptFile =
          File('${updateDir.path}/apply_linux_update_$currentPid.sh');

      String escSh(String s) => "'${s.replaceAll("'", "'\\''")}'";

      final scriptContent = '''#!/bin/sh
APP_PID=$currentPid
STAGE_DIR=${escSh(sourceDir.path)}
STAGE_ROOT=${escSh(stageDir.path)}
APP_DIR=${escSh(appDir)}
EXE_PATH=${escSh(exePath)}

i=0
while kill -0 "\$APP_PID" 2>/dev/null && [ \$i -lt 75 ]; do
  sleep 0.2
  i=\$((i + 1))
done

cp -rf "\$STAGE_DIR"/. "\$APP_DIR"/
chmod +x "\$EXE_PATH" 2>/dev/null || true
nohup "\$EXE_PATH" >/dev/null 2>&1 &
rm -rf "\$STAGE_ROOT" 2>/dev/null || true
rm -f "\$0" 2>/dev/null || true
''';

      await scriptFile.writeAsString(scriptContent, flush: true);
      await Process.run('/bin/chmod', ['+x', scriptFile.path]);

      await Process.start(
        '/bin/sh',
        [scriptFile.path],
        mode: ProcessStartMode.detached,
      );

      await Future<void>.delayed(const Duration(milliseconds: 250));
      exit(0);
    } catch (e) {
      _status = AppUpdateStatus.error;
      _errorMessage = 'Linux 自动升级失败：$e';
      _statusMessage = _errorMessage;
      notifyListeners();
      return false;
    }
  }

  /// iOS / iPadOS one-tap sideloader URL schemes (`trollstore`, `sidestore`, `altstore`).
  Future<bool> launchIosSideloaderScheme(String installerKind) async {
    final asset = _latestRelease?.matchedAsset;
    if (asset == null || asset.downloadUrl.isEmpty) return false;
    final mirrors = _effectiveMirrors;
    final ipaUrl = (_useMirrorAcceleration && mirrors.isNotEmpty)
        ? '${mirrors.first}${asset.downloadUrl}'
        : asset.downloadUrl;
    final encoded = Uri.encodeComponent(ipaUrl);

    final schemeUrl = switch (installerKind) {
      'trollstore' => 'apple-magnifier://install?url=$encoded',
      'sidestore' => 'sidestore://install?url=$encoded',
      'altstore' => 'altstore://install?url=$encoded',
      _ => asset.downloadUrl,
    };

    try {
      final uri = Uri.parse(schemeUrl);
      return await launchUrl(uri, mode: LaunchMode.externalApplication);
    } catch (_) {
      return false;
    }
  }

  Future<bool> openReleaseInBrowser({bool directAsset = false}) async {
    final rel = _latestRelease;
    final url = (directAsset && rel?.matchedAsset != null)
        ? rel!.matchedAsset!.downloadUrl
        : (rel?.htmlUrl ?? githubReleasesHtmlUrl);
    try {
      return await launchUrl(
        Uri.parse(url),
        mode: LaunchMode.externalApplication,
      );
    } catch (_) {
      return false;
    }
  }

  @override
  void dispose() {
    _stopDownloadUiTicker();
    _closeAllActiveClients(force: true);
    super.dispose();
  }
}
