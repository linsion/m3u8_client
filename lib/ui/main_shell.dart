import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' show max, min;
import 'dart:ui';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../models/models.dart';
import '../services/app_update_service.dart';
import '../services/local_115_direct_service.dart';
import '../services/mydouyin_service.dart';
import '../services/peer_mesh_service.dart';
import '../services/proxy_routing_service.dart';
import '../services/tv_platform_service.dart';
import '../services/wechat_protocol_service.dart';
import '../state/app_state.dart';
import 'screens/downloads_screen.dart';
import 'screens/library_history_screen.dart';
import 'screens/live_tv_screen.dart';
import 'screens/login_screen.dart';
import 'screens/media_library_screen.dart';
import 'screens/mydouyin_screen.dart';
import 'screens/peer_mesh_screen.dart';
import 'screens/proxy_server_screen.dart';
import 'screens/settings_screen.dart';
import 'screens/telegram_screen.dart';
import 'screens/terminal_screen.dart';
import 'screens/vod_detail_player_screen.dart';
import 'screens/vod_home_screen.dart';
import 'screens/wechat_screen.dart';
import 'theme.dart';
import 'widgets/app_brand_logo.dart';
import 'widgets/app_update_dialog.dart';
import 'widgets/cloud_music_player.dart';
import 'widgets/mobile_edge_swipe_back.dart';
import 'widgets/source_picker_sheet.dart';
import 'widgets/video_115_accelerate_button.dart';
import 'widgets/video_download_speed_badge.dart';
import 'widgets/video_proxy_node_selector.dart';
import 'widgets/tv_ink_well.dart';

class MainShell extends StatefulWidget {
  final AppState appState;

  const MainShell({super.key, required this.appState});

  @override
  State<MainShell> createState() => _MainShellState();
}

class _MainShellState extends State<MainShell> with WidgetsBindingObserver {
  int _selectedIndex = 0;
  int _lastPrimaryTabIndex = 0;
  final List<int> _tabHistory = <int>[0];
  bool _isSidebarCollapsed = false;
  bool _isMobileSidebarOpen = false;
  final TextEditingController _searchController = TextEditingController();
  String? _lastSniffedClipboardUrl;
  Timer? _backDedupTimer;
  bool _isExitDialogShowing = false;
  Offset? _tgNotifManualPosition;
  Offset? _peerNotifManualPosition;
  bool _isMiniPlayerMinimized = false;
  Timer? _startupUpdateCheckTimer;
  final GlobalKey _sidebarContainerKey = GlobalKey();
  final Map<int, FocusNode> _sidebarTabFocusNodes = {
    for (int i = 0; i <= 12; i++) i: FocusNode(debugLabel: 'SidebarTab_$i'),
  };

  static bool _isUtilityTab(int index) => index == 6 || index == 8;

  String _tabDisplayName(int index, {bool short = false}) {
    return widget.appState.navTitleForTab(index, short: short);
  }

  ({IconData icon, IconData activeIcon, int badgeCount, String subtitle})
      _navMetaForTab(int index, AppState state) {
    final proxyEnabled = state.proxyService.proxyEnabled;
    final activeProxy = state.proxyService.activeNode;
    return switch (index) {
      0 => (
        icon: Icons.home_filled,
        activeIcon: Icons.video_library_rounded,
        badgeCount: 0,
        subtitle: '浏览点播电影、剧集、综艺、动漫',
      ),
      1 => (
        icon: Icons.live_tv_rounded,
        activeIcon: Icons.live_tv_rounded,
        badgeCount: 0,
        subtitle: '观看央视、卫视及全球 IPTV 直播',
      ),
      2 => (
        icon: Icons.download_for_offline_outlined,
        activeIcon: Icons.downloading_rounded,
        badgeCount: state.activeTasksCount,
        subtitle: state.activeTasksCount > 0
            ? '${state.activeTasksCount} 个任务下载中'
            : '管理 M3U8 缓存与嗅探',
      ),
      3 => (
        icon: Icons.folder_copy_outlined,
        activeIcon: Icons.folder_copy_rounded,
        badgeCount: 0,
        subtitle: '已下载与云端归档视频',
      ),
      4 => (
        icon: Icons.bookmarks_outlined,
        activeIcon: Icons.bookmarks_rounded,
        badgeCount: 0,
        subtitle: '${state.history.length} 条记录 · ${state.favorites.length} 收藏',
      ),
      5 => (
        icon: Icons.send_rounded,
        activeIcon: Icons.forum_rounded,
        badgeCount: state.telegramNotifications.totalUnreadNotificationCount,
        subtitle: '收发 Telegram 消息、相册与视频',
      ),
      6 => (
        icon: Icons.swap_horiz_rounded,
        activeIcon: Icons.bolt_rounded,
        badgeCount: 0,
        subtitle: proxyEnabled
            ? (activeProxy?.displayTitle ?? '代理已开启')
            : '点击管理节点与分流',
      ),
      7 => (
        icon: Icons.terminal_rounded,
        activeIcon: Icons.terminal_rounded,
        badgeCount: 0,
        subtitle: '远程 SSH / Shell 控制台',
      ),
      8 => (
        icon: Icons.settings_outlined,
        activeIcon: Icons.settings_rounded,
        badgeCount: AppUpdateService.instance.shouldShowBadge ? 1 : 0,
        subtitle: '片源 · 播放器 · 去广告设置',
      ),
      9 => (
        icon: Icons.album_rounded,
        activeIcon: Icons.album_rounded,
        badgeCount: 0,
        subtitle: '开源无损音源 · 115/AList/压缩包',
      ),
      10 => (
        icon: Icons.hub_rounded,
        activeIcon: Icons.hub_rounded,
        badgeCount: PeerMeshService.instance.unreadMessageCount +
            PeerMeshService.instance.unreadRemoteClipboardCount,
        subtitle: '远程桌面 · 传文件 · 跨端消息',
      ),
      11 => (
        icon: Icons.wechat_rounded,
        activeIcon: Icons.wechat_rounded,
        badgeCount: WeChatProtocolService.instance.totalUnreadCount,
        subtitle: 'agent-wechat 原生协议',
      ),
      12 => (
        icon: Icons.video_library_rounded,
        activeIcon: Icons.video_library_rounded,
        badgeCount: 0,
        subtitle: '抖音 · 红果 · B站 · YouTube · 小说',
      ),
      _ => (
        icon: Icons.home_filled,
        activeIcon: Icons.home_filled,
        badgeCount: 0,
        subtitle: '',
      ),
    };
  }

  Future<void> _openNavBarCustomizeDialog(AppState state) async {
    await showDialog<void>(
      context: context,
      builder: (_) => AppNavBarCustomizeDialog(appState: state),
    );
  }

  int _resolvePreviousTabIndex() {
    for (var i = _tabHistory.length - 1; i >= 0; i--) {
      final candidate = _tabHistory[i];
      if (candidate != _selectedIndex) {
        return candidate;
      }
    }
    if (_lastPrimaryTabIndex != _selectedIndex) {
      return _lastPrimaryTabIndex;
    }
    return 0;
  }

  void _navigateBackToPreviousTab() {
    while (_tabHistory.isNotEmpty && _tabHistory.last == _selectedIndex) {
      _tabHistory.removeLast();
    }
    int target;
    if (_tabHistory.isNotEmpty) {
      target = _tabHistory.last;
    } else if (_lastPrimaryTabIndex != _selectedIndex) {
      target = _lastPrimaryTabIndex;
      _tabHistory.add(target);
    } else {
      target = 0;
      _tabHistory.add(0);
    }
    _selectTab(target, recordHistory: false);
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.appState.onNavigateToTab = (idx) {
      if (mounted) {
        _selectTab(idx);
      }
    };
    widget.appState.onNavigateToTelegramTab = () {
      if (mounted) {
        _selectTab(5);
      }
    };
    final mesh = PeerMeshService.instance;
    mesh.addListener(_onPeerMeshUpdated);
    WeChatProtocolService.instance.addListener(_onWeChatUpdated);
    MyDouyinService.instance.bindServerApi(widget.appState.api);
    NativeUtilsChannelHub.addListener(_handleGlobalNativeDropCall);
    mesh.getServerApi = () => widget.appState.api;
    mesh.getActiveTabIndex = () => _selectedIndex;
    mesh.getActiveTabName = () => _tabDisplayName(_selectedIndex);
    mesh.getNowPlayingTitle =
        () => widget.appState.miniPlayerSession?.title ?? '';
    mesh.getIsPlaying = () => widget.appState.miniPlayerSession != null;
    mesh.getIsTvMode = () => widget.appState.tvMode;
    mesh.onIncomingToastNotification = (msg) {
      final tgNotif = widget.appState.telegramNotifications;
      if (!tgNotif.systemNotificationsEnabled) return;
      unawaited(
        tgNotif.showExternalSystemNotification(
          key: 'peer:${msg.id}',
          category: 'peer',
          title: msg.senderName.isNotEmpty ? msg.senderName : '远端设备',
          subtitle: '设备互联',
          body: msg.text.isNotEmpty ? msg.text : '收到一条新消息',
          playSound: tgNotif.soundEnabled,
          showOverlay: true,
        ),
      );
    };
    mesh.onDismissToastNotification = (msgId) {
      widget.appState.telegramNotifications.dismissExternalSystemNotification(
        'peer:$msgId',
      );
    };
    mesh.onRemoteSelectTab = (idx) {
      if (mounted) {
        _selectTab(idx);
      }
    };
    mesh.onRemoteCommandReceived = (action, payload) {
      if (!mounted) return;
      if (action == 'cast_media') {
        final url = (payload['url'] ?? '').toString().trim();
        if (url.isEmpty) return;
        final title = (payload['title'] ?? '远程推送视频').toString();
        final senderName = (payload['senderName'] ?? '远程客户端').toString();
        final posSec =
            int.tryParse((payload['positionSec'] ?? 0).toString()) ?? 0;
        final rawHeaders = payload['headers'];
        final headers = <String, String>{};
        if (rawHeaders is Map) {
          rawHeaders.forEach((k, v) {
            headers[k.toString()] = v.toString();
          });
        }
        widget.appState.startMiniPlayer(
          MiniPlayerSession(
            title: title,
            subtitle: '来自 $senderName 远程投屏',
            streamUrl: url,
            headers: headers,
            initialPositionSeconds: posSec,
          ),
        );
      } else if (action == 'media_command') {
        final cmd = (payload['cmd'] ?? '').toString();
        if (cmd == 'stop') {
          widget.appState.closeMiniPlayer();
        }
      } else if (action == 'key_action') {
        final k = (payload['key'] ?? '').toString();
        if (k == 'back' || k == 'escape') {
          _handleRootPop(widget.appState);
        }
      }
    };
    unawaited(() async {
      await mesh.ensureInitialized();
      await mesh.syncDefaultPairingCodeFromServer(
        serverBaseUrl: widget.appState.serverConfig.baseUrl,
        serverSecret: widget.appState.serverConfig.secret,
      );
    }());
    final updater = AppUpdateService.instance;
    updater.proxyService = widget.appState.proxyService;
    updater.isTvMode = widget.appState.tvMode;
    updater.addListener(_onAppUpdateChanged);
    if (!kIsWeb && !Platform.environment.containsKey('FLUTTER_TEST')) {
      _startupUpdateCheckTimer = Timer(
        const Duration(milliseconds: 2200),
        _runStartupAutoUpdateCheck,
      );
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      widget.appState.updateTelegramReadingContext(
        isTelegramViewActive: _selectedIndex == 5,
        isAppForeground: true,
      );
    });
  }

  void _onAppUpdateChanged() {
    if (mounted) {
      setState(() {});
    }
  }

  Future<void> _runStartupAutoUpdateCheck() async {
    if (!mounted) return;
    final updater = AppUpdateService.instance;
    updater.proxyService = widget.appState.proxyService;
    updater.isTvMode = widget.appState.tvMode;
    await updater.ensureInitialized();
    if (!updater.autoCheckEnabled || !mounted) return;
    final found = await updater.checkForUpdates(manual: false);
    if (!mounted || found == null) return;
    if (updater.shouldShowBadge && !updater.hasPromptedThisSession) {
      updater.markPromptedThisSession();
      await showAppUpdateDialog(context, service: updater);
    }
  }

  void _onPeerMeshUpdated() {
    if (mounted) {
      setState(() {});
    }
  }

  void _onWeChatUpdated() {
    if (mounted) {
      setState(() {});
    }
  }

  void _selectTab(int index, {bool recordHistory = true}) {
    final screenW = MediaQuery.maybeSizeOf(context)?.width ?? 1024;
    widget.appState.setImmersiveFullscreen(false);
    setState(() {
      if (!_isUtilityTab(_selectedIndex)) {
        _lastPrimaryTabIndex = _selectedIndex;
      }
      if (!_isUtilityTab(index)) {
        _lastPrimaryTabIndex = index;
      }
      if (recordHistory && index != _selectedIndex) {
        _tabHistory.remove(index);
        _tabHistory.add(index);
        if (_tabHistory.length > 12) {
          _tabHistory.removeAt(0);
        }
      }
      _selectedIndex = index;
      _isMobileSidebarOpen = false;
      if (screenW < 860 && !widget.appState.tvMode) {
        _isSidebarCollapsed = true;
      }
    });
    if (index == 5 && PeerMeshService.instance.isGlobalFileDragHovering) {
      PeerMeshService.instance.setGlobalFileDragHovering(false);
    }
    widget.appState.updateTelegramReadingContext(
      isTelegramViewActive: index == 5,
    );
  }

  Future<dynamic> _handleGlobalNativeDropCall(MethodCall call) async {
    if (!mounted || !widget.appState.isAuthenticated) return null;
    final mesh = PeerMeshService.instance;

    // 1. If Cross-Device Clipboard Manager (Tab 4 or Global Clipboard Drawer) is active,
    //    route file/folder/image drag-and-drop directly into Clipboard History & Sync!
    if (mesh.isClipboardDropTargetActive) {
      if (mesh.isGlobalFileDragHovering) {
        mesh.setGlobalFileDragHovering(false);
      }
      if (call.method == 'onFileDragUpdated') {
        final args = call.arguments;
        final active = args is Map && args['active'] == true;
        mesh.setClipboardDragHovering(active);
        return null;
      }
      if (call.method == 'onFilesDropped') {
        mesh.setClipboardDragHovering(false);
        final dropped = PeerDroppedFileItem.parseFromNativeDropArguments(
          call.arguments,
        );
        if (dropped.isNotEmpty) {
          await mesh.ingestDroppedItemsToClipboard(
            dropped,
            copyToSystem: true,
            broadcast: mesh.clipboardAutoSyncEnabled,
          );
        }
        return null;
      }
      return null;
    }

    final isTelegramTabActive =
        _selectedIndex == 5 || widget.appState.isTelegramViewActive;
    if (isTelegramTabActive) {
      if (mesh.isGlobalFileDragHovering) {
        mesh.setGlobalFileDragHovering(false);
      }
      return null;
    }
    if (call.method == 'onFileDragUpdated') {
      final args = call.arguments;
      final active = args is Map && args['active'] == true;
      mesh.setGlobalFileDragHovering(active);
      return null;
    }
    if (call.method == 'onFilesDropped') {
      mesh.setGlobalFileDragHovering(false);
      final dropped = PeerDroppedFileItem.parseFromNativeDropArguments(
        call.arguments,
      );
      if (dropped.isEmpty) return null;
      final nav = Navigator.maybeOf(context);
      if (nav != null && nav.canPop()) {
        nav.popUntil((route) => route.isFirst);
      }
      final onlinePeers = mesh.peers.where((p) => p.isOnline).toList();
      final candidatePeers = onlinePeers.isNotEmpty ? onlinePeers : mesh.peers;
      final tgAvailable = widget.appState.isTelegramAuthorized;
      final onPeerMeshTab = _selectedIndex == 10;

      if (!onPeerMeshTab && candidatePeers.isEmpty && tgAvailable) {
        widget.appState.requestSendDroppedFilesViaTelegram(
          dropped.map((e) => e.toNativeDropMap()).toList(),
        );
        if (_selectedIndex != 5) {
          _selectTab(5);
        } else {
          setState(() {});
        }
        return null;
      }

      final requirePicker =
          candidatePeers.length > 1 ||
          (!onPeerMeshTab && candidatePeers.isNotEmpty && tgAvailable);
      mesh.requestOpenFileTransferWindow(
        droppedFiles: dropped,
        requireTargetPicker: requirePicker,
      );
      if (_selectedIndex != 10) {
        _selectTab(10);
      } else {
        setState(() {});
      }
      return null;
    }
    return null;
  }

  Widget _buildGlobalFileDragOverlay() {
    final mesh = PeerMeshService.instance;
    final onlinePeers = mesh.peers.where((p) => p.isOnline).toList();
    final candidatePeers = onlinePeers.isNotEmpty ? onlinePeers : mesh.peers;
    final tgAvailable = widget.appState.isTelegramAuthorized;
    final onPeerMeshTab = _selectedIndex == 10;
    final String targetHint;
    if (!onPeerMeshTab && candidatePeers.isEmpty && tgAvailable) {
      final tgChat = widget.appState.activeTelegramWritableChatTitle;
      targetHint =
          tgChat.isNotEmpty
              ? '松开后立即跳转至 Telegram 向「$tgChat」发送文件'
              : '松开后立即跳转至「Telegram」选择会话发送文件';
    } else if (!onPeerMeshTab && candidatePeers.isNotEmpty && tgAvailable) {
      targetHint =
          '检测到 ${candidatePeers.length} 台设备及 Telegram 会话可用，松开鼠标后可选择发送目标';
    } else if (candidatePeers.length > 1) {
      targetHint =
          '检测到 ${candidatePeers.length} 台设备在线，松开鼠标后可选择接收设备';
    } else if (candidatePeers.length == 1) {
      targetHint =
          '松开后立即跳转至「发送文件」窗口并向「${candidatePeers.first.deviceName}」发送';
    } else {
      targetHint = '松开后立即跳转至「设备互联 · 发送文件」窗口准备传输';
    }
    return Positioned.fill(
      key: const ValueKey('global_file_drag_overlay'),
      child: IgnorePointer(
        child: Container(
          margin: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: Colors.black.withValues(alpha: 0.46),
            borderRadius: BorderRadius.circular(18),
            border: Border.all(
              color: VideoPlatformTheme.accent,
              width: 2.5,
            ),
          ),
          alignment: Alignment.center,
          child: Container(
            constraints: const BoxConstraints(maxWidth: 440),
            padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 22),
            decoration: BoxDecoration(
              color: VideoPlatformTheme.bgElevated,
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: VideoPlatformTheme.borderStrong),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.35),
                  blurRadius: 24,
                  offset: const Offset(0, 10),
                ),
              ],
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Icons.send_and_archive_rounded,
                  size: 42,
                  color: VideoPlatformTheme.accent,
                ),
                const SizedBox(height: 12),
                Text(
                  '松开鼠标发送文件',
                  style: TextStyle(
                    fontSize: 17,
                    fontWeight: FontWeight.w800,
                    color: VideoPlatformTheme.textPrimary,
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  targetHint,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 12.5,
                    color: VideoPlatformTheme.textSecondary,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  @override
  void dispose() {
    _backDedupTimer?.cancel();
    _startupUpdateCheckTimer?.cancel();
    NativeUtilsChannelHub.removeListener(_handleGlobalNativeDropCall);
    AppUpdateService.instance.removeListener(_onAppUpdateChanged);
    final mesh = PeerMeshService.instance;
    mesh.removeListener(_onPeerMeshUpdated);
    WeChatProtocolService.instance.removeListener(_onWeChatUpdated);
    mesh.onIncomingToastNotification = null;
    mesh.onDismissToastNotification = null;
    if (widget.appState.onNavigateToTab != null) {
      widget.appState.onNavigateToTab = null;
    }
    if (widget.appState.onNavigateToTelegramTab != null) {
      widget.appState.onNavigateToTelegramTab = null;
    }
    for (final node in _sidebarTabFocusNodes.values) {
      node.dispose();
    }
    WidgetsBinding.instance.removeObserver(this);
    _searchController.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final isForeground = state == AppLifecycleState.resumed;
    if (isForeground) {
      unawaited(WakelockPlus.enable().catchError((_) {}));
      widget.appState.updateTelegramReadingContext(isAppForeground: true);
      unawaited(widget.appState.handleAppLifecycleStateChanged(true));
      unawaited(AppUpdateService.instance.handleAppResumed());
      unawaited(PeerMeshService.instance.onAppResumedClipboardCheck());
      if (widget.appState.isAuthenticated) {
        _sniffClipboardOnResume();
      }
    } else if (state == AppLifecycleState.inactive) {
      // On macOS / Windows / iOS / Android, when the window loses focus or is behind
      // another app, mark reading context as non-foreground so incoming Telegram
      // messages trigger system/in-app notifications immediately.
      widget.appState.updateTelegramReadingContext(isAppForeground: false);
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached) {
      unawaited(widget.appState.handleAppLifecycleStateChanged(false));
      if (state == AppLifecycleState.detached) {
        unawaited(
          CloudMusicController.stopAllAudioForAppExit(
            appState: widget.appState,
          ),
        );
      }
    }
  }

  void _openGlobalClipboardManager() {
    if (!mounted || !widget.appState.isAuthenticated) return;
    showGlobalPeerClipboardDialog(
      context,
      appState: widget.appState,
      onOpenFullWorkspace: () {
        PeerMeshService.instance.requestOpenClipboardSyncWindow();
        _selectTab(10);
      },
    );
  }

  Future<void> _sniffClipboardOnResume() async {
    try {
      final data = await Clipboard.getData(
        Clipboard.kTextPlain,
      ).timeout(const Duration(milliseconds: 350));
      final raw = data?.text?.trim() ?? '';
      // Avoid scanning huge clipboard payloads (e.g. logs, base64, code, tables)
      // that could stall the main UI isolate on window focus click.
      if (raw.isEmpty || raw.length > 2048 || raw == _lastSniffedClipboardUrl) {
        return;
      }
      final lower = raw.toLowerCase();
      if (!lower.contains('http://') &&
          !lower.contains('https://') &&
          !lower.contains('magnet:?xt=')) {
        return;
      }
      final match = RegExp(
        r'(https?://[^\s"<>]{3,512}\.(?:m3u8|mp4|mkv|flv|mov)(?:\?[^\s"<>]{0,512})?|magnet:\?xt=urn:btih:[^\s"<>]{8,256})',
        caseSensitive: false,
      ).firstMatch(raw);
      if (match == null || !mounted) return;
      final url = match.group(0)!;
      if (widget.appState.tasks.any((t) => t.url == url)) return;
      _lastSniffedClipboardUrl = raw;

      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          duration: const Duration(seconds: 6),
          content: Text(
            '📋 检测到剪贴板视频链接：${url.length > 48 ? '${url.substring(0, 48)}...' : url}',
          ),
          action: SnackBarAction(
            label: '加入下载',
            onPressed: () async {
              final name =
                  '剪贴板视频_${DateTime.now().millisecondsSinceEpoch ~/ 1000}';
              try {
                await widget.appState.api.createDownloadTask(
                  url: url,
                  name: name,
                );
                await widget.appState.refreshDownloadTasks(silent: true);
              } catch (_) {}
            },
          ),
        ),
      );
    } catch (_) {}
  }

  void _openCommandPalette() {
    showDialog<void>(
      context: context,
      builder:
          (_) => _GlobalCommandPaletteDialog(
            appState: widget.appState,
            onNavigateTab: (tabIdx) {
              setState(() => _selectedIndex = tabIdx);
            },
            onOpenVodDetail: (source, vodId, title, poster) {
              Navigator.of(context).push(
                MaterialPageRoute(
                  builder:
                      (_) => VodDetailPlayerScreen(
                        appState: widget.appState,
                        source: source,
                        vodId: vodId,
                        initialTitle: title,
                        initialPoster: poster,
                      ),
                ),
              );
            },
          ),
    );
  }

  void _submitSearch(String value) {
    final trimmed = value.trim();
    if (_selectedIndex != 0) {
      setState(() => _selectedIndex = 0);
    }
    widget.appState.performSearch(trimmed);
  }

  bool _isFocusInsideSidebar() {
    final primary = FocusManager.instance.primaryFocus;
    if (primary == null) return false;
    if (_sidebarTabFocusNodes.values.contains(primary)) {
      return true;
    }
    final sidebarCtx = _sidebarContainerKey.currentContext;
    final focusedCtx = primary.context;
    if (sidebarCtx == null || focusedCtx == null) return false;
    bool inside = false;
    focusedCtx.visitAncestorElements((ancestor) {
      if (ancestor == sidebarCtx) {
        inside = true;
        return false;
      }
      return true;
    });
    return inside;
  }

  void _focusSidebarTab(int index) {
    if (_isSidebarCollapsed) {
      setState(() => _isSidebarCollapsed = false);
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final node = _sidebarTabFocusNodes[index] ?? _sidebarTabFocusNodes[0];
      node?.requestFocus();
    });
  }

  Future<void> _showExitConfirmDialog() async {
    if (_isExitDialogShowing || !mounted) return;
    _isExitDialogShowing = true;
    final dialogOpenedAt = DateTime.now();
    final stayFocusNode = FocusNode(debugLabel: 'ExitDialog_Stay');
    final exitFocusNode = FocusNode(debugLabel: 'ExitDialog_Exit');
    try {
      final shouldExit = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (ctx) {
          Widget buildDialogActionBtn({
            required FocusNode focusNode,
            required FocusNode neighborNode,
            required bool autofocus,
            required String label,
            required IconData icon,
            required bool isPrimaryDanger,
            required VoidCallback onTap,
          }) {
            return StatefulBuilder(
              builder: (btnCtx, setBtnState) {
                return Focus(
                  focusNode: focusNode,
                  autofocus: autofocus,
                  onFocusChange: (_) => setBtnState(() {}),
                  onKeyEvent: (node, event) {
                    if (event is KeyUpEvent || event is KeyRepeatEvent) {
                      if (event.logicalKey == LogicalKeyboardKey.goBack ||
                          event.logicalKey == LogicalKeyboardKey.escape ||
                          event.logicalKey == LogicalKeyboardKey.browserBack) {
                        return KeyEventResult.handled;
                      }
                      return KeyEventResult.ignored;
                    }
                    if (event is! KeyDownEvent) return KeyEventResult.ignored;
                    if (event.logicalKey == LogicalKeyboardKey.arrowLeft ||
                        event.logicalKey == LogicalKeyboardKey.arrowRight) {
                      neighborNode.requestFocus();
                      return KeyEventResult.handled;
                    }
                    if (event.logicalKey == LogicalKeyboardKey.select ||
                        event.logicalKey == LogicalKeyboardKey.enter ||
                        event.logicalKey == LogicalKeyboardKey.numpadEnter ||
                        event.logicalKey == LogicalKeyboardKey.space ||
                        event.logicalKey == LogicalKeyboardKey.gameButtonA) {
                      onTap();
                      return KeyEventResult.handled;
                    }
                    return KeyEventResult.ignored;
                  },
                  child: Builder(
                    builder: (innerCtx) {
                      final isFocused = Focus.of(innerCtx).hasPrimaryFocus;
                      final bgColor =
                          isPrimaryDanger
                              ? (isFocused
                                  ? VideoPlatformTheme.danger
                                  : VideoPlatformTheme.accent)
                              : (isFocused
                                  ? VideoPlatformTheme.accent.withValues(
                                    alpha: 0.25,
                                  )
                                  : VideoPlatformTheme.bgCard);
                      return GestureDetector(
                        onTap: onTap,
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 18,
                            vertical: 10,
                          ),
                          decoration: BoxDecoration(
                            color: bgColor,
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(
                              color:
                                  isFocused
                                      ? const Color(0xFFFFE066)
                                      : VideoPlatformTheme.borderStrong,
                              width: isFocused ? 2.4 : 1.0,
                            ),
                            boxShadow:
                                isFocused
                                    ? [
                                      BoxShadow(
                                        color: (isPrimaryDanger
                                                ? VideoPlatformTheme.danger
                                                : VideoPlatformTheme.accent)
                                            .withValues(alpha: 0.45),
                                        blurRadius: 12,
                                      ),
                                    ]
                                    : null,
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(icon, size: 17, color: Colors.white),
                              const SizedBox(width: 6),
                              Text(
                                label,
                                style: TextStyle(
                                  fontSize: 13.5,
                                  fontWeight:
                                      isFocused
                                          ? FontWeight.w700
                                          : FontWeight.w600,
                                  color: Colors.white,
                                ),
                              ),
                            ],
                          ),
                        ),
                      );
                    },
                  ),
                );
              },
            );
          }

          return PopScope(
            canPop: false,
            onPopInvokedWithResult: (didPop, _) {
              if (didPop) return;
              // Ignore trailing ACTION_UP / key-repeat from the Back press that opened this dialog
              if (DateTime.now().difference(dialogOpenedAt).inMilliseconds <
                  650) {
                return;
              }
              Navigator.of(ctx).pop(false);
            },
            child: Focus(
              canRequestFocus: false,
              onKeyEvent: (node, event) {
                if (event.logicalKey == LogicalKeyboardKey.goBack ||
                    event.logicalKey == LogicalKeyboardKey.escape ||
                    event.logicalKey == LogicalKeyboardKey.browserBack) {
                  if (event is KeyDownEvent &&
                      DateTime.now()
                              .difference(dialogOpenedAt)
                              .inMilliseconds >=
                          650) {
                    Navigator.of(ctx).pop(false);
                  }
                  return KeyEventResult.handled;
                }
                return KeyEventResult.ignored;
              },
              child: AlertDialog(
                backgroundColor: VideoPlatformTheme.bgElevated,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(14),
                  side: BorderSide(color: VideoPlatformTheme.borderStrong),
                ),
                title: Row(
                  children: [
                    Icon(
                      Icons.exit_to_app_rounded,
                      size: 22,
                      color: VideoPlatformTheme.accent,
                    ),
                    const SizedBox(width: 8),
                    Text(
                      '确认退出流光视频？',
                      style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                        color: VideoPlatformTheme.textPrimary,
                      ),
                    ),
                  ],
                ),
                content: Text(
                  '当前已返回主导航焦点，按“退出应用”将关闭流光视频，按“继续观看”或返回键留在应用。',
                  style: TextStyle(
                    fontSize: 13.5,
                    color: VideoPlatformTheme.textSecondary,
                    height: 1.45,
                  ),
                ),
                actions: [
                  buildDialogActionBtn(
                    focusNode: stayFocusNode,
                    neighborNode: exitFocusNode,
                    autofocus: false,
                    label: '继续观看',
                    icon: Icons.play_circle_outline_rounded,
                    isPrimaryDanger: false,
                    onTap: () => Navigator.of(ctx).pop(false),
                  ),
                  const SizedBox(width: 8),
                  buildDialogActionBtn(
                    focusNode: exitFocusNode,
                    neighborNode: stayFocusNode,
                    autofocus: true,
                    label: '退出应用',
                    icon: Icons.power_settings_new_rounded,
                    isPrimaryDanger: true,
                    onTap: () => Navigator.of(ctx).pop(true),
                  ),
                ],
              ),
            ),
          );
        },
      );
      if (shouldExit == true && mounted) {
        await CloudMusicController.stopAllAudioForAppExit(
          appState: widget.appState,
        );
        unawaited(WakelockPlus.disable().catchError((_) {}));
        await TvPlatformService.exitApp();
      }
    } finally {
      stayFocusNode.dispose();
      exitFocusNode.dispose();
      _isExitDialogShowing = false;
      _backDedupTimer?.cancel();
      _backDedupTimer = Timer(const Duration(milliseconds: 160), () {});
    }
  }

  void _handleRootPop(AppState state, {bool fromEdgeSwipe = false}) {
    if (_isExitDialogShowing) return;
    if (_backDedupTimer?.isActive == true) {
      return;
    }
    _backDedupTimer = Timer(const Duration(milliseconds: 110), () {});

    // Step 1: Let the active tab screen handle its own sub-states and intra-page TV focus zones first
    // (e.g. exiting fullscreen/OSD/drawers, clearing search/filters, stepping up folders, or stepping focus up to parent zone)
    if (state.invokeBackHandlerForTab(_selectedIndex)) {
      return;
    }

    // Step 2: Fallback immersive fullscreen exit
    if (state.isImmersiveFullscreen) {
      state.setImmersiveFullscreen(false);
      return;
    }

    // Step 3: Close mobile overlay drawer if open
    if (_isMobileSidebarOpen) {
      setState(() => _isMobileSidebarOpen = false);
      return;
    }

    // Step 4: Clear VOD search or Alist directory breadcrumbs fallback if on VOD Home
    if (_selectedIndex == 0 && state.searchKeyword.isNotEmpty) {
      _searchController.clear();
      state.clearSearch();
      setState(() {});
      return;
    }
    if (_selectedIndex == 0 && state.directoryBreadcrumbs.isNotEmpty) {
      state.navigateToDirectoryBreadcrumb(
        state.directoryBreadcrumbs.length - 2,
      );
      return;
    }

    final mqSize = MediaQuery.maybeSizeOf(context) ?? const Size(1024, 768);
    final effectiveTv = _isEffectiveTv(state, mqSize);
    final isPhone = _isPhoneViewport(state, mqSize);
    final isDesktopOrTv = (!isPhone && mqSize.width >= 860) || effectiveTv;

    // Step 4.2: Generic TV vertical scroll-to-top step before jumping focus out of content area to Main Nav Bar
    if (effectiveTv && !fromEdgeSwipe && !_isFocusInsideSidebar()) {
      if (TvFocusZoneHelper.scrollToTopIfScrolled(threshold: 120.0)) {
        return;
      }
    }

    // Step 4.5: On non-TV layouts, Proxy (6) or Settings (8) returns directly to the previous screen.
    // On TV mode, Proxy and Settings are top Main Navigation Bar tabs, so pressing Back inside page content
    // must step focus up to the Main Navigation Bar first (Step 5), and only return to the previous tab on the next Back press!
    if (_isUtilityTab(_selectedIndex) && (!effectiveTv || fromEdgeSwipe)) {
      _navigateBackToPreviousTab();
      return;
    }

    // Step 5: On TV / Desktop layout, step focus back from Content Area -> Main Navigation Bar/Sidebar -> Previous Tab / Tab 0 Focus
    if (isDesktopOrTv && !fromEdgeSwipe) {
      if ((!effectiveTv && _isSidebarCollapsed) || !_isFocusInsideSidebar()) {
        _focusSidebarTab(_selectedIndex);
        return;
      }
      if (_selectedIndex != 0) {
        _navigateBackToPreviousTab();
        _focusSidebarTab(_selectedIndex);
        return;
      }
    } else {
      // Mobile layout (or edge swipe): step back through tab navigation history first
      if (_selectedIndex != 0 || _tabHistory.length > 1) {
        _navigateBackToPreviousTab();
        return;
      }
    }

    // Step 6: Already at the root Home page (Tab 0) -> Ask confirmation to exit app (only for hardware/system back, not edge swipe)
    if (!fromEdgeSwipe) {
      _showExitConfirmDialog();
    }
  }

  static bool _isEffectiveTv(AppState state, Size mqSize) {
    return state.tvMode && (state.isHardwareTv || mqSize.width >= 560);
  }

  static bool _isPhoneViewport(AppState state, Size mqSize) {
    if (_isEffectiveTv(state, mqSize)) return false;
    return mqSize.shortestSide < 600 &&
        (Platform.isAndroid || Platform.isIOS || mqSize.height < 500);
  }

  static bool _isPhoneLandscapeViewport(AppState state, Size mqSize) {
    return _isPhoneViewport(state, mqSize) && mqSize.width > mqSize.height;
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.appState,
      builder: (context, _) {
        final state = widget.appState;
        if (!state.isAuthenticated) {
          return LoginScreen(appState: state);
        }
        final mqSize = MediaQuery.sizeOf(context);
        final screenWidth = mqSize.width;
        final effectiveTvMode = _isEffectiveTv(state, mqSize);
        final isPhoneDevice = _isPhoneViewport(state, mqSize);
        final isPhoneLandscape = _isPhoneLandscapeViewport(state, mqSize);
        final isDesktop =
            (!isPhoneDevice && screenWidth >= 860) || effectiveTvMode;
        final isImmersive = state.isImmersiveFullscreen;
        final isSidebarOpen =
            !isImmersive &&
            (isDesktop ? !_isSidebarCollapsed : _isMobileSidebarOpen);
        final useOverlaySidebar = !isDesktop;
        final miniSession = state.miniPlayerSession;

        return PopScope(
          canPop: false,
          onPopInvokedWithResult: (didPop, _) {
            if (!didPop) {
              _handleRootPop(state);
            }
          },
          child: Focus(
            canRequestFocus: false,
            onKeyEvent: (node, event) {
              if (event.logicalKey == LogicalKeyboardKey.goBack ||
                  event.logicalKey == LogicalKeyboardKey.escape ||
                  event.logicalKey == LogicalKeyboardKey.browserBack) {
                final route = ModalRoute.of(context);
                if (route != null && route.isCurrent) {
                  if (event is KeyDownEvent) {
                    _handleRootPop(state);
                  }
                  return KeyEventResult.handled;
                }
              }
              return KeyEventResult.ignored;
            },
            child: CallbackShortcuts(
              bindings: <ShortcutActivator, VoidCallback>{
                const SingleActivator(LogicalKeyboardKey.keyK, meta: true):
                    _openCommandPalette,
                const SingleActivator(LogicalKeyboardKey.keyK, control: true):
                    _openCommandPalette,
                const SingleActivator(
                  LogicalKeyboardKey.keyV,
                  meta: true,
                  shift: true,
                ): _openGlobalClipboardManager,
                const SingleActivator(
                  LogicalKeyboardKey.keyV,
                  control: true,
                  shift: true,
                ): _openGlobalClipboardManager,
              },
              child: MobileEdgeSwipeBack(
                enabled: !state.tvMode,
                onBack: () => _handleRootPop(state, fromEdgeSwipe: true),
                child: Scaffold(
                  backgroundColor:
                      isImmersive ? Colors.black : VideoPlatformTheme.bgPrimary,
                  body: SafeArea(
                    top: !isImmersive,
                    bottom: !isImmersive && !isPhoneLandscape,
                    left: !isImmersive,
                    right: !isImmersive,
                    child: Stack(
                      children: [
                        Row(
                          children: [
                            if (!isImmersive && isPhoneLandscape)
                              _buildPhoneLandscapeNavRail(state),
                            Expanded(
                              child: Column(
                                children: [
                                  if (!isImmersive)
                                    FocusTraversalGroup(
                                      child: _buildTopHeader(
                                        state,
                                        isDesktop,
                                        screenWidth,
                                        isPhoneLandscape: isPhoneLandscape,
                                      ),
                                    ),
                                  Expanded(
                                    key: const ValueKey(
                                      'main_shell_body_expanded',
                                    ),
                                    child: Stack(
                                      children: [
                                        Row(
                                          children: [
                                            if (!isImmersive &&
                                                !effectiveTvMode &&
                                                !useOverlaySidebar &&
                                                isSidebarOpen)
                                              FocusTraversalGroup(
                                                child: _buildDesktopSidebar(
                                                  state,
                                                  onCollapse:
                                                      () => setState(() {
                                                        _isSidebarCollapsed =
                                                            true;
                                                        _isMobileSidebarOpen =
                                                            false;
                                                      }),
                                                ),
                                              ),
                                      Expanded(
                                        key: const ValueKey(
                                          'main_shell_content_expanded',
                                        ),
                                        child: Stack(
                                          fit: StackFit.expand,
                                          children: [
                                            Offstage(
                                              offstage: _selectedIndex != 5,
                                              child: TickerMode(
                                                enabled: _selectedIndex == 5,
                                                child: ExcludeFocus(
                                                  excluding:
                                                      _selectedIndex != 5,
                                                  child: FocusTraversalGroup(
                                                    child: KeyedSubtree(
                                                      key: const ValueKey(
                                                        'persistent_telegram_screen',
                                                      ),
                                                      child: TelegramScreen(
                                                        appState: state,
                                                      ),
                                                    ),
                                                  ),
                                                ),
                                              ),
                                            ),
                                            if (_lastPrimaryTabIndex != 5 &&
                                                (_selectedIndex ==
                                                        _lastPrimaryTabIndex ||
                                                    _isUtilityTab(
                                                      _selectedIndex,
                                                    )))
                                              Offstage(
                                                offstage:
                                                    _selectedIndex !=
                                                    _lastPrimaryTabIndex,
                                                child: TickerMode(
                                                  enabled:
                                                      _selectedIndex ==
                                                      _lastPrimaryTabIndex,
                                                  child: ExcludeFocus(
                                                    excluding:
                                                        _selectedIndex !=
                                                        _lastPrimaryTabIndex,
                                                    child: FocusTraversalGroup(
                                                      child: KeyedSubtree(
                                                        key: ValueKey(
                                                          'primary_${_lastPrimaryTabIndex}_${state.themeId}',
                                                        ),
                                                        child: _buildScreenForTab(
                                                          _lastPrimaryTabIndex,
                                                          state,
                                                        ),
                                                      ),
                                                    ),
                                                  ),
                                                ),
                                              ),
                                            if (_isUtilityTab(_selectedIndex))
                                              FocusTraversalGroup(
                                                child: KeyedSubtree(
                                                  key: ValueKey(
                                                    _selectedIndex == 8
                                                        ? 'settings'
                                                        : 'utility_${_selectedIndex}_${state.themeId}',
                                                  ),
                                                  child: _buildScreenForTab(
                                                    _selectedIndex,
                                                    state,
                                                  ),
                                                ),
                                              ),
                                          ],
                                        ),
                                      ),
                                    ],
                                  ),
                                  if (!isImmersive &&
                                      !state.tvMode &&
                                      !useOverlaySidebar &&
                                      !isSidebarOpen)
                                    Positioned(
                                      left: 0,
                                      top: 12,
                                      child:
                                          _buildCollapsedSidebarExpandHandle(),
                                    ),
                                  if (!isImmersive &&
                                      useOverlaySidebar &&
                                      isSidebarOpen) ...[
                                    Positioned.fill(
                                      child: GestureDetector(
                                        behavior: HitTestBehavior.opaque,
                                        onTap:
                                            () => setState(() {
                                              _isSidebarCollapsed = true;
                                              _isMobileSidebarOpen = false;
                                            }),
                                        child: Container(color: Colors.black54),
                                      ),
                                    ),
                                    Positioned(
                                      left: 0,
                                      top: 0,
                                      bottom: 0,
                                      child: FocusTraversalGroup(
                                        child: _buildDesktopSidebar(
                                          state,
                                          onCollapse:
                                              () => setState(() {
                                                _isSidebarCollapsed = true;
                                                _isMobileSidebarOpen = false;
                                              }),
                                        ),
                                      ),
                                    ),
                                  ],
                                ],
                              ),
                            ),
                                  if (!isImmersive &&
                                      _selectedIndex != 3 &&
                                      _selectedIndex != 9)
                                    CloudMusicBottomDockBar(
                                      controller: CloudMusicController(
                                        appState: state,
                                      ),
                                      onExpandFullscreen: () => _selectTab(9),
                                    ),
                                ],
                              ),
                            ),
                          ],
                        ),
                        if (miniSession != null && !isImmersive)
                          _FloatingMiniPlayerOverlay(
                            key: ValueKey(miniSession.streamUrl),
                            appState: state,
                            session: miniSession,
                            onMinimizedChanged: (minimized) {
                              if (mounted && _isMiniPlayerMinimized != minimized) {
                                setState(() => _isMiniPlayerMinimized = minimized);
                              }
                            },
                            onRestoreFullScreen: (currentPosSec) {
                              _isMiniPlayerMinimized = false;
                              state.closeMiniPlayer();
                              if (miniSession.isLive) {
                                _selectTab(1);
                              } else if (miniSession.vodSource != null &&
                                  miniSession.vodId != null &&
                                  miniSession.vodId!.isNotEmpty) {
                                Navigator.of(context).push(
                                  MaterialPageRoute(
                                    builder:
                                        (_) => VodDetailPlayerScreen(
                                          appState: state,
                                          source: miniSession.vodSource!,
                                          vodId: miniSession.vodId!,
                                          initialTitle:
                                              miniSession.vodTitle ??
                                              miniSession.title,
                                          initialPoster:
                                              miniSession.vodPoster ?? '',
                                          initialGroupIndex:
                                              miniSession.groupIndex,
                                          initialEpisodeIndex:
                                              miniSession.episodeIndex,
                                          initialResumeSeconds:
                                              currentPosSec.toDouble(),
                                        ),
                                  ),
                                );
                              } else if (miniSession.streamUrl.contains(
                                '/api/telegram/',
                              )) {
                                _selectTab(5);
                              }
                            },
                          ),
                        if (!isImmersive &&
                            !state
                                .telegramNotifications
                                .usesNativeFloatingOverlay)
                          _buildTelegramFloatingNotifications(
                            state,
                            isDesktop,
                            mqSize,
                          ),
                        if (!isImmersive &&
                            !state
                                .telegramNotifications
                                .usesNativeFloatingOverlay)
                          _buildPeerFloatingNotifications(
                            state,
                            isDesktop,
                            mqSize,
                          ),
                        if (!isImmersive && _selectedIndex != 1)
                          _buildSmartAutoPlacedSpeedBadge(
                            state: state,
                            isDesktop: isDesktop,
                            isPhoneLandscape: isPhoneLandscape,
                            useOverlaySidebar: useOverlaySidebar,
                            isSidebarOpen: isSidebarOpen,
                            hasMiniPlayer: miniSession != null,
                            viewportSize: mqSize,
                          ),
                        if (PeerMeshService.instance.isGlobalFileDragHovering &&
                            _selectedIndex != 5 &&
                            !state.isTelegramViewActive)
                          _buildGlobalFileDragOverlay(),
                      ],
                    ),
                  ),
                  bottomNavigationBar:
                      (isDesktop || isImmersive || isPhoneLandscape)
                          ? null
                          : _buildMobileBottomBar(state),
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildTopHeader(
    AppState state,
    bool isDesktop,
    double screenWidth, {
    bool isPhoneLandscape = false,
  }) {
    final activeSource = state.selectedSource;
    final isSidebarOpen =
        isDesktop ? !_isSidebarCollapsed : _isMobileSidebarOpen;

    void toggleSidebar() {
      setState(() {
        if (isDesktop) {
          _isSidebarCollapsed = !_isSidebarCollapsed;
        } else {
          _isMobileSidebarOpen = !_isMobileSidebarOpen;
        }
      });
    }

    Widget buildSourceSelectorButton({double maxWidth = 140}) {
      return TvInkWell(
        borderRadius: BorderRadius.circular(18),
        onFocusChange: (_) {
          if (mounted) setState(() {});
        },
        onTap:
            state.sources.isEmpty
                ? null
                : () {
                  SourcePickerDialog.show(
                    context,
                    sources: state.visibleSources,
                    selectedSource: state.selectedSource,
                    appState: state,
                    onSelect: (src) {
                      setState(() => _selectedIndex = 0);
                      state.selectVodSource(src);
                    },
                  );
                },
        child: Builder(
          builder: (ctx) {
            final isFocused = Focus.of(ctx).hasPrimaryFocus;
            return Container(
              height: 36,
              padding: const EdgeInsets.symmetric(horizontal: 11),
              decoration: BoxDecoration(
                color:
                    isFocused
                        ? VideoPlatformTheme.accent.withValues(alpha: 0.24)
                        : VideoPlatformTheme.bgCard,
                borderRadius: BorderRadius.circular(18),
                border: Border.all(
                  color:
                      isFocused
                          ? VideoPlatformTheme.accent
                          : VideoPlatformTheme.accent.withValues(alpha: 0.35),
                  width: isFocused ? 2.0 : 1.0,
                ),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.video_library_rounded,
                    size: 15,
                    color: VideoPlatformTheme.accent,
                  ),
                  const SizedBox(width: 6),
                  ConstrainedBox(
                    constraints: BoxConstraints(maxWidth: maxWidth),
                    child: Text(
                      activeSource?.name ??
                          (state.isConnecting ? '加载媒体库...' : '选择媒体库'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w700,
                        color: VideoPlatformTheme.textPrimary,
                      ),
                    ),
                  ),
                  const SizedBox(width: 2),
                  Icon(
                    Icons.keyboard_arrow_down_rounded,
                    size: 16,
                    color: VideoPlatformTheme.accent,
                  ),
                ],
              ),
            );
          },
        ),
      );
    }

    Widget buildInlineSearchBox() {
      if (state.tvMode) {
        return _buildTvRemoteSearchButton(state);
      }
      return SizedBox(
        height: 36,
        child: TextField(
          controller: _searchController,
          onSubmitted: _submitSearch,
          style: const TextStyle(fontSize: 13),
          decoration: InputDecoration(
            hintText:
                state.aggregatedSearch
                    ? '全网多源搜索电影、剧集、综艺、动漫...'
                    : '搜索当前站点影视资源...',
            prefixIcon: Icon(
              Icons.search,
              size: 17,
              color: VideoPlatformTheme.textMuted,
            ),
            suffixIcon: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (_searchController.text.isNotEmpty ||
                    state.searchKeyword.isNotEmpty)
                  IconButton(
                    tooltip: '清除搜索',
                    icon: const Icon(Icons.clear, size: 15),
                    onPressed: () {
                      _searchController.clear();
                      state.clearSearch();
                      setState(() {});
                    },
                  ),
                TvInkWell(
                  onTap:
                      () => state.setAggregatedSearch(!state.aggregatedSearch),
                  child: Container(
                    margin: const EdgeInsets.only(right: 6),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 7,
                      vertical: 3,
                    ),
                    decoration: BoxDecoration(
                      color:
                          state.aggregatedSearch
                              ? VideoPlatformTheme.accent.withValues(alpha: 0.2)
                              : VideoPlatformTheme.bgCard,
                      borderRadius: BorderRadius.circular(4),
                      border: Border.all(
                        color:
                            state.aggregatedSearch
                                ? VideoPlatformTheme.accent
                                : VideoPlatformTheme.borderStrong,
                      ),
                    ),
                    child: Text(
                      '全网搜',
                      style: TextStyle(
                        fontSize: 11,
                        color:
                            state.aggregatedSearch
                                ? VideoPlatformTheme.accent
                                : VideoPlatformTheme.textSecondary,
                        fontWeight:
                            state.aggregatedSearch
                                ? FontWeight.w600
                                : FontWeight.w400,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    final mqSize = MediaQuery.sizeOf(context);
    if (_isEffectiveTv(state, mqSize)) {
      return _buildTvLeanbackHeader(state, activeSource: activeSource);
    }

    if (!isDesktop) {
      // Live TV (1), Telegram (5), and Music Hall in Phone Landscape (9) have their own dedicated headers;
      // hiding MainShell's header prevents double-stacked headers on phones.
      if (_selectedIndex == 1 ||
          _selectedIndex == 5 ||
          (isPhoneLandscape && _selectedIndex == 9)) {
        return const SizedBox.shrink();
      }
      if (_selectedIndex == 0) {
        return _buildMobileVodTopHeader(
          state,
          activeSource: activeSource,
          buildSourceSelectorButton: buildSourceSelectorButton,
          isPhoneLandscape: isPhoneLandscape,
        );
      }
      return _buildMobileContextualTopHeader(
        state,
        isPhoneLandscape: isPhoneLandscape,
      );
    }

    return Container(
      height: 56,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      decoration: BoxDecoration(
        color: VideoPlatformTheme.bgElevated,
        border: Border(
          bottom: BorderSide(color: VideoPlatformTheme.borderSubtle),
        ),
      ),
      child: Row(
        children: [
          IconButton(
            visualDensity: VisualDensity.compact,
            tooltip: isSidebarOpen ? '收起侧边导航栏' : '展开侧边导航栏',
            onPressed: toggleSidebar,
            icon: Icon(
              isSidebarOpen ? Icons.menu_open_rounded : Icons.menu_rounded,
              size: 20,
              color:
                  isSidebarOpen
                      ? VideoPlatformTheme.accent
                      : VideoPlatformTheme.textSecondary,
            ),
          ),
          const SizedBox(width: 4),
          // Brand Logo & Title
          TvInkWell(
            onTap: () {
              _selectTab(0);
              if (state.searchKeyword.isNotEmpty) {
                _searchController.clear();
                state.clearSearch();
              }
            },
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                const AppBrandLogo(size: 30),
                if (screenWidth >= 900) ...[
                  const SizedBox(width: 10),
                  Text(
                    '流光视频',
                    style: TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w700,
                      color: VideoPlatformTheme.textPrimary,
                      letterSpacing: 0.3,
                    ),
                  ),
                  const SizedBox(width: 6),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 5,
                      vertical: 1.5,
                    ),
                    decoration: BoxDecoration(
                      color: VideoPlatformTheme.accent.withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(4),
                      border: Border.all(
                        color: VideoPlatformTheme.accent.withValues(
                          alpha: 0.35,
                        ),
                      ),
                    ),
                    child: Text(
                      state.appShortVersion,
                      style: TextStyle(
                        fontSize: 10,
                        fontWeight: FontWeight.w700,
                        color: VideoPlatformTheme.accent,
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(width: 12),

          // Source selector button
          buildSourceSelectorButton(maxWidth: isDesktop ? 150 : 110),
          const SizedBox(width: 10),

          // Integrated Search Bar
          Expanded(
            flex: 2,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 460),
              child: buildInlineSearchBox(),
            ),
          ),
          const SizedBox(width: 8),

          // Scrollable right-side action strip so it never overflows on medium widths
          Flexible(
            flex: 3,
            child: Align(
              alignment: Alignment.centerRight,
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (isDesktop && !state.tvMode) ...[
                      TvInkWell(
                        borderRadius: BorderRadius.circular(6),
                        onFocusChange: (_) {
                          if (mounted) setState(() {});
                        },
                        onTap: _openCommandPalette,
                        child: Builder(
                          builder: (ctx) {
                            final isFocused = Focus.of(ctx).hasPrimaryFocus;
                            return Container(
                              height: 34,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                              ),
                              decoration: BoxDecoration(
                                color:
                                    isFocused
                                        ? VideoPlatformTheme.accent.withValues(
                                          alpha: 0.24,
                                        )
                                        : VideoPlatformTheme.bgCard,
                                borderRadius: BorderRadius.circular(6),
                                border: Border.all(
                                  color:
                                      isFocused
                                          ? VideoPlatformTheme.accent
                                          : VideoPlatformTheme.borderSubtle,
                                  width: isFocused ? 2.0 : 1.0,
                                ),
                              ),
                              child: Row(
                                children: [
                                  Icon(
                                    Icons.terminal_rounded,
                                    size: 14,
                                    color: VideoPlatformTheme.accent,
                                  ),
                                  const SizedBox(width: 5),
                                  Text(
                                    '命令面板 ⌘K',
                                    style: TextStyle(
                                      fontSize: 12,
                                      color:
                                          isFocused
                                              ? VideoPlatformTheme.accent
                                              : VideoPlatformTheme
                                                  .textSecondary,
                                    ),
                                  ),
                                ],
                              ),
                            );
                          },
                        ),
                      ),
                      const SizedBox(width: 8),
                    ],
                    // Quick download indicator button
                    TvInkWell(
                      borderRadius: BorderRadius.circular(6),
                      onFocusChange: (_) {
                        if (mounted) setState(() {});
                      },
                      onTap: () => _selectTab(2),
                      child: Builder(
                        builder: (ctx) {
                          final isFocused = Focus.of(ctx).hasPrimaryFocus;
                          return Container(
                            height: 34,
                            padding: const EdgeInsets.symmetric(horizontal: 10),
                            decoration: BoxDecoration(
                              color:
                                  isFocused
                                      ? VideoPlatformTheme.accent.withValues(
                                        alpha: 0.24,
                                      )
                                      : VideoPlatformTheme.bgCard,
                              borderRadius: BorderRadius.circular(6),
                              border: Border.all(
                                color:
                                    isFocused
                                        ? VideoPlatformTheme.accent
                                        : VideoPlatformTheme.borderSubtle,
                                width: isFocused ? 2.0 : 1.0,
                              ),
                            ),
                            child: Row(
                              children: [
                                Icon(
                                  Icons.downloading_rounded,
                                  size: 16,
                                  color:
                                      (state.activeTasksCount > 0 || isFocused)
                                          ? VideoPlatformTheme.accent
                                          : VideoPlatformTheme.textSecondary,
                                ),
                                const SizedBox(width: 6),
                                Text(
                                  state.activeTasksCount > 0
                                      ? '下载中 (${state.activeTasksCount})'
                                      : '下载队列',
                                  style: TextStyle(
                                    fontSize: 12,
                                    color:
                                        isFocused
                                            ? VideoPlatformTheme.accent
                                            : VideoPlatformTheme.textSecondary,
                                  ),
                                ),
                              ],
                            ),
                          );
                        },
                      ),
                    ),
                    const SizedBox(width: 8),
                    _buildProxyQuickBadge(state),
                    const SizedBox(width: 6),
                    _buildTvModeButton(state),
                    _buildThemePickerButton(state),
                    IconButton(
                      tooltip: '观看历史与收藏',
                      onPressed: () => _selectTab(4),
                      icon: const Icon(Icons.history_rounded, size: 20),
                    ),
                    IconButton(
                      tooltip:
                          _selectedIndex == 8
                              ? '返回${_tabDisplayName(_resolvePreviousTabIndex())}'
                              : '系统设置',
                      onPressed: () {
                        if (_selectedIndex == 8) {
                          _navigateBackToPreviousTab();
                        } else {
                          _selectTab(8);
                        }
                      },
                      icon: Icon(
                        _selectedIndex == 8
                            ? Icons.settings_rounded
                            : Icons.settings_outlined,
                        size: 20,
                        color:
                            _selectedIndex == 8
                                ? VideoPlatformTheme.accent
                                : null,
                      ),
                    ),
                    IconButton(
                      tooltip: '退出登录',
                      onPressed: state.logout,
                      icon: const Icon(Icons.logout_rounded, size: 19),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildTvLeanbackHeader(
    AppState state, {
    required VodSource? activeSource,
  }) {
    final proxySvc = state.proxyService;
    final proxyEnabled = proxySvc.proxyEnabled;
    final activeProxyNode = proxySvc.activeNode;
    final mqSize = MediaQuery.sizeOf(context);
    final isCompactTv = mqSize.width < 1160 || mqSize.height < 600;
    final isVeryNarrowTv = mqSize.width < 1040;
    final headerHeight = mqSize.height < 580 ? 52.0 : 64.0;
    final capsuleHeight = mqSize.height < 580 ? 42.0 : 48.0;
    final pillHeight = mqSize.height < 580 ? 34.0 : 38.0;

    return Focus(
      canRequestFocus: false,
      onKeyEvent: (node, event) {
        if (event is KeyDownEvent &&
            event.logicalKey == LogicalKeyboardKey.arrowDown) {
          if (state.invokeDownFromHeaderForTab(_selectedIndex)) {
            return KeyEventResult.handled;
          }
        }
        return KeyEventResult.ignored;
      },
      child: Container(
        key: _sidebarContainerKey,
        height: headerHeight,
        padding: EdgeInsets.symmetric(horizontal: isCompactTv ? 14 : 24),
        decoration: BoxDecoration(
          color: VideoPlatformTheme.bgPrimary,
          border: Border(
            bottom: BorderSide(
              color: VideoPlatformTheme.borderSubtle.withValues(alpha: 0.55),
            ),
          ),
        ),
        child: Row(
          children: [
            // Brand Logo & NetEase Filmly TV Identity (compact on 960x540 / 853x480 Android TVs so 7-8 nav tabs remain visible)
            AppBrandLogo(size: isCompactTv ? 26 : 32),
            SizedBox(width: isCompactTv ? 6 : 10),
            if (isCompactTv)
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                  color: VideoPlatformTheme.accent,
                  borderRadius: BorderRadius.circular(5),
                ),
                child: const Text(
                  '流光TV',
                  style: TextStyle(
                    fontSize: 10.5,
                    fontWeight: FontWeight.w900,
                    color: Colors.black,
                  ),
                ),
              )
            else
              Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        '流光影院',
                        style: TextStyle(
                          fontSize: 17,
                          fontWeight: FontWeight.w800,
                          color: VideoPlatformTheme.textPrimary,
                          letterSpacing: 0.4,
                        ),
                      ),
                      const SizedBox(width: 6),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 5,
                          vertical: 1,
                        ),
                        decoration: BoxDecoration(
                          color: VideoPlatformTheme.accent,
                          borderRadius: BorderRadius.circular(4),
                        ),
                        child: const Text(
                          'TV',
                          style: TextStyle(
                            fontSize: 10,
                            fontWeight: FontWeight.w900,
                            color: Colors.black,
                          ),
                        ),
                      ),
                    ],
                  ),
                  Text(
                    state.appShortVersion,
                    style: TextStyle(
                      fontSize: 10,
                      color: VideoPlatformTheme.textMuted,
                    ),
                  ),
                ],
              ),
            SizedBox(width: isCompactTv ? 10 : 22),
            // Center: NetEase Filmly Floating Capsule Navigation Bar
            Expanded(
              child: Center(
                child: Container(
                  height: capsuleHeight,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 5,
                    vertical: 3,
                  ),
                  decoration: BoxDecoration(
                    color: VideoPlatformTheme.bgElevated,
                    borderRadius: BorderRadius.circular(capsuleHeight / 2),
                    border: Border.all(color: VideoPlatformTheme.borderSubtle),
                  ),
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        for (final nav in state.visibleNavItems) ...[
                          _buildTvNavTabButton(
                            index: nav.tabIndex,
                            icon: _navMetaForTab(nav.tabIndex, state).icon,
                            label: state.navTitleForTab(nav.tabIndex, short: true),
                            badgeCount:
                                _navMetaForTab(nav.tabIndex, state).badgeCount,
                            pillHeight: pillHeight,
                            compact: isCompactTv,
                          ),
                          const SizedBox(width: 4),
                        ],
                        _buildTvHeaderActionPill(
                          icon: Icons.tune_rounded,
                          label: '编辑',
                          highlighted: false,
                          pillHeight: pillHeight,
                          compact: isCompactTv,
                          iconOnlyWhenUnfocused: true,
                          onTap: () => _openNavBarCustomizeDialog(state),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
            SizedBox(width: isCompactTv ? 8 : 14),
            // Right: Unified Floating Capsule Action Strip
            Container(
              height: capsuleHeight,
              padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 3),
              decoration: BoxDecoration(
                color: VideoPlatformTheme.bgElevated,
                borderRadius: BorderRadius.circular(capsuleHeight / 2),
                border: Border.all(color: VideoPlatformTheme.borderSubtle),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _buildTvHeaderActionPill(
                    icon: Icons.video_library_rounded,
                    label:
                        activeSource?.name ??
                        (state.isConnecting ? '加载中...' : '切换媒体库'),
                    highlighted: activeSource != null,
                    pillHeight: pillHeight,
                    compact: isCompactTv,
                    iconOnlyWhenUnfocused: isVeryNarrowTv && _selectedIndex != 0,
                    maxLabelWidth: isCompactTv ? 74 : 118,
                    onTap:
                        state.sources.isEmpty
                            ? null
                            : () {
                              SourcePickerDialog.show(
                                context,
                                sources: state.visibleSources,
                                selectedSource: state.selectedSource,
                                appState: state,
                                onSelect: (src) {
                                  _selectTab(0);
                                  state.selectVodSource(src);
                                },
                              );
                            },
                  ),
                  const SizedBox(width: 4),
                  _buildTvHeaderActionPill(
                    icon: Icons.search_rounded,
                    label:
                        state.searchKeyword.isNotEmpty
                            ? '搜索: ${state.searchKeyword}'
                            : '搜索',
                    highlighted: state.searchKeyword.isNotEmpty,
                    pillHeight: pillHeight,
                    compact: isCompactTv,
                    iconOnlyWhenUnfocused:
                        isVeryNarrowTv && state.searchKeyword.isEmpty,
                    maxLabelWidth: isCompactTv ? 72 : 118,
                    onTap: () {
                      if (_selectedIndex != 0) {
                        _selectTab(0);
                      }
                      _showTvSearchInputDialog(state);
                    },
                  ),
                  const SizedBox(width: 4),
                  _buildTvHeaderActionPill(
                    icon:
                        proxyEnabled
                            ? Icons.vpn_lock_rounded
                            : Icons.public_off_rounded,
                    label:
                        proxyEnabled
                            ? (activeProxyNode?.displayTitle ?? '代理已开')
                            : '直连',
                    highlighted: proxyEnabled,
                    pillHeight: pillHeight,
                    compact: isCompactTv,
                    iconOnlyWhenUnfocused: isVeryNarrowTv,
                    maxLabelWidth: isCompactTv ? 68 : 118,
                    onTap: () => _selectTab(6),
                  ),
                  const SizedBox(width: 4),
                  _buildTvHeaderActionPill(
                    icon: Icons.tv_rounded,
                    label: 'TV模式',
                    highlighted: false,
                    pillHeight: pillHeight,
                    compact: isCompactTv,
                    iconOnlyWhenUnfocused: isVeryNarrowTv,
                    onTap: () {
                      state.setTvMode(false);
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(
                          duration: Duration(seconds: 2),
                          content: Text('已切换回标准桌面/触屏模式'),
                        ),
                      );
                    },
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildTvNavTabButton({
    required int index,
    required IconData icon,
    required String label,
    int badgeCount = 0,
    double pillHeight = 38,
    bool compact = false,
  }) {
    final selected = _selectedIndex == index;
    final focusedFg =
        ThemeData.estimateBrightnessForColor(VideoPlatformTheme.accent) ==
                Brightness.light
            ? Colors.black
            : Colors.white;
    return TvInkWell(
      showFocusOverlay: false,
      focusNode: _sidebarTabFocusNodes[index],
      borderRadius: BorderRadius.circular(20),
      onFocusChange: (_) {
        if (mounted) setState(() {});
      },
      onTap: () {
        if (selected && _isUtilityTab(index)) {
          _navigateBackToPreviousTab();
        } else {
          _selectTab(index);
        }
      },
      child: Builder(
        builder: (ctx) {
          final isFocused = Focus.of(ctx).hasPrimaryFocus;
          if (isFocused) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (ctx.mounted) {
                Scrollable.ensureVisible(
                  ctx,
                  alignment: 0.5,
                  duration: const Duration(milliseconds: 140),
                );
              }
            });
          }
          return AnimatedScale(
            scale: isFocused ? 1.05 : 1.0,
            duration: const Duration(milliseconds: 140),
            child: Container(
              height: pillHeight,
              padding: EdgeInsets.symmetric(horizontal: compact ? 9 : 14),
              decoration: BoxDecoration(
                color:
                    isFocused
                        ? VideoPlatformTheme.accent
                        : (selected
                            ? VideoPlatformTheme.accent.withValues(alpha: 0.20)
                            : Colors.transparent),
                borderRadius: BorderRadius.circular(20),
                border: Border.all(
                  color:
                      isFocused
                          ? VideoPlatformTheme.tvFocusBorderColor
                          : (selected
                              ? VideoPlatformTheme.accent
                              : Colors.transparent),
                  width: isFocused ? 2.2 : 1.4,
                ),
                boxShadow:
                    isFocused
                        ? [
                          BoxShadow(
                            color: VideoPlatformTheme.tvFocusBorderColor
                                .withValues(alpha: 0.50),
                            blurRadius: 12,
                            spreadRadius: 1,
                          ),
                        ]
                        : null,
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    icon,
                    size: compact ? 15.5 : 17,
                    color:
                        isFocused
                            ? focusedFg
                            : (selected
                                ? VideoPlatformTheme.accent
                                : VideoPlatformTheme.textSecondary),
                  ),
                  SizedBox(width: compact ? 4 : 6),
                  Text(
                    label,
                    style: TextStyle(
                      fontSize: compact ? 12.5 : 14,
                      fontWeight:
                          (selected || isFocused)
                              ? FontWeight.w800
                              : FontWeight.w500,
                      color:
                          isFocused
                              ? focusedFg
                              : (selected
                                  ? VideoPlatformTheme.accent
                                  : VideoPlatformTheme.textPrimary),
                    ),
                  ),
                  if (badgeCount > 0) ...[
                    const SizedBox(width: 5),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 5,
                        vertical: 1,
                      ),
                      decoration: BoxDecoration(
                        color:
                            isFocused
                                ? Colors.black
                                : VideoPlatformTheme.accent,
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Text(
                        badgeCount > 99 ? '99+' : '$badgeCount',
                        style: TextStyle(
                          fontSize: 10,
                          fontWeight: FontWeight.w800,
                          color:
                              isFocused
                                  ? VideoPlatformTheme.accent
                                  : Colors.black,
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _buildTvHeaderActionPill({
    required IconData icon,
    required String label,
    required VoidCallback? onTap,
    bool highlighted = false,
    double pillHeight = 38,
    bool compact = false,
    bool iconOnlyWhenUnfocused = false,
    double maxLabelWidth = 118,
  }) {
    final focusedFg =
        ThemeData.estimateBrightnessForColor(VideoPlatformTheme.accent) ==
                Brightness.light
            ? Colors.black
            : Colors.white;
    return TvInkWell(
      showFocusOverlay: false,
      borderRadius: BorderRadius.circular(20),
      onFocusChange: (_) {
        if (mounted) setState(() {});
      },
      onTap: onTap,
      child: Builder(
        builder: (ctx) {
          final isFocused = Focus.of(ctx).hasPrimaryFocus;
          final showText = !iconOnlyWhenUnfocused || isFocused;
          return AnimatedScale(
            scale: isFocused ? 1.05 : 1.0,
            duration: const Duration(milliseconds: 140),
            child: Container(
              height: pillHeight,
              padding: EdgeInsets.symmetric(
                horizontal: showText ? (compact ? 10 : 14) : 9,
              ),
              decoration: BoxDecoration(
                color:
                    isFocused
                        ? VideoPlatformTheme.accent
                        : (highlighted
                            ? VideoPlatformTheme.accent.withValues(alpha: 0.20)
                            : Colors.transparent),
                borderRadius: BorderRadius.circular(20),
                border: Border.all(
                  color:
                      isFocused
                          ? VideoPlatformTheme.tvFocusBorderColor
                          : (highlighted
                              ? VideoPlatformTheme.accent
                              : Colors.transparent),
                  width: isFocused ? 2.2 : 1.4,
                ),
                boxShadow:
                    isFocused
                        ? [
                          BoxShadow(
                            color: VideoPlatformTheme.tvFocusBorderColor
                                .withValues(alpha: 0.50),
                            blurRadius: 12,
                            spreadRadius: 1,
                          ),
                        ]
                        : null,
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    icon,
                    size: compact ? 15.5 : 17,
                    color:
                        isFocused
                            ? focusedFg
                            : (highlighted
                                ? VideoPlatformTheme.accent
                                : VideoPlatformTheme.textSecondary),
                  ),
                  if (showText) ...[
                    SizedBox(width: compact ? 5 : 6),
                    ConstrainedBox(
                      constraints: BoxConstraints(maxWidth: maxLabelWidth),
                      child: Text(
                        label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: compact ? 12.5 : 14,
                          fontWeight:
                              (isFocused || highlighted)
                                  ? FontWeight.w800
                                  : FontWeight.w500,
                          color:
                              isFocused
                                  ? focusedFg
                                  : (highlighted
                                      ? VideoPlatformTheme.accent
                                      : VideoPlatformTheme.textPrimary),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _buildMobileVodTopHeader(
    AppState state, {
    required VodSource? activeSource,
    required Widget Function({double maxWidth}) buildSourceSelectorButton,
    bool isPhoneLandscape = false,
  }) {
    final proxyEnabled = state.proxyService.proxyEnabled;
    return Container(
      height: isPhoneLandscape ? 42 : 52,
      padding: EdgeInsets.symmetric(horizontal: isPhoneLandscape ? 10 : 12),
      decoration: BoxDecoration(
        color: VideoPlatformTheme.bgPrimary,
        border: Border(
          bottom: BorderSide(
            color: VideoPlatformTheme.borderSubtle.withValues(alpha: 0.45),
          ),
        ),
      ),
      child: Row(
        children: [
          // 1. NetEase Filmly Media Library Switcher Capsule
          buildSourceSelectorButton(maxWidth: 100),
          const SizedBox(width: 8),
          // 2. Clean Rounded Search Capsule with inline 全网/单站 pill
          Expanded(
            child: Container(
              height: 36,
              decoration: BoxDecoration(
                color: VideoPlatformTheme.bgCard,
                borderRadius: BorderRadius.circular(18),
                border: Border.all(
                  color: VideoPlatformTheme.borderSubtle.withValues(alpha: 0.7),
                ),
              ),
              child: Row(
                children: [
                  const SizedBox(width: 10),
                  Icon(
                    Icons.search_rounded,
                    size: 16,
                    color: VideoPlatformTheme.textMuted,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: TextField(
                      controller: _searchController,
                      onSubmitted: _submitSearch,
                      textInputAction: TextInputAction.search,
                      style: const TextStyle(fontSize: 13),
                      decoration: InputDecoration(
                        isDense: true,
                        border: InputBorder.none,
                        enabledBorder: InputBorder.none,
                        focusedBorder: InputBorder.none,
                        filled: false,
                        contentPadding: EdgeInsets.zero,
                        hintText:
                            state.aggregatedSearch
                                ? '全网搜电影、剧集、演员...'
                                : '搜索当前媒体库...',
                        hintStyle: TextStyle(
                          fontSize: 12.5,
                          color: VideoPlatformTheme.textMuted,
                        ),
                      ),
                    ),
                  ),
                  if (_searchController.text.isNotEmpty ||
                      state.searchKeyword.isNotEmpty)
                    TvInkWell(
                      borderRadius: BorderRadius.circular(12),
                      onTap: () {
                        _searchController.clear();
                        state.clearSearch();
                        setState(() {});
                      },
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 4),
                        child: Icon(
                          Icons.cancel_rounded,
                          size: 15,
                          color: VideoPlatformTheme.textMuted,
                        ),
                      ),
                    ),
                  TvInkWell(
                    borderRadius: BorderRadius.circular(14),
                    onTap:
                        () =>
                            state.setAggregatedSearch(!state.aggregatedSearch),
                    child: Container(
                      margin: const EdgeInsets.only(right: 4),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 7,
                        vertical: 3,
                      ),
                      decoration: BoxDecoration(
                        color:
                            state.aggregatedSearch
                                ? VideoPlatformTheme.accent.withValues(
                                  alpha: 0.18,
                                )
                                : VideoPlatformTheme.bgElevated,
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(
                          color:
                              state.aggregatedSearch
                                  ? VideoPlatformTheme.accent
                                  : VideoPlatformTheme.borderSubtle,
                        ),
                      ),
                      child: Text(
                        state.aggregatedSearch ? '全网' : '本库',
                        style: TextStyle(
                          fontSize: 10.5,
                          fontWeight: FontWeight.w700,
                          color:
                              state.aggregatedSearch
                                  ? VideoPlatformTheme.accent
                                  : VideoPlatformTheme.textSecondary,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(width: 8),
          // 3. Compact Proxy indicator button (tap -> Proxy settings / back, long-press -> toggle)
          TvInkWell(
            borderRadius: BorderRadius.circular(18),
            onTap: () {
              if (_selectedIndex == 6) {
                _navigateBackToPreviousTab();
              } else {
                _selectTab(6);
              }
            },
            onLongPress:
                () => state.proxyService.setProxyEnabled(!proxyEnabled),
            child: Container(
              width: 34,
              height: 34,
              decoration: BoxDecoration(
                color:
                    proxyEnabled
                        ? VideoPlatformTheme.accent.withValues(alpha: 0.16)
                        : VideoPlatformTheme.bgCard,
                shape: BoxShape.circle,
                border: Border.all(
                  color:
                      proxyEnabled
                          ? VideoPlatformTheme.accent
                          : VideoPlatformTheme.borderSubtle,
                ),
              ),
              child: Stack(
                alignment: Alignment.center,
                children: [
                  Icon(
                    proxyEnabled
                        ? Icons.bolt_rounded
                        : Icons.public_off_rounded,
                    size: 17,
                    color:
                        proxyEnabled
                            ? VideoPlatformTheme.accent
                            : VideoPlatformTheme.textSecondary,
                  ),
                  if (proxyEnabled)
                    Positioned(
                      right: 6,
                      top: 6,
                      child: Container(
                        width: 6,
                        height: 6,
                        decoration: const BoxDecoration(
                          color: Color(0xFF22C55E),
                          shape: BoxShape.circle,
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildMobileContextualTopHeader(
    AppState state, {
    bool isPhoneLandscape = false,
  }) {
    final (IconData icon, String title) = switch (_selectedIndex) {
      2 => (Icons.downloading_rounded, '离线下载与嗅探中心'),
      3 => (Icons.folder_copy_outlined, '本地视频媒体库'),
      4 => (Icons.bookmarks_rounded, '我的片单 · 历史与收藏'),
      6 => (Icons.bolt_rounded, '代理加速与分流'),
      7 => (Icons.terminal_rounded, '系统终端命令行'),
      8 => (Icons.settings_outlined, '偏好与媒体源设置'),
      9 => (Icons.album_rounded, '流光 Hi-Fi 云端音乐厅'),
      10 => (Icons.hub_rounded, '设备互联 · 远程桌面与文件互传'),
      _ => (Icons.video_library_rounded, '流光视频'),
    };
    final isSubPage = _selectedIndex != 4;

    return Container(
      height: isPhoneLandscape ? 40 : 48,
      padding: const EdgeInsets.symmetric(horizontal: 10),
      decoration: BoxDecoration(
        color: VideoPlatformTheme.bgElevated,
        border: Border(
          bottom: BorderSide(color: VideoPlatformTheme.borderSubtle),
        ),
      ),
      child: Row(
        children: [
          if (isSubPage)
            IconButton(
              visualDensity: VisualDensity.compact,
              tooltip: '返回${_tabDisplayName(_resolvePreviousTabIndex())}',
              onPressed: _navigateBackToPreviousTab,
              icon: const Icon(Icons.arrow_back_ios_new_rounded, size: 17),
            )
          else
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 6),
              child: Icon(icon, size: 19, color: VideoPlatformTheme.accent),
            ),
          const SizedBox(width: 4),
          Expanded(
            child: Text(
              title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 15,
                fontWeight: FontWeight.w700,
                color: VideoPlatformTheme.textPrimary,
              ),
            ),
          ),
          _buildProxyQuickBadge(state),
          const SizedBox(width: 4),
          IconButton(
            visualDensity: VisualDensity.compact,
            tooltip: '更多功能与设置',
            onPressed: () => _showMobileMoreHubSheet(state),
            icon: Icon(
              Icons.apps_rounded,
              size: 20,
              color: VideoPlatformTheme.textSecondary,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildTvRemoteSearchButton(AppState state) {
    return Row(
      children: [
        Expanded(
          child: TvInkWell(
            borderRadius: BorderRadius.circular(6),
            onFocusChange: (_) {
              if (mounted) setState(() {});
            },
            onTap: () => _showTvSearchInputDialog(state),
            child: Builder(
              builder: (ctx) {
                final isFocused = Focus.of(ctx).hasPrimaryFocus;
                return Container(
                  height: 36,
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  decoration: BoxDecoration(
                    color:
                        isFocused
                            ? VideoPlatformTheme.accent.withValues(alpha: 0.22)
                            : VideoPlatformTheme.bgCard,
                    borderRadius: BorderRadius.circular(6),
                    border: Border.all(
                      color:
                          isFocused
                              ? VideoPlatformTheme.accent
                              : VideoPlatformTheme.borderSubtle,
                      width: isFocused ? 2.0 : 1.0,
                    ),
                  ),
                  child: Row(
                    children: [
                      Icon(
                        Icons.search_rounded,
                        size: 17,
                        color:
                            isFocused
                                ? VideoPlatformTheme.accent
                                : VideoPlatformTheme.textMuted,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          state.searchKeyword.isNotEmpty
                              ? '当前搜索: ${state.searchKeyword} (按OK修改)'
                              : (state.aggregatedSearch
                                  ? '按遥控器 OK 键全网搜索影视...'
                                  : '按遥控器 OK 键搜索影视...'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12.5,
                            color:
                                state.searchKeyword.isNotEmpty
                                    ? VideoPlatformTheme.textPrimary
                                    : VideoPlatformTheme.textMuted,
                          ),
                        ),
                      ),
                    ],
                  ),
                );
              },
            ),
          ),
        ),
        const SizedBox(width: 6),
        TvInkWell(
          borderRadius: BorderRadius.circular(6),
          onFocusChange: (_) {
            if (mounted) setState(() {});
          },
          onTap: () => state.setAggregatedSearch(!state.aggregatedSearch),
          child: Builder(
            builder: (ctx) {
              final isFocused = Focus.of(ctx).hasPrimaryFocus;
              return Container(
                height: 36,
                padding: const EdgeInsets.symmetric(horizontal: 10),
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color:
                      isFocused
                          ? VideoPlatformTheme.accent.withValues(alpha: 0.28)
                          : (state.aggregatedSearch
                              ? VideoPlatformTheme.accent.withValues(
                                alpha: 0.16,
                              )
                              : VideoPlatformTheme.bgCard),
                  borderRadius: BorderRadius.circular(6),
                  border: Border.all(
                    color:
                        (state.aggregatedSearch || isFocused)
                            ? VideoPlatformTheme.accent
                            : VideoPlatformTheme.borderSubtle,
                    width: isFocused ? 2.0 : 1.0,
                  ),
                ),
                child: Text(
                  state.aggregatedSearch ? '全网搜' : '单站搜',
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight:
                        (state.aggregatedSearch || isFocused)
                            ? FontWeight.w700
                            : FontWeight.w400,
                    color:
                        (state.aggregatedSearch || isFocused)
                            ? VideoPlatformTheme.accent
                            : VideoPlatformTheme.textSecondary,
                  ),
                ),
              );
            },
          ),
        ),
        if (state.searchKeyword.isNotEmpty) ...[
          const SizedBox(width: 6),
          IconButton(
            tooltip: '清除搜索',
            icon: const Icon(Icons.clear_rounded, size: 17),
            onPressed: () {
              _searchController.clear();
              state.clearSearch();
              setState(() {});
            },
          ),
        ],
      ],
    );
  }

  Future<void> _showTvSearchInputDialog(AppState state) async {
    final ctrl = TextEditingController(text: _searchController.text);
    final submitted = await showDialog<String>(
      context: context,
      builder: (ctx) {
        return AlertDialog(
          backgroundColor: VideoPlatformTheme.bgElevated,
          title: Row(
            children: [
              Icon(
                Icons.search_rounded,
                size: 20,
                color: VideoPlatformTheme.accent,
              ),
              const SizedBox(width: 8),
              const Text(
                '搜索影视资源',
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
              ),
            ],
          ),
          content: SizedBox(
            width: 420,
            child: TextField(
              controller: ctrl,
              autofocus: true,
              textInputAction: TextInputAction.search,
              onSubmitted: (v) => Navigator.of(ctx).pop(v),
              decoration: const InputDecoration(
                hintText: '输入片名、主演或关键词...',
                prefixIcon: Icon(Icons.search_rounded),
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('取消'),
            ),
            FilledButton.icon(
              onPressed: () => Navigator.of(ctx).pop(ctrl.text),
              icon: const Icon(Icons.search_rounded, size: 16),
              label: const Text('开始搜索'),
            ),
          ],
        );
      },
    );
    if (submitted != null && mounted) {
      _searchController.text = submitted;
      _submitSearch(submitted);
    }
  }

  Widget _buildProxyQuickBadge(AppState state) {
    final svc = state.proxyService;
    final enabled = svc.proxyEnabled;
    final active = svc.activeNode;
    final isOnProxyTab = _selectedIndex == 6;
    final prevName = _tabDisplayName(_resolvePreviousTabIndex());

    return TvInkWell(
      borderRadius: BorderRadius.circular(6),
      onFocusChange: (_) {
        if (mounted) setState(() {});
      },
      onTap: () {
        if (isOnProxyTab) {
          _navigateBackToPreviousTab();
        } else {
          _selectTab(6);
        }
      },
      onLongPress: () => svc.setProxyEnabled(!enabled),
      child: Builder(
        builder: (ctx) {
          final isFocused = Focus.of(ctx).hasPrimaryFocus;
          return Tooltip(
            message:
                isOnProxyTab
                    ? '点击返回$prevName · 长按快速开关代理'
                    : (enabled
                        ? '代理已开启 (${active?.displayTitle ?? "未选节点"}) · 点击进入代理与分流管理，长按快速开关'
                        : '代理已关闭 · 点击配置良心云订阅与分场景路由，长按快速开启'),
            child: Container(
              height: 34,
              padding: const EdgeInsets.symmetric(horizontal: 10),
              decoration: BoxDecoration(
                color:
                    isFocused
                        ? VideoPlatformTheme.accent.withValues(alpha: 0.26)
                        : (enabled
                            ? VideoPlatformTheme.accent.withValues(alpha: 0.14)
                            : VideoPlatformTheme.bgCard),
                borderRadius: BorderRadius.circular(6),
                border: Border.all(
                  color:
                      (enabled || isFocused)
                          ? VideoPlatformTheme.accent
                          : VideoPlatformTheme.borderSubtle,
                  width: isFocused ? 2.0 : 1.0,
                ),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    enabled ? Icons.vpn_lock_rounded : Icons.public_off_rounded,
                    size: 15,
                    color:
                        (enabled || isFocused)
                            ? VideoPlatformTheme.accent
                            : VideoPlatformTheme.textSecondary,
                  ),
                  const SizedBox(width: 6),
                  Text(
                    enabled
                        ? (active != null ? active.displayTitle : '代理已开')
                        : '代理关闭',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight:
                          (enabled || isFocused)
                              ? FontWeight.w600
                              : FontWeight.normal,
                      color:
                          (enabled || isFocused)
                              ? VideoPlatformTheme.accent
                              : VideoPlatformTheme.textSecondary,
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _buildTvModeButton(AppState state) {
    final isTv = state.tvMode;
    return IconButton(
      tooltip:
          isTv
              ? '已开启 TV 遥控器大屏模式（Android TV / Apple TV 焦点放大与方向键优化）'
              : '切换为 TV 遥控器大屏模式（适配 Android TV / Apple TV 遥控器）',
      onPressed: () {
        state.setTvMode(!isTv);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            duration: const Duration(seconds: 2),
            content: Text(
              !isTv
                  ? '已开启 TV 大屏模式：已启用遥控器方向键焦点高亮、上下键换台与大尺寸海报网格'
                  : '已切换回标准桌面/触屏模式',
            ),
          ),
        );
      },
      icon: Icon(
        Icons.tv_rounded,
        size: 20,
        color:
            isTv ? VideoPlatformTheme.accent : VideoPlatformTheme.textSecondary,
      ),
    );
  }

  Widget _buildThemePickerButton(AppState state) {
    return PopupMenuButton<String>(
      tooltip: '切换界面主题',
      icon: Icon(
        Icons.palette_outlined,
        size: 20,
        color: VideoPlatformTheme.accent,
      ),
      onSelected: (themeId) {
        state.setThemeId(themeId);
      },
      itemBuilder:
          (_) =>
              VideoPlatformTheme.presets.map((p) {
                final selected = p.id == state.themeId;
                return PopupMenuItem<String>(
                  value: p.id,
                  child: Row(
                    children: [
                      Container(
                        width: 16,
                        height: 16,
                        decoration: BoxDecoration(
                          color: p.bgPrimary,
                          borderRadius: BorderRadius.circular(4),
                          border: Border.all(color: p.accent, width: 2),
                        ),
                        alignment: Alignment.center,
                        child: Container(
                          width: 6,
                          height: 6,
                          decoration: BoxDecoration(
                            color: p.accent,
                            shape: BoxShape.circle,
                          ),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              p.name,
                              style: TextStyle(
                                fontSize: 13,
                                fontWeight:
                                    selected
                                        ? FontWeight.w600
                                        : FontWeight.w400,
                              ),
                            ),
                            Text(
                              p.subtitle,
                              style: TextStyle(
                                fontSize: 11,
                                color: VideoPlatformTheme.textMuted,
                              ),
                            ),
                          ],
                        ),
                      ),
                      if (selected)
                        Icon(
                          Icons.check_rounded,
                          size: 16,
                          color: VideoPlatformTheme.accent,
                        ),
                    ],
                  ),
                );
              }).toList(),
    );
  }

  Widget _buildDesktopSidebar(AppState state, {VoidCallback? onCollapse}) {
    return Container(
      key: _sidebarContainerKey,
      width: 196,
      decoration: BoxDecoration(
        color: VideoPlatformTheme.bgElevated,
        border: Border(
          right: BorderSide(color: VideoPlatformTheme.borderSubtle),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            height: 40,
            padding: const EdgeInsets.fromLTRB(16, 4, 8, 4),
            decoration: BoxDecoration(
              border: Border(
                bottom: BorderSide(
                  color: VideoPlatformTheme.borderSubtle.withValues(alpha: 0.6),
                ),
              ),
            ),
            child: Row(
              children: [
                Text(
                  '导航菜单',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    color: VideoPlatformTheme.textSecondary,
                  ),
                ),
                const Spacer(),
                IconButton(
                  key: const ValueKey('sidebar_customize_nav_btn'),
                  tooltip: '自定义导航栏（修改标题/增减项目）',
                  visualDensity: VisualDensity.compact,
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                  onPressed: () => _openNavBarCustomizeDialog(state),
                  icon: Icon(
                    Icons.tune_rounded,
                    size: 16,
                    color: VideoPlatformTheme.textSecondary,
                  ),
                ),
                if (onCollapse != null) ...[
                  const SizedBox(width: 4),
                  TvInkWell(
                    borderRadius: BorderRadius.circular(5),
                    onFocusChange: (_) {
                      if (mounted) setState(() {});
                    },
                    onTap: onCollapse,
                    child: Builder(
                      builder: (ctx) {
                        final isFocused = Focus.of(ctx).hasPrimaryFocus;
                        return Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 4,
                          ),
                          decoration: BoxDecoration(
                            color:
                                isFocused
                                    ? VideoPlatformTheme.accent
                                    : VideoPlatformTheme.accent.withValues(
                                      alpha: 0.14,
                                    ),
                            borderRadius: BorderRadius.circular(5),
                            border: Border.all(
                              color:
                                  isFocused
                                      ? Colors.white
                                      : VideoPlatformTheme.accent,
                              width: isFocused ? 2.0 : 1.0,
                            ),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                Icons.chevron_left_rounded,
                                size: 16,
                                color:
                                    isFocused
                                        ? Colors.white
                                        : VideoPlatformTheme.accent,
                              ),
                              Text(
                                '收起侧栏',
                                style: TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w700,
                                  color:
                                      isFocused
                                          ? Colors.white
                                          : VideoPlatformTheme.accent,
                                ),
                              ),
                            ],
                          ),
                        );
                      },
                    ),
                  ),
                ],
              ],
            ),
          ),
          Expanded(
            child: SingleChildScrollView(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (final nav in state.visibleNavItems)
                    if (nav.tabIndex != 8)
                      _buildSidebarItem(
                        index: nav.tabIndex,
                        icon: _navMetaForTab(nav.tabIndex, state).icon,
                        label: state.navTitleForTab(nav.tabIndex),
                        badgeCount:
                            _navMetaForTab(nav.tabIndex, state).badgeCount,
                      ),
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 1.5,
                    ),
                    child: TvInkWell(
                      key: const ValueKey('sidebar_quick_clipboard_btn'),
                      borderRadius: BorderRadius.circular(6),
                      onTap: _openGlobalClipboardManager,
                      child: Container(
                        height: 34,
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Row(
                          children: [
                            Icon(
                              Icons.content_paste_go_rounded,
                              size: 16.5,
                              color: VideoPlatformTheme.textSecondary,
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Text(
                                '剪贴板互通',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 13,
                                  fontWeight: FontWeight.w500,
                                  color: VideoPlatformTheme.textSecondary,
                                ),
                              ),
                            ),
                            if (PeerMeshService
                                    .instance
                                    .unreadRemoteClipboardCount >
                                0)
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 6,
                                  vertical: 1.5,
                                ),
                                decoration: BoxDecoration(
                                  color: VideoPlatformTheme.accent,
                                  borderRadius: BorderRadius.circular(10),
                                ),
                                child: Text(
                                  '${PeerMeshService.instance.unreadRemoteClipboardCount}',
                                  style: const TextStyle(
                                    fontSize: 10.5,
                                    fontWeight: FontWeight.w700,
                                    color: Colors.black,
                                  ),
                                ),
                              )
                            else if (PeerMeshService
                                .instance
                                .clipboardHistory
                                .isNotEmpty)
                              Text(
                                '${PeerMeshService.instance.clipboardHistory.length}',
                                style: TextStyle(
                                  fontSize: 11,
                                  color: VideoPlatformTheme.textMuted,
                                ),
                              ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
          const Divider(height: 1),
          if (onCollapse != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(10, 4, 10, 2),
              child: TvInkWell(
                borderRadius: BorderRadius.circular(6),
                onFocusChange: (_) {
                  if (mounted) setState(() {});
                },
                onTap: onCollapse,
                child: Builder(
                  builder: (ctx) {
                    final isFocused = Focus.of(ctx).hasPrimaryFocus;
                    return Container(
                      height: 36,
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      decoration: BoxDecoration(
                        color:
                            isFocused
                                ? VideoPlatformTheme.accent.withValues(
                                  alpha: 0.32,
                                )
                                : VideoPlatformTheme.bgCard,
                        borderRadius: BorderRadius.circular(6),
                        border: Border.all(
                          color:
                              isFocused
                                  ? Colors.white
                                  : VideoPlatformTheme.borderSubtle,
                          width: isFocused ? 2.2 : 1.0,
                        ),
                      ),
                      child: Row(
                        children: [
                          Icon(
                            Icons.first_page_rounded,
                            size: 18,
                            color:
                                isFocused
                                    ? Colors.white
                                    : VideoPlatformTheme.accent,
                          ),
                          const SizedBox(width: 10),
                          Text(
                            '收起导航侧栏',
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600,
                              color:
                                  isFocused
                                      ? Colors.white
                                      : VideoPlatformTheme.accent,
                            ),
                          ),
                        ],
                      ),
                    );
                  },
                ),
              ),
            ),
          _buildSidebarItem(
            index: 8,
            icon: Icons.settings_outlined,
            label: state.navTitleForTab(8),
            badgeCount: AppUpdateService.instance.shouldShowBadge ? 1 : 0,
          ),
          if (AppUpdateService.instance.shouldShowBadge &&
              AppUpdateService.instance.latestRelease != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 2, 12, 2),
              child: TvInkWell(
                borderRadius: BorderRadius.circular(6),
                onTap: () => showAppUpdateDialog(context),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 5,
                  ),
                  decoration: BoxDecoration(
                    color: VideoPlatformTheme.accent.withValues(alpha: 0.16),
                    borderRadius: BorderRadius.circular(6),
                    border: Border.all(
                      color: VideoPlatformTheme.accent.withValues(alpha: 0.55),
                    ),
                  ),
                  child: Row(
                    children: [
                      Icon(
                        Icons.system_update_alt_rounded,
                        size: 13,
                        color: VideoPlatformTheme.accent,
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          '新版本 ${AppUpdateService.instance.latestRelease!.displayVersion} · 点击升级',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w700,
                            color: VideoPlatformTheme.accent,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
            child: Text(
              '流光视频 ${(Platform.isAndroid || Platform.isIOS || MediaQuery.sizeOf(context).width < 680) ? state.appShortVersion : state.appFullVersion}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 10.5,
                color: VideoPlatformTheme.textMuted,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildCollapsedSidebarExpandHandle() {
    return Material(
      color: Colors.transparent,
      child: TvInkWell(
        borderRadius: const BorderRadius.horizontal(right: Radius.circular(8)),
        onFocusChange: (_) {
          if (mounted) setState(() {});
        },
        onTap: () {
          setState(() {
            _isSidebarCollapsed = false;
            _isMobileSidebarOpen = true;
          });
        },
        child: Builder(
          builder: (ctx) {
            final isFocused = Focus.of(ctx).hasPrimaryFocus;
            return Tooltip(
              message: '展开左侧导航菜单',
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 8),
                decoration: BoxDecoration(
                  color:
                      isFocused
                          ? VideoPlatformTheme.accent
                          : VideoPlatformTheme.bgElevated.withValues(
                            alpha: 0.92,
                          ),
                  borderRadius: const BorderRadius.horizontal(
                    right: Radius.circular(8),
                  ),
                  border: Border.all(
                    color:
                        isFocused
                            ? Colors.white
                            : VideoPlatformTheme.borderStrong,
                    width: isFocused ? 2.2 : 1.0,
                  ),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.last_page_rounded,
                      size: 16,
                      color:
                          isFocused ? Colors.white : VideoPlatformTheme.accent,
                    ),
                    if (isFocused) ...[
                      const SizedBox(width: 3),
                      const Text(
                        '展开导航',
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w700,
                          color: Colors.white,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            );
          },
        ),
      ),
    );
  }

  Widget _buildSidebarItem({
    required int index,
    required IconData icon,
    required String label,
    int badgeCount = 0,
  }) {
    final selected = _selectedIndex == index;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
      child: TvInkWell(
        focusNode: _sidebarTabFocusNodes[index],
        borderRadius: BorderRadius.circular(6),
        focusColor: VideoPlatformTheme.accent.withValues(alpha: 0.28),
        onFocusChange: (_) {
          if (mounted) setState(() {});
        },
        onTap: () {
          if (selected && _isUtilityTab(index)) {
            _navigateBackToPreviousTab();
          } else {
            _selectTab(index);
          }
        },
        child: Builder(
          builder: (ctx) {
            final isFocused = Focus.of(ctx).hasPrimaryFocus;
            return Container(
              height: 38,
              padding: const EdgeInsets.symmetric(horizontal: 12),
              decoration: BoxDecoration(
                color:
                    isFocused
                        ? VideoPlatformTheme.accent.withValues(alpha: 0.26)
                        : (selected
                            ? VideoPlatformTheme.accent.withValues(alpha: 0.15)
                            : Colors.transparent),
                borderRadius: BorderRadius.circular(6),
                border: Border.all(
                  color:
                      isFocused
                          ? VideoPlatformTheme.accent
                          : Colors.transparent,
                  width: isFocused ? 2.0 : 1.0,
                ),
              ),
              child: Row(
                children: [
                  Icon(
                    icon,
                    size: 18,
                    color:
                        (selected || isFocused)
                            ? VideoPlatformTheme.accent
                            : VideoPlatformTheme.textSecondary,
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      label,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: (selected || isFocused)
                            ? (VideoPlatformTheme.windowsBundledFontLoaded
                                ? FontWeight.w700
                                : FontWeight.w600)
                            : (VideoPlatformTheme.windowsBundledFontLoaded
                                ? FontWeight.w500
                                : FontWeight.w400),
                        color:
                            (selected || isFocused)
                                ? VideoPlatformTheme.accent
                                : VideoPlatformTheme.textPrimary,
                      ),
                    ),
                  ),
                  if (badgeCount > 0)
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 1,
                      ),
                      decoration: BoxDecoration(
                        color: VideoPlatformTheme.accent,
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Text(
                        '$badgeCount',
                        style: const TextStyle(
                          fontSize: 10,
                          color: Colors.white,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                ],
              ),
            );
          },
        ),
      ),
    );
  }

  Widget _buildPhoneLandscapeNavRail(AppState state) {
    final activeTasks = state.activeTasksCount;
    final railTabIds = state.visibleNavItems
        .map((e) => e.tabIndex)
        .where((id) => id != 8)
        .take(4)
        .toList();
    final moreSelected = !railTabIds.contains(_selectedIndex);
    final moreLabel = moreSelected
        ? state.navTitleForTab(_selectedIndex, short: true)
        : '更多';

    final items = <
      ({
        IconData icon,
        IconData activeIcon,
        String label,
        bool selected,
        int badge,
        VoidCallback onTap,
      })
    >[
      for (final tabId in railTabIds)
        (
          icon: _navMetaForTab(tabId, state).icon,
          activeIcon: _navMetaForTab(tabId, state).activeIcon,
          label: state.navTitleForTab(tabId, short: true),
          selected: _selectedIndex == tabId,
          badge: _navMetaForTab(tabId, state).badgeCount,
          onTap: () => _selectTab(tabId),
        ),
      (
        icon: Icons.apps_rounded,
        activeIcon: Icons.apps_rounded,
        label: moreLabel,
        selected: moreSelected,
        badge: activeTasks,
        onTap: () => _showMobileMoreHubSheet(state),
      ),
    ];

    return Container(
      key: const ValueKey('phone_landscape_nav_rail'),
      width: 60,
      decoration: BoxDecoration(
        color: VideoPlatformTheme.bgElevated,
        border: Border(
          right: BorderSide(color: VideoPlatformTheme.borderSubtle),
        ),
      ),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.spaceEvenly,
        children: [
          for (final item in items)
            Expanded(
              child: TvInkWell(
                onTap: item.onTap,
                child: Center(
                  child: AnimatedContainer(
                    duration: const Duration(milliseconds: 160),
                    width: 48,
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    decoration: BoxDecoration(
                      color:
                          item.selected
                              ? VideoPlatformTheme.accent.withValues(
                                alpha: 0.16,
                              )
                              : Colors.transparent,
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Stack(
                          clipBehavior: Clip.none,
                          children: [
                            Icon(
                              item.selected ? item.activeIcon : item.icon,
                              size: 19,
                              color:
                                  item.selected
                                      ? VideoPlatformTheme.accent
                                      : VideoPlatformTheme.textSecondary,
                            ),
                            if (item.badge > 0)
                              Positioned(
                                right: -7,
                                top: -5,
                                child: Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 3.5,
                                    vertical: 0.5,
                                  ),
                                  decoration: BoxDecoration(
                                    color: const Color(0xFFEF4444),
                                    borderRadius: BorderRadius.circular(8),
                                  ),
                                  child: Text(
                                    item.badge > 99 ? '99+' : '${item.badge}',
                                    style: const TextStyle(
                                      fontSize: 8.5,
                                      fontWeight: FontWeight.w700,
                                      color: Colors.white,
                                    ),
                                  ),
                                ),
                              ),
                          ],
                        ),
                        const SizedBox(height: 2),
                        Text(
                          item.label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 10,
                            fontWeight:
                                item.selected
                                    ? FontWeight.w700
                                    : FontWeight.w500,
                            color:
                                item.selected
                                    ? VideoPlatformTheme.accent
                                    : VideoPlatformTheme.textSecondary,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildMobileBottomBar(AppState state) {
    final primaryTabIds = state.visibleNavItems
        .map((e) => e.tabIndex)
        .where((id) => id != 8)
        .take(3)
        .toList();
    final primaryIdx = primaryTabIds.indexOf(_selectedIndex);
    final navIdx = primaryIdx >= 0 ? primaryIdx : primaryTabIds.length;
    final moreLabel = primaryIdx >= 0
        ? state.navTitleForTab(8, short: true)
        : state.navTitleForTab(_selectedIndex, short: true);

    final isDark = VideoPlatformTheme.isDark;
    final accentColor = VideoPlatformTheme.accent;
    final capsuleBg = VideoPlatformTheme.bgElevated.withValues(
      alpha: isDark ? 0.94 : 0.97,
    );
    final capsuleBorderColor = VideoPlatformTheme.borderSubtle.withValues(
      alpha: isDark ? 0.85 : 0.75,
    );
    final inactiveColor =
        isDark ? VideoPlatformTheme.textSecondary : const Color(0xFF2C2C2E);
    final activePillBg =
        isDark
            ? accentColor.withValues(alpha: 0.16)
            : accentColor.withValues(alpha: 0.10);
    final shadowList = <BoxShadow>[
      BoxShadow(
        color: Colors.black.withValues(alpha: isDark ? 0.38 : 0.09),
        blurRadius: 18,
        offset: const Offset(0, 4),
      ),
    ];

    final activeTasks = state.activeTasksCount;

    final tabs = <
      ({
        IconData icon,
        IconData activeIcon,
        String label,
        int badgeCount,
        Color badgeColor,
        VoidCallback onTap,
      })
    >[
      for (final tabId in primaryTabIds)
        (
          icon: _navMetaForTab(tabId, state).icon,
          activeIcon: _navMetaForTab(tabId, state).activeIcon,
          label: state.navTitleForTab(tabId, short: true),
          badgeCount: _navMetaForTab(tabId, state).badgeCount,
          badgeColor: accentColor,
          onTap: () {
            if (tabId == 5 &&
                _selectedIndex == 5 &&
                state.invokeBackHandlerForTab(5)) {
              return;
            }
            _selectTab(tabId);
          },
        ),
      (
        icon: Icons.settings_rounded,
        activeIcon: Icons.settings_rounded,
        label: moreLabel,
        badgeCount: activeTasks,
        badgeColor: VideoPlatformTheme.success,
        onTap: () => _showMobileMoreHubSheet(state),
      ),
    ];

    return Container(
      color: VideoPlatformTheme.bgPrimary,
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 4, 12, 8),
          child: Row(
            children: [
              // Floating Stadium Capsule Bar
              Expanded(
                child: Container(
                  height: 62,
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(31),
                    boxShadow: shadowList,
                  ),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(31),
                    child: BackdropFilter(
                      filter: ImageFilter.blur(sigmaX: 20, sigmaY: 20),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 4,
                        ),
                        decoration: BoxDecoration(
                          color: capsuleBg,
                          borderRadius: BorderRadius.circular(31),
                          border: Border.all(
                            color: capsuleBorderColor,
                            width: 0.8,
                          ),
                        ),
                        child: Row(
                          children: List.generate(tabs.length, (idx) {
                            final item = tabs[idx];
                            final selected = navIdx == idx;
                            final badgeText =
                                item.badgeCount > 99
                                    ? '99+'
                                    : '${item.badgeCount}';

                            return Expanded(
                              child: GestureDetector(
                                behavior: HitTestBehavior.opaque,
                                onTap: () {
                                  HapticFeedback.selectionClick();
                                  item.onTap();
                                },
                                child: AnimatedContainer(
                                  duration: const Duration(milliseconds: 200),
                                  curve: Curves.easeOutCubic,
                                  decoration: BoxDecoration(
                                    color:
                                        selected
                                            ? activePillBg
                                            : Colors.transparent,
                                    borderRadius: BorderRadius.circular(26),
                                  ),
                                  child: Column(
                                    mainAxisAlignment: MainAxisAlignment.center,
                                    children: [
                                      Stack(
                                        clipBehavior: Clip.none,
                                        alignment: Alignment.center,
                                        children: [
                                          AnimatedScale(
                                            scale: selected ? 1.06 : 1.0,
                                            duration: const Duration(
                                              milliseconds: 180,
                                            ),
                                            curve: Curves.easeOutBack,
                                            child: Icon(
                                              selected
                                                  ? item.activeIcon
                                                  : item.icon,
                                              size: 24,
                                              color:
                                                  selected
                                                      ? accentColor
                                                      : inactiveColor,
                                            ),
                                          ),
                                          if (item.badgeCount > 0)
                                            Positioned(
                                              right: -10,
                                              top: -4,
                                              child: Container(
                                                constraints:
                                                    const BoxConstraints(
                                                      minWidth: 17,
                                                      minHeight: 16,
                                                    ),
                                                padding:
                                                    const EdgeInsets.symmetric(
                                                      horizontal: 4.5,
                                                      vertical: 1,
                                                    ),
                                                decoration: BoxDecoration(
                                                  color: item.badgeColor,
                                                  borderRadius:
                                                      BorderRadius.circular(10),
                                                  border: Border.all(
                                                    color:
                                                        VideoPlatformTheme
                                                            .bgElevated,
                                                    width: 1.5,
                                                  ),
                                                ),
                                                alignment: Alignment.center,
                                                child: Text(
                                                  badgeText,
                                                  style: const TextStyle(
                                                    color: Colors.white,
                                                    fontSize: 9.5,
                                                    fontWeight: FontWeight.w700,
                                                    height: 1.05,
                                                  ),
                                                ),
                                              ),
                                            ),
                                        ],
                                      ),
                                      const SizedBox(height: 2),
                                      Text(
                                        item.label,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 11,
                                          fontWeight:
                                              selected
                                                  ? FontWeight.w700
                                                  : FontWeight.w600,
                                          color:
                                              selected
                                                  ? accentColor
                                                  : inactiveColor,
                                          letterSpacing: 0.1,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            );
                          }),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _showMobileMoreHubSheet(AppState state) {
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: VideoPlatformTheme.bgElevated,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) {
        Widget buildGridTile({
          required int tabIndex,
          required IconData icon,
          required String title,
          required String subtitle,
        }) {
          final selected = _selectedIndex == tabIndex;
          return TvInkWell(
            borderRadius: BorderRadius.circular(12),
            onTap: () {
              Navigator.of(ctx).pop();
              _selectTab(tabIndex);
            },
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              decoration: BoxDecoration(
                color:
                    selected
                        ? VideoPlatformTheme.accent.withValues(alpha: 0.16)
                        : VideoPlatformTheme.bgCard,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(
                  color:
                      selected
                          ? VideoPlatformTheme.accent
                          : VideoPlatformTheme.borderSubtle,
                ),
              ),
              child: Row(
                children: [
                  Container(
                    width: 36,
                    height: 36,
                    decoration: BoxDecoration(
                      color:
                          selected
                              ? VideoPlatformTheme.accent.withValues(
                                alpha: 0.22,
                              )
                              : VideoPlatformTheme.bgPrimary.withValues(
                                alpha: 0.6,
                              ),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Icon(
                      icon,
                      size: 19,
                      color:
                          selected
                              ? VideoPlatformTheme.accent
                              : VideoPlatformTheme.textPrimary,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Text(
                          title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w700,
                            color:
                                selected
                                    ? VideoPlatformTheme.accent
                                    : VideoPlatformTheme.textPrimary,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          subtitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 10.5,
                            color: VideoPlatformTheme.textMuted,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          );
        }

        final proxyEnabled = state.proxyService.proxyEnabled;
        final activeProxy = state.proxyService.activeNode;
        final visibleSources = state.visibleSources;
        final sheetSize = MediaQuery.sizeOf(ctx);
        final isLandscapeSheet =
            sheetSize.width > sheetSize.height && sheetSize.height < 520;

        return SafeArea(
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: sheetSize.height * (isLandscapeSheet ? 0.90 : 0.86),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: EdgeInsets.fromLTRB(
                    16,
                    isLandscapeSheet ? 8 : 10,
                    16,
                    0,
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Center(
                        child: Container(
                          width: 36,
                          height: 4,
                          decoration: BoxDecoration(
                            color: VideoPlatformTheme.borderStrong,
                            borderRadius: BorderRadius.circular(2),
                          ),
                        ),
                      ),
                      SizedBox(height: isLandscapeSheet ? 8 : 14),
                      Row(
                        children: [
                          const AppBrandLogo(size: 28),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  '媒体库与个人中心',
                                  style: TextStyle(
                                    fontSize: 15.5,
                                    fontWeight: FontWeight.w800,
                                    color: VideoPlatformTheme.textPrimary,
                                  ),
                                ),
                                Text(
                                  '当前挂载：${state.selectedSource?.name ?? "未选择"} (${visibleSources.length}个源) · 代理：${proxyEnabled ? (activeProxy?.displayTitle ?? "已开启") : "直连"}',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    color: VideoPlatformTheme.textMuted,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          IconButton(
                            visualDensity: VisualDensity.compact,
                            onPressed: () => Navigator.of(ctx).pop(),
                            icon: const Icon(Icons.close_rounded, size: 20),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
                Flexible(
                  child: SingleChildScrollView(
                    padding: EdgeInsets.fromLTRB(
                      16,
                      isLandscapeSheet ? 6 : 12,
                      16,
                      isLandscapeSheet ? 10 : 16,
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                // NetEase Filmly Quick Media Library Switcher Strip
                if (visibleSources.isNotEmpty) ...[
                  Row(
                    children: [
                      Icon(
                        Icons.storage_rounded,
                        size: 14,
                        color: VideoPlatformTheme.accent,
                      ),
                      const SizedBox(width: 6),
                      Text(
                        '快速切换媒体库片源',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                          color: VideoPlatformTheme.textSecondary,
                        ),
                      ),
                      const Spacer(),
                      TvInkWell(
                        borderRadius: BorderRadius.circular(10),
                        onTap: () {
                          Navigator.of(ctx).pop();
                          SourcePickerDialog.show(
                            context,
                            sources: visibleSources,
                            selectedSource: state.selectedSource,
                            appState: state,
                            onSelect: (src) {
                              _selectTab(0);
                              state.selectVodSource(src);
                            },
                          );
                        },
                        child: Text(
                          '全部 ${visibleSources.length} 个源 ›',
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w600,
                            color: VideoPlatformTheme.accent,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  SizedBox(
                    height: 34,
                    child: ListView.separated(
                      scrollDirection: Axis.horizontal,
                      itemCount: visibleSources.length.clamp(0, 15),
                      separatorBuilder: (_, __) => const SizedBox(width: 8),
                      itemBuilder: (_, idx) {
                        final src = visibleSources[idx];
                        final isCurrent = state.selectedSource?.id == src.id;
                        return TvInkWell(
                          borderRadius: BorderRadius.circular(16),
                          onTap: () {
                            Navigator.of(ctx).pop();
                            _selectTab(0);
                            state.selectVodSource(src);
                          },
                          child: Container(
                            padding: const EdgeInsets.symmetric(horizontal: 12),
                            alignment: Alignment.center,
                            decoration: BoxDecoration(
                              color:
                                  isCurrent
                                      ? VideoPlatformTheme.accent
                                      : VideoPlatformTheme.bgCard,
                              borderRadius: BorderRadius.circular(16),
                              border: Border.all(
                                color:
                                    isCurrent
                                        ? VideoPlatformTheme.accent
                                        : VideoPlatformTheme.borderSubtle,
                              ),
                            ),
                            child: Text(
                              src.name,
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight:
                                    isCurrent
                                        ? FontWeight.w800
                                        : FontWeight.w500,
                                color:
                                    isCurrent
                                        ? Colors.black
                                        : VideoPlatformTheme.textPrimary,
                              ),
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                ],
                const SizedBox(height: 12),
                SizedBox(
                  width: double.infinity,
                  child: FilledButton.tonalIcon(
                    onPressed: () {
                      Navigator.of(ctx).pop();
                      state.requestPickAndOpenLocalFile();
                    },
                    icon: const Icon(Icons.file_open_outlined, size: 17),
                    label: const Text(
                      '打开本地文件（视频 / 音频 / 文档 / 关联软件）',
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Text(
                      '导航项目',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                        color: VideoPlatformTheme.textSecondary,
                      ),
                    ),
                    const Spacer(),
                    TextButton.icon(
                      onPressed: () {
                        Navigator.of(ctx).pop();
                        unawaited(_openNavBarCustomizeDialog(state));
                      },
                      icon: const Icon(Icons.tune_rounded, size: 15),
                      label: const Text(
                        '自定义导航栏',
                        style: TextStyle(fontSize: 12),
                      ),
                    ),
                  ],
                ),
                GridView.count(
                  crossAxisCount: isLandscapeSheet ? 3 : 2,
                  shrinkWrap: true,
                  physics: const NeverScrollableScrollPhysics(),
                  mainAxisSpacing: isLandscapeSheet ? 8 : 10,
                  crossAxisSpacing: isLandscapeSheet ? 8 : 10,
                  childAspectRatio: isLandscapeSheet ? 2.85 : 2.55,
                  children: [
                    for (final nav in state.visibleNavItems)
                      buildGridTile(
                        tabIndex: nav.tabIndex,
                        icon: _navMetaForTab(nav.tabIndex, state).activeIcon,
                        title: state.navTitleForTab(nav.tabIndex),
                        subtitle: _navMetaForTab(nav.tabIndex, state).subtitle,
                      ),
                  ],
                ),
                const SizedBox(height: 14),
                // Quick theme & TV mode & logout bar
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 8,
                  ),
                  decoration: BoxDecoration(
                    color: VideoPlatformTheme.bgCard,
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: VideoPlatformTheme.borderSubtle),
                  ),
                  child: Row(
                    children: [
                      Icon(
                        Icons.palette_outlined,
                        size: 16,
                        color: VideoPlatformTheme.accent,
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: SingleChildScrollView(
                          scrollDirection: Axis.horizontal,
                          child: Row(
                            children:
                                VideoPlatformTheme.presets.map((p) {
                                  final isSel = p.id == state.themeId;
                                  return Padding(
                                    padding: const EdgeInsets.only(right: 6),
                                    child: TvInkWell(
                                      borderRadius: BorderRadius.circular(14),
                                      onTap: () {
                                        state.setThemeId(p.id);
                                        Navigator.of(ctx).pop();
                                      },
                                      child: Container(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 8,
                                          vertical: 4,
                                        ),
                                        decoration: BoxDecoration(
                                          color:
                                              isSel
                                                  ? p.accent.withValues(
                                                    alpha: 0.18,
                                                  )
                                                  : Colors.transparent,
                                          borderRadius: BorderRadius.circular(
                                            14,
                                          ),
                                          border: Border.all(
                                            color:
                                                isSel
                                                    ? p.accent
                                                    : VideoPlatformTheme
                                                        .borderSubtle,
                                          ),
                                        ),
                                        child: Row(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            Container(
                                              width: 8,
                                              height: 8,
                                              decoration: BoxDecoration(
                                                color: p.accent,
                                                shape: BoxShape.circle,
                                              ),
                                            ),
                                            const SizedBox(width: 4),
                                            Text(
                                              p.name,
                                              style: TextStyle(
                                                fontSize: 11,
                                                fontWeight:
                                                    isSel
                                                        ? FontWeight.w600
                                                        : FontWeight.normal,
                                                color:
                                                    isSel
                                                        ? p.accent
                                                        : VideoPlatformTheme
                                                            .textSecondary,
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                    ),
                                  );
                                }).toList(),
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                      TextButton.icon(
                        style: TextButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          foregroundColor: const Color(0xFFEF4444),
                        ),
                        onPressed: () {
                          Navigator.of(ctx).pop();
                          state.logout();
                        },
                        icon: const Icon(Icons.logout_rounded, size: 15),
                        label: const Text('退出', style: TextStyle(fontSize: 12)),
                      ),
                    ],
                  ),
                ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  ({double left, double top, double width, double estHeight})
      _resolveTelegramNotifGeometry({
    required bool isDesktop,
    required Size viewportSize,
    required int itemCount,
  }) {
    final panelWidth = min(
      isDesktop ? 340.0 : 292.0,
      max(220.0, viewportSize.width - 16.0),
    );
    final estHeight = 34.0 + itemCount * 86.0;
    final defaultLeft = max(8.0, viewportSize.width - panelWidth - 14.0);
    const defaultTop = 64.0;
    final pos = _tgNotifManualPosition ?? Offset(defaultLeft, defaultTop);
    final left = pos.dx
        .clamp(8.0, max(8.0, viewportSize.width - panelWidth - 8.0))
        .toDouble();
    final top = pos.dy
        .clamp(8.0, max(8.0, viewportSize.height - 96.0))
        .toDouble();
    return (left: left, top: top, width: panelWidth, estHeight: estHeight);
  }

  ({double left, double top, double width, double estHeight})
      _resolvePeerNotifGeometry({
    required bool isDesktop,
    required Size viewportSize,
    required int itemCount,
  }) {
    final panelWidth = min(
      isDesktop ? 340.0 : 292.0,
      max(220.0, viewportSize.width - 16.0),
    );
    final estHeight = 32.0 + itemCount * 80.0;
    final defaultLeft = max(8.0, viewportSize.width - panelWidth - 16.0);
    final defaultTop =
        max(64.0, viewportSize.height - estHeight - (isDesktop ? 72.0 : 96.0));
    final pos = _peerNotifManualPosition ?? Offset(defaultLeft, defaultTop);
    final left = pos.dx
        .clamp(8.0, max(8.0, viewportSize.width - panelWidth - 8.0))
        .toDouble();
    final top = pos.dy
        .clamp(8.0, max(8.0, viewportSize.height - 96.0))
        .toDouble();
    return (left: left, top: top, width: panelWidth, estHeight: estHeight);
  }

  /// Automatically locates an unoccupied blank area for [GlobalFloatingSpeedBadge]
  /// so it never blocks top-right tab toolbars, sidebar buttons, chat input bars,
  /// mini-player, music dock, or movable notification windows.
  Widget _buildSmartAutoPlacedSpeedBadge({
    required AppState state,
    required bool isDesktop,
    bool isPhoneLandscape = false,
    required bool useOverlaySidebar,
    required bool isSidebarOpen,
    required bool hasMiniPlayer,
    required Size viewportSize,
  }) {
    const badgeW = 148.0;
    const badgeH = 30.0;
    final w = viewportSize.width;
    final h = viewportSize.height;
    final effectiveTv = _isEffectiveTv(state, viewportSize);
    final headerH =
        effectiveTv
            ? (h < 580 ? 52.0 : 64.0)
            : (isDesktop ? 56.0 : (isPhoneLandscape ? 42.0 : 52.0));
    final permanentSidebarOpen =
        isDesktop && !effectiveTv && !useOverlaySidebar && isSidebarOpen;
    final contentLeft =
        permanentSidebarOpen ? 196.0 : (isPhoneLandscape ? 60.0 : 0.0);

    final musicCtrl = CloudMusicController(appState: state);
    final musicDockActive = _selectedIndex != 3 &&
        _selectedIndex != 9 &&
        ((musicCtrl.hasActiveSession && musicCtrl.currentTrack != null) ||
            musicCtrl.isScanningFolders);
    final musicDockH = musicDockActive ? 74.0 : 0.0;

    final occupied = <Rect>[
      // 1. Main top header bar
      Rect.fromLTWH(0, 0, w, headerH),
      // 2. Active tab's top sub-header / category filter / action buttons toolbar
      Rect.fromLTWH(
        contentLeft,
        headerH,
        max(0.0, w - contentLeft),
        isDesktop ? 58.0 : 54.0,
      ),
    ];

    if (permanentSidebarOpen) {
      // Top navigation menu items & bottom collapse/settings items in left sidebar
      // (leaving the middle-lower `Spacer()` blank region unoccupied!)
      occupied.add(Rect.fromLTWH(0, headerH, 196, 442));
      occupied.add(
        Rect.fromLTWH(0, max(headerH, h - musicDockH - 122), 196, 122),
      );
    } else if (!state.tvMode && !useOverlaySidebar) {
      // Collapsed sidebar expand handle at top-left
      occupied.add(Rect.fromLTWH(0, headerH + 6, 46, 50));
    }

    if (musicDockActive) {
      occupied.add(Rect.fromLTWH(0, max(0.0, h - musicDockH), w, musicDockH));
    }

    // Tab-specific bottom or pane control zones
    if (_selectedIndex == 5 || _selectedIndex == 11) {
      // Telegram / WeChat left chat list + bottom message composer/send bar
      if (w - contentLeft >= 700) {
        occupied.add(Rect.fromLTWH(contentLeft, headerH, 320, h - headerH));
      }
      occupied.add(
        Rect.fromLTWH(
          contentLeft,
          max(0.0, h - musicDockH - 84),
          max(0.0, w - contentLeft),
          84,
        ),
      );
    } else if (_selectedIndex == 7 || _selectedIndex == 10) {
      // Terminal command prompt / PeerMesh bottom control dock
      occupied.add(
        Rect.fromLTWH(
          contentLeft,
          max(0.0, h - musicDockH - 86),
          max(0.0, w - contentLeft),
          86,
        ),
      );
    } else if (_selectedIndex == 9) {
      // Music standalone bottom playback deck
      occupied.add(
        Rect.fromLTWH(contentLeft, max(0.0, h - 104), max(0.0, w - contentLeft), 104),
      );
    }

    // Dynamic floating overlays
    if (hasMiniPlayer) {
      if (_isMiniPlayerMinimized) {
        occupied.add(
          Rect.fromLTWH(max(0.0, w - 304), max(0.0, h - musicDockH - 66), 296, 54),
        );
      } else {
        occupied.add(
          Rect.fromLTWH(max(0.0, w - 372), max(0.0, h - musicDockH - 252), 364, 244),
        );
      }
    }
    final usesNativeNotifOverlay =
        state.telegramNotifications.usesNativeFloatingOverlay;
    final tgItems = state.telegramNotifications.pendingNotifications;
    if (!usesNativeNotifOverlay && tgItems.isNotEmpty) {
      final g = _resolveTelegramNotifGeometry(
        isDesktop: isDesktop,
        viewportSize: viewportSize,
        itemCount: min(4, tgItems.length),
      );
      occupied.add(Rect.fromLTWH(g.left, g.top, g.width, g.estHeight));
    }
    final peerItems = PeerMeshService.instance.pendingToastMessages;
    if (!usesNativeNotifOverlay && peerItems.isNotEmpty) {
      final g = _resolvePeerNotifGeometry(
        isDesktop: isDesktop,
        viewportSize: viewportSize,
        itemCount: min(3, peerItems.length),
      );
      occupied.add(Rect.fromLTWH(g.left, g.top, g.width, g.estHeight));
    }

    final bottomSafeY = max(headerH + 64.0, h - musicDockH - badgeH - 14.0);
    final belowSubHeaderY = headerH + (isDesktop ? 64.0 : 58.0);

    final candidates = <({Offset pos, bool insideHeaderGap})>[
      // Priority 1: Empty blank Spacer() slot inside open desktop left sidebar (0 overlap with content!)
      if (permanentSidebarOpen && (h - musicDockH - headerH) >= 595)
        (
          pos: Offset(22.0, h - musicDockH - 156.0),
          insideHeaderGap: false,
        ),
      // Priority 2: Wide desktop top header blank middle gap between search box and right buttons
      if (isDesktop && !state.tvMode && w >= 1360)
        (
          pos: Offset((w * 0.50).clamp(660.0, w - 545.0), 13.0),
          insideHeaderGap: true,
        ),
      // Priority 3: Bottom-right unoccupied margin (above music dock, clear of toolbars)
      (
        pos: Offset(max(contentLeft + 12.0, w - badgeW - 18.0), bottomSafeY),
        insideHeaderGap: false,
      ),
      // Priority 4: Bottom-left unoccupied content margin
      (
        pos: Offset(contentLeft + 16.0, bottomSafeY),
        insideHeaderGap: false,
      ),
      // Priority 5: Right margin below sub-header toolbar (stepping down if notifications occupy top-right)
      (
        pos: Offset(max(contentLeft + 12.0, w - badgeW - 18.0), belowSubHeaderY),
        insideHeaderGap: false,
      ),
      (
        pos: Offset(
          max(contentLeft + 12.0, w - badgeW - 18.0),
          min(bottomSafeY, belowSubHeaderY + 120.0),
        ),
        insideHeaderGap: false,
      ),
      // Priority 6: Left content margin below sub-header toolbar
      (
        pos: Offset(contentLeft + 16.0, belowSubHeaderY),
        insideHeaderGap: false,
      ),
    ];

    double overlapArea(Offset pos, {required bool ignoreHeader}) {
      final r = Rect.fromLTWH(pos.dx, pos.dy, badgeW, badgeH).inflate(4);
      var area = 0.0;
      for (var i = 0; i < occupied.length; i++) {
        if (ignoreHeader && i == 0) continue;
        final inter = r.intersect(occupied[i]);
        if (inter.width > 0 && inter.height > 0) {
          area += inter.width * inter.height;
        }
      }
      return area;
    }

    Offset chosen = candidates.first.pos;
    var bestOverlap = double.infinity;
    for (final c in candidates) {
      final clamped = Offset(
        c.pos.dx.clamp(8.0, max(8.0, w - badgeW - 8.0)),
        c.pos.dy.clamp(8.0, max(8.0, h - badgeH - 8.0)),
      );
      final ov = overlapArea(clamped, ignoreHeader: c.insideHeaderGap);
      if (ov <= 0.0) {
        chosen = clamped;
        break;
      }
      if (ov < bestOverlap) {
        bestOverlap = ov;
        chosen = clamped;
      }
    }

    return AnimatedPositioned(
      duration: const Duration(milliseconds: 220),
      curve: Curves.easeOutCubic,
      left: chosen.dx,
      top: chosen.dy,
      child: GlobalFloatingSpeedBadge(
        compact: true,
        anchorOffset: chosen,
        viewportSize: viewportSize,
      ),
    );
  }

  Widget _buildTelegramFloatingNotifications(
    AppState state,
    bool isDesktop,
    Size viewportSize,
  ) {
    final items =
        state.telegramNotifications.pendingNotifications.take(4).toList();
    if (items.isEmpty) {
      return const SizedBox.shrink();
    }

    final geom = _resolveTelegramNotifGeometry(
      isDesktop: isDesktop,
      viewportSize: viewportSize,
      itemCount: items.length,
    );

    return Positioned(
      top: geom.top,
      left: geom.left,
      width: geom.width,
      child: GestureDetector(
        behavior: HitTestBehavior.translucent,
        onPanUpdate: (details) {
          setState(() {
            final cur =
                _tgNotifManualPosition ?? Offset(geom.left, geom.top);
            _tgNotifManualPosition = cur + details.delta;
          });
        },
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  MouseRegion(
                    cursor: SystemMouseCursors.move,
                    child: Tooltip(
                      message: '按住拖动通知窗口 · 双击恢复默认位置',
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onDoubleTap: () {
                          setState(() {
                            _tgNotifManualPosition = null;
                          });
                        },
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 9,
                            vertical: 4,
                          ),
                          decoration: BoxDecoration(
                            color: const Color(0xE617212B),
                            borderRadius: BorderRadius.circular(14),
                            border: Border.all(
                              color: const Color(0xFF3E99EE)
                                  .withValues(alpha: 0.45),
                            ),
                          ),
                          child: const Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                Icons.drag_indicator_rounded,
                                size: 13,
                                color: Color(0xFF5EB5F7),
                              ),
                              SizedBox(width: 3),
                              Text(
                                '消息通知 (可拖动)',
                                style: TextStyle(
                                  fontSize: 10.5,
                                  fontWeight: FontWeight.w600,
                                  color: Color(0xFFB8D4EC),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                  if (items.length > 1)
                    TvInkWell(
                      borderRadius: BorderRadius.circular(14),
                      onTap: state.telegramNotifications.dismissAll,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 4,
                        ),
                        decoration: BoxDecoration(
                          color: const Color(0xE617212B),
                          borderRadius: BorderRadius.circular(14),
                          border: Border.all(
                            color: const Color(0xFF3E99EE)
                                .withValues(alpha: 0.45),
                          ),
                        ),
                        child: const Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.clear_all_rounded,
                              size: 14,
                              color: Color(0xFF5EB5F7),
                            ),
                            SizedBox(width: 4),
                            Text(
                              '清除全部提醒',
                              style: TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w600,
                                color: Color(0xFF5EB5F7),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ...items.map((item) {
            return Padding(
              key: ValueKey('tg_notif_${item.key}_${item.message.id}'),
              padding: const EdgeInsets.only(bottom: 8),
              child: Material(
                color: const Color(0xF217212B),
                elevation: 10,
                shadowColor: Colors.black87,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12),
                  side: BorderSide(
                    color: const Color(0xFF3E99EE).withValues(alpha: 0.55),
                    width: 1.1,
                  ),
                ),
                child: TvInkWell(
                  borderRadius: BorderRadius.circular(12),
                  onTap:
                      () => state.telegramNotifications.openNotification(
                        item.key,
                      ),
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(12, 10, 8, 10),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Container(
                          width: 34,
                          height: 34,
                          decoration: const BoxDecoration(
                            gradient: LinearGradient(
                              colors: [Color(0xFF42A5F5), Color(0xFF1E88E5)],
                              begin: Alignment.topLeft,
                              end: Alignment.bottomRight,
                            ),
                            shape: BoxShape.circle,
                          ),
                          alignment: Alignment.center,
                          child: const Icon(
                            Icons.send_rounded,
                            size: 16,
                            color: Colors.white,
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Row(
                                children: [
                                  Flexible(
                                    child: Text(
                                      item.count > 1
                                          ? '${item.accountName} · ${item.count} 条新消息'
                                          : item.accountName,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        fontSize: 10.5,
                                        fontWeight: FontWeight.w600,
                                        color: Color(0xFF5EB5F7),
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 2),
                              Text(
                                item.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontSize: 13,
                                  fontWeight: FontWeight.w700,
                                  color: Colors.white,
                                ),
                              ),
                              const SizedBox(height: 3),
                              Text(
                                item.preview,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontSize: 12,
                                  height: 1.3,
                                  color: Color(0xFFD0DCE8),
                                ),
                              ),
                            ],
                          ),
                        ),
                        IconButton(
                          visualDensity: VisualDensity.compact,
                          padding: EdgeInsets.zero,
                          constraints: const BoxConstraints(
                            minWidth: 26,
                            minHeight: 26,
                          ),
                          tooltip: '关闭此会话的消息提醒',
                          onPressed:
                              () =>
                                  state.telegramNotifications.dismiss(item.key),
                          icon: const Icon(
                            Icons.close_rounded,
                            size: 16,
                            color: Colors.white60,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            );
          }),
        ],
        ),
      ),
    );
  }

  Widget _buildScreenForTab(int tabIndex, AppState state) {
    final prevTab = _resolvePreviousTabIndex();
    final prevLabel = _tabDisplayName(prevTab);
    switch (tabIndex) {
      case 0:
        return VodHomeScreen(appState: state);
      case 1:
        return LiveTvScreen(appState: state);
      case 2:
        return DownloadsScreen(appState: state);
      case 3:
        return MediaLibraryScreen(appState: state);
      case 4:
        return LibraryHistoryScreen(appState: state);
      case 5:
        return TelegramScreen(appState: state);
      case 6:
        return ProxyServerScreen(
          appState: state,
          onBackToPrevious: _navigateBackToPreviousTab,
          previousTabLabel: prevLabel,
        );
      case 7:
        return TerminalScreen(appState: state);
      case 8:
        return SettingsScreen(
          appState: state,
          onBackToPrevious: _navigateBackToPreviousTab,
          previousTabLabel: prevLabel,
        );
      case 9:
        return CloudMusicStandaloneScreen(appState: state);
      case 10:
        return PeerMeshScreen(appState: state);
      case 11:
        return WeChatScreen(appState: state);
      case 12:
        return MyDouyinScreen(appState: state);
      default:
        return VodHomeScreen(appState: state);
    }
  }

  Widget _buildPeerFloatingNotifications(
    AppState state,
    bool isDesktop,
    Size viewportSize,
  ) {
    final mesh = PeerMeshService.instance;
    final items = mesh.pendingToastMessages.take(3).toList();
    if (items.isEmpty) {
      return const SizedBox.shrink();
    }

    final geom = _resolvePeerNotifGeometry(
      isDesktop: isDesktop,
      viewportSize: viewportSize,
      itemCount: items.length,
    );

    return Positioned(
      top: geom.top,
      left: geom.left,
      width: geom.width,
      child: GestureDetector(
        behavior: HitTestBehavior.translucent,
        onPanUpdate: (details) {
          setState(() {
            final cur =
                _peerNotifManualPosition ?? Offset(geom.left, geom.top);
            _peerNotifManualPosition = cur + details.delta;
          });
        },
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Align(
              alignment: Alignment.centerLeft,
              child: Padding(
                padding: const EdgeInsets.only(bottom: 6),
                child: MouseRegion(
                  cursor: SystemMouseCursors.move,
                  child: Tooltip(
                    message: '按住拖动互联通知 · 双击恢复默认位置',
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onDoubleTap: () {
                        setState(() {
                          _peerNotifManualPosition = null;
                        });
                      },
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 9,
                          vertical: 4,
                        ),
                        decoration: BoxDecoration(
                          color: const Color(0xE617212B),
                          borderRadius: BorderRadius.circular(14),
                          border: Border.all(
                            color: VideoPlatformTheme.accent
                                .withValues(alpha: 0.55),
                          ),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.drag_indicator_rounded,
                              size: 13,
                              color: VideoPlatformTheme.accent,
                            ),
                            const SizedBox(width: 3),
                            const Text(
                              '互联通知 (可拖动)',
                              style: TextStyle(
                                fontSize: 10.5,
                                fontWeight: FontWeight.w600,
                                color: Colors.white70,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
            ...items.map((msg) {
              return Padding(
                key: ValueKey('peer_notif_${msg.id}'),
                padding: const EdgeInsets.only(bottom: 8),
                child: Material(
                  color: const Color(0xF217212B),
                  elevation: 10,
                  shadowColor: Colors.black87,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                    side: BorderSide(
                      color: VideoPlatformTheme.accent.withValues(alpha: 0.65),
                      width: 1.2,
                    ),
                  ),
                  child: TvInkWell(
                    borderRadius: BorderRadius.circular(12),
                    onTap: () {
                      mesh.dismissToastMessage(msg.id);
                      _selectTab(10);
                    },
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(12, 10, 8, 10),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Container(
                            width: 34,
                            height: 34,
                            decoration: BoxDecoration(
                              color: VideoPlatformTheme.accent.withValues(
                                alpha: 0.2,
                              ),
                              shape: BoxShape.circle,
                            ),
                            alignment: Alignment.center,
                            child: Icon(
                              msg.type == 'file'
                                  ? Icons.folder_shared_rounded
                                  : Icons.hub_rounded,
                              size: 17,
                              color: VideoPlatformTheme.accent,
                            ),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  '设备互联 · 来自 ${msg.senderName}',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 11,
                                    fontWeight: FontWeight.w700,
                                    color: VideoPlatformTheme.accent,
                                  ),
                                ),
                                const SizedBox(height: 3),
                                Text(
                                  msg.text,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    fontSize: 12.5,
                                    color: Colors.white,
                                    height: 1.35,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          IconButton(
                            visualDensity: VisualDensity.compact,
                            padding: EdgeInsets.zero,
                            constraints: const BoxConstraints(
                              minWidth: 26,
                              minHeight: 26,
                            ),
                            onPressed: () => mesh.dismissToastMessage(msg.id),
                            icon: const Icon(
                              Icons.close_rounded,
                              size: 16,
                              color: Colors.white60,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              );
            }),
          ],
        ),
      ),
    );
  }
}

/// Draggable Floating Mini-Player (PiP) Overlay rendered above all tabs
class _FloatingMiniPlayerOverlay extends StatefulWidget {
  final AppState appState;
  final MiniPlayerSession session;
  final ValueChanged<int> onRestoreFullScreen;
  final ValueChanged<bool>? onMinimizedChanged;

  const _FloatingMiniPlayerOverlay({
    super.key,
    required this.appState,
    required this.session,
    required this.onRestoreFullScreen,
    this.onMinimizedChanged,
  });

  @override
  State<_FloatingMiniPlayerOverlay> createState() =>
      _FloatingMiniPlayerOverlayState();
}

class _FloatingMiniPlayerOverlayState
    extends State<_FloatingMiniPlayerOverlay> {
  late final Player _player;
  late final VideoController _controller;
  StreamSubscription<Duration>? _posSub;
  StreamSubscription<Duration>? _durSub;
  StreamSubscription<bool>? _playingSub;
  StreamSubscription<bool>? _completedSub;
  StreamSubscription<String>? _errorSub;
  Timer? _autoPlayGuardTimer;
  Timer? _recoveryTimer;
  Timer? _watchdogTimer;

  double _right = 20;
  double _bottom = 20;
  bool _isLargeSize = false;
  bool _isMinimized = false;
  bool _isMuted = GlobalVideoVolumeController.instance.isMuted;
  double _volume = GlobalVideoVolumeController.instance.effectiveVolume;
  bool _hasAppliedInitialSeek = false;
  int _pendingSeekSeconds = 0;
  bool _userPaused = false;
  bool _isRecovering = false;
  int _playbackOpenSequence = 0;
  Resolved115Stream? _acceleratedStream;
  bool get _is115Playback =>
      _acceleratedStream != null || widget.session.is115Playback;
  String get _selectedStreamUrl =>
      _acceleratedStream?.proxyStreamUrl ?? widget.session.streamUrl;
  int _consecutiveRecoveries = 0;
  Duration _lastKnownPosition = Duration.zero;
  Duration _lastKnownDuration = Duration.zero;
  Duration? _sliderPreviewPos;
  final TelegramSeekGuard _seekGuard = TelegramSeekGuard();
  DateTime _lastPositionAdvanceAt = DateTime.now();
  DateTime _lastProgressSave = DateTime.fromMillisecondsSinceEpoch(0);
  String _lastMiniRouteSignature = '';
  bool _pendingMiniRouteReloadOnPlay = false;

  String _computeMiniRouteSignature() {
    final svc = widget.appState.proxyService;
    final scenario = _playbackScenario;
    final effective = svc.resolveEffectiveRoute(scenario);
    final nodeId =
        effective == ScenarioRouteMode.proxyNode
            ? (svc.resolveNodeForScenario(scenario)?.id ?? '')
            : '';
    return '${svc.proxyEnabled}|${effective.name}|$nodeId';
  }

  void _onExternalProxyServiceChanged() {
    if (!mounted) return;
    final nextSig = _computeMiniRouteSignature();
    if (nextSig == _lastMiniRouteSignature) return;
    _lastMiniRouteSignature = nextSig;
    if (_is115Playback) return;
    _recoveryTimer?.cancel();
    _isRecovering = false;
    if (_userPaused && !widget.session.isLive) {
      _pendingMiniRouteReloadOnPlay = true;
      return;
    }
    final resume =
        widget.session.isLive
            ? null
            : _lastKnownPosition.inSeconds;
    unawaited(_startPlayback(overrideResumeSeconds: resume));
  }

  @override
  void initState() {
    super.initState();
    _pendingSeekSeconds = widget.session.initialPositionSeconds;
    if (_pendingSeekSeconds > 0) {
      _lastKnownPosition = Duration(seconds: _pendingSeekSeconds);
    }
    _player = Player(
      configuration: PlayerConfiguration(
        bufferSize:
            (Platform.isAndroid || Platform.isIOS)
                ? 64 * 1024 * 1024
                : 128 * 1024 * 1024,
      ),
    );
    _controller = VideoController(
      _player,
      configuration: VideoControllerConfiguration(
        hwdec: Platform.isAndroid ? 'mediacodec-copy' : null,
        enableHardwareAcceleration: true,
      ),
    );
    _posSub = _player.stream.position.listen(_onPosition);
    _durSub = _player.stream.duration.listen(_onDuration);
    _playingSub = _player.stream.playing.listen(_onPlayingChanged);
    _completedSub = _player.stream.completed.listen(_onCompleted);
    _errorSub = _player.stream.error.listen(_onError);
    _watchdogTimer = Timer.periodic(
      const Duration(seconds: 4),
      (_) => _checkPlaybackHealth(),
    );
    _lastMiniRouteSignature = _computeMiniRouteSignature();
    widget.appState.proxyService.addListener(_onExternalProxyServiceChanged);
    GlobalVideoVolumeController.instance.attachVideoPlayer(_player);
    GlobalVideoVolumeController.instance.addListener(
      _onGlobalVideoVolumeChanged,
    );
    _onGlobalVideoVolumeChanged();
    _startPlayback();
  }

  void _onGlobalVideoVolumeChanged() {
    if (!mounted) return;
    final global = GlobalVideoVolumeController.instance;
    final nextMuted = global.isMuted;
    final nextVol = global.effectiveVolume;
    if (_isMuted != nextMuted || (_volume - nextVol).abs() > 0.1) {
      setState(() {
        _isMuted = nextMuted;
        _volume = nextVol;
      });
    }
  }

  @override
  void didUpdateWidget(covariant _FloatingMiniPlayerOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.session.streamUrl != widget.session.streamUrl ||
        oldWidget.session.is115Playback != widget.session.is115Playback) {
      _acceleratedStream = null;
      _userPaused = false;
      _isRecovering = false;
      _consecutiveRecoveries = 0;
      _hasAppliedInitialSeek = false;
      _pendingSeekSeconds = widget.session.initialPositionSeconds;
      _lastKnownPosition =
          _pendingSeekSeconds > 0
              ? Duration(seconds: _pendingSeekSeconds)
              : Duration.zero;
      _lastKnownDuration = Duration.zero;
      _sliderPreviewPos = null;
      _seekGuard.clear();
      _lastPositionAdvanceAt = DateTime.now();
      if (_isMinimized) {
        _isMinimized = false;
        widget.onMinimizedChanged?.call(false);
      }
      _startPlayback();
    }
  }

  bool _isNonFatalDecodeError(String err) {
    final lower = err.toLowerCase();
    return lower.contains('error while decoding') ||
        lower.contains('decoding frame') ||
        lower.contains('co located pocs') ||
        lower.contains('reference picture missing') ||
        lower.contains('non-existing pps') ||
        lower.contains('non-existing sps') ||
        lower.contains('invalid data found when processing input') ||
        lower.contains('concealing') ||
        lower.contains('packet corrupt') ||
        lower.contains('missing picture in access unit') ||
        lower.contains('no frame!') ||
        lower.contains('discarding') ||
        lower.contains('overread') ||
        lower.contains(' cabac ') ||
        lower.contains('deblocking') ||
        lower.contains('pps id out of range');
  }

  Future<void> _configureMiniNativePlayer() async {
    try {
      final dynamic platform = _player.platform;
      final isMobileOrTv = Platform.isAndroid || Platform.isIOS;
      final props = <String, String>{
        'hwdec': Platform.isAndroid ? 'mediacodec-copy' : 'auto-safe',
        'hwdec-codecs': 'h264,hevc,vp8,vp9,av1',
        'vd-lavc-check-hw-profile': 'yes',
        'vd-lavc-software-fallback': 'yes',
        'vd-lavc-dr': 'yes',
        'vd-lavc-fast': 'yes',
        'vd-lavc-skiploopfilter': 'nonref',
        'cache': 'yes',
        'cache-on-disk': 'no',
        'cache-secs': widget.session.isLive ? '45' : '120',
        'cache-pause': 'yes',
        'cache-pause-initial': 'no',
        'cache-pause-wait': widget.session.isLive ? '0.8' : '0.5',
        'demuxer-thread': 'yes',
        'demuxer-max-bytes': isMobileOrTv ? '100663296' : '167772160',
        'demuxer-max-back-bytes': isMobileOrTv ? '25165824' : '33554432',
        'demuxer-readahead-secs': widget.session.isLive ? '30' : '60',
        'stream-buffer-size': '131072',
        'demuxer-lavf-probesize': widget.session.isLive ? '524288' : '1048576',
        'demuxer-lavf-analyzeduration': widget.session.isLive ? '0.6' : '1.0',
        'demuxer-mkv-probe-start-time': 'no',
        'demuxer-mkv-probe-video-duration': 'no',
        'framedrop': 'vo',
        'vd-lavc-threads': '0',
        'ad-lavc-threads': '0',
        'mute': 'no',
        'volume': GlobalVideoVolumeController.instance.effectiveVolume
            .round()
            .toString(),
        'ad-lavc-downmix': 'yes',
        'audio-channels': 'stereo',
        'network-timeout': '15',
        'tls-verify': 'no',
        'keep-open': 'no',
        if (!widget.session.isLive)
          'hr-seek': _playbackScenario == RequestScenario.telegram ? 'yes' : 'no',
        if (!widget.session.isLive) 'hr-seek-framedrop': 'yes',
        'stream-lavf-o':
            'reconnect=1,reconnect_streamed=1,reconnect_on_network_error=1,reconnect_on_http_error=4xx,5xx,reconnect_delay_max=3',
        'demuxer-lavf-o': widget.session.isLive
            ? 'fpsprobesize=5,seg_max_retry=10,http_persistent=0,http_multiple=0,allowed_extensions=ALL,protocol_whitelist=file,http,https,httpproxy,tcp,tls,crypto,data,rtp,udp,subfile'
            : 'seg_max_retry=10,http_persistent=0,http_multiple=0,allowed_extensions=ALL,protocol_whitelist=file,http,https,httpproxy,tcp,tls,crypto,data,rtp,udp,subfile',
        if (widget.session.isLive) ...{'loop-playlist': 'inf'},
      };
      await Future.wait(
        props.entries.map(
          (entry) => Future<void>(() async {
            try {
              await platform.setProperty(entry.key, entry.value);
            } catch (_) {}
          }),
        ),
      );
    } catch (_) {}
  }

  static String _unwrapRelayUrlIfNeeded(String url) {
    if (!url.contains('/__m3u8_proxy__/')) return url;
    try {
      final uri = Uri.tryParse(url);
      final encoded =
          uri?.queryParameters['u'] ?? uri?.queryParameters['url'] ?? '';
      if (encoded.isNotEmpty) {
        final decoded = utf8.decode(
          base64Url.decode(base64Url.normalize(encoded)),
          allowMalformed: true,
        );
        if (decoded.startsWith('http://') || decoded.startsWith('https://')) {
          return decoded;
        }
      }
    } catch (_) {}
    return url;
  }

  RequestScenario get _playbackScenario {
    if (widget.session.isLive) return RequestScenario.liveStream;
    final original = _unwrapRelayUrlIfNeeded(widget.session.streamUrl);
    return original.contains('/api/telegram/')
        ? RequestScenario.telegram
        : RequestScenario.vodStream;
  }

  Future<void> _startPlayback({int? overrideResumeSeconds}) async {
    _pendingMiniRouteReloadOnPlay = false;
    _lastMiniRouteSignature = _computeMiniRouteSignature();
    final openSequence = ++_playbackOpenSequence;
    bool isCurrent() => mounted && openSequence == _playbackOpenSequence;
    if (overrideResumeSeconds != null && overrideResumeSeconds > 2) {
      _pendingSeekSeconds = overrideResumeSeconds;
      _hasAppliedInitialSeek = false;
    }
    final is115Playback = _is115Playback;
    final headers =
        _acceleratedStream?.playbackHeaders ?? widget.session.headers;
    var streamUrl =
        is115Playback
            ? _selectedStreamUrl
            : _unwrapRelayUrlIfNeeded(_selectedStreamUrl);
    final scenario = _playbackScenario;
    if (scenario == RequestScenario.telegram) _seekGuard.opening();
    if (!is115Playback && scenario != RequestScenario.liveStream) {
      final relayed = await widget.appState.proxyService
          .resolveProxiedStreamUrl(
            scenario,
            streamUrl,
            headers: headers,
            cleanM3u8Ads:
                scenario == RequestScenario.vodStream &&
                widget.appState.vodFilterM3u8Ads,
          );
      if (!isCurrent()) return;
      if (relayed.isNotEmpty) {
        streamUrl = relayed;
      }
    }
    final usingLocalStreamRelay =
        streamUrl.contains('/__m3u8_proxy__/') ||
        streamUrl.contains('://127.0.0.1:') ||
        streamUrl.contains('://localhost:');

    await _configureMiniNativePlayer();
    if (!isCurrent()) return;

    try {
      final dynamic platform = _player.platform;
      final ua =
          headers['User-Agent'] ??
          headers['user-agent'] ??
          'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36 115Browser/27.0.5.7';
      await platform.setProperty('user-agent', ua);
      final ref =
          headers['Referer'] ?? headers['referer'] ?? headers['Referrer'] ?? '';
      if (!isCurrent()) return;
      await platform.setProperty('referrer', ref);
      if (!isCurrent()) return;

      if (is115Playback || usingLocalStreamRelay) {
        await platform.setProperty('http-proxy', '');
      } else {
        final proxyUrl = await widget.appState.proxyService
            .resolvePlayerHttpProxyUrl(
              scenario,
              streamUri: Uri.tryParse(streamUrl),
            );
        if (!isCurrent()) return;
        await platform.setProperty('http-proxy', proxyUrl);
      }
    } catch (_) {}

    if (!isCurrent()) return;
    _lastPositionAdvanceAt = DateTime.now();
    await GlobalVideoVolumeController.instance.applyToPlayer(_player);
    if (!isCurrent()) return;
    final startSec =
        overrideResumeSeconds != null && overrideResumeSeconds > 2
            ? overrideResumeSeconds
            : (!_hasAppliedInitialSeek && _pendingSeekSeconds > 2
                ? _pendingSeekSeconds
                : 0);
    final start = startSec > 2 ? Duration(seconds: startSec) : Duration.zero;
    if (scenario == RequestScenario.telegram) {
      // Media.start handles resume. A second duration-triggered seek would
      // overwrite a drag committed while the HTTP stream was opening.
      _hasAppliedInitialSeek = true;
      _pendingSeekSeconds = 0;
    }
    unawaited(CloudMusicController.stopAllBackgroundAudioForVideo());
    try {
      await _player.open(
        Media(
          streamUrl,
          httpHeaders: usingLocalStreamRelay ? const {} : headers,
          start: start > Duration.zero ? start : null,
        ),
        play: !_userPaused,
      );
    } catch (_) {
      if (isCurrent()) _seekGuard.clear();
      rethrow;
    }
    if (!isCurrent()) return;
    if (_seekGuard.isOpening) {
      final queued = _seekGuard.opened(resumeFrom: start);
      if (queued != null) unawaited(_player.seek(queued));
    }
    unawaited(GlobalVideoVolumeController.instance.applyToPlayer(_player));
  }

  void _onDuration(Duration dur) {
    if (dur > Duration.zero) {
      _lastKnownDuration = dur;
      _tryApplyPendingSeek();
    }
  }

  void _tryApplyPendingSeek() {
    if (_seekGuard.isOpening || _hasAppliedInitialSeek || _pendingSeekSeconds <= 2) return;
    final totalSec =
        _lastKnownDuration.inSeconds > 0
            ? _lastKnownDuration.inSeconds
            : _player.state.duration.inSeconds;
    if (totalSec <= 0) return;
    _hasAppliedInitialSeek = true;
    final targetSec = _pendingSeekSeconds;
    _pendingSeekSeconds = 0;
    if (targetSec < totalSec - 4) {
      _player.seek(Duration(seconds: targetSec));
    }
  }

  void _onPlayingChanged(bool playing) {
    _autoPlayGuardTimer?.cancel();
    if (playing) {
      unawaited(CloudMusicController.stopAllBackgroundAudioForVideo());
      _lastPositionAdvanceAt = DateTime.now();
      if (_pendingMiniRouteReloadOnPlay && !widget.session.isLive && !_is115Playback) {
        _pendingMiniRouteReloadOnPlay = false;
        final resume = _lastKnownPosition.inSeconds;
        unawaited(_startPlayback(overrideResumeSeconds: resume));
      }
      return;
    }
    if (_userPaused || _isRecovering || _player.state.completed) {
      return;
    }
    // Guard against unexpected libmpv self-pauses (e.g. momentary audio/buffer hiccup)
    _autoPlayGuardTimer = Timer(const Duration(milliseconds: 450), () {
      if (!mounted ||
          _userPaused ||
          _isRecovering ||
          _player.state.playing ||
          _player.state.completed) {
        return;
      }
      _player.play();
    });
  }

  void _onCompleted(bool completed) {
    if (!completed || !mounted || _userPaused) return;
    if (widget.session.isLive) {
      _scheduleAutoRecovery(keepPosition: false);
      return;
    }
    final durSec =
        _lastKnownDuration.inSeconds > 0
            ? _lastKnownDuration.inSeconds
            : _player.state.duration.inSeconds;
    final posSec = _lastKnownPosition.inSeconds;
    // Detect premature EOF caused by transient network/proxy disconnect mid-video
    final isPrematureEof = durSec <= 0 || (durSec > 10 && posSec < durSec - 6);
    if (isPrematureEof) {
      _scheduleAutoRecovery(keepPosition: true);
      return;
    }
    _handleEpisodeFinishedInMiniPlayer();
  }

  void _onError(String err) {
    if (err.isEmpty || !mounted || _userPaused) return;
    if (_isNonFatalDecodeError(err)) return;
    _scheduleAutoRecovery(keepPosition: !widget.session.isLive);
  }

  void _checkPlaybackHealth() {
    if (!mounted || _userPaused || _isRecovering) return;
    if (_player.state.completed) {
      _onCompleted(true);
      return;
    }
    if (!_player.state.playing && !_player.state.buffering) {
      _player.play();
    }
    final idleSec = DateTime.now().difference(_lastPositionAdvanceAt).inSeconds;
    if (idleSec >= 14) {
      _scheduleAutoRecovery(keepPosition: !widget.session.isLive);
    }
  }

  void _scheduleAutoRecovery({required bool keepPosition}) {
    if (!mounted || _userPaused || _isRecovering) return;
    _isRecovering = true;
    _recoveryTimer?.cancel();
    final delayMs = (_consecutiveRecoveries * 400).clamp(250, 2000);
    _consecutiveRecoveries++;
    _recoveryTimer = Timer(Duration(milliseconds: delayMs), () async {
      if (!mounted || _userPaused) {
        _isRecovering = false;
        return;
      }
      try {
        final resumeSec = keepPosition ? _lastKnownPosition.inSeconds : 0;
        await _startPlayback(
          overrideResumeSeconds: resumeSec > 2 ? resumeSec : null,
        );
      } finally {
        if (mounted) {
          _isRecovering = false;
        }
      }
    });
  }

  Future<void> _handleEpisodeFinishedInMiniPlayer() async {
    final s = widget.session;
    if (s.vodSource != null && s.vodId != null && s.vodId!.isNotEmpty) {
      try {
        final detail = await widget.appState.api.fetchVodDetail(
          s.vodSource!,
          s.vodId!,
        );
        if (!mounted) return;
        if (s.groupIndex >= 0 && s.groupIndex < detail.playGroups.length) {
          final grp = detail.playGroups[s.groupIndex];
          final nextEpIdx = s.episodeIndex + 1;
          if (nextEpIdx >= 0 && nextEpIdx < grp.episodes.length) {
            final nextEp = grp.episodes[nextEpIdx];
            final resolved = await widget.appState.api.resolveVodPlayback(
              s.vodSource!,
              playGroup: grp.name,
              episodeUrl: nextEp.rawUrl,
            );
            if (!mounted) return;
            var playUrl =
                resolved.directUrl.isNotEmpty
                    ? resolved.directUrl
                    : widget.appState.api.resolveUrl(resolved.serverProxyUrl);
            var headers =
                resolved.directUrl.isNotEmpty
                    ? <String, String>{...resolved.headers}
                    : <String, String>{
                      ...widget.appState.api.authHeaders,
                      ...resolved.headers,
                    };
            if (resolved.directUrl.isNotEmpty) {
              final relayed = await widget.appState.proxyService
                  .resolveProxiedStreamUrl(
                    RequestScenario.vodStream,
                    playUrl,
                    headers: headers,
                    cleanM3u8Ads: widget.appState.vodFilterM3u8Ads,
                  );
              if (!mounted) return;
              if (relayed.isNotEmpty) {
                playUrl = relayed;
              }
            }
            widget.appState.startMiniPlayer(
              MiniPlayerSession(
                title: s.title,
                subtitle: '${nextEp.title} · ${s.vodSource!.name}',
                streamUrl: playUrl,
                headers: headers,
                isLive: false,
                vodSource: s.vodSource,
                vodId: s.vodId,
                vodTitle: s.vodTitle,
                vodPoster: s.vodPoster,
                episodeName: nextEp.title,
                groupIndex: s.groupIndex,
                episodeIndex: nextEpIdx,
                initialPositionSeconds: widget.appState.vodSkipIntroSeconds,
              ),
            );
            return;
          }
        }
      } catch (_) {}
    }
    // Single-video or last episode finished: loop back to start so mini-player doesn't freeze
    _lastKnownPosition = Duration.zero;
    _scheduleAutoRecovery(keepPosition: false);
  }

  void _seekMiniPlayer(Duration target) {
    _hasAppliedInitialSeek = true;
    _pendingSeekSeconds = 0;
    _seekGuard.begin(origin: _lastKnownPosition, target: target);
    _lastPositionAdvanceAt = DateTime.now();
    setState(() {
      _lastKnownPosition = target;
      _sliderPreviewPos = null;
    });
    if (!_seekGuard.isOpening) unawaited(_player.seek(target));
  }

  void _onPosition(Duration pos) {
    if (_sliderPreviewPos != null ||
        _seekGuard.shouldIgnorePosition(pos, buffering: _player.state.buffering)) {
      return;
    }
    if (pos > Duration.zero) {
      if (pos > _lastKnownPosition) {
        _lastPositionAdvanceAt = DateTime.now();
        _consecutiveRecoveries = 0;
      }
      _lastKnownPosition = pos;
    }
    final totalSec =
        _lastKnownDuration.inSeconds > 0
            ? _lastKnownDuration.inSeconds
            : _player.state.duration.inSeconds;
    if (!_hasAppliedInitialSeek && _pendingSeekSeconds > 2 && totalSec > 0) {
      _tryApplyPendingSeek();
      return;
    }

    // Periodically save VOD progress while watching in mini-player
    final s = widget.session;
    if (widget.appState.watchHistoryEnabled &&
        !s.isLive &&
        s.vodSource != null &&
        s.vodId != null &&
        pos.inSeconds > 2) {
      final now = DateTime.now();
      if (now.difference(_lastProgressSave).inSeconds >= 5) {
        _lastProgressSave = now;
        widget.appState.saveVodProgress(
          sourceKey: s.vodSource!.id,
          vodId: s.vodId!,
          groupIndex: s.groupIndex,
          episodeIndex: s.episodeIndex,
          episodeName: s.episodeName ?? '',
          positionSeconds: pos.inSeconds,
          durationSeconds: totalSec,
        );
      }
    }
  }

  @override
  void dispose() {
    GlobalVideoVolumeController.instance.removeListener(
      _onGlobalVideoVolumeChanged,
    );
    GlobalVideoVolumeController.instance.detachVideoPlayer(_player);
    widget.appState.proxyService.removeListener(_onExternalProxyServiceChanged);
    _autoPlayGuardTimer?.cancel();
    _recoveryTimer?.cancel();
    _watchdogTimer?.cancel();
    _posSub?.cancel();
    _durSub?.cancel();
    _playingSub?.cancel();
    _completedSub?.cancel();
    _errorSub?.cancel();
    _player.dispose();
    super.dispose();
  }

  void _setMinimized(bool value) {
    if (_isMinimized == value) return;
    setState(() => _isMinimized = value);
    widget.onMinimizedChanged?.call(value);
  }

  @override
  Widget build(BuildContext context) {
    final screenSize = MediaQuery.sizeOf(context);
    final baseNormalWidth = widget.session.isLive ? 410.0 : 360.0;
    final expandedWidth =
        _isLargeSize
            ? (screenSize.width - 20).clamp(360.0, 520.0)
            : (screenSize.width - 16).clamp(280.0, baseNormalWidth);
    final expandedHeight =
        _isLargeSize ? 292.0 : (widget.session.isLive ? 236.0 : 210.0);
    final width =
        _isMinimized
            ? (screenSize.width - 16).clamp(220.0, 296.0)
            : expandedWidth;
    final height = _isMinimized ? 46.0 : expandedHeight;

    final videoLayer = Video(
      controller: _controller,
      fill: Colors.black,
      controls: NoVideoControls,
    );

    return Positioned(
      right: _right.clamp(
        8.0,
        (screenSize.width - width - 8).clamp(8.0, 4000.0),
      ),
      bottom: _bottom.clamp(
        8.0,
        (screenSize.height - height - 8).clamp(8.0, 4000.0),
      ),
      child: GestureDetector(
        onPanUpdate: (details) {
          setState(() {
            _right -= details.delta.dx;
            _bottom -= details.delta.dy;
          });
        },
        child: Material(
          elevation: 16,
          color: Colors.transparent,
          borderRadius: BorderRadius.circular(_isMinimized ? 23 : 10),
          child: Container(
            width: width,
            height: height,
            decoration: BoxDecoration(
              color: _isMinimized ? const Color(0xF0111923) : Colors.black,
              borderRadius: BorderRadius.circular(_isMinimized ? 23 : 10),
              border: Border.all(
                color: VideoPlatformTheme.accent.withValues(alpha: 0.75),
                width: 1.5,
              ),
              boxShadow: const [
                BoxShadow(
                  color: Color(0x88000000),
                  blurRadius: 18,
                  offset: Offset(0, 6),
                ),
              ],
            ),
            clipBehavior: Clip.antiAlias,
            child: Stack(
              fit: StackFit.expand,
              children: [
                if (_isMinimized)
                  Offstage(offstage: true, child: videoLayer)
                else
                  videoLayer,
                if (_isMinimized)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(10, 0, 6, 0),
                    child: Row(
                      children: [
                        Icon(
                          widget.session.isLive
                              ? Icons.live_tv_rounded
                              : Icons.play_circle_filled_rounded,
                          size: 18,
                          color: VideoPlatformTheme.accent,
                        ),
                        const SizedBox(width: 7),
                        Expanded(
                          child: GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onTap: () => _setMinimized(false),
                            child: Tooltip(
                              message: '点击展开小窗播放',
                              child: Text(
                                widget.session.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                          ),
                        ),
                        StreamBuilder<bool>(
                          stream: _player.stream.playing,
                          initialData: _player.state.playing,
                          builder: (_, snap) {
                            final playing = snap.data ?? true;
                            return IconButton(
                              visualDensity: VisualDensity.compact,
                              padding: EdgeInsets.zero,
                              constraints: const BoxConstraints(
                                minWidth: 26,
                                minHeight: 26,
                              ),
                              tooltip: playing ? '暂停' : '播放',
                              onPressed: () {
                                final currentlyPlaying = _player.state.playing;
                                _userPaused = currentlyPlaying;
                                if (!_userPaused) {
                                  _lastPositionAdvanceAt = DateTime.now();
                                  if (_player.state.completed) {
                                    _scheduleAutoRecovery(keepPosition: false);
                                    return;
                                  }
                                }
                                _player.playOrPause();
                              },
                              icon: Icon(
                                playing
                                    ? Icons.pause_rounded
                                    : Icons.play_arrow_rounded,
                                size: 18,
                                color: Colors.white,
                              ),
                            );
                          },
                        ),
                        IconButton(
                          visualDensity: VisualDensity.compact,
                          padding: EdgeInsets.zero,
                          constraints: const BoxConstraints(
                            minWidth: 26,
                            minHeight: 26,
                          ),
                          tooltip: _isMuted || _volume <= 0 ? '取消静音' : '静音',
                          onPressed: () {
                            GlobalVideoVolumeController.instance.toggleMute(
                              seedCurrentVolumeIfUnset: _volume,
                            );
                          },
                          icon: Icon(
                            _isMuted || _volume <= 0
                                ? Icons.volume_off_rounded
                                : Icons.volume_up_rounded,
                            size: 16,
                            color: Colors.white,
                          ),
                        ),
                        IconButton(
                          key: const ValueKey('mini_player_expand_btn'),
                          visualDensity: VisualDensity.compact,
                          padding: EdgeInsets.zero,
                          constraints: const BoxConstraints(
                            minWidth: 26,
                            minHeight: 26,
                          ),
                          tooltip: '展开小窗',
                          onPressed: () => _setMinimized(false),
                          icon: const Icon(
                            Icons.picture_in_picture_alt_rounded,
                            size: 15,
                            color: Colors.white,
                          ),
                        ),
                        IconButton(
                          visualDensity: VisualDensity.compact,
                          padding: EdgeInsets.zero,
                          constraints: const BoxConstraints(
                            minWidth: 26,
                            minHeight: 26,
                          ),
                          tooltip: '恢复大屏播放',
                          onPressed:
                              () => widget.onRestoreFullScreen(
                                _lastKnownPosition.inSeconds,
                              ),
                          icon: const Icon(
                            Icons.open_in_full_rounded,
                            size: 14,
                            color: Colors.white,
                          ),
                        ),
                        IconButton(
                          visualDensity: VisualDensity.compact,
                          padding: EdgeInsets.zero,
                          constraints: const BoxConstraints(
                            minWidth: 26,
                            minHeight: 26,
                          ),
                          tooltip: '关闭小窗',
                          onPressed: widget.appState.closeMiniPlayer,
                          icon: const Icon(
                            Icons.close_rounded,
                            size: 16,
                            color: Colors.white,
                          ),
                        ),
                      ],
                    ),
                  )
                else ...[
                // Top header bar (drag handle + title + restore/close buttons)
                Positioned(
                  top: 0,
                  left: 0,
                  right: 0,
                  child: Container(
                    padding: const EdgeInsets.fromLTRB(10, 5, 4, 8),
                    decoration: const BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: [Color(0xDD000000), Color(0x00000000)],
                      ),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Row(
                          children: [
                            Icon(
                              widget.session.isLive
                                  ? Icons.live_tv_rounded
                                  : Icons.picture_in_picture_alt_rounded,
                              size: 14,
                              color: VideoPlatformTheme.accent,
                            ),
                            const SizedBox(width: 6),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Text(
                                    widget.session.title,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      color: Colors.white,
                                      fontSize: 12,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                  if (widget.session.subtitle.isNotEmpty)
                                    Text(
                                      widget.session.subtitle,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        color: Colors.white70,
                                        fontSize: 10,
                                      ),
                                    ),
                                ],
                              ),
                            ),
                            const SizedBox(width: 4),
                            IconButton(
                              key: const ValueKey('mini_player_minimize_btn'),
                              visualDensity: VisualDensity.compact,
                              padding: EdgeInsets.zero,
                              constraints: const BoxConstraints(
                                minWidth: 26,
                                minHeight: 26,
                              ),
                              tooltip: '最小化小窗',
                              onPressed: () => _setMinimized(true),
                              icon: const Icon(
                                Icons.remove_rounded,
                                size: 16,
                                color: Colors.white,
                              ),
                            ),
                            IconButton(
                              visualDensity: VisualDensity.compact,
                              padding: EdgeInsets.zero,
                              constraints: const BoxConstraints(
                                minWidth: 26,
                                minHeight: 26,
                              ),
                              tooltip: _isLargeSize ? '缩小悬浮窗' : '放大悬浮窗',
                              onPressed:
                                  () => setState(
                                    () => _isLargeSize = !_isLargeSize,
                                  ),
                              icon: Icon(
                                _isLargeSize
                                    ? Icons.photo_size_select_small_rounded
                                    : Icons.photo_size_select_large_rounded,
                                size: 15,
                                color: Colors.white,
                              ),
                            ),
                            IconButton(
                              visualDensity: VisualDensity.compact,
                              padding: EdgeInsets.zero,
                              constraints: const BoxConstraints(
                                minWidth: 26,
                                minHeight: 26,
                              ),
                              tooltip: '恢复大屏播放',
                              onPressed:
                                  () => widget.onRestoreFullScreen(
                                    _lastKnownPosition.inSeconds,
                                  ),
                              icon: const Icon(
                                Icons.open_in_full_rounded,
                                size: 15,
                                color: Colors.white,
                              ),
                            ),
                            IconButton(
                              visualDensity: VisualDensity.compact,
                              padding: EdgeInsets.zero,
                              constraints: const BoxConstraints(
                                minWidth: 26,
                                minHeight: 26,
                              ),
                              tooltip: '关闭小窗',
                              onPressed: widget.appState.closeMiniPlayer,
                              icon: const Icon(
                                Icons.close_rounded,
                                size: 16,
                                color: Colors.white,
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 3),
                        SingleChildScrollView(
                          scrollDirection: Axis.horizontal,
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              if (!widget.session.isLive) ...[
                                Video115AccelerateButton(
                                  api: widget.appState.api,
                                  downloadUrlBuilder:
                                      () => widget.session.streamUrl,
                                  videoNameBuilder: () => widget.session.title,
                                  headersBuilder: () => widget.session.headers,
                                  player: _player,
                                  selected115Url:
                                      _is115Playback
                                          ? _selectedStreamUrl
                                          : null,
                                  compact: true,
                                  overlayStyle: true,
                                  onResolved: (resolved) async {
                                    if (!mounted) return;
                                    final curSec = _lastKnownPosition.inSeconds;
                                    _recoveryTimer?.cancel();
                                    _isRecovering = false;
                                    _userPaused = false;
                                    _lastKnownDuration = Duration.zero;
                                    setState(
                                      () => _acceleratedStream = resolved,
                                    );
                                    await _startPlayback(
                                      overrideResumeSeconds: curSec,
                                    );
                                  },
                                ),
                                const SizedBox(width: 4),
                              ],
                              VideoProxyNodeSelector(
                                proxyService: widget.appState.proxyService,
                                scenario: _playbackScenario,
                                compact: true,
                                overlayStyle: true,
                                onProxyChanged: (_) {
                                  _recoveryTimer?.cancel();
                                  _isRecovering = false;
                                  if (_acceleratedStream != null) {
                                    setState(() => _acceleratedStream = null);
                                  }
                                  final resume =
                                      widget.session.isLive
                                          ? null
                                          : _lastKnownPosition.inSeconds;
                                  unawaited(
                                    _startPlayback(
                                      overrideResumeSeconds: resume,
                                    ),
                                  );
                                },
                              ),
                              const SizedBox(width: 4),
                              VideoDownloadSpeedBadge(
                                player: _player,
                                compact: true,
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                // Bottom control strip
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 0,
                  child: Container(
                    padding: const EdgeInsets.fromLTRB(8, 8, 8, 4),
                    decoration: const BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.bottomCenter,
                        end: Alignment.topCenter,
                        colors: [Color(0xDD000000), Color(0x00000000)],
                      ),
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (!widget.session.isLive)
                          StreamBuilder<Duration>(
                            stream: _player.stream.position,
                            initialData: _player.state.position,
                            builder: (_, __) {
                              return StreamBuilder<Duration>(
                                stream: _player.stream.duration,
                                initialData: _player.state.duration,
                                builder: (_, durSnap) {
                                  final pos =
                                      _sliderPreviewPos ??
                                      _seekGuard.activeTarget ??
                                      _lastKnownPosition;
                                  final dur = _lastKnownDuration > Duration.zero
                                      ? _lastKnownDuration
                                      : (durSnap.data ?? Duration.zero);
                                  final maxMs =
                                      dur.inMilliseconds > 0
                                          ? dur.inMilliseconds.toDouble()
                                          : 1.0;
                                  final curMs = pos.inMilliseconds
                                      .toDouble()
                                      .clamp(0.0, maxMs);
                                  return SizedBox(
                                    height: 16,
                                    child: ExcludeFocus(
                                      child: SliderTheme(
                                        data: SliderTheme.of(context).copyWith(
                                          trackHeight: 2.8,
                                          thumbShape:
                                              const RoundSliderThumbShape(
                                                enabledThumbRadius: 5.5,
                                              ),
                                          overlayShape:
                                              const RoundSliderOverlayShape(
                                                overlayRadius: 10.0,
                                              ),
                                          activeTrackColor:
                                              VideoPlatformTheme.accent,
                                          inactiveTrackColor: Colors.white24,
                                          thumbColor: Colors.white,
                                        ),
                                        child: Slider(
                                          value: curMs,
                                          min: 0.0,
                                          max: maxMs,
                                          onChangeStart: (val) {
                                            if (dur.inMilliseconds > 0) {
                                              setState(() {
                                                _sliderPreviewPos = Duration(
                                                  milliseconds: val.round(),
                                                );
                                              });
                                            }
                                          },
                                          onChanged: (val) {
                                            if (dur.inMilliseconds > 0) {
                                              setState(() {
                                                _sliderPreviewPos = Duration(
                                                  milliseconds: val.round(),
                                                );
                                              });
                                            }
                                          },
                                          onChangeEnd: (val) {
                                            if (dur.inMilliseconds <= 0) {
                                              if (_sliderPreviewPos != null) {
                                                setState(
                                                  () => _sliderPreviewPos = null,
                                                );
                                              }
                                              return;
                                            }
                                            final target =
                                                TelegramSeekGuard.clampTarget(
                                                  Duration(
                                                    milliseconds: val.round(),
                                                  ),
                                                  dur,
                                                );
                                            _seekMiniPlayer(target);
                                          },
                                        ),
                                      ),
                                    ),
                                  );
                                },
                              );
                            },
                          ),
                        Row(
                          children: [
                            StreamBuilder<bool>(
                              stream: _player.stream.playing,
                              initialData: _player.state.playing,
                              builder: (_, snap) {
                                final playing = snap.data ?? true;
                                return IconButton(
                                  visualDensity: VisualDensity.compact,
                                  padding: EdgeInsets.zero,
                                  constraints: const BoxConstraints(
                                    minWidth: 28,
                                    minHeight: 28,
                                  ),
                                  onPressed: () {
                                    final currentlyPlaying =
                                        _player.state.playing;
                                    _userPaused = currentlyPlaying;
                                    if (!_userPaused) {
                                      _lastPositionAdvanceAt = DateTime.now();
                                      if (_player.state.completed) {
                                        _scheduleAutoRecovery(
                                          keepPosition: false,
                                        );
                                        return;
                                      }
                                    }
                                    _player.playOrPause();
                                  },
                                  icon: Icon(
                                    playing
                                        ? Icons.pause_rounded
                                        : Icons.play_arrow_rounded,
                                    size: 20,
                                    color: Colors.white,
                                  ),
                                );
                              },
                            ),
                            if (!widget.session.isLive)
                              IconButton(
                                visualDensity: VisualDensity.compact,
                                padding: EdgeInsets.zero,
                                constraints: const BoxConstraints(
                                  minWidth: 28,
                                  minHeight: 28,
                                ),
                                tooltip: '快进 +15s',
                                onPressed: () {
                                  final basePos =
                                      _seekGuard.activeTarget ??
                                      _lastKnownPosition;
                                  final maxDur =
                                      _lastKnownDuration > Duration.zero
                                          ? _lastKnownDuration
                                          : _player.state.duration;
                                  final target = TelegramSeekGuard.clampTarget(
                                    basePos + const Duration(seconds: 15),
                                    maxDur,
                                  );
                                  _seekMiniPlayer(target);
                                },
                                icon: const Icon(
                                  Icons.forward_10_rounded,
                                  size: 18,
                                  color: Colors.white,
                                ),
                              ),
                            IconButton(
                              visualDensity: VisualDensity.compact,
                              padding: EdgeInsets.zero,
                              constraints: const BoxConstraints(
                                minWidth: 28,
                                minHeight: 28,
                              ),
                              tooltip: _isMuted || _volume <= 0 ? '取消静音' : '静音',
                              onPressed: () {
                                GlobalVideoVolumeController.instance
                                    .toggleMute(
                                      seedCurrentVolumeIfUnset: _volume,
                                    );
                              },
                              icon: Icon(
                                _isMuted || _volume <= 0
                                    ? Icons.volume_off_rounded
                                    : (_volume < 50
                                        ? Icons.volume_down_rounded
                                        : Icons.volume_up_rounded),
                                size: 17,
                                color: Colors.white,
                              ),
                            ),
                            SizedBox(
                              width: _isLargeSize ? 90 : 64,
                              height: 24,
                              child: ExcludeFocus(
                                child: SliderTheme(
                                  data: SliderTheme.of(context).copyWith(
                                    trackHeight: 2.5,
                                    thumbShape: const RoundSliderThumbShape(
                                      enabledThumbRadius: 5,
                                    ),
                                    overlayShape: const RoundSliderOverlayShape(
                                      overlayRadius: 9,
                                    ),
                                    activeTrackColor: VideoPlatformTheme.accent,
                                    inactiveTrackColor: Colors.white24,
                                    thumbColor: Colors.white,
                                  ),
                                  child: Slider(
                                    value: (_isMuted ? 0.0 : _volume).clamp(
                                      0.0,
                                      100.0,
                                    ),
                                    min: 0,
                                    max: 100,
                                    onChanged: (val) {
                                      GlobalVideoVolumeController.instance
                                          .setVolume(val);
                                    },
                                  ),
                                ),
                              ),
                            ),
                            const Spacer(),
                            TvInkWell(
                              onTap:
                                  () => widget.onRestoreFullScreen(
                                    _lastKnownPosition.inSeconds,
                                  ),
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                  vertical: 3,
                                ),
                                decoration: BoxDecoration(
                                  color: VideoPlatformTheme.accent,
                                  borderRadius: BorderRadius.circular(4),
                                ),
                                child: const Text(
                                  '恢复大屏',
                                  style: TextStyle(
                                    color: Colors.white,
                                    fontSize: 10.5,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Global `Cmd/Ctrl + K` Command Palette & Omni-Search Dialog
class _GlobalCommandPaletteDialog extends StatefulWidget {
  final AppState appState;
  final ValueChanged<int> onNavigateTab;
  final void Function(
    VodSource source,
    String vodId,
    String title,
    String poster,
  )
  onOpenVodDetail;

  const _GlobalCommandPaletteDialog({
    required this.appState,
    required this.onNavigateTab,
    required this.onOpenVodDetail,
  });

  @override
  State<_GlobalCommandPaletteDialog> createState() =>
      _GlobalCommandPaletteDialogState();
}

class _GlobalCommandPaletteDialogState
    extends State<_GlobalCommandPaletteDialog> {
  final TextEditingController _queryCtrl = TextEditingController();
  int _selectedIndex = 0;

  @override
  void dispose() {
    _queryCtrl.dispose();
    super.dispose();
  }

  List<({IconData icon, String title, String subtitle, VoidCallback onRun})>
  _buildEntries() {
    final kw = _queryCtrl.text.trim().toLowerCase();
    final state = widget.appState;
    final entries =
        <
          ({IconData icon, String title, String subtitle, VoidCallback onRun})
        >[];

    void addIfMatch({
      required IconData icon,
      required String title,
      required String subtitle,
      required VoidCallback onRun,
    }) {
      if (kw.isEmpty ||
          title.toLowerCase().contains(kw) ||
          subtitle.toLowerCase().contains(kw)) {
        entries.add((
          icon: icon,
          title: title,
          subtitle: subtitle,
          onRun: onRun,
        ));
      }
    }

    // 1. Navigation commands
    final navItems = [
      (0, Icons.home_filled, '跳转：${state.navTitleForTab(0)}', '浏览点播电影、剧集、综艺、动漫'),
      (1, Icons.live_tv_rounded, '跳转：${state.navTitleForTab(1)}', '观看央视、卫视及全球 IPTV 直播'),
      (
        2,
        Icons.download_for_offline_outlined,
        '跳转：${state.navTitleForTab(2)}',
        '管理 M3U8 下载任务与网页视频嗅探',
      ),
      (3, Icons.folder_copy_outlined, '跳转：${state.navTitleForTab(3)}', '浏览服务端已下载的媒体文件'),
      (4, Icons.bookmarks_outlined, '跳转：${state.navTitleForTab(4)}', '查看收藏夹与历史播放进度'),
      (5, Icons.send_rounded, '跳转：${state.navTitleForTab(5)}', '收发 Telegram 消息、截图、相册与视频'),
      (
        6,
        Icons.swap_horiz_rounded,
        '跳转：${state.navTitleForTab(6)}',
        '管理 HTTP / SOCKS5 / SS / Trojan 代理',
      ),
      (7, Icons.terminal_rounded, '跳转：${state.navTitleForTab(7)}', '打开交互式系统终端与快捷运维指令'),
      (8, Icons.settings_outlined, '跳转：${state.navTitleForTab(8)}', '配置 115 网盘、TVBox 源与去广告参数'),
      (9, Icons.album_rounded, '跳转：${state.navTitleForTab(9)}', '开源无损音乐播放器'),
      (10, Icons.hub_rounded, '跳转：${state.navTitleForTab(10)}', '远程桌面、传文件与跨端消息'),
      (11, Icons.wechat_rounded, '跳转：${state.navTitleForTab(11)}', '微信客户端'),
      (12, Icons.video_library_rounded, '跳转：${state.navTitleForTab(12)}', 'MyDouyin 聚合视频/短剧/直播'),
    ];
    addIfMatch(
      icon: Icons.tune_rounded,
      title: '自定义导航栏',
      subtitle: '修改导航项标题、排序、增加或隐藏导航项目',
      onRun: () {
        Navigator.of(context).pop();
        showDialog<void>(
          context: context,
          builder: (_) => AppNavBarCustomizeDialog(appState: state),
        );
      },
    );
    addIfMatch(
      icon: Icons.file_open_outlined,
      title: '打开本地文件',
      subtitle: '直接播放本地视频/音频/M3U8，或调用系统关联软件打开任意本地文件',
      onRun: () {
        Navigator.of(context).pop();
        state.requestPickAndOpenLocalFile();
      },
    );
    for (final nav in navItems) {
      addIfMatch(
        icon: nav.$2,
        title: nav.$3,
        subtitle: nav.$4,
        onRun: () {
          Navigator.of(context).pop();
          widget.onNavigateTab(nav.$1);
        },
      );
    }

    // 2. Theme switching commands
    for (final preset in VideoPlatformTheme.presets) {
      addIfMatch(
        icon: Icons.palette_outlined,
        title: '切换主题：${preset.name}',
        subtitle: preset.subtitle,
        onRun: () {
          Navigator.of(context).pop();
          state.setThemeId(preset.id);
        },
      );
    }

    // 3. Watch History & Favorites quick resume
    for (final h in state.history.take(15)) {
      final src = state.resolveLibrarySource(h);
      if (src != null) {
        addIfMatch(
          icon: Icons.history_rounded,
          title: '续播：《${h.title}》 ${h.episode}',
          subtitle: '历史记录 · ${src.name}',
          onRun: () {
            Navigator.of(context).pop();
            widget.onOpenVodDetail(src, h.vodId, h.title, h.poster);
          },
        );
      }
    }

    // 4. Current VOD catalog items
    final curSrc = state.selectedSource;
    if (curSrc != null) {
      for (final item in state.vodItems.take(30)) {
        addIfMatch(
          icon: Icons.movie_creation_outlined,
          title: '点播：《${item.vodName}》',
          subtitle: '${curSrc.name} · ${item.vodRemarks}',
          onRun: () {
            Navigator.of(context).pop();
            widget.onOpenVodDetail(
              curSrc,
              item.vodId,
              item.vodName,
              item.vodPic,
            );
          },
        );
      }
    }

    // 5. Live TV channels
    for (final ch in state.liveChannels.take(40)) {
      if (ch.urls.isEmpty) continue;
      addIfMatch(
        icon: Icons.live_tv_rounded,
        title: '直播频道：${ch.name}',
        subtitle: '${ch.group} · 小窗立即播放',
        onRun: () {
          Navigator.of(context).pop();
          state.startMiniPlayer(
            MiniPlayerSession(
              title: ch.name,
              subtitle: ch.group,
              streamUrl: ch.urls.first,
              headers: ch.headers,
              isLive: true,
              liveChannel: ch,
            ),
          );
        },
      );
    }

    // 6.VOD Source switching
    for (final s in state.sources.take(25)) {
      addIfMatch(
        icon: Icons.layers_outlined,
        title: '切换点播站点：${s.name}',
        subtitle: s.groupLabel,
        onRun: () {
          Navigator.of(context).pop();
          widget.onNavigateTab(0);
          state.selectVodSource(s);
        },
      );
    }

    return entries.take(35).toList();
  }

  @override
  Widget build(BuildContext context) {
    final entries = _buildEntries();
    final safeIdx =
        entries.isEmpty ? 0 : _selectedIndex.clamp(0, entries.length - 1);

    return CallbackShortcuts(
      bindings: <ShortcutActivator, VoidCallback>{
        const SingleActivator(LogicalKeyboardKey.arrowDown): () {
          if (entries.isEmpty) return;
          setState(() => _selectedIndex = (safeIdx + 1) % entries.length);
        },
        const SingleActivator(LogicalKeyboardKey.arrowUp): () {
          if (entries.isEmpty) return;
          setState(
            () =>
                _selectedIndex =
                    (safeIdx - 1 + entries.length) % entries.length,
          );
        },
        const SingleActivator(LogicalKeyboardKey.enter): () {
          if (entries.isNotEmpty) {
            entries[safeIdx].onRun();
          }
        },
      },
      child: Dialog(
        backgroundColor: VideoPlatformTheme.bgElevated,
        insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 60),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(10),
          side: BorderSide(color: VideoPlatformTheme.borderStrong),
        ),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 620, maxHeight: 460),
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(14, 10, 14, 8),
                child: Row(
                  children: [
                    Icon(
                      Icons.search_rounded,
                      size: 20,
                      color: VideoPlatformTheme.accent,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: TextField(
                        controller: _queryCtrl,
                        autofocus: true,
                        onChanged: (_) => setState(() => _selectedIndex = 0),
                        style: const TextStyle(fontSize: 14),
                        decoration: const InputDecoration(
                          border: InputBorder.none,
                          enabledBorder: InputBorder.none,
                          focusedBorder: InputBorder.none,
                          filled: false,
                          hintText:
                              '输入关键词检索功能模块、影片续播、直播频道、切换片源或主题 (↑↓ 选择，Enter 执行)...',
                        ),
                      ),
                    ),
                    if (_queryCtrl.text.isNotEmpty)
                      IconButton(
                        icon: const Icon(Icons.clear, size: 16),
                        onPressed: () {
                          _queryCtrl.clear();
                          setState(() => _selectedIndex = 0);
                        },
                      ),
                  ],
                ),
              ),
              const Divider(height: 1),
              Expanded(
                child:
                    entries.isEmpty
                        ? Center(
                          child: Text(
                            '无匹配命令，按 Enter 可直接在全网搜索「${_queryCtrl.text.trim()}」',
                            style: TextStyle(
                              color: VideoPlatformTheme.textSecondary,
                              fontSize: 13,
                            ),
                          ),
                        )
                        : ListView.builder(
                          itemCount: entries.length,
                          itemBuilder: (_, idx) {
                            final item = entries[idx];
                            final selected = idx == safeIdx;
                            return ListTile(
                              dense: true,
                              selected: selected,
                              selectedTileColor: VideoPlatformTheme.accent
                                  .withValues(alpha: 0.16),
                              leading: Icon(
                                item.icon,
                                size: 19,
                                color:
                                    selected
                                        ? VideoPlatformTheme.accent
                                        : VideoPlatformTheme.textSecondary,
                              ),
                              title: Text(
                                item.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 13.5,
                                  fontWeight:
                                      selected
                                          ? FontWeight.w600
                                          : FontWeight.w400,
                                  color:
                                      selected
                                          ? VideoPlatformTheme.accent
                                          : VideoPlatformTheme.textPrimary,
                                ),
                              ),
                              subtitle: Text(
                                item.subtitle,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 11.5,
                                  color: VideoPlatformTheme.textMuted,
                                ),
                              ),
                              trailing: Icon(
                                Icons.keyboard_return_rounded,
                                size: 15,
                                color:
                                    selected
                                        ? VideoPlatformTheme.accent
                                        : Colors.transparent,
                              ),
                              onTap: item.onRun,
                            );
                          },
                        ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Dialog for renaming, reordering, hiding, and restoring MainShell navigation items.
class AppNavBarCustomizeDialog extends StatefulWidget {
  final AppState appState;

  const AppNavBarCustomizeDialog({super.key, required this.appState});

  @override
  State<AppNavBarCustomizeDialog> createState() =>
      _AppNavBarCustomizeDialogState();
}

class _AppNavBarCustomizeDialogState extends State<AppNavBarCustomizeDialog> {
  late List<AppNavItemConfig> _draft;

  @override
  void initState() {
    super.initState();
    _draft = List<AppNavItemConfig>.from(widget.appState.navItems);
  }

  IconData _iconForTab(int tabIndex) {
    return switch (tabIndex) {
      0 => Icons.home_filled,
      1 => Icons.live_tv_rounded,
      2 => Icons.download_for_offline_outlined,
      3 => Icons.folder_copy_outlined,
      4 => Icons.bookmarks_outlined,
      5 => Icons.send_rounded,
      6 => Icons.swap_horiz_rounded,
      7 => Icons.terminal_rounded,
      8 => Icons.settings_outlined,
      9 => Icons.album_rounded,
      10 => Icons.hub_rounded,
      11 => Icons.wechat_rounded,
      12 => Icons.video_library_rounded,
      _ => Icons.apps_rounded,
    };
  }

  String _displayTitle(AppNavItemConfig item) {
    final custom = item.customTitle.trim();
    return custom.isNotEmpty
        ? custom
        : AppNavItemConfig.defaultTitle(item.tabIndex);
  }

  Future<void> _editTitle(AppNavItemConfig item) async {
    final defTitle = AppNavItemConfig.defaultTitle(item.tabIndex);
    final result = await showDialog<String>(
      context: context,
      builder: (_) => _NavTitleEditDialog(
        initialTitle: item.customTitle.trim().isNotEmpty
            ? item.customTitle.trim()
            : defTitle,
        defaultTitle: defTitle,
      ),
    );
    if (result == null || !mounted) return;
    final trimmed = result.trim();
    setState(() {
      _draft = _draft.map((e) {
        if (e.tabIndex != item.tabIndex) return e;
        return e.copyWith(customTitle: trimmed == defTitle ? '' : trimmed);
      }).toList();
    });
  }

  void _toggleVisibility(AppNavItemConfig item, bool visible) {
    if (item.tabIndex == 8 && !visible) return;
    final visibleCount = _draft.where((e) => e.visible).length;
    if (!visible && visibleCount <= 1) return;
    setState(() {
      if (visible) {
        // Move restored item to the end of visible items for clarity.
        final without =
            _draft.where((e) => e.tabIndex != item.tabIndex).toList();
        final lastVisIdx = without.lastIndexWhere((e) => e.visible);
        without.insert(lastVisIdx + 1, item.copyWith(visible: true));
        _draft = without;
      } else {
        _draft = _draft
            .map((e) =>
                e.tabIndex == item.tabIndex ? e.copyWith(visible: false) : e)
            .toList();
      }
    });
  }

  void _moveVisible(int visibleIndex, int delta) {
    final visible = _draft.where((e) => e.visible).toList();
    final hidden = _draft.where((e) => !e.visible).toList();
    final target = visibleIndex + delta;
    if (target < 0 || target >= visible.length) return;
    final moved = visible.removeAt(visibleIndex);
    visible.insert(target, moved);
    setState(() {
      _draft = [...visible, ...hidden];
    });
  }

  @override
  Widget build(BuildContext context) {
    final visible = _draft.where((e) => e.visible).toList();
    final hidden = _draft.where((e) => !e.visible).toList();
    final screenSize = MediaQuery.sizeOf(context);
    final dialogW = min(480.0, screenSize.width * 0.88);
    final dialogH = min(460.0, screenSize.height * 0.62);
    return AlertDialog(
      backgroundColor: VideoPlatformTheme.bgElevated,
      title: const Text('自定义导航栏'),
      content: SizedBox(
        width: dialogW,
        height: dialogH,
        child: ListView(
          children: [
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Text(
                '已显示项目（${visible.length}）',
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w700,
                  color: VideoPlatformTheme.textSecondary,
                ),
              ),
            ),
            for (var i = 0; i < visible.length; i++)
              ListTile(
                key: ValueKey('nav_edit_visible_${visible[i].tabIndex}'),
                dense: true,
                leading: Icon(_iconForTab(visible[i].tabIndex), size: 19),
                title: Text(
                  _displayTitle(visible[i]),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                subtitle: visible[i].customTitle.isNotEmpty
                    ? Text(
                        '默认：${AppNavItemConfig.defaultTitle(visible[i].tabIndex)}',
                        style: TextStyle(
                          fontSize: 11,
                          color: VideoPlatformTheme.textMuted,
                        ),
                      )
                    : null,
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    IconButton(
                      tooltip: '修改标题',
                      icon: const Icon(Icons.edit_outlined, size: 17),
                      onPressed: () => unawaited(_editTitle(visible[i])),
                    ),
                    IconButton(
                      tooltip: '上移',
                      icon: const Icon(Icons.arrow_upward_rounded, size: 17),
                      onPressed: i == 0 ? null : () => _moveVisible(i, -1),
                    ),
                    IconButton(
                      tooltip: '下移',
                      icon: const Icon(Icons.arrow_downward_rounded, size: 17),
                      onPressed: i == visible.length - 1
                          ? null
                          : () => _moveVisible(i, 1),
                    ),
                    if (visible[i].tabIndex == 8)
                      const Tooltip(
                        message: '设置项固定保留',
                        child: Padding(
                          padding: EdgeInsets.symmetric(horizontal: 10),
                          child: Icon(Icons.lock_outline_rounded, size: 16),
                        ),
                      )
                    else
                      IconButton(
                        tooltip: '移除项目',
                        icon: Icon(
                          Icons.remove_circle_outline_rounded,
                          size: 18,
                          color: VideoPlatformTheme.danger,
                        ),
                        onPressed: visible.length <= 1
                            ? null
                            : () => _toggleVisibility(visible[i], false),
                      ),
                  ],
                ),
              ),
            const Divider(height: 20),
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Text(
                '已隐藏项目（${hidden.length}）',
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w700,
                  color: VideoPlatformTheme.textSecondary,
                ),
              ),
            ),
            if (hidden.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 10),
                child: Text(
                  '所有导航项目均已显示',
                  style: TextStyle(
                    fontSize: 12,
                    color: VideoPlatformTheme.textMuted,
                  ),
                ),
              )
            else
              for (final item in hidden)
                ListTile(
                  key: ValueKey('nav_edit_hidden_${item.tabIndex}'),
                  dense: true,
                  leading: Icon(
                    _iconForTab(item.tabIndex),
                    size: 19,
                    color: VideoPlatformTheme.textMuted,
                  ),
                  title: Text(
                    _displayTitle(item),
                    style: TextStyle(color: VideoPlatformTheme.textSecondary),
                  ),
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      IconButton(
                        tooltip: '修改标题',
                        icon: const Icon(Icons.edit_outlined, size: 17),
                        onPressed: () => unawaited(_editTitle(item)),
                      ),
                      TextButton.icon(
                        onPressed: () => _toggleVisibility(item, true),
                        icon: const Icon(Icons.add_circle_outline_rounded,
                            size: 17),
                        label: const Text('添加'),
                      ),
                    ],
                  ),
                ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () {
            setState(() {
              _draft = List<AppNavItemConfig>.from(AppNavItemConfig.defaults);
            });
          },
          child: const Text('恢复默认'),
        ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () async {
            await widget.appState.saveNavItems(_draft);
            if (context.mounted) Navigator.of(context).pop();
          },
          child: const Text('保存'),
        ),
      ],
    );
  }
}

class _NavTitleEditDialog extends StatefulWidget {
  final String initialTitle;
  final String defaultTitle;

  const _NavTitleEditDialog({
    required this.initialTitle,
    required this.defaultTitle,
  });

  @override
  State<_NavTitleEditDialog> createState() => _NavTitleEditDialogState();
}

class _NavTitleEditDialogState extends State<_NavTitleEditDialog> {
  late final TextEditingController _ctrl;

  @override
  void initState() {
    super.initState();
    _ctrl = TextEditingController(text: widget.initialTitle);
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: VideoPlatformTheme.bgElevated,
      title: const Text('修改导航标题'),
      content: TextField(
        controller: _ctrl,
        autofocus: true,
        maxLength: 16,
        decoration: InputDecoration(
          labelText: '自定义标题',
          hintText: '留空恢复默认「${widget.defaultTitle}」',
        ),
        onSubmitted: (v) => Navigator.of(context).pop(v),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(''),
          child: const Text('恢复默认'),
        ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(null),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(_ctrl.text),
          child: const Text('确定'),
        ),
      ],
    );
  }
}
