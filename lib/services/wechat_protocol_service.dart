import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../models/wechat_models.dart';
import 'api_client.dart';

/// Server-backed WeChat client service powered by `m3u8_server`'s `/api/wechat/*`
/// endpoints (which host `thisnick/agent-wechat`'s `wechat-protocol` engine via
/// `wechat-daemon` or optional server-side `wx serve` Hub proxy).
class WeChatProtocolService extends ChangeNotifier {
  WeChatProtocolService._();
  static final WeChatProtocolService instance = WeChatProtocolService._();

  ApiClient? _api;
  http.Client? _sseClient;
  StreamSubscription<String>? _sseSub;
  Timer? _sseReconnectTimer;
  String _sseAccountId = '';

  bool _initialized = false;
  bool _busy = false;
  bool _syncing = false;
  String _errorMessage = '';
  String _noticeMessage = '';

  WeChatServerInfo _serverInfo = const WeChatServerInfo();
  List<WeChatServerAccount> _accounts = [];
  String _activeAccountId = 'default';
  WeChatEngineStatus _status = const WeChatEngineStatus();

  bool _hubHasToken = false;
  Uint8List? _qrPngBytes;
  int _qrExpiresAt = 0;

  final Map<String, WeChatContact> _contacts = {};
  final Map<String, WeChatChat> _chats = {};
  final Map<String, List<WeChatMessage>> _messages = {};
  final Map<String, WeChatRoomRoster> _roomRosters = {};
  String? _selectedChatId;

  // Getters
  bool get initialized => _initialized;
  bool get busy => _busy;
  bool get syncing => _syncing;
  String get errorMessage => _errorMessage;
  String get noticeMessage => _noticeMessage;
  WeChatServerInfo get serverInfo => _serverInfo;
  bool get hubHasToken => _hubHasToken;
  List<WeChatServerAccount> get accounts => List.unmodifiable(_accounts);
  String get activeAccountId => _activeAccountId;
  WeChatEngineStatus get status => _status;
  Uint8List? get qrPngBytes => _qrPngBytes;
  int get qrExpiresAt => _qrExpiresAt;
  String? get selectedChatId => _selectedChatId;

  List<WeChatChat> get chats {
    final list = _chats.values.toList();
    list.sort((a, b) {
      if (a.isPinned != b.isPinned) return a.isPinned ? -1 : 1;
      final tCmp = b.lastMessageAt.compareTo(a.lastMessageAt);
      if (tCmp != 0) return tCmp;
      return a.title.compareTo(b.title);
    });
    return list;
  }

  List<WeChatContact> get contacts {
    final list = _contacts.values.toList();
    list.sort((a, b) {
      if (a.isGroup != b.isGroup) return a.isGroup ? 1 : -1;
      return a.displayName.compareTo(b.displayName);
    });
    return list;
  }

  int get totalUnreadCount {
    var total = 0;
    for (final c in _chats.values) {
      total += c.unreadCount;
    }
    return total;
  }

  WeChatContact? contactFor(String username) => _contacts[username];
  WeChatRoomRoster? roomRosterFor(String roomId) => _roomRosters[roomId];
  List<WeChatMessage> messagesFor(String chatId) =>
      List.unmodifiable(_messages[chatId] ?? const []);

  String displayNameFor(String username) {
    final contact = _contacts[username];
    if (contact != null) return contact.displayName;
    final chat = _chats[username];
    if (chat != null && chat.title.isNotEmpty) return chat.title;
    switch (username) {
      case 'filehelper':
        return '文件传输助手';
      case 'weixin':
        return '微信团队';
      default:
        return username;
    }
  }

  void attachApiClient(ApiClient api) {
    _api = api;
  }

  Future<void> ensureInitialized({ApiClient? api}) async {
    if (api != null) _api = api;
    if (_initialized && _api != null) return;
    _initialized = true;
    await refreshAll();
  }

  void clearAlerts() {
    _errorMessage = '';
    _noticeMessage = '';
    notifyListeners();
  }

  Future<void> refreshAll() async {
    final api = _api;
    if (api == null) return;
    _errorMessage = '';
    try {
      final accRes = await api.fetchWeChatAccounts();
      final rawAccs = accRes['accounts'];
      if (rawAccs is List) {
        _accounts =
            rawAccs
                .whereType<Map>()
                .map(
                  (m) =>
                      WeChatServerAccount.fromJson(Map<String, dynamic>.from(m)),
                )
                .toList();
      }
      final active = (accRes['active_id'] ?? '').toString();
      if (active.isNotEmpty) _activeAccountId = active;

      final statusRes = await api.fetchWeChatStatus(accountId: _activeAccountId);
      if (statusRes['server'] is Map) {
        _serverInfo = WeChatServerInfo.fromJson(
          Map<String, dynamic>.from(statusRes['server'] as Map),
        );
      }
      if (statusRes['status'] is Map) {
        _status = WeChatEngineStatus.fromJson(
          Map<String, dynamic>.from(statusRes['status'] as Map),
        );
      }

      try {
        final hubCfg = await api.fetchWeChatHubConfig();
        _hubHasToken = hubCfg['has_token'] == true;
      } catch (_) {}

      if (_serverInfo.daemonAvailable && !_serverInfo.hubEnabled) {
        await refreshState();
        _startEventStream();
      }
    } catch (e) {
      _errorMessage = e.toString().replaceFirst('ApiException: ', '');
    } finally {
      notifyListeners();
    }
  }

  Future<void> refreshState() async {
    final api = _api;
    if (api == null) return;
    try {
      final res = await api.fetchWeChatState(accountId: _activeAccountId);
      if (res['status'] is Map) {
        _status = WeChatEngineStatus.fromJson(
          Map<String, dynamic>.from(res['status'] as Map),
        );
      }
      final rawContacts = res['contacts'];
      if (rawContacts is List) {
        _contacts.clear();
        for (final item in rawContacts) {
          if (item is Map) {
            final c = WeChatContact.fromJson(Map<String, dynamic>.from(item));
            _contacts[c.username] = c;
          }
        }
      }
      final rawChats = res['chats'];
      if (rawChats is List) {
        _chats.clear();
        for (final item in rawChats) {
          if (item is Map) {
            final chat = WeChatChat.fromJson(Map<String, dynamic>.from(item));
            _chats[chat.id] = chat;
          }
        }
      }
      final rawMsgs = res['messages'];
      if (rawMsgs is Map) {
        rawMsgs.forEach((key, value) {
          if (value is List) {
            _messages[key.toString()] =
                value
                    .whereType<Map>()
                    .map(
                      (m) => WeChatMessage.fromJson(Map<String, dynamic>.from(m)),
                    )
                    .toList();
          }
        });
      }
      notifyListeners();
    } catch (e) {
      _errorMessage = e.toString().replaceFirst('ApiException: ', '');
      notifyListeners();
    }
  }

  Future<void> createAccount(String name) async {
    final api = _api;
    if (api == null) return;
    _busy = true;
    _errorMessage = '';
    notifyListeners();
    try {
      final created = await api.createWeChatAccount(name);
      final id = (created['id'] ?? '').toString();
      if (id.isNotEmpty) {
        await api.setActiveWeChatAccount(id);
        _activeAccountId = id;
      }
      await refreshAll();
      _noticeMessage = '已创建微信账号';
    } catch (e) {
      _errorMessage = e.toString();
    } finally {
      _busy = false;
      notifyListeners();
    }
  }

  Future<void> switchAccount(String accountId) async {
    final api = _api;
    if (api == null || accountId == _activeAccountId) return;
    _busy = true;
    _errorMessage = '';
    _qrPngBytes = null;
    _chats.clear();
    _messages.clear();
    _contacts.clear();
    _roomRosters.clear();
    _selectedChatId = null;
    notifyListeners();
    try {
      await api.setActiveWeChatAccount(accountId);
      _activeAccountId = accountId;
      await refreshAll();
    } catch (e) {
      _errorMessage = e.toString();
    } finally {
      _busy = false;
      notifyListeners();
    }
  }

  Future<void> deleteAccount(String accountId) async {
    final api = _api;
    if (api == null) return;
    _busy = true;
    _errorMessage = '';
    notifyListeners();
    try {
      await api.deleteWeChatAccount(accountId);
      await refreshAll();
      _noticeMessage = '已删除该账号';
    } catch (e) {
      _errorMessage = e.toString();
    } finally {
      _busy = false;
      notifyListeners();
    }
  }

  Future<void> saveServerHubConfig({
    required bool enabled,
    required String baseUrl,
    required String token,
    String accountId = '',
  }) async {
    final api = _api;
    if (api == null) return;
    _busy = true;
    _errorMessage = '';
    notifyListeners();
    try {
      await api.saveWeChatHubConfig(
        enabled: enabled,
        baseUrl: baseUrl,
        token: token,
        accountId: accountId,
      );
      await refreshAll();
      _noticeMessage = '已保存服务端 Hub 配置';
    } catch (e) {
      _errorMessage = e.toString();
    } finally {
      _busy = false;
      notifyListeners();
    }
  }

  Future<void> selectChat(String? chatId) async {
    _selectedChatId = chatId;
    if (chatId == null) {
      notifyListeners();
      return;
    }
    final existing = _chats[chatId];
    if (existing != null && existing.unreadCount > 0) {
      _chats[chatId] = existing.copyWith(unreadCount: 0);
    }
    notifyListeners();

    final api = _api;
    if (api == null) return;
    try {
      await api.markWeChatChatRead(accountId: _activeAccountId, chatId: chatId);
      final res = await api.fetchWeChatMessages(
        accountId: _activeAccountId,
        chatId: chatId,
      );
      final raw = res['messages'];
      if (raw is List) {
        _messages[chatId] =
            raw
                .whereType<Map>()
                .map((m) => WeChatMessage.fromJson(Map<String, dynamic>.from(m)))
                .toList();
        notifyListeners();
      }
    } catch (_) {}
  }

  void openChatWithContact(WeChatContact contact) {
    _contacts[contact.username] = contact;
    _chats.putIfAbsent(
      contact.username,
      () => WeChatChat(
        id: contact.username,
        title: contact.displayName,
        isGroup: contact.isGroup,
        isPinned: contact.username == 'filehelper',
      ),
    );
    unawaited(selectChat(contact.username));
  }

  Future<void> startQrLogin() async {
    final api = _api;
    if (api == null) return;
    _errorMessage = '';
    _noticeMessage = '';
    _busy = true;
    notifyListeners();
    try {
      final data = await api.startWeChatQrLogin(accountId: _activeAccountId);
      final b64 = data['qrPngBase64']?.toString();
      if (b64 != null && b64.isNotEmpty) {
        _qrPngBytes = base64Decode(b64);
      }
      _qrExpiresAt = int.tryParse('${data['expiresAt'] ?? 0}') ?? 0;
      _noticeMessage = '请使用手机微信扫描二维码（服务端托管会话）';
      _startEventStream();
    } catch (e) {
      _errorMessage = e.toString();
    } finally {
      _busy = false;
      notifyListeners();
    }
  }

  Future<void> startSavedDeviceLogin() async {
    final api = _api;
    if (api == null) return;
    _errorMessage = '';
    _noticeMessage = '';
    _busy = true;
    notifyListeners();
    try {
      await api.startWeChatSavedDeviceLogin(accountId: _activeAccountId);
      _noticeMessage = '已发送确认请求，请在手机微信上确认登录';
      _startEventStream();
    } catch (e) {
      _errorMessage = e.toString();
    } finally {
      _busy = false;
      notifyListeners();
    }
  }

  Future<void> resumeSavedAccount() async {
    final api = _api;
    if (api == null) return;
    _errorMessage = '';
    _noticeMessage = '';
    _busy = true;
    notifyListeners();
    try {
      await api.resumeWeChatAccount(accountId: _activeAccountId);
      await refreshState();
      _startEventStream();
      _noticeMessage = '已恢复服务端微信会话';
    } catch (e) {
      _errorMessage = e.toString();
    } finally {
      _busy = false;
      notifyListeners();
    }
  }

  Future<void> cancelLogin() async {
    final api = _api;
    _qrPngBytes = null;
    _qrExpiresAt = 0;
    if (api != null) {
      try {
        await api.cancelWeChatLogin(accountId: _activeAccountId);
      } catch (_) {}
    }
    notifyListeners();
  }

  Future<void> syncNow() async {
    final api = _api;
    if (api == null) return;
    _syncing = true;
    _errorMessage = '';
    notifyListeners();
    try {
      final res = await api.syncWeChat(accountId: _activeAccountId);
      final n = int.tryParse('${res['newMessages'] ?? 0}') ?? 0;
      await refreshState();
      _noticeMessage = n > 0 ? '同步完成，新增 $n 条消息' : '已是最新消息';
    } catch (e) {
      _errorMessage = e.toString();
    } finally {
      _syncing = false;
      notifyListeners();
    }
  }

  Future<void> initContacts() async {
    final api = _api;
    if (api == null) return;
    _syncing = true;
    _errorMessage = '';
    notifyListeners();
    try {
      final res = await api.initWeChatContacts(accountId: _activeAccountId);
      await refreshState();
      final count = int.tryParse('${res['hydrated'] ?? 0}') ?? 0;
      _noticeMessage = '联系人已刷新（已获取 $count 位详情）';
    } catch (e) {
      _errorMessage = e.toString();
    } finally {
      _syncing = false;
      notifyListeners();
    }
  }

  Future<WeChatRoomRoster?> lookupRoom(String roomId) async {
    final api = _api;
    if (api == null) return null;
    try {
      final res = await api.fetchWeChatRoomRoster(
        accountId: _activeAccountId,
        roomId: roomId,
      );
      final roster = WeChatRoomRoster.fromJson(res);
      _roomRosters[roomId] = roster;
      notifyListeners();
      return roster;
    } catch (e) {
      _errorMessage = e.toString();
      notifyListeners();
      return null;
    }
  }

  Future<bool> sendText(String chatId, String text) async {
    final api = _api;
    if (api == null || text.trim().isEmpty) return false;
    _errorMessage = '';
    try {
      final res = await api.sendWeChatText(
        accountId: _activeAccountId,
        chatId: chatId,
        text: text,
      );
      if (res['message'] is Map) {
        _upsertMessage(
          WeChatMessage.fromJson(Map<String, dynamic>.from(res['message'] as Map)),
          markRead: true,
        );
        notifyListeners();
      }
      return true;
    } catch (e) {
      _errorMessage = e.toString();
      notifyListeners();
      return false;
    }
  }

  Future<bool> recallMessage(WeChatMessage msg) async {
    final api = _api;
    if (api == null || msg.serverId == null || msg.serverId!.isEmpty) {
      _errorMessage = '该消息缺少服务端 ID，暂无法撤回';
      notifyListeners();
      return false;
    }
    try {
      final res = await api.recallWeChatMessage(
        accountId: _activeAccountId,
        chatId: msg.peerId,
        serverId: msg.serverId!,
        localId: msg.localId > 0 ? msg.localId : 1,
        createdAt: msg.createdAt,
      );
      if (res['accepted'] == true) {
        final list = _messages[msg.peerId];
        if (list != null) {
          final idx = list.indexWhere((m) => m.id == msg.id);
          if (idx >= 0) {
            list[idx] = list[idx].copyWith(
              recalled: true,
              text: '你撤回了一条消息',
              kind: 'system',
            );
          }
        }
        _noticeMessage = '已撤回消息';
        notifyListeners();
        return true;
      }
      return false;
    } catch (e) {
      _errorMessage = e.toString();
      notifyListeners();
      return false;
    }
  }

  Future<void> logout() async {
    final api = _api;
    if (api == null) return;
    _busy = true;
    _errorMessage = '';
    _qrPngBytes = null;
    notifyListeners();
    try {
      await api.logoutWeChat(accountId: _activeAccountId);
      _chats.clear();
      _messages.clear();
      _contacts.clear();
      _roomRosters.clear();
      _selectedChatId = null;
      await refreshAll();
      _noticeMessage = '已退出微信登录';
    } catch (e) {
      _errorMessage = e.toString();
    } finally {
      _busy = false;
      notifyListeners();
    }
  }

  Future<void> forgetLocalAccount() async {
    final api = _api;
    if (api == null) return;
    _busy = true;
    notifyListeners();
    try {
      await api.forgetWeChatAccount(accountId: _activeAccountId);
      _chats.clear();
      _messages.clear();
      _contacts.clear();
      _roomRosters.clear();
      _selectedChatId = null;
      _qrPngBytes = null;
      await refreshAll();
      _noticeMessage = '已清除服务端该账号凭据与缓存';
    } catch (e) {
      _errorMessage = e.toString();
    } finally {
      _busy = false;
      notifyListeners();
    }
  }

  void _startEventStream() {
    final api = _api;
    if (api == null) return;
    if (_sseSub != null && _sseAccountId == _activeAccountId) return;
    _stopEventStream();
    _sseAccountId = _activeAccountId;

    final client = http.Client();
    _sseClient = client;
    final uri = api.buildWeChatEventsUri(accountId: _activeAccountId);
    final req = http.Request('GET', uri)..headers.addAll(api.authHeaders);

    unawaited(() async {
      try {
        final streamed = await client.send(req);
        if (streamed.statusCode != 200) {
          _scheduleSseReconnect();
          return;
        }
        _sseSub = streamed.stream
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .listen(
              (line) {
                if (!line.startsWith('data:')) return;
                final payload = line.substring(5).trim();
                if (payload.isEmpty || payload == '{}') return;
                try {
                  final decoded = jsonDecode(payload);
                  if (decoded is Map) {
                    _handleServerEvent(Map<String, dynamic>.from(decoded));
                  }
                } catch (_) {}
              },
              onDone: _scheduleSseReconnect,
              onError: (_) => _scheduleSseReconnect(),
            );
      } catch (_) {
        _scheduleSseReconnect();
      }
    }());
  }

  void _scheduleSseReconnect() {
    _sseReconnectTimer?.cancel();
    _sseSub = null;
    _sseClient?.close();
    _sseClient = null;
    if (!_initialized) return;
    _sseReconnectTimer = Timer(
      const Duration(seconds: 4),
      () => _startEventStream(),
    );
  }

  void _stopEventStream() {
    _sseReconnectTimer?.cancel();
    _sseReconnectTimer = null;
    _sseSub?.cancel();
    _sseSub = null;
    _sseClient?.close();
    _sseClient = null;
    _sseAccountId = '';
  }

  void _handleServerEvent(Map<String, dynamic> envelope) {
    final evAccountId = (envelope['accountId'] ?? '').toString();
    if (evAccountId.isNotEmpty && evAccountId != _activeAccountId) return;
    final evName = (envelope['event'] ?? '').toString();
    final rawData = envelope['data'];
    if (rawData is! Map) return;
    final data = Map<String, dynamic>.from(rawData);

    var changed = true;
    switch (evName) {
      case 'state':
        _status = WeChatEngineStatus.fromJson(data);
        if (_status.authState == WeChatAuthState.authenticated) {
          _qrPngBytes = null;
          _qrExpiresAt = 0;
        }
        break;
      case 'login_status':
        final st = (data['status'] ?? '').toString();
        if (st == 'completed') {
          _qrPngBytes = null;
          _qrExpiresAt = 0;
          _noticeMessage = '微信登录成功';
          _errorMessage = '';
          unawaited(refreshAll());
        } else if (st == 'scanned') {
          _noticeMessage = '已扫码，请在手机微信上确认登录';
        } else if (st == 'expired') {
          _errorMessage = '二维码已过期，请重新获取';
        } else if (st == 'rejected') {
          _qrPngBytes = null;
          _errorMessage = '手机端已拒绝登录';
        } else if (st == 'cancelled') {
          _qrPngBytes = null;
          _noticeMessage = '已取消登录';
        } else if (st == 'error') {
          _qrPngBytes = null;
          _errorMessage = (data['error'] ?? '登录失败').toString();
        }
        break;
      case 'messages':
        final rawMsgs = data['messages'];
        if (rawMsgs is List) {
          for (final item in rawMsgs) {
            if (item is Map) {
              _upsertMessage(
                WeChatMessage.fromJson(Map<String, dynamic>.from(item)),
                markRead: _selectedChatId == item['peerId']?.toString(),
              );
            }
          }
        }
        final rawChat = data['chat'];
        if (rawChat is Map) {
          final c = WeChatChat.fromJson(Map<String, dynamic>.from(rawChat));
          _chats[c.id] = c;
        }
        break;
      case 'contacts':
        final rawContacts = data['contacts'];
        if (rawContacts is List) {
          for (final item in rawContacts) {
            if (item is Map) {
              final c = WeChatContact.fromJson(Map<String, dynamic>.from(item));
              _contacts[c.username] = c;
              final existing = _chats[c.username];
              if (existing != null) {
                _chats[c.username] = existing.copyWith(title: c.displayName);
              }
            }
          }
        }
        break;
      default:
        changed = false;
    }
    if (changed) notifyListeners();
  }

  void _upsertMessage(WeChatMessage msg, {bool markRead = false}) {
    final list = _messages.putIfAbsent(msg.peerId, () => <WeChatMessage>[]);
    final exists = list.any(
      (m) =>
          m.id == msg.id ||
          (msg.serverId != null &&
              msg.serverId!.isNotEmpty &&
              m.serverId == msg.serverId),
    );
    if (!exists) {
      list.add(msg);
      list.sort((a, b) => a.createdAt.compareTo(b.createdAt));
    }
    final title = displayNameFor(msg.peerId);
    final existing = _chats[msg.peerId];
    if (existing == null) {
      _chats[msg.peerId] = WeChatChat(
        id: msg.peerId,
        title: title,
        isGroup:
            msg.peerId.endsWith('@chatroom') ||
            msg.peerId.endsWith('@im.chatroom'),
        isPinned: msg.peerId == 'filehelper',
        unreadCount: (!msg.outgoing && !markRead) ? 1 : 0,
        lastMessagePreview: msg.text,
        lastMessageAt: msg.createdAt,
        lastOutgoing: msg.outgoing,
      );
    } else if (msg.createdAt >= existing.lastMessageAt) {
      _chats[msg.peerId] = existing.copyWith(
        title: title,
        lastMessagePreview: msg.text,
        lastMessageAt: msg.createdAt,
        lastOutgoing: msg.outgoing,
        unreadCount:
            markRead
                ? 0
                : (!msg.outgoing
                    ? existing.unreadCount + 1
                    : existing.unreadCount),
      );
    }
  }

  @override
  void dispose() {
    _stopEventStream();
    super.dispose();
  }
}
