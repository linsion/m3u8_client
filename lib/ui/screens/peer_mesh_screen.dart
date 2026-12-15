import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';

import '../../models/models.dart';
import '../../services/peer_mesh_service.dart';
import '../../services/remote_storage_service.dart';
import '../../services/tv_platform_service.dart';
import '../../state/app_state.dart';
import '../theme.dart';
import '../widgets/video_115_accelerate_button.dart';
import '../widgets/tv_ink_well.dart';

class PeerMeshScreen extends StatefulWidget {
  final AppState appState;

  const PeerMeshScreen({super.key, required this.appState});

  @override
  State<PeerMeshScreen> createState() => _PeerMeshScreenState();
}

class _PeerMeshScreenState extends State<PeerMeshScreen> {
  final PeerMeshService _mesh = PeerMeshService.instance;

  String? _selectedPeerId;
  int _workspaceTabIndex = 0; // 0: 远程桌面, 1: 远程控制, 2: 文件互传, 3: 即时消息

  // Remote Desktop Streaming State
  bool _isStreamingDesktop = false;
  bool _isDesktopFullscreen = false;
  bool _isLandscapeLocked = false;
  bool _isMobileHeaderCollapsed = false;
  bool _isDesktopSidebarCollapsed = false;
  bool _isBottomDockCollapsed = false;
  bool _isImmersiveWorkspace = false;
  bool _showFloatingKeyboardBar = false;
  String _captureMode =
      'desktop'; // Default to full system desktop ('desktop', 'auto', 'app')
  String _activeRemoteMode = 'desktop';
  int _selectedDisplayIndex = -1; // -1: all monitors, 0..N-1: specific monitor
  int _remoteDisplayCount = 1;
  int _streamFps = 30;
  int _streamMaxWidth = 1920;
  int _streamQuality = 78;
  bool _autoSharpenStill = true;
  bool _autoMinimizeRemoteApp = true;

  // Windows-Remote-Desktop & RustDesk Style Input & Zoom State
  // 'trackpad' = Ballistic Virtual Trackpad Pointer (best for mobile phones & TV)
  // 'direct' = Direct Touch / Hardware Mouse (1:1 precision)
  String _touchInputMode = 'trackpad';
  final String _pointerTool =
      'tap'; // 'tap', 'double_tap', 'right_click', 'drag'
  bool _isDragLocked =
      false; // Hold left mouse button down for window dragging / text selection
  bool _isDirectDragging = false;
  bool _isTapHoldDragging = false;
  bool _isHardwareMouseDown = false;
  int _lastTouchTapAtMs = 0;
  Offset _lastTouchTapLocalPos = Offset.zero;
  double _panZoomBaseScale = 1.0;
  double _scaleGestureStartZoom = 1.0;
  double _virtualCursorNx = 0.5;
  double _virtualCursorNy = 0.5;
  final ValueNotifier<Offset> _cursorPosNotifier = ValueNotifier<Offset>(
    const Offset(0.5, 0.5),
  );
  final ValueNotifier<bool> _usingHardwareMouseNotifier = ValueNotifier<bool>(
    false,
  );
  final ValueNotifier<Uint8List?> _frameBytesNotifier =
      ValueNotifier<Uint8List?>(null);
  final ValueNotifier<ui.Image?> _decodedUiImageNotifier =
      ValueNotifier<ui.Image?>(null);
  final ValueNotifier<({int fps, int rttMs})> _streamStatsNotifier =
      ValueNotifier<({int fps, int rttMs})>((fps: 0, rttMs: 0));
  Uint8List? _pendingDecodeBytes;
  bool _isDecodingUiFrame = false;
  int _fpsWindowFrameCount = 0;
  int _fpsWindowStartedAtMs = 0;
  int _latestMeasuredRttMs = 0;
  Timer? _wsPingTimer;
  Timer? _keyRefreshTimer;
  final double _trackpadSensitivity = 1.35;
  double _currentZoomScale = 1.0;
  bool _stretchToFill = false;
  final TransformationController _zoomController = TransformationController();
  final FocusNode _desktopCanvasFocusNode = FocusNode(
    debugLabel: 'RemoteDesktopCanvasFocus',
  );

  Uint8List? _latestFrameBytes;
  int _remoteScreenWidth = 1280;
  int _remoteScreenHeight = 720;
  bool _fetchingFrame = false;
  Timer? _pollingTimer;
  WebSocket? _activeWs;
  PeerCrossNetworkStreamHandle? _activeCrossNetStream;
  String _activeStreamRouteLabel = '';
  String? _desktopError;
  Offset? _lastTrackpadPanLocal;

  // Outgoing pointer move/drag/scroll coalescing state (prevents socket & process flooding)
  Timer? _pointerThrottleTimer;
  Map<String, dynamic>? _pendingPointerPayload;
  int _lastPointerSentAtMs = 0;
  bool _sendingHttpPointer = false;

  final TextEditingController _remoteInputController = TextEditingController();
  final TextEditingController _castUrlController = TextEditingController();
  final TextEditingController _castTitleController = TextEditingController();
  final TextEditingController _chatInputController = TextEditingController();
  final ScrollController _chatScrollController = ScrollController();
  final ScrollController _topBarScrollController = ScrollController();
  final ScrollController _tabBarScrollController = ScrollController();
  final ScrollController _peersSidebarScrollController = ScrollController();
  final ScrollController _rdpTopToolbarScrollController = ScrollController();
  final ScrollController _rdpBottomDockScrollController = ScrollController();
  final ScrollController _remoteControlScrollController = ScrollController();
  final ScrollController _transfersScrollController = ScrollController();
  final ScrollController _remoteFilesScrollController = ScrollController();

  // Remote Shared Files State
  List<PeerSharedFileItem> _remoteFiles = const [];
  bool _loadingRemoteFiles = false;
  String _localSaveDirPath = '';
  bool _isDraggingFiles = false;
  int _lastHandledDropGeneration = 0;
  bool _isDropPeerPickerShowing = false;
  final GlobalKey _topIdentityZoneKey = GlobalKey(
    debugLabel: 'PeerMesh_TopIdentityZone',
  );
  final GlobalKey _peersZoneKey = GlobalKey(debugLabel: 'PeerMesh_PeersZone');
  final GlobalKey _workspaceTabsZoneKey = GlobalKey(
    debugLabel: 'PeerMesh_WorkspaceTabsZone',
  );
  final GlobalKey _workspaceBodyZoneKey = GlobalKey(
    debugLabel: 'PeerMesh_WorkspaceBodyZone',
  );

  // Native OS permissions state (macOS / Android)
  bool _osHasScreenCapture = true;
  bool _osHasAccessibility = true;

  @override
  void initState() {
    super.initState();
    if (!kIsWeb && (Platform.isIOS || Platform.isAndroid)) {
      _touchInputMode = 'trackpad';
    } else {
      _touchInputMode = 'direct';
    }
    if (_mesh.customReceiveDirPath.isNotEmpty) {
      _localSaveDirPath = _mesh.customReceiveDirPath;
    }
    final initialRequestedTab = _mesh.consumeRequestedWorkspaceTab();
    if (initialRequestedTab != null) {
      _workspaceTabIndex = initialRequestedTab;
    } else if (_mesh.pendingDroppedFiles.isNotEmpty) {
      _workspaceTabIndex = 2;
    }
    _isDraggingFiles = _mesh.isGlobalFileDragHovering;
    if (_selectedPeerId == null && _mesh.peers.isNotEmpty) {
      _selectedPeerId = _mesh.peers.first.deviceId;
    }
    _zoomController.addListener(_onZoomMatrixChanged);
    _mesh.setPeerScreenActive(true);
    _mesh.addListener(_onMeshChanged);
    unawaited(_initAsync());
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _syncRequestedWorkspaceAndDroppedFiles();
      }
    });
  }

  void _onZoomMatrixChanged() {
    final s = _zoomController.value.getMaxScaleOnAxis();
    if ((s - _currentZoomScale).abs() > 0.04 && mounted) {
      setState(() {
        _currentZoomScale = s.clamp(1.0, 6.0);
      });
    }
  }

  final Set<String> _pending115Keys = <String>{};
  final Set<String> _completed115Keys = <String>{};
  final Set<String> _failed115Keys = <String>{};

  Future<void> _initAsync() async {
    await RemoteStorageService.ensureLocalDownloadsRootInitialized();
    await _mesh.ensureInitialized();
    final dir = await _mesh.getPeerDownloadsDirectory();
    if (mounted) {
      setState(() {
        _localSaveDirPath = dir.path;
        if (_selectedPeerId == null && _mesh.peers.isNotEmpty) {
          _selectedPeerId = _mesh.peers.first.deviceId;
        }
      });
    }
    if (!kIsWeb && (Platform.isMacOS || Platform.isAndroid)) {
      final perms = await _mesh.checkMacDesktopPermissions(prompt: false);
      _osHasScreenCapture = perms['screenCapture'] == true;
      _osHasAccessibility = perms['accessibility'] == true;
      if (mounted) setState(() {});
    }
    if (!mounted) return;
    _syncRequestedWorkspaceAndDroppedFiles();
    if (selectedPeer != null) {
      unawaited(_refreshRemoteSharedFiles());
    }
  }

  @override
  void dispose() {
    if (_isLandscapeLocked) {
      _restoreDeviceOrientation();
    }
    _stopDesktopStream(notify: false);
    _pointerThrottleTimer?.cancel();
    _wsPingTimer?.cancel();
    _keyRefreshTimer?.cancel();
    _cursorPosNotifier.dispose();
    _usingHardwareMouseNotifier.dispose();
    _frameBytesNotifier.dispose();
    _decodedUiImageNotifier.value?.dispose();
    _decodedUiImageNotifier.value = null;
    _decodedUiImageNotifier.dispose();
    _streamStatsNotifier.dispose();
    _zoomController.removeListener(_onZoomMatrixChanged);
    _zoomController.dispose();
    _desktopCanvasFocusNode.dispose();
    widget.appState.unregisterTabBackHandler(10, _handleBackPress);
    _mesh.setPeerScreenActive(false);
    _mesh.removeListener(_onMeshChanged);
    _remoteInputController.dispose();
    _castUrlController.dispose();
    _castTitleController.dispose();
    _chatInputController.dispose();
    _chatScrollController.dispose();
    _topBarScrollController.dispose();
    _tabBarScrollController.dispose();
    _peersSidebarScrollController.dispose();
    _rdpTopToolbarScrollController.dispose();
    _rdpBottomDockScrollController.dispose();
    _remoteControlScrollController.dispose();
    _transfersScrollController.dispose();
    _remoteFilesScrollController.dispose();
    super.dispose();
  }

  void _onMeshChanged() {
    if (!mounted) return;
    if (_selectedPeerId == null && _mesh.peers.isNotEmpty) {
      _selectedPeerId = _mesh.peers.first.deviceId;
    }
    _isDraggingFiles = _mesh.isGlobalFileDragHovering;
    _syncRequestedWorkspaceAndDroppedFiles();
    // Hot-upgrade from WAN Cloud / P2P stream to Direct WebSocket if IPv6/Virtual LAN probe succeeded!
    final peer = selectedPeer;
    if (_isStreamingDesktop &&
        peer != null &&
        peer.isLanReachable &&
        _activeWs == null &&
        _activeCrossNetStream != null) {
      unawaited(_startDesktopStream());
    }
    setState(() {});
  }

  PeerDeviceNode? get selectedPeer {
    final peers = _mesh.peers;
    if (peers.isEmpty) return null;
    if (_selectedPeerId != null) {
      for (final p in peers) {
        if (p.deviceId == _selectedPeerId) return p;
      }
    }
    return peers.first;
  }

  void _selectPeer(PeerDeviceNode peer) {
    final changed = _selectedPeerId != peer.deviceId;
    setState(() {
      _selectedPeerId = peer.deviceId;
      if (changed) {
        _selectedDisplayIndex = -1;
        _remoteDisplayCount = 1;
      }
    });
    if (changed) {
      if (_isStreamingDesktop) {
        _startDesktopStream();
      }
      unawaited(_refreshRemoteSharedFiles());
    }
  }

  // ===========================================================================
  // Zoom & Orientation Helpers (Windows Remote Desktop Mobile Experience)
  // ===========================================================================

  void _setDesktopZoom(
    double targetScale, {
    Offset? focalNormalized,
    Size? viewportSize,
  }) {
    final clamped = targetScale.clamp(1.0, 6.0);
    if (clamped <= 1.02) {
      _zoomController.value = Matrix4.identity();
      setState(() => _currentZoomScale = 1.0);
      return;
    }
    final vpW = viewportSize?.width ?? 360.0;
    final vpH = viewportSize?.height ?? 240.0;
    final focusNx = focalNormalized?.dx ?? _virtualCursorNx;
    final focusNy = focalNormalized?.dy ?? _virtualCursorNy;
    final fx = focusNx * vpW;
    final fy = focusNy * vpH;
    final tx = (vpW / 2.0 - fx * clamped).clamp(vpW * (1.0 - clamped), 0.0);
    final ty = (vpH / 2.0 - fy * clamped).clamp(vpH * (1.0 - clamped), 0.0);
    final m =
        Matrix4.identity()
          ..translate(tx, ty)
          ..scale(clamped);
    _zoomController.value = m;
    setState(() => _currentZoomScale = clamped);
  }

  void _autoPanZoomedViewportToFollowCursor(Size viewportSize) {
    final scale = _zoomController.value.getMaxScaleOnAxis();
    if (scale <= 1.05) return;
    final vpW = viewportSize.width;
    final vpH = viewportSize.height;
    if (vpW <= 0 || vpH <= 0) return;

    final currentMatrix = _zoomController.value.clone();
    double tx = currentMatrix.getTranslation().x;
    double ty = currentMatrix.getTranslation().y;

    // Cursor position in screen coordinates
    final cursorScreenX = _virtualCursorNx * vpW * scale + tx;
    final cursorScreenY = _virtualCursorNy * vpH * scale + ty;
    const edgeMargin = 42.0;

    if (cursorScreenX < edgeMargin) {
      tx += (edgeMargin - cursorScreenX);
    } else if (cursorScreenX > vpW - edgeMargin) {
      tx -= (cursorScreenX - (vpW - edgeMargin));
    }
    if (cursorScreenY < edgeMargin) {
      ty += (edgeMargin - cursorScreenY);
    } else if (cursorScreenY > vpH - edgeMargin) {
      ty -= (cursorScreenY - (vpH - edgeMargin));
    }

    tx = tx.clamp(vpW * (1.0 - scale), 0.0);
    ty = ty.clamp(vpH * (1.0 - scale), 0.0);
    _zoomController.value =
        Matrix4.identity()
          ..translate(tx, ty)
          ..scale(scale);
  }

  Future<void> _enterFullscreenDesktop({bool lockLandscape = false}) async {
    setState(() {
      _isDesktopFullscreen = true;
    });
    if (lockLandscape && !kIsWeb && (Platform.isIOS || Platform.isAndroid)) {
      _isLandscapeLocked = true;
      try {
        await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
        await SystemChrome.setPreferredOrientations([
          DeviceOrientation.landscapeLeft,
          DeviceOrientation.landscapeRight,
        ]);
      } catch (_) {}
    }
  }

  Future<void> _exitFullscreenDesktop() async {
    if (_isLandscapeLocked) {
      await _restoreDeviceOrientation();
    }
    if (mounted) {
      setState(() {
        _isDesktopFullscreen = false;
      });
    }
  }

  Future<void> _restoreDeviceOrientation() async {
    _isLandscapeLocked = false;
    if (!kIsWeb && (Platform.isIOS || Platform.isAndroid)) {
      try {
        await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
        await SystemChrome.setPreferredOrientations(DeviceOrientation.values);
      } catch (_) {}
    }
  }

  bool _handleBackPress() {
    if (!mounted) return false;
    if (_showFloatingKeyboardBar) {
      setState(() => _showFloatingKeyboardBar = false);
      return true;
    }
    if (_isDesktopFullscreen) {
      unawaited(_exitFullscreenDesktop());
      return true;
    }
    if (_isImmersiveWorkspace) {
      setState(() => _isImmersiveWorkspace = false);
      return true;
    }
    if (widget.appState.tvMode) {
      if (TvFocusZoneHelper.isFocusInside(_workspaceBodyZoneKey)) {
        if (TvFocusZoneHelper.scrollToTopIfScrolled(
          threshold: 100.0,
          zoneKeyToFocusTop: _workspaceBodyZoneKey,
        )) {
          return true;
        }
        if (TvFocusZoneHelper.stepFocusToZone(_workspaceTabsZoneKey)) {
          return true;
        }
      }
      if (TvFocusZoneHelper.isFocusInside(_workspaceTabsZoneKey)) {
        if (_isDesktopSidebarCollapsed && MediaQuery.sizeOf(context).width >= 900) {
          setState(() => _isDesktopSidebarCollapsed = false);
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) {
              TvFocusZoneHelper.stepFocusToZone(_peersZoneKey);
            }
          });
          return true;
        }
        if (TvFocusZoneHelper.stepFocusToZone(_peersZoneKey)) {
          return true;
        }
        if (TvFocusZoneHelper.stepFocusToZone(_topIdentityZoneKey)) {
          return true;
        }
      }
      if (TvFocusZoneHelper.isFocusInside(_peersZoneKey)) {
        if (TvFocusZoneHelper.stepFocusToZone(_topIdentityZoneKey)) {
          return true;
        }
      }
    }
    return false;
  }

  List<PeerDeviceNode> _resolveOnlineOrAvailablePeersForDrop() {
    final online = _mesh.peers.where((p) => p.isOnline).toList();
    if (online.isNotEmpty) {
      return online;
    }
    return List<PeerDeviceNode>.from(_mesh.peers);
  }

  void _syncRequestedWorkspaceAndDroppedFiles() {
    if (!mounted) return;
    bool stateChanged = false;
    final requestedTab = _mesh.consumeRequestedWorkspaceTab();
    if (requestedTab != null) {
      if (_isDesktopFullscreen) {
        _isDesktopFullscreen = false;
        if (_isLandscapeLocked) {
          unawaited(_restoreDeviceOrientation());
        }
        stateChanged = true;
      }
      if (_workspaceTabIndex != requestedTab) {
        _workspaceTabIndex = requestedTab;
        stateChanged = true;
      }
    }

    if (_mesh.pendingDroppedFiles.isNotEmpty &&
        _lastHandledDropGeneration != _mesh.dropBatchGeneration) {
      _lastHandledDropGeneration = _mesh.dropBatchGeneration;
      if (_workspaceTabIndex != 2) {
        _workspaceTabIndex = 2;
        stateChanged = true;
      }
      final candidates = _resolveOnlineOrAvailablePeersForDrop();
      if (candidates.length > 1) {
        // Multiple devices are online -> let the user choose target device(s)
        _scheduleDroppedFilesPeerPickerDialog();
      } else if (candidates.length == 1) {
        _sendStagedDroppedFilesToPeers([candidates.first]);
      } else {
        unawaited(_mesh.refreshDiscoveryNow());
      }
    }

    if (stateChanged && mounted) {
      setState(() {});
    }
  }

  void _scheduleDroppedFilesPeerPickerDialog() {
    if (_isDropPeerPickerShowing) return;
    Future<void>.microtask(() {
      if (!mounted ||
          _isDropPeerPickerShowing ||
          _mesh.pendingDroppedFiles.isEmpty) {
        return;
      }
      final phase = WidgetsBinding.instance.schedulerPhase;
      if (phase == SchedulerPhase.persistentCallbacks ||
          phase == SchedulerPhase.midFrameMicrotasks) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted &&
              !_isDropPeerPickerShowing &&
              _mesh.pendingDroppedFiles.isNotEmpty) {
            unawaited(_showDroppedFilesPeerPickerDialog());
          }
        });
        WidgetsBinding.instance.scheduleFrame();
      } else {
        unawaited(_showDroppedFilesPeerPickerDialog());
      }
    });
  }

  Future<void> _showDroppedFilesPeerPickerDialog() async {
    if (!mounted ||
        _isDropPeerPickerShowing ||
        _mesh.pendingDroppedFiles.isEmpty) {
      return;
    }
    _isDropPeerPickerShowing = true;
    final initialCandidates = _resolveOnlineOrAvailablePeersForDrop();
    final checkedIds = <String>{
      if (_selectedPeerId != null &&
          initialCandidates.any((p) => p.deviceId == _selectedPeerId))
        _selectedPeerId!
      else if (initialCandidates.isNotEmpty)
        initialCandidates.first.deviceId,
    };

    try {
      await showDialog<void>(
        context: context,
        builder: (dialogCtx) {
          return StatefulBuilder(
            builder: (ctx, setDialogState) {
              return ListenableBuilder(
                listenable: _mesh,
                builder: (ctx, _) {
                  final files = _mesh.pendingDroppedFiles;
                  final candidates = _resolveOnlineOrAvailablePeersForDrop();
                  checkedIds.removeWhere(
                    (id) => !candidates.any((p) => p.deviceId == id),
                  );
                  if (checkedIds.isEmpty && candidates.isNotEmpty) {
                    checkedIds.add(candidates.first.deviceId);
                  }
                  final totalBytes = files.fold<int>(
                    0,
                    (sum, f) => sum + (f.size > 0 ? f.size : 0),
                  );
                  final filePreview =
                      files.take(3).map((e) => e.name).join('、') +
                      (files.length > 3 ? ' 等 ${files.length} 个文件' : '');

                  return AlertDialog(
                    key: const ValueKey('drop_multi_peer_picker_dialog'),
                    backgroundColor: VideoPlatformTheme.bgElevated,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(16),
                      side: BorderSide(color: VideoPlatformTheme.borderStrong),
                    ),
                    titlePadding: const EdgeInsets.fromLTRB(20, 18, 20, 8),
                    contentPadding: const EdgeInsets.fromLTRB(20, 8, 20, 12),
                    actionsPadding: const EdgeInsets.fromLTRB(16, 4, 16, 14),
                    title: Row(
                      children: [
                        Icon(
                          Icons.devices_rounded,
                          size: 22,
                          color: VideoPlatformTheme.accent,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            '选择接收设备',
                            style: TextStyle(
                              fontSize: 16.5,
                              fontWeight: FontWeight.w800,
                              color: VideoPlatformTheme.textPrimary,
                            ),
                          ),
                        ),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 3,
                          ),
                          decoration: BoxDecoration(
                            color: const Color(
                              0xFF22C55E,
                            ).withValues(alpha: 0.16),
                            borderRadius: BorderRadius.circular(999),
                            border: Border.all(
                              color: const Color(
                                0xFF22C55E,
                              ).withValues(alpha: 0.55),
                            ),
                          ),
                          child: Text(
                            '${candidates.length} 台在线',
                            style: const TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w700,
                              color: Color(0xFF22C55E),
                            ),
                          ),
                        ),
                      ],
                    ),
                    content: SizedBox(
                      width: 480,
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Container(
                            width: double.infinity,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 9,
                            ),
                            decoration: BoxDecoration(
                              color: VideoPlatformTheme.accent.withValues(
                                alpha: 0.10,
                              ),
                              borderRadius: BorderRadius.circular(10),
                              border: Border.all(
                                color: VideoPlatformTheme.accent.withValues(
                                  alpha: 0.4,
                                ),
                              ),
                            ),
                            child: Row(
                              children: [
                                Icon(
                                  Icons.insert_drive_file_rounded,
                                  size: 18,
                                  color: VideoPlatformTheme.accent,
                                ),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: Text(
                                    files.isEmpty
                                        ? '暂无待发送文件'
                                        : '待发 ${files.length} 个文件（${_formatBytes(totalBytes)}）：$filePreview',
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 12.5,
                                      fontWeight: FontWeight.w600,
                                      color: VideoPlatformTheme.textPrimary,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(height: 10),
                          Row(
                            children: [
                              Text(
                                '可点击单台设备右侧「发送」，或勾选多台同时群发：',
                                style: TextStyle(
                                  fontSize: 12,
                                  color: VideoPlatformTheme.textSecondary,
                                ),
                              ),
                              const Spacer(),
                              if (candidates.length > 1)
                                TextButton(
                                  key: const ValueKey(
                                    'drop_peer_picker_toggle_all_btn',
                                  ),
                                  style: TextButton.styleFrom(
                                    visualDensity: VisualDensity.compact,
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 8,
                                      vertical: 2,
                                    ),
                                  ),
                                  onPressed: () {
                                    setDialogState(() {
                                      if (checkedIds.length ==
                                          candidates.length) {
                                        checkedIds
                                          ..clear()
                                          ..add(candidates.first.deviceId);
                                      } else {
                                        checkedIds.addAll(
                                          candidates.map((p) => p.deviceId),
                                        );
                                      }
                                    });
                                  },
                                  child: Text(
                                    checkedIds.length == candidates.length
                                        ? '仅选首台'
                                        : '全选 (${candidates.length})',
                                    style: const TextStyle(fontSize: 12),
                                  ),
                                ),
                            ],
                          ),
                          const SizedBox(height: 6),
                          if (candidates.isEmpty)
                            Padding(
                              padding: const EdgeInsets.symmetric(vertical: 20),
                              child: Center(
                                child: Text(
                                  '正在搜索在线设备...',
                                  style: TextStyle(
                                    fontSize: 13,
                                    color: VideoPlatformTheme.textSecondary,
                                  ),
                                ),
                              ),
                            )
                          else
                            ConstrainedBox(
                              constraints: const BoxConstraints(maxHeight: 300),
                              child: ListView.separated(
                                shrinkWrap: true,
                                itemCount: candidates.length,
                                separatorBuilder:
                                    (_, __) => const SizedBox(height: 8),
                                itemBuilder: (_, idx) {
                                  final p = candidates[idx];
                                  final isChecked = checkedIds.contains(
                                    p.deviceId,
                                  );
                                  return TvInkWell(
                                    key: ValueKey(
                                      'drop_peer_option_${p.deviceId}',
                                    ),
                                    borderRadius: BorderRadius.circular(11),
                                    onTap: () {
                                      setDialogState(() {
                                        if (isChecked) {
                                          checkedIds.remove(p.deviceId);
                                        } else {
                                          checkedIds.add(p.deviceId);
                                        }
                                      });
                                    },
                                    child: Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 10,
                                        vertical: 9,
                                      ),
                                      decoration: BoxDecoration(
                                        color:
                                            isChecked
                                                ? VideoPlatformTheme.accent
                                                    .withValues(alpha: 0.14)
                                                : VideoPlatformTheme.bgCard,
                                        borderRadius: BorderRadius.circular(11),
                                        border: Border.all(
                                          color:
                                              isChecked
                                                  ? VideoPlatformTheme.accent
                                                  : VideoPlatformTheme
                                                      .borderSubtle,
                                          width: isChecked ? 1.5 : 1.0,
                                        ),
                                      ),
                                      child: Row(
                                        children: [
                                          Checkbox(
                                            visualDensity:
                                                VisualDensity.compact,
                                            activeColor:
                                                VideoPlatformTheme.accent,
                                            value: isChecked,
                                            onChanged: (val) {
                                              setDialogState(() {
                                                if (val == true) {
                                                  checkedIds.add(p.deviceId);
                                                } else {
                                                  checkedIds.remove(p.deviceId);
                                                }
                                              });
                                            },
                                          ),
                                          Icon(
                                            _platformIcon(
                                              p.platform,
                                              isTv: p.isTv,
                                            ),
                                            size: 20,
                                            color: VideoPlatformTheme.accent,
                                          ),
                                          const SizedBox(width: 8),
                                          Expanded(
                                            child: Column(
                                              crossAxisAlignment:
                                                  CrossAxisAlignment.start,
                                              children: [
                                                Text(
                                                  p.deviceName,
                                                  maxLines: 1,
                                                  overflow:
                                                      TextOverflow.ellipsis,
                                                  style: TextStyle(
                                                    fontSize: 13.5,
                                                    fontWeight: FontWeight.w700,
                                                    color:
                                                        VideoPlatformTheme
                                                            .textPrimary,
                                                  ),
                                                ),
                                                const SizedBox(height: 2),
                                                Text(
                                                  '${p.isOnline ? "在线" : "已配对"} · ${p.connectionModeLabel} · ${p.formattedHost}',
                                                  maxLines: 1,
                                                  overflow:
                                                      TextOverflow.ellipsis,
                                                  style: TextStyle(
                                                    fontSize: 11.5,
                                                    color:
                                                        VideoPlatformTheme
                                                            .textSecondary,
                                                  ),
                                                ),
                                              ],
                                            ),
                                          ),
                                          const SizedBox(width: 8),
                                          OutlinedButton.icon(
                                            key: ValueKey(
                                              'drop_send_single_${p.deviceId}',
                                            ),
                                            style: OutlinedButton.styleFrom(
                                              visualDensity:
                                                  VisualDensity.compact,
                                              padding:
                                                  const EdgeInsets.symmetric(
                                                    horizontal: 10,
                                                    vertical: 5,
                                                  ),
                                            ),
                                            onPressed:
                                                files.isEmpty
                                                    ? null
                                                    : () {
                                                      Navigator.of(
                                                        dialogCtx,
                                                      ).pop();
                                                      _sendStagedDroppedFilesToPeers([
                                                        p,
                                                      ]);
                                                    },
                                            icon: const Icon(
                                              Icons.send_rounded,
                                              size: 13,
                                            ),
                                            label: const Text(
                                              '发送',
                                              style: TextStyle(fontSize: 12),
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  );
                                },
                              ),
                            ),
                        ],
                      ),
                    ),
                    actions: [
                      TextButton(
                        onPressed: () {
                          _mesh.clearPendingDroppedFiles();
                          Navigator.of(dialogCtx).pop();
                        },
                        child: Text(
                          '取消发送',
                          style: TextStyle(color: VideoPlatformTheme.danger),
                        ),
                      ),
                      TextButton(
                        onPressed: () => Navigator.of(dialogCtx).pop(),
                        child: const Text('稍后选择'),
                      ),
                      FilledButton.icon(
                        key: const ValueKey(
                          'confirm_drop_send_selected_peers_btn',
                        ),
                        onPressed:
                            (files.isEmpty || checkedIds.isEmpty)
                                ? null
                                : () {
                                  final targets =
                                      candidates
                                          .where(
                                            (p) =>
                                                checkedIds.contains(p.deviceId),
                                          )
                                          .toList();
                                  Navigator.of(dialogCtx).pop();
                                  if (targets.isNotEmpty) {
                                    _sendStagedDroppedFilesToPeers(targets);
                                  }
                                },
                        icon: const Icon(Icons.send_rounded, size: 15),
                        label: Text(
                          checkedIds.length > 1
                              ? '同时发送给 ${checkedIds.length} 台设备'
                              : '发送给所选设备',
                        ),
                      ),
                    ],
                  );
                },
              );
            },
          );
        },
      );
    } finally {
      _isDropPeerPickerShowing = false;
    }
  }

  void _sendStagedDroppedFilesToPeer(PeerDeviceNode peer) {
    _sendStagedDroppedFilesToPeers([peer]);
  }

  void _sendStagedDroppedFilesToPeers(List<PeerDeviceNode> targets) {
    if (targets.isEmpty) return;
    final files = _mesh.takePendingDroppedFiles();
    if (files.isEmpty) return;
    final validFiles =
        files
            .where(
              (item) =>
                  (item.localFilePath != null &&
                      item.localFilePath!.isNotEmpty) ||
                  (item.rawBytes != null && item.rawBytes!.isNotEmpty),
            )
            .toList();
    if (validFiles.isEmpty) return;
    if (_selectedPeerId != targets.first.deviceId) {
      _selectedPeerId = targets.first.deviceId;
    }
    for (final target in targets) {
      for (final item in validFiles) {
        unawaited(
          _mesh.sendFileToPeer(
            peer: target,
            fileName: item.name,
            localFilePath: item.localFilePath,
            rawBytes: item.rawBytes,
            expectedBytes: item.size > 0 ? item.size : null,
          ),
        );
      }
    }
    if (mounted) {
      if (_transfersScrollController.hasClients) {
        _transfersScrollController.animateTo(
          0,
          duration: const Duration(milliseconds: 220),
          curve: Curves.easeOut,
        );
      }
      final messenger = ScaffoldMessenger.maybeOf(context);
      final targetSummary =
          targets.length == 1
              ? '「${targets.first.deviceName}」'
              : '${targets.length} 台设备（${targets.map((e) => e.deviceName).join("、")}）';
      messenger?.showSnackBar(
        SnackBar(
          content: Text('已向$targetSummary开始发送 ${validFiles.length} 个拖拽文件'),
        ),
      );
      setState(() {});
    }
  }

  Future<void> _handleResendTransferTask(PeerFileTransferTask task) async {
    final peer = selectedPeer;
    final res = await _mesh.resendTransfer(task, fallbackPeer: peer);
    if (!mounted) return;
    if (_transfersScrollController.hasClients) {
      _transfersScrollController.animateTo(
        0,
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOut,
      );
    }
    if (res != null && res.status == 'failed' && (res.error ?? '').isNotEmpty) {
      ScaffoldMessenger.maybeOf(
        context,
      )?.showSnackBar(SnackBar(content: Text('重新发送失败：${res.error}')));
    }
  }

  // ===========================================================================
  // Remote Desktop Stream Management (WebSocket + HTTP/WAN Fallback)
  // ===========================================================================

  void _onIncomingEncodedScreenFrame({
    required Uint8List bytes,
    required String nextMode,
    required int nextW,
    required int nextH,
    int? nextDisplayCount,
    int? ackSeq,
    WebSocket? ackWs,
  }) {
    if (ackSeq != null && ackWs != null && ackWs.readyState == WebSocket.open) {
      try {
        ackWs.add('{"cmd":"frame_ack","seq":$ackSeq}');
      } catch (_) {}
    }

    final nowMs = DateTime.now().millisecondsSinceEpoch;
    if (_fpsWindowStartedAtMs == 0) {
      _fpsWindowStartedAtMs = nowMs;
    }
    _fpsWindowFrameCount++;
    final elapsedWindowMs = nowMs - _fpsWindowStartedAtMs;
    if (elapsedWindowMs >= 950) {
      final fps = ((_fpsWindowFrameCount * 1000) / elapsedWindowMs).round();
      _fpsWindowFrameCount = 0;
      _fpsWindowStartedAtMs = nowMs;
      _streamStatsNotifier.value = (fps: fps, rttMs: _latestMeasuredRttMs);
    }

    final resolvedDispCount =
        nextDisplayCount != null && nextDisplayCount > 0
            ? nextDisplayCount
            : _remoteDisplayCount;
    final wasNull = _latestFrameBytes == null;
    final metaChanged =
        wasNull ||
        _activeRemoteMode != nextMode ||
        _remoteScreenWidth != nextW ||
        _remoteScreenHeight != nextH ||
        _remoteDisplayCount != resolvedDispCount ||
        _desktopError != null;
    _latestFrameBytes = bytes;
    _frameBytesNotifier.value = bytes;
    _enqueueFrameForGpuDecode(bytes);
    if (metaChanged && mounted) {
      setState(() {
        _activeRemoteMode = nextMode;
        _remoteScreenWidth = nextW;
        _remoteScreenHeight = nextH;
        _remoteDisplayCount = resolvedDispCount;
        if (_selectedDisplayIndex >= resolvedDispCount) {
          _selectedDisplayIndex = -1;
        }
        _desktopError = null;
      });
    }
  }

  void _enqueueFrameForGpuDecode(Uint8List bytes) {
    // Latest-frame-wins single-slot mailbox: drops intermediate stale frames if GPU codec is busy!
    _pendingDecodeBytes = bytes;
    if (_isDecodingUiFrame) return;
    _isDecodingUiFrame = true;
    unawaited(_drainGpuDecodeQueue());
  }

  Future<void> _drainGpuDecodeQueue() async {
    try {
      while (mounted && _pendingDecodeBytes != null) {
        final nextBytes = _pendingDecodeBytes!;
        _pendingDecodeBytes = null;
        try {
          final codec = await ui.instantiateImageCodec(nextBytes);
          final frameInfo = await codec.getNextFrame();
          codec.dispose();
          if (!mounted) {
            frameInfo.image.dispose();
            return;
          }
          final prevImg = _decodedUiImageNotifier.value;
          _decodedUiImageNotifier.value = frameInfo.image;
          if (prevImg != null && !identical(prevImg, frameInfo.image)) {
            WidgetsBinding.instance.addPostFrameCallback(
              (_) => prevImg.dispose(),
            );
          }
        } catch (_) {
          // Invalid or partial frame bytes; Image.memory fallback handles or skips gracefully
        }
      }
    } finally {
      _isDecodingUiFrame = false;
    }
  }

  Future<void> _startDesktopStream() async {
    _stopDesktopStream(notify: false);
    final peer = selectedPeer;
    if (peer == null) return;

    setState(() {
      _isStreamingDesktop = true;
      _desktopError = null;
      _activeStreamRouteLabel = peer.connectionModeLabel;
    });

    if (!peer.isLanReachable) {
      _startCrossNetworkOrPollingStream(peer);
      return;
    }

    try {
      final ws = await WebSocket.connect(
        peer.wsUrl,
        customClient: PeerMeshService.createDirectPeerHttpClient(
          connectionTimeout: const Duration(seconds: 3),
        ),
      ).timeout(const Duration(seconds: 3));
      if (!mounted || !_isStreamingDesktop) {
        await ws.close();
        return;
      }
      _activeWs = ws;
      _activeStreamRouteLabel = peer.connectionModeLabel;
      _fpsWindowFrameCount = 0;
      _fpsWindowStartedAtMs = DateTime.now().millisecondsSinceEpoch;
      ws.add(
        jsonEncode({
          'cmd': 'start_stream',
          'mode': _captureMode,
          'maxWidth': _streamMaxWidth,
          'quality': _streamQuality,
          'fps': _streamFps,
          'displayIndex': _selectedDisplayIndex,
          'binaryFrames': true,
          'supportsAck': true,
          'autoSharpen': _autoSharpenStill,
          'minimizeApp': _captureMode == 'desktop' && _autoMinimizeRemoteApp,
        }),
      );
      _wsPingTimer?.cancel();
      _wsPingTimer = Timer.periodic(const Duration(milliseconds: 1500), (_) {
        final active = _activeWs;
        if (active != null && active.readyState == WebSocket.open) {
          try {
            active.add(
              '{"cmd":"ping","ts":${DateTime.now().millisecondsSinceEpoch}}',
            );
          } catch (_) {}
        }
      });
      ws.listen(
        (data) {
          if (!mounted || !_isStreamingDesktop) return;
          if (data is Uint8List || data is List<int>) {
            final packet =
                data is Uint8List
                    ? data
                    : Uint8List.fromList(data as List<int>);
            final decoded = PeerMeshService.tryDecodeBinaryScreenFrame(packet);
            if (decoded != null) {
              _onIncomingEncodedScreenFrame(
                bytes: decoded.bytes,
                nextMode: decoded.mode,
                nextW: decoded.width,
                nextH: decoded.height,
                nextDisplayCount: decoded.displayCount,
                ackSeq: decoded.seq,
                ackWs: ws,
              );
            }
            return;
          }
          if (data is String) {
            try {
              final map = jsonDecode(data);
              if (map is! Map<String, dynamic>) return;
              final ev = map['event'];
              if (ev == 'pong') {
                final sentTs = int.tryParse((map['ts'] ?? '').toString());
                if (sentTs != null) {
                  final rtt = (DateTime.now().millisecondsSinceEpoch - sentTs)
                      .clamp(1, 9999);
                  _latestMeasuredRttMs = rtt;
                  _streamStatsNotifier.value = (
                    fps: _streamStatsNotifier.value.fps,
                    rttMs: rtt,
                  );
                }
                return;
              }
              if (ev == 'screen_frame') {
                final b64 = (map['data'] ?? '').toString();
                if (b64.isNotEmpty) {
                  final bytes = base64Decode(b64);
                  final nextMode = (map['mode'] ?? _captureMode).toString();
                  final nextW =
                      int.tryParse((map['width'] ?? 1280).toString()) ?? 1280;
                  final nextH =
                      int.tryParse((map['height'] ?? 720).toString()) ?? 720;
                  final nextDispCnt = int.tryParse(
                    (map['displayCount'] ?? '').toString(),
                  );
                  final seq = int.tryParse((map['seq'] ?? '').toString());
                  _onIncomingEncodedScreenFrame(
                    bytes: bytes,
                    nextMode: nextMode,
                    nextW: nextW,
                    nextH: nextH,
                    nextDisplayCount: nextDispCnt,
                    ackSeq: seq,
                    ackWs: ws,
                  );
                }
              }
            } catch (_) {}
          }
        },
        onDone: () {
          if (mounted && _isStreamingDesktop && _activeWs == ws) {
            _activeWs = null;
            _wsPingTimer?.cancel();
            final curPeer = selectedPeer;
            if (curPeer != null) {
              _startCrossNetworkOrPollingStream(curPeer);
            }
          }
        },
        onError: (_) {
          if (mounted && _isStreamingDesktop && _activeWs == ws) {
            _activeWs = null;
            _wsPingTimer?.cancel();
            final curPeer = selectedPeer;
            if (curPeer != null) {
              _startCrossNetworkOrPollingStream(curPeer);
            }
          }
        },
      );
    } catch (_) {
      if (mounted && _isStreamingDesktop) {
        _startCrossNetworkOrPollingStream(peer);
      }
    }
  }

  void _startCrossNetworkOrPollingStream(PeerDeviceNode peer) {
    _activeCrossNetStream?.close();
    _activeCrossNetStream = null;
    _fpsWindowFrameCount = 0;
    _fpsWindowStartedAtMs = DateTime.now().millisecondsSinceEpoch;

    final crossHandle = _mesh.startCrossNetworkDesktopStream(
      peer: peer,
      mode: _captureMode,
      maxWidth: _streamMaxWidth,
      quality: _streamQuality,
      fps: _streamFps,
      displayIndex: _selectedDisplayIndex,
      autoSharpen: _autoSharpenStill,
      minimizeApp: _captureMode == 'desktop' && _autoMinimizeRemoteApp,
      onDisplayMetadata: (displayCount, _) {
        if (!mounted || !_isStreamingDesktop) return;
        if (displayCount > 0 && displayCount != _remoteDisplayCount) {
          setState(() {
            _remoteDisplayCount = displayCount;
            if (_selectedDisplayIndex >= displayCount) {
              _selectedDisplayIndex = -1;
            }
          });
        }
      },
      onFrame: (frame) {
        if (!mounted || !_isStreamingDesktop) return;
        final routeLabel =
            frame.transport == 'p2p_udp' ? '跨网 P2P 直连' : '跨网云端高速流';
        if (_activeStreamRouteLabel != routeLabel) {
          _activeStreamRouteLabel = routeLabel;
        }
        _onIncomingEncodedScreenFrame(
          bytes: frame.bytes,
          nextMode: frame.mode,
          nextW: frame.width,
          nextH: frame.height,
        );
      },
      onRttUpdate: (rttMs, transport) {
        if (!mounted || !_isStreamingDesktop) return;
        _latestMeasuredRttMs = rttMs;
        final routeLabel = transport == 'p2p_udp' ? '跨网 P2P 直连' : '跨网云端高速流';
        _activeStreamRouteLabel = routeLabel;
        _streamStatsNotifier.value = (
          fps: _streamStatsNotifier.value.fps,
          rttMs: rttMs,
        );
      },
    );

    if (crossHandle != null) {
      _activeCrossNetStream = crossHandle;
      return;
    }
    _startHttpPollingFallback();
  }

  void _startHttpPollingFallback() {
    _pollingTimer?.cancel();
    final peer = selectedPeer;
    if (peer != null && _captureMode == 'desktop' && _autoMinimizeRemoteApp) {
      unawaited(
        _mesh.sendRemoteControlCommand(peer, {
          'action': 'minimize_app',
          'targetMode': 'desktop',
        }),
      );
    }
    unawaited(_pollSingleFrame());
    final intervalMs = (1000 ~/ _streamFps.clamp(1, 30)).clamp(33, 1000);
    _pollingTimer = Timer.periodic(
      Duration(milliseconds: intervalMs),
      (_) => unawaited(_pollSingleFrame()),
    );
  }

  Future<void> _pollSingleFrame() async {
    if (_fetchingFrame || !_isStreamingDesktop) return;
    final peer = selectedPeer;
    if (peer == null) return;
    _fetchingFrame = true;
    try {
      final frame = await _mesh.fetchRemoteScreenFrame(
        peer,
        mode: _captureMode,
        maxWidth: _streamMaxWidth,
        quality: _streamQuality,
        displayIndex: _selectedDisplayIndex,
      );
      if (!mounted || !_isStreamingDesktop) return;
      if (frame != null) {
        _onIncomingEncodedScreenFrame(
          bytes: frame.bytes,
          nextMode: frame.captureMode,
          nextW: frame.width,
          nextH: frame.height,
        );
      } else if (_latestFrameBytes == null) {
        setState(() {
          _desktopError = '暂未获取到「${peer.deviceName}」的远程画面，请确认对方在线';
        });
      }
    } finally {
      _fetchingFrame = false;
    }
  }

  void _stopDesktopStream({bool notify = true}) {
    _pollingTimer?.cancel();
    _pollingTimer = null;
    _wsPingTimer?.cancel();
    _wsPingTimer = null;
    _keyRefreshTimer?.cancel();
    _keyRefreshTimer = null;
    _pointerThrottleTimer?.cancel();
    _pointerThrottleTimer = null;
    _pendingPointerPayload = null;
    _pendingDecodeBytes = null;
    final crossSub = _activeCrossNetStream;
    _activeCrossNetStream = null;
    crossSub?.close();
    final ws = _activeWs;
    _activeWs = null;
    if (ws != null) {
      try {
        ws.add(jsonEncode({'cmd': 'stop_stream'}));
        ws.close();
      } catch (_) {}
    }
    _isStreamingDesktop = false;
    _isDragLocked = false;
    _isDirectDragging = false;
    _isTapHoldDragging = false;
    _isHardwareMouseDown = false;
    if (notify && mounted) {
      setState(() {});
    }
  }

  void _updateStreamParams() {
    final ws = _activeWs;
    if (ws != null && ws.readyState == WebSocket.open) {
      ws.add(
        jsonEncode({
          'cmd': 'start_stream',
          'mode': _captureMode,
          'maxWidth': _streamMaxWidth,
          'quality': _streamQuality,
          'fps': _streamFps,
          'displayIndex': _selectedDisplayIndex,
          'binaryFrames': true,
          'supportsAck': true,
          'autoSharpen': _autoSharpenStill,
          'minimizeApp': _captureMode == 'desktop' && _autoMinimizeRemoteApp,
        }),
      );
    } else if (_activeCrossNetStream != null) {
      _activeCrossNetStream!.updateDisplayIndex?.call(_selectedDisplayIndex);
      _activeCrossNetStream!.updateParams(
        mode: _captureMode,
        maxWidth: _streamMaxWidth,
        quality: _streamQuality,
        fps: _streamFps,
        autoSharpen: _autoSharpenStill,
      );
    } else if (_isStreamingDesktop) {
      final peer = selectedPeer;
      if (peer != null) {
        _startCrossNetworkOrPollingStream(peer);
      }
    }
  }

  void _updateLocalVirtualCursor(double nx, double ny) {
    final clampedX = nx.clamp(0.0, 1.0);
    final clampedY = ny.clamp(0.0, 1.0);
    _virtualCursorNx = clampedX;
    _virtualCursorNy = clampedY;
    _cursorPosNotifier.value = Offset(clampedX, clampedY);
  }

  Future<void> _dispatchPointerPayloadNow(
    PeerDeviceNode peer,
    Map<String, dynamic> payload,
  ) async {
    _lastPointerSentAtMs = DateTime.now().millisecondsSinceEpoch;
    final ws = _activeWs;
    if (ws != null && ws.readyState == WebSocket.open) {
      ws.add(jsonEncode(payload));
      return;
    }
    // Pipelined 1-way non-blocking P2P UDP / Encrypted WAN control when cross-network streaming
    if (_activeCrossNetStream != null && !peer.isLanReachable) {
      unawaited(_mesh.sendFastRemoteControl(peer, payload));
      return;
    }
    if (_sendingHttpPointer &&
        (payload['type'] == 'move' || payload['type'] == 'drag')) {
      _pendingPointerPayload = payload;
      return;
    }
    _sendingHttpPointer = true;
    try {
      await _mesh.sendRemoteControlCommand(peer, payload);
      if (_isStreamingDesktop &&
          _activeCrossNetStream == null &&
          payload['type'] != 'move') {
        unawaited(_pollSingleFrame());
      }
    } finally {
      _sendingHttpPointer = false;
    }
  }

  Future<void> _sendRemotePointer({
    required String type,
    required double nx,
    required double ny,
    double deltaX = 0,
    double deltaY = 0,
  }) async {
    final peer = selectedPeer;
    if (peer == null) return;
    final clampedX = nx.clamp(0.0, 1.0);
    final clampedY = ny.clamp(0.0, 1.0);
    _updateLocalVirtualCursor(clampedX, clampedY);

    // Always target full OS desktop unless user explicitly selected 'app' only
    final targetMode = _captureMode == 'app' ? 'app' : 'desktop';
    final payload = <String, dynamic>{
      'action': 'mouse',
      'type': type,
      'nx': clampedX,
      'ny': clampedY,
      'deltaX': deltaX,
      'deltaY': deltaY,
      'targetMode': targetMode,
    };

    // Coalesce high-frequency move / drag / scroll events (10ms=100Hz on Direct WS; 15ms=66Hz on Cross-Network Stream; 22ms on HTTP)
    if (type == 'move' || type == 'drag' || type == 'scroll') {
      final hasFastWs =
          _activeWs != null && _activeWs!.readyState == WebSocket.open;
      final hasFastCrossNet = _activeCrossNetStream != null;
      final throttleMs = hasFastWs ? 10 : (hasFastCrossNet ? 15 : 22);
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      final elapsed = nowMs - _lastPointerSentAtMs;
      if (elapsed >= throttleMs &&
          _pointerThrottleTimer == null &&
          !_sendingHttpPointer) {
        unawaited(_dispatchPointerPayloadNow(peer, payload));
      } else {
        _pendingPointerPayload = payload;
        _pointerThrottleTimer ??= Timer(
          Duration(milliseconds: max(4, throttleMs - elapsed)),
          () {
            _pointerThrottleTimer = null;
            final pending = _pendingPointerPayload;
            _pendingPointerPayload = null;
            final activePeer = selectedPeer;
            if (pending != null && activePeer != null && mounted) {
              unawaited(_dispatchPointerPayloadNow(activePeer, pending));
            }
          },
        );
      }
      return;
    }

    // Discrete click / down / up events: cancel pending move and dispatch immediately
    _pointerThrottleTimer?.cancel();
    _pointerThrottleTimer = null;
    _pendingPointerPayload = null;
    await _dispatchPointerPayloadNow(peer, payload);
  }

  Future<void> _sendRemoteKey(String keyName) async {
    final peer = selectedPeer;
    if (peer == null) return;
    final targetMode = _captureMode == 'app' ? 'app' : 'desktop';
    final payload = {'action': 'key', 'key': keyName, 'targetMode': targetMode};
    final ws = _activeWs;
    if (ws != null && ws.readyState == WebSocket.open) {
      ws.add(jsonEncode(payload));
    } else if (_activeCrossNetStream != null && !peer.isLanReachable) {
      unawaited(_mesh.sendFastRemoteControl(peer, payload));
    } else {
      await _mesh.sendRemoteControlCommand(peer, payload);
      if (_isStreamingDesktop && _activeCrossNetStream == null) {
        _keyRefreshTimer?.cancel();
        _keyRefreshTimer = Timer(
          const Duration(milliseconds: 80),
          _pollSingleFrame,
        );
      }
    }
  }

  Future<void> _sendRemoteTextInstant(String text) async {
    final peer = selectedPeer;
    if (peer == null || text.isEmpty) return;
    final targetMode = _captureMode == 'app' ? 'app' : 'desktop';
    final payload = {
      'action': 'text',
      'text': text,
      'submit': false,
      'targetMode': targetMode,
    };
    final ws = _activeWs;
    if (ws != null && ws.readyState == WebSocket.open) {
      ws.add(jsonEncode(payload));
    } else if (_activeCrossNetStream != null && !peer.isLanReachable) {
      unawaited(_mesh.sendFastRemoteControl(peer, payload));
    } else {
      await _mesh.sendRemoteControlCommand(peer, payload);
    }
  }

  Future<void> _sendRemoteText({required bool submit}) async {
    final peer = selectedPeer;
    final text = _remoteInputController.text;
    if (peer == null || text.isEmpty) return;
    final targetMode = _captureMode == 'app' ? 'app' : 'desktop';
    final payload = {
      'action': 'text',
      'text': text,
      'submit': submit,
      'targetMode': targetMode,
    };
    final ws = _activeWs;
    if (ws != null && ws.readyState == WebSocket.open) {
      ws.add(jsonEncode(payload));
    } else {
      await _mesh.sendRemoteControlCommand(peer, payload);
    }
    if (submit) {
      _remoteInputController.clear();
    }
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          duration: const Duration(seconds: 2),
          content: Text('已发送文字到「${peer.deviceName}」'),
        ),
      );
    }
  }

  Future<void> _refreshRemoteSharedFiles() async {
    final peer = selectedPeer;
    if (peer == null) return;
    setState(() => _loadingRemoteFiles = true);
    final files = await _mesh.fetchRemoteSharedFiles(peer);
    if (!mounted) return;
    setState(() {
      _remoteFiles = files;
      _loadingRemoteFiles = false;
    });
  }

  Future<void> _openReceiveFolder({bool forceInMediaLibrary = false}) async {
    var targetDir = _localSaveDirPath.trim();
    if (targetDir.isEmpty) {
      try {
        final dir = await _mesh.getPeerDownloadsDirectory();
        targetDir = dir.path;
        if (mounted && _localSaveDirPath != targetDir) {
          setState(() => _localSaveDirPath = targetDir);
        }
      } catch (_) {}
    }
    if (targetDir.isEmpty) return;
    if (forceInMediaLibrary) {
      widget.appState.openLocalDirectoryInMediaLibrary(targetDir);
      return;
    }
    final opened = await NativeUtilsChannelHub.revealOrOpenLocalPath(
      targetDir,
      isDirectory: true,
    );
    if (!opened && mounted) {
      widget.appState.openLocalDirectoryInMediaLibrary(targetDir);
    }
  }

  Future<void> _revealOrOpenSavedFile(String savedPath) async {
    final clean = savedPath.trim();
    if (clean.isEmpty) return;
    final opened = await NativeUtilsChannelHub.revealOrOpenLocalPath(clean);
    if (!opened && mounted) {
      final parentDir = File(clean).parent.path;
      widget.appState.openLocalDirectoryInMediaLibrary(parentDir);
    }
  }

  Future<void> _pickAndSendFilesToPeer({required bool mediaOnly}) async {
    final peer = selectedPeer;
    if (peer == null) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('请先选择或添加一台目标客户端设备')));
      return;
    }
    try {
      final res = await NativeUtilsChannelHub.pickSystemFiles(
        mediaOnly: mediaOnly,
        allowMultiple: true,
      );
      if (res == null) {
        // Platform has no native system file dialog -> open built-in Local Video Media Library picker
        await _pickFromMediaLibraryAndSendToPeer(mediaOnly: mediaOnly);
        return;
      }
      if (res.isNotEmpty) {
        int count = 0;
        for (final item in res) {
          final name = (item['name'] ?? '传输文件').toString();
          final path = item['path']?.toString();
          final rawB = item['bytes'];
          final bytes = (rawB is Uint8List && rawB.isNotEmpty) ? rawB : null;
          if ((path != null && path.isNotEmpty) || bytes != null) {
            count++;
            unawaited(
              _mesh.sendFileToPeer(
                peer: peer,
                fileName: name,
                localFilePath: path,
                rawBytes: bytes,
              ),
            );
          }
        }
        if (count > 0 && mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('已向「${peer.deviceName}」发起 $count 个文件传输')),
          );
        }
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('选择文件失败：$e')));
      }
    }
  }

  Future<void> _pickFromMediaLibraryAndSendToPeer({
    bool mediaOnly = false,
  }) async {
    final peer = selectedPeer;
    if (peer == null) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('请先选择或添加一台目标客户端设备')));
      return;
    }
    await RemoteStorageService.ensureLocalDownloadsRootInitialized();
    final peerDir = await _mesh.getPeerDownloadsDirectory();
    if (!mounted) return;
    final picked = await showDialog<List<_PickedLibraryTransferItem>>(
      context: context,
      builder:
          (_) => _PeerMediaLibraryFilePickerDialog(
            appState: widget.appState,
            peerReceiveDirPath: peerDir.path,
            initialMediaOnly: mediaOnly,
          ),
    );
    if (!mounted || picked == null || picked.isEmpty) return;
    for (final item in picked) {
      unawaited(
        _mesh.sendFileToPeer(
          peer: peer,
          fileName: item.name,
          localFilePath: item.localPath,
          remoteStreamUrl: item.remoteUrl,
          remoteStreamHeaders: item.remoteHeaders,
          expectedBytes: item.size > 0 ? item.size : null,
        ),
      );
    }
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('已从视频资料库选择 ${picked.length} 个文件发送给「${peer.deviceName}」'),
      ),
    );
  }

  Future<void> _chooseReceiveDirectoryFromMediaLibrary() async {
    await RemoteStorageService.ensureLocalDownloadsRootInitialized();
    final defaultPeerDir = await _mesh.getDefaultPeerDownloadsDirectory();
    final currentDir = await _mesh.getPeerDownloadsDirectory();
    if (!mounted) return;
    final chosenPath = await showDialog<String>(
      context: context,
      builder:
          (_) => _PeerReceiveDirectoryPickerDialog(
            title: '设置接收文件与本地视频资料库位置',
            confirmLabel: '设为接收与共享位置',
            initialDirPath: currentDir.path,
            defaultPeerReceiveDirPath: defaultPeerDir.path,
            localLibraryRootPath:
                RemoteStorageService.defaultLocalDownloadsRoot(),
          ),
    );
    if (!mounted || chosenPath == null) return;
    final nextCustom =
        chosenPath == defaultPeerDir.path ? '' : chosenPath.trim();
    final resolved = await _mesh.setCustomReceiveDirectory(nextCustom);
    if (!mounted) return;
    setState(() {
      _localSaveDirPath = resolved.path;
    });
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('接收文件位置已设为：${resolved.path}'),
        action: SnackBarAction(
          label: '去资料库查看',
          onPressed: () {
            widget.appState.openLocalDirectoryInMediaLibrary(resolved.path);
          },
        ),
      ),
    );
  }

  Future<void> _downloadRemoteSharedFileToChosenLibraryFolder(
    PeerDeviceNode peer,
    PeerSharedFileItem item,
  ) async {
    await RemoteStorageService.ensureLocalDownloadsRootInitialized();
    final defaultPeerDir = await _mesh.getDefaultPeerDownloadsDirectory();
    final currentDir = await _mesh.getPeerDownloadsDirectory();
    if (!mounted) return;
    final chosenDir = await showDialog<String>(
      context: context,
      builder:
          (_) => _PeerReceiveDirectoryPickerDialog(
            title: '保存「${item.name}」到本地视频资料库',
            confirmLabel: '保存到此目录',
            initialDirPath: currentDir.path,
            defaultPeerReceiveDirPath: defaultPeerDir.path,
            localLibraryRootPath:
                RemoteStorageService.defaultLocalDownloadsRoot(),
          ),
    );
    if (!mounted || chosenDir == null || chosenDir.trim().isEmpty) return;
    unawaited(
      _mesh.downloadFileFromPeer(
        peer: peer,
        item: item,
        customSaveDirPath: chosenDir.trim(),
      ),
    );
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('开始保存「${item.name}」至 ${chosenDir.trim()}'),
        action: SnackBarAction(
          label: '打开资料库',
          onPressed: () {
            widget.appState.openLocalDirectoryInMediaLibrary(chosenDir.trim());
          },
        ),
      ),
    );
  }

  Future<void> _saveCurrentDesktopSnapshot() async {
    final bytes = _latestFrameBytes;
    final peer = selectedPeer;
    if (bytes == null || bytes.isEmpty) return;
    try {
      final dir = await _mesh.getPeerDownloadsDirectory();
      final ts = DateTime.now().millisecondsSinceEpoch;
      final safePeer = (peer?.deviceName ?? 'remote').replaceAll(
        RegExp(r'[/\\:\s]'),
        '_',
      );
      final file = File(
        '${dir.path}${Platform.pathSeparator}远程桌面截图_${safePeer}_$ts.jpg',
      );
      await file.writeAsBytes(bytes);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('已保存远程桌面截图：${file.path}'),
          action:
              (!kIsWeb &&
                      (Platform.isMacOS ||
                          Platform.isWindows ||
                          Platform.isLinux))
                  ? SnackBarAction(
                    label: Platform.isMacOS ? '在访达中查看' : '打开所在文件夹',
                    onPressed: () {
                      NativeUtilsChannelHub.revealOrOpenLocalPath(file.path);
                    },
                  )
                  : null,
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('保存截图失败：$e')));
    }
  }

  Future<void> _showAddPeerDialog() async {
    final ctrl = TextEditingController();
    final hostInput = await showDialog<String>(
      context: context,
      builder:
          (ctx) => AlertDialog(
            backgroundColor: VideoPlatformTheme.bgElevated,
            title: Row(
              children: [
                Icon(
                  Icons.add_link_rounded,
                  color: VideoPlatformTheme.accent,
                  size: 20,
                ),
                const SizedBox(width: 8),
                const Flexible(
                  child: Text(
                    '连接跨网络 / 远程客户端',
                    style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
                  ),
                ),
              ],
            ),
            content: SizedBox(
              width: 440,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '支持以下任意跨网/直连方式（默认端口 ${PeerMeshService.defaultHttpPort}）：\n'
                    '• 跨网一键邀请码：粘贴对方复制的 lgpeer://... 邀请码\n'
                    '• 公网 IPv6 / 域名隧道：例如 [240e:...]:18190 或 https://my-pc.example.com\n'
                    '• 局域网 / Tailscale / ZeroTier IP：例如 192.168.1.88 或 100.x.x.x',
                    style: TextStyle(
                      fontSize: 12.2,
                      color: VideoPlatformTheme.textSecondary,
                      height: 1.45,
                    ),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: ctrl,
                    autofocus: true,
                    onSubmitted: (v) => Navigator.of(ctx).pop(v),
                    decoration: InputDecoration(
                      labelText: '邀请码 lgpeer://... 或 IPv4 / [IPv6] / 域名',
                      hintText: 'lgpeer://... 或 192.168.1.88:18190',
                      prefixIcon: const Icon(Icons.lan_rounded),
                      suffixIcon: IconButton(
                        tooltip: '粘贴剪贴板',
                        icon: const Icon(Icons.content_paste_rounded, size: 18),
                        onPressed: () async {
                          final clip = await Clipboard.getData(
                            Clipboard.kTextPlain,
                          );
                          final txt = clip?.text?.trim() ?? '';
                          if (txt.isNotEmpty) {
                            ctrl.text = txt;
                          }
                        },
                      ),
                    ),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(),
                child: const Text('取消'),
              ),
              FilledButton.icon(
                onPressed: () => Navigator.of(ctx).pop(ctrl.text),
                icon: const Icon(Icons.link_rounded, size: 16),
                label: const Text('立即连接'),
              ),
            ],
          ),
    );
    if (hostInput == null || hostInput.trim().isEmpty) return;
    final node = await _mesh.addManualPeer(hostInput);
    if (!mounted) return;
    if (node != null) {
      _selectPeer(node);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            '已成功连接「${node.deviceName} (${node.connectionModeLabel})」！',
          ),
        ),
      );
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('无法连接到 $hostInput，请确认对方客户端已打开或配对码一致')),
      );
    }
  }

  Future<void> _showRenameDeviceDialog() async {
    final ctrl = TextEditingController(text: _mesh.deviceName);
    final nextName = await showDialog<String>(
      context: context,
      builder:
          (ctx) => AlertDialog(
            backgroundColor: VideoPlatformTheme.bgElevated,
            title: const Text(
              '修改本机显示名称',
              style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
            ),
            content: SizedBox(
              width: 380,
              child: TextField(
                controller: ctrl,
                autofocus: true,
                onSubmitted: (v) => Navigator.of(ctx).pop(v),
                decoration: const InputDecoration(
                  labelText: '本机设备名称',
                  hintText: '例如：书房 Mac mini / 客厅电视 / 我的 iPhone',
                ),
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () => Navigator.of(ctx).pop(ctrl.text),
                child: const Text('保存'),
              ),
            ],
          ),
    );
    if (nextName != null && nextName.trim().isNotEmpty) {
      await _mesh.setDeviceName(nextName);
    }
  }

  Future<void> _showWanPairingCodeDialog() async {
    final ctrl = TextEditingController(text: _mesh.pairingCode);
    final brokerCtrl = TextEditingController(text: _mesh.customWanBrokerUrl);
    await showDialog<void>(
      context: context,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (ctx, setDialogState) {
            final v6List = _mesh.globalIpv6Ips;
            final stunEp = _mesh.publicUdpEndpoint;
            return AlertDialog(
              backgroundColor: VideoPlatformTheme.bgElevated,
              title: Row(
                children: [
                  Icon(
                    Icons.public_rounded,
                    color: VideoPlatformTheme.accent,
                    size: 20,
                  ),
                  const SizedBox(width: 8),
                  const Flexible(
                    child: Text(
                      '跨网络高速互联设置（异地 / 4G/5G / 不同 Wi-Fi）',
                      style: TextStyle(
                        fontSize: 15.5,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ],
              ),
              content: SizedBox(
                width: 460,
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        title: const Text(
                          '启用跨网络多通道加密互联',
                          style: TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        subtitle: Text(
                          _mesh.isWanConnected
                              ? '云端信令已连通 (${_mesh.activeWanBroker})'
                              : (_mesh.wanEnabled
                                  ? '正在连接云端信令通道...'
                                  : '已关闭（仅局域网直连）'),
                          style: TextStyle(
                            fontSize: 12,
                            color:
                                _mesh.isWanConnected
                                    ? const Color(0xFF22C55E)
                                    : VideoPlatformTheme.textSecondary,
                          ),
                        ),
                        value: _mesh.wanEnabled,
                        onChanged: (v) async {
                          await _mesh.setWanEnabled(v);
                          setDialogState(() {});
                        },
                      ),
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: VideoPlatformTheme.bgCard,
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(
                            color: VideoPlatformTheme.borderSubtle,
                          ),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              '智能多路径加速状态（自动优选最快直连链路）：',
                              style: TextStyle(
                                fontSize: 11.5,
                                fontWeight: FontWeight.w700,
                                color: VideoPlatformTheme.accent,
                              ),
                            ),
                            const SizedBox(height: 4),
                            Text(
                              '• 公网 IPv6 直连：${v6List.isNotEmpty ? "已就绪 (${v6List.first})" : "当前网络未分配公网 IPv6"}\n'
                              '• STUN P2P 打洞：${stunEp.isNotEmpty ? "已探测公网端口 ($stunEp)" : "自动探测中"}\n'
                              '• 云端二进制推流：ChaCha20 零 Base64 高帧率流 + 动静自适应超清锐化',
                              style: TextStyle(
                                fontSize: 11.3,
                                color: VideoPlatformTheme.textSecondary,
                                height: 1.45,
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 10),
                      Row(
                        children: [
                          Expanded(
                            child: OutlinedButton.icon(
                              onPressed: () {
                                final invite =
                                    _mesh.buildCrossNetworkInviteCode();
                                Clipboard.setData(ClipboardData(text: invite));
                                ScaffoldMessenger.of(context).showSnackBar(
                                  const SnackBar(
                                    content: Text(
                                      '已复制跨网互联邀请码！发给另一台设备点击「添加 IP -> 粘贴」即可跨网秒连',
                                    ),
                                  ),
                                );
                              },
                              icon: const Icon(Icons.share_rounded, size: 15),
                              label: const Text(
                                '复制本机跨网邀请码',
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      TextField(
                        controller: ctrl,
                        decoration: const InputDecoration(
                          labelText: '跨网互联配对码（相同配对码自动发现彼此）',
                          hintText: '例如：LG-888888 或自定义密码',
                          prefixIcon: Icon(Icons.vpn_key_rounded),
                        ),
                      ),
                      const SizedBox(height: 10),
                      TextField(
                        controller: brokerCtrl,
                        decoration: const InputDecoration(
                          labelText: '自定义高速中继节点（可选，留空自动使用内置节点）',
                          hintText: '例如：wss://your-mqtt-broker.com:8084/mqtt',
                          prefixIcon: Icon(Icons.dns_rounded),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () async {
                    await _mesh.resetPairingCodeToAccountDefault(
                      serverBaseUrl: widget.appState.serverConfig.baseUrl,
                      serverSecret: widget.appState.serverConfig.secret,
                    );
                    await _mesh.setCustomWanBrokerUrl('');
                    ctrl.text = _mesh.pairingCode;
                    brokerCtrl.text = '';
                    setDialogState(() {});
                  },
                  child: const Text('恢复账号默认'),
                ),
                TextButton(
                  onPressed: () => Navigator.of(ctx).pop(),
                  child: const Text('取消'),
                ),
                FilledButton.icon(
                  onPressed: () async {
                    await _mesh.setCustomWanBrokerUrl(brokerCtrl.text);
                    final code = ctrl.text.trim();
                    if (code.isNotEmpty) {
                      await _mesh.setPairingCode(code);
                    }
                    if (ctx.mounted) {
                      Navigator.of(ctx).pop();
                    }
                  },
                  icon: const Icon(Icons.check_rounded, size: 16),
                  label: const Text('保存并重连'),
                ),
              ],
            );
          },
        );
      },
    );
  }

  Future<void> _showLocalQrDialog() async {
    final qrBytes = await TvLanInputService.generateQrPng(
      _mesh.localHttpUrl,
      size: 320,
    );
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder:
          (ctx) => AlertDialog(
            backgroundColor: VideoPlatformTheme.bgElevated,
            title: Row(
              children: [
                Icon(
                  Icons.qr_code_2_rounded,
                  color: VideoPlatformTheme.accent,
                  size: 22,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '扫码远程控制本机 (${_mesh.deviceName})',
                    style: const TextStyle(
                      fontSize: 15.5,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ],
            ),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (qrBytes != null && qrBytes.isNotEmpty)
                  Container(
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: Colors.white,
                      borderRadius: BorderRadius.circular(14),
                    ),
                    child: Image.memory(
                      qrBytes,
                      width: 200,
                      height: 200,
                      fit: BoxFit.contain,
                    ),
                  ),
                const SizedBox(height: 12),
                SelectableText(
                  _mesh.localHttpUrl,
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w800,
                    color: VideoPlatformTheme.accent,
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  '其它客户端可自动发现本机或手动输入上方 IP:端口；\n手机/电脑浏览器扫码也可直接打开网页端远程桌面与控制台。',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 12,
                    color: VideoPlatformTheme.textSecondary,
                    height: 1.45,
                  ),
                ),
              ],
            ),
            actions: [
              TextButton.icon(
                onPressed: () {
                  Clipboard.setData(ClipboardData(text: _mesh.localEndpoint));
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(content: Text('已复制本机地址：${_mesh.localEndpoint}')),
                  );
                },
                icon: const Icon(Icons.copy_rounded, size: 15),
                label: const Text('复制地址'),
              ),
              FilledButton(
                onPressed: () => Navigator.of(ctx).pop(),
                child: const Text('关闭'),
              ),
            ],
          ),
    );
  }

  static String _formatBytes(int bytes) {
    if (bytes <= 0) return '0 B';
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) {
      return '${(bytes / 1024).toStringAsFixed(1)} KB';
    }
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }

  static IconData _platformIcon(String platform, {bool isTv = false}) {
    if (isTv) return Icons.tv_rounded;
    switch (platform.toLowerCase()) {
      case 'macos':
        return Icons.laptop_mac_rounded;
      case 'ios':
        return Icons.phone_iphone_rounded;
      case 'android':
        return Icons.phone_android_rounded;
      case 'windows':
        return Icons.desktop_windows_rounded;
      case 'linux':
        return Icons.computer_rounded;
      case 'tvos':
        return Icons.connected_tv_rounded;
      default:
        return Icons.devices_rounded;
    }
  }

  @override
  Widget build(BuildContext context) {
    widget.appState.registerTabBackHandler(10, _handleBackPress);
    if (_isDesktopFullscreen) {
      return _buildFullscreenDesktopOverlay();
    }

    final screenWidth = MediaQuery.sizeOf(context).width;
    final isWide = screenWidth >= 900;
    final isImmersiveRdp = _workspaceTabIndex == 0 && _isImmersiveWorkspace;
    final hideTopBars =
        isImmersiveRdp ||
        (!isWide && _workspaceTabIndex == 0 && _isMobileHeaderCollapsed);
    final showDesktopSidebar =
        isWide && !_isDesktopSidebarCollapsed && !isImmersiveRdp;

    return Scaffold(
      backgroundColor: VideoPlatformTheme.bgPrimary,
      body: Column(
        children: [
          if (!hideTopBars)
            TvFocusZone(
              zoneKey: _topIdentityZoneKey,
              child: _buildTopIdentityBar(isWide: isWide),
            ),
          if (!isWide && !hideTopBars)
            TvFocusZone(
              zoneKey: _peersZoneKey,
              child: _buildMobilePeerHorizontalStrip(),
            ),
          Expanded(
            child: Row(
              children: [
                if (showDesktopSidebar)
                  SizedBox(
                    width: 280,
                    child: TvFocusZone(
                      zoneKey: _peersZoneKey,
                      child: _buildDesktopPeersSidebar(),
                    ),
                  ),
                Expanded(
                  child: Column(
                    children: [
                      if (!isImmersiveRdp)
                        TvFocusZone(
                          zoneKey: _workspaceTabsZoneKey,
                          child: _buildWorkspaceTabBar(isWide: isWide),
                        ),
                      Expanded(
                        child: TvFocusZone(
                          zoneKey: _workspaceBodyZoneKey,
                          child: _buildActiveWorkspacePane(),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildTopIdentityBar({required bool isWide}) {
    final onlineCount = _mesh.peers.where((p) => p.isOnline).length;
    final needsOsPermission =
        !kIsWeb &&
        ((Platform.isMacOS && (!_osHasScreenCapture || !_osHasAccessibility)) ||
            (Platform.isAndroid && !_osHasAccessibility));

    final identityLeft = Row(
      children: [
        Container(
          width: 34,
          height: 34,
          decoration: BoxDecoration(
            color: VideoPlatformTheme.accent.withValues(alpha: 0.16),
            borderRadius: BorderRadius.circular(10),
            border: Border.all(
              color: VideoPlatformTheme.accent.withValues(alpha: 0.4),
            ),
          ),
          child: Icon(
            Icons.hub_rounded,
            size: 19,
            color: VideoPlatformTheme.accent,
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Flexible(
                    child: Text(
                      '本机：${_mesh.deviceName}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w800,
                        color: VideoPlatformTheme.textPrimary,
                      ),
                    ),
                  ),
                  const SizedBox(width: 4),
                  TvInkWell(
                    onTap: _showRenameDeviceDialog,
                    borderRadius: BorderRadius.circular(4),
                    child: Padding(
                      padding: const EdgeInsets.all(3),
                      child: Icon(
                        Icons.edit_outlined,
                        size: 14,
                        color: VideoPlatformTheme.accent,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 2),
              Text(
                '本机：${_mesh.localEndpoint} · 跨网配对码：${_mesh.pairingCode} (${_mesh.isWanConnected ? "跨网已通" : (_mesh.wanEnabled ? "跨网连接中" : "仅局域网")}) · 在线：$onlineCount 台',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11,
                  color: VideoPlatformTheme.textSecondary,
                ),
              ),
            ],
          ),
        ),
      ],
    );

    final actionStrip = SingleChildScrollView(
      controller: _topBarScrollController,
      scrollDirection: Axis.horizontal,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          ActionChip(
            visualDensity: VisualDensity.compact,
            avatar: Icon(
              _mesh.isWanConnected
                  ? Icons.public_rounded
                  : Icons.vpn_key_rounded,
              size: 14,
              color:
                  _mesh.isWanConnected
                      ? const Color(0xFF22C55E)
                      : VideoPlatformTheme.accent,
            ),
            label: Text(
              '跨网配对码: ${_mesh.pairingCode}',
              style: const TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w700,
              ),
            ),
            onPressed: _showWanPairingCodeDialog,
          ),
          const SizedBox(width: 6),
          if (needsOsPermission) ...[
            ActionChip(
              visualDensity: VisualDensity.compact,
              avatar: const Icon(
                Icons.security_rounded,
                size: 14,
                color: Color(0xFFF59E0B),
              ),
              label: Text(
                Platform.isAndroid ? '开启安卓全设备远控无障碍' : '授权系统桌面与键鼠控制',
                style: const TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w700,
                ),
              ),
              onPressed: () async {
                final perms = await _mesh.checkMacDesktopPermissions(
                  prompt: true,
                );
                if (!mounted) return;
                setState(() {
                  _osHasScreenCapture = perms['screenCapture'] == true;
                  _osHasAccessibility = perms['accessibility'] == true;
                });
              },
            ),
            const SizedBox(width: 6),
          ],
          FilterChip(
            visualDensity: VisualDensity.compact,
            showCheckmark: false,
            selected: _mesh.allowRemoteControl,
            label: const Text(
              '允许被控',
              style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700),
            ),
            onSelected: (v) => _mesh.setAllowRemoteControl(v),
          ),
          const SizedBox(width: 6),
          if (_mesh.supportsNativeDesktopCapture) ...[
            FilterChip(
              visualDensity: VisualDensity.compact,
              showCheckmark: false,
              selected: _mesh.allowDesktopCapture,
              label: const Text(
                '共享全桌面',
                style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700),
              ),
              onSelected: (v) => _mesh.setAllowDesktopCapture(v),
            ),
            const SizedBox(width: 6),
          ],
          OutlinedButton.icon(
            style: OutlinedButton.styleFrom(
              visualDensity: VisualDensity.compact,
            ),
            onPressed: _showLocalQrDialog,
            icon: const Icon(Icons.qr_code_rounded, size: 14),
            label: const Text(
              '二维码',
              style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700),
            ),
          ),
          const SizedBox(width: 6),
          OutlinedButton.icon(
            style: OutlinedButton.styleFrom(
              visualDensity: VisualDensity.compact,
            ),
            onPressed: _showAddPeerDialog,
            icon: const Icon(Icons.add_link_rounded, size: 14),
            label: const Text(
              '添加 IP',
              style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700),
            ),
          ),
          const SizedBox(width: 6),
          FilledButton.tonalIcon(
            style: FilledButton.styleFrom(visualDensity: VisualDensity.compact),
            onPressed: () async {
              await _mesh.refreshDiscoveryNow();
              if (selectedPeer != null) {
                unawaited(_refreshRemoteSharedFiles());
              }
            },
            icon: const Icon(Icons.radar_rounded, size: 14),
            label: const Text(
              '刷新扫描',
              style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700),
            ),
          ),
        ],
      ),
    );

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
      decoration: BoxDecoration(
        color: VideoPlatformTheme.bgElevated,
        border: Border(
          bottom: BorderSide(color: VideoPlatformTheme.borderSubtle),
        ),
      ),
      child:
          isWide
              ? Row(
                children: [
                  Expanded(child: identityLeft),
                  const SizedBox(width: 10),
                  Flexible(child: actionStrip),
                ],
              )
              : Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  identityLeft,
                  const SizedBox(height: 6),
                  actionStrip,
                ],
              ),
    );
  }

  Widget _buildMobilePeerHorizontalStrip() {
    final peers = _mesh.peers;
    if (peers.isEmpty) {
      return Container(
        width: double.infinity,
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
        color: VideoPlatformTheme.bgCard,
        child: Row(
          children: [
            Icon(
              Icons.wifi_find_rounded,
              size: 15,
              color: VideoPlatformTheme.accent,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                '正在自动发现同局域网及同配对码跨网设备，也可点击「添加 IP」或「跨网配对码」连接',
                style: TextStyle(
                  fontSize: 11,
                  color: VideoPlatformTheme.textSecondary,
                ),
              ),
            ),
          ],
        ),
      );
    }

    return Container(
      height: 46,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: VideoPlatformTheme.bgCard,
        border: Border(
          bottom: BorderSide(color: VideoPlatformTheme.borderSubtle),
        ),
      ),
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        itemCount: peers.length,
        separatorBuilder: (_, __) => const SizedBox(width: 8),
        itemBuilder: (_, idx) {
          final p = peers[idx];
          final isSel = selectedPeer?.deviceId == p.deviceId;
          return TvInkWell(
            key: ValueKey('mobile_peer_${p.deviceId}'),
            borderRadius: BorderRadius.circular(18),
            onTap: () => _selectPeer(p),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 4),
              decoration: BoxDecoration(
                color:
                    isSel
                        ? VideoPlatformTheme.accent.withValues(alpha: 0.18)
                        : VideoPlatformTheme.bgElevated,
                borderRadius: BorderRadius.circular(18),
                border: Border.all(
                  color:
                      isSel
                          ? VideoPlatformTheme.accent
                          : VideoPlatformTheme.borderSubtle,
                ),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 7,
                    height: 7,
                    decoration: BoxDecoration(
                      color: p.isOnline ? const Color(0xFF22C55E) : Colors.grey,
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: 5),
                  Icon(
                    _platformIcon(p.platform, isTv: p.isTv),
                    size: 14,
                    color:
                        isSel
                            ? VideoPlatformTheme.accent
                            : VideoPlatformTheme.textSecondary,
                  ),
                  const SizedBox(width: 5),
                  Text(
                    '${p.deviceName} (${p.isLanReachable ? "内网" : "跨网"})',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: isSel ? FontWeight.w800 : FontWeight.w600,
                      color:
                          isSel
                              ? VideoPlatformTheme.accent
                              : VideoPlatformTheme.textPrimary,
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

  Widget _buildDesktopPeersSidebar() {
    final peers = _mesh.peers;
    return Container(
      decoration: BoxDecoration(
        color: VideoPlatformTheme.bgElevated,
        border: Border(
          right: BorderSide(color: VideoPlatformTheme.borderSubtle),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 10, 10, 6),
            child: Row(
              children: [
                Icon(
                  Icons.devices_other_rounded,
                  size: 16,
                  color: VideoPlatformTheme.accent,
                ),
                const SizedBox(width: 6),
                Text(
                  '互联客户端 (${peers.length})',
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w800,
                    color: VideoPlatformTheme.textPrimary,
                  ),
                ),
                const Spacer(),
                IconButton(
                  visualDensity: VisualDensity.compact,
                  tooltip: '手动添加设备 IP',
                  onPressed: _showAddPeerDialog,
                  icon: const Icon(Icons.add_circle_outline_rounded, size: 17),
                ),
              ],
            ),
          ),
          const Divider(height: 1),
          Expanded(
            child:
                peers.isEmpty
                    ? Center(
                      child: Padding(
                        padding: const EdgeInsets.all(20),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.radar_rounded,
                              size: 40,
                              color: VideoPlatformTheme.textMuted,
                            ),
                            const SizedBox(height: 10),
                            Text(
                              '暂未发现在线客户端',
                              style: TextStyle(
                                fontSize: 13.5,
                                fontWeight: FontWeight.w700,
                                color: VideoPlatformTheme.textPrimary,
                              ),
                            ),
                            const SizedBox(height: 6),
                            Text(
                              '同局域网或同「跨网配对码」下的客户端会自动出现在此处；也可点击下方按钮手动输入 IP 连接。',
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                fontSize: 11.5,
                                color: VideoPlatformTheme.textSecondary,
                                height: 1.45,
                              ),
                            ),
                            const SizedBox(height: 12),
                            FilledButton.tonalIcon(
                              onPressed: _showAddPeerDialog,
                              icon: const Icon(
                                Icons.add_link_rounded,
                                size: 15,
                              ),
                              label: const Text('手动输入 IP 连接'),
                            ),
                          ],
                        ),
                      ),
                    )
                    : ListView.separated(
                      controller: _peersSidebarScrollController,
                      padding: const EdgeInsets.all(10),
                      itemCount: peers.length,
                      separatorBuilder: (_, __) => const SizedBox(height: 8),
                      itemBuilder: (_, idx) {
                        final peer = peers[idx];
                        final isSel = selectedPeer?.deviceId == peer.deviceId;
                        return TvInkWell(
                          key: ValueKey('desktop_peer_${peer.deviceId}'),
                          borderRadius: BorderRadius.circular(12),
                          onTap: () => _selectPeer(peer),
                          child: Container(
                            padding: const EdgeInsets.all(11),
                            decoration: BoxDecoration(
                              color:
                                  isSel
                                      ? VideoPlatformTheme.accent.withValues(
                                        alpha: 0.15,
                                      )
                                      : VideoPlatformTheme.bgCard,
                              borderRadius: BorderRadius.circular(12),
                              border: Border.all(
                                color:
                                    isSel
                                        ? VideoPlatformTheme.accent
                                        : VideoPlatformTheme.borderSubtle,
                                width: 1.5,
                              ),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    Icon(
                                      _platformIcon(
                                        peer.platform,
                                        isTv: peer.isTv,
                                      ),
                                      size: 18,
                                      color:
                                          isSel
                                              ? VideoPlatformTheme.accent
                                              : VideoPlatformTheme.textPrimary,
                                    ),
                                    const SizedBox(width: 8),
                                    Expanded(
                                      child: Text(
                                        peer.deviceName,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 13.5,
                                          fontWeight: FontWeight.w800,
                                          color: VideoPlatformTheme.textPrimary,
                                        ),
                                      ),
                                    ),
                                    Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 6,
                                        vertical: 2,
                                      ),
                                      decoration: BoxDecoration(
                                        color:
                                            peer.isOnline
                                                ? const Color(
                                                  0xFF22C55E,
                                                ).withValues(alpha: 0.16)
                                                : Colors.grey.withValues(
                                                  alpha: 0.2,
                                                ),
                                        borderRadius: BorderRadius.circular(8),
                                      ),
                                      child: Text(
                                        peer.isOnline ? '在线' : '离线',
                                        style: TextStyle(
                                          fontSize: 10,
                                          fontWeight: FontWeight.w700,
                                          color:
                                              peer.isOnline
                                                  ? const Color(0xFF22C55E)
                                                  : Colors.grey,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 5),
                                Row(
                                  children: [
                                    Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 6,
                                        vertical: 1.5,
                                      ),
                                      decoration: BoxDecoration(
                                        color:
                                            peer.isLanReachable
                                                ? const Color(
                                                  0xFF22C55E,
                                                ).withValues(alpha: 0.14)
                                                : VideoPlatformTheme.accent
                                                    .withValues(alpha: 0.16),
                                        borderRadius: BorderRadius.circular(6),
                                      ),
                                      child: Text(
                                        peer.connectionModeLabel,
                                        style: TextStyle(
                                          fontSize: 10,
                                          fontWeight: FontWeight.w700,
                                          color:
                                              peer.isLanReachable
                                                  ? const Color(0xFF22C55E)
                                                  : VideoPlatformTheme.accent,
                                        ),
                                      ),
                                    ),
                                    const SizedBox(width: 6),
                                    Expanded(
                                      child: Text(
                                        '${peer.platformLabel} · ${peer.host}',
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 11,
                                          color: VideoPlatformTheme.textMuted,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 3),
                                Text(
                                  peer.nowPlayingTitle.isNotEmpty
                                      ? '🎬 正在播放：${peer.nowPlayingTitle}'
                                      : '📍 当前页面：${peer.activeTabName}',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    color:
                                        peer.nowPlayingTitle.isNotEmpty
                                            ? VideoPlatformTheme.accent
                                            : VideoPlatformTheme.textSecondary,
                                    fontWeight:
                                        peer.nowPlayingTitle.isNotEmpty
                                            ? FontWeight.w600
                                            : FontWeight.normal,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        );
                      },
                    ),
          ),
        ],
      ),
    );
  }

  Widget _buildWorkspaceTabBar({required bool isWide}) {
    final peer = selectedPeer;
    final tabs = const [
      (icon: Icons.desktop_windows_rounded, label: '显示桌面 & 远控画面'),
      (icon: Icons.gamepad_rounded, label: '遥控播控 & 投屏'),
      (icon: Icons.folder_shared_rounded, label: '传输文件 & 远端库'),
      (icon: Icons.forum_rounded, label: '发送消息 & 聊天'),
    ];

    return Container(
      height: 44,
      padding: const EdgeInsets.symmetric(horizontal: 10),
      decoration: BoxDecoration(
        color: VideoPlatformTheme.bgCard,
        border: Border(
          bottom: BorderSide(color: VideoPlatformTheme.borderSubtle),
        ),
      ),
      child: Row(
        children: [
          if (isWide)
            IconButton(
              visualDensity: VisualDensity.compact,
              tooltip:
                  _isDesktopSidebarCollapsed ? '展开左侧设备列表' : '收起左侧设备列表以放大画面',
              onPressed: () {
                setState(() {
                  _isDesktopSidebarCollapsed = !_isDesktopSidebarCollapsed;
                });
              },
              icon: Icon(
                _isDesktopSidebarCollapsed
                    ? Icons.menu_open_rounded
                    : Icons.view_sidebar_outlined,
                size: 18,
                color: VideoPlatformTheme.accent,
              ),
            ),
          if (!isWide && _workspaceTabIndex == 0)
            IconButton(
              visualDensity: VisualDensity.compact,
              tooltip: _isMobileHeaderCollapsed ? '展开顶部设备栏' : '收起顶部设备栏以放大桌面',
              onPressed: () {
                setState(() {
                  _isMobileHeaderCollapsed = !_isMobileHeaderCollapsed;
                });
              },
              icon: Icon(
                _isMobileHeaderCollapsed
                    ? Icons.expand_more_rounded
                    : Icons.expand_less_rounded,
                size: 19,
                color: VideoPlatformTheme.accent,
              ),
            ),
          Expanded(
            child: SingleChildScrollView(
              controller: _tabBarScrollController,
              scrollDirection: Axis.horizontal,
              child: Row(
                children: List.generate(tabs.length, (idx) {
                  final item = tabs[idx];
                  final selected = _workspaceTabIndex == idx;
                  return Padding(
                    padding: const EdgeInsets.only(right: 6),
                    child: TvInkWell(
                      borderRadius: BorderRadius.circular(16),
                      onTap: () {
                        setState(() => _workspaceTabIndex = idx);
                        if (idx == 0 &&
                            !_isStreamingDesktop &&
                            selectedPeer != null) {
                          _startDesktopStream();
                        } else if (idx != 0 && _isStreamingDesktop) {
                          _stopDesktopStream();
                        }
                        if (idx == 2 && selectedPeer != null) {
                          unawaited(_refreshRemoteSharedFiles());
                        }
                      },
                      child: Container(
                        height: 32,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 5,
                        ),
                        decoration: BoxDecoration(
                          color:
                              selected
                                  ? VideoPlatformTheme.accent
                                  : VideoPlatformTheme.bgElevated,
                          borderRadius: BorderRadius.circular(16),
                          border: Border.all(
                            color:
                                selected
                                    ? VideoPlatformTheme.accent
                                    : VideoPlatformTheme.borderSubtle,
                            width: 1.2,
                          ),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              item.icon,
                              size: 14,
                              color:
                                  selected
                                      ? Colors.black
                                      : VideoPlatformTheme.textSecondary,
                            ),
                            const SizedBox(width: 5),
                            Text(
                              item.label,
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w700,
                                color:
                                    selected
                                        ? Colors.black
                                        : VideoPlatformTheme.textPrimary,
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
          if (peer != null && isWide) ...[
            const SizedBox(width: 10),
            Icon(
              _platformIcon(peer.platform, isTv: peer.isTv),
              size: 16,
              color: VideoPlatformTheme.accent,
            ),
            const SizedBox(width: 6),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 160),
              child: Text(
                peer.deviceName,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w800,
                  color: VideoPlatformTheme.textPrimary,
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildActiveWorkspacePane() {
    switch (_workspaceTabIndex) {
      case 0:
        return _buildRemoteDesktopPane();
      case 1:
        return _buildRemoteControlPadPane();
      case 2:
        return _buildFileTransferPane();
      case 3:
        return _buildChatMessagingPane();
      default:
        return _buildRemoteDesktopPane();
    }
  }

  // ===========================================================================
  // Tab 0: Windows-Remote-Desktop Style Remote Desktop Viewer (`显示桌面 & 全设备控制`)
  // ===========================================================================

  Widget _buildRemoteDesktopPane() {
    final peer = selectedPeer;
    if (peer == null) {
      return _buildNoPeerSelectedPlaceholder(
        title: '选择或添加一台客户端以开启全设备远程桌面',
        subtitle:
            '支持实时查看并控制对方整个操作系统桌面与所有软件（macOS / Windows / Linux 系统全桌面、Android 全设备屏幕及 iOS / Apple TV 画面），支持双指无级放大 1x~6x、Windows 远程桌面式虚拟触控板指针与横屏全屏操控。',
      );
    }

    final isMobile = MediaQuery.sizeOf(context).width < 860;

    return Column(
      children: [
        // Compact single-line scrollable top toolbar (maximizes desktop viewport height on phones!)
        Container(
          height: 44,
          padding: const EdgeInsets.symmetric(horizontal: 10),
          decoration: BoxDecoration(
            color: VideoPlatformTheme.bgElevated,
            border: Border(
              bottom: BorderSide(color: VideoPlatformTheme.borderSubtle),
            ),
          ),
          child: Row(
            children: [
              ConstrainedBox(
                constraints: const BoxConstraints(minWidth: 92),
                child: FilledButton.icon(
                  style: FilledButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    backgroundColor:
                        _isStreamingDesktop
                            ? const Color(0xFFEF4444)
                            : VideoPlatformTheme.accent,
                    foregroundColor:
                        _isStreamingDesktop ? Colors.white : Colors.black,
                  ),
                  onPressed: () {
                    if (_isStreamingDesktop) {
                      _stopDesktopStream();
                    } else {
                      _startDesktopStream();
                    }
                  },
                  icon: Icon(
                    _isStreamingDesktop
                        ? Icons.stop_circle_outlined
                        : Icons.play_arrow_rounded,
                    size: 16,
                  ),
                  label: Text(
                    _isStreamingDesktop ? '停止远控' : '连接桌面',
                    style: const TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: SingleChildScrollView(
                  controller: _rdpTopToolbarScrollController,
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      // One-tap Landscape Fullscreen Button (Crucial for Mobile Phones!)
                      FilledButton.tonalIcon(
                        style: FilledButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                        ),
                        onPressed:
                            () => _enterFullscreenDesktop(
                              lockLandscape: isMobile,
                            ),
                        icon: const Icon(
                          Icons.screen_rotation_rounded,
                          size: 15,
                        ),
                        label: Text(
                          isMobile ? '横屏全屏放大' : '全屏桌面',
                          style: const TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                      FilterChip(
                        visualDensity: VisualDensity.compact,
                        showCheckmark: false,
                        selected: _isImmersiveWorkspace,
                        tooltip: '隐藏左侧设备栏、顶栏与底部虚拟按键坞，在窗口内获得 ~93% 纯净大屏体验',
                        avatar: Icon(
                          _isImmersiveWorkspace
                              ? Icons.fullscreen_exit_rounded
                              : Icons.aspect_ratio_rounded,
                          size: 14,
                        ),
                        label: Text(
                          _isImmersiveWorkspace ? '退出沉浸' : '沉浸宽屏',
                          style: const TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        onSelected: (v) {
                          setState(() => _isImmersiveWorkspace = v);
                        },
                      ),
                      const SizedBox(width: 6),

                      // One-tap Show OS Desktop / Minimize Remote App Window button
                      OutlinedButton.icon(
                        style: OutlinedButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                        ),
                        onPressed: () => _sendRemoteKey('show_desktop'),
                        icon: const Icon(
                          Icons.desktop_windows_rounded,
                          size: 14,
                        ),
                        label: const Text(
                          '显示系统桌面',
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                      FilterChip(
                        visualDensity: VisualDensity.compact,
                        showCheckmark: false,
                        selected: _autoMinimizeRemoteApp,
                        tooltip: '连接桌面时自动最小化远端流光应用窗口，直接显示对方完整操作系统桌面与其他软件',
                        label: const Text(
                          '自动隐藏远端本应用',
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        onSelected: (v) {
                          setState(() => _autoMinimizeRemoteApp = v);
                          if (v &&
                              _isStreamingDesktop &&
                              _captureMode == 'desktop') {
                            _sendRemoteKey('minimize_app');
                          }
                        },
                      ),
                      const SizedBox(width: 8),

                      // Input mode toggle: Windows RDP Virtual Trackpad vs Direct Touch
                      ChoiceChip(
                        visualDensity: VisualDensity.compact,
                        showCheckmark: false,
                        selected: _touchInputMode == 'trackpad',
                        avatar: const Icon(Icons.mouse_rounded, size: 14),
                        label: const Text(
                          '触控板指针 (Win远桌模式)',
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        onSelected: (_) {
                          setState(() => _touchInputMode = 'trackpad');
                        },
                      ),
                      const SizedBox(width: 6),
                      ChoiceChip(
                        visualDensity: VisualDensity.compact,
                        showCheckmark: false,
                        selected: _touchInputMode == 'direct',
                        avatar: const Icon(Icons.touch_app_rounded, size: 14),
                        label: const Text(
                          '触屏直点',
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        onSelected: (_) {
                          setState(() => _touchInputMode = 'direct');
                        },
                      ),
                      const SizedBox(width: 8),

                      // Quick Zoom Multiplier Pills (1x, 1.5x, 2x, 3x, 4x, 铺满)
                      for (final z in const [1.0, 1.5, 2.0, 3.0, 4.0])
                        Padding(
                          padding: const EdgeInsets.only(right: 4),
                          child: TvInkWell(
                            borderRadius: BorderRadius.circular(12),
                            onTap: () => _setDesktopZoom(z),
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 4,
                              ),
                              decoration: BoxDecoration(
                                color:
                                    (_currentZoomScale - z).abs() < 0.22
                                        ? VideoPlatformTheme.accent
                                        : VideoPlatformTheme.bgCard,
                                borderRadius: BorderRadius.circular(12),
                                border: Border.all(
                                  color:
                                      (_currentZoomScale - z).abs() < 0.22
                                          ? VideoPlatformTheme.accent
                                          : VideoPlatformTheme.borderSubtle,
                                ),
                              ),
                              child: Text(
                                '${z == z.roundToDouble() ? z.toInt() : z}x',
                                style: TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w800,
                                  color:
                                      (_currentZoomScale - z).abs() < 0.22
                                          ? Colors.black
                                          : VideoPlatformTheme.textPrimary,
                                ),
                              ),
                            ),
                          ),
                        ),
                      FilterChip(
                        visualDensity: VisualDensity.compact,
                        showCheckmark: false,
                        selected: _stretchToFill,
                        label: const Text(
                          '铺满无黑边',
                          style: TextStyle(fontSize: 11),
                        ),
                        onSelected: (v) => setState(() => _stretchToFill = v),
                      ),
                      const SizedBox(width: 8),

                      // Capture source selector: defaults to 'desktop' (entire OS desktop & device)
                      DropdownButtonHideUnderline(
                        child: DropdownButton<String>(
                          value: _captureMode,
                          isDense: true,
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w700,
                            color: VideoPlatformTheme.accent,
                          ),
                          items: const [
                            DropdownMenuItem(
                              value: 'desktop',
                              child: Text('🖥️ 控制整个系统桌面/设备'),
                            ),
                            DropdownMenuItem(
                              value: 'app',
                              child: Text('📱 仅控制流光应用窗口'),
                            ),
                          ],
                          onChanged: (v) {
                            if (v == null) return;
                            setState(() => _captureMode = v);
                            _updateStreamParams();
                          },
                        ),
                      ),
                      if (_captureMode == 'desktop') ...[
                        const SizedBox(width: 8),
                        DropdownButtonHideUnderline(
                          child: DropdownButton<int>(
                            key: const ValueKey('rdp_display_selector'),
                            value:
                                _selectedDisplayIndex < _remoteDisplayCount
                                    ? _selectedDisplayIndex
                                    : -1,
                            isDense: true,
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w700,
                              color: VideoPlatformTheme.accent,
                            ),
                            items: [
                              DropdownMenuItem<int>(
                                value: -1,
                                child: Text(
                                  _remoteDisplayCount > 1
                                      ? '🖵 全部屏幕 ($_remoteDisplayCount屏全景)'
                                      : '🖵 全部屏幕桌面',
                                ),
                              ),
                              for (
                                int di = 0;
                                di < max(1, _remoteDisplayCount);
                                di++
                              )
                                DropdownMenuItem<int>(
                                  value: di,
                                  child: Text(
                                    di == 0
                                        ? '🖥️ 屏幕 1 (主屏)'
                                        : '🖥️ 屏幕 ${di + 1}',
                                  ),
                                ),
                            ],
                            onChanged: (v) {
                              if (v == null) return;
                              setState(() => _selectedDisplayIndex = v);
                              _updateStreamParams();
                            },
                          ),
                        ),
                      ],
                      const SizedBox(width: 8),
                      DropdownButtonHideUnderline(
                        child: DropdownButton<int>(
                          value: _streamMaxWidth,
                          isDense: true,
                          style: TextStyle(
                            fontSize: 11.5,
                            color: VideoPlatformTheme.textPrimary,
                          ),
                          items: const [
                            DropdownMenuItem(
                              value: 3840,
                              child: Text('3840P 4K原画'),
                            ),
                            DropdownMenuItem(
                              value: 2560,
                              child: Text('2560P 2K超清'),
                            ),
                            DropdownMenuItem(
                              value: 1920,
                              child: Text('1920P 原画'),
                            ),
                            DropdownMenuItem(
                              value: 1440,
                              child: Text('1440P 锐利'),
                            ),
                            DropdownMenuItem(
                              value: 1280,
                              child: Text('1280P 高清'),
                            ),
                            DropdownMenuItem(
                              value: 960,
                              child: Text('960P 流畅'),
                            ),
                          ],
                          onChanged: (v) {
                            if (v == null) return;
                            setState(() => _streamMaxWidth = v);
                            _updateStreamParams();
                          },
                        ),
                      ),
                      const SizedBox(width: 8),
                      DropdownButtonHideUnderline(
                        child: DropdownButton<int>(
                          value:
                              _streamQuality >= 86
                                  ? 88
                                  : (_streamQuality >= 74 ? 78 : 65),
                          isDense: true,
                          style: TextStyle(
                            fontSize: 11.5,
                            color: VideoPlatformTheme.textPrimary,
                          ),
                          items: const [
                            DropdownMenuItem(value: 88, child: Text('超清锐利')),
                            DropdownMenuItem(value: 78, child: Text('高清均衡')),
                            DropdownMenuItem(value: 65, child: Text('极速低延')),
                          ],
                          onChanged: (v) {
                            if (v == null) return;
                            setState(() => _streamQuality = v);
                            _updateStreamParams();
                          },
                        ),
                      ),
                      const SizedBox(width: 8),
                      DropdownButtonHideUnderline(
                        child: DropdownButton<int>(
                          value: _streamFps,
                          isDense: true,
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w700,
                            color: VideoPlatformTheme.accent,
                          ),
                          items: const [
                            DropdownMenuItem(
                              value: 60,
                              child: Text('60 FPS 极速'),
                            ),
                            DropdownMenuItem(
                              value: 30,
                              child: Text('30 FPS 高刷'),
                            ),
                            DropdownMenuItem(
                              value: 15,
                              child: Text('15 FPS 省流'),
                            ),
                          ],
                          onChanged: (v) {
                            if (v == null) return;
                            setState(() {
                              _streamFps = v;
                            });
                            _updateStreamParams();
                          },
                        ),
                      ),
                      const SizedBox(width: 6),
                      FilterChip(
                        visualDensity: VisualDensity.compact,
                        showCheckmark: false,
                        selected: _autoSharpenStill,
                        tooltip:
                            '操作时保持高帧率丝滑跟手，画面静止 0.18 秒后自动补发 Q90+ 超清关键帧使文字锐利清晰',
                        label: const Text(
                          '智能锐化',
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        onSelected: (v) {
                          setState(() => _autoSharpenStill = v);
                          _updateStreamParams();
                        },
                      ),
                      const SizedBox(width: 6),
                      IconButton(
                        visualDensity: VisualDensity.compact,
                        tooltip: '保存远程桌面截图',
                        onPressed:
                            _latestFrameBytes != null
                                ? _saveCurrentDesktopSnapshot
                                : null,
                        icon: const Icon(Icons.camera_alt_outlined, size: 17),
                      ),
                      IconButton(
                        visualDensity: VisualDensity.compact,
                        tooltip:
                            _isBottomDockCollapsed
                                ? '展开底部虚拟鼠标与快捷键坞'
                                : '收起底部工具坞',
                        onPressed: () {
                          setState(() {
                            _isBottomDockCollapsed = !_isBottomDockCollapsed;
                          });
                        },
                        icon: Icon(
                          _isBottomDockCollapsed
                              ? Icons.dock_rounded
                              : Icons.keyboard_hide_outlined,
                          size: 17,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),

        // Main Interactive Remote Desktop Viewport with Floating Windows-RDP Action Bar
        Expanded(
          child: Container(
            width: double.infinity,
            color: const Color(0xFF050608),
            child: _buildInteractiveDesktopViewport(peer),
          ),
        ),

        // Bottom Windows-RDP Mouse & System Shortcut Dock (auto-hidden in Immersive Mode unless keyboard bar is active)
        if ((!_isImmersiveWorkspace && !_isBottomDockCollapsed) ||
            _showFloatingKeyboardBar)
          _buildBottomRdpControlDock(peer),
      ],
    );
  }

  Widget _buildBottomRdpControlDock(PeerDeviceNode peer) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: VideoPlatformTheme.bgElevated,
        border: Border(top: BorderSide(color: VideoPlatformTheme.borderSubtle)),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          // Row 1: Windows RDP Virtual Mouse Buttons + System Desktop Shortcuts
          SingleChildScrollView(
            controller: _rdpBottomDockScrollController,
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                // Virtual Mouse Left / Double / Right / Drag Lock / Scroll Wheel
                _buildMouseDockButton(
                  label: '左键单击',
                  icon: Icons.ads_click_rounded,
                  highlighted: false,
                  onTap:
                      () => _sendRemotePointer(
                        type: 'tap',
                        nx: _virtualCursorNx,
                        ny: _virtualCursorNy,
                      ),
                ),
                _buildMouseDockButton(
                  label: '双击打开',
                  icon: Icons.touch_app_rounded,
                  highlighted: false,
                  onTap:
                      () => _sendRemotePointer(
                        type: 'double_tap',
                        nx: _virtualCursorNx,
                        ny: _virtualCursorNy,
                      ),
                ),
                _buildMouseDockButton(
                  label: '右键菜单',
                  icon: Icons.more_horiz_rounded,
                  highlighted: false,
                  onTap:
                      () => _sendRemotePointer(
                        type: 'right_click',
                        nx: _virtualCursorNx,
                        ny: _virtualCursorNy,
                      ),
                ),
                _buildMouseDockButton(
                  label: _isDragLocked ? '松开拖拽' : '按住拖拽',
                  icon: Icons.pan_tool_alt_rounded,
                  highlighted: _isDragLocked,
                  onTap: () {
                    final next = !_isDragLocked;
                    setState(() => _isDragLocked = next);
                    _sendRemotePointer(
                      type: next ? 'down' : 'up',
                      nx: _virtualCursorNx,
                      ny: _virtualCursorNy,
                    );
                  },
                ),
                _buildMouseDockButton(
                  label: '滚轮上',
                  icon: Icons.arrow_upward_rounded,
                  highlighted: false,
                  onTap:
                      () => _sendRemotePointer(
                        type: 'scroll',
                        nx: _virtualCursorNx,
                        ny: _virtualCursorNy,
                        deltaY: 90,
                      ),
                ),
                _buildMouseDockButton(
                  label: '滚轮下',
                  icon: Icons.arrow_downward_rounded,
                  highlighted: false,
                  onTap:
                      () => _sendRemotePointer(
                        type: 'scroll',
                        nx: _virtualCursorNx,
                        ny: _virtualCursorNy,
                        deltaY: -90,
                      ),
                ),
                _buildMouseDockButton(
                  label: _showFloatingKeyboardBar ? '收起打字' : '打字输入',
                  icon: Icons.keyboard_rounded,
                  highlighted: _showFloatingKeyboardBar,
                  onTap: () {
                    setState(() {
                      _showFloatingKeyboardBar = !_showFloatingKeyboardBar;
                    });
                  },
                ),
                const SizedBox(width: 6),
                // System-wide Desktop Hotkeys (Controls the entire OS desktop!)
                _buildQuickKeyChip(
                  '显示桌面',
                  'show_desktop',
                  Icons.desktop_mac_outlined,
                ),
                _buildQuickKeyChip(
                  '切换窗口 Alt+Tab',
                  'alt+tab',
                  Icons.dynamic_feed_rounded,
                ),
                _buildQuickKeyChip(
                  '多任务视图',
                  'mission_control',
                  Icons.grid_view_rounded,
                ),
                _buildQuickKeyChip('复制', 'ctrl+c', Icons.copy_rounded),
                _buildQuickKeyChip('粘贴', 'ctrl+v', Icons.paste_rounded),
                _buildQuickKeyChip('全选', 'ctrl+a', Icons.select_all_rounded),
                _buildQuickKeyChip('撤销', 'ctrl+z', Icons.undo_rounded),
                _buildQuickKeyChip(
                  '回车 Enter',
                  'enter',
                  Icons.keyboard_return_rounded,
                ),
                _buildQuickKeyChip('Esc/返回', 'back', Icons.close_rounded),
                _buildQuickKeyChip('空格', 'space', Icons.space_bar_rounded),
                _buildQuickKeyChip(
                  '退格 ⌫',
                  'backspace',
                  Icons.backspace_outlined,
                ),
                _buildQuickKeyChip('Tab', 'tab', Icons.keyboard_tab_rounded),
                _buildQuickKeyChip('⬆️', 'up', Icons.keyboard_arrow_up_rounded),
                _buildQuickKeyChip(
                  '⬇️',
                  'down',
                  Icons.keyboard_arrow_down_rounded,
                ),
                _buildQuickKeyChip(
                  '⬅️',
                  'left',
                  Icons.keyboard_arrow_left_rounded,
                ),
                _buildQuickKeyChip(
                  '➡️',
                  'right',
                  Icons.keyboard_arrow_right_rounded,
                ),
              ],
            ),
          ),

          // Collapsible Remote Keyboard Input Bar (saves vertical space on phones when not typing)
          if (_showFloatingKeyboardBar) ...[
            const SizedBox(height: 6),
            Row(
              children: [
                Expanded(
                  child: SizedBox(
                    height: 34,
                    child: TextField(
                      controller: _remoteInputController,
                      autofocus: true,
                      onSubmitted: (_) => _sendRemoteText(submit: true),
                      style: const TextStyle(fontSize: 13),
                      decoration: const InputDecoration(
                        hintText: '输入中英文直接打字到远端电脑/手机当前窗口...',
                        prefixIcon: Icon(Icons.keyboard_alt_outlined, size: 16),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                OutlinedButton(
                  style: OutlinedButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                  ),
                  onPressed: () => _sendRemoteText(submit: false),
                  child: const Text('发送文字', style: TextStyle(fontSize: 11.5)),
                ),
                const SizedBox(width: 4),
                FilledButton(
                  style: FilledButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                  ),
                  onPressed: () => _sendRemoteText(submit: true),
                  child: const Text('发送并回车', style: TextStyle(fontSize: 11.5)),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildMouseDockButton({
    required String label,
    required IconData icon,
    required bool highlighted,
    required VoidCallback onTap,
  }) {
    return Padding(
      padding: const EdgeInsets.only(right: 6),
      child: TvInkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          decoration: BoxDecoration(
            color:
                highlighted
                    ? VideoPlatformTheme.accent
                    : VideoPlatformTheme.bgCard,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(
              color:
                  highlighted
                      ? Colors.white
                      : VideoPlatformTheme.accent.withValues(alpha: 0.45),
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                icon,
                size: 14,
                color: highlighted ? Colors.black : VideoPlatformTheme.accent,
              ),
              const SizedBox(width: 4),
              Text(
                label,
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w800,
                  color:
                      highlighted
                          ? Colors.black
                          : VideoPlatformTheme.textPrimary,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildQuickKeyChip(String label, String keyName, IconData icon) {
    return Padding(
      padding: const EdgeInsets.only(right: 5),
      child: ActionChip(
        visualDensity: VisualDensity.compact,
        avatar: Icon(icon, size: 13, color: VideoPlatformTheme.accent),
        label: Text(label, style: const TextStyle(fontSize: 11)),
        onPressed: () => _sendRemoteKey(keyName),
      ),
    );
  }

  KeyEventResult _handleDesktopCanvasTvKeyEvent(
    FocusNode node,
    KeyEvent event,
  ) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final k = event.logicalKey;

    // 1. Android TV D-Pad mode: Arrow keys move the virtual cursor and OK/Select clicks
    if (widget.appState.tvMode) {
      final step = event is KeyRepeatEvent ? 0.045 : 0.025;
      if (k == LogicalKeyboardKey.arrowUp) {
        _virtualCursorNy = (_virtualCursorNy - step).clamp(0.0, 1.0);
        _sendRemotePointer(
          type: 'move',
          nx: _virtualCursorNx,
          ny: _virtualCursorNy,
        );
        return KeyEventResult.handled;
      }
      if (k == LogicalKeyboardKey.arrowDown) {
        _virtualCursorNy = (_virtualCursorNy + step).clamp(0.0, 1.0);
        _sendRemotePointer(
          type: 'move',
          nx: _virtualCursorNx,
          ny: _virtualCursorNy,
        );
        return KeyEventResult.handled;
      }
      if (k == LogicalKeyboardKey.arrowLeft) {
        _virtualCursorNx = (_virtualCursorNx - step).clamp(0.0, 1.0);
        _sendRemotePointer(
          type: 'move',
          nx: _virtualCursorNx,
          ny: _virtualCursorNy,
        );
        return KeyEventResult.handled;
      }
      if (k == LogicalKeyboardKey.arrowRight) {
        _virtualCursorNx = (_virtualCursorNx + step).clamp(0.0, 1.0);
        _sendRemotePointer(
          type: 'move',
          nx: _virtualCursorNx,
          ny: _virtualCursorNy,
        );
        return KeyEventResult.handled;
      }
      if (k == LogicalKeyboardKey.select ||
          k == LogicalKeyboardKey.enter ||
          k == LogicalKeyboardKey.gameButtonA) {
        _sendRemotePointer(
          type: 'tap',
          nx: _virtualCursorNx,
          ny: _virtualCursorNy,
        );
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }

    // 2. Desktop / Hardware Keyboard Direct Passthrough (macOS / Windows / Linux / iPad keyboard)
    if (!_isStreamingDesktop) {
      return KeyEventResult.ignored;
    }
    // Ignore bare modifier presses
    if (k == LogicalKeyboardKey.shiftLeft ||
        k == LogicalKeyboardKey.shiftRight ||
        k == LogicalKeyboardKey.controlLeft ||
        k == LogicalKeyboardKey.controlRight ||
        k == LogicalKeyboardKey.metaLeft ||
        k == LogicalKeyboardKey.metaRight ||
        k == LogicalKeyboardKey.altLeft ||
        k == LogicalKeyboardKey.altRight ||
        k == LogicalKeyboardKey.capsLock) {
      return KeyEventResult.ignored;
    }

    final hw = HardwareKeyboard.instance;
    final hasCmdOrCtrl = hw.isMetaPressed || hw.isControlPressed;
    final hasAlt = hw.isAltPressed;
    final hasShift = hw.isShiftPressed;

    String? mappedSpecial;
    if (k == LogicalKeyboardKey.enter || k == LogicalKeyboardKey.numpadEnter) {
      mappedSpecial = 'enter';
    } else if (k == LogicalKeyboardKey.backspace) {
      mappedSpecial = 'backspace';
    } else if (k == LogicalKeyboardKey.delete) {
      mappedSpecial = 'delete';
    } else if (k == LogicalKeyboardKey.tab) {
      mappedSpecial = 'tab';
    } else if (k == LogicalKeyboardKey.escape) {
      mappedSpecial = 'escape';
    } else if (k == LogicalKeyboardKey.space) {
      mappedSpecial = 'space';
    } else if (k == LogicalKeyboardKey.arrowUp) {
      mappedSpecial = 'up';
    } else if (k == LogicalKeyboardKey.arrowDown) {
      mappedSpecial = 'down';
    } else if (k == LogicalKeyboardKey.arrowLeft) {
      mappedSpecial = 'left';
    } else if (k == LogicalKeyboardKey.arrowRight) {
      mappedSpecial = 'right';
    } else if (k == LogicalKeyboardKey.home) {
      mappedSpecial = 'home';
    } else if (k == LogicalKeyboardKey.end) {
      mappedSpecial = 'end';
    } else if (k == LogicalKeyboardKey.pageUp) {
      mappedSpecial = 'pageup';
    } else if (k == LogicalKeyboardKey.pageDown) {
      mappedSpecial = 'pagedown';
    } else if (k == LogicalKeyboardKey.f1) {
      mappedSpecial = 'f1';
    } else if (k == LogicalKeyboardKey.f2) {
      mappedSpecial = 'f2';
    } else if (k == LogicalKeyboardKey.f3) {
      mappedSpecial = 'f3';
    } else if (k == LogicalKeyboardKey.f4) {
      mappedSpecial = 'f4';
    } else if (k == LogicalKeyboardKey.f5) {
      mappedSpecial = 'f5';
    } else if (k == LogicalKeyboardKey.f6) {
      mappedSpecial = 'f6';
    } else if (k == LogicalKeyboardKey.f7) {
      mappedSpecial = 'f7';
    } else if (k == LogicalKeyboardKey.f8) {
      mappedSpecial = 'f8';
    } else if (k == LogicalKeyboardKey.f9) {
      mappedSpecial = 'f9';
    } else if (k == LogicalKeyboardKey.f10) {
      mappedSpecial = 'f10';
    } else if (k == LogicalKeyboardKey.f11) {
      mappedSpecial = 'f11';
    } else if (k == LogicalKeyboardKey.f12) {
      mappedSpecial = 'f12';
    }

    if (hasCmdOrCtrl || hasAlt) {
      final mods = <String>[];
      if (hw.isControlPressed || hw.isMetaPressed) {
        mods.add(hw.isMetaPressed ? 'cmd' : 'ctrl');
      }
      if (hasAlt) mods.add('alt');
      if (hasShift) mods.add('shift');
      final keyLabel = mappedSpecial ?? k.keyLabel.trim().toLowerCase();
      if (keyLabel.isNotEmpty) {
        unawaited(_sendRemoteKey('${mods.join('+')}+$keyLabel'));
        return KeyEventResult.handled;
      }
    }

    if (mappedSpecial != null) {
      unawaited(_sendRemoteKey(mappedSpecial));
      return KeyEventResult.handled;
    }

    final ch = event.character;
    if (ch != null && ch.isNotEmpty && ch.codeUnitAt(0) >= 0x20) {
      unawaited(_sendRemoteTextInstant(ch));
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  Widget _buildInteractiveDesktopViewport(PeerDeviceNode peer) {
    if (_latestFrameBytes == null) {
      return Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.desktop_windows_rounded,
                size: 52,
                color: VideoPlatformTheme.accent.withValues(alpha: 0.75),
              ),
              const SizedBox(height: 12),
              Text(
                _isStreamingDesktop
                    ? (_desktopError ?? '正在连接「${peer.deviceName}」的完整系统桌面...')
                    : '点击「连接桌面」实时查看并操控「${peer.deviceName}」整个系统桌面',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 14.5,
                  fontWeight: FontWeight.w800,
                  color: VideoPlatformTheme.textPrimary,
                ),
              ),
              const SizedBox(height: 8),
              Text(
                '• 支持控制对方整个电脑/手机/电视桌面及所有第三方应用（不仅限本应用）\n'
                '• 手机端默认采用「Windows 远程桌面触控板指针模式」：单指滑动精准移动鼠标指针、单击左键、双击打开、长按右键、双指无级放大 1x~6x，点击「横屏全屏放大」即可满屏操作',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 12,
                  color: VideoPlatformTheme.textSecondary,
                  height: 1.5,
                ),
              ),
              const SizedBox(height: 14),
              if (!_isStreamingDesktop)
                Wrap(
                  spacing: 10,
                  runSpacing: 8,
                  alignment: WrapAlignment.center,
                  children: [
                    FilledButton.icon(
                      onPressed: _startDesktopStream,
                      icon: const Icon(Icons.play_arrow_rounded),
                      label: const Text('立即连接远程桌面'),
                    ),
                    OutlinedButton.icon(
                      onPressed: () {
                        _startDesktopStream();
                        _enterFullscreenDesktop(
                          lockLandscape: MediaQuery.sizeOf(context).width < 860,
                        );
                      },
                      icon: const Icon(Icons.screen_rotation_rounded, size: 17),
                      label: const Text('连接并横屏全屏放大'),
                    ),
                  ],
                ),
            ],
          ),
        ),
      );
    }

    final aspect =
        (_remoteScreenWidth > 0 && _remoteScreenHeight > 0)
            ? (_remoteScreenWidth / _remoteScreenHeight)
            : (16.0 / 9.0);

    return Focus(
      focusNode: _desktopCanvasFocusNode,
      onKeyEvent: _handleDesktopCanvasTvKeyEvent,
      child: LayoutBuilder(
        builder: (ctx, outerConstraints) {
          final outerW = outerConstraints.maxWidth;
          final outerH = outerConstraints.maxHeight;

          // Compute exact canvas rect inside the viewport
          double canvasW = outerW;
          double canvasH = outerH;
          if (!_stretchToFill && outerW > 0 && outerH > 0) {
            if (outerW / outerH > aspect) {
              canvasH = outerH;
              canvasW = canvasH * aspect;
            } else {
              canvasW = outerW;
              canvasH = canvasW / aspect;
            }
          }
          final canvasSize = Size(
            canvasW > 0 ? canvasW : 320,
            canvasH > 0 ? canvasH : 180,
          );

          Offset sceneToNormalized(Offset localPoint) {
            final scenePt = _zoomController.toScene(localPoint);
            return Offset(
              (scenePt.dx / canvasSize.width).clamp(0.0, 1.0),
              (scenePt.dy / canvasSize.height).clamp(0.0, 1.0),
            );
          }

          final isTrackpad = _touchInputMode == 'trackpad';

          Widget desktopCanvas = SizedBox(
            width: canvasSize.width,
            height: canvasSize.height,
            child: RepaintBoundary(
              child: Stack(
                fit: StackFit.expand,
                children: [
                  ValueListenableBuilder<ui.Image?>(
                    valueListenable: _decodedUiImageNotifier,
                    builder: (ctx, uiImg, _) {
                      if (uiImg != null) {
                        return RawImage(
                          image: uiImg,
                          fit: BoxFit.fill,
                          filterQuality: FilterQuality.high,
                        );
                      }
                      return ValueListenableBuilder<Uint8List?>(
                        valueListenable: _frameBytesNotifier,
                        builder: (ctx, frameBytes, _) {
                          final activeBytes = frameBytes ?? _latestFrameBytes;
                          if (activeBytes == null) {
                            return const SizedBox.shrink();
                          }
                          return Image.memory(
                            activeBytes,
                            gaplessPlayback: true,
                            fit: BoxFit.fill,
                            filterQuality: FilterQuality.high,
                          );
                        },
                      );
                    },
                  ),
                  // High-visibility Windows-RDP Virtual Mouse Pointer Cursor (auto-hides when using a real hardware mouse cursor!)
                  ValueListenableBuilder<bool>(
                    valueListenable: _usingHardwareMouseNotifier,
                    builder: (ctx, usingHwMouse, _) {
                      if (usingHwMouse &&
                          !isTrackpad &&
                          !widget.appState.tvMode) {
                        return const SizedBox.shrink();
                      }
                      return ValueListenableBuilder<Offset>(
                        valueListenable: _cursorPosNotifier,
                        builder: (ctx, cursorNorm, _) {
                          return Positioned(
                            left: (cursorNorm.dx * canvasSize.width) - 4,
                            top: (cursorNorm.dy * canvasSize.height) - 4,
                            child: IgnorePointer(
                              child: CustomPaint(
                                size: const Size(28, 28),
                                painter: _RdpVirtualCursorPainter(
                                  isDragLocked:
                                      _isDragLocked ||
                                      _isDirectDragging ||
                                      _isTapHoldDragging,
                                ),
                              ),
                            ),
                          );
                        },
                      );
                    },
                  ),
                ],
              ),
            ),
          );

          final allowDirectRemoteDrag =
              !isTrackpad && (_currentZoomScale <= 1.05 || _isDragLocked);

          return Center(
            child: SizedBox(
              width: canvasSize.width,
              height: canvasSize.height,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  MouseRegion(
                    cursor: SystemMouseCursors.basic,
                    onHover: (event) {
                      if (!_usingHardwareMouseNotifier.value &&
                          event.kind == PointerDeviceKind.mouse) {
                        _usingHardwareMouseNotifier.value = true;
                      }
                      if (!isTrackpad && !_isHardwareMouseDown) {
                        final norm = sceneToNormalized(event.localPosition);
                        _sendRemotePointer(
                          type: _isDragLocked ? 'drag' : 'move',
                          nx: norm.dx,
                          ny: norm.dy,
                          deltaX: event.delta.dx,
                          deltaY: event.delta.dy,
                        );
                      }
                    },
                    child: Listener(
                      onPointerDown: (event) {
                        _desktopCanvasFocusNode.requestFocus();
                        if (event.kind == PointerDeviceKind.mouse) {
                          if (!_usingHardwareMouseNotifier.value) {
                            _usingHardwareMouseNotifier.value = true;
                          }
                          final norm =
                              isTrackpad
                                  ? Offset(_virtualCursorNx, _virtualCursorNy)
                                  : sceneToNormalized(event.localPosition);
                          if ((event.buttons & kSecondaryMouseButton) != 0) {
                            _sendRemotePointer(
                              type: 'right_click',
                              nx: norm.dx,
                              ny: norm.dy,
                            );
                          } else if ((event.buttons & kMiddleMouseButton) !=
                              0) {
                            _sendRemotePointer(
                              type: 'middle_click',
                              nx: norm.dx,
                              ny: norm.dy,
                            );
                          } else {
                            _isHardwareMouseDown = true;
                            _sendRemotePointer(
                              type: 'down',
                              nx: norm.dx,
                              ny: norm.dy,
                            );
                          }
                        } else if (_usingHardwareMouseNotifier.value) {
                          _usingHardwareMouseNotifier.value = false;
                        }
                      },
                      onPointerMove: (event) {
                        if (event.kind == PointerDeviceKind.mouse &&
                            _isHardwareMouseDown) {
                          final norm =
                              isTrackpad
                                  ? Offset(_virtualCursorNx, _virtualCursorNy)
                                  : sceneToNormalized(event.localPosition);
                          _sendRemotePointer(
                            type: 'drag',
                            nx: norm.dx,
                            ny: norm.dy,
                            deltaX: event.delta.dx,
                            deltaY: event.delta.dy,
                          );
                        }
                      },
                      onPointerUp: (event) {
                        if (event.kind == PointerDeviceKind.mouse &&
                            _isHardwareMouseDown) {
                          _isHardwareMouseDown = false;
                          final norm =
                              isTrackpad
                                  ? Offset(_virtualCursorNx, _virtualCursorNy)
                                  : sceneToNormalized(event.localPosition);
                          _sendRemotePointer(
                            type: 'up',
                            nx: norm.dx,
                            ny: norm.dy,
                          );
                        }
                      },
                      onPointerCancel: (event) {
                        if (event.kind == PointerDeviceKind.mouse &&
                            _isHardwareMouseDown) {
                          _isHardwareMouseDown = false;
                          final norm =
                              isTrackpad
                                  ? Offset(_virtualCursorNx, _virtualCursorNy)
                                  : sceneToNormalized(event.localPosition);
                          _sendRemotePointer(
                            type: 'up',
                            nx: norm.dx,
                            ny: norm.dy,
                          );
                        }
                      },
                      onPointerSignal: (signal) {
                        if (signal is PointerScrollEvent) {
                          final norm =
                              isTrackpad
                                  ? Offset(_virtualCursorNx, _virtualCursorNy)
                                  : sceneToNormalized(signal.localPosition);
                          _sendRemotePointer(
                            type: 'scroll',
                            nx: norm.dx,
                            ny: norm.dy,
                            deltaX: -signal.scrollDelta.dx,
                            deltaY: -signal.scrollDelta.dy,
                          );
                        }
                      },
                      onPointerPanZoomStart: (_) {
                        _panZoomBaseScale = _currentZoomScale;
                      },
                      onPointerPanZoomUpdate: (event) {
                        // MacBook Trackpad & Windows Precision Touchpad 2-finger gesture support:
                        // Pinch zooms the local viewport; 2-finger pan scrolls the remote desktop smoothly!
                        if ((event.scale - 1.0).abs() > 0.035) {
                          final nextScale = (_panZoomBaseScale * event.scale)
                              .clamp(1.0, 6.0);
                          _setDesktopZoom(
                            nextScale,
                            focalNormalized:
                                isTrackpad
                                    ? Offset(_virtualCursorNx, _virtualCursorNy)
                                    : sceneToNormalized(event.localPosition),
                            viewportSize: canvasSize,
                          );
                        } else if (event.panDelta != Offset.zero) {
                          final norm =
                              isTrackpad
                                  ? Offset(_virtualCursorNx, _virtualCursorNy)
                                  : sceneToNormalized(event.localPosition);
                          _sendRemotePointer(
                            type: 'scroll',
                            nx: norm.dx,
                            ny: norm.dy,
                            deltaX: event.panDelta.dx,
                            deltaY: event.panDelta.dy,
                          );
                        }
                      },
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        // Exclude hardware mouse from GestureDetector so real mouse clicks/drags have 0ms delay!
                        // Exclude trackpad from GestureDetector so MacBook/Windows trackpad 2-finger pan goes to onPointerPanZoomUpdate!
                        supportedDevices: const {
                          PointerDeviceKind.touch,
                          PointerDeviceKind.stylus,
                          PointerDeviceKind.invertedStylus,
                          PointerDeviceKind.unknown,
                        },
                        onTapUp: (details) {
                          _desktopCanvasFocusNode.requestFocus();
                          final nowMs = DateTime.now().millisecondsSinceEpoch;
                          final isRapidSecondTap =
                              (nowMs - _lastTouchTapAtMs) <= 280 &&
                              (details.localPosition - _lastTouchTapLocalPos)
                                      .distance <=
                                  28.0;
                          _lastTouchTapAtMs = isRapidSecondTap ? 0 : nowMs;
                          _lastTouchTapLocalPos = details.localPosition;

                          if (isTrackpad) {
                            _sendRemotePointer(
                              type: isRapidSecondTap ? 'double_tap' : 'tap',
                              nx: _virtualCursorNx,
                              ny: _virtualCursorNy,
                            );
                          } else {
                            final norm = sceneToNormalized(
                              details.localPosition,
                            );
                            final effectiveType =
                                isRapidSecondTap
                                    ? 'double_tap'
                                    : (_pointerTool == 'drag'
                                        ? 'tap'
                                        : _pointerTool);
                            _sendRemotePointer(
                              type: effectiveType,
                              nx: norm.dx,
                              ny: norm.dy,
                            );
                          }
                        },
                        onLongPressStart: (details) {
                          HapticFeedback.mediumImpact();
                          if (isTrackpad) {
                            _sendRemotePointer(
                              type: 'right_click',
                              nx: _virtualCursorNx,
                              ny: _virtualCursorNy,
                            );
                          } else {
                            final norm = sceneToNormalized(
                              details.localPosition,
                            );
                            _sendRemotePointer(
                              type: 'right_click',
                              nx: norm.dx,
                              ny: norm.dy,
                            );
                          }
                        },
                        onSecondaryTapUp: (details) {
                          final norm =
                              isTrackpad
                                  ? Offset(_virtualCursorNx, _virtualCursorNy)
                                  : sceneToNormalized(details.localPosition);
                          _sendRemotePointer(
                            type: 'right_click',
                            nx: norm.dx,
                            ny: norm.dy,
                          );
                        },
                        onScaleStart: (details) {
                          _lastTrackpadPanLocal = details.localFocalPoint;
                          _scaleGestureStartZoom = _currentZoomScale;
                          final nowMs = DateTime.now().millisecondsSinceEpoch;
                          if (isTrackpad &&
                              details.pointerCount == 1 &&
                              !_isDragLocked &&
                              (nowMs - _lastTouchTapAtMs) <= 320 &&
                              (details.localFocalPoint - _lastTouchTapLocalPos)
                                      .distance <=
                                  36.0) {
                            // One-handed Double-Tap & Hold Drag (MacBook / Microsoft RD Client style)
                            _isTapHoldDragging = true;
                            _lastTouchTapAtMs = 0;
                            HapticFeedback.selectionClick();
                            _sendRemotePointer(
                              type: 'down',
                              nx: _virtualCursorNx,
                              ny: _virtualCursorNy,
                            );
                          } else if (!isTrackpad &&
                              allowDirectRemoteDrag &&
                              details.pointerCount == 1) {
                            _isDirectDragging = true;
                            final norm = sceneToNormalized(
                              details.localFocalPoint,
                            );
                            _sendRemotePointer(
                              type: 'down',
                              nx: norm.dx,
                              ny: norm.dy,
                            );
                          }
                        },
                        onScaleUpdate: (details) {
                          final prev =
                              _lastTrackpadPanLocal ?? details.localFocalPoint;
                          final delta = details.localFocalPoint - prev;
                          _lastTrackpadPanLocal = details.localFocalPoint;

                          if (details.pointerCount >= 2) {
                            if (_isDirectDragging || _isTapHoldDragging) {
                              _isDirectDragging = false;
                              _isTapHoldDragging = false;
                              _sendRemotePointer(
                                type: 'up',
                                nx: _virtualCursorNx,
                                ny: _virtualCursorNy,
                              );
                            }
                            // Distinguish 2-finger parallel scroll vs 2-finger pinch zoom (RustDesk / noVNC mobile UX)
                            if ((details.scale - 1.0).abs() < 0.055) {
                              if (delta != Offset.zero) {
                                _sendRemotePointer(
                                  type: 'scroll',
                                  nx: _virtualCursorNx,
                                  ny: _virtualCursorNy,
                                  deltaX: delta.dx * 1.8,
                                  deltaY: delta.dy * 1.8,
                                );
                              }
                            } else {
                              final nextScale = (_scaleGestureStartZoom *
                                      details.scale)
                                  .clamp(1.0, 6.0);
                              _setDesktopZoom(
                                nextScale,
                                focalNormalized: Offset(
                                  _virtualCursorNx,
                                  _virtualCursorNy,
                                ),
                                viewportSize: canvasSize,
                              );
                            }
                            return;
                          }

                          if (isTrackpad) {
                            // Ballistic velocity-accelerated trackpad pointer:
                            // sub-pixel accuracy when slow, effortless full-screen traversal when fast!
                            final effScale = max(1.0, _currentZoomScale * 0.65);
                            final ballisticGain =
                                _trackpadSensitivity *
                                (0.82 + min(1.95, delta.distance * 0.085));
                            final dnx =
                                (delta.dx / canvasSize.width) *
                                (ballisticGain / effScale);
                            final dny =
                                (delta.dy / canvasSize.height) *
                                (ballisticGain / effScale);
                            final nextNx = (_virtualCursorNx + dnx).clamp(
                              0.0,
                              1.0,
                            );
                            final nextNy = (_virtualCursorNy + dny).clamp(
                              0.0,
                              1.0,
                            );
                            _updateLocalVirtualCursor(nextNx, nextNy);
                            _autoPanZoomedViewportToFollowCursor(canvasSize);
                            _sendRemotePointer(
                              type:
                                  (_isDragLocked || _isTapHoldDragging)
                                      ? 'drag'
                                      : 'move',
                              nx: nextNx,
                              ny: nextNy,
                              deltaX: delta.dx,
                              deltaY: delta.dy,
                            );
                          } else if (allowDirectRemoteDrag) {
                            final norm = sceneToNormalized(
                              details.localFocalPoint,
                            );
                            _sendRemotePointer(
                              type: 'drag',
                              nx: norm.dx,
                              ny: norm.dy,
                              deltaX: delta.dx,
                              deltaY: delta.dy,
                            );
                          }
                        },
                        onScaleEnd: (details) {
                          if (_isDirectDragging || _isTapHoldDragging) {
                            _isDirectDragging = false;
                            _isTapHoldDragging = false;
                            _sendRemotePointer(
                              type: 'up',
                              nx: _virtualCursorNx,
                              ny: _virtualCursorNy,
                            );
                          }
                        },
                        child: InteractiveViewer(
                          transformationController: _zoomController,
                          minScale: 1.0,
                          maxScale: 6.0,
                          panEnabled: !isTrackpad && !allowDirectRemoteDrag,
                          scaleEnabled: !isTrackpad && !allowDirectRemoteDrag,
                          child: desktopCanvas,
                        ),
                      ),
                    ),
                  ),

                  // Top-left status, FPS/RTT telemetry & zoom badge
                  Positioned(
                    left: 8,
                    top: 8,
                    child: IgnorePointer(
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 9,
                          vertical: 4,
                        ),
                        decoration: BoxDecoration(
                          color: Colors.black.withValues(alpha: 0.68),
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(
                            color: Colors.white.withValues(alpha: 0.18),
                          ),
                        ),
                        child: ValueListenableBuilder<({int fps, int rttMs})>(
                          valueListenable: _streamStatsNotifier,
                          builder: (ctx, stats, _) {
                            final fpsPart =
                                stats.fps > 0 ? ' · ${stats.fps} FPS' : '';
                            final rttPart =
                                stats.rttMs > 0 ? ' · ${stats.rttMs}ms' : '';
                            final routeTag =
                                _activeStreamRouteLabel.isNotEmpty
                                    ? _activeStreamRouteLabel
                                    : peer.connectionModeLabel;
                            final dispTag =
                                _activeRemoteMode == 'desktop'
                                    ? (_selectedDisplayIndex < 0
                                        ? (_remoteDisplayCount > 1
                                            ? '全部$_remoteDisplayCount屏全景'
                                            : '全系统桌面')
                                        : '屏幕 ${_selectedDisplayIndex + 1}/$_remoteDisplayCount')
                                    : '应用窗口';
                            return Text(
                              '${peer.deviceName} [$routeTag] · $dispTag (${_remoteScreenWidth}x$_remoteScreenHeight)$fpsPart$rttPart · ${_currentZoomScale.toStringAsFixed(1)}x · ${isTrackpad ? "触控板鼠标" : "直连键鼠"}',
                              style: const TextStyle(
                                fontSize: 10.5,
                                color: Colors.white,
                                fontWeight: FontWeight.w700,
                              ),
                            );
                          },
                        ),
                      ),
                    ),
                  ),

                  // Floating Multi-Monitor Quick Switcher Pill at bottom-left when remote host has 2+ displays (RustDesk style)
                  if (_activeRemoteMode == 'desktop' && _remoteDisplayCount > 1)
                    Positioned(
                      left: 8,
                      bottom: 8,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 4,
                        ),
                        decoration: BoxDecoration(
                          color: Colors.black.withValues(alpha: 0.75),
                          borderRadius: BorderRadius.circular(18),
                          border: Border.all(
                            color: Colors.white.withValues(alpha: 0.22),
                          ),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            for (
                              int di = -1;
                              di < min(_remoteDisplayCount, 6);
                              di++
                            )
                              Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 2,
                                ),
                                child: TvInkWell(
                                  key: ValueKey('quick_disp_$di'),
                                  borderRadius: BorderRadius.circular(12),
                                  onTap: () {
                                    if (_selectedDisplayIndex == di) return;
                                    setState(() => _selectedDisplayIndex = di);
                                    _updateStreamParams();
                                  },
                                  child: Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 8,
                                      vertical: 3,
                                    ),
                                    decoration: BoxDecoration(
                                      color:
                                          _selectedDisplayIndex == di
                                              ? VideoPlatformTheme.accent
                                              : Colors.transparent,
                                      borderRadius: BorderRadius.circular(12),
                                    ),
                                    child: Text(
                                      di < 0
                                          ? '全部($_remoteDisplayCount)'
                                          : '屏${di + 1}',
                                      style: TextStyle(
                                        fontSize: 10.5,
                                        fontWeight: FontWeight.w800,
                                        color:
                                            _selectedDisplayIndex == di
                                                ? Colors.black
                                                : Colors.white,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ),
                    ),

                  // Floating Zoom In / Zoom Out / Reset buttons on the right edge
                  Positioned(
                    right: 8,
                    bottom: 8,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 4,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: 0.72),
                        borderRadius: BorderRadius.circular(18),
                        border: Border.all(
                          color: Colors.white.withValues(alpha: 0.22),
                        ),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          IconButton(
                            visualDensity: VisualDensity.compact,
                            constraints: const BoxConstraints(
                              minWidth: 30,
                              minHeight: 30,
                            ),
                            padding: EdgeInsets.zero,
                            tooltip: '缩小画面',
                            onPressed:
                                () => _setDesktopZoom(
                                  (_currentZoomScale - 0.5).clamp(1.0, 6.0),
                                  viewportSize: canvasSize,
                                ),
                            icon: const Icon(
                              Icons.remove_circle_outline_rounded,
                              size: 18,
                              color: Colors.white,
                            ),
                          ),
                          TvInkWell(
                            onTap:
                                () => _setDesktopZoom(
                                  1.0,
                                  viewportSize: canvasSize,
                                ),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                              ),
                              child: Text(
                                '${_currentZoomScale.toStringAsFixed(1)}x',
                                style: TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w800,
                                  color: VideoPlatformTheme.accent,
                                ),
                              ),
                            ),
                          ),
                          IconButton(
                            visualDensity: VisualDensity.compact,
                            constraints: const BoxConstraints(
                              minWidth: 30,
                              minHeight: 30,
                            ),
                            padding: EdgeInsets.zero,
                            tooltip: '放大桌面画面 (最高 6x)',
                            onPressed:
                                () => _setDesktopZoom(
                                  (_currentZoomScale + 0.6).clamp(1.0, 6.0),
                                  viewportSize: canvasSize,
                                ),
                            icon: const Icon(
                              Icons.add_circle_outline_rounded,
                              size: 18,
                              color: Colors.white,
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
      ),
    );
  }

  Widget _buildFullscreenDesktopOverlay() {
    final peer = selectedPeer;
    return Scaffold(
      backgroundColor: Colors.black,
      body: SafeArea(
        top: false,
        bottom: false,
        child: Column(
          children: [
            Expanded(
              child: Stack(
                fit: StackFit.expand,
                children: [
                  if (peer != null) _buildInteractiveDesktopViewport(peer),
                  // Floating top-right Windows-RDP control pill in Fullscreen mode
                  Positioned(
                    right: 12,
                    top: 12,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 4,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: 0.75),
                        borderRadius: BorderRadius.circular(20),
                        border: Border.all(
                          color: Colors.white.withValues(alpha: 0.25),
                        ),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          TvInkWell(
                            onTap: () {
                              setState(() {
                                _touchInputMode =
                                    _touchInputMode == 'trackpad'
                                        ? 'direct'
                                        : 'trackpad';
                              });
                            },
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 4,
                              ),
                              child: Text(
                                _touchInputMode == 'trackpad'
                                    ? '🖱️ 触控板指针'
                                    : '👆 触屏直点',
                                style: TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w800,
                                  color: VideoPlatformTheme.accent,
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 4),
                          TvInkWell(
                            onTap:
                                () => _setDesktopZoom(
                                  _currentZoomScale < 2.0 ? 2.2 : 1.0,
                                ),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 4,
                              ),
                              child: Text(
                                _currentZoomScale < 2.0
                                    ? '🔍 放大 2.2x'
                                    : '🔍 还原 1x',
                                style: const TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w700,
                                  color: Colors.white,
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 4),
                          TvInkWell(
                            onTap: _exitFullscreenDesktop,
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 4,
                              ),
                              decoration: BoxDecoration(
                                color: const Color(0xFFEF4444),
                                borderRadius: BorderRadius.circular(14),
                              ),
                              child: const Text(
                                '退出全屏',
                                style: TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w800,
                                  color: Colors.white,
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
            if (peer != null) _buildBottomRdpControlDock(peer),
          ],
        ),
      ),
    );
  }

  // ===========================================================================
  // Tab 1: Remote Control Pad & Media Casting (`远程控制`)
  // ===========================================================================

  Widget _buildRemoteControlPadPane() {
    final peer = selectedPeer;
    if (peer == null) {
      return _buildNoPeerSelectedPlaceholder(
        title: '选择一台客户端进行远程遥控与投屏',
        subtitle:
            '可远程切换对方客户端的导航标签页、模拟遥控器方向键/确定/返回、同步双方剪贴板，或将当前视频/直播流一键推送到对方客户端播放。',
      );
    }

    final currentMini = widget.appState.miniPlayerSession;

    return SingleChildScrollView(
      controller: _remoteControlScrollController,
      padding: const EdgeInsets.all(16),
      child: SizedBox(
        width: double.infinity,
        child: Wrap(
          spacing: 16,
          runSpacing: 16,
          children: [
            // 1. Virtual D-Pad Remote Controller Card
            ConstrainedBox(
              constraints: const BoxConstraints(minWidth: 300, maxWidth: 420),
              child: Container(
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: VideoPlatformTheme.bgElevated,
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(color: VideoPlatformTheme.borderSubtle),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    Row(
                      children: [
                        Icon(
                          Icons.gamepad_rounded,
                          color: VideoPlatformTheme.accent,
                          size: 19,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            '全设备虚拟遥控器 (${peer.deviceName})',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 14.5,
                              fontWeight: FontWeight.w800,
                              color: VideoPlatformTheme.textPrimary,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 16),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                      children: [
                        _buildRemotePadButton(
                          icon: Icons.arrow_back_rounded,
                          label: '返回/Esc',
                          onTap: () => _sendRemoteKey('back'),
                        ),
                        _buildRemotePadButton(
                          icon: Icons.desktop_windows_rounded,
                          label: '显示桌面',
                          onTap: () => _sendRemoteKey('show_desktop'),
                        ),
                        _buildRemotePadButton(
                          icon: Icons.grid_view_rounded,
                          label: '切换窗口',
                          onTap: () => _sendRemoteKey('alt+tab'),
                        ),
                        _buildRemotePadButton(
                          icon: Icons.play_arrow_rounded,
                          label: '播放/暂停',
                          onTap: () => _sendRemoteKey('space'),
                        ),
                      ],
                    ),
                    const SizedBox(height: 18),
                    SizedBox(
                      width: 210,
                      height: 210,
                      child: Stack(
                        alignment: Alignment.center,
                        children: [
                          Positioned(
                            top: 0,
                            child: _buildDpadDirButton(
                              Icons.keyboard_arrow_up_rounded,
                              () => _sendRemoteKey('up'),
                            ),
                          ),
                          Positioned(
                            bottom: 0,
                            child: _buildDpadDirButton(
                              Icons.keyboard_arrow_down_rounded,
                              () => _sendRemoteKey('down'),
                            ),
                          ),
                          Positioned(
                            left: 0,
                            child: _buildDpadDirButton(
                              Icons.keyboard_arrow_left_rounded,
                              () => _sendRemoteKey('left'),
                            ),
                          ),
                          Positioned(
                            right: 0,
                            child: _buildDpadDirButton(
                              Icons.keyboard_arrow_right_rounded,
                              () => _sendRemoteKey('right'),
                            ),
                          ),
                          TvInkWell(
                            borderRadius: BorderRadius.circular(40),
                            onTap: () => _sendRemoteKey('enter'),
                            child: Container(
                              width: 74,
                              height: 74,
                              decoration: BoxDecoration(
                                color: VideoPlatformTheme.accent,
                                shape: BoxShape.circle,
                                boxShadow: [
                                  BoxShadow(
                                    color: VideoPlatformTheme.accent.withValues(
                                      alpha: 0.4,
                                    ),
                                    blurRadius: 14,
                                  ),
                                ],
                              ),
                              alignment: Alignment.center,
                              child: const Text(
                                'OK',
                                style: TextStyle(
                                  fontSize: 17,
                                  fontWeight: FontWeight.w900,
                                  color: Colors.black,
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 14),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                      children: [
                        _buildRemotePadButton(
                          icon: Icons.replay_10_rounded,
                          label: '快退',
                          onTap:
                              () => _mesh.sendRemoteControlCommand(peer, {
                                'action': 'media_command',
                                'cmd': 'seek_backward',
                              }),
                        ),
                        _buildRemotePadButton(
                          icon: Icons.forward_10_rounded,
                          label: '快进',
                          onTap:
                              () => _mesh.sendRemoteControlCommand(peer, {
                                'action': 'media_command',
                                'cmd': 'seek_forward',
                              }),
                        ),
                        _buildRemotePadButton(
                          icon: Icons.stop_rounded,
                          label: '关闭播放',
                          onTap:
                              () => _mesh.sendRemoteControlCommand(peer, {
                                'action': 'media_command',
                                'cmd': 'stop',
                              }),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),

            // 2. Remote Page Navigation & Media Push / Clipboard Sync Card
            ConstrainedBox(
              constraints: const BoxConstraints(minWidth: 320, maxWidth: 540),
              child: Column(
                children: [
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(16),
                    decoration: BoxDecoration(
                      color: VideoPlatformTheme.bgElevated,
                      borderRadius: BorderRadius.circular(16),
                      border: Border.all(
                        color: VideoPlatformTheme.borderSubtle,
                      ),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Icon(
                              Icons.tab_rounded,
                              color: VideoPlatformTheme.accent,
                              size: 18,
                            ),
                            const SizedBox(width: 8),
                            Text(
                              '远程切换对方客户端页面',
                              style: TextStyle(
                                fontSize: 14.5,
                                fontWeight: FontWeight.w800,
                                color: VideoPlatformTheme.textPrimary,
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 12),
                        Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: [
                            for (final entry in const [
                              (idx: 0, label: '影视片库', icon: Icons.home_filled),
                              (
                                idx: 1,
                                label: '电视直播',
                                icon: Icons.live_tv_rounded,
                              ),
                              (
                                idx: 3,
                                label: '视频资料库',
                                icon: Icons.folder_copy_outlined,
                              ),
                              (
                                idx: 5,
                                label: 'Telegram',
                                icon: Icons.send_rounded,
                              ),
                              (
                                idx: 9,
                                label: '流光音乐',
                                icon: Icons.album_rounded,
                              ),
                              (
                                idx: 2,
                                label: '下载工作台',
                                icon: Icons.downloading_rounded,
                              ),
                              (
                                idx: 4,
                                label: '历史与收藏',
                                icon: Icons.bookmarks_outlined,
                              ),
                              (
                                idx: 6,
                                label: '代理服务器',
                                icon: Icons.bolt_rounded,
                              ),
                              (
                                idx: 8,
                                label: '偏好设置',
                                icon: Icons.settings_outlined,
                              ),
                            ])
                              ActionChip(
                                avatar: Icon(
                                  entry.icon,
                                  size: 15,
                                  color: VideoPlatformTheme.accent,
                                ),
                                label: Text(
                                  entry.label,
                                  style: const TextStyle(fontSize: 12),
                                ),
                                onPressed: () async {
                                  await _mesh.sendRemoteControlCommand(peer, {
                                    'action': 'switch_tab',
                                    'tabIndex': entry.idx,
                                  });
                                  if (!mounted) return;
                                  ScaffoldMessenger.of(context).showSnackBar(
                                    SnackBar(
                                      duration: const Duration(seconds: 2),
                                      content: Text(
                                        '已将「${peer.deviceName}」切换到「${entry.label}」',
                                      ),
                                    ),
                                  );
                                },
                              ),
                          ],
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 16),

                  // One-Click Video / Stream Push (Cast to Peer)
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(16),
                    decoration: BoxDecoration(
                      color: VideoPlatformTheme.bgElevated,
                      borderRadius: BorderRadius.circular(16),
                      border: Border.all(
                        color: VideoPlatformTheme.borderSubtle,
                      ),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Icon(
                              Icons.cast_connected_rounded,
                              color: VideoPlatformTheme.accent,
                              size: 18,
                            ),
                            const SizedBox(width: 8),
                            Text(
                              '一键投屏 / 推送视频到对方客户端播放',
                              style: TextStyle(
                                fontSize: 14.5,
                                fontWeight: FontWeight.w800,
                                color: VideoPlatformTheme.textPrimary,
                              ),
                            ),
                          ],
                        ),
                        if (currentMini != null) ...[
                          const SizedBox(height: 10),
                          Container(
                            padding: const EdgeInsets.all(10),
                            decoration: BoxDecoration(
                              color: VideoPlatformTheme.bgCard,
                              borderRadius: BorderRadius.circular(10),
                              border: Border.all(
                                color: VideoPlatformTheme.accent.withValues(
                                  alpha: 0.4,
                                ),
                              ),
                            ),
                            child: Row(
                              children: [
                                Icon(
                                  Icons.play_circle_fill_rounded,
                                  color: VideoPlatformTheme.accent,
                                ),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: Text(
                                    '本机当前播放：${currentMini.title}',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      fontSize: 12.5,
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                ),
                                FilledButton.icon(
                                  onPressed: () async {
                                    await _mesh.sendRemoteControlCommand(peer, {
                                      'action': 'cast_media',
                                      'url': currentMini.streamUrl,
                                      'title': currentMini.title,
                                      'headers': currentMini.headers,
                                      'positionSec':
                                          currentMini.initialPositionSeconds,
                                    });
                                    if (!mounted) return;
                                    ScaffoldMessenger.of(context).showSnackBar(
                                      SnackBar(
                                        content: Text(
                                          '已推送「${currentMini.title}」到「${peer.deviceName}」播放',
                                        ),
                                      ),
                                    );
                                  },
                                  icon: const Icon(
                                    Icons.cast_rounded,
                                    size: 15,
                                  ),
                                  label: const Text('推送播放'),
                                ),
                              ],
                            ),
                          ),
                        ],
                        const SizedBox(height: 12),
                        TextField(
                          controller: _castTitleController,
                          style: const TextStyle(fontSize: 13),
                          decoration: const InputDecoration(
                            labelText: '视频标题（选填）',
                            hintText: '例如：电影 / 直播频道名称',
                          ),
                        ),
                        const SizedBox(height: 8),
                        Row(
                          children: [
                            Expanded(
                              child: TextField(
                                controller: _castUrlController,
                                style: const TextStyle(fontSize: 13),
                                decoration: const InputDecoration(
                                  labelText: '视频流地址 (M3U8 / MP4 / HTTP 直链)',
                                  hintText: 'https://.../index.m3u8',
                                ),
                              ),
                            ),
                            const SizedBox(width: 8),
                            FilledButton.icon(
                              onPressed: () async {
                                final url = _castUrlController.text.trim();
                                if (url.isEmpty) return;
                                final title =
                                    _castTitleController.text.trim().isNotEmpty
                                        ? _castTitleController.text.trim()
                                        : '远程投屏视频';
                                await _mesh.sendRemoteControlCommand(peer, {
                                  'action': 'cast_media',
                                  'url': url,
                                  'title': title,
                                });
                                if (!mounted) return;
                                ScaffoldMessenger.of(context).showSnackBar(
                                  SnackBar(
                                    content: Text(
                                      '已推送视频链接到「${peer.deviceName}」开始播放',
                                    ),
                                  ),
                                );
                              },
                              icon: const Icon(
                                Icons.send_to_mobile_rounded,
                                size: 16,
                              ),
                              label: const Text('投屏播放'),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 16),

                  // Remote Clipboard Sync
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(16),
                    decoration: BoxDecoration(
                      color: VideoPlatformTheme.bgElevated,
                      borderRadius: BorderRadius.circular(16),
                      border: Border.all(
                        color: VideoPlatformTheme.borderSubtle,
                      ),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Icon(
                              Icons.content_paste_go_rounded,
                              color: VideoPlatformTheme.accent,
                              size: 18,
                            ),
                            const SizedBox(width: 8),
                            Text(
                              '跨客户端剪贴板同步',
                              style: TextStyle(
                                fontSize: 14.5,
                                fontWeight: FontWeight.w800,
                                color: VideoPlatformTheme.textPrimary,
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 12),
                        Wrap(
                          spacing: 10,
                          runSpacing: 8,
                          children: [
                            FilledButton.tonalIcon(
                              onPressed: () async {
                                final data = await Clipboard.getData(
                                  Clipboard.kTextPlain,
                                );
                                final text = data?.text ?? '';
                                if (text.isEmpty) {
                                  if (!mounted) return;
                                  ScaffoldMessenger.of(context).showSnackBar(
                                    const SnackBar(content: Text('本机剪贴板为空')),
                                  );
                                  return;
                                }
                                await _mesh.sendRemoteControlCommand(peer, {
                                  'action': 'set_clipboard',
                                  'text': text,
                                });
                                if (!mounted) return;
                                ScaffoldMessenger.of(context).showSnackBar(
                                  SnackBar(
                                    content: Text(
                                      '已将本机剪贴板发送到「${peer.deviceName}」',
                                    ),
                                  ),
                                );
                              },
                              icon: const Icon(Icons.upload_rounded, size: 16),
                              label: const Text('发送本机剪贴板到对方'),
                            ),
                            OutlinedButton.icon(
                              onPressed: () async {
                                final remoteText = await _mesh
                                    .fetchRemoteClipboardText(peer);
                                if (!mounted) return;
                                if (remoteText == null || remoteText.isEmpty) {
                                  ScaffoldMessenger.of(context).showSnackBar(
                                    const SnackBar(
                                      content: Text('对方剪贴板为空或未开启权限'),
                                    ),
                                  );
                                  return;
                                }
                                await Clipboard.setData(
                                  ClipboardData(text: remoteText),
                                );
                                if (!mounted) return;
                                ScaffoldMessenger.of(context).showSnackBar(
                                  SnackBar(
                                    content: Text(
                                      '已读取「${peer.deviceName}」的剪贴板并复制到本机：${remoteText.length > 40 ? '${remoteText.substring(0, 40)}...' : remoteText}',
                                    ),
                                  ),
                                );
                              },
                              icon: const Icon(
                                Icons.download_rounded,
                                size: 16,
                              ),
                              label: const Text('读取对方剪贴板到本机'),
                            ),
                          ],
                        ),
                      ],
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

  Widget _buildRemotePadButton({
    required IconData icon,
    required String label,
    required VoidCallback onTap,
  }) {
    return TvInkWell(
      borderRadius: BorderRadius.circular(12),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: VideoPlatformTheme.bgCard,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: VideoPlatformTheme.borderSubtle),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 20, color: VideoPlatformTheme.textPrimary),
            const SizedBox(height: 4),
            Text(
              label,
              style: TextStyle(
                fontSize: 11,
                color: VideoPlatformTheme.textSecondary,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildDpadDirButton(IconData icon, VoidCallback onTap) {
    return TvInkWell(
      borderRadius: BorderRadius.circular(28),
      onTap: onTap,
      child: Container(
        width: 56,
        height: 56,
        decoration: BoxDecoration(
          color: VideoPlatformTheme.bgCard,
          shape: BoxShape.circle,
          border: Border.all(color: VideoPlatformTheme.borderStrong),
        ),
        alignment: Alignment.center,
        child: Icon(icon, size: 28, color: VideoPlatformTheme.textPrimary),
      ),
    );
  }

  // ===========================================================================
  // Tab 2: File Transfer & Remote Shared Files (`传输文件`)
  // ===========================================================================

  Widget _buildFileTransferPane() {
    final peer = selectedPeer;
    final transfers = _mesh.transfers;
    final pendingDrops = _mesh.pendingDroppedFiles;
    final hasFinishedRecords = transfers.any((t) => t.status != 'transferring');

    final transferQueueCard = Container(
      key: const ValueKey('peer_file_transfer_queue_card'),
      decoration: BoxDecoration(
        color: VideoPlatformTheme.bgElevated,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: VideoPlatformTheme.borderSubtle),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            child: Row(
              children: [
                Icon(
                  Icons.swap_vert_circle_outlined,
                  size: 18,
                  color: VideoPlatformTheme.accent,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    '文件传输队列 (${transfers.length})',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                ),
                if (hasFinishedRecords)
                  TextButton.icon(
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                    ),
                    onPressed: _mesh.clearFinishedTransfers,
                    icon: const Icon(Icons.cleaning_services_outlined, size: 14),
                    label: const Text('清理记录', style: TextStyle(fontSize: 11.5)),
                  ),
                TextButton.icon(
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                  ),
                  onPressed:
                      () => _openReceiveFolder(forceInMediaLibrary: true),
                  icon: const Icon(Icons.video_library_outlined, size: 14),
                  label: const Text('资料库查看', style: TextStyle(fontSize: 11.5)),
                ),
                TextButton.icon(
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                  ),
                  onPressed: () => _openReceiveFolder(),
                  icon: const Icon(Icons.folder_open_rounded, size: 15),
                  label: const Text(
                    '打开接收文件夹',
                    style: TextStyle(fontSize: 11.5),
                  ),
                ),
              ],
            ),
          ),
          const Divider(height: 1),
          Expanded(
            child:
                transfers.isEmpty
                    ? Center(
                      child: Padding(
                        padding: const EdgeInsets.all(12),
                        child: Text(
                          '暂无文件传输记录\n支持在应用任意界面直接拖入文件，或点击上方「选择文件发送」互传视频与文件',
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontSize: 12.5,
                            color: VideoPlatformTheme.textMuted,
                          ),
                        ),
                      ),
                    )
                    : ListView.separated(
                      controller: _transfersScrollController,
                      padding: const EdgeInsets.all(10),
                      itemCount: transfers.length,
                      separatorBuilder: (_, __) => const SizedBox(height: 8),
                      itemBuilder: (_, idx) {
                        final t = transfers[idx];
                        final pct = (t.progress * 100).toStringAsFixed(1);
                        final lowerSaved = t.savedPath.toLowerCase();
                        final isPlayableMedia =
                            lowerSaved.endsWith('.mp4') ||
                            lowerSaved.endsWith('.mkv') ||
                            lowerSaved.endsWith('.mov') ||
                            lowerSaved.endsWith('.webm') ||
                            lowerSaved.endsWith('.m4v') ||
                            lowerSaved.endsWith('.mp3') ||
                            lowerSaved.endsWith('.flac') ||
                            lowerSaved.endsWith('.m4a') ||
                            lowerSaved.endsWith('.wav');
                        final Color statusColor = switch (t.status) {
                          'completed' => const Color(0xFF22C55E),
                          'failed' => const Color(0xFFEF4444),
                          'cancelled' => const Color(0xFFF59E0B),
                          _ => VideoPlatformTheme.accent,
                        };
                        final String statusLabel = switch (t.status) {
                          'transferring' =>
                            '$pct% · ${_formatBytes(t.speedBytesPerSec.round())}/s',
                          'completed' => '已完成',
                          'cancelled' => '已取消',
                          _ => '失败',
                        };
                        return Container(
                          key: ValueKey('transfer_item_${t.id}'),
                          padding: const EdgeInsets.all(11),
                          decoration: BoxDecoration(
                            color: VideoPlatformTheme.bgCard,
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(
                              color:
                                  t.status == 'failed'
                                      ? const Color(
                                        0xFFEF4444,
                                      ).withValues(alpha: 0.35)
                                      : VideoPlatformTheme.borderSubtle,
                            ),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  Icon(
                                    t.isUpload
                                        ? Icons.arrow_upward_rounded
                                        : Icons.arrow_downward_rounded,
                                    size: 16,
                                    color: statusColor,
                                  ),
                                  const SizedBox(width: 6),
                                  Expanded(
                                    child: Text(
                                      '[${t.isUpload ? '发送' : '接收'}] ${t.fileName}',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        fontSize: 13,
                                        fontWeight: FontWeight.w700,
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 6),
                                  Text(
                                    statusLabel,
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      fontWeight: FontWeight.w700,
                                      fontFeatures: const [
                                        FontFeature.tabularFigures(),
                                      ],
                                      color: statusColor,
                                    ),
                                  ),
                                  if (t.status == 'transferring') ...[
                                    const SizedBox(width: 6),
                                    TextButton.icon(
                                      key: ValueKey(
                                        'cancel_transfer_btn_${t.id}',
                                      ),
                                      style: TextButton.styleFrom(
                                        visualDensity: VisualDensity.compact,
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 8,
                                          vertical: 4,
                                        ),
                                        foregroundColor: const Color(
                                          0xFFEF4444,
                                        ),
                                      ),
                                      onPressed: () {
                                        _mesh.cancelTransfer(t.id);
                                      },
                                      icon: const Icon(
                                        Icons.cancel_outlined,
                                        size: 14,
                                      ),
                                      label: Text(
                                        t.isUpload ? '取消发送' : '取消',
                                        style: const TextStyle(
                                          fontSize: 11.5,
                                          fontWeight: FontWeight.w700,
                                        ),
                                      ),
                                    ),
                                  ] else ...[
                                    if (t.canResend) ...[
                                      const SizedBox(width: 6),
                                      TextButton.icon(
                                        key: ValueKey(
                                          'resend_transfer_btn_${t.id}',
                                        ),
                                        style: TextButton.styleFrom(
                                          visualDensity: VisualDensity.compact,
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 8,
                                            vertical: 4,
                                          ),
                                          foregroundColor:
                                              VideoPlatformTheme.accent,
                                        ),
                                        onPressed:
                                            () => _handleResendTransferTask(t),
                                        icon: const Icon(
                                          Icons.replay_rounded,
                                          size: 14,
                                        ),
                                        label: const Text(
                                          '重新发送',
                                          style: TextStyle(
                                            fontSize: 11.5,
                                            fontWeight: FontWeight.w700,
                                          ),
                                        ),
                                      ),
                                    ],
                                    IconButton(
                                      key: ValueKey(
                                        'remove_transfer_btn_${t.id}',
                                      ),
                                      visualDensity: VisualDensity.compact,
                                      constraints: const BoxConstraints(
                                        minWidth: 26,
                                        minHeight: 26,
                                      ),
                                      padding: EdgeInsets.zero,
                                      tooltip: '移除此条记录',
                                      onPressed: () {
                                        _mesh.removeTransferTask(t.id);
                                      },
                                      icon: Icon(
                                        Icons.close_rounded,
                                        size: 15,
                                        color: VideoPlatformTheme.textMuted,
                                      ),
                                    ),
                                  ],
                                ],
                              ),
                              const SizedBox(height: 6),
                              LinearProgressIndicator(
                                value: t.progress,
                                minHeight: 5,
                                borderRadius: BorderRadius.circular(4),
                                backgroundColor: VideoPlatformTheme.borderSubtle
                                    .withValues(alpha: 0.45),
                                valueColor: AlwaysStoppedAnimation<Color>(
                                  statusColor,
                                ),
                              ),
                              const SizedBox(height: 6),
                              Wrap(
                                spacing: 4,
                                runSpacing: 2,
                                crossAxisAlignment: WrapCrossAlignment.center,
                                children: [
                                  Text(
                                    '${t.isUpload ? '目标' : '来源'}：${t.peerName} · ${_formatBytes(t.transferredBytes)} / ${_formatBytes(t.totalBytes)}',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 11,
                                      fontFeatures: const [
                                        FontFeature.tabularFigures(),
                                      ],
                                      color: VideoPlatformTheme.textSecondary,
                                    ),
                                  ),
                                  if (t.status == 'completed' &&
                                      t.savedPath.isNotEmpty) ...[
                                    if (isPlayableMedia)
                                      TextButton.icon(
                                        style: TextButton.styleFrom(
                                          visualDensity: VisualDensity.compact,
                                        ),
                                        onPressed: () {
                                          widget.appState.startMiniPlayer(
                                            MiniPlayerSession(
                                              title: t.fileName,
                                              subtitle: '设备互联本地文件',
                                              streamUrl: t.savedPath,
                                            ),
                                          );
                                        },
                                        icon: Icon(
                                          Icons.play_circle_outline_rounded,
                                          size: 14,
                                          color: VideoPlatformTheme.accent,
                                        ),
                                        label: const Text(
                                          '立即播放',
                                          style: TextStyle(fontSize: 11),
                                        ),
                                      ),
                                    TextButton.icon(
                                      style: TextButton.styleFrom(
                                        visualDensity: VisualDensity.compact,
                                      ),
                                      onPressed: () {
                                        NativeUtilsChannelHub.openLocalFile(
                                          t.savedPath,
                                          showAppChooser: false,
                                        );
                                      },
                                      icon: const Icon(
                                        Icons.open_in_new_rounded,
                                        size: 14,
                                      ),
                                      label: const Text(
                                        '打开文件',
                                        style: TextStyle(fontSize: 11),
                                      ),
                                    ),
                                    TextButton.icon(
                                      style: TextButton.styleFrom(
                                        visualDensity: VisualDensity.compact,
                                      ),
                                      onPressed: () {
                                        NativeUtilsChannelHub.openLocalFile(
                                          t.savedPath,
                                          showAppChooser: true,
                                        );
                                      },
                                      icon: const Icon(
                                        Icons.apps_rounded,
                                        size: 14,
                                      ),
                                      label: const Text(
                                        '关联软件打开',
                                        style: TextStyle(fontSize: 11),
                                      ),
                                    ),
                                    TextButton.icon(
                                      style: TextButton.styleFrom(
                                        visualDensity: VisualDensity.compact,
                                      ),
                                      onPressed: () {
                                        _revealOrOpenSavedFile(t.savedPath);
                                      },
                                      icon: const Icon(
                                        Icons.folder_open_rounded,
                                        size: 14,
                                      ),
                                      label: Text(
                                        (!kIsWeb && Platform.isMacOS)
                                            ? '在访达中显示'
                                            : ((!kIsWeb &&
                                                    (Platform.isIOS ||
                                                        Platform.isAndroid))
                                                ? '在资料库打开'
                                                : '打开所在位置'),
                                        style: const TextStyle(fontSize: 11),
                                      ),
                                    ),
                                    Builder(
                                      builder: (_) {
                                        final k115 =
                                            'tx_${t.id}_${t.savedPath}';
                                        final isPending115 = _pending115Keys
                                            .contains(k115);
                                        final isDone115 = _completed115Keys
                                            .contains(k115);
                                        final isFailed115 = _failed115Keys
                                            .contains(k115);
                                        final c115 =
                                            isDone115
                                                ? const Color(0xFF22C55E)
                                                : (isFailed115
                                                    ? const Color(0xFFEF4444)
                                                    : null);
                                        return TextButton.icon(
                                          style: TextButton.styleFrom(
                                            visualDensity:
                                                VisualDensity.compact,
                                          ),
                                          onPressed:
                                              isPending115
                                                  ? null
                                                  : () async {
                                                    setState(() {
                                                      _pending115Keys.add(k115);
                                                      _failed115Keys.remove(
                                                        k115,
                                                      );
                                                    });
                                                    final res =
                                                        await trigger115CloudDownload(
                                                          context: context,
                                                          api:
                                                              widget
                                                                  .appState
                                                                  .api,
                                                          downloadUrl: '',
                                                          fileName: t.fileName,
                                                          localFilePath:
                                                              t.savedPath,
                                                        );
                                                    if (!mounted) {
                                                      return;
                                                    }
                                                    setState(() {
                                                      _pending115Keys.remove(
                                                        k115,
                                                      );
                                                      if (res.ok) {
                                                        _completed115Keys.add(
                                                          k115,
                                                        );
                                                      } else {
                                                        _failed115Keys.add(
                                                          k115,
                                                        );
                                                      }
                                                    });
                                                  },
                                          icon:
                                              isPending115
                                                  ? const SizedBox(
                                                    width: 12,
                                                    height: 12,
                                                    child:
                                                        CircularProgressIndicator(
                                                          strokeWidth: 1.8,
                                                        ),
                                                  )
                                                  : Icon(
                                                    isDone115
                                                        ? Icons
                                                            .check_circle_rounded
                                                        : (isFailed115
                                                            ? Icons
                                                                .error_outline_rounded
                                                            : Icons
                                                                .cloud_upload_rounded),
                                                    size: 14,
                                                    color: c115,
                                                  ),
                                          label: Text(
                                            isPending115
                                                ? '115上传中...'
                                                : (isDone115
                                                    ? '已存115 ✓'
                                                    : (isFailed115
                                                        ? '115失败·重试'
                                                        : '115云下载')),
                                            style: TextStyle(
                                              fontSize: 11,
                                              color: c115,
                                            ),
                                          ),
                                        );
                                      },
                                    ),
                                  ],
                                ],
                              ),
                              if (t.status == 'failed' &&
                                  (t.error ?? '').trim().isNotEmpty) ...[
                                const SizedBox(height: 4),
                                Text(
                                  '原因：${t.error!.trim()}',
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    fontSize: 11,
                                    color: Color(0xFFEF4444),
                                  ),
                                ),
                              ],
                            ],
                          ),
                        );
                      },
                    ),
          ),
        ],
      ),
    );

    final remoteSharedLibraryCard = Container(
      decoration: BoxDecoration(
        color: VideoPlatformTheme.bgElevated,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: VideoPlatformTheme.borderSubtle),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            child: Row(
              children: [
                Icon(
                  Icons.cloud_download_outlined,
                  size: 18,
                  color: VideoPlatformTheme.accent,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    peer != null
                        ? '「${peer.deviceName}」共享文件 (${_remoteFiles.length})'
                        : '远端共享文件库',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                ),
                FilterChip(
                  visualDensity: VisualDensity.compact,
                  showCheckmark: false,
                  selected: _mesh.shareLocalMediaLibrary,
                  tooltip: '开启后，对方客户端浏览本机远端库时可直接访问并下载本机视频资料库文件',
                  label: const Text('共享本机资料库', style: TextStyle(fontSize: 11)),
                  onSelected: (v) async {
                    await _mesh.setShareLocalMediaLibrary(v);
                    if (mounted) setState(() {});
                  },
                ),
                const SizedBox(width: 4),
                IconButton(
                  visualDensity: VisualDensity.compact,
                  tooltip: '刷新远端共享文件',
                  onPressed: peer == null ? null : _refreshRemoteSharedFiles,
                  icon: const Icon(Icons.refresh_rounded, size: 17),
                ),
              ],
            ),
          ),
          const Divider(height: 1),
          Expanded(
            child:
                _loadingRemoteFiles
                    ? const Center(child: CircularProgressIndicator())
                    : (_remoteFiles.isEmpty
                        ? Center(
                          child: Padding(
                            padding: const EdgeInsets.all(12),
                            child: Text(
                              peer == null
                                  ? '请先选择一台客户端'
                                  : '对方接收目录与共享资料库暂无文件\n（可在对方设备开启「共享本机资料库」或发送文件）',
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                fontSize: 12.5,
                                color: VideoPlatformTheme.textMuted,
                              ),
                            ),
                          ),
                        )
                        : ListView.separated(
                          controller: _remoteFilesScrollController,
                          padding: const EdgeInsets.all(10),
                          itemCount: _remoteFiles.length,
                          separatorBuilder:
                              (_, __) => const SizedBox(height: 6),
                          itemBuilder: (_, idx) {
                            final item = _remoteFiles[idx];
                            return Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 8,
                              ),
                              decoration: BoxDecoration(
                                color: VideoPlatformTheme.bgCard,
                                borderRadius: BorderRadius.circular(10),
                                border: Border.all(
                                  color: VideoPlatformTheme.borderSubtle,
                                ),
                              ),
                              child: Row(
                                children: [
                                  Icon(
                                    item.isVideo
                                        ? Icons.movie_creation_outlined
                                        : (item.isAudio
                                            ? Icons.music_note_rounded
                                            : Icons.insert_drive_file_outlined),
                                    size: 18,
                                    color: VideoPlatformTheme.accent,
                                  ),
                                  const SizedBox(width: 8),
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          item.name,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: const TextStyle(
                                            fontSize: 12.5,
                                            fontWeight: FontWeight.w700,
                                          ),
                                        ),
                                        Text(
                                          _formatBytes(item.size),
                                          style: TextStyle(
                                            fontSize: 11,
                                            color: VideoPlatformTheme.textMuted,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                  if ((item.isVideo || item.isAudio) &&
                                      (peer?.isLanReachable ?? false))
                                    IconButton(
                                      visualDensity: VisualDensity.compact,
                                      tooltip: '直接串流播放该远端文件',
                                      onPressed: () {
                                        if (peer == null) return;
                                        final url = _mesh
                                            .buildRemoteFileStreamUrl(
                                              peer,
                                              item,
                                            );
                                        widget.appState.startMiniPlayer(
                                          MiniPlayerSession(
                                            title: item.name,
                                            subtitle: '来自 ${peer.deviceName}',
                                            streamUrl: url,
                                          ),
                                        );
                                      },
                                      icon: Icon(
                                        Icons.play_circle_fill_rounded,
                                        color: VideoPlatformTheme.accent,
                                        size: 20,
                                      ),
                                    ),
                                  IconButton(
                                    visualDensity: VisualDensity.compact,
                                    tooltip: '下载到本机接收位置',
                                    onPressed: () {
                                      if (peer == null) return;
                                      unawaited(
                                        _mesh.downloadFileFromPeer(
                                          peer: peer,
                                          item: item,
                                        ),
                                      );
                                    },
                                    icon: const Icon(
                                      Icons.download_rounded,
                                      size: 18,
                                    ),
                                  ),
                                  IconButton(
                                    visualDensity: VisualDensity.compact,
                                    tooltip: '选择本地视频资料库目录保存',
                                    onPressed:
                                        peer == null
                                            ? null
                                            : () =>
                                                _downloadRemoteSharedFileToChosenLibraryFolder(
                                                  peer,
                                                  item,
                                                ),
                                    icon: const Icon(
                                      Icons.drive_file_move_outline,
                                      size: 18,
                                    ),
                                  ),
                                  Builder(
                                    builder: (_) {
                                      final k115 =
                                          'remote_${peer?.deviceId}_${item.relativePath}';
                                      final isPending115 = _pending115Keys
                                          .contains(k115);
                                      final isDone115 = _completed115Keys
                                          .contains(k115);
                                      final isFailed115 = _failed115Keys
                                          .contains(k115);
                                      return IconButton(
                                        visualDensity: VisualDensity.compact,
                                        tooltip:
                                            isDone115
                                                ? '已存115 ✓'
                                                : (isFailed115
                                                    ? '115云下载失败，点击重试'
                                                    : '115云下载'),
                                        onPressed:
                                            isPending115
                                                ? null
                                                : () async {
                                                  if (peer == null) {
                                                    return;
                                                  }
                                                  final url = _mesh
                                                      .buildRemoteFileStreamUrl(
                                                        peer,
                                                        item,
                                                      );
                                                  setState(() {
                                                    _pending115Keys.add(k115);
                                                    _failed115Keys.remove(k115);
                                                  });
                                                  final res =
                                                      await trigger115CloudDownload(
                                                        context: context,
                                                        api:
                                                            widget.appState.api,
                                                        downloadUrl: url,
                                                        fileName: item.name,
                                                      );
                                                  if (!mounted) {
                                                    return;
                                                  }
                                                  setState(() {
                                                    _pending115Keys.remove(
                                                      k115,
                                                    );
                                                    if (res.ok) {
                                                      _completed115Keys.add(
                                                        k115,
                                                      );
                                                    } else {
                                                      _failed115Keys.add(k115);
                                                    }
                                                  });
                                                },
                                        icon:
                                            isPending115
                                                ? const SizedBox(
                                                  width: 15,
                                                  height: 15,
                                                  child:
                                                      CircularProgressIndicator(
                                                        strokeWidth: 2,
                                                        color: Color(
                                                          0xFF38BDF8,
                                                        ),
                                                      ),
                                                )
                                                : Icon(
                                                  isDone115
                                                      ? Icons
                                                          .check_circle_rounded
                                                      : (isFailed115
                                                          ? Icons
                                                              .error_outline_rounded
                                                          : Icons
                                                              .cloud_download_rounded),
                                                  size: 18,
                                                  color:
                                                      isDone115
                                                          ? const Color(
                                                            0xFF22C55E,
                                                          )
                                                          : (isFailed115
                                                              ? const Color(
                                                                0xFFEF4444,
                                                              )
                                                              : const Color(
                                                                0xFF38BDF8,
                                                              )),
                                                ),
                                      );
                                    },
                                  ),
                                ],
                              ),
                            );
                          },
                        )),
          ),
        ],
      ),
    );

    return Padding(
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (pendingDrops.isNotEmpty) ...[
            Container(
              key: const ValueKey('staged_dropped_files_banner'),
              width: double.infinity,
              margin: const EdgeInsets.only(bottom: 10),
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              decoration: BoxDecoration(
                color: VideoPlatformTheme.accent.withValues(alpha: 0.12),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: VideoPlatformTheme.accent),
              ),
              child: Row(
                children: [
                  Icon(
                    Icons.file_present_rounded,
                    size: 20,
                    color: VideoPlatformTheme.accent,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '已拖入 ${pendingDrops.length} 个待发送文件：${pendingDrops.take(3).map((e) => e.name).join('、')}${pendingDrops.length > 3 ? ' 等' : ''}',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w700,
                        color: VideoPlatformTheme.textPrimary,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  if (_resolveOnlineOrAvailablePeersForDrop().length > 1)
                    FilledButton.icon(
                      key: const ValueKey('open_drop_peer_picker_btn'),
                      style: FilledButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                      ),
                      onPressed: _showDroppedFilesPeerPickerDialog,
                      icon: const Icon(Icons.devices_rounded, size: 15),
                      label: Text(
                        '选择接收设备 (${_resolveOnlineOrAvailablePeersForDrop().length} 台在线)',
                      ),
                    )
                  else if (peer != null)
                    FilledButton.icon(
                      key: const ValueKey('send_staged_dropped_files_btn'),
                      style: FilledButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                      ),
                      onPressed: () => _sendStagedDroppedFilesToPeer(peer),
                      icon: const Icon(Icons.send_rounded, size: 15),
                      label: Text('发送给「${peer.deviceName}」'),
                    )
                  else
                    OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                      ),
                      onPressed: _showAddPeerDialog,
                      icon: const Icon(Icons.add_link_rounded, size: 15),
                      label: const Text('连接设备后发送'),
                    ),
                  const SizedBox(width: 4),
                  IconButton(
                    visualDensity: VisualDensity.compact,
                    tooltip: '清空待发拖拽文件',
                    onPressed: _mesh.clearPendingDroppedFiles,
                    icon: const Icon(Icons.close_rounded, size: 16),
                  ),
                ],
              ),
            ),
          ],
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color:
                  _isDraggingFiles
                      ? VideoPlatformTheme.accent.withValues(alpha: 0.16)
                      : VideoPlatformTheme.bgElevated,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(
                color:
                    _isDraggingFiles
                        ? VideoPlatformTheme.accent
                        : VideoPlatformTheme.borderSubtle,
                width: 1.5,
              ),
            ),
            child: LayoutBuilder(
              builder: (ctx, headerConstraints) {
                final isCompactHeader = headerConstraints.maxWidth < 760;
                final infoColumn = Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      peer != null
                          ? '向「${peer.deviceName}」传文件（${peer.connectionModeLabel}）'
                          : '请先选择目标客户端设备',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w800,
                        color: VideoPlatformTheme.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 3),
                    TvInkWell(
                      borderRadius: BorderRadius.circular(6),
                      onTap: _chooseReceiveDirectoryFromMediaLibrary,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Flexible(
                            child: Text(
                              '本机接收目录：${_localSaveDirPath.isEmpty ? "流光互联接收" : _localSaveDirPath}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 11.5,
                                color: VideoPlatformTheme.textSecondary,
                              ),
                            ),
                          ),
                          const SizedBox(width: 6),
                          Text(
                            '[更改位置]',
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w700,
                              color: VideoPlatformTheme.accent,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                );
                final actionButtons = Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    FilledButton.icon(
                      onPressed:
                          peer == null
                              ? null
                              : () => _pickAndSendFilesToPeer(mediaOnly: false),
                      icon: const Icon(Icons.upload_file_rounded, size: 16),
                      label: const Text('选择文件发送'),
                    ),
                    FilledButton.tonalIcon(
                      onPressed:
                          peer == null
                              ? null
                              : () => _pickFromMediaLibraryAndSendToPeer(
                                mediaOnly: false,
                              ),
                      icon: const Icon(Icons.video_library_rounded, size: 16),
                      label: const Text('从视频资料库选择'),
                    ),
                    FilledButton.tonalIcon(
                      onPressed:
                          peer == null
                              ? null
                              : () => _pickAndSendFilesToPeer(mediaOnly: true),
                      icon: const Icon(Icons.perm_media_rounded, size: 16),
                      label: const Text('发送视频/图片'),
                    ),
                    OutlinedButton.icon(
                      onPressed: _chooseReceiveDirectoryFromMediaLibrary,
                      icon: const Icon(
                        Icons.create_new_folder_outlined,
                        size: 16,
                      ),
                      label: const Text('接收位置设置'),
                    ),
                    OutlinedButton.icon(
                      onPressed: () => _openReceiveFolder(),
                      icon: const Icon(Icons.folder_open_rounded, size: 16),
                      label: const Text('打开接收文件夹'),
                    ),
                  ],
                );
                if (isCompactHeader) {
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      infoColumn,
                      const SizedBox(height: 10),
                      actionButtons,
                    ],
                  );
                }
                return Row(
                  children: [
                    Expanded(child: infoColumn),
                    const SizedBox(width: 12),
                    Flexible(child: actionButtons),
                  ],
                );
              },
            ),
          ),
          const SizedBox(height: 12),
          Expanded(
            child: LayoutBuilder(
              builder: (ctx, bodyConstraints) {
                final isNarrowBody = bodyConstraints.maxWidth < 720;
                if (isNarrowBody) {
                  return Column(
                    children: [
                      Expanded(flex: 5, child: transferQueueCard),
                      const SizedBox(height: 10),
                      Expanded(flex: 5, child: remoteSharedLibraryCard),
                    ],
                  );
                }
                return Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(flex: 5, child: transferQueueCard),
                    const SizedBox(width: 12),
                    Expanded(flex: 5, child: remoteSharedLibraryCard),
                  ],
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  // ===========================================================================
  // Tab 3: Instant Messaging & Chat (`发送消息`)
  // ===========================================================================

  Widget _buildChatMessagingPane() {
    final peer = selectedPeer;
    final allMessages = _mesh.messages;

    return Column(
      children: [
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
          decoration: BoxDecoration(
            color: VideoPlatformTheme.bgElevated,
            border: Border(
              bottom: BorderSide(color: VideoPlatformTheme.borderSubtle),
            ),
          ),
          child: Row(
            children: [
              Icon(
                Icons.chat_bubble_outline_rounded,
                size: 16,
                color: VideoPlatformTheme.accent,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  peer != null
                      ? '当前对话：${peer.deviceName} (${peer.connectionModeLabel}) · 支持发送文字、链接、剪贴板与文件'
                      : '全网广播消息（发送给同局域网及同配对码所有在线客户端）',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w700,
                    color: VideoPlatformTheme.textPrimary,
                  ),
                ),
              ),
              TextButton.icon(
                onPressed:
                    _mesh.messages.isEmpty
                        ? null
                        : () => _mesh.clearChatHistory(),
                icon: const Icon(Icons.delete_sweep_outlined, size: 15),
                label: const Text('清空记录', style: TextStyle(fontSize: 11.5)),
              ),
            ],
          ),
        ),
        Expanded(
          child:
              allMessages.isEmpty
                  ? Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.forum_outlined,
                          size: 46,
                          color: VideoPlatformTheme.textMuted,
                        ),
                        const SizedBox(height: 10),
                        Text(
                          '暂无互联消息',
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w700,
                            color: VideoPlatformTheme.textPrimary,
                          ),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          '在下方输入文字、视频链接或点击发送文件，对方客户端将实时收到弹窗通知。',
                          style: TextStyle(
                            fontSize: 12,
                            color: VideoPlatformTheme.textSecondary,
                          ),
                        ),
                      ],
                    ),
                  )
                  : ListView.builder(
                    controller: _chatScrollController,
                    padding: const EdgeInsets.all(14),
                    itemCount: allMessages.length,
                    itemBuilder: (_, idx) {
                      final msg = allMessages[idx];
                      return _buildChatMessageBubble(msg);
                    },
                  ),
        ),
        Container(
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: VideoPlatformTheme.bgElevated,
            border: Border(
              top: BorderSide(color: VideoPlatformTheme.borderSubtle),
            ),
          ),
          child: Row(
            children: [
              IconButton(
                tooltip: '发送文件附件',
                onPressed:
                    peer == null
                        ? null
                        : () => _pickAndSendFilesToPeer(mediaOnly: false),
                icon: const Icon(Icons.attach_file_rounded, size: 20),
              ),
              IconButton(
                tooltip: '从本地视频资料库选择发送',
                onPressed:
                    peer == null
                        ? null
                        : () => _pickFromMediaLibraryAndSendToPeer(
                          mediaOnly: false,
                        ),
                icon: const Icon(Icons.video_library_outlined, size: 19),
              ),
              IconButton(
                tooltip: '一键发送本机剪贴板内容',
                onPressed: () async {
                  final data = await Clipboard.getData(Clipboard.kTextPlain);
                  final clip = data?.text?.trim() ?? '';
                  if (clip.isEmpty) return;
                  await _mesh.sendChatMessage(
                    targetPeer: peer,
                    text: clip,
                    type: 'clipboard',
                  );
                },
                icon: const Icon(Icons.content_paste_rounded, size: 19),
              ),
              Expanded(
                child: SizedBox(
                  height: 38,
                  child: TextField(
                    controller: _chatInputController,
                    onSubmitted: (_) => _submitChatMessage(peer),
                    style: const TextStyle(fontSize: 13.5),
                    decoration: InputDecoration(
                      hintText:
                          peer != null
                              ? '发送消息给「${peer.deviceName}」...'
                              : '发送跨端广播消息...',
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              FilledButton.icon(
                onPressed: () => _submitChatMessage(peer),
                icon: const Icon(Icons.send_rounded, size: 15),
                label: const Text('发送'),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Future<void> _submitChatMessage(PeerDeviceNode? peer) async {
    final text = _chatInputController.text.trim();
    if (text.isEmpty) return;
    _chatInputController.clear();
    await _mesh.sendChatMessage(targetPeer: peer, text: text);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_chatScrollController.hasClients) {
        _chatScrollController.animateTo(
          _chatScrollController.position.maxScrollExtent,
          duration: const Duration(milliseconds: 180),
          curve: Curves.easeOut,
        );
      }
    });
  }

  Widget _buildChatMessageBubble(PeerChatMessage msg) {
    final isMe = msg.isOutgoing;
    final timeStr =
        '${msg.timestamp.hour.toString().padLeft(2, '0')}:${msg.timestamp.minute.toString().padLeft(2, '0')}:${msg.timestamp.second.toString().padLeft(2, '0')}';
    final hasHttpLink = RegExp(r'https?://\S+').hasMatch(msg.text);

    return Align(
      alignment: isMe ? Alignment.centerRight : Alignment.centerLeft,
      child: Container(
        constraints: const BoxConstraints(maxWidth: 520),
        margin: const EdgeInsets.only(bottom: 10),
        padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 10),
        decoration: BoxDecoration(
          color:
              isMe
                  ? VideoPlatformTheme.accent.withValues(alpha: 0.18)
                  : VideoPlatformTheme.bgCard,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(
            color:
                isMe
                    ? VideoPlatformTheme.accent.withValues(alpha: 0.45)
                    : VideoPlatformTheme.borderSubtle,
          ),
        ),
        child: Column(
          crossAxisAlignment:
              isMe ? CrossAxisAlignment.end : CrossAxisAlignment.start,
          children: [
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  isMe ? '我 (${msg.senderName})' : msg.senderName,
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w800,
                    color: VideoPlatformTheme.accent,
                  ),
                ),
                const SizedBox(width: 8),
                Text(
                  timeStr,
                  style: TextStyle(
                    fontSize: 10.5,
                    color: VideoPlatformTheme.textMuted,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 5),
            SelectableText(
              msg.text,
              style: TextStyle(
                fontSize: 13.5,
                color: VideoPlatformTheme.textPrimary,
                height: 1.4,
              ),
            ),
            const SizedBox(height: 6),
            Wrap(
              spacing: 8,
              runSpacing: 4,
              children: [
                TvInkWell(
                  onTap: () {
                    Clipboard.setData(ClipboardData(text: msg.text));
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(
                        duration: Duration(seconds: 1),
                        content: Text('已复制消息内容'),
                      ),
                    );
                  },
                  child: Text(
                    '复制内容',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: VideoPlatformTheme.accent,
                    ),
                  ),
                ),
                if (hasHttpLink)
                  TvInkWell(
                    onTap: () {
                      final m = RegExp(r'https?://\S+').firstMatch(msg.text);
                      final url = m?.group(0) ?? '';
                      if (url.isNotEmpty) {
                        widget.appState.startMiniPlayer(
                          MiniPlayerSession(
                            title: '互联消息视频',
                            subtitle: '来自 ${msg.senderName}',
                            streamUrl: url,
                          ),
                        );
                      }
                    },
                    child: Text(
                      '▶️ 用播放器打开链接',
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                        color: VideoPlatformTheme.accent,
                      ),
                    ),
                  ),
                if (msg.localFilePath.isNotEmpty && !kIsWeb) ...[
                  TvInkWell(
                    onTap: () {
                      NativeUtilsChannelHub.openLocalFile(
                        msg.localFilePath,
                        showAppChooser: false,
                      );
                    },
                    child: Text(
                      '🚀 打开文件',
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                        color: VideoPlatformTheme.accent,
                      ),
                    ),
                  ),
                  TvInkWell(
                    onTap: () {
                      NativeUtilsChannelHub.openLocalFile(
                        msg.localFilePath,
                        showAppChooser: true,
                      );
                    },
                    child: Text(
                      '🧩 关联软件打开',
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                        color: VideoPlatformTheme.accent,
                      ),
                    ),
                  ),
                  TvInkWell(
                    onTap: () {
                      _revealOrOpenSavedFile(msg.localFilePath);
                    },
                    child: Text(
                      Platform.isMacOS
                          ? '📂 在访达中显示'
                          : ((Platform.isIOS || Platform.isAndroid)
                              ? '📂 在资料库查看'
                              : '📂 打开所在文件夹'),
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                        color: VideoPlatformTheme.accent,
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildNoPeerSelectedPlaceholder({
    required String title,
    required String subtitle,
  }) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(28),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 480),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.devices_rounded,
                size: 52,
                color: VideoPlatformTheme.accent.withValues(alpha: 0.75),
              ),
              const SizedBox(height: 14),
              Text(
                title,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w800,
                  color: VideoPlatformTheme.textPrimary,
                ),
              ),
              const SizedBox(height: 8),
              Text(
                subtitle,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 12.5,
                  color: VideoPlatformTheme.textSecondary,
                  height: 1.5,
                ),
              ),
              const SizedBox(height: 18),
              Wrap(
                spacing: 10,
                runSpacing: 8,
                alignment: WrapAlignment.center,
                children: [
                  FilledButton.icon(
                    onPressed: _showAddPeerDialog,
                    icon: const Icon(Icons.add_link_rounded, size: 16),
                    label: const Text('手动输入设备 IP 连接'),
                  ),
                  OutlinedButton.icon(
                    onPressed: _showWanPairingCodeDialog,
                    icon: const Icon(Icons.public_rounded, size: 16),
                    label: Text('跨网配对码 (${_mesh.pairingCode})'),
                  ),
                  OutlinedButton.icon(
                    onPressed: _mesh.refreshDiscoveryNow,
                    icon: const Icon(Icons.radar_rounded, size: 16),
                    label: const Text('重新扫描'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Draws a Windows Remote Desktop style high-contrast Mouse Pointer Arrow + Target Dot.
class _RdpVirtualCursorPainter extends CustomPainter {
  final bool isDragLocked;

  const _RdpVirtualCursorPainter({required this.isDragLocked});

  @override
  void paint(Canvas canvas, Size size) {
    final arrowPath =
        Path()
          ..moveTo(4, 4)
          ..lineTo(4, 22)
          ..lineTo(9.5, 17.5)
          ..lineTo(13.5, 25)
          ..lineTo(16.5, 23.5)
          ..lineTo(12.5, 16)
          ..lineTo(19, 16)
          ..close();

    final shadowPaint =
        Paint()
          ..color = Colors.black.withValues(alpha: 0.75)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 3.0
          ..strokeJoin = StrokeJoin.round;

    final fillPaint =
        Paint()
          ..color = isDragLocked ? const Color(0xFFF59E0B) : Colors.white
          ..style = PaintingStyle.fill;

    final accentDotPaint =
        Paint()
          ..color =
              isDragLocked ? const Color(0xFFEF4444) : const Color(0xFF38BDF8)
          ..style = PaintingStyle.fill;

    canvas.drawPath(arrowPath, shadowPaint);
    canvas.drawPath(arrowPath, fillPaint);
    canvas.drawCircle(const Offset(4, 4), 3.2, accentDotPaint);
  }

  @override
  bool shouldRepaint(covariant _RdpVirtualCursorPainter oldDelegate) {
    return oldDelegate.isDragLocked != isDragLocked;
  }
}

class _PickedLibraryTransferItem {
  final String key;
  final String name;
  final int size;
  final String? localPath;
  final String? remoteUrl;
  final Map<String, String>? remoteHeaders;

  const _PickedLibraryTransferItem({
    required this.key,
    required this.name,
    required this.size,
    this.localPath,
    this.remoteUrl,
    this.remoteHeaders,
  });
}

/// Mobile & Desktop friendly file picker backed by Local Video Media Library (`本机离线目录` / `流光互联接收` / `流光服务端资料库`).
class _PeerMediaLibraryFilePickerDialog extends StatefulWidget {
  final AppState appState;
  final String peerReceiveDirPath;
  final bool initialMediaOnly;

  const _PeerMediaLibraryFilePickerDialog({
    required this.appState,
    required this.peerReceiveDirPath,
    this.initialMediaOnly = false,
  });

  @override
  State<_PeerMediaLibraryFilePickerDialog> createState() =>
      _PeerMediaLibraryFilePickerDialogState();
}

class _PeerMediaLibraryFilePickerDialogState
    extends State<_PeerMediaLibraryFilePickerDialog> {
  String _sourceTab = 'local_lib'; // 'local_lib', 'peer_receive', 'server_lib'
  String _currentLocalDir = '';
  String _currentServerPath = '';
  String _parentServerPath = '';
  bool _mediaOnly = false;
  bool _loading = false;
  String? _error;
  String _searchQuery = '';
  List<FileEntry> _entries = const [];
  final Map<String, _PickedLibraryTransferItem> _selected = {};
  final TextEditingController _searchCtrl = TextEditingController();

  @override
  void initState() {
    super.initState();
    _mediaOnly = widget.initialMediaOnly;
    _currentLocalDir = RemoteStorageService.defaultLocalDownloadsRoot();
    unawaited(_loadEntries());
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  bool get _canGoUp {
    if (_sourceTab == 'server_lib') {
      return _currentServerPath.isNotEmpty && _currentServerPath != '/';
    }
    if (_currentLocalDir.isEmpty) return false;
    final d = Directory(_currentLocalDir);
    return d.parent.path != d.path;
  }

  void _goUp() {
    if (!_canGoUp) return;
    if (_sourceTab == 'server_lib') {
      _currentServerPath = _parentServerPath;
      unawaited(_loadEntries());
      return;
    }
    _currentLocalDir = Directory(_currentLocalDir).parent.path;
    unawaited(_loadEntries());
  }

  Future<void> _switchSource(String nextSource) async {
    if (_sourceTab == nextSource) return;
    setState(() {
      _sourceTab = nextSource;
      _error = null;
      if (nextSource == 'local_lib') {
        _currentLocalDir = RemoteStorageService.defaultLocalDownloadsRoot();
      } else if (nextSource == 'peer_receive') {
        _currentLocalDir =
            widget.peerReceiveDirPath.isNotEmpty
                ? widget.peerReceiveDirPath
                : RemoteStorageService.defaultLocalDownloadsRoot();
      } else {
        _currentServerPath = '';
        _parentServerPath = '';
      }
    });
    await _loadEntries();
  }

  Future<void> _loadEntries() async {
    if (!mounted) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      if (_sourceTab == 'server_lib') {
        final listing = await widget.appState.api.fetchFiles(
          path: _currentServerPath,
        );
        final sorted = List<FileEntry>.from(listing.entries)..sort((a, b) {
          if (a.isDir != b.isDir) return a.isDir ? -1 : 1;
          return a.name.toLowerCase().compareTo(b.name.toLowerCase());
        });
        if (!mounted) return;
        setState(() {
          _currentServerPath = listing.path;
          _parentServerPath = listing.parent;
          _entries = sorted;
          _loading = false;
        });
        return;
      }

      final targetPath =
          _currentLocalDir.trim().isEmpty
              ? RemoteStorageService.defaultLocalDownloadsRoot()
              : _currentLocalDir.trim();
      final dir = Directory(targetPath);
      if (!dir.existsSync()) {
        dir.createSync(recursive: true);
      }
      final rawEntities = dir.listSync(followLinks: false);
      final list = <FileEntry>[];
      for (final entity in rawEntities) {
        final name =
            entity.path
                .split(RegExp(r'[/\\]'))
                .where((s) => s.isNotEmpty)
                .lastOrNull ??
            '';
        if (name.isEmpty || name.startsWith('.')) continue;
        try {
          final stat = entity.statSync();
          final isDir = stat.type == FileSystemEntityType.directory;
          String ext = '';
          if (!isDir) {
            final dot = name.lastIndexOf('.');
            if (dot > 0) ext = name.substring(dot).toLowerCase();
          }
          final dt = stat.modified;
          final modTime =
              '${dt.year}-${dt.month.toString().padLeft(2, '0')}-${dt.day.toString().padLeft(2, '0')} '
              '${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')}';
          list.add(
            FileEntry(
              name: name,
              path: entity.path,
              size: isDir ? 0 : stat.size,
              modTime: modTime,
              isDir: isDir,
              isMp4: ext == '.mp4',
              ext: ext,
              mountId: 'builtin_local',
              sourceKind: StorageSourceKind.localCache,
            ),
          );
        } catch (_) {}
      }
      list.sort((a, b) {
        if (a.isDir != b.isDir) return a.isDir ? -1 : 1;
        return a.name.toLowerCase().compareTo(b.name.toLowerCase());
      });
      if (!mounted) return;
      setState(() {
        _currentLocalDir = dir.path;
        _entries = list;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.toString();
        _loading = false;
      });
    }
  }

  bool _matchesFilter(FileEntry entry) {
    final q = _searchQuery.trim().toLowerCase();
    if (q.isNotEmpty && !entry.name.toLowerCase().contains(q)) {
      return false;
    }
    if (!entry.isDir && _mediaOnly) {
      return entry.isVideo || entry.isAudio || entry.isImage;
    }
    return true;
  }

  _PickedLibraryTransferItem _toPickedItem(FileEntry entry) {
    if (_sourceTab == 'server_lib') {
      return _PickedLibraryTransferItem(
        key: 'srv::${entry.path}',
        name: entry.name,
        size: entry.size,
        remoteUrl: widget.appState.api.buildFileDownloadUrl(entry.path),
        remoteHeaders: widget.appState.api.authHeaders,
      );
    }
    return _PickedLibraryTransferItem(
      key: 'loc::${entry.path}',
      name: entry.name,
      size: entry.size,
      localPath: entry.path,
    );
  }

  void _toggleSelectEntry(FileEntry entry) {
    if (entry.isDir) {
      if (_sourceTab == 'server_lib') {
        _currentServerPath = entry.path;
      } else {
        _currentLocalDir = entry.path;
      }
      unawaited(_loadEntries());
      return;
    }
    final picked = _toPickedItem(entry);
    setState(() {
      if (_selected.containsKey(picked.key)) {
        _selected.remove(picked.key);
      } else {
        _selected[picked.key] = picked;
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final screen = MediaQuery.sizeOf(context);
    final dialogW = min(640.0, screen.width - 24);
    final dialogH = min(540.0, screen.height * 0.78);
    final visibleEntries = _entries.where(_matchesFilter).toList();
    final selectableFiles = visibleEntries.where((e) => !e.isDir).toList();
    final currentPathDisplay =
        _sourceTab == 'server_lib'
            ? (_currentServerPath.isEmpty ? '/' : _currentServerPath)
            : _currentLocalDir;

    return AlertDialog(
      backgroundColor: VideoPlatformTheme.bgElevated,
      insetPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 16),
      titlePadding: const EdgeInsets.fromLTRB(16, 14, 16, 6),
      contentPadding: const EdgeInsets.fromLTRB(16, 6, 16, 8),
      title: Row(
        children: [
          Icon(
            Icons.video_library_rounded,
            color: VideoPlatformTheme.accent,
            size: 20,
          ),
          const SizedBox(width: 8),
          const Expanded(
            child: Text(
              '从视频资料库选择文件发送',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.w800),
            ),
          ),
        ],
      ),
      content: SizedBox(
        width: dialogW,
        height: dialogH,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  ChoiceChip(
                    visualDensity: VisualDensity.compact,
                    showCheckmark: false,
                    selected: _sourceTab == 'local_lib',
                    avatar: const Icon(Icons.folder_special_outlined, size: 15),
                    label: const Text(
                      '本机视频资料库',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    onSelected: (_) => _switchSource('local_lib'),
                  ),
                  const SizedBox(width: 6),
                  ChoiceChip(
                    visualDensity: VisualDensity.compact,
                    showCheckmark: false,
                    selected: _sourceTab == 'peer_receive',
                    avatar: const Icon(Icons.folder_shared_outlined, size: 15),
                    label: const Text(
                      '互联接收目录',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    onSelected: (_) => _switchSource('peer_receive'),
                  ),
                  const SizedBox(width: 6),
                  ChoiceChip(
                    visualDensity: VisualDensity.compact,
                    showCheckmark: false,
                    selected: _sourceTab == 'server_lib',
                    avatar: const Icon(Icons.dns_outlined, size: 15),
                    label: const Text(
                      '流光服务端资料库',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    onSelected: (_) => _switchSource('server_lib'),
                  ),
                  const SizedBox(width: 8),
                  FilterChip(
                    visualDensity: VisualDensity.compact,
                    showCheckmark: false,
                    selected: _mediaOnly,
                    label: const Text('仅媒体', style: TextStyle(fontSize: 11.5)),
                    onSelected: (v) => setState(() => _mediaOnly = v),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                IconButton(
                  visualDensity: VisualDensity.compact,
                  tooltip: '返回上一级目录',
                  onPressed: _canGoUp ? _goUp : null,
                  icon: const Icon(Icons.arrow_upward_rounded, size: 18),
                ),
                Expanded(
                  child: Text(
                    currentPathDisplay,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11.5,
                      color: VideoPlatformTheme.textSecondary,
                    ),
                  ),
                ),
                IconButton(
                  visualDensity: VisualDensity.compact,
                  tooltip: '刷新目录',
                  onPressed: _loadEntries,
                  icon: const Icon(Icons.refresh_rounded, size: 17),
                ),
                if (selectableFiles.isNotEmpty)
                  TextButton(
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                    ),
                    onPressed: () {
                      setState(() {
                        for (final f in selectableFiles) {
                          final p = _toPickedItem(f);
                          _selected[p.key] = p;
                        }
                      });
                    },
                    child: const Text('全选当前', style: TextStyle(fontSize: 11.5)),
                  ),
              ],
            ),
            SizedBox(
              height: 36,
              child: TextField(
                controller: _searchCtrl,
                onChanged: (v) => setState(() => _searchQuery = v),
                style: const TextStyle(fontSize: 12.5),
                decoration: InputDecoration(
                  hintText: '搜索视频或文件名...',
                  prefixIcon: const Icon(Icons.search_rounded, size: 17),
                  suffixIcon:
                      _searchQuery.isNotEmpty
                          ? IconButton(
                            icon: const Icon(Icons.clear_rounded, size: 15),
                            onPressed: () {
                              _searchCtrl.clear();
                              setState(() => _searchQuery = '');
                            },
                          )
                          : null,
                ),
              ),
            ),
            const SizedBox(height: 8),
            Expanded(
              child: Material(
                color: VideoPlatformTheme.bgCard,
                clipBehavior: Clip.antiAlias,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(10),
                  side: BorderSide(color: VideoPlatformTheme.borderSubtle),
                ),
                child:
                    _loading
                        ? const Center(child: CircularProgressIndicator())
                        : (_error != null
                            ? Center(
                              child: Padding(
                                padding: const EdgeInsets.all(14),
                                child: Text(
                                  '读取目录失败：$_error',
                                  textAlign: TextAlign.center,
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: VideoPlatformTheme.textSecondary,
                                  ),
                                ),
                              ),
                            )
                            : (visibleEntries.isEmpty
                                ? Center(
                                  child: Padding(
                                    padding: const EdgeInsets.all(16),
                                    child: Text(
                                      '当前资料库目录暂无可选文件\n（可在视频资料库/离线下载保存视频，或切换到其他标签）',
                                      textAlign: TextAlign.center,
                                      style: TextStyle(
                                        fontSize: 12,
                                        color: VideoPlatformTheme.textMuted,
                                      ),
                                    ),
                                  ),
                                )
                                : ListView.separated(
                                  itemCount: visibleEntries.length,
                                  separatorBuilder:
                                      (_, __) => const Divider(height: 1),
                                  itemBuilder: (_, idx) {
                                    final e = visibleEntries[idx];
                                    final itemKey =
                                        _sourceTab == 'server_lib'
                                            ? 'srv::${e.path}'
                                            : 'loc::${e.path}';
                                    final checked =
                                        !e.isDir &&
                                        _selected.containsKey(itemKey);
                                    return ListTile(
                                      dense: true,
                                      visualDensity: VisualDensity.compact,
                                      leading: Icon(
                                        e.isDir
                                            ? Icons.folder_rounded
                                            : (e.isVideo
                                                ? Icons.movie_creation_outlined
                                                : (e.isAudio
                                                    ? Icons.music_note_rounded
                                                    : (e.isImage
                                                        ? Icons.image_outlined
                                                        : Icons
                                                            .insert_drive_file_outlined))),
                                        size: 20,
                                        color:
                                            e.isDir
                                                ? VideoPlatformTheme.warning
                                                : VideoPlatformTheme.accent,
                                      ),
                                      title: Text(
                                        e.name,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 13,
                                          fontWeight:
                                              checked
                                                  ? FontWeight.w700
                                                  : FontWeight.w500,
                                        ),
                                      ),
                                      subtitle:
                                          e.isDir
                                              ? Text(
                                                '点击进入文件夹',
                                                style: TextStyle(
                                                  fontSize: 11,
                                                  color:
                                                      VideoPlatformTheme
                                                          .textMuted,
                                                ),
                                              )
                                              : Text(
                                                '${e.formattedSize}${e.modTime.isNotEmpty ? " · ${e.modTime}" : ""}',
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: TextStyle(
                                                  fontSize: 11,
                                                  color:
                                                      VideoPlatformTheme
                                                          .textMuted,
                                                ),
                                              ),
                                      trailing:
                                          e.isDir
                                              ? const Icon(
                                                Icons.chevron_right_rounded,
                                                size: 18,
                                              )
                                              : Checkbox(
                                                value: checked,
                                                onChanged:
                                                    (_) =>
                                                        _toggleSelectEntry(e),
                                              ),
                                      onTap: () => _toggleSelectEntry(e),
                                    );
                                  },
                                ))),
              ),
            ),
          ],
        ),
      ),
      actions: [
        if (_selected.isNotEmpty)
          TextButton(
            onPressed: () => setState(() => _selected.clear()),
            child: Text('清空已选 (${_selected.length})'),
          ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton.icon(
          onPressed:
              _selected.isEmpty
                  ? null
                  : () => Navigator.of(context).pop(_selected.values.toList()),
          icon: const Icon(Icons.send_rounded, size: 15),
          label: Text(
            _selected.isEmpty ? '请选择文件' : '发送已选 (${_selected.length})',
          ),
        ),
      ],
    );
  }
}

/// Mobile & Desktop friendly directory picker backed by Local Video Media Library for choosing receive / download folder.
class _PeerReceiveDirectoryPickerDialog extends StatefulWidget {
  final String title;
  final String confirmLabel;
  final String initialDirPath;
  final String defaultPeerReceiveDirPath;
  final String localLibraryRootPath;

  const _PeerReceiveDirectoryPickerDialog({
    required this.title,
    required this.confirmLabel,
    required this.initialDirPath,
    required this.defaultPeerReceiveDirPath,
    required this.localLibraryRootPath,
  });

  @override
  State<_PeerReceiveDirectoryPickerDialog> createState() =>
      _PeerReceiveDirectoryPickerDialogState();
}

class _PeerReceiveDirectoryPickerDialogState
    extends State<_PeerReceiveDirectoryPickerDialog> {
  late String _currentDirPath;
  List<Directory> _subDirs = const [];
  int _fileCountInCurrent = 0;

  @override
  void initState() {
    super.initState();
    _currentDirPath =
        widget.initialDirPath.trim().isNotEmpty
            ? widget.initialDirPath.trim()
            : widget.defaultPeerReceiveDirPath;
    _loadSubDirs(_currentDirPath);
  }

  bool get _canGoUp {
    if (_currentDirPath.isEmpty) return false;
    final d = Directory(_currentDirPath);
    return d.parent.path != d.path;
  }

  void _loadSubDirs(String path) {
    try {
      final dir = Directory(path);
      if (!dir.existsSync()) {
        dir.createSync(recursive: true);
      }
      final subs = <Directory>[];
      int files = 0;
      for (final entity in dir.listSync(followLinks: false)) {
        final name =
            entity.path
                .split(RegExp(r'[/\\]'))
                .where((s) => s.isNotEmpty)
                .lastOrNull ??
            '';
        if (name.isEmpty || name.startsWith('.')) continue;
        if (entity is Directory) {
          subs.add(entity);
        } else if (entity is File) {
          files++;
        }
      }
      subs.sort((a, b) => a.path.toLowerCase().compareTo(b.path.toLowerCase()));
      setState(() {
        _currentDirPath = dir.path;
        _subDirs = subs;
        _fileCountInCurrent = files;
      });
    } catch (_) {}
  }

  Future<void> _promptCreateNewSubfolder() async {
    final ctrl = TextEditingController();
    final folderName = await showDialog<String>(
      context: context,
      builder:
          (ctx) => AlertDialog(
            backgroundColor: VideoPlatformTheme.bgElevated,
            title: const Text('在当前资料库位置新建文件夹', style: TextStyle(fontSize: 15)),
            content: TextField(
              controller: ctrl,
              autofocus: true,
              onSubmitted: (v) => Navigator.of(ctx).pop(v),
              decoration: const InputDecoration(
                labelText: '文件夹名称',
                hintText: '例如：互传电影 / 手机视频库',
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () => Navigator.of(ctx).pop(ctrl.text),
                child: const Text('创建并进入'),
              ),
            ],
          ),
    );
    final clean = (folderName ?? '').trim().replaceAll(
      RegExp(r'[/\\:*?"<>|]'),
      '_',
    );
    if (clean.isEmpty) return;
    final nextPath = RemoteStorageService.joinLocalPath(_currentDirPath, clean);
    _loadSubDirs(nextPath);
  }

  @override
  Widget build(BuildContext context) {
    final screen = MediaQuery.sizeOf(context);
    final dialogW = min(560.0, screen.width - 24);
    final dialogH = min(460.0, screen.height * 0.72);
    final isDefaultPeer = _currentDirPath == widget.defaultPeerReceiveDirPath;
    final isLibRoot = _currentDirPath == widget.localLibraryRootPath;

    return AlertDialog(
      backgroundColor: VideoPlatformTheme.bgElevated,
      insetPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 16),
      title: Row(
        children: [
          Icon(
            Icons.folder_special_rounded,
            color: VideoPlatformTheme.accent,
            size: 20,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              widget.title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w800),
            ),
          ),
        ],
      ),
      content: SizedBox(
        width: dialogW,
        height: dialogH,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                ChoiceChip(
                  visualDensity: VisualDensity.compact,
                  showCheckmark: false,
                  selected: isDefaultPeer,
                  avatar: const Icon(Icons.folder_shared_outlined, size: 15),
                  label: const Text(
                    '默认：流光互联接收',
                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700),
                  ),
                  onSelected:
                      (_) => _loadSubDirs(widget.defaultPeerReceiveDirPath),
                ),
                ChoiceChip(
                  visualDensity: VisualDensity.compact,
                  showCheckmark: false,
                  selected: isLibRoot,
                  avatar: const Icon(Icons.video_library_outlined, size: 15),
                  label: const Text(
                    '本地视频资料库根目录',
                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700),
                  ),
                  onSelected: (_) => _loadSubDirs(widget.localLibraryRootPath),
                ),
                ActionChip(
                  visualDensity: VisualDensity.compact,
                  avatar: const Icon(
                    Icons.create_new_folder_outlined,
                    size: 15,
                  ),
                  label: const Text('新建文件夹', style: TextStyle(fontSize: 12)),
                  onPressed: _promptCreateNewSubfolder,
                ),
              ],
            ),
            const SizedBox(height: 8),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              decoration: BoxDecoration(
                color: VideoPlatformTheme.bgCard,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: VideoPlatformTheme.borderSubtle),
              ),
              child: Row(
                children: [
                  IconButton(
                    visualDensity: VisualDensity.compact,
                    tooltip: '返回上一级',
                    onPressed:
                        _canGoUp
                            ? () => _loadSubDirs(
                              Directory(_currentDirPath).parent.path,
                            )
                            : null,
                    icon: const Icon(Icons.arrow_upward_rounded, size: 17),
                  ),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          _currentDirPath,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        Text(
                          '当前目录已有 $_fileCountInCurrent 个文件 · 保存后可在「本地视频资料库」直接播放与管理',
                          style: TextStyle(
                            fontSize: 11,
                            color: VideoPlatformTheme.textMuted,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 8),
            Expanded(
              child: Material(
                color: VideoPlatformTheme.bgCard,
                clipBehavior: Clip.antiAlias,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(10),
                  side: BorderSide(color: VideoPlatformTheme.borderSubtle),
                ),
                child:
                    _subDirs.isEmpty
                        ? Center(
                          child: Text(
                            '当前目录下暂无子文件夹\n可直接点击右下角「${widget.confirmLabel}」或点击上方「新建文件夹」',
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              fontSize: 12,
                              color: VideoPlatformTheme.textMuted,
                            ),
                          ),
                        )
                        : ListView.separated(
                          itemCount: _subDirs.length,
                          separatorBuilder: (_, __) => const Divider(height: 1),
                          itemBuilder: (_, idx) {
                            final sub = _subDirs[idx];
                            final name =
                                sub.path
                                    .split(RegExp(r'[/\\]'))
                                    .where((s) => s.isNotEmpty)
                                    .lastOrNull ??
                                sub.path;
                            return ListTile(
                              dense: true,
                              leading: Icon(
                                Icons.folder_rounded,
                                color: VideoPlatformTheme.warning,
                                size: 20,
                              ),
                              title: Text(
                                name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontSize: 13,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                              trailing: const Icon(
                                Icons.chevron_right_rounded,
                                size: 18,
                              ),
                              onTap: () => _loadSubDirs(sub.path),
                            );
                          },
                        ),
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton.icon(
          onPressed: () => Navigator.of(context).pop(_currentDirPath),
          icon: const Icon(Icons.check_rounded, size: 16),
          label: Text(widget.confirmLabel),
        ),
      ],
    );
  }
}
