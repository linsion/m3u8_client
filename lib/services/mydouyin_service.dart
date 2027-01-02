import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/mydouyin_models.dart';
import 'api_client.dart';

/// Client service communicating with a MyDouyin backend (`mydouyin-web` gateway
/// or direct `internal/core` HTTP API).
class MyDouyinService extends ChangeNotifier {
  MyDouyinService({http.Client? httpClient})
      : _client = httpClient ?? http.Client();

  static final MyDouyinService instance = MyDouyinService();

  static const String _prefBaseUrl = 'mydouyin_server_url';
  static const String _prefAuthMode = 'mydouyin_auth_mode';
  static const String _prefSecret = 'mydouyin_secret';
  static const String _prefLastMode = 'mydouyin_last_mode';
  static const String _prefLocalBin = 'mydouyin_local_bin_path';

  final http.Client _client;
  ApiClient? _serverApi;
  MyDouyinServerBackendStatus? _serverBackendStatus;

  Process? _localProcess;
  String _localBinaryPath = '';
  String _localProcessStatus = '';
  bool _localProcessRunning = false;
  bool _autoStartingLocal = false;
  Future<bool>? _localRestartFuture;
  final List<String> _localLogTail = [];
  IOSink? _localLogSink;

  // Real-time Core Events WebSocket (/api/v1/events)
  WebSocket? _eventsWs;
  Timer? _eventsReconnectTimer;
  bool _eventsDisposed = false;
  final StreamController<MyDouyinCoreEvent> _eventsController =
      StreamController<MyDouyinCoreEvent>.broadcast();

  Stream<MyDouyinCoreEvent> get events => _eventsController.stream;
  bool get eventsConnected => _eventsWs != null;

  static const MethodChannel _androidLocalChannel =
      MethodChannel('com.linsion.m3u8_client/mydouyin_local');

  bool get usesAndroidLocalChannel => !kIsWeb && Platform.isAndroid;
  bool get usesNativeLocalChannel =>
      !kIsWeb && (Platform.isAndroid || Platform.isIOS);
  bool get canManageLocalProcess =>
      !kIsWeb &&
      (Platform.isMacOS ||
          Platform.isWindows ||
          Platform.isLinux ||
          Platform.isAndroid ||
          Platform.isIOS);
  String get localBinaryPath => _localBinaryPath;
  String get localProcessStatus => _localProcessStatus;
  bool get localProcessRunning => _localProcessRunning;
  List<String> get localLogTail => List.unmodifiable(_localLogTail);

  Future<bool> checkAndroidLocalAvailable() => checkNativeLocalAvailable();

  Future<bool> checkNativeLocalAvailable() async {
    if (!usesNativeLocalChannel) return false;
    try {
      final res = await _androidLocalChannel.invokeMapMethod<String, dynamic>(
        'isAvailable',
      );
      final available = res?['available'] == true;
      final path = (res?['path'] ?? '').toString();
      if (available && path.isNotEmpty) {
        _localBinaryPath = path;
      }
      return available;
    } catch (_) {
      return false;
    }
  }

  bool _isLoopbackUrl(String rawUrl) {
    final uri = Uri.tryParse(rawUrl);
    if (uri == null) return false;
    return uri.host == '127.0.0.1' || uri.host == 'localhost';
  }

  bool _isConnectionRefusedError(Object error) {
    final lower = error.toString().toLowerCase();
    return lower.contains('connection refused') ||
        lower.contains('errno = 61') ||
        lower.contains('errno = 111') ||
        lower.contains('errno = 10061');
  }

  void _appendLocalLog(String line) {
    final trimmed = line.trimRight();
    if (trimmed.isEmpty) return;
    _localLogTail.add(trimmed);
    if (_localLogTail.length > 60) {
      _localLogTail.removeRange(0, _localLogTail.length - 60);
    }
    try {
      _localLogSink?.writeln('[${DateTime.now().toIso8601String()}] $trimmed');
    } catch (_) {}
  }

  Future<bool> _probeHealthz(String baseUrl) async {
    try {
      final resp = await _client
          .get(Uri.parse('$baseUrl/healthz'))
          .timeout(const Duration(seconds: 2));
      return resp.statusCode == 200;
    } catch (_) {
      return false;
    }
  }

  Future<bool> _ensureLocalWebRunning() async {
    if (_localRestartFuture != null) {
      return await _localRestartFuture!;
    }
    if (!canManageLocalProcess || _config.authMode != MyDouyinAuthMode.web) {
      return false;
    }
    final base = _config.normalizedBaseUrl;
    if (!_isLoopbackUrl(base)) return false;
    final uri = Uri.tryParse(base);
    if (uri == null) return false;
    final bin = usesNativeLocalChannel ? _localBinaryPath : detectLocalBinaryPath();
    if (!usesNativeLocalChannel && bin.isEmpty) return false;

    final future = () async {
      if (await _probeHealthz(base)) {
        return true;
      }
      _autoStartingLocal = true;
      try {
        return await startLocalWebProcess(
          binaryPath: bin,
          port: uri.hasPort ? uri.port : 18081,
          password: _config.secret,
          reuseIfHealthy: true,
        );
      } finally {
        _autoStartingLocal = false;
      }
    }();
    _localRestartFuture = future;
    try {
      return await future;
    } finally {
      if (_localRestartFuture == future) {
        _localRestartFuture = null;
      }
    }
  }

  Future<T> _withLocalRetry<T>(Future<T> Function() action) async {
    try {
      return await action();
    } catch (e) {
      if (!_autoStartingLocal &&
          canManageLocalProcess &&
          _config.authMode == MyDouyinAuthMode.web &&
          _isLoopbackUrl(_config.normalizedBaseUrl) &&
          _isConnectionRefusedError(e)) {
        final recovered = await _ensureLocalWebRunning();
        if (recovered) {
          return await action();
        }
      }
      rethrow;
    }
  }

  /// Auto-detects a local `mydouyin-web` binary on Desktop so parsing and
  /// media streaming run on the user's own residential IP instead of a slow VPS.
  String detectLocalBinaryPath() {
    if (!canManageLocalProcess) return '';
    final osName = Platform.isMacOS
        ? 'darwin'
        : (Platform.isWindows ? 'windows' : 'linux');
    final ext = Platform.isWindows ? '.exe' : '';
    final exeDir = File(Platform.resolvedExecutable).parent.path;
    final cwd = Directory.current.path;
    final candidates = <String>[
      if (_localBinaryPath.isNotEmpty) _localBinaryPath,
      '$exeDir${Platform.pathSeparator}mydouyin-web$ext',
      if (Platform.isMacOS)
        '$exeDir${Platform.pathSeparator}..${Platform.pathSeparator}Resources${Platform.pathSeparator}mydouyin-web',
      '$cwd${Platform.pathSeparator}dist${Platform.pathSeparator}mydouyin${Platform.pathSeparator}mydouyin-web-$osName-arm64$ext',
      '$cwd${Platform.pathSeparator}dist${Platform.pathSeparator}mydouyin${Platform.pathSeparator}mydouyin-web-$osName-amd64$ext',
      '$cwd${Platform.pathSeparator}dist${Platform.pathSeparator}mydouyin${Platform.pathSeparator}mydouyin-web$ext',
    ];
    for (final path in candidates) {
      try {
        if (path.isNotEmpty && File(path).existsSync()) {
          return path;
        }
      } catch (_) {}
    }
    return '';
  }

  MyDouyinServerConfig _config = const MyDouyinServerConfig(
    authMode: MyDouyinAuthMode.serverProxy,
  );
  bool _initialized = false;
  bool _connected = false;
  bool _connecting = false;
  String _serverVersion = '';
  String _sessionCookie = '';
  String _errorMessage = '';
  String _selectedModeId = '';
  List<MyDouyinModeInfo> _modes = const [];
  Map<String, MyDouyinAuthState> _authStates = const {};

  MyDouyinServerConfig get config => _config;
  MyDouyinServerBackendStatus? get serverBackendStatus => _serverBackendStatus;
  bool get hasServerApi =>
      _serverApi != null && _serverApi!.config.normalizedBaseUrl.isNotEmpty;

  /// Binds `m3u8_server`'s [ApiClient] so MyDouyin can seamlessly reuse
  /// existing server authentication, HTTPS, and single-port reverse proxy.
  void bindServerApi(ApiClient? api) {
    _serverApi = api;
  }
  bool get initialized => _initialized;
  bool get connected => _connected;
  bool get connecting => _connecting;
  String get serverVersion => _serverVersion;
  String get errorMessage => _errorMessage;
  String get selectedModeId => _selectedModeId;
  List<MyDouyinModeInfo> get modes => _modes;
  Map<String, MyDouyinAuthState> get authStates => _authStates;

  MyDouyinModeInfo? get selectedMode {
    if (_modes.isEmpty) return null;
    for (final m in _modes) {
      if (m.id == _selectedModeId) return m;
    }
    return _modes.first;
  }

  /// Headers attached to image / media / subtitle requests aimed at the
  /// MyDouyin backend origin.
  Map<String, String> get mediaHeaders {
    if (_config.authMode == MyDouyinAuthMode.serverProxy && _serverApi != null) {
      return Map<String, String>.from(_serverApi!.authHeaders)
        ..remove('Accept');
    }
    final headers = <String, String>{};
    if (_config.authMode == MyDouyinAuthMode.web) {
      if (_sessionCookie.isNotEmpty) {
        headers['Cookie'] = _sessionCookie;
      }
    } else if (_config.secret.trim().isNotEmpty) {
      headers['Authorization'] = 'Bearer ${_config.secret.trim()}';
    }
    return headers;
  }

  /// Headers attached to JSON API requests.
  Map<String, String> _apiHeaders({bool jsonBody = false, bool photos = false}) {
    final headers = <String, String>{
      'Accept': 'application/json',
      ...mediaHeaders,
    };
    if (jsonBody) {
      headers['Content-Type'] = 'application/json; charset=utf-8';
    }
    if (photos) {
      headers['X-MyDouyin-Photos'] = '1';
    }
    return headers;
  }

  /// Resolves a relative or origin-matching MyDouyin URL (images, streams,
  /// subtitles, danmaku, WebSockets) against the configured backend base URL.
  String resolveMediaUrl(String raw, {bool forWebSocket = false}) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return '';
    final base = _config.normalizedBaseUrl;
    if (base.isEmpty) return trimmed;

    Uri? uri;
    if (trimmed.startsWith('http://') ||
        trimmed.startsWith('https://') ||
        trimmed.startsWith('ws://') ||
        trimmed.startsWith('wss://')) {
      uri = Uri.tryParse(trimmed);
    } else if (trimmed.startsWith('/')) {
      uri = Uri.tryParse('$base$trimmed');
    } else {
      uri = Uri.tryParse('$base/$trimmed');
    }
    if (uri == null) return trimmed;

    final baseUri = Uri.tryParse(base);
    final sameOrigin = baseUri != null &&
        uri.host == baseUri.host &&
        ((uri.hasPort ? uri.port : (uri.scheme == 'https' || uri.scheme == 'wss' ? 443 : 80)) ==
            (baseUri.hasPort ? baseUri.port : (baseUri.scheme == 'https' ? 443 : 80)));

    var resolved = uri;
    if (forWebSocket) {
      final wsScheme = resolved.scheme == 'https'
          ? 'wss'
          : (resolved.scheme == 'http' ? 'ws' : resolved.scheme);
      resolved = resolved.replace(scheme: wsScheme);
    }

    if (sameOrigin &&
        _config.authMode == MyDouyinAuthMode.bearer &&
        _config.secret.trim().isNotEmpty &&
        resolved.path.startsWith('/api/v1/') &&
        !resolved.queryParameters.containsKey('token')) {
      final qp = Map<String, String>.from(resolved.queryParameters);
      qp['token'] = _config.secret.trim();
      resolved = resolved.replace(queryParameters: qp);
    }
    return resolved.toString();
  }

  Future<void> ensureInitialized() async {
    if (_initialized) return;
    _initialized = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      final baseUrl = prefs.getString(_prefBaseUrl) ?? '';
      final modeRaw = prefs.getString(_prefAuthMode);
      final secret = prefs.getString(_prefSecret) ?? '';
      _selectedModeId = prefs.getString(_prefLastMode) ?? '';
      _localBinaryPath = prefs.getString(_prefLocalBin) ?? '';
      if (usesNativeLocalChannel) {
        await checkNativeLocalAvailable();
      }
      _config = MyDouyinServerConfig(
        baseUrl: baseUrl,
        authMode: MyDouyinAuthMode.fromValue(modeRaw),
        secret: secret,
      );
      if (_config.authMode == MyDouyinAuthMode.serverProxy && hasServerApi) {
        await connectViaServerProxy(persist: false);
      } else if (_config.isConfigured) {
        await connect(_config, persist: false);
      }
    } catch (e) {
      _errorMessage = e.toString();
    }
    notifyListeners();
  }

  @visibleForTesting
  void configureForTest(
    MyDouyinServerConfig config, {
    String sessionCookie = '',
    bool connected = true,
  }) {
    _config = config;
    _sessionCookie = sessionCookie;
    _connected = connected;
    _initialized = true;
    _errorMessage = '';
  }

  Future<void> _persistConfig(MyDouyinServerConfig cfg) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_prefBaseUrl, cfg.normalizedBaseUrl);
      await prefs.setString(_prefAuthMode, cfg.authMode.value);
      await prefs.setString(_prefSecret, cfg.secret);
    } catch (_) {}
  }

  Future<void> selectMode(String modeId) async {
    if (_selectedModeId == modeId) return;
    _selectedModeId = modeId;
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_prefLastMode, modeId);
    } catch (_) {}
  }

  Future<bool> connectViaServerProxy({bool persist = true}) async {
    final api = _serverApi;
    if (api == null || api.config.normalizedBaseUrl.isEmpty) {
      _errorMessage = '尚未连接到 m3u8_server，请先登录主服务';
      _connected = false;
      notifyListeners();
      return false;
    }
    final proxyBase = '${api.config.normalizedBaseUrl}/api/mydouyin/proxy';
    return connect(
      MyDouyinServerConfig(
        baseUrl: proxyBase,
        authMode: MyDouyinAuthMode.serverProxy,
      ),
      persist: persist,
    );
  }

  Future<bool> connect(
    MyDouyinServerConfig newConfig, {
    bool persist = true,
  }) async {
    final normalized = newConfig.copyWith(
      baseUrl: newConfig.authMode == MyDouyinAuthMode.serverProxy &&
              newConfig.normalizedBaseUrl.isEmpty &&
              hasServerApi
          ? '${_serverApi!.config.normalizedBaseUrl}/api/mydouyin/proxy'
          : newConfig.normalizedBaseUrl,
    );
    if (!normalized.isConfigured) {
      _errorMessage = normalized.authMode == MyDouyinAuthMode.serverProxy
          ? '尚未连接到 m3u8_server'
          : '请输入 MyDouyin 服务地址';
      _connected = false;
      notifyListeners();
      return false;
    }

    _initialized = true;
    _connecting = true;
    _errorMessage = '';
    _config = normalized;
    _sessionCookie = '';
    notifyListeners();

    try {
      if (normalized.authMode == MyDouyinAuthMode.serverProxy) {
        await _authenticateServerProxy();
      } else if (normalized.authMode == MyDouyinAuthMode.web) {
        await _authenticateWebGateway();
      } else {
        await _verifyCoreHealth();
      }
      _connected = true;
      await fetchModes();
      if (persist) {
        await _persistConfig(normalized);
      }
      _eventsDisposed = false;
      if (!Platform.environment.containsKey('FLUTTER_TEST')) {
        unawaited(_connectEventsWebSocket());
      }
      _connecting = false;
      notifyListeners();
      return true;
    } catch (e) {
      // On desktop, if the user previously connected to a local loopback
      // mydouyin-web (e.g. before Hot Restart / app relaunch) and the port is
      // down, automatically respawn it once and retry.
      final uri = Uri.tryParse(normalized.normalizedBaseUrl);
      if (!_autoStartingLocal &&
          canManageLocalProcess &&
          normalized.authMode == MyDouyinAuthMode.web &&
          _isLoopbackUrl(normalized.normalizedBaseUrl) &&
          _isConnectionRefusedError(e) &&
          uri != null) {
        final bin = usesNativeLocalChannel
            ? _localBinaryPath
            : detectLocalBinaryPath();
        if (usesNativeLocalChannel || bin.isNotEmpty) {
          _autoStartingLocal = true;
          try {
            final ok = await startLocalWebProcess(
              binaryPath: bin,
              port: uri.hasPort ? uri.port : 18081,
              password: normalized.secret,
              reuseIfHealthy: true,
            );
            if (ok) return true;
          } finally {
            _autoStartingLocal = false;
          }
        }
      }
      _connected = false;
      _errorMessage = e.toString();
      _connecting = false;
      notifyListeners();
      return false;
    }
  }

  Future<void> disconnect() async {
    _stopEventsWebSocket();
    if (_config.authMode == MyDouyinAuthMode.web &&
        _config.isConfigured &&
        _sessionCookie.isNotEmpty) {
      try {
        await _client
            .post(
              Uri.parse('${_config.normalizedBaseUrl}/logout'),
              headers: _apiHeaders(),
            )
            .timeout(const Duration(seconds: 5));
      } catch (_) {}
    }
    _connected = false;
    _sessionCookie = '';
    _modes = const [];
    _authStates = const {};
    _serverVersion = '';
    _errorMessage = '';
    notifyListeners();
  }

  Future<void> _authenticateServerProxy() async {
    var st = await fetchServerBackendStatus();
    if (st != null && !st.ready && st.binaryFound) {
      try {
        st = await startServerBackend();
      } catch (_) {}
    }
    if (st == null || !st.ready) {
      final msg = st?.lastError.isNotEmpty == true
          ? st!.lastError
          : 'm3u8_server 上的 MyDouyin 服务尚未就绪，请在下方配置外部地址或部署 mydouyin-web';
      throw MyDouyinApiException(statusCode: 502, code: 'not_ready', message: msg);
    }
    _serverVersion = st.version;
  }

  /// Queries `GET /api/mydouyin/status` on the bound `m3u8_server`.
  Future<MyDouyinServerBackendStatus?> fetchServerBackendStatus() async {
    final api = _serverApi;
    if (api == null || api.config.normalizedBaseUrl.isEmpty) return null;
    final resp = await _client
        .get(
          Uri.parse('${api.config.normalizedBaseUrl}/api/mydouyin/status'),
          headers: api.authHeaders,
        )
        .timeout(const Duration(seconds: 10));
    if (resp.statusCode != 200) {
      throw _buildException(resp);
    }
    final status = MyDouyinServerBackendStatus.fromJson(
      _decodeJsonMap(utf8.decode(resp.bodyBytes, allowMalformed: true)),
    );
    _serverBackendStatus = status;
    notifyListeners();
    return status;
  }

  /// Updates `m3u8_server`'s MyDouyin backend configuration (`POST /api/mydouyin/config`).
  Future<void> saveServerBackendConfig({
    required String mode, // auto | managed | external
    required String authMode, // web | bearer
    String upstreamUrl = '',
    String secret = '',
    String binaryPath = '',
    String proxyUrl = '',
    bool keepSecret = true,
  }) async {
    final api = _serverApi;
    if (api == null || api.config.normalizedBaseUrl.isEmpty) {
      throw const MyDouyinApiException(statusCode: 400, message: '未绑定 m3u8_server');
    }
    final resp = await _client
        .post(
          Uri.parse('${api.config.normalizedBaseUrl}/api/mydouyin/config'),
          headers: {
            'Content-Type': 'application/json; charset=utf-8',
            ...api.authHeaders,
          },
          body: jsonEncode({
            'mode': mode,
            'auth_mode': authMode,
            'upstream_url': upstreamUrl.trim(),
            'secret': secret.trim(),
            'binary_path': binaryPath.trim(),
            'proxy_url': proxyUrl.trim(),
            'keep_secret': keepSecret,
          }),
        )
        .timeout(const Duration(seconds: 12));
    if (resp.statusCode != 200) {
      throw _buildException(resp);
    }
  }

  /// Starts or verifies the MyDouyin engine hosted by `m3u8_server`.
  Future<MyDouyinServerBackendStatus> startServerBackend() async {
    final api = _serverApi;
    if (api == null || api.config.normalizedBaseUrl.isEmpty) {
      throw const MyDouyinApiException(statusCode: 400, message: '未绑定 m3u8_server');
    }
    final resp = await _client
        .post(
          Uri.parse('${api.config.normalizedBaseUrl}/api/mydouyin/start'),
          headers: api.authHeaders,
        )
        .timeout(const Duration(seconds: 18));
    final map = _tryDecodeJsonMap(utf8.decode(resp.bodyBytes, allowMalformed: true));
    if (resp.statusCode != 200) {
      if (map != null && map['status'] is Map) {
        _serverBackendStatus = MyDouyinServerBackendStatus.fromJson(
          Map<String, dynamic>.from(map['status'] as Map),
        );
        notifyListeners();
      }
      throw MyDouyinApiException(
        statusCode: resp.statusCode,
        message: (map?['error'] ?? '启动服务端 MyDouyin 失败').toString(),
      );
    }
    final st = MyDouyinServerBackendStatus.fromJson(map ?? const {});
    _serverBackendStatus = st;
    notifyListeners();
    return st;
  }

  Future<void> stopServerBackend() async {
    final api = _serverApi;
    if (api == null || api.config.normalizedBaseUrl.isEmpty) return;
    final resp = await _client
        .post(
          Uri.parse('${api.config.normalizedBaseUrl}/api/mydouyin/stop'),
          headers: api.authHeaders,
        )
        .timeout(const Duration(seconds: 10));
    if (resp.statusCode == 200) {
      _serverBackendStatus = MyDouyinServerBackendStatus.fromJson(
        _decodeJsonMap(utf8.decode(resp.bodyBytes, allowMalformed: true)),
      );
      _connected = false;
      notifyListeners();
    }
  }

  Future<void> _authenticateWebGateway() async {
    final base = _config.normalizedBaseUrl;
    final healthResp = await _client
        .get(Uri.parse('$base/healthz'))
        .timeout(const Duration(seconds: 8));

    if (healthResp.statusCode == 200) {
      final decoded = _tryDecodeJsonMap(healthResp.body);
      if (decoded != null) {
        _serverVersion = (decoded['version'] ?? '').toString();
      }
    } else if (healthResp.statusCode == 404) {
      // User may have pasted a direct Core API URL while authMode was web.
      throw const MyDouyinApiException(
        statusCode: 404,
        message: '未检测到 mydouyin-web 的 /healthz 接口，若直连 core API 请切换为 Bearer Token 模式',
      );
    } else {
      throw _buildException(healthResp);
    }

    final sessionResp = await _client
        .get(Uri.parse('$base/session'), headers: _apiHeaders())
        .timeout(const Duration(seconds: 8));

    if (sessionResp.statusCode == 200) {
      return;
    }
    if (sessionResp.statusCode == 401) {
      final password = _config.secret;
      if (password.isEmpty) {
        throw const MyDouyinApiException(
          statusCode: 401,
          code: 'login_required',
          message: '该 mydouyin-web 服务已开启口令保护，请输入访问口令',
        );
      }
      final loginResp = await _client
          .post(
            Uri.parse('$base/login'),
            headers: const {'Content-Type': 'application/json; charset=utf-8'},
            body: jsonEncode({'password': password}),
          )
          .timeout(const Duration(seconds: 10));
      if (loginResp.statusCode != 200 && loginResp.statusCode != 204) {
        throw _buildException(loginResp);
      }
      final cookie = _extractCookie(loginResp.headers['set-cookie'], 'mydouyin_web');
      if (cookie != null && cookie.isNotEmpty) {
        _sessionCookie = cookie;
      }
      return;
    }
    throw _buildException(sessionResp);
  }

  Future<void> _verifyCoreHealth() async {
    final json = await _getJson('/api/v1/health');
    if (json['ok'] != true) {
      throw const MyDouyinApiException(
        statusCode: 500,
        message: 'MyDouyin Core 健康检查返回异常',
      );
    }
    _serverVersion = (json['version'] ?? '').toString();
  }

  /// Fetches all built-in + installed plugin modes.
  Future<List<MyDouyinModeInfo>> fetchModes() async {
    final json = await _getJson('/api/v1/modes');
    final rawList = json['modes'];
    final list = <MyDouyinModeInfo>[];
    if (rawList is List) {
      for (final item in rawList) {
        if (item is Map<String, dynamic>) {
          list.add(MyDouyinModeInfo.fromJson(item));
        } else if (item is Map) {
          list.add(MyDouyinModeInfo.fromJson(Map<String, dynamic>.from(item)));
        }
      }
    }
    _modes = list;
    if (_modes.isNotEmpty && !_modes.any((m) => m.id == _selectedModeId)) {
      _selectedModeId = _modes.first.id;
    }
    notifyListeners();
    return list;
  }

  Future<List<MyDouyinChannelTab>> fetchChannels(String mode) async {
    final json = await _getJson(
      '/api/v1/modes/${Uri.encodeComponent(mode)}/channels',
      timeout: const Duration(seconds: 30),
    );
    final raw = json['channels'];
    final list = <MyDouyinChannelTab>[];
    if (raw is List) {
      for (final item in raw) {
        if (item is Map) {
          list.add(MyDouyinChannelTab.fromJson(Map<String, dynamic>.from(item)));
        }
      }
    }
    return list;
  }

  Future<MyDouyinFeedPage> fetchFeed(
    String mode, {
    String channel = '',
    String cursor = '',
    Map<String, String> filter = const {},
  }) async {
    final qp = <String, String>{};
    if (channel.isNotEmpty) qp['channel'] = channel;
    if (cursor.isNotEmpty) qp['cursor'] = cursor;
    if (filter.isNotEmpty) {
      qp['filter'] = Uri(queryParameters: filter).query;
    }
    final json = await _getJson(
      '/api/v1/modes/${Uri.encodeComponent(mode)}/feed',
      query: qp,
      photos: true,
      timeout: const Duration(seconds: 35),
    );
    return MyDouyinFeedPage.fromJson(json);
  }

  Future<MyDouyinDetail> fetchDetail(
    String mode,
    String id, {
    String siteKey = '',
    Map<String, dynamic>? extra,
    bool refresh = false,
  }) async {
    final qp = <String, String>{'id': id};
    if (siteKey.isNotEmpty) qp['siteKey'] = siteKey;
    if (extra != null && extra.isNotEmpty) qp['extra'] = jsonEncode(extra);
    if (refresh) qp['refresh'] = '1';
    final json = await _getJson(
      '/api/v1/modes/${Uri.encodeComponent(mode)}/detail',
      query: qp,
      photos: true,
      timeout: const Duration(seconds: 35),
    );
    return MyDouyinDetail.fromJson(json);
  }

  Future<List<MyDouyinSearchSection>> search(
    String query, {
    String mode = 'all',
    String cursor = '',
    Map<String, String> filter = const {},
  }) async {
    final qp = <String, String>{'q': query};
    if (mode.isNotEmpty) qp['mode'] = mode;
    if (cursor.isNotEmpty) qp['cursor'] = cursor;
    if (filter.isNotEmpty) qp['filter'] = Uri(queryParameters: filter).query;
    final json = await _getJson(
      '/api/v1/search',
      query: qp,
      photos: true,
      timeout: const Duration(seconds: 18),
    );
    final raw = json['sections'];
    final sections = <MyDouyinSearchSection>[];
    if (raw is List) {
      for (final item in raw) {
        if (item is Map) {
          sections.add(
            MyDouyinSearchSection.fromJson(Map<String, dynamic>.from(item)),
          );
        }
      }
    }
    return sections;
  }

  Future<MyDouyinPlaySession> startPlay({
    required String source,
    required String id,
    String routeId = '',
    int episodeIndex = 0,
    String episodeId = '',
    String quality = '',
    String audioTrack = '',
    Map<String, dynamic> extra = const {},
  }) async {
    final body = <String, dynamic>{
      'source': source,
      'id': id,
      'routeId': routeId,
      'episodeIndex': episodeIndex,
      'episodeId': episodeId,
      'quality': quality,
      if (audioTrack.isNotEmpty) 'audioTrack': audioTrack,
      'extra': extra,
    };
    final json = await _postJson(
      '/api/v1/play',
      body: body,
      photos: true,
      timeout: const Duration(seconds: 25),
    );
    return MyDouyinPlaySession.fromJson(json);
  }

  Future<void> closePlay(String sessionId) async {
    if (sessionId.isEmpty) return;
    try {
      await _delete('/api/v1/play/${Uri.encodeComponent(sessionId)}');
    } catch (_) {}
  }

  Future<void> reportProgress({
    required String sessionId,
    required String source,
    required String id,
    int episodeIndex = 0,
    String episodeId = '',
    int ref = 0,
    required int positionSec,
    required int durationSec,
    bool finished = false,
    MyDouyinMediaCard? card,
  }) async {
    final body = <String, dynamic>{
      'sessionId': sessionId,
      'source': source,
      'id': id,
      'episodeIndex': episodeIndex,
      if (episodeId.isNotEmpty) 'episodeId': episodeId,
      'ref': ref,
      'positionSec': positionSec,
      'durationSec': durationSec,
      'finished': finished,
      if (card != null) 'card': card.toJson(),
    };
    try {
      await _postJson('/api/v1/play/progress', body: body);
    } catch (_) {}
  }

  Future<void> interact({
    required String source,
    required String id,
    String authorId = '',
    required String action,
    required bool on,
  }) async {
    await _postJson(
      '/api/v1/play/interact',
      body: {
        'source': source,
        'id': id,
        'authorId': authorId,
        'action': action,
        'on': on,
      },
    );
  }

  Future<List<MyDouyinDanmakuItem>> fetchDanmaku({
    String? endpoint,
    String? source,
    String? id,
    int ep = 0,
    int seg = 0,
  }) async {
    Map<String, dynamic> json;
    if (endpoint != null && endpoint.trim().isNotEmpty) {
      json = await _withLocalRetry(() async {
        final url = resolveMediaUrl(endpoint);
        final resp = await _client
            .get(Uri.parse(url), headers: _apiHeaders())
            .timeout(const Duration(seconds: 15));
        if (resp.statusCode != 200) {
          throw _buildException(resp);
        }
        return _decodeJsonMap(resp.body);
      });
    } else if (source != null && id != null) {
      json = await _getJson(
        '/api/v1/danmaku',
        query: {
          'source': source,
          'id': id,
          'ep': ep.toString(),
          'seg': seg.toString(),
        },
      );
    } else {
      return const [];
    }

    final raw = json['items'];
    if (raw is! List) return const [];
    final items = <MyDouyinDanmakuItem>[];
    for (final e in raw) {
      if (e is Map) {
        items.add(MyDouyinDanmakuItem.fromJson(Map<String, dynamic>.from(e)));
      }
    }
    return items;
  }

  Future<List<MyDouyinSubtitleCue>> fetchSubtitleCues(String rawUrl) async {
    final url = resolveMediaUrl(rawUrl);
    if (url.isEmpty) return const [];
    final text = await _withLocalRetry(() async {
      final resp = await _client
          .get(Uri.parse(url), headers: mediaHeaders)
          .timeout(const Duration(seconds: 15));
      if (resp.statusCode != 200) {
        throw _buildException(resp);
      }
      return utf8.decode(resp.bodyBytes, allowMalformed: true);
    });
    return parseMyDouyinSubtitles(text);
  }

  Future<List<MyDouyinMediaCard>> fetchBookmarks() async {
    final dynamic decoded = await _getAny('/api/v1/hub/bookmarks');
    if (decoded is! List) return const [];
    return decoded
        .whereType<Map>()
        .map((e) => MyDouyinMediaCard.fromJson(Map<String, dynamic>.from(e)))
        .toList();
  }

  Future<void> saveBookmark(MyDouyinMediaCard card) async {
    await _putJson('/api/v1/hub/bookmarks', body: card.toJson());
  }

  Future<void> removeBookmark(String source, String id) async {
    await _delete(
      '/api/v1/hub/bookmarks',
      query: {'source': source, 'id': id},
    );
  }

  Future<List<MyDouyinMediaCard>> fetchHistory({
    String mode = '',
    int limit = 200,
    bool remote = true,
  }) async {
    final qp = <String, String>{
      'limit': limit.toString(),
      'remote': remote ? 'true' : 'false',
    };
    if (mode.isNotEmpty) qp['mode'] = mode;
    final json = await _getJson('/api/v1/hub/history', query: qp);
    final raw = json['items'];
    if (raw is! List) return const [];
    return raw
        .whereType<Map>()
        .map((e) => MyDouyinMediaCard.fromJson(Map<String, dynamic>.from(e)))
        .toList();
  }

  Future<void> deleteHistory({String source = '', String id = ''}) async {
    final qp = <String, String>{};
    if (source.isNotEmpty) qp['source'] = source;
    if (id.isNotEmpty) qp['id'] = id;
    await _delete('/api/v1/hub/history', query: qp);
  }

  Future<Map<String, MyDouyinAuthState>> fetchAuthStatus() async {
    final json = await _getJson('/api/v1/auth/status');
    final rawModes = json['modes'];
    final map = <String, MyDouyinAuthState>{};
    if (rawModes is Map) {
      rawModes.forEach((k, v) {
        if (v is Map) {
          map[k.toString()] =
              MyDouyinAuthState.fromJson(Map<String, dynamic>.from(v));
        }
      });
    }
    _authStates = map;
    notifyListeners();
    return map;
  }

  Future<MyDouyinQRStart> startQrLogin(String mode, {String site = ''}) async {
    final body = site.isNotEmpty ? {'site': site} : <String, dynamic>{};
    final json = await _postJson(
      '/api/v1/auth/${Uri.encodeComponent(mode)}/qr/start',
      body: body,
    );
    return MyDouyinQRStart.fromJson(json);
  }

  Future<MyDouyinQRPoll> pollQrLogin(String mode, String sessionId) async {
    final json = await _getJson(
      '/api/v1/auth/${Uri.encodeComponent(mode)}/qr/poll',
      query: {'sessionId': sessionId},
    );
    return MyDouyinQRPoll.fromJson(json);
  }

  /// Renders a QR payload via `mydouyin-web`'s built-in `POST /qr` PNG endpoint.
  /// Returns `null` when connected directly to Core API without web gateway.
  Future<Uint8List?> fetchQrImagePng(String payload) async {
    if (_config.authMode == MyDouyinAuthMode.bearer || payload.trim().isEmpty) {
      return null;
    }
    try {
      final resp = await _client
          .post(
            Uri.parse('${_config.normalizedBaseUrl}/qr'),
            headers: {
              'Content-Type': 'text/plain; charset=utf-8',
              ...mediaHeaders,
            },
            body: payload,
          )
          .timeout(const Duration(seconds: 8));
      if (resp.statusCode == 200 && resp.bodyBytes.isNotEmpty) {
        return resp.bodyBytes;
      }
    } catch (_) {}
    return null;
  }

  Future<MyDouyinAuthState> importAuthCookies(String mode, String rawCookies) async {
    final state = await _withLocalRetry(() async {
      final uri = _buildUri('/api/v1/auth/${Uri.encodeComponent(mode)}/import');
      final resp = await _client
          .post(
            uri,
            headers: {
              'Content-Type': 'text/plain; charset=utf-8',
              'Accept': 'application/json',
              ...mediaHeaders,
            },
            body: rawCookies,
          )
          .timeout(const Duration(seconds: 15));
      if (resp.statusCode != 200) {
        throw _buildException(resp);
      }
      return MyDouyinAuthState.fromJson(_decodeJsonMap(resp.body));
    });
    await fetchAuthStatus();
    await fetchModes();
    return state;
  }

  Future<void> logoutMode(String mode) async {
    await _postJson('/api/v1/auth/${Uri.encodeComponent(mode)}/logout');
    await fetchAuthStatus();
    await fetchModes();
  }

  Future<MyDouyinReadChapter> fetchChapter(
    String mode,
    String bookId, {
    String itemId = '',
    bool refresh = false,
  }) async {
    final qp = <String, String>{'book': bookId};
    if (itemId.isNotEmpty) qp['item'] = itemId;
    if (refresh) qp['refresh'] = '1';
    final json = await _getJson(
      '/api/v1/modes/${Uri.encodeComponent(mode)}/chapter',
      query: qp,
    );
    return MyDouyinReadChapter.fromJson(json);
  }

  Future<void> saveReadProgress(
    String mode, {
    required String bookId,
    required String itemId,
    int paragraph = 0,
  }) async {
    try {
      await _postJson(
        '/api/v1/modes/${Uri.encodeComponent(mode)}/progress',
        body: {
          'bookId': bookId,
          'itemId': itemId,
          'paragraph': paragraph,
        },
      );
    } catch (_) {}
  }

  Future<({List<MyDouyinMarketPlugin> plugins, String warning})> fetchPluginMarket({
    bool refresh = false,
  }) async {
    final json = await _getJson(
      '/api/v1/plugins/market',
      query: refresh ? {'refresh': '1'} : const {},
      timeout: const Duration(seconds: 45),
    );
    final raw = json['plugins'];
    final plugins = <MyDouyinMarketPlugin>[];
    if (raw is List) {
      for (final item in raw) {
        if (item is Map) {
          plugins.add(
            MyDouyinMarketPlugin.fromJson(Map<String, dynamic>.from(item)),
          );
        }
      }
    }
    return (
      plugins: plugins,
      warning: (json['warning'] ?? '').toString(),
    );
  }

  Future<void> installMarketPlugin(String id) async {
    await _postJson(
      '/api/v1/plugins/market/${Uri.encodeComponent(id)}/install',
      timeout: const Duration(seconds: 45),
    );
    await fetchModes();
  }

  Future<void> removePlugin(String id) async {
    await _delete('/api/v1/plugins/${Uri.encodeComponent(id)}');
    await fetchModes();
  }

  // ---- Comments ----

  Future<MyDouyinCommentPage> fetchComments(
    String mode,
    String id, {
    String cursor = '',
    String replyId = '',
  }) async {
    final qp = <String, String>{'id': id};
    if (cursor.isNotEmpty) qp['cursor'] = cursor;
    if (replyId.isNotEmpty) qp['replyId'] = replyId;
    final json = await _getJson(
      '/api/v1/modes/${Uri.encodeComponent(mode)}/comments',
      query: qp,
    );
    return MyDouyinCommentPage.fromJson(json);
  }

  Future<void> postComment(
    String mode, {
    required String id,
    required String text,
    String replyId = '',
  }) async {
    await _postJson(
      '/api/v1/modes/${Uri.encodeComponent(mode)}/comments',
      body: {
        'id': id,
        'text': text,
        if (replyId.isNotEmpty) 'replyId': replyId,
      },
    );
  }

  Future<void> likeComment(
    String mode, {
    required String id,
    required String commentId,
    required bool like,
  }) async {
    await _postJson(
      '/api/v1/modes/${Uri.encodeComponent(mode)}/comments/like',
      body: {'id': id, 'commentId': commentId, 'like': like},
    );
  }

  Future<List<String>> translateComments(String mode, List<String> texts) async {
    final json = await _postJson(
      '/api/v1/modes/${Uri.encodeComponent(mode)}/comments/translate',
      body: {'texts': texts},
    );
    final raw = json['texts'];
    if (raw is! List) return const [];
    return raw.map((e) => e.toString()).toList();
  }

  // ---- Live chat & follow ----

  Future<MyDouyinDanmakuItem> sendLiveComment({
    required String source,
    required String id,
    required String text,
  }) async {
    final json = await _postJson(
      '/api/v1/live/comment',
      body: {'source': source, 'id': id, 'text': text},
      timeout: const Duration(seconds: 30),
    );
    final rawItem = json['item'];
    if (rawItem is Map) {
      return MyDouyinDanmakuItem.fromJson(Map<String, dynamic>.from(rawItem));
    }
    return MyDouyinDanmakuItem(timeSec: 0, text: text);
  }

  Future<void> toggleLiveFollow({
    required String source,
    required String id,
    required bool follow,
  }) async {
    await _postJson(
      '/api/v1/live/follows',
      body: {'source': source, 'id': id, 'on': follow},
    );
  }

  // ---- Skip intro/outro ----

  Future<void> setSkipRule(
    String mode, {
    required String id,
    required int introSec,
    required int outroSec,
  }) async {
    await _postJson(
      '/api/v1/modes/${Uri.encodeComponent(mode)}/skip',
      body: {'id': id, 'introSec': introSec, 'outroSec': outroSec},
    );
  }

  // ---- Search suggest & recent ----

  Future<MyDouyinSearchSuggest> fetchSearchSuggest({
    String mode = '',
    String query = '',
  }) async {
    final qp = <String, String>{};
    if (mode.isNotEmpty) qp['mode'] = mode;
    if (query.isNotEmpty) qp['q'] = query;
    final json = await _getJson('/api/v1/search/suggest', query: qp);
    return MyDouyinSearchSuggest.fromJson(json);
  }

  Future<void> forgetRecentSearch({String query = ''}) async {
    final qp = query.isNotEmpty ? {'q': query} : const <String, String>{};
    await _delete('/api/v1/search/recent', query: qp);
  }

  // ---- Offline Downloads ----

  Future<List<MyDouyinDownloadItem>> fetchDownloads() async {
    final json = await _getJson('/api/v1/downloads');
    final raw = json['items'];
    if (raw is! List) return const [];
    return raw
        .whereType<Map>()
        .map((e) => MyDouyinDownloadItem.fromJson(Map<String, dynamic>.from(e)))
        .toList();
  }

  Future<void> addDownload({
    required MyDouyinMediaCard card,
    String routeId = '',
    int episodeIndex = 0,
    String episodeId = '',
    String quality = '',
  }) async {
    await _postJson(
      '/api/v1/downloads',
      body: {
        'source': card.source,
        'id': card.id,
        'title': card.title,
        'subtitle': card.subtitle,
        'author': card.author,
        'cover': card.cover,
        'aspect': card.aspect,
        'routeId': routeId,
        'episodeIndex': episodeIndex,
        'episodeId': episodeId,
        'quality': quality,
      },
    );
  }

  Future<void> cancelDownload(String jobId) async {
    await _postJson('/api/v1/downloads/${Uri.encodeComponent(jobId)}/cancel');
  }

  Future<void> retryDownload(String jobId) async {
    await _postJson('/api/v1/downloads/${Uri.encodeComponent(jobId)}/retry');
  }

  Future<void> deleteDownload(String jobId) async {
    await _delete('/api/v1/downloads/${Uri.encodeComponent(jobId)}');
  }

  // ---- Douyin DMs ----

  Future<List<MyDouyinDMConversation>> fetchDmInbox() async {
    final json = await _getJson('/api/v1/douyin/dms');
    final raw = json['conversations'];
    if (raw is! List) return const [];
    return raw
        .whereType<Map>()
        .map((e) => MyDouyinDMConversation.fromJson(Map<String, dynamic>.from(e)))
        .toList();
  }

  Future<MyDouyinDMThread> fetchDmThread(String conversationId) async {
    final json = await _getJson(
      '/api/v1/douyin/dms/${Uri.encodeComponent(conversationId)}',
    );
    return MyDouyinDMThread.fromJson(json);
  }

  Future<void> sendDm(String conversationId, String text) async {
    await _postJson(
      '/api/v1/douyin/dms/${Uri.encodeComponent(conversationId)}',
      body: {'text': text},
    );
  }

  // ---- Multi-account switching ----

  Future<List<MyDouyinSavedAccount>> fetchSavedAccounts(String mode) async {
    final json = await _getJson(
      '/api/v1/auth/${Uri.encodeComponent(mode)}/accounts',
    );
    final raw = json['accounts'];
    if (raw is! List) return const [];
    return raw
        .whereType<Map>()
        .map((e) => MyDouyinSavedAccount.fromJson(Map<String, dynamic>.from(e)))
        .toList();
  }

  Future<void> switchAccount(String mode, String accountId) async {
    await _postJson(
      '/api/v1/auth/${Uri.encodeComponent(mode)}/accounts/${Uri.encodeComponent(accountId)}/switch',
    );
    await fetchAuthStatus();
    await fetchModes();
  }

  Future<void> removeSavedAccount(String mode, String accountId) async {
    await _delete(
      '/api/v1/auth/${Uri.encodeComponent(mode)}/accounts/${Uri.encodeComponent(accountId)}',
    );
    await fetchAuthStatus();
    await fetchModes();
  }

  // ---- TVBox Sources & Disk ----

  Future<MyDouyinTVSourcesBundle> fetchTvSources() async {
    final json = await _getJson('/api/v1/tvbox/sources');
    return MyDouyinTVSourcesBundle.fromJson(json);
  }

  Future<void> addTvSource({
    required String kind, // sub | disk | live | tmdb
    required String name,
    required String url,
    String type = '',
    String username = '',
    String password = '',
    String token = '',
  }) async {
    await _postJson(
      '/api/v1/tvbox/sources',
      body: {
        'kind': kind,
        'name': name,
        'url': url,
        'type': type,
        'username': username,
        'password': password,
        'token': token,
      },
    );
  }

  Future<void> removeTvSource(String id, String kind) async {
    await _delete(
      '/api/v1/tvbox/sources/${Uri.encodeComponent(id)}',
      query: {'kind': kind},
    );
  }

  Future<void> activateTvSource(String id) async {
    await _postJson(
      '/api/v1/tvbox/sources/${Uri.encodeComponent(id)}/activate',
    );
  }

  Future<List<MyDouyinDiskEntry>> fetchDiskList(
    String sourceId, {
    String path = '/',
  }) async {
    final json = await _getJson(
      '/api/v1/tvbox/disk/list',
      query: {'sourceId': sourceId, 'path': path},
    );
    final raw = json['entries'];
    if (raw is! List) return const [];
    return raw
        .whereType<Map>()
        .map((e) => MyDouyinDiskEntry.fromJson(Map<String, dynamic>.from(e)))
        .toList();
  }

  // ---- Comic Reader ----

  Future<MyDouyinComicChapter> fetchComicChapter(
    String mode,
    String bookId, {
    String chapterId = '',
  }) async {
    final qp = <String, String>{'book': bookId};
    if (chapterId.isNotEmpty) qp['chapter'] = chapterId;
    final json = await _getJson(
      '/api/v1/modes/${Uri.encodeComponent(mode)}/comic/chapter',
      query: qp,
    );
    return MyDouyinComicChapter.fromJson(json);
  }

  Future<void> saveComicProgress(
    String mode, {
    required String bookId,
    required String chapterId,
    int pageIndex = 0,
    int totalPages = 0,
  }) async {
    try {
      await _postJson(
        '/api/v1/modes/${Uri.encodeComponent(mode)}/comic/progress',
        body: {
          'bookId': bookId,
          'chapterId': chapterId,
          'pageIndex': pageIndex,
          'totalPages': totalPages,
        },
      );
    } catch (_) {}
  }

  // ---- Desktop Local mydouyin-web Process Launcher ----

  Future<void> setLocalBinaryPath(String path) async {
    _localBinaryPath = path.trim();
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_prefLocalBin, _localBinaryPath);
    } catch (_) {}
  }

  /// Fetches raw text from a MyDouyin same-origin URL (e.g. HLS playlist probe).
  Future<String> fetchText(
    String rawUrl, {
    Duration timeout = const Duration(seconds: 8),
  }) async {
    final url = resolveMediaUrl(rawUrl);
    if (url.isEmpty) return '';
    return _withLocalRetry(() async {
      final resp = await _client
          .get(Uri.parse(url), headers: mediaHeaders)
          .timeout(timeout);
      if (resp.statusCode != 200) {
        throw _buildException(resp);
      }
      return utf8.decode(resp.bodyBytes, allowMalformed: true);
    });
  }

  /// Launches a user-supplied `mydouyin-web` binary locally on Desktop
  /// (macOS / Windows / Linux) listening on loopback `127.0.0.1:<port>`.
  Future<bool> startLocalWebProcess({
    String binaryPath = '',
    int port = 8080,
    String password = '',
    String dataDir = '',
    bool reuseIfHealthy = true,
  }) async {
    if (!canManageLocalProcess) {
      _localProcessStatus = '当前平台不支持本地启动子进程，请连接局域网/服务端 MyDouyin';
      notifyListeners();
      return false;
    }
    final baseUrl = 'http://127.0.0.1:$port';
    if (reuseIfHealthy && await _probeHealthz(baseUrl)) {
      _localProcessRunning = true;
      _localProcessStatus = '已复用运行中的 127.0.0.1:$port';
      notifyListeners();
      return await connect(
        MyDouyinServerConfig(
          baseUrl: baseUrl,
          authMode: MyDouyinAuthMode.web,
          secret: password,
        ),
      );
    }
    if (usesNativeLocalChannel) {
      try {
        String effectiveDataDir = dataDir.trim();
        if (effectiveDataDir.isEmpty) {
          try {
            final supportDir = await getApplicationSupportDirectory();
            effectiveDataDir =
                '${supportDir.path}${Platform.pathSeparator}mydouyin_data';
          } catch (_) {}
        }
        final res = await _androidLocalChannel.invokeMapMethod<String, dynamic>(
          'start',
          {
            'port': port,
            'password': password,
            'dataDir': effectiveDataDir,
          },
        );
        final path = (res?['path'] ?? '').toString();
        if (path.isNotEmpty) _localBinaryPath = path;
        _localProcessRunning = res?['started'] == true;
        _localProcessStatus = '已在 127.0.0.1:$port 启动本机引擎';
        notifyListeners();
        bool connected = false;
        for (var i = 0; i < 15; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 400));
          connected = await connect(
            MyDouyinServerConfig(
              baseUrl: baseUrl,
              authMode: MyDouyinAuthMode.web,
              secret: password,
            ),
          );
          if (connected) break;
        }
        return connected;
      } catch (e) {
        _localProcessRunning = false;
        _localProcessStatus = '启动本机引擎失败：$e';
        notifyListeners();
        return false;
      }
    }
    final trimmed = binaryPath.trim();
    if (trimmed.isEmpty || !File(trimmed).existsSync()) {
      _localProcessStatus = '未找到可执行文件：$trimmed';
      notifyListeners();
      return false;
    }
    await stopLocalWebProcess();
    await setLocalBinaryPath(trimmed);
    try {
      String effectiveDataDir = dataDir.trim();
      if (effectiveDataDir.isEmpty) {
        try {
          final supportDir = await getApplicationSupportDirectory();
          effectiveDataDir =
              '${supportDir.path}${Platform.pathSeparator}mydouyin_data';
        } catch (_) {
          effectiveDataDir =
              '${Directory.systemTemp.path}${Platform.pathSeparator}mydouyin_data';
        }
      }
      await Directory(effectiveDataDir).create(recursive: true);
      try {
        final logFile =
            File('$effectiveDataDir${Platform.pathSeparator}mydouyin-web.log');
        if (logFile.existsSync() && logFile.lengthSync() > 1024 * 1024) {
          logFile.writeAsStringSync('');
        }
        _localLogSink = logFile.openWrite(mode: FileMode.append);
      } catch (_) {
        _localLogSink = null;
      }
      final env = <String, String>{
        'MYDOUYIN_WEB_ADDR': '127.0.0.1:$port',
        if (password.isNotEmpty) 'MYDOUYIN_WEB_PASSWORD': password,
        'MYDOUYIN_DATA_DIR': effectiveDataDir,
      };
      final proc = await Process.start(
        trimmed,
        const [],
        environment: env,
        includeParentEnvironment: true,
      );
      _localProcess = proc;
      _localProcessRunning = true;
      _localLogTail.clear();
      _appendLocalLog('Started $trimmed on 127.0.0.1:$port (PID ${proc.pid})');
      _localProcessStatus = '已在 127.0.0.1:$port 启动 (PID ${proc.pid})';
      notifyListeners();
      proc.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen(_appendLocalLog, onError: (_) {});
      proc.stderr
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen(_appendLocalLog, onError: (_) {});
      unawaited(
        proc.exitCode.then((code) async {
          _appendLocalLog('Process exited with code $code');
          if (_localProcess == proc) {
            _localProcess = null;
            _localProcessRunning = false;
            final lastLine = _localLogTail.length >= 2
                ? _localLogTail[_localLogTail.length - 2]
                : '';
            _localProcessStatus = lastLine.isNotEmpty
                ? '进程已退出 (code $code)：$lastLine'
                : '进程已退出 (code $code)';
            final sink = _localLogSink;
            _localLogSink = null;
            try {
              await sink?.flush();
              await sink?.close();
            } catch (_) {}
            notifyListeners();
          }
        }),
      );
      bool connected = false;
      for (var i = 0; i < 12; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 400));
        if (!_localProcessRunning) break;
        connected = await connect(
          MyDouyinServerConfig(
            baseUrl: baseUrl,
            authMode: MyDouyinAuthMode.web,
            secret: password,
          ),
        );
        if (connected) break;
      }
      return connected;
    } catch (e) {
      _localProcessRunning = false;
      _localProcessStatus = '启动失败：$e';
      final sink = _localLogSink;
      _localLogSink = null;
      try {
        await sink?.close();
      } catch (_) {}
      notifyListeners();
      return false;
    }
  }

  Future<void> stopLocalWebProcess() async {
    if (usesNativeLocalChannel) {
      try {
        await _androidLocalChannel.invokeMethod('stop');
      } catch (_) {}
      _localProcessRunning = false;
      _localProcessStatus = '已停止';
      notifyListeners();
      return;
    }
    final proc = _localProcess;
    _localProcess = null;
    if (proc != null) {
      try {
        proc.kill();
      } catch (_) {}
    }
    final sink = _localLogSink;
    _localLogSink = null;
    try {
      await sink?.flush();
      await sink?.close();
    } catch (_) {}
    _localProcessRunning = false;
    _localProcessStatus = '已停止';
    notifyListeners();
  }

  // ---- Real-time Core Events WebSocket ----

  Future<void> _connectEventsWebSocket() async {
    if (_eventsDisposed || !_connected || !_config.isConfigured) return;
    _eventsReconnectTimer?.cancel();
    final old = _eventsWs;
    _eventsWs = null;
    if (old != null) {
      try {
        await old.close();
      } catch (_) {}
    }
    try {
      final url = resolveMediaUrl('/api/v1/events', forWebSocket: true);
      final ws = await WebSocket.connect(url, headers: mediaHeaders)
          .timeout(const Duration(seconds: 10));
      if (_eventsDisposed || !_connected) {
        await ws.close();
        return;
      }
      _eventsWs = ws;
      notifyListeners();
      ws.listen(
        (dynamic raw) {
          final map = _tryDecodeJsonMap(raw.toString());
          if (map == null) return;
          final ev = MyDouyinCoreEvent.fromJson(map);
          if (ev.type.isEmpty) return;
          _eventsController.add(ev);
          if (ev.type == 'auth.updated') {
            unawaited(fetchAuthStatus().catchError((_) => const <String, MyDouyinAuthState>{}));
            unawaited(fetchModes().catchError((_) => const <MyDouyinModeInfo>[]));
          } else if (ev.type == 'webdav.synced' || ev.type == 'plugin.settings_updated') {
            notifyListeners();
          }
        },
        onError: (_) => _scheduleEventsReconnect(),
        onDone: () {
          if (_eventsWs == ws) {
            _eventsWs = null;
            notifyListeners();
          }
          _scheduleEventsReconnect();
        },
      );
    } catch (_) {
      _scheduleEventsReconnect();
    }
  }

  void _scheduleEventsReconnect() {
    if (_eventsDisposed || !_connected) return;
    _eventsReconnectTimer?.cancel();
    _eventsReconnectTimer = Timer(
      const Duration(seconds: 6),
      () => unawaited(_connectEventsWebSocket()),
    );
  }

  void _stopEventsWebSocket() {
    _eventsDisposed = true;
    _eventsReconnectTimer?.cancel();
    _eventsReconnectTimer = null;
    final ws = _eventsWs;
    _eventsWs = null;
    if (ws != null) {
      try {
        unawaited(ws.close());
      } catch (_) {}
    }
  }

  // ---- Collect Folders ----

  Future<List<MyDouyinCollectFolder>> fetchCollectFolders(
    String mode,
    String id,
  ) async {
    final json = await _getJson(
      '/api/v1/modes/${Uri.encodeComponent(mode)}/folders',
      query: {'id': id},
    );
    final raw = json['folders'];
    if (raw is! List) return const [];
    return raw
        .whereType<Map>()
        .map((e) => MyDouyinCollectFolder.fromJson(Map<String, dynamic>.from(e)))
        .toList();
  }

  Future<MyDouyinCollectFolder> createCollectFolder(
    String mode, {
    required String title,
    bool isPrivate = false,
    String itemId = '',
  }) async {
    final json = await _postJson(
      '/api/v1/modes/${Uri.encodeComponent(mode)}/folders',
      body: {
        'title': title,
        'private': isPrivate,
        if (itemId.isNotEmpty) 'id': itemId,
      },
    );
    return MyDouyinCollectFolder.fromJson(json);
  }

  // ---- Douyin Share to Friend ----

  Future<List<MyDouyinShareFriend>> fetchShareFriends() async {
    final json = await _getJson('/api/v1/douyin/share/friends');
    final raw = json['friends'];
    if (raw is! List) return const [];
    return raw
        .whereType<Map>()
        .map((e) => MyDouyinShareFriend.fromJson(Map<String, dynamic>.from(e)))
        .toList();
  }

  Future<String> shareVideoToFriend({
    required String videoId,
    required MyDouyinShareFriend target,
    String note = '',
  }) async {
    final json = await _postJson(
      '/api/v1/douyin/share',
      body: {
        'videoId': videoId,
        'targetId': target.id,
        'name': target.displayName,
        'avatar': target.avatar,
        'group': target.group,
        if (note.isNotEmpty) 'note': note,
      },
    );
    return (json['message'] ?? (json['ok'] == true ? '已分享' : '分享状态未知')).toString();
  }

  // ---- Core Settings ----

  Future<MyDouyinCoreSettings> fetchCoreSettings() async {
    final json = await _getJson('/api/v1/settings');
    return MyDouyinCoreSettings.fromJson(json);
  }

  Future<MyDouyinCoreSettings> updateCoreSettings(
    Map<String, dynamic> patch,
  ) async {
    final json = await _putJson('/api/v1/settings', body: patch);
    await fetchModes();
    return MyDouyinCoreSettings.fromJson(json);
  }

  // ---- WebDAV Sync ----

  Future<MyDouyinWebDAVView> fetchWebDAV() async {
    final json = await _getJson('/api/v1/webdav');
    return MyDouyinWebDAVView.fromJson(json);
  }

  Future<MyDouyinWebDAVView> updateWebDAV(Map<String, dynamic> patch) async {
    final json = await _putJson('/api/v1/webdav', body: patch);
    return MyDouyinWebDAVView.fromJson(json);
  }

  Future<void> testWebDAV() async {
    await _postJson('/api/v1/webdav/test');
  }

  Future<MyDouyinWebDAVView> syncWebDAVNow() async {
    final json = await _postJson(
      '/api/v1/webdav/sync',
      timeout: const Duration(seconds: 45),
    );
    return MyDouyinWebDAVView.fromJson(json);
  }

  // ---- Dynamic Plugin Settings ----

  Future<MyDouyinPluginSettings> fetchPluginSettings(String mode) async {
    final json = await _getJson(
      '/api/v1/modes/${Uri.encodeComponent(mode)}/settings',
    );
    return MyDouyinPluginSettings.fromJson(json);
  }

  Future<({String message, bool reload, MyDouyinPluginSettings? schema})>
      runPluginSettingAction(
    String mode, {
    required String actionId,
    Map<String, String> payload = const {},
  }) async {
    final json = await _postJson(
      '/api/v1/modes/${Uri.encodeComponent(mode)}/settings/action',
      body: {
        'actionId': actionId,
        if (payload.isNotEmpty) 'payload': payload,
      },
      timeout: const Duration(seconds: 30),
    );
    final rawSchema = json['schema'];
    return (
      message: (json['message'] ?? '').toString(),
      reload: json['reload'] == true,
      schema: rawSchema is Map
          ? MyDouyinPluginSettings.fromJson(Map<String, dynamic>.from(rawSchema))
          : null,
    );
  }

  // ---- Internal HTTP helpers ----

  Uri _buildUri(String path, [Map<String, String> query = const {}]) {
    final base = _config.normalizedBaseUrl;
    final uri = Uri.parse('$base$path');
    if (query.isEmpty) return uri;
    return uri.replace(queryParameters: query);
  }

  Future<dynamic> _getAny(
    String path, {
    Map<String, String> query = const {},
    bool photos = false,
    Duration timeout = const Duration(seconds: 15),
  }) async {
    return _withLocalRetry(() async {
      final resp = await _client
          .get(
            _buildUri(path, query),
            headers: _apiHeaders(photos: photos),
          )
          .timeout(timeout);
      if (resp.statusCode != 200) {
        throw _buildException(resp);
      }
      return jsonDecode(utf8.decode(resp.bodyBytes, allowMalformed: true));
    });
  }

  Future<Map<String, dynamic>> _getJson(
    String path, {
    Map<String, String> query = const {},
    bool photos = false,
    Duration timeout = const Duration(seconds: 15),
  }) async {
    final decoded = await _getAny(
      path,
      query: query,
      photos: photos,
      timeout: timeout,
    );
    if (decoded is Map<String, dynamic>) return decoded;
    if (decoded is Map) return Map<String, dynamic>.from(decoded);
    return const {};
  }

  Future<Map<String, dynamic>> _postJson(
    String path, {
    Map<String, dynamic> body = const {},
    bool photos = false,
    Duration timeout = const Duration(seconds: 15),
  }) async {
    return _withLocalRetry(() async {
      final resp = await _client
          .post(
            _buildUri(path),
            headers: _apiHeaders(jsonBody: true, photos: photos),
            body: jsonEncode(body),
          )
          .timeout(timeout);
      if (resp.statusCode != 200 && resp.statusCode != 204) {
        throw _buildException(resp);
      }
      if (resp.bodyBytes.isEmpty) return const {};
      return _decodeJsonMap(utf8.decode(resp.bodyBytes, allowMalformed: true));
    });
  }

  Future<Map<String, dynamic>> _putJson(
    String path, {
    Map<String, dynamic> body = const {},
    Duration timeout = const Duration(seconds: 15),
  }) async {
    return _withLocalRetry(() async {
      final resp = await _client
          .put(
            _buildUri(path),
            headers: _apiHeaders(jsonBody: true),
            body: jsonEncode(body),
          )
          .timeout(timeout);
      if (resp.statusCode != 200 && resp.statusCode != 204) {
        throw _buildException(resp);
      }
      if (resp.bodyBytes.isEmpty) return const {};
      return _decodeJsonMap(utf8.decode(resp.bodyBytes, allowMalformed: true));
    });
  }

  Future<void> _delete(
    String path, {
    Map<String, String> query = const {},
    Duration timeout = const Duration(seconds: 15),
  }) async {
    await _withLocalRetry(() async {
      final resp = await _client
          .delete(
            _buildUri(path, query),
            headers: _apiHeaders(),
          )
          .timeout(timeout);
      if (resp.statusCode != 200 && resp.statusCode != 204) {
        throw _buildException(resp);
      }
    });
  }

  MyDouyinApiException _buildException(http.Response resp) {
    final text = utf8.decode(resp.bodyBytes, allowMalformed: true).trim();
    final map = _tryDecodeJsonMap(text);
    if (map != null && map['error'] is Map) {
      final err = map['error'] as Map;
      return MyDouyinApiException(
        statusCode: resp.statusCode,
        code: (err['code'] ?? '').toString(),
        message: (err['message'] ?? '').toString(),
      );
    }
    return MyDouyinApiException(
      statusCode: resp.statusCode,
      message: text.isNotEmpty && text.length < 200
          ? text
          : 'HTTP ${resp.statusCode}',
    );
  }

  static Map<String, dynamic> _decodeJsonMap(String raw) {
    final map = _tryDecodeJsonMap(raw);
    return map ?? const {};
  }

  static Map<String, dynamic>? _tryDecodeJsonMap(String raw) {
    if (raw.trim().isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) return decoded;
      if (decoded is Map) return Map<String, dynamic>.from(decoded);
    } catch (_) {}
    return null;
  }

  static String? _extractCookie(String? setCookieHeader, String name) {
    if (setCookieHeader == null || setCookieHeader.isEmpty) return null;
    final prefix = '$name=';
    final idx = setCookieHeader.indexOf(prefix);
    if (idx < 0) return null;
    final rest = setCookieHeader.substring(idx);
    final semi = rest.indexOf(';');
    return semi >= 0 ? rest.substring(0, semi).trim() : rest.trim();
  }
}
