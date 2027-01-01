import 'dart:convert';
import 'dart:typed_data';

enum WeChatBackendMode {
  /// Server-side `agent-wechat` (`wechat-daemon`) managed by `m3u8_server`.
  serverDaemon,

  /// Server-side reverse proxy to an `agent-wechat` Hub (`wx serve`).
  serverHub,
}

class WeChatServerInfo {
  final String backendMode; // "daemon" | "hub" | "unavailable"
  final String protocolVersion;
  final bool daemonAvailable;
  final String daemonPath;
  final bool hubEnabled;
  final String hubBaseUrl;
  final String hubAccountId;

  const WeChatServerInfo({
    this.backendMode = 'unavailable',
    this.protocolVersion = 'agent-wechat/4.18.0',
    this.daemonAvailable = false,
    this.daemonPath = '',
    this.hubEnabled = false,
    this.hubBaseUrl = '',
    this.hubAccountId = '',
  });

  factory WeChatServerInfo.fromJson(Map<String, dynamic> json) {
    return WeChatServerInfo(
      backendMode: (json['backendMode'] ?? 'unavailable').toString(),
      protocolVersion:
          (json['protocolVersion'] ?? 'agent-wechat/4.18.0').toString(),
      daemonAvailable: json['daemonAvailable'] == true,
      daemonPath: (json['daemonPath'] ?? '').toString(),
      hubEnabled: json['hubEnabled'] == true,
      hubBaseUrl: (json['hubBaseUrl'] ?? '').toString(),
      hubAccountId: (json['hubAccountId'] ?? '').toString(),
    );
  }
}

class WeChatServerAccount {
  final String id;
  final String name;
  final String username;
  final String nickname;

  const WeChatServerAccount({
    required this.id,
    required this.name,
    this.username = '',
    this.nickname = '',
  });

  String get displayName {
    if (nickname.trim().isNotEmpty) return nickname.trim();
    if (name.trim().isNotEmpty) return name.trim();
    return id;
  }

  factory WeChatServerAccount.fromJson(Map<String, dynamic> json) {
    return WeChatServerAccount(
      id: (json['id'] ?? '').toString(),
      name: (json['name'] ?? '').toString(),
      username: (json['username'] ?? '').toString(),
      nickname: (json['nickname'] ?? '').toString(),
    );
  }
}

enum WeChatAuthState {
  loggedOut,
  savedOffline,
  startingLogin,
  awaitingQrScan,
  qrScanned,
  awaitingPhoneApproval,
  authenticated,
  sessionExpired,
  loginExpired;

  static WeChatAuthState fromWire(String? raw) {
    switch ((raw ?? '').trim().toLowerCase()) {
      case 'saved_offline':
        return WeChatAuthState.savedOffline;
      case 'starting_login':
        return WeChatAuthState.startingLogin;
      case 'awaiting_qr_scan':
      case 'pending':
        return WeChatAuthState.awaitingQrScan;
      case 'qr_scanned':
      case 'scanned':
        return WeChatAuthState.qrScanned;
      case 'awaiting_phone_approval':
        return WeChatAuthState.awaitingPhoneApproval;
      case 'authenticated':
      case 'completed':
      case 'ready':
      case 'online':
        return WeChatAuthState.authenticated;
      case 'session_expired':
        return WeChatAuthState.sessionExpired;
      case 'login_expired':
      case 'expired':
        return WeChatAuthState.loginExpired;
      default:
        return WeChatAuthState.loggedOut;
    }
  }

  String get displayLabel {
    switch (this) {
      case WeChatAuthState.loggedOut:
        return '未登录';
      case WeChatAuthState.savedOffline:
        return '有已保存会话';
      case WeChatAuthState.startingLogin:
        return '正在初始化登录...';
      case WeChatAuthState.awaitingQrScan:
        return '等待手机扫码';
      case WeChatAuthState.qrScanned:
        return '已扫码，请在手机确认';
      case WeChatAuthState.awaitingPhoneApproval:
        return '请在手机端确认登录';
      case WeChatAuthState.authenticated:
        return '已连接';
      case WeChatAuthState.sessionExpired:
        return '会话已过期';
      case WeChatAuthState.loginExpired:
        return '二维码已过期';
    }
  }

  bool get isLoggedIn => this == WeChatAuthState.authenticated;

  bool get isLoginInProgress =>
      this == WeChatAuthState.startingLogin ||
      this == WeChatAuthState.awaitingQrScan ||
      this == WeChatAuthState.qrScanned ||
      this == WeChatAuthState.awaitingPhoneApproval;
}

class WeChatEngineStatus {
  final String protocolVersion;
  final WeChatAuthState authState;
  final bool hasSavedAccount;
  final String ownUsername;
  final String ownNickname;
  final int ownUin;
  final bool autoSyncEnabled;
  final int lastSyncAt;
  final String lastError;
  final int chatCount;
  final int contactCount;

  const WeChatEngineStatus({
    this.protocolVersion = 'agent-wechat/4.18.0',
    this.authState = WeChatAuthState.loggedOut,
    this.hasSavedAccount = false,
    this.ownUsername = '',
    this.ownNickname = '',
    this.ownUin = 0,
    this.autoSyncEnabled = false,
    this.lastSyncAt = 0,
    this.lastError = '',
    this.chatCount = 0,
    this.contactCount = 0,
  });

  String get ownDisplayName {
    if (ownNickname.trim().isNotEmpty) return ownNickname.trim();
    if (ownUsername.trim().isNotEmpty) return ownUsername.trim();
    return '微信用户';
  }

  factory WeChatEngineStatus.fromJson(Map<String, dynamic> json) {
    return WeChatEngineStatus(
      protocolVersion:
          (json['protocolVersion'] ?? 'agent-wechat/4.18.0').toString(),
      authState: WeChatAuthState.fromWire(json['authState']?.toString()),
      hasSavedAccount: json['hasSavedAccount'] == true,
      ownUsername: (json['ownUsername'] ?? '').toString(),
      ownNickname: (json['ownNickname'] ?? '').toString(),
      ownUin: int.tryParse('${json['ownUin'] ?? 0}') ?? 0,
      autoSyncEnabled: json['autoSyncEnabled'] == true,
      lastSyncAt: int.tryParse('${json['lastSyncAt'] ?? 0}') ?? 0,
      lastError: (json['lastError'] ?? '').toString(),
      chatCount: int.tryParse('${json['chatCount'] ?? 0}') ?? 0,
      contactCount: int.tryParse('${json['contactCount'] ?? 0}') ?? 0,
    );
  }
}

class WeChatContact {
  final String username;
  final String nickname;
  final String remark;
  final String alias;
  final String smallAvatarUrl;
  final String largeAvatarUrl;
  final bool isGroup;
  final bool isOfficialAccount;
  final String? avatarBase64;
  Uint8List? _cachedAvatarBytes;

  WeChatContact({
    required this.username,
    this.nickname = '',
    this.remark = '',
    this.alias = '',
    this.smallAvatarUrl = '',
    this.largeAvatarUrl = '',
    this.isGroup = false,
    this.isOfficialAccount = false,
    this.avatarBase64,
  });

  String get displayName {
    if (remark.trim().isNotEmpty) return remark.trim();
    if (nickname.trim().isNotEmpty) return nickname.trim();
    return username;
  }

  Uint8List? get avatarBytes {
    if (avatarBase64 == null || avatarBase64!.isEmpty) return null;
    if (_cachedAvatarBytes != null) return _cachedAvatarBytes;
    try {
      _cachedAvatarBytes = base64Decode(avatarBase64!);
      return _cachedAvatarBytes;
    } catch (_) {
      return null;
    }
  }

  factory WeChatContact.fromJson(Map<String, dynamic> json) {
    final uname =
        (json['username'] ?? json['id'] ?? json['wxid'] ?? '').toString();
    return WeChatContact(
      username: uname,
      nickname: (json['nickname'] ?? json['displayName'] ?? '').toString(),
      remark: (json['remark'] ?? '').toString(),
      alias: (json['alias'] ?? '').toString(),
      smallAvatarUrl: (json['smallAvatarUrl'] ?? '').toString(),
      largeAvatarUrl: (json['largeAvatarUrl'] ?? '').toString(),
      isGroup:
          json['isGroup'] == true ||
          uname.endsWith('@chatroom') ||
          uname.endsWith('@im.chatroom'),
      isOfficialAccount:
          json['isOfficialAccount'] == true || uname.startsWith('gh_'),
      avatarBase64: json['avatarBase64']?.toString(),
    );
  }
}

class WeChatChat {
  final String id;
  final String title;
  final bool isGroup;
  final bool isPinned;
  final int unreadCount;
  final String lastMessagePreview;
  final int lastMessageAt;
  final bool lastOutgoing;

  const WeChatChat({
    required this.id,
    required this.title,
    this.isGroup = false,
    this.isPinned = false,
    this.unreadCount = 0,
    this.lastMessagePreview = '',
    this.lastMessageAt = 0,
    this.lastOutgoing = false,
  });

  WeChatChat copyWith({
    String? title,
    bool? isGroup,
    bool? isPinned,
    int? unreadCount,
    String? lastMessagePreview,
    int? lastMessageAt,
    bool? lastOutgoing,
  }) {
    return WeChatChat(
      id: id,
      title: title ?? this.title,
      isGroup: isGroup ?? this.isGroup,
      isPinned: isPinned ?? this.isPinned,
      unreadCount: unreadCount ?? this.unreadCount,
      lastMessagePreview: lastMessagePreview ?? this.lastMessagePreview,
      lastMessageAt: lastMessageAt ?? this.lastMessageAt,
      lastOutgoing: lastOutgoing ?? this.lastOutgoing,
    );
  }

  factory WeChatChat.fromJson(Map<String, dynamic> json) {
    final id = (json['id'] ?? json['threadId'] ?? '').toString();
    final rawTitle =
        (json['title'] ?? json['name'] ?? json['displayName'] ?? id).toString();
    final lastTs = _parseUnixSeconds(
      json['lastMessageAt'] ?? json['updatedAt'] ?? json['timestamp'],
    );
    return WeChatChat(
      id: id,
      title: rawTitle.isEmpty ? id : rawTitle,
      isGroup:
          json['isGroup'] == true ||
          json['kind'] == 'group' ||
          id.endsWith('@chatroom') ||
          id.endsWith('@im.chatroom'),
      isPinned: json['isPinned'] == true || json['pinned'] == true,
      unreadCount: int.tryParse('${json['unreadCount'] ?? 0}') ?? 0,
      lastMessagePreview:
          (json['lastMessagePreview'] ?? json['preview'] ?? '').toString(),
      lastMessageAt: lastTs,
      lastOutgoing: json['lastOutgoing'] == true,
    );
  }
}

class WeChatMessage {
  final String id;
  final String peerId;
  final String? serverId;
  final int? serverSequence;
  final int localId;
  final String from;
  final String to;
  final String? senderId;
  final bool outgoing;
  final int messageType;
  final String kind;
  final String text;
  final String rawContent;
  final int createdAt;
  final String status;
  final bool recalled;
  final String? title;
  final String? description;
  final String? url;
  final String? quoteText;
  final String? quoteSender;
  final String? fileName;
  final int? durationMs;

  const WeChatMessage({
    required this.id,
    required this.peerId,
    this.serverId,
    this.serverSequence,
    this.localId = 0,
    this.from = '',
    this.to = '',
    this.senderId,
    this.outgoing = false,
    this.messageType = 1,
    this.kind = 'text',
    required this.text,
    this.rawContent = '',
    this.createdAt = 0,
    this.status = 'received',
    this.recalled = false,
    this.title,
    this.description,
    this.url,
    this.quoteText,
    this.quoteSender,
    this.fileName,
    this.durationMs,
  });

  WeChatMessage copyWith({
    bool? recalled,
    String? text,
    String? kind,
    String? status,
  }) {
    return WeChatMessage(
      id: id,
      peerId: peerId,
      serverId: serverId,
      serverSequence: serverSequence,
      localId: localId,
      from: from,
      to: to,
      senderId: senderId,
      outgoing: outgoing,
      messageType: messageType,
      kind: kind ?? this.kind,
      text: text ?? this.text,
      rawContent: rawContent,
      createdAt: createdAt,
      status: status ?? this.status,
      recalled: recalled ?? this.recalled,
      title: title,
      description: description,
      url: url,
      quoteText: quoteText,
      quoteSender: quoteSender,
      fileName: fileName,
      durationMs: durationMs,
    );
  }

  factory WeChatMessage.fromJson(Map<String, dynamic> json) {
    final peerId = (json['peerId'] ?? json['threadId'] ?? '').toString();
    final kind = (json['kind'] ?? json['type'] ?? 'text').toString();
    final text =
        (json['text'] ?? json['body'] ?? json['content'] ?? '').toString();
    return WeChatMessage(
      id: (json['id'] ?? '').toString(),
      peerId: peerId,
      serverId: json['serverId']?.toString(),
      serverSequence: int.tryParse('${json['serverSequence'] ?? ''}'),
      localId: int.tryParse('${json['localId'] ?? 0}') ?? 0,
      from: (json['from'] ?? json['senderId'] ?? '').toString(),
      to: (json['to'] ?? peerId).toString(),
      senderId: json['senderId']?.toString(),
      outgoing:
          json['outgoing'] == true ||
          json['direction'] == 'outgoing' ||
          json['isOutgoing'] == true,
      messageType: int.tryParse('${json['messageType'] ?? 1}') ?? 1,
      kind: kind,
      text: text,
      rawContent: (json['rawContent'] ?? '').toString(),
      createdAt: _parseUnixSeconds(json['createdAt'] ?? json['timestamp']),
      status: (json['status'] ?? 'received').toString(),
      recalled: json['recalled'] == true || json['revoked'] == true,
      title: json['title']?.toString(),
      description: json['description']?.toString(),
      url: json['url']?.toString(),
      quoteText: json['quoteText']?.toString(),
      quoteSender: json['quoteSender']?.toString(),
      fileName: json['fileName']?.toString(),
      durationMs: int.tryParse('${json['durationMs'] ?? ''}'),
    );
  }
}

class WeChatRoomMember {
  final String username;
  final String nickname;
  final String roomDisplayName;

  const WeChatRoomMember({
    required this.username,
    this.nickname = '',
    this.roomDisplayName = '',
  });

  String get displayName {
    if (roomDisplayName.trim().isNotEmpty) return roomDisplayName.trim();
    if (nickname.trim().isNotEmpty) return nickname.trim();
    return username;
  }

  factory WeChatRoomMember.fromJson(Map<String, dynamic> json) {
    return WeChatRoomMember(
      username: (json['username'] ?? '').toString(),
      nickname: (json['nickname'] ?? '').toString(),
      roomDisplayName: (json['roomDisplayName'] ?? '').toString(),
    );
  }
}

class WeChatRoomRoster {
  final String roomId;
  final int version;
  final String? owner;
  final List<WeChatRoomMember> members;

  const WeChatRoomRoster({
    required this.roomId,
    this.version = 0,
    this.owner,
    this.members = const [],
  });

  factory WeChatRoomRoster.fromJson(Map<String, dynamic> json) {
    final rawMembers = json['members'];
    final members = <WeChatRoomMember>[];
    if (rawMembers is List) {
      for (final item in rawMembers) {
        if (item is Map<String, dynamic>) {
          members.add(WeChatRoomMember.fromJson(item));
        } else if (item is Map) {
          members.add(
            WeChatRoomMember.fromJson(Map<String, dynamic>.from(item)),
          );
        }
      }
    }
    return WeChatRoomRoster(
      roomId: (json['roomId'] ?? '').toString(),
      version: int.tryParse('${json['version'] ?? 0}') ?? 0,
      owner: json['owner']?.toString(),
      members: members,
    );
  }
}

class WeChatHubAccount {
  final String id;
  final String alias;
  final String state;
  final String ownUsername;
  final String ownNickname;

  const WeChatHubAccount({
    required this.id,
    this.alias = '',
    this.state = '',
    this.ownUsername = '',
    this.ownNickname = '',
  });

  String get displayName {
    if (alias.trim().isNotEmpty) return alias.trim();
    if (ownNickname.trim().isNotEmpty) return ownNickname.trim();
    return id;
  }

  factory WeChatHubAccount.fromJson(Map<String, dynamic> json) {
    return WeChatHubAccount(
      id: (json['id'] ?? '').toString(),
      alias: (json['alias'] ?? '').toString(),
      state: (json['state'] ?? json['status'] ?? '').toString(),
      ownUsername: (json['username'] ?? json['ownUsername'] ?? '').toString(),
      ownNickname: (json['nickname'] ?? json['displayName'] ?? '').toString(),
    );
  }
}

int _parseUnixSeconds(dynamic raw) {
  if (raw == null) return 0;
  if (raw is int) {
    return raw > 100000000000 ? raw ~/ 1000 : raw;
  }
  if (raw is num) {
    final v = raw.toInt();
    return v > 100000000000 ? v ~/ 1000 : v;
  }
  final s = raw.toString().trim();
  final parsedInt = int.tryParse(s);
  if (parsedInt != null) {
    return parsedInt > 100000000000 ? parsedInt ~/ 1000 : parsedInt;
  }
  final dt = DateTime.tryParse(s);
  if (dt != null) {
    return dt.millisecondsSinceEpoch ~/ 1000;
  }
  return 0;
}
