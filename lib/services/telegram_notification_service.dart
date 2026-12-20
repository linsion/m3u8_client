import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/models.dart';
import 'api_client.dart';

/// Cross-platform Telegram real-time notification service (macOS, iOS/iPadOS,
/// Android, Android TV, Apple TV, Windows, Linux).
///
/// Connects to `/api/telegram/notification-stream` via SSE and strictly filters
/// out muted chats (`event.notificationMuted`, `chat.muted`, local mute) and
/// silent messages (`message.silent == true`).
class TelegramNotificationService extends ChangeNotifier {
  static const MethodChannel _channel = MethodChannel(
    'com.linsion.m3u8_client/notifications',
  );
  static const String _prefSystemNotifyEnabledKey =
      'm3u8_tg_system_notifications_v1';
  static const String _prefInAppNotifyEnabledKey =
      'm3u8_tg_inapp_notifications_v1';
  static const String _prefNotifySoundEnabledKey =
      'm3u8_tg_notify_sound_v1';
  static const String _prefMutedPeersKey = 'm3u8_tg_muted_peers_v1';
  static const String _prefUnmutedPeersKey = 'm3u8_tg_unmuted_peers_v1';
  static const String _prefServerMutedPeersKey =
      'm3u8_tg_server_muted_peers_v1';

  static final RegExp _validPeerRegex = RegExp(
    r'^:?(user|chat|channel):[1-9]\d*$',
  );
  static final RegExp _rawPeerTitleRegex = RegExp(
    r'^:?(user|chat|channel):\d+$',
    caseSensitive: false,
  );

  final ApiClient Function() _apiProvider;
  final bool Function(String accountId, String peer) _isReadingPeer;
  final String Function(String accountId, String peer) _resolveChatTitle;
  final void Function(String accountId, String peer, int messageId)
      _onOpenNotification;

  final StreamController<TelegramNotificationEvent> _eventController =
      StreamController<TelegramNotificationEvent>.broadcast();

  final Map<String, TelegramAccount> _accountsById = {};
  final Map<String, TelegramNotificationItem> _pendingByKey = {};
  final Map<String, int> _seenMessageTimestamps = {};
  final Set<String> _locallyMutedPeers = {};
  final Set<String> _locallyUnmutedPeers = {};
  final Set<String> _serverMutedPeers = {};
  final Map<String, int> _locallyUnmutedBaselineMsgId = {};
  int _lastLocallyUnmutedPollMs = 0;
  bool _isPollingLocallyUnmuted = false;

  bool _systemNotificationsEnabled = true;
  bool _inAppNotificationsEnabled = true;
  bool _soundEnabled = true;
  bool _systemPermissionGranted = false;
  bool _nativeFloatingOverlayActive = false;
  bool _running = false;
  bool _disposed = false;
  String _statusText = '仅提醒未静默会话';
  VoidCallback? onOpenPeerNotification;

  int _bornMs = DateTime.now().millisecondsSinceEpoch;
  int _generation = 0;
  String _connectedIdsKey = '';
  int _reconnectDelayMs = 0;
  int _lastStreamEventMs = 0;

  HttpClient? _sseHttpClient;
  StreamSubscription<String>? _sseLineSub;
  Timer? _reconnectTimer;
  Timer? _accountsRefreshTimer;
  Timer? _watchdogTimer;

  TelegramNotificationService({
    required ApiClient Function() apiProvider,
    required bool Function(String accountId, String peer) isReadingPeer,
    required String Function(String accountId, String peer) resolveChatTitle,
    required void Function(String accountId, String peer, int messageId)
        onOpenNotification,
  })  : _apiProvider = apiProvider,
        _isReadingPeer = isReadingPeer,
        _resolveChatTitle = resolveChatTitle,
        _onOpenNotification = onOpenNotification {
    _channel.setMethodCallHandler(_handleNativeCall);
  }

  Stream<TelegramNotificationEvent> get eventStream => _eventController.stream;

  @visibleForTesting
  List<String> get registeredAccountIdsForTesting =>
      _accountsById.keys.toList(growable: false);

  @visibleForTesting
  void injectSseEventForTesting(String eventType, String rawData) =>
      _handleSseFrame(eventType, rawData);

  bool get systemNotificationsEnabled => _systemNotificationsEnabled;
  bool get inAppNotificationsEnabled => _inAppNotificationsEnabled;
  bool get soundEnabled => _soundEnabled;
  bool get systemPermissionGranted => _systemPermissionGranted;
  bool get usesNativeFloatingOverlay => _nativeFloatingOverlayActive;
  bool get isRunning => _running;
  bool get isConnected => _running && _sseLineSub != null;
  String get statusText => _statusText;

  List<TelegramNotificationItem> get pendingNotifications {
    final items = _pendingByKey.values.toList();
    items.sort((a, b) => b.updatedAtMs.compareTo(a.updatedAtMs));
    return items;
  }

  int get totalUnreadNotificationCount {
    int sum = 0;
    for (final item in _pendingByKey.values) {
      sum += item.count;
    }
    return sum;
  }

  int unreadNotificationCountForAccount(String accountId) {
    final clean = accountId.trim();
    if (clean.isEmpty) return 0;
    int sum = 0;
    for (final item in _pendingByKey.values) {
      if (item.accountId == clean) {
        sum += item.count;
      }
    }
    return sum;
  }

  static String _normalizeAccountId(String accountId) {
    final clean = accountId.trim();
    return clean.isEmpty ? 'default' : clean;
  }

  static String _normalizeSavedPeerKey(String rawKey) {
    final pipeIdx = rawKey.indexOf('|');
    if (pipeIdx < 0) return rawKey.trim();
    final acc = _normalizeAccountId(rawKey.substring(0, pipeIdx));
    final peer = TelegramChat.normalizePeerIdentifier(
      rawKey.substring(pipeIdx + 1),
    );
    return '$acc|$peer';
  }

  String _peerKey(String accountId, String peer) =>
      '${_normalizeAccountId(accountId)}|${TelegramChat.normalizePeerIdentifier(peer)}';

  String _pendingKey(String accountId, String peer) =>
      '${_normalizeAccountId(accountId)}\n${TelegramChat.normalizePeerIdentifier(peer)}';

  /// True when the user explicitly enabled notifications ("开启此会话新消息通知") for [peer]
  /// inside the app, overriding server-side or archived mute status.
  bool isPeerLocallyUnmuted(String accountId, String peer) {
    final normPeer = TelegramChat.normalizePeerIdentifier(peer);
    if (normPeer.isEmpty) return false;
    final cleanAcc = _normalizeAccountId(accountId);
    final key = '$cleanAcc|$normPeer';
    final defaultKey = 'default|$normPeer';
    return _locallyUnmutedPeers.contains(key) ||
        (cleanAcc != 'default' && _locallyUnmutedPeers.contains(defaultKey));
  }

  bool isPeerMuted(String accountId, String peer) {
    final normPeer = TelegramChat.normalizePeerIdentifier(peer);
    if (normPeer.isEmpty) return false;
    if (isPeerLocallyUnmuted(accountId, normPeer)) {
      return false;
    }
    final cleanAcc = _normalizeAccountId(accountId);
    final key = '$cleanAcc|$normPeer';
    final defaultKey = 'default|$normPeer';
    if (_locallyMutedPeers.contains(key) ||
        _serverMutedPeers.contains(key)) {
      return true;
    }
    if (cleanAcc != 'default' &&
        (_locallyMutedPeers.contains(defaultKey) ||
            _serverMutedPeers.contains(defaultKey))) {
      return true;
    }
    return false;
  }

  bool isServerPeerMuted(String accountId, String peer) {
    final normPeer = TelegramChat.normalizePeerIdentifier(peer);
    if (normPeer.isEmpty) return false;
    if (isPeerLocallyUnmuted(accountId, normPeer)) return false;
    final cleanAcc = _normalizeAccountId(accountId);
    final key = '$cleanAcc|$normPeer';
    if (_serverMutedPeers.contains(key)) return true;
    if (cleanAcc != 'default' && _serverMutedPeers.contains('default|$normPeer')) {
      return true;
    }
    return false;
  }

  void recordServerChatMuteState(
    String accountId,
    String peer,
    bool muted, {
    bool explicitChange = false,
  }) {
    final normPeer = TelegramChat.normalizePeerIdentifier(peer);
    if (normPeer.isEmpty) return;
    final key = _peerKey(accountId, normPeer);
    final defaultKey = 'default|$normPeer';
    bool changed = false;
    if (muted) {
      if (explicitChange) {
        final removedA = _locallyUnmutedPeers.remove(key);
        final removedB = _locallyUnmutedPeers.remove(defaultKey);
        if (removedA || removedB) changed = true;
      }
      if (_serverMutedPeers.add(key)) {
        changed = true;
      }
      if (!isPeerLocallyUnmuted(accountId, normPeer)) {
        dismissByPeer(accountId, normPeer);
      }
    } else {
      if (_serverMutedPeers.remove(key)) {
        changed = true;
      }
    }
    if (changed) {
      notifyListeners();
      if (!Platform.environment.containsKey('FLUTTER_TEST')) {
        unawaited(
          SharedPreferences.getInstance().then((prefs) {
            prefs.setStringList(
              _prefServerMutedPeersKey,
              _serverMutedPeers.toList(),
            );
            prefs.setStringList(
              _prefUnmutedPeersKey,
              _locallyUnmutedPeers.toList(),
            );
          }).catchError((_) {}),
        );
      }
    }
  }

  Future<void> setLocalPeerMuted(
    String accountId,
    String peer, {
    required bool muted,
    int? baselineTopMessageId,
  }) async {
    final normPeer = TelegramChat.normalizePeerIdentifier(peer);
    if (normPeer.isEmpty) return;
    final key = _peerKey(accountId, normPeer);
    final defaultKey = 'default|$normPeer';
    if (!muted) {
      _locallyMutedPeers.remove(key);
      _locallyMutedPeers.remove(defaultKey);
      _locallyUnmutedPeers.add(key);
      if (baselineTopMessageId != null && baselineTopMessageId > 0) {
        _locallyUnmutedBaselineMsgId[key] = baselineTopMessageId;
      }
    } else {
      _locallyUnmutedPeers.remove(key);
      _locallyUnmutedPeers.remove(defaultKey);
      _locallyUnmutedBaselineMsgId.remove(key);
      _locallyUnmutedBaselineMsgId.remove(defaultKey);
      _locallyMutedPeers.add(key);
      dismissByPeer(accountId, normPeer);
    }
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList(
        _prefMutedPeersKey,
        _locallyMutedPeers.toList(),
      );
      await prefs.setStringList(
        _prefUnmutedPeersKey,
        _locallyUnmutedPeers.toList(),
      );
    } catch (_) {}
  }

  Future<void> toggleLocalPeerMute(
    String accountId,
    String peer, {
    bool? currentlyMutedHint,
    int? baselineTopMessageId,
  }) async {
    final normPeer = TelegramChat.normalizePeerIdentifier(peer);
    if (normPeer.isEmpty) return;
    final currentlyMuted =
        currentlyMutedHint ?? isPeerMuted(accountId, normPeer);
    await setLocalPeerMuted(
      accountId,
      normPeer,
      muted: !currentlyMuted,
      baselineTopMessageId: baselineTopMessageId,
    );
  }

  Future<void> initializeAndStart() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      _systemNotificationsEnabled =
          prefs.getBool(_prefSystemNotifyEnabledKey) ?? true;
      _inAppNotificationsEnabled =
          prefs.getBool(_prefInAppNotifyEnabledKey) ?? true;
      _soundEnabled = prefs.getBool(_prefNotifySoundEnabledKey) ?? true;
      final savedMuted = prefs.getStringList(_prefMutedPeersKey);
      if (savedMuted != null) {
        _locallyMutedPeers
          ..clear()
          ..addAll(savedMuted.map(_normalizeSavedPeerKey));
      }
      final savedUnmuted = prefs.getStringList(_prefUnmutedPeersKey);
      if (savedUnmuted != null) {
        _locallyUnmutedPeers
          ..clear()
          ..addAll(savedUnmuted.map(_normalizeSavedPeerKey));
      }
      final savedServerMuted = prefs.getStringList(_prefServerMutedPeersKey);
      if (savedServerMuted != null) {
        _serverMutedPeers
          ..clear()
          ..addAll(savedServerMuted.map(_normalizeSavedPeerKey));
      }
    } catch (_) {}

    if (_disposed) return;
    await _checkAndRequestNativePermission(interactive: _systemNotificationsEnabled);
    if (_disposed) return;
    start();
  }

  Future<bool> _checkAndRequestNativePermission({
    bool interactive = false,
  }) async {
    if (kIsWeb) return false;
    if (Platform.isLinux || Platform.isWindows) {
      _systemPermissionGranted = true;
      _updateStatusLabel();
      return true;
    }
    try {
      final hasPerm =
          await _channel.invokeMethod<bool>('getPermissionStatus') ?? false;
      if (hasPerm) {
        _systemPermissionGranted = true;
        _updateStatusLabel();
        return true;
      }
      if (interactive) {
        final granted =
            await _channel.invokeMethod<bool>('requestPermission') ?? false;
        _systemPermissionGranted = granted;
        _updateStatusLabel();
        return granted;
      }
    } catch (_) {}
    _updateStatusLabel();
    return _systemPermissionGranted;
  }

  void _updateStatusLabel() {
    if (!_systemNotificationsEnabled && !_inAppNotificationsEnabled) {
      _statusText = '已暂停所有消息提醒';
    } else if (_systemNotificationsEnabled && _systemPermissionGranted) {
      _statusText = '仅提醒未静默会话 · 系统及应用内';
    } else {
      _statusText = '仅提醒未静默会话 · 应用内横幅';
    }
    notifyListeners();
  }

  Future<void> setSystemNotificationsEnabled(bool enabled) async {
    _systemNotificationsEnabled = enabled;
    if (enabled) {
      await _checkAndRequestNativePermission(interactive: true);
    } else {
      _updateStatusLabel();
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_prefSystemNotifyEnabledKey, enabled);
    } catch (_) {}
  }

  Future<void> setInAppNotificationsEnabled(bool enabled) async {
    _inAppNotificationsEnabled = enabled;
    if (!enabled) {
      _pendingByKey.clear();
      _syncNativeBadgeCount();
    }
    _updateStatusLabel();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_prefInAppNotifyEnabledKey, enabled);
    } catch (_) {}
  }

  Future<void> setSoundEnabled(bool enabled) async {
    _soundEnabled = enabled;
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_prefNotifySoundEnabledKey, enabled);
    } catch (_) {}
  }

  void start() {
    if (_running) {
      if (_sseLineSub == null || _accountsById.length <= 1) {
        unawaited(refreshAccountsAndConnect());
      }
      return;
    }
    _running = true;
    _bornMs = DateTime.now().millisecondsSinceEpoch;
    _watchdogTimer?.cancel();
    _watchdogTimer = Timer.periodic(
      const Duration(seconds: 6),
      (_) => _checkConnectionsWatchdog(),
    );
    _updateStatusLabel();
    unawaited(refreshAccountsAndConnect());
  }

  /// Ensure the specified [accountId] is registered and its SSE stream is actively connected.
  void registerActiveAccountId(String accountId) {
    final clean = accountId.trim();
    if (clean.isEmpty) return;
    if (!_accountsById.containsKey(clean)) {
      _accountsById[clean] = TelegramAccount(id: clean, name: 'Telegram');
    }
    if (!_running) {
      return;
    }
    final validIds = _accountsById.keys.toList()..sort();
    final sortedIdsKey = validIds.join(',');
    if (sortedIdsKey != _connectedIdsKey || _sseLineSub == null) {
      _connectSseStream(sortedIdsKey);
    }
  }

  /// Immediately registers all discovered [accounts] and ensures the multi-account
  /// SSE notification stream is subscribed to all of them without waiting for a 30s poll.
  void registerAccounts(
    List<TelegramAccount> accounts, {
    String? activeId,
  }) {
    for (final acc in accounts) {
      final clean = acc.id.trim();
      if (clean.isNotEmpty) {
        _accountsById[clean] = acc;
      }
    }
    if (activeId != null && activeId.trim().isNotEmpty) {
      final cleanActive = activeId.trim();
      _accountsById.putIfAbsent(
        cleanActive,
        () => TelegramAccount(id: cleanActive, name: 'Telegram'),
      );
    }
    if (!_running || _accountsById.isEmpty) return;
    final validIds = _accountsById.keys.toList()..sort();
    final sortedIdsKey = validIds.join(',');
    if (sortedIdsKey != _connectedIdsKey || _sseLineSub == null) {
      _connectSseStream(sortedIdsKey);
    }
  }

  /// Allows fast live-polling in [TelegramScreen] to deliver an incoming message
  /// notification immediately if the SSE stream has not delivered it yet.
  /// Deduplicated by `accountId + peer + message.id` via [_seenMessageTimestamps].
  void notifyFromPolledMessage({
    required String accountId,
    required String peer,
    required String chatTitle,
    required TelegramMessage message,
    bool notificationMuted = false,
  }) {
    if (_disposed || message.outgoing || message.id <= 0) return;
    final cleanAcc = accountId.trim().isNotEmpty ? accountId.trim() : 'default';
    final account = _accountsById[cleanAcc] ??
        TelegramAccount(id: cleanAcc, name: 'Telegram');
    _receiveUpdateEvent(
      account,
      TelegramNotificationEvent(
        accountId: cleanAcc,
        peer: peer,
        chatTitle: chatTitle,
        newMessage: true,
        notificationMuted: notificationMuted,
        message: message,
      ),
    );
  }

  void stop() {
    _running = false;
    _generation++;
    _accountsRefreshTimer?.cancel();
    _watchdogTimer?.cancel();
    _reconnectTimer?.cancel();
    _closeActiveSseStream();
    _connectedIdsKey = '';
    _accountsById.clear();
    _pendingByKey.clear();
    _dismissAllNativeNotifications();
    notifyListeners();
  }

  Future<void> refreshAccountsAndConnect() async {
    final currentGen = ++_generation;
    _accountsRefreshTimer?.cancel();

    try {
      final accData = await _apiProvider().fetchTelegramAccounts();
      if (_disposed || currentGen != _generation) return;

      var validAccounts = accData.accounts
          .where((a) => a.userId.isNotEmpty && a.userId != '0')
          .toList();
      if (validAccounts.isEmpty && accData.accounts.isNotEmpty) {
        validAccounts = accData.accounts
            .where((a) => a.id.trim().isNotEmpty)
            .toList();
      }
      final validIds = validAccounts.map((a) => a.id).toSet();
      if (accData.activeId.trim().isNotEmpty) {
        validIds.add(accData.activeId.trim());
      }
      if (validIds.isEmpty) {
        validIds.add('default');
      }

      _accountsById.removeWhere((id, _) => !validIds.contains(id));
      for (final acc in validAccounts) {
        _accountsById[acc.id] = acc;
      }
      for (final id in validIds) {
        _accountsById.putIfAbsent(
          id,
          () => TelegramAccount(id: id, name: 'Telegram'),
        );
      }

      final removedKeys = _pendingByKey.entries
          .where((e) => !validIds.contains(e.value.accountId))
          .map((e) => e.key)
          .toList();
      for (final k in removedKeys) {
        dismiss(k);
      }

      if (!_running) return;
      final sortedIdsKey = (validIds.toList()..sort()).join(',');
      if (sortedIdsKey != _connectedIdsKey || _sseLineSub == null) {
        _connectSseStream(sortedIdsKey);
      }
      _updateStatusLabel();
    } catch (_) {
      if (_running && currentGen == _generation) {
        if (_sseLineSub == null) {
          final fallbackKey =
              _connectedIdsKey.isNotEmpty ? _connectedIdsKey : 'default';
          _connectSseStream(fallbackKey);
        }
        _statusText = '消息提醒连接重试中...';
        notifyListeners();
      }
    } finally {
      if (_running && currentGen == _generation) {
        _accountsRefreshTimer = Timer(
          const Duration(seconds: 30),
          refreshAccountsAndConnect,
        );
      }
    }
  }

  void _checkConnectionsWatchdog() {
    if (!_running) return;
    reconcileReadingState();
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    if (_connectedIdsKey.isNotEmpty &&
        _reconnectTimer == null &&
        (_sseLineSub == null ||
            (_lastStreamEventMs > 0 && nowMs - _lastStreamEventMs > 20000))) {
      _connectSseStream(_connectedIdsKey, previousDelayMs: _reconnectDelayMs);
    }
    if (!Platform.environment.containsKey('FLUTTER_TEST') &&
        _locallyUnmutedPeers.isNotEmpty &&
        !_isPollingLocallyUnmuted &&
        nowMs - _lastLocallyUnmutedPollMs >= 12000) {
      unawaited(_pollLocallyUnmutedPeers());
    }
  }

  /// Fallback watcher for peers where the user explicitly enabled notifications
  /// ("开启此会话新消息通知"), ensuring notifications arrive even if the server's
  /// SSE stream omits server-muted channels/chats.
  Future<void> _pollLocallyUnmutedPeers() async {
    if (_isPollingLocallyUnmuted || !_running || _disposed) return;
    _isPollingLocallyUnmuted = true;
    _lastLocallyUnmutedPollMs = DateTime.now().millisecondsSinceEpoch;
    try {
      final snapshot = _locallyUnmutedPeers.take(8).toList(growable: false);
      for (final rawKey in snapshot) {
        if (!_running || _disposed) break;
        final pipeIdx = rawKey.indexOf('|');
        if (pipeIdx <= 0) continue;
        final accId = rawKey.substring(0, pipeIdx).trim();
        final normPeer = TelegramChat.normalizePeerIdentifier(
          rawKey.substring(pipeIdx + 1),
        );
        if (!_validPeerRegex.hasMatch(normPeer)) continue;
        if (accId != 'default' &&
            _accountsById.isNotEmpty &&
            !_accountsById.containsKey(accId)) {
          continue;
        }
        if (_isReadingPeer(accId, normPeer)) continue;
        try {
          final res = await _apiProvider()
              .fetchTelegramMessages(
                accountId: accId,
                peer: normPeer,
                offsetId: 0,
                limit: 1,
              )
              .timeout(const Duration(seconds: 8));
          if (!_running || _disposed || res.messages.isEmpty) continue;
          final latest = res.messages.last;
          if (latest.id <= 0) continue;
          final key = _peerKey(accId, normPeer);
          final prevBase = _locallyUnmutedBaselineMsgId[key];
          if (prevBase == null) {
            _locallyUnmutedBaselineMsgId[key] = latest.id;
            continue;
          }
          if (latest.id > prevBase) {
            _locallyUnmutedBaselineMsgId[key] = latest.id;
            if (!latest.outgoing) {
              final account = _accountsById[accId] ??
                  TelegramAccount(id: accId, name: 'Telegram');
              _receiveUpdateEvent(
                account,
                TelegramNotificationEvent(
                  accountId: accId,
                  peer: normPeer,
                  chatTitle: _resolveChatTitle(accId, normPeer),
                  newMessage: true,
                  notificationMuted: false,
                  message: latest,
                ),
              );
            }
          }
        } catch (_) {}
      }
    } finally {
      _isPollingLocallyUnmuted = false;
    }
  }

  /// Records server mute state from a [chats] snapshot without generating
  /// synthetic notifications for normal chats, while delivering any new unread
  /// message for conversations where the user explicitly enabled local notifications.
  void syncChatsForNotifications(String accountId, List<TelegramChat> chats) {
    if (_disposed || chats.isEmpty) return;
    final cleanAcc = accountId.trim().isNotEmpty ? accountId.trim() : 'default';
    for (final chat in chats) {
      final normPeer = chat.effectivePeer;
      if (!_validPeerRegex.hasMatch(normPeer)) continue;
      if (chat.muted) {
        recordServerChatMuteState(cleanAcc, normPeer, true);
      }
      if (isPeerLocallyUnmuted(cleanAcc, normPeer) && chat.topMessageId > 0) {
        final key = _peerKey(cleanAcc, normPeer);
        final prevBase = _locallyUnmutedBaselineMsgId[key];
        if (prevBase == null) {
          _locallyUnmutedBaselineMsgId[key] = chat.topMessageId;
        } else if (chat.topMessageId > prevBase) {
          _locallyUnmutedBaselineMsgId[key] = chat.topMessageId;
          if (chat.unread > 0 &&
              !_isReadingPeer(cleanAcc, normPeer) &&
              !Platform.environment.containsKey('FLUTTER_TEST')) {
            final account = _accountsById[cleanAcc] ??
                TelegramAccount(id: cleanAcc, name: 'Telegram');
            unawaited(
              _fetchAndNotifyMissingMessagePayload(
                account,
                TelegramNotificationEvent(
                  accountId: cleanAcc,
                  peer: normPeer,
                  chatTitle: chat.title,
                  newMessage: true,
                  notificationMuted: false,
                ),
              ),
            );
          }
        }
      }
    }
  }

  void _closeActiveSseStream() {
    _sseLineSub?.cancel();
    _sseLineSub = null;
    try {
      _sseHttpClient?.close(force: true);
    } catch (_) {}
    _sseHttpClient = null;
  }

  void _connectSseStream(String idsKey, {int previousDelayMs = 0}) {
    _closeActiveSseStream();
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _connectedIdsKey = idsKey;

    if (!_running || idsKey.isEmpty) return;
    if (Platform.environment.containsKey('FLUTTER_TEST')) return;

    final nowMs = DateTime.now().millisecondsSinceEpoch;
    _lastStreamEventMs = nowMs;
    _reconnectDelayMs = previousDelayMs;

    void scheduleRetry() {
      if (!_running || _connectedIdsKey != idsKey) return;
      _closeActiveSseStream();
      _reconnectTimer?.cancel();
      final nextDelay = _reconnectDelayMs <= 0
          ? 600
          : (_reconnectDelayMs * 2).clamp(600, 8000);
      _reconnectDelayMs = nextDelay;
      _reconnectTimer = Timer(Duration(milliseconds: nextDelay), () {
        _reconnectTimer = null;
        if (_running && _connectedIdsKey == idsKey) {
          _connectSseStream(idsKey, previousDelayMs: nextDelay);
        }
      });
    }

    unawaited(() async {
      try {
        final api = _apiProvider();
        final uri = api.buildTelegramNotificationStreamUri(idsKey.split(','));
        final client = HttpClient()
          ..connectionTimeout = const Duration(seconds: 12)
          ..findProxy = ((Uri u) => api.buildProxyDirectiveForUri(u))
          ..badCertificateCallback = (_, __, ___) => true;
        _sseHttpClient = client;

        final req = await client.getUrl(uri);
        req.headers.set(HttpHeaders.acceptHeader, 'text/event-stream');
        req.headers.set(HttpHeaders.cacheControlHeader, 'no-cache');
        api.authHeaders.forEach((k, v) {
          req.headers.set(k, v);
        });

        final resp = await req.close();
        if (!_running || _sseHttpClient != client) {
          client.close(force: true);
          return;
        }
        if (resp.statusCode != 200) {
          scheduleRetry();
          return;
        }

        String currentEvent = 'message';
        final dataBuffer = StringBuffer();

        _sseLineSub = resp
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .listen(
          (line) {
            if (!_running || _sseHttpClient != client) return;
            _lastStreamEventMs = DateTime.now().millisecondsSinceEpoch;

            if (line.isEmpty) {
              // Dispatch accumulated SSE frame
              final rawData = dataBuffer.toString().trim();
              final eventType = currentEvent;
              currentEvent = 'message';
              dataBuffer.clear();
              _handleSseFrame(eventType, rawData);
              return;
            }
            if (line.startsWith(':')) return;
            if (line.startsWith('event:')) {
              currentEvent = line.substring(6).trim();
            } else if (line.startsWith('data:')) {
              if (dataBuffer.isNotEmpty) dataBuffer.write('\n');
              dataBuffer.write(line.substring(5).trim());
            }
          },
          onError: (_) => scheduleRetry(),
          onDone: scheduleRetry,
          cancelOnError: true,
        );
      } catch (_) {
        scheduleRetry();
      }
    }());
  }

  void _handleSseFrame(String eventType, String rawData) {
    if (eventType == 'ready') {
      _reconnectDelayMs = 0;
      _updateStatusLabel();
      return;
    }
    if (eventType == 'heartbeat') {
      return;
    }
    if (eventType == 'account-error') {
      _statusText = '部分账号消息连接重试中';
      notifyListeners();
      return;
    }
    if ((eventType != 'update' && eventType != 'message') || rawData.isEmpty) {
      return;
    }

    try {
      final decoded = jsonDecode(rawData);
      if (decoded is! Map<String, dynamic>) return;
      final event = TelegramNotificationEvent.fromJson(decoded);
      _eventController.add(event);

      final account = _accountsById[event.accountId] ??
          TelegramAccount(id: event.accountId, name: 'Telegram');
      _receiveUpdateEvent(account, event);
    } catch (_) {
      // Malformed frame never stops subsequent notifications
    }
  }

  @visibleForTesting
  void handleNotificationEventForTest(
    TelegramAccount account,
    TelegramNotificationEvent event,
  ) {
    _receiveUpdateEvent(account, event);
  }

  void _receiveUpdateEvent(
    TelegramAccount account,
    TelegramNotificationEvent event,
  ) {
    final normPeer = TelegramChat.normalizePeerIdentifier(event.peer);
    if (_validPeerRegex.hasMatch(normPeer)) {
      if (event.notificationSettingsChanged) {
        recordServerChatMuteState(
          account.id,
          normPeer,
          event.notificationMuted,
          explicitChange: true,
        );
      } else if (event.notificationMuted) {
        recordServerChatMuteState(account.id, normPeer, true);
      }
    }

    if (event.notificationSettingsChanged) {
      final keysToRemove = _pendingByKey.entries
          .where(
            (e) =>
                e.value.accountId == account.id &&
                (normPeer.isEmpty ||
                    TelegramChat.normalizePeerIdentifier(e.value.peer) ==
                        normPeer),
          )
          .map((e) => e.key)
          .toList();
      for (final k in keysToRemove) {
        dismiss(k);
      }
    }

    final key = _pendingKey(account.id, normPeer);
    if (event.readMaxId > 0) {
      final existing = _pendingByKey[key];
      if (existing != null && existing.message.id <= event.readMaxId) {
        dismiss(key);
      }
    }

    final message = event.message;
    if (!event.newMessage || !_validPeerRegex.hasMatch(normPeer)) {
      return;
    }
    final locallyUnmuted = isPeerLocallyUnmuted(account.id, normPeer);
    if (message == null || message.id <= 0) {
      if ((!event.notificationMuted || locallyUnmuted) &&
          !isPeerMuted(account.id, normPeer) &&
          !_isReadingPeer(account.id, normPeer) &&
          !Platform.environment.containsKey('FLUTTER_TEST')) {
        unawaited(
          _fetchAndNotifyMissingMessagePayload(
            account,
            locallyUnmuted
                ? TelegramNotificationEvent(
                    accountId: event.accountId,
                    peer: normPeer,
                    chatTitle: event.chatTitle,
                    newMessage: true,
                    notificationMuted: false,
                  )
                : event,
          ),
        );
      }
      return;
    }
    if (message.outgoing) {
      return;
    }

    if (locallyUnmuted && message.id > 0) {
      final pKey = _peerKey(account.id, normPeer);
      final prevBase = _locallyUnmutedBaselineMsgId[pKey] ?? 0;
      if (message.id > prevBase) {
        _locallyUnmutedBaselineMsgId[pKey] = message.id;
      }
    }

    // Ignore Telegram's historical catch-up batch on initial subscription
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    if (message.date > 0 && message.date * 1000 < _bornMs - 120000) {
      return;
    }

    // Deduplicate seen message IDs
    final uniqueId = '$key\n${message.id}';
    if (_seenMessageTimestamps.containsKey(uniqueId)) {
      return;
    }
    _seenMessageTimestamps[uniqueId] = nowMs;
    if (_seenMessageTimestamps.length > 5000) {
      final cutoff = nowMs - 86400000;
      _seenMessageTimestamps.removeWhere((_, ts) => ts < cutoff);
      while (_seenMessageTimestamps.length > 5000) {
        _seenMessageTimestamps.remove(_seenMessageTimestamps.keys.first);
      }
    }

    // Strictly do NOT notify for muted chats or silent messages unless the user
    // explicitly enabled notifications for this conversation ("开启此会话新消息通知").
    if (event.notificationMuted) {
      recordServerChatMuteState(account.id, normPeer, true);
      if (!locallyUnmuted) {
        dismiss(key);
        return;
      }
    }
    if (message.silent && !locallyUnmuted) {
      return;
    }
    if (isPeerMuted(account.id, normPeer)) {
      return;
    }

    // Do not notify if the user is actively reading this exact conversation
    if (_isReadingPeer(account.id, normPeer)) {
      dismiss(key);
      return;
    }

    final resolvedTitle = _resolveChatTitle(account.id, event.peer).trim();
    final rawTitle = resolvedTitle.isNotEmpty
        ? resolvedTitle
        : (event.chatTitle.trim().isNotEmpty
            ? event.chatTitle.trim()
            : (message.sender.trim().isNotEmpty
                ? message.sender.trim()
                : 'Telegram 新消息'));
    final title = _rawPeerTitleRegex.hasMatch(rawTitle)
        ? 'Telegram 新消息'
        : rawTitle;

    final isPrivateChat = event.peer.startsWith('user:');
    final resolvedMsgPreview =
        message.resolvedPreviewText(isPrivateUserChat: isPrivateChat).trim();
    final contentText = (resolvedMsgPreview.isNotEmpty &&
            !resolvedMsgPreview.startsWith('[暂不支持'))
        ? resolvedMsgPreview
        : (message.attachment?.displayName.isNotEmpty == true
            ? '[${message.attachment!.isVideo ? "视频" : (message.attachment!.isPhoto ? "图片" : "文件")}] ${message.attachment!.displayName}'
            : '收到一条新消息');

    var senderClean = message.sender.trim();
    if (_rawPeerTitleRegex.hasMatch(senderClean)) {
      final resolvedSender = _resolveChatTitle(
        account.id,
        TelegramChat.normalizePeerIdentifier(senderClean),
      ).trim();
      senderClean = _rawPeerTitleRegex.hasMatch(resolvedSender)
          ? ''
          : resolvedSender;
    }
    final senderPrefix = (senderClean.isNotEmpty &&
            senderClean != title &&
            !_rawPeerTitleRegex.hasMatch(senderClean))
        ? '$senderClean：'
        : '';

    final combinedPreview = '$senderPrefix$contentText';
    final preview = combinedPreview.characters.take(180).toString();
    final count = (_pendingByKey[key]?.count ?? 0) + 1;

    final item = TelegramNotificationItem(
      key: key,
      accountId: account.id,
      accountName: account.name.isNotEmpty ? account.name : 'Telegram',
      peer: event.peer,
      title: title,
      preview: preview,
      message: message,
      count: count,
      updatedAtMs: nowMs,
    );

    if (_inAppNotificationsEnabled) {
      _pendingByKey.remove(key);
      _pendingByKey[key] = item;
      while (_pendingByKey.length > 100) {
        _pendingByKey.remove(_pendingByKey.keys.first);
      }
      _syncNativeBadgeCount();
      notifyListeners();
    }

    if (_systemNotificationsEnabled) {
      unawaited(_presentNativeSystemNotification(item));
    }
  }

  Future<void> _fetchAndNotifyMissingMessagePayload(
    TelegramAccount account,
    TelegramNotificationEvent event,
  ) async {
    try {
      final res = await _apiProvider().fetchTelegramMessages(
        accountId: account.id,
        peer: event.peer,
        offsetId: 0,
        limit: 1,
      );
      if (!_running || _disposed || res.messages.isEmpty) return;
      final latest = res.messages.last;
      if (latest.outgoing || latest.id <= 0) return;
      _receiveUpdateEvent(
        account,
        TelegramNotificationEvent(
          accountId: account.id,
          peer: event.peer,
          chatTitle: event.chatTitle,
          newMessage: true,
          notificationMuted: event.notificationMuted,
          message: latest,
        ),
      );
    } catch (_) {}
  }

  void reconcileReadingState() {
    final toDismiss = <String>[];
    for (final entry in _pendingByKey.entries) {
      if (_isReadingPeer(entry.value.accountId, entry.value.peer)) {
        toDismiss.add(entry.key);
      }
    }
    for (final key in toDismiss) {
      dismiss(key);
    }
  }

  void dismissByPeer(String accountId, String peer) {
    dismiss(_pendingKey(accountId, peer));
  }

  void dismiss(String key) {
    final removed = _pendingByKey.remove(key);
    if (removed != null) {
      _syncNativeBadgeCount();
      notifyListeners();
    }
    if (!kIsWeb && !Platform.isLinux && !Platform.isWindows) {
      unawaited(
        _channel
            .invokeMethod('dismissNotification', {'key': key})
            .catchError((_) {}),
      );
    }
  }

  void dismissAll() {
    if (_pendingByKey.isEmpty) return;
    _pendingByKey.clear();
    _dismissAllNativeNotifications();
    notifyListeners();
  }

  void openNotification(String key) {
    final item = _pendingByKey[key];
    if (item == null) return;
    dismiss(key);
    _onOpenNotification(item.accountId, item.peer, item.message.id);
  }

  Future<dynamic> _handleNativeCall(MethodCall call) async {
    if (call.method == 'onNotificationTapped') {
      final args = call.arguments;
      if (args is Map) {
        final key = (args['key'] ?? '').toString();
        final category = (args['category'] ?? 'telegram').toString();
        if (category == 'peer') {
          onOpenPeerNotification?.call();
          return;
        }
        final accountId = (args['accountId'] ?? 'default').toString();
        final peer = (args['peer'] ?? '').toString();
        final messageId =
            int.tryParse((args['messageId'] ?? 0).toString()) ?? 0;
        if (key.isNotEmpty) {
          dismiss(key);
        } else if (peer.isNotEmpty) {
          dismissByPeer(accountId, peer);
        }
        if (peer.isNotEmpty) {
          _onOpenNotification(accountId, peer, messageId);
        }
      }
    }
  }

  void _syncNativeBadgeCount() {
    if (kIsWeb || Platform.isLinux || Platform.isWindows) return;
    final total = totalUnreadNotificationCount;
    unawaited(
      _channel
          .invokeMethod('setBadgeCount', {'count': total})
          .catchError((_) {}),
    );
  }

  void _dismissAllNativeNotifications() {
    if (kIsWeb || Platform.isLinux || Platform.isWindows) return;
    unawaited(
      _channel.invokeMethod('dismissAllNotifications').catchError((_) {}),
    );
  }

  final Map<String, int> _lastWindowsToastMsByKey = {};

  static String _escapeXmlForWindowsToast(String raw) {
    return raw
        .replaceAll('&', '&amp;')
        .replaceAll('<', '&lt;')
        .replaceAll('>', '&gt;')
        .replaceAll('"', '&quot;')
        .replaceAll("'", '&apos;');
  }

  /// Presents a system-wide notification visible outside the app window across
  /// all supported platforms (macOS floating NSPanel + Notification Center,
  /// Windows Toast, Linux notify-send, Android heads-up, iOS banner).
  Future<bool> showExternalSystemNotification({
    required String key,
    required String category,
    required String title,
    String subtitle = '',
    required String body,
    String accountId = 'default',
    String peer = '',
    int messageId = 0,
    bool? playSound,
    bool showOverlay = true,
  }) async {
    if (kIsWeb) return false;
    final effectiveSound = playSound ?? _soundEnabled;

    if (Platform.isLinux) {
      try {
        final fullTitle =
            subtitle.isNotEmpty ? '$subtitle · $title' : title;
        await Process.run('notify-send', [
          '--app-name=流光视频',
          category == 'peer' ? '--icon=network-workgroup' : '--icon=telegram',
          fullTitle,
          body,
        ]).timeout(const Duration(seconds: 4));
        return true;
      } catch (_) {
        return false;
      }
    }

    if (Platform.isWindows) {
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      final lastMs = _lastWindowsToastMsByKey[key] ?? 0;
      if ((nowMs - lastMs) < 1500) {
        return false;
      }
      _lastWindowsToastMsByKey[key] = nowMs;
      if (_lastWindowsToastMsByKey.length > 100) {
        _lastWindowsToastMsByKey.remove(_lastWindowsToastMsByKey.keys.first);
      }
      try {
        final fullTitle =
            subtitle.isNotEmpty ? '$subtitle · $title' : title;
        final safeTitle = _escapeXmlForWindowsToast(
          fullTitle,
        ).replaceAll("'", "''");
        final safeBody = _escapeXmlForWindowsToast(
          body,
        ).replaceAll("'", "''");
        final psScript = '''
[Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime] | Out-Null
[Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom.XmlDocument, ContentType = WindowsRuntime] | Out-Null
\$xml = New-Object Windows.Data.Xml.Dom.XmlDocument
\$xml.LoadXml("<toast><visual><binding template='ToastGeneric'><text>$safeTitle</text><text>$safeBody</text></binding></visual></toast>")
\$toast = [Windows.UI.Notifications.ToastNotification]::new(\$xml)
[Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier('流光视频').Show(\$toast)
''';
        await Process.run('powershell', [
          '-NoProfile',
          '-NonInteractive',
          '-WindowStyle',
          'Hidden',
          '-Command',
          psScript,
        ]).timeout(const Duration(seconds: 4));
        return true;
      } catch (_) {
        return false;
      }
    }

    try {
      final shown =
          await _channel.invokeMethod<bool>('showNotification', {
            'key': key,
            'category': category,
            'title': title,
            'subtitle': subtitle,
            'body': body,
            'accountId': accountId,
            'peer': peer,
            'messageId': messageId,
            'playSound': effectiveSound,
            'showOverlay': showOverlay,
          }) ??
          false;
      if (Platform.isMacOS && showOverlay && shown && !_nativeFloatingOverlayActive) {
        _nativeFloatingOverlayActive = true;
        notifyListeners();
      }
      return shown;
    } catch (_) {
      return false;
    }
  }

  void dismissExternalSystemNotification(String key) {
    if (kIsWeb || Platform.isLinux || Platform.isWindows) return;
    unawaited(
      _channel
          .invokeMethod('dismissNotification', {'key': key})
          .catchError((_) {}),
    );
  }

  void dismissAllExternalSystemNotifications() {
    _dismissAllNativeNotifications();
  }

  Future<void> _presentNativeSystemNotification(
    TelegramNotificationItem item,
  ) async {
    final headerTitle = item.count > 1
        ? '${item.accountName} · ${item.count} 条新消息'
        : item.accountName;
    await showExternalSystemNotification(
      key: item.key,
      category: 'telegram',
      title: item.title,
      subtitle: headerTitle,
      body: item.preview,
      accountId: item.accountId,
      peer: item.peer,
      messageId: item.message.id,
      playSound: _soundEnabled,
      showOverlay: true,
    );
  }

  bool _notifyScheduled = false;

  @override
  void notifyListeners() {
    if (_disposed) return;
    final phase = SchedulerBinding.instance.schedulerPhase;
    if (phase == SchedulerPhase.persistentCallbacks ||
        phase == SchedulerPhase.midFrameMicrotasks) {
      if (!_notifyScheduled) {
        _notifyScheduled = true;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          _notifyScheduled = false;
          if (!_disposed) {
            super.notifyListeners();
          }
        });
      }
      return;
    }
    super.notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    stop();
    _eventController.close();
    super.dispose();
  }
}
