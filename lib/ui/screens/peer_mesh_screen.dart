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
import 'package:url_launcher/url_launcher.dart';

import '../../models/models.dart';
import '../../services/desktop_stream_flow.dart';
import '../../services/localsend_v2_service.dart';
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
  bool _clipboardDevicesExpanded = false;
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
  int _streamGeneration = 0;
  Timer? _statsTimer;
  int _receivedBytes = 0;
  final ValueNotifier<ui.Image?> _decodedUiImageNotifier =
      ValueNotifier<ui.Image?>(null);
  final ValueNotifier<({int fps, int rttMs, int kbps})> _streamStatsNotifier =
      ValueNotifier<({int fps, int rttMs, int kbps})>((fps: 0, rttMs: 0, kbps: 0));
  Uint8List? _pendingDecodeBytes;
  bool _isDecodingUiFrame = false;
  int _fpsWindowFrameCount = 0;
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
    if (_isStreamingDesktop && selectedPeer?.deviceId != _selectedPeerId) {
      _stopDesktopStream(notify: false);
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
      if (candidates.length > 1 || _mesh.dropRequiresTargetPicker) {
        // Multiple send targets available (2+ devices, or device(s) + Telegram) -> let user choose target(s)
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

  void _forwardPendingDroppedFilesToTelegram({BuildContext? dialogCtxToPop}) {
    final files = _mesh.takePendingDroppedFiles();
    if (dialogCtxToPop != null) {
      Navigator.of(dialogCtxToPop).pop();
    }
    if (files.isEmpty) return;
    widget.appState.requestSendDroppedFilesViaTelegram(
      files.map((e) => e.toNativeDropMap()).toList(),
    );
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
                          const SizedBox(height: 10),
                          TvInkWell(
                            key: const ValueKey('drop_add_to_clipboard_option'),
                            borderRadius: BorderRadius.circular(11),
                            onTap:
                                files.isEmpty
                                    ? null
                                    : () => _forwardPendingDroppedFilesToClipboard(
                                      dialogCtxToPop: dialogCtx,
                                    ),
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 12,
                                vertical: 9,
                              ),
                              decoration: BoxDecoration(
                                color: const Color(
                                  0xFF10B981,
                                ).withValues(alpha: 0.12),
                                borderRadius: BorderRadius.circular(11),
                                border: Border.all(
                                  color: const Color(
                                    0xFF10B981,
                                  ).withValues(alpha: 0.55),
                                ),
                              ),
                              child: Row(
                                children: [
                                  const Icon(
                                    Icons.content_paste_go_rounded,
                                    size: 21,
                                    color: Color(0xFF10B981),
                                  ),
                                  const SizedBox(width: 8),
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          '加入跨设备剪贴板并同步',
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: 13.5,
                                            fontWeight: FontWeight.w700,
                                            color:
                                                VideoPlatformTheme.textPrimary,
                                          ),
                                        ),
                                        const SizedBox(height: 2),
                                        Text(
                                          '支持文件与嵌套文件夹，写入剪贴板历史并可在任意设备直接粘贴',
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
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
                                    key: const ValueKey(
                                      'drop_add_to_clipboard_btn',
                                    ),
                                    style: OutlinedButton.styleFrom(
                                      foregroundColor: const Color(0xFF10B981),
                                      side: const BorderSide(
                                        color: Color(0xFF10B981),
                                      ),
                                      visualDensity: VisualDensity.compact,
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 10,
                                        vertical: 5,
                                      ),
                                    ),
                                    onPressed:
                                        files.isEmpty
                                            ? null
                                            : () =>
                                                _forwardPendingDroppedFilesToClipboard(
                                                  dialogCtxToPop: dialogCtx,
                                                ),
                                    icon: const Icon(
                                      Icons.content_paste_go_rounded,
                                      size: 13,
                                    ),
                                    label: const Text(
                                      '加入剪贴板',
                                      style: TextStyle(fontSize: 12),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                          const SizedBox(height: 8),
                          TvInkWell(
                            key: const ValueKey('drop_send_via_telegram_option'),
                            borderRadius: BorderRadius.circular(11),
                            onTap:
                                files.isEmpty
                                    ? null
                                    : () => _forwardPendingDroppedFilesToTelegram(
                                      dialogCtxToPop: dialogCtx,
                                    ),
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 12,
                                vertical: 9,
                              ),
                              decoration: BoxDecoration(
                                color: const Color(
                                  0xFF2AABEE,
                                ).withValues(alpha: 0.12),
                                borderRadius: BorderRadius.circular(11),
                                border: Border.all(
                                  color: const Color(
                                    0xFF2AABEE,
                                  ).withValues(alpha: 0.55),
                                ),
                              ),
                              child: Row(
                                children: [
                                  const Icon(
                                    Icons.telegram_rounded,
                                    size: 22,
                                    color: Color(0xFF2AABEE),
                                  ),
                                  const SizedBox(width: 8),
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          'Telegram 发送文件',
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: 13.5,
                                            fontWeight: FontWeight.w700,
                                            color:
                                                VideoPlatformTheme.textPrimary,
                                          ),
                                        ),
                                        const SizedBox(height: 2),
                                        Text(
                                          widget
                                                  .appState
                                                  .activeTelegramWritableChatTitle
                                                  .isNotEmpty
                                              ? '发送至「${widget.appState.activeTelegramWritableChatTitle}」或选择其他会话'
                                              : '跳转至 Telegram 选择好友、群组或收藏夹发送',
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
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
                                    key: const ValueKey(
                                      'drop_send_via_telegram_btn',
                                    ),
                                    style: OutlinedButton.styleFrom(
                                      foregroundColor: const Color(0xFF2AABEE),
                                      side: const BorderSide(
                                        color: Color(0xFF2AABEE),
                                      ),
                                      visualDensity: VisualDensity.compact,
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 10,
                                        vertical: 5,
                                      ),
                                    ),
                                    onPressed:
                                        files.isEmpty
                                            ? null
                                            : () =>
                                                _forwardPendingDroppedFilesToTelegram(
                                                  dialogCtxToPop: dialogCtx,
                                                ),
                                    icon: const Icon(
                                      Icons.send_rounded,
                                      size: 13,
                                    ),
                                    label: const Text(
                                      '发至 Telegram',
                                      style: TextStyle(fontSize: 12),
                                    ),
                                  ),
                                ],
                              ),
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

  Future<void> _forwardPendingDroppedFilesToClipboard({
    BuildContext? dialogCtxToPop,
  }) async {
    final files = _mesh.takePendingDroppedFiles();
    if (dialogCtxToPop != null) {
      Navigator.of(dialogCtxToPop).pop();
    }
    if (files.isEmpty) return;
    if (mounted && _workspaceTabIndex != 4) {
      setState(() => _workspaceTabIndex = 4);
    }
    await _mesh.ingestDroppedItemsToClipboard(
      files,
      copyToSystem: true,
      broadcast: _mesh.clipboardAutoSyncEnabled,
    );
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
    if (!_isStreamingDesktop && _selectedPeerId != targets.first.deviceId) {
      _selectedPeerId = targets.first.deviceId;
    }
    for (final target in targets) {
      for (final item in validFiles) {
        unawaited(
          _mesh.sendDroppedItemToPeer(peer: target, item: item),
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

    _receivedBytes += bytes.length;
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
        final generation = _streamGeneration;
        ui.Codec? codec;
        try {
          codec = await ui.instantiateImageCodec(nextBytes);
          final frameInfo = await codec.getNextFrame();
          if (!mounted || generation != _streamGeneration) {
            frameInfo.image.dispose();
            continue;
          }
          _fpsWindowFrameCount++;
          final prevImg = _decodedUiImageNotifier.value;
          _decodedUiImageNotifier.value = frameInfo.image;
          if (prevImg != null && !identical(prevImg, frameInfo.image)) {
            WidgetsBinding.instance.addPostFrameCallback(
              (_) => prevImg.dispose(),
            );
          }
        } catch (_) {
          // Keep displaying the previous good frame on a partial image.
        } finally {
          codec?.dispose();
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
    final generation = _streamGeneration;
    _selectedPeerId = peer.deviceId;
    final window = Stopwatch()..start();
    _statsTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      final ms = max(1, window.elapsedMilliseconds);
      _streamStatsNotifier.value = (
        fps: (_fpsWindowFrameCount * 1000 / ms).round(),
        rttMs: _latestMeasuredRttMs,
        kbps: (_receivedBytes * 8 / ms).round(),
      );
      _fpsWindowFrameCount = _receivedBytes = 0;
      window.reset();
    });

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
      if (!mounted || generation != _streamGeneration) {
        await ws.close();
        return;
      }
      _activeWs = ws;
      _activeStreamRouteLabel = peer.connectionModeLabel;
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
          if (!mounted || _activeWs != ws) return;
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
                    kbps: _streamStatsNotifier.value.kbps,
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
      if (mounted && generation == _streamGeneration) {
        _startCrossNetworkOrPollingStream(peer);
      }
    }
  }

  void _startCrossNetworkOrPollingStream(PeerDeviceNode peer) {
    _pollingTimer?.cancel();
    _pollingTimer = null;
    _fetchingFrame = false;
    _activeCrossNetStream?.close();
    _activeCrossNetStream = null;
    final generation = ++_streamGeneration;
    final order = DesktopFrameOrder();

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
        if (!mounted || generation != _streamGeneration) return;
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
        if (!mounted || generation != _streamGeneration) return;
        if (!order.accept(frame.seq, DateTime.now().millisecondsSinceEpoch)) {
          return;
        }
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
        if (!mounted || generation != _streamGeneration) return;
        _latestMeasuredRttMs = rttMs;
        final routeLabel = transport == 'p2p_udp' ? '跨网 P2P 直连' : '跨网云端高速流';
        _activeStreamRouteLabel = routeLabel;
        _streamStatsNotifier.value = (
          fps: _streamStatsNotifier.value.fps,
          kbps: _streamStatsNotifier.value.kbps,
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
    final generation = _streamGeneration;
    _fetchingFrame = true;
    try {
      final frame = await _mesh.fetchRemoteScreenFrame(
        peer,
        mode: _captureMode,
        maxWidth: _streamMaxWidth,
        quality: _streamQuality,
        displayIndex: _selectedDisplayIndex,
      );
      if (!mounted || generation != _streamGeneration) return;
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
      if (generation == _streamGeneration) _fetchingFrame = false;
    }
  }

  void _stopDesktopStream({bool notify = true}) {
    _streamGeneration++;
    _statsTimer?.cancel();
    _statsTimer = null;
    _fetchingFrame = false;
    _fpsWindowFrameCount = _receivedBytes = _latestMeasuredRttMs = 0;
    _streamStatsNotifier.value = (fps: 0, rttMs: 0, kbps: 0);
    _latestFrameBytes = null;
    final oldImage = _decodedUiImageNotifier.value;
    _decodedUiImageNotifier.value = null;
    if (oldImage != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => oldImage.dispose());
    }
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
    } else if (_isStreamingDesktop && _pollingTimer != null) {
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
    final mobileClipboard =
        _workspaceTabIndex == 4 && _useMobileClipboard(context);
    final isWide = screenWidth >= 900 && !mobileClipboard;
    final isImmersiveRdp = _workspaceTabIndex == 0 && _isImmersiveWorkspace;
    final hideTopBars =
        isImmersiveRdp ||
        (mobileClipboard && !_clipboardDevicesExpanded) ||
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
          if (_mesh.pendingLocalSendRequest != null)
            _buildLocalSendIncomingBanner(_mesh.pendingLocalSendRequest!),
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
                                            peer.isLocalSendPeer
                                                ? const Color(
                                                  0xFF14B8A6,
                                                ).withValues(alpha: 0.16)
                                                : peer.isLanReachable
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
                                              peer.isLocalSendPeer
                                                  ? const Color(0xFF14B8A6)
                                                  : peer.isLanReachable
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
    final clipCount = _mesh.clipboardHistory.length;
    final tabs = [
      (icon: Icons.desktop_windows_rounded, label: '显示桌面 & 远控画面'),
      (icon: Icons.gamepad_rounded, label: '遥控播控 & 投屏'),
      (icon: Icons.folder_shared_rounded, label: '传输文件 & 远端库'),
      (icon: Icons.forum_rounded, label: '发送消息 & 聊天'),
      (
        icon: Icons.content_paste_go_rounded,
        label: clipCount > 0 ? '剪贴板互通 ($clipCount)' : '剪贴板互通',
      ),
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
          if (_workspaceTabIndex == 4 && _useMobileClipboard(context))
            IconButton(
              key: const ValueKey('clip_toggle_devices'),
              visualDensity: VisualDensity.compact,
              tooltip: _clipboardDevicesExpanded ? '收起设备栏' : '展开设备栏',
              onPressed: () => setState(() {
                _clipboardDevicesExpanded = !_clipboardDevicesExpanded;
              }),
              icon: Icon(
                _clipboardDevicesExpanded
                    ? Icons.expand_less_rounded
                    : Icons.expand_more_rounded,
                size: 20,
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
                        if (idx == 4) {
                          _mesh.clearUnreadRemoteClipboardCount();
                          unawaited(
                            _mesh.pollLocalClipboardOnce(
                              forceRead: false,
                              allowBroadcast: false,
                            ),
                          );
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
      case 4:
        return PeerClipboardManagerView(
          appState: widget.appState,
          selectedPeer: selectedPeer,
        );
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
                      return const ColoredBox(color: Colors.black);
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
                        constraints: BoxConstraints(maxWidth: max(0, outerW - 16)),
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
                        child: ValueListenableBuilder<({int fps, int rttMs, int kbps})>(
                          valueListenable: _streamStatsNotifier,
                          builder: (ctx, stats, _) {
                            final fpsPart =
                                stats.fps > 0 ? ' · ${stats.fps} FPS' : '';
                            final bitrate = stats.kbps >= 1000
                                ? '${(stats.kbps / 1000).toStringAsFixed(1)} Mbps'
                                : '${stats.kbps} kbps';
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
                              '${peer.deviceName} [$routeTag] · $dispTag (${_remoteScreenWidth}x$_remoteScreenHeight)$fpsPart$rttPart · $bitrate · ${_currentZoomScale.toStringAsFixed(1)}x · ${isTrackpad ? "触控板鼠标" : "直连键鼠"}',
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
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
                                final captured = await _mesh
                                    .pollLocalClipboardOnce(
                                      forceRead: true,
                                      allowBroadcast: false,
                                    );
                                if (captured == null) {
                                  if (!mounted) return;
                                  ScaffoldMessenger.of(context).showSnackBar(
                                    const SnackBar(content: Text('本机剪贴板为空')),
                                  );
                                  return;
                                }
                                final sent = await _mesh
                                    .pushClipboardEntryToPeers(
                                      captured,
                                      targetPeers: [peer],
                                      respectWhitelist: false,
                                    );
                                if (!mounted) return;
                                ScaffoldMessenger.of(context).showSnackBar(
                                  SnackBar(
                                    content: Text(
                                      sent > 0
                                          ? '已将本机剪贴板 (${captured.kindLabel}) 发送到「${peer.deviceName}」'
                                          : '发送剪贴板到「${peer.deviceName}」失败',
                                    ),
                                  ),
                                );
                              },
                              icon: const Icon(Icons.upload_rounded, size: 16),
                              label: const Text('发送本机剪贴板到对方'),
                            ),
                            OutlinedButton.icon(
                              onPressed: () async {
                                final pulled = await _mesh
                                    .pullClipboardFromPeer(peer);
                                if (!mounted) return;
                                if (pulled == null) {
                                  ScaffoldMessenger.of(context).showSnackBar(
                                    const SnackBar(
                                      content: Text('对方剪贴板为空或未开启权限'),
                                    ),
                                  );
                                  return;
                                }
                                final preview =
                                    pulled.isImage
                                        ? '${pulled.kindLabel} ${pulled.formattedSize}'
                                        : (pulled.text.length > 40
                                            ? '${pulled.text.substring(0, 40)}...'
                                            : pulled.text);
                                ScaffoldMessenger.of(context).showSnackBar(
                                  SnackBar(
                                    content: Text(
                                      '已拉取「${peer.deviceName}」剪贴板并写入本机：$preview',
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
                            OutlinedButton.icon(
                              onPressed: () {
                                setState(() => _workspaceTabIndex = 4);
                              },
                              icon: const Icon(
                                Icons.history_rounded,
                                size: 16,
                              ),
                              label: Text(
                                '实时互通与历史管理 (${_mesh.clipboardHistory.length})',
                              ),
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

  Widget _buildLocalSendIncomingBanner(LocalSendIncomingRequest req) {
    final previewNames = req.files.take(3).map((f) => f.displayName).join('、');
    final extra = req.files.length > 3 ? ' 等 ${req.files.length} 个文件' : '';
    return Container(
      key: const ValueKey('localsend_incoming_banner'),
      width: double.infinity,
      margin: const EdgeInsets.fromLTRB(12, 8, 12, 4),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: const Color(0xFF14B8A6).withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: const Color(0xFF14B8A6).withValues(alpha: 0.55),
        ),
      ),
      child: Row(
        children: [
          const Icon(
            Icons.wifi_tethering_rounded,
            size: 20,
            color: Color(0xFF14B8A6),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  '收到来自「${req.senderName}」的 LocalSend 文件（${_formatBytes(req.totalBytes)}）',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w800,
                    color: VideoPlatformTheme.textPrimary,
                  ),
                ),
                Text(
                  '$previewNames$extra',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11.5,
                    color: VideoPlatformTheme.textSecondary,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 10),
          TextButton(
            onPressed:
                () => _mesh.respondLocalSendRequest(
                  req.requestId,
                  accept: false,
                ),
            child: const Text('拒绝'),
          ),
          const SizedBox(width: 6),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: const Color(0xFF14B8A6),
              foregroundColor: Colors.white,
            ),
            onPressed: () {
              _mesh.respondLocalSendRequest(req.requestId, accept: true);
              if (mounted && _workspaceTabIndex != 2) {
                setState(() => _workspaceTabIndex = 2);
              }
            },
            child: const Text('接收'),
          ),
        ],
      ),
    );
  }

  Future<void> _showLocalSendSettingsDialog() async {
    final hostCtrl = TextEditingController();
    final portCtrl = TextEditingController(text: '$kLocalSendDefaultPort');
    bool probing = false;
    String? probeStatus;

    await showDialog<void>(
      context: context,
      builder: (dialogCtx) {
        return StatefulBuilder(
          builder: (ctx, setDialogState) {
            return AnimatedBuilder(
              animation: _mesh,
              builder: (_, __) {
                final running = _mesh.isLocalSendRunning;
                final proto = _mesh.isLocalSendHttps ? 'HTTPS (TLS 指纹校验)' : 'HTTP';
                return AlertDialog(
                  backgroundColor: VideoPlatformTheme.bgCard,
                  title: const Row(
                    children: [
                      Icon(
                        Icons.wifi_tethering_rounded,
                        size: 20,
                        color: Color(0xFF14B8A6),
                      ),
                      SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          'LocalSend v2 局域网互传',
                          style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                      ),
                    ],
                  ),
                  content: SizedBox(
                    width: 440,
                    child: SingleChildScrollView(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '兼容 nekodrop 与官方 LocalSend 客户端（iOS / Android / macOS / Windows / Linux），无需安装驱动。',
                            style: TextStyle(
                              fontSize: 12,
                              color: VideoPlatformTheme.textSecondary,
                            ),
                          ),
                          const SizedBox(height: 12),
                          SwitchListTile(
                            contentPadding: EdgeInsets.zero,
                            title: const Text('启用 LocalSend v2 互传'),
                            subtitle: Text(
                              running
                                  ? '运行中 · 端口 ${_mesh.localSendPort} · $proto'
                                  : (_mesh.localSendLastError ?? '未启动'),
                              style: const TextStyle(fontSize: 11.5),
                            ),
                            value: _mesh.localSendEnabled,
                            onChanged: (v) async {
                              await _mesh.setLocalSendEnabled(v);
                              setDialogState(() {});
                            },
                          ),
                          SwitchListTile(
                            contentPadding: EdgeInsets.zero,
                            title: const Text('自动接收文件'),
                            subtitle: const Text(
                              '开启后来自 LocalSend / nekodrop 的文件将直接保存到接收目录',
                              style: TextStyle(fontSize: 11.5),
                            ),
                            value: _mesh.localSendAutoAccept,
                            onChanged: (v) async {
                              await _mesh.setLocalSendAutoAccept(v);
                              setDialogState(() {});
                            },
                          ),
                          if (_mesh.localSendFingerprint.isNotEmpty)
                            Padding(
                              padding: const EdgeInsets.only(bottom: 10),
                              child: Text(
                                '本机 TLS 指纹：${_mesh.localSendFingerprint}',
                                style: TextStyle(
                                  fontSize: 11.5,
                                  color: VideoPlatformTheme.textMuted,
                                  fontFamily:
                                      VideoPlatformTheme.monospaceFontFamily,
                                  fontFamilyFallback:
                                      VideoPlatformTheme.monospaceFontFallback,
                                ),
                              ),
                            ),
                          const Divider(height: 16),
                          const Text(
                            '手动连接设备（适用于多播受限网络）',
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          const SizedBox(height: 8),
                          Row(
                            children: [
                              Expanded(
                                flex: 3,
                                child: TextField(
                                  controller: hostCtrl,
                                  decoration: const InputDecoration(
                                    hintText: '设备 IP（如 192.168.1.25）',
                                    isDense: true,
                                    border: OutlineInputBorder(),
                                  ),
                                ),
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                flex: 1,
                                child: TextField(
                                  controller: portCtrl,
                                  keyboardType: TextInputType.number,
                                  decoration: const InputDecoration(
                                    hintText: '端口',
                                    isDense: true,
                                    border: OutlineInputBorder(),
                                  ),
                                ),
                              ),
                            ],
                          ),
                          if (probeStatus != null) ...[
                            const SizedBox(height: 8),
                            Text(
                              probeStatus!,
                              style: TextStyle(
                                fontSize: 12,
                                color:
                                    probeStatus!.startsWith('已发现')
                                        ? const Color(0xFF22C55E)
                                        : VideoPlatformTheme.textSecondary,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                  actions: [
                    TextButton.icon(
                      onPressed: () async {
                        await _mesh.refreshLocalSendDiscovery();
                        setDialogState(() {
                          probeStatus = '已发送局域网多播发现广播（224.0.0.167:$kLocalSendDefaultPort）';
                        });
                      },
                      icon: const Icon(Icons.refresh_rounded, size: 16),
                      label: const Text('刷新发现'),
                    ),
                    FilledButton.tonal(
                      onPressed:
                          probing
                              ? null
                              : () async {
                                final host = hostCtrl.text.trim();
                                final port =
                                    int.tryParse(portCtrl.text.trim()) ??
                                    kLocalSendDefaultPort;
                                if (host.isEmpty) {
                                  setDialogState(
                                    () => probeStatus = '请输入对方局域网 IP 地址',
                                  );
                                  return;
                                }
                                setDialogState(() {
                                  probing = true;
                                  probeStatus = '正在探测 $host:$port ...';
                                });
                                final peer = await _mesh.probeLocalSendPeer(
                                  host,
                                  port: port,
                                );
                                if (!ctx.mounted) return;
                                setDialogState(() {
                                  probing = false;
                                  probeStatus =
                                      peer != null
                                          ? '已发现并添加「${peer.deviceName}」(${peer.host}:${peer.port})'
                                          : '未响应，请确认对方已打开 nekodrop / LocalSend 且处于同一局域网';
                                });
                                if (peer != null && mounted) {
                                  setState(() {
                                    _selectedPeerId = peer.deviceId;
                                    _workspaceTabIndex = 2;
                                  });
                                }
                              },
                      child: const Text('探测添加'),
                    ),
                    TextButton(
                      onPressed: () => Navigator.of(dialogCtx).pop(),
                      child: const Text('关闭'),
                    ),
                  ],
                );
              },
            );
          },
        );
      },
    );
    hostCtrl.dispose();
    portCtrl.dispose();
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
                  const SizedBox(width: 6),
                  OutlinedButton.icon(
                    key: const ValueKey('banner_send_via_telegram_btn'),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: const Color(0xFF2AABEE),
                      side: const BorderSide(color: Color(0xFF2AABEE)),
                      visualDensity: VisualDensity.compact,
                    ),
                    onPressed: _forwardPendingDroppedFilesToTelegram,
                    icon: const Icon(Icons.telegram_rounded, size: 15),
                    label: const Text('发至 Telegram'),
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
                    OutlinedButton.icon(
                      key: const ValueKey('peer_localsend_settings_button'),
                      onPressed: _showLocalSendSettingsDialog,
                      icon: Icon(
                        Icons.wifi_tethering_rounded,
                        size: 16,
                        color:
                            _mesh.isLocalSendRunning
                                ? const Color(0xFF14B8A6)
                                : VideoPlatformTheme.textMuted,
                      ),
                      label: Text(
                        _mesh.isLocalSendRunning
                            ? 'LocalSend 已就绪'
                            : 'LocalSend 设置',
                      ),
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

bool _useMobileClipboard(BuildContext context) {
  final size = MediaQuery.sizeOf(context);
  return size.width < 600 || (size.height < 600 && size.width < 1000);
}

/// Opens the global quick Clipboard Sync & History Drawer dialog from any screen.
Future<void> showGlobalPeerClipboardDialog(
  BuildContext context, {
  required AppState appState,
  VoidCallback? onOpenFullWorkspace,
}) async {
  PeerMeshService.instance.clearUnreadRemoteClipboardCount();
  unawaited(
    PeerMeshService.instance.pollLocalClipboardOnce(
      forceRead: false,
      allowBroadcast: false,
    ),
  );
  await showDialog<void>(
    context: context,
    builder: (dialogCtx) {
      final manager = PeerClipboardManagerView(
        appState: appState,
        compactDialogMode: true,
        onOpenFullWorkspace: onOpenFullWorkspace == null
            ? null
            : () {
                Navigator.of(dialogCtx).pop();
                onOpenFullWorkspace();
              },
      );
      const key = ValueKey('global_peer_clipboard_dialog');
      if (_useMobileClipboard(dialogCtx)) {
        return Dialog.fullscreen(
          key: key,
          backgroundColor: VideoPlatformTheme.bgCard,
          child: manager,
        );
      }
      final mq = MediaQuery.sizeOf(dialogCtx);
      return Dialog(
        key: key,
        backgroundColor: VideoPlatformTheme.bgCard,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(18),
          side: BorderSide(color: VideoPlatformTheme.borderStrong),
        ),
        insetPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 18),
        child: SizedBox(
          width: min(880.0, mq.width * 0.94),
          height: min(720.0, mq.height * 0.88),
          child: manager,
        ),
      );
    },
  );
}

class PeerClipboardManagerView extends StatefulWidget {
  final AppState appState;
  final PeerDeviceNode? selectedPeer;
  final bool compactDialogMode;
  final VoidCallback? onOpenFullWorkspace;

  const PeerClipboardManagerView({
    super.key,
    required this.appState,
    this.selectedPeer,
    this.compactDialogMode = false,
    this.onOpenFullWorkspace,
  });

  @override
  State<PeerClipboardManagerView> createState() =>
      _PeerClipboardManagerViewState();
}

class _PeerClipboardManagerViewState extends State<PeerClipboardManagerView> {
  final PeerMeshService _mesh = PeerMeshService.instance;
  final TextEditingController _searchCtrl = TextEditingController();
  final ScrollController _listScrollCtrl = ScrollController();

  String _filterCategory =
      'all'; // 'all', 'pinned', 'file', 'text', 'link', 'image', 'remote'
  String _searchQuery = '';
  bool _showTools = false;
  String? _expandedEntryId;

  void _updateFilter({String? query, String? category}) {
    setState(() {
      if (query != null) _searchQuery = query;
      if (category != null) _filterCategory = category;
      _expandedEntryId = null;
      _showTools = false;
    });
    if (_listScrollCtrl.hasClients) _listScrollCtrl.jumpTo(0);
  }

  bool _busyCapturing = false;
  bool _busyPulling = false;
  String? _hudMessage;
  bool _hudIsError = false;
  Timer? _hudTimer;

  @override
  void initState() {
    super.initState();
    _mesh.registerClipboardDropTarget();
  }

  @override
  void dispose() {
    _mesh.unregisterClipboardDropTarget();
    _hudTimer?.cancel();
    _searchCtrl.dispose();
    _listScrollCtrl.dispose();
    super.dispose();
  }

  void _showHud(String msg, {bool isError = false}) {
    _hudTimer?.cancel();
    if (!mounted) return;
    setState(() {
      _hudMessage = msg;
      _hudIsError = isError;
    });
    _hudTimer = Timer(const Duration(milliseconds: 2400), () {
      if (mounted) {
        setState(() => _hudMessage = null);
      }
    });
  }

  String _formatRelativeTime(DateTime dt) {
    final diff = DateTime.now().difference(dt);
    if (diff.inSeconds < 15) return '刚刚';
    if (diff.inMinutes < 1) return '${diff.inSeconds}秒前';
    if (diff.inMinutes < 60) return '${diff.inMinutes}分钟前';
    final now = DateTime.now();
    final hh = dt.hour.toString().padLeft(2, '0');
    final mm = dt.minute.toString().padLeft(2, '0');
    if (dt.year == now.year && dt.month == now.month && dt.day == now.day) {
      return '今天 $hh:$mm';
    }
    final mo = dt.month.toString().padLeft(2, '0');
    final da = dt.day.toString().padLeft(2, '0');
    return '$mo-$da $hh:$mm';
  }

  IconData _platformIcon(String platform) {
    switch (platform.toLowerCase()) {
      case 'macos':
        return Icons.laptop_mac_rounded;
      case 'windows':
        return Icons.desktop_windows_rounded;
      case 'ios':
        return Icons.phone_iphone_rounded;
      case 'android':
        return Icons.phone_android_rounded;
      case 'linux':
        return Icons.computer_rounded;
      default:
        return Icons.devices_rounded;
    }
  }

  List<PeerClipboardEntry> _filterEntries(List<PeerClipboardEntry> all) {
    final q = _searchQuery.trim().toLowerCase();
    return all.where((e) {
      final catOk = switch (_filterCategory) {
        'pinned' => e.isPinned,
        'file' => e.isFileOrFolder,
        'text' => e.kind == 'text',
        'link' => e.isLink,
        'image' => e.isImage,
        'remote' => e.isFromRemote,
        _ => true,
      };
      if (!catOk) return false;
      if (q.isEmpty) return true;
      final textHead =
          e.text.length > 65536 ? e.text.substring(0, 65536) : e.text;
      if (textHead.toLowerCase().contains(q) ||
          e.sourceDeviceName.toLowerCase().contains(q) ||
          e.kindLabel.toLowerCase().contains(q)) {
        return true;
      }
      return e.fileItems.any(
        (f) =>
            f.name.toLowerCase().contains(q) ||
            (f.localPath?.toLowerCase().contains(q) ?? false),
      );
    }).toList();
  }

  static bool _isPreviewableImageFilePath(String path) {
    if (path.isEmpty) return false;
    final lower = path.toLowerCase();
    return lower.endsWith('.png') ||
        lower.endsWith('.jpg') ||
        lower.endsWith('.jpeg') ||
        lower.endsWith('.gif') ||
        lower.endsWith('.webp') ||
        lower.endsWith('.bmp');
  }

  static String _formatTransferSpeed(double bytesPerSec) {
    if (bytesPerSec <= 0) return '';
    if (bytesPerSec >= 1024 * 1024) {
      return '${(bytesPerSec / (1024 * 1024)).toStringAsFixed(1)} MB/s';
    }
    if (bytesPerSec >= 1024) {
      return '${(bytesPerSec / 1024).toStringAsFixed(0)} KB/s';
    }
    return '${bytesPerSec.toStringAsFixed(0)} B/s';
  }

  static String _formatTransferEta(PeerClipboardEntry entry) {
    final speed = entry.transferSpeedBytesPerSec;
    final total = entry.transferTotalBytes;
    final done = entry.transferredBytes;
    if (speed < 1024 || total <= done || total <= 0) return '';
    final remSec = ((total - done) / speed).ceil().clamp(1, 359999);
    if (remSec < 60) return '预计剩余 ~${remSec}s';
    final m = remSec ~/ 60;
    final s = remSec % 60;
    return '预计剩余 ~${m}m${s}s';
  }

  static String _resolveClipboardPhaseTitle(PeerClipboardEntry entry) {
    if (entry.transferPhaseLabel.trim().isNotEmpty) {
      return entry.transferPhaseLabel.trim();
    }
    return switch (entry.transferState) {
      'scanning' => '正在扫描目录结构...',
      'packing' => '正在高速打包文件夹...',
      'extracting' => '正在高速解压文件夹...',
      'transferring' =>
        entry.isFromRemote ? '正在接收剪贴板数据...' : '正在发送剪贴板数据...',
      _ => '正在处理...',
    };
  }

  IconData _fileExtensionIcon(String fileName, {bool isDirectory = false}) {
    if (isDirectory) return Icons.folder_rounded;
    final lower = fileName.toLowerCase();
    if (RegExp(r'\.(mp4|mkv|mov|avi|webm|ts|flv|m4v)$').hasMatch(lower)) {
      return Icons.movie_creation_outlined;
    }
    if (RegExp(r'\.(mp3|flac|wav|m4a|aac|ogg)$').hasMatch(lower)) {
      return Icons.audio_file_outlined;
    }
    if (RegExp(r'\.(png|jpg|jpeg|gif|webp|bmp|heic|svg)$').hasMatch(lower)) {
      return Icons.image_outlined;
    }
    if (RegExp(r'\.(zip|rar|7z|tar|gz|xz|bz2|dmg|iso)$').hasMatch(lower)) {
      return Icons.folder_zip_outlined;
    }
    if (lower.endsWith('.pdf')) {
      return Icons.picture_as_pdf_outlined;
    }
    if (RegExp(
      r'\.(dart|py|js|ts|swift|cpp|c|h|java|kt|go|rs|json|yaml|yml|xml|html|css|sh)$',
    ).hasMatch(lower)) {
      return Icons.code_rounded;
    }
    return Icons.insert_drive_file_outlined;
  }

  Future<void> _handlePickAndAddFiles({required bool directoriesOnly}) async {
    final picked =
        directoriesOnly
            ? await NativeUtilsChannelHub.pickSystemDirectories(
              allowMultiple: true,
            )
            : await NativeUtilsChannelHub.pickSystemFiles(
              mediaOnly: false,
              allowMultiple: true,
            );
    if (!mounted || picked == null || picked.isEmpty) return;
    final droppedItems = PeerDroppedFileItem.parseFromNativeDropArguments(
      picked,
    );
    if (droppedItems.isEmpty) return;
    final entry = await _mesh.ingestDroppedItemsToClipboard(
      droppedItems,
      copyToSystem: true,
      broadcast: _mesh.clipboardAutoSyncEnabled,
    );
    if (!mounted) return;
    if (entry != null) {
      _showHud(
        _mesh.clipboardAutoSyncEnabled && _mesh.peers.any((p) => p.isOnline)
            ? '已将${entry.kindLabel}加入剪贴板并同步至在线授权设备'
            : '已将${entry.kindLabel}加入剪贴板历史并写入本机剪贴板',
      );
    }
  }

  Future<void> _handleStartOutboundFileDrag(PeerClipboardEntry entry) async {
    final paths = await _mesh.preparePathsForNativeOutboundDrag(entry);
    if (!mounted) return;
    if (paths.isEmpty) {
      _showHud('本地文件尚未就绪，无法拖出', isError: true);
      return;
    }
    final started = await NativeUtilsChannelHub.startNativeFileDrag(paths);
    if (!started && mounted) {
      // Fallback: place onto OS clipboard so user can still Ctrl+V / Cmd+V immediately
      await _mesh.copyEntryToLocalClipboard(entry);
      if (!mounted) return;
      _showHud('当前环境不支持窗口外拖拽，已自动写入系统剪贴板供直接粘贴');
    }
  }

  Future<void> _handleCaptureLocal() async {
    if (_busyCapturing) return;
    setState(() => _busyCapturing = true);
    try {
      final entry = await _mesh.pollLocalClipboardOnce(
        forceRead: true,
        allowBroadcast: _mesh.clipboardAutoSyncEnabled,
      );
      if (!mounted) return;
      if (entry == null) {
        _showHud('本机剪贴板当前为空', isError: true);
      } else {
        _showHud(
          _mesh.clipboardAutoSyncEnabled
              ? '已捕获本机${entry.kindLabel}并同步至在线授权设备'
              : '已捕获本机${entry.kindLabel}到历史记录',
        );
      }
    } finally {
      if (mounted) setState(() => _busyCapturing = false);
    }
  }

  Future<void> _handlePullFromPeer(PeerDeviceNode peer) async {
    if (_busyPulling) return;
    setState(() => _busyPulling = true);
    try {
      final pulled = await _mesh.pullClipboardFromPeer(peer);
      if (!mounted) return;
      if (pulled == null) {
        _showHud('「${peer.deviceName}」剪贴板为空或未开启授权', isError: true);
      } else {
        _showHud('已从「${peer.deviceName}」拉取${pulled.kindLabel}并写入本机剪贴板');
      }
    } finally {
      if (mounted) setState(() => _busyPulling = false);
    }
  }

  Future<void> _handleCopyEntry(PeerClipboardEntry entry) async {
    final ok = await _mesh.copyEntryToLocalClipboard(entry);
    if (!mounted) return;
    final successText =
        entry.isFolder
            ? '文件夹已写入本机剪贴板，可在访达/资源管理器直接粘贴'
            : (entry.isFileOrFolder
                ? '文件已写入本机剪贴板，可在任意目录或软件直接粘贴'
                : (entry.isImage ? '图片已写入本机剪贴板，可直接粘贴' : '已复制到本机剪贴板'));
    _showHud(
      ok
          ? successText
          : (entry.isFileOrFolder ? '本地文件不存在或仍在传输中' : '写入本机剪贴板失败'),
      isError: !ok,
    );
  }

  Future<void> _handlePushEntry(
    PeerClipboardEntry entry, {
    List<PeerDeviceNode>? targets,
  }) async {
    final online = _mesh.peers.where((p) => p.isOnline).toList();
    if (online.isEmpty) {
      _showHud('当前暂无在线互联设备', isError: true);
      return;
    }
    final isLargeStreamingPayload =
        (entry.isFileOrFolder &&
            (entry.hasDirectory &&
                    (entry.byteSize > 1536 * 1024 ||
                        entry.totalFileCount > 40 ||
                        entry.fileItems.any(
                          (f) => f.isDirectory && f.fileCount >= 300,
                        )) ||
                entry.byteSize > 3 * 1024 * 1024)) ||
        (entry.isImage && entry.byteSize > 2560 * 1024) ||
        (!entry.isFileOrFolder && !entry.isImage && entry.byteSize > 512 * 1024);

    if (isLargeStreamingPayload) {
      _showHud('已开始后台高速打包并推送，可在卡片查看实时进度');
      unawaited(
        _mesh
            .pushClipboardEntryToPeers(
              entry,
              targetPeers: targets,
              respectWhitelist: targets == null,
            )
            .then((count) {
              if (!mounted) return;
              if (count > 0) {
                _showHud('已完成推送至 $count 台设备');
              }
            }),
      );
      return;
    }

    final count = await _mesh.pushClipboardEntryToPeers(
      entry,
      targetPeers: targets,
      respectWhitelist: targets == null,
    );
    if (!mounted) return;
    if (count > 0) {
      _showHud('已实时推送剪贴板至 $count 台设备');
    } else {
      _showHud('推送未成功（请确认目标设备在线且未被取消勾选）', isError: true);
    }
  }

  Future<void> _handleSaveImageToLocal(PeerClipboardEntry entry) async {
    final bytes = entry.resolveImageBytesSync();
    if (bytes == null || bytes.isEmpty) {
      _showHud('图片数据不可用', isError: true);
      return;
    }
    try {
      final dir = await _mesh.getPeerDownloadsDirectory();
      final ts = entry.createdAt.millisecondsSinceEpoch;
      final file = File(
        '${dir.path}${Platform.pathSeparator}clipboard_$ts.png',
      );
      await file.writeAsBytes(bytes, flush: true);
      if (!mounted) return;
      _showHud('已保存图片至：${file.path}');
    } catch (e) {
      if (!mounted) return;
      _showHud('保存失败：$e', isError: true);
    }
  }

  Future<void> _showCreateOrEditTextDialog({
    PeerClipboardEntry? existing,
  }) async {
    final defaultPush =
        existing == null &&
        _mesh.clipboardAutoSyncEnabled &&
        _mesh.peers.any((p) => p.isOnline);
    final res = await showDialog<({String text, bool pushImmediately})>(
      context: context,
      builder:
          (_) => _PeerClipboardTextEditorDialog(
            initialText: existing?.text ?? '',
            isEditingExisting: existing != null,
            initialPushImmediately: defaultPush,
          ),
    );
    if (res == null || res.text.trim().isEmpty || !mounted) return;
    if (existing == null) {
      await _mesh.addManualClipboardText(
        res.text,
        copyToSystem: true,
        broadcast: res.pushImmediately,
      );
      _showHud(
        res.pushImmediately ? '已添加片段并推送到在线设备' : '已添加到剪贴板历史',
      );
    } else {
      await _mesh.updateClipboardEntryText(existing.id, res.text);
      _showHud('已更新剪贴板记录');
    }
  }

  Future<void> _showImageLightboxDialog(PeerClipboardEntry entry) async {
    Uint8List? bytes = entry.imageBytes;
    if ((bytes == null || bytes.isEmpty) && !kIsWeb) {
      final candidatePath =
          entry.isImage
              ? (entry.imageFilePath ?? '')
              : (entry.fileItems.isNotEmpty
                  ? (entry.fileItems.first.localPath ?? '')
                  : '');
      if (candidatePath.isNotEmpty) {
        try {
          final f = File(candidatePath);
          if (await f.exists()) {
            bytes = await f.readAsBytes();
          }
        } catch (_) {}
      }
    }
    if (!mounted || bytes == null || bytes.isEmpty) return;
    final resolvedBytes = bytes;
    await showDialog<void>(
      context: context,
      builder: (ctx) {
        return Dialog(
          backgroundColor: const Color(0xF20D1117),
          insetPadding: const EdgeInsets.all(20),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
          ),
          child: Stack(
            children: [
              Positioned.fill(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 52, 16, 16),
                  child: InteractiveViewer(
                    minScale: 0.5,
                    maxScale: 5.0,
                    child: Image.memory(resolvedBytes, fit: BoxFit.contain),
                  ),
                ),
              ),
              Positioned(
                top: 8,
                left: 14,
                right: 10,
                child: Row(
                  children: [
                    Icon(
                      Icons.image_rounded,
                      size: 18,
                      color: VideoPlatformTheme.accent,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        [
                          entry.text,
                          if (entry.resolutionLabel.isNotEmpty)
                            entry.resolutionLabel,
                          entry.formattedSize,
                          '来自 ${entry.sourceDeviceName}',
                        ].join(' · '),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 13,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    TextButton.icon(
                      onPressed: () => _handleCopyEntry(entry),
                      icon: const Icon(Icons.copy_rounded, size: 15),
                      label: const Text('复制图片'),
                    ),
                    if (!kIsWeb)
                      TextButton.icon(
                        onPressed: () => _handleSaveImageToLocal(entry),
                        icon: const Icon(Icons.save_alt_rounded, size: 15),
                        label: const Text('另存为'),
                      ),
                    IconButton(
                      onPressed: () => Navigator.of(ctx).pop(),
                      icon: const Icon(
                        Icons.close_rounded,
                        color: Colors.white70,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildHistorySearch(BuildContext context, {required bool mobile}) {
    final field = SizedBox(
      height: mobile ? 40 : 34,
      child: TextField(
        key: const ValueKey('clip_search_input'),
        controller: _searchCtrl,
        onTap: () {
          if (_showTools) setState(() => _showTools = false);
        },
        onChanged: (v) => _updateFilter(query: v),
        textInputAction: TextInputAction.search,
        style: TextStyle(
          fontSize: mobile ? 14 : 12.5,
          color: VideoPlatformTheme.textPrimary,
        ),
        decoration: InputDecoration(
          hintText: mobile ? '搜索剪贴板历史' : '搜索剪贴板文字、网址、流地址或来源设备名称...',
          prefixIcon: const Icon(Icons.search_rounded, size: 17),
          suffixIcon:
              _searchQuery.isNotEmpty
                  ? IconButton(
                    visualDensity: VisualDensity.compact,
                    onPressed: () {
                      _searchCtrl.clear();
                      _updateFilter(query: '');
                    },
                    icon: const Icon(Icons.clear_rounded, size: 15),
                  )
                  : null,
          contentPadding: const EdgeInsets.symmetric(
            horizontal: 10,
            vertical: 0,
          ),
          filled: true,
          fillColor: VideoPlatformTheme.bgInput,
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(10),
            borderSide: BorderSide(color: VideoPlatformTheme.borderSubtle),
          ),
        ),
      ),
    );
    if (!mobile) return field;
    return Row(
      children: [
        Expanded(child: field),
        IconButton(
          key: const ValueKey('clip_toggle_tools'),
          tooltip: _showTools ? '收起工具' : '剪贴板工具与同步设置',
          onPressed: () {
            FocusScope.of(context).unfocus();
            setState(() => _showTools = !_showTools);
          },
          icon: Icon(
            _showTools ? Icons.expand_less_rounded : Icons.tune_rounded,
          ),
        ),
        if (widget.compactDialogMode && widget.onOpenFullWorkspace != null)
          IconButton(
            key: const ValueKey('clip_open_full_workspace_btn'),
            tooltip: '打开完整工作台',
            onPressed: widget.onOpenFullWorkspace,
            icon: const Icon(Icons.open_in_new_rounded),
          ),
        if (widget.compactDialogMode)
          IconButton(
            tooltip: '关闭',
            onPressed: () => Navigator.of(context).pop(),
            icon: const Icon(Icons.close_rounded),
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _mesh,
      builder: (context, _) => LayoutBuilder(builder: (context, constraints) {
        final mobile = _useMobileClipboard(context);
        final short = mobile && constraints.maxHeight < 240;
        final all = _mesh.clipboardHistory;
        final filtered = _filterEntries(all);
        final peers = _mesh.peers;
        final onlinePeers = peers.where((p) => p.isOnline).toList();
        final activePullTarget =
            widget.selectedPeer ??
            (onlinePeers.isNotEmpty ? onlinePeers.first : null);

        final pinnedCount = all.where((e) => e.isPinned).length;
        final fileFolderCount = all.where((e) => e.isFileOrFolder).length;
        final textCount = all.where((e) => e.kind == 'text').length;
        final linkCount = all.where((e) => e.isLink).length;
        final imageCount = all.where((e) => e.isImage).length;
        final remoteCount = all.where((e) => e.isFromRemote).length;
        final activeTransfers = all.where((e) => e.isTransferring).toList();
        final autoFileCapMb = _mesh.clipboardAutoSyncMaxFileMb;
        final autoFileCapLabel =
            autoFileCapMb <= 0 ? '自动传文件: 不限' : '自动传文件 ≤ ${autoFileCapMb}MB';

        final filterSpecs = <({String key, String label, IconData icon})>[
          (
            key: 'all',
            label: '全部 (${all.length})',
            icon: Icons.all_inbox_rounded,
          ),
          (
            key: 'pinned',
            label: '收藏固定 ($pinnedCount)',
            icon: Icons.star_rounded,
          ),
          (
            key: 'file',
            label: '文件/文件夹 ($fileFolderCount)',
            icon: Icons.folder_zip_outlined,
          ),
          (
            key: 'text',
            label: '文本 ($textCount)',
            icon: Icons.notes_rounded,
          ),
          (
            key: 'link',
            label: '链接/流地址 ($linkCount)',
            icon: Icons.link_rounded,
          ),
          (
            key: 'image',
            label: '图片 ($imageCount)',
            icon: Icons.image_outlined,
          ),
          (
            key: 'remote',
            label: '远端推入 ($remoteCount)',
            icon: Icons.move_to_inbox_rounded,
          ),
        ];

        Widget buildTools() => Container(
              padding: const EdgeInsets.fromLTRB(14, 10, 14, 10),
              decoration: BoxDecoration(
                color: VideoPlatformTheme.bgElevated,
                border: Border(
                  bottom: BorderSide(color: VideoPlatformTheme.borderSubtle),
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Wrap(
                    spacing: 10,
                    runSpacing: 8,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      // Real-Time Bidirectional Sync Switch Pill
                      TvInkWell(
                        key: const ValueKey('clip_autosync_switch'),
                        borderRadius: BorderRadius.circular(20),
                        onTap: () {
                          _mesh.setClipboardAutoSyncEnabled(
                            !_mesh.clipboardAutoSyncEnabled,
                          );
                        },
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 11,
                            vertical: 5,
                          ),
                          decoration: BoxDecoration(
                            color:
                                _mesh.clipboardAutoSyncEnabled
                                    ? const Color(
                                      0xFF22C55E,
                                    ).withValues(alpha: 0.16)
                                    : VideoPlatformTheme.bgInput,
                            borderRadius: BorderRadius.circular(20),
                            border: Border.all(
                              color:
                                  _mesh.clipboardAutoSyncEnabled
                                      ? const Color(0xFF22C55E)
                                      : VideoPlatformTheme.borderSubtle,
                            ),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                _mesh.clipboardAutoSyncEnabled
                                    ? Icons.sync_rounded
                                    : Icons.sync_disabled_rounded,
                                size: 15,
                                color:
                                    _mesh.clipboardAutoSyncEnabled
                                        ? const Color(0xFF22C55E)
                                        : VideoPlatformTheme.textMuted,
                              ),
                              const SizedBox(width: 6),
                              Text(
                                _mesh.clipboardAutoSyncEnabled
                                    ? '实时双向同步：开启'
                                    : '实时双向同步：已暂停',
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w700,
                                  color:
                                      _mesh.clipboardAutoSyncEnabled
                                          ? const Color(0xFF22C55E)
                                          : VideoPlatformTheme.textSecondary,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),

                      // History Limit Selector
                      PopupMenuButton<int>(
                        key: const ValueKey('clip_limit_selector'),
                        tooltip: '设置历史保留条数上限（收藏项不受影响）',
                        onSelected: (v) => _mesh.setClipboardHistoryLimit(v),
                        itemBuilder:
                            (_) => [
                              for (final lim in const [50, 100, 200, 500])
                                PopupMenuItem<int>(
                                  value: lim,
                                  child: Row(
                                    children: [
                                      Icon(
                                        _mesh.clipboardHistoryLimit == lim
                                            ? Icons.radio_button_checked_rounded
                                            : Icons.radio_button_off_rounded,
                                        size: 16,
                                        color: VideoPlatformTheme.accent,
                                      ),
                                      const SizedBox(width: 8),
                                      Text('保留最近 $lim 条记录'),
                                    ],
                                  ),
                                ),
                            ],
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 5,
                          ),
                          decoration: BoxDecoration(
                            color: VideoPlatformTheme.bgInput,
                            borderRadius: BorderRadius.circular(16),
                            border: Border.all(
                              color: VideoPlatformTheme.borderSubtle,
                            ),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                Icons.history_toggle_off_rounded,
                                size: 14,
                                color: VideoPlatformTheme.textSecondary,
                              ),
                              const SizedBox(width: 5),
                              Text(
                                '上限 ${_mesh.clipboardHistoryLimit} 条',
                                style: TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w600,
                                  color: VideoPlatformTheme.textPrimary,
                                ),
                              ),
                              const Icon(Icons.arrow_drop_down, size: 15),
                            ],
                          ),
                        ),
                      ),

                      // Auto-Sync Max File Size Selector
                      PopupMenuButton<int>(
                        key: const ValueKey('clip_file_autosync_cap_selector'),
                        tooltip:
                            '系统复制文件/文件夹时自动实时传输的体积上限（手动推送与拖拽不受限）',
                        onSelected:
                            (v) => _mesh.setClipboardAutoSyncMaxFileMb(v),
                        itemBuilder:
                            (_) => [
                              for (final cap in const [
                                (mb: 0, label: '自动实时同步文件：不限大小 (默认推荐)'),
                                (mb: 100, label: '自动实时同步文件 ≤ 100 MB'),
                                (mb: 500, label: '自动实时同步文件 ≤ 500 MB'),
                                (mb: 20, label: '自动实时同步文件 ≤ 20 MB'),
                              ])
                                PopupMenuItem<int>(
                                  value: cap.mb,
                                  child: Row(
                                    children: [
                                      Icon(
                                        autoFileCapMb == cap.mb
                                            ? Icons.radio_button_checked_rounded
                                            : Icons.radio_button_off_rounded,
                                        size: 16,
                                        color: VideoPlatformTheme.accent,
                                      ),
                                      const SizedBox(width: 8),
                                      Text(cap.label),
                                    ],
                                  ),
                                ),
                            ],
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 5,
                          ),
                          decoration: BoxDecoration(
                            color: VideoPlatformTheme.bgInput,
                            borderRadius: BorderRadius.circular(16),
                            border: Border.all(
                              color: VideoPlatformTheme.borderSubtle,
                            ),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                Icons.drive_folder_upload_rounded,
                                size: 14,
                                color: VideoPlatformTheme.textSecondary,
                              ),
                              const SizedBox(width: 5),
                              Text(
                                autoFileCapLabel,
                                style: TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w600,
                                  color: VideoPlatformTheme.textPrimary,
                                ),
                              ),
                              const Icon(Icons.arrow_drop_down, size: 15),
                            ],
                          ),
                        ),
                      ),

                      FilledButton.tonalIcon(
                        key: const ValueKey('clip_capture_local_btn'),
                        onPressed: _busyCapturing ? null : _handleCaptureLocal,
                        icon: const Icon(
                          Icons.content_paste_search_rounded,
                          size: 15,
                        ),
                        label: Text(_busyCapturing ? '捕获中...' : '捕获本机剪贴板'),
                      ),

                      if (!kIsWeb) ...[
                        OutlinedButton.icon(
                          key: const ValueKey('clip_add_files_btn'),
                          onPressed:
                              () => _handlePickAndAddFiles(
                                directoriesOnly: false,
                              ),
                          icon: const Icon(Icons.attach_file_rounded, size: 15),
                          label: const Text('添加文件'),
                        ),
                        OutlinedButton.icon(
                          key: const ValueKey('clip_add_folder_btn'),
                          onPressed:
                              () =>
                                  _handlePickAndAddFiles(directoriesOnly: true),
                          icon: const Icon(
                            Icons.create_new_folder_outlined,
                            size: 15,
                          ),
                          label: const Text('添加文件夹'),
                        ),
                      ],

                      if (activePullTarget != null)
                        OutlinedButton.icon(
                          key: const ValueKey('clip_pull_peer_btn'),
                          onPressed:
                              _busyPulling
                                  ? null
                                  : () => _handlePullFromPeer(activePullTarget),
                          icon: const Icon(Icons.download_rounded, size: 15),
                          label: Text(
                            _busyPulling
                                ? '拉取中...'
                                : '拉取「${activePullTarget.deviceName}」',
                          ),
                        ),

                      OutlinedButton.icon(
                        key: const ValueKey('clip_add_manual_btn'),
                        onPressed: () => _showCreateOrEditTextDialog(),
                        icon: const Icon(Icons.post_add_rounded, size: 15),
                        label: const Text('新建片段'),
                      ),

                      if (all.any((e) => !e.isPinned))
                        TextButton.icon(
                          key: const ValueKey('clip_clear_unpinned_btn'),
                          onPressed: () async {
                            final cleared =
                                await _mesh.clearUnpinnedClipboardHistory();
                            _showHud('已清空 $cleared 条未收藏剪贴板记录');
                          },
                          icon: Icon(
                            Icons.cleaning_services_rounded,
                            size: 15,
                            color: VideoPlatformTheme.danger,
                          ),
                          label: Text(
                            '清空未收藏',
                            style: TextStyle(color: VideoPlatformTheme.danger),
                          ),
                        ),
                    ],
                  ),

                  const SizedBox(height: 8),

                  // Per-Device Whitelist Chips Strip
                  if (peers.isEmpty)
                    Row(
                      children: [
                        Icon(
                          Icons.info_outline_rounded,
                          size: 14,
                          color: VideoPlatformTheme.textMuted,
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            '暂未发现在线互联设备 · 本机剪贴板历史仍自动记录，同局域网或同跨网配对码设备上线后即自动双向实时互通',
                            style: TextStyle(
                              fontSize: 11.5,
                              color: VideoPlatformTheme.textMuted,
                            ),
                          ),
                        ),
                      ],
                    )
                  else
                    Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(
                          '互通授权设备 (${onlinePeers.length} 在线):',
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w700,
                            color: VideoPlatformTheme.textSecondary,
                          ),
                        ),
                        for (final p in peers)
                          Builder(
                            builder: (_) {
                              final allowed = _mesh
                                  .isPeerAllowedForClipboardSync(p.deviceId);
                              return TvInkWell(
                                key: ValueKey('clip_peer_allow_${p.deviceId}'),
                                borderRadius: BorderRadius.circular(14),
                                onTap: () {
                                  _mesh.setPeerClipboardSyncAllowed(
                                    p.deviceId,
                                    !allowed,
                                  );
                                },
                                child: Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 9,
                                    vertical: 3.5,
                                  ),
                                  decoration: BoxDecoration(
                                    color:
                                        allowed
                                            ? VideoPlatformTheme.accent
                                                .withValues(alpha: 0.14)
                                            : VideoPlatformTheme.bgInput,
                                    borderRadius: BorderRadius.circular(14),
                                    border: Border.all(
                                      color:
                                          allowed
                                              ? VideoPlatformTheme.accent
                                                  .withValues(alpha: 0.65)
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
                                          color:
                                              p.isOnline
                                                  ? const Color(0xFF22C55E)
                                                  : Colors.grey,
                                          shape: BoxShape.circle,
                                        ),
                                      ),
                                      const SizedBox(width: 5),
                                      Icon(
                                        _platformIcon(p.platform),
                                        size: 13,
                                        color:
                                            allowed
                                                ? VideoPlatformTheme.accent
                                                : VideoPlatformTheme.textMuted,
                                      ),
                                      const SizedBox(width: 4),
                                      Flexible(
                                        child: Text(
                                          '${p.deviceName} (${p.isLanReachable ? "内网" : "跨网"})',
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: 11.5,
                                            fontWeight: FontWeight.w600,
                                            color:
                                                allowed
                                                    ? VideoPlatformTheme
                                                        .textPrimary
                                                    : VideoPlatformTheme
                                                        .textMuted,
                                          ),
                                        ),
                                      ),
                                      const SizedBox(width: 4),
                                      Icon(
                                        allowed
                                            ? Icons.check_circle_rounded
                                            : Icons.block_rounded,
                                        size: 13,
                                        color:
                                            allowed
                                                ? VideoPlatformTheme.accent
                                                : VideoPlatformTheme.textMuted,
                                      ),
                                    ],
                                  ),
                                ),
                              );
                            },
                          ),
                      ],
                    ),
                ],
              ),
            );

        return Stack(
          children: [
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
            if (widget.compactDialogMode && !mobile)
              Container(
                padding: const EdgeInsets.fromLTRB(16, 12, 10, 10),
                decoration: BoxDecoration(
                  color: VideoPlatformTheme.bgElevated,
                  borderRadius: const BorderRadius.vertical(
                    top: Radius.circular(18),
                  ),
                  border: Border(
                    bottom: BorderSide(color: VideoPlatformTheme.borderSubtle),
                  ),
                ),
                child: Row(
                  children: [
                    Icon(
                      Icons.content_paste_go_rounded,
                      color: VideoPlatformTheme.accent,
                      size: 20,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        '跨设备剪贴板实时互通 & 历史管理',
                        style: TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w800,
                          color: VideoPlatformTheme.textPrimary,
                        ),
                      ),
                    ),
                    if (widget.onOpenFullWorkspace != null)
                      TextButton.icon(
                        key: const ValueKey('clip_open_full_workspace_btn'),
                        onPressed: widget.onOpenFullWorkspace,
                        icon: const Icon(Icons.open_in_new_rounded, size: 15),
                        label: const Text('打开完整工作台'),
                      ),
                    IconButton(
                      visualDensity: VisualDensity.compact,
                      tooltip: '关闭',
                      onPressed: () => Navigator.of(context).pop(),
                      icon: const Icon(Icons.close_rounded, size: 19),
                    ),
                  ],
                ),
              ),

            if (!mobile) buildTools(),

            // Search & Filter Pills Bar
            Container(
              padding: mobile
                  ? const EdgeInsets.fromLTRB(10, 4, 6, 6)
                  : const EdgeInsets.fromLTRB(14, 8, 14, 8),
              decoration: BoxDecoration(
                color: VideoPlatformTheme.bgCard,
                border: Border(
                  bottom: BorderSide(color: VideoPlatformTheme.borderSubtle),
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _buildHistorySearch(context, mobile: mobile),
                  if (!short) ...[
                  const SizedBox(height: 8),
                  SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: [
                        for (final spec in filterSpecs)
                          Padding(
                            padding: const EdgeInsets.only(right: 6),
                            child: TvInkWell(
                              key: ValueKey('clip_filter_${spec.key}'),
                              borderRadius: BorderRadius.circular(14),
                              onTap: () {
                                _updateFilter(category: spec.key);
                              },
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                  vertical: 4.5,
                                ),
                                decoration: BoxDecoration(
                                  color:
                                      _filterCategory == spec.key
                                          ? VideoPlatformTheme.accent
                                          : VideoPlatformTheme.bgElevated,
                                  borderRadius: BorderRadius.circular(14),
                                  border: Border.all(
                                    color:
                                        _filterCategory == spec.key
                                            ? VideoPlatformTheme.accent
                                            : VideoPlatformTheme.borderSubtle,
                                  ),
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(
                                      spec.icon,
                                      size: 13,
                                      color:
                                          _filterCategory == spec.key
                                              ? Colors.black
                                              : VideoPlatformTheme
                                                  .textSecondary,
                                    ),
                                    const SizedBox(width: 4),
                                    Text(
                                      spec.label,
                                      style: TextStyle(
                                        fontSize: 11.5,
                                        fontWeight: FontWeight.w700,
                                        color:
                                            _filterCategory == spec.key
                                                ? Colors.black
                                                : VideoPlatformTheme
                                                    .textPrimary,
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
                  ],
                ],
              ),
            ),

            if (mobile && _showTools)
              ConstrainedBox(
                constraints: BoxConstraints(maxHeight: constraints.maxHeight * .42),
                child: SingleChildScrollView(primary: false, child: buildTools()),
              ),

            // Drag-and-Drop File & Folder Quick Drop Strip
            if (!kIsWeb && !mobile)
              Container(
                key: const ValueKey('clip_drop_zone_banner'),
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 7,
                ),
                decoration: BoxDecoration(
                  color:
                      _mesh.isClipboardDragHovering
                          ? VideoPlatformTheme.accent.withValues(alpha: 0.16)
                          : VideoPlatformTheme.bgElevated.withValues(
                            alpha: 0.65,
                          ),
                  border: Border(
                    bottom: BorderSide(
                      color:
                          _mesh.isClipboardDragHovering
                              ? VideoPlatformTheme.accent
                              : VideoPlatformTheme.borderSubtle,
                    ),
                  ),
                ),
                child: Row(
                  children: [
                    Icon(
                      Icons.drive_folder_upload_rounded,
                      size: 16,
                      color: VideoPlatformTheme.accent,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        '支持直接将文件 / 文件夹 / 图片拖入此窗口，或在访达/资源管理器按 Cmd+C / Ctrl+C 自动同步；也可从下方卡片「按住拖出」直接拖到桌面或其它应用',
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11.3,
                          color: VideoPlatformTheme.textSecondary,
                        ),
                      ),
                    ),
                  ],
                ),
              ),

            // Optional Transient HUD Banner
            if (_hudMessage != null)
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 6,
                ),
                color:
                    _hudIsError
                        ? VideoPlatformTheme.danger.withValues(alpha: 0.16)
                        : const Color(0xFF22C55E).withValues(alpha: 0.16),
                child: Row(
                  children: [
                    Icon(
                      _hudIsError
                          ? Icons.error_outline_rounded
                          : Icons.check_circle_rounded,
                      size: 15,
                      color:
                          _hudIsError
                              ? VideoPlatformTheme.danger
                              : const Color(0xFF22C55E),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        _hudMessage!,
                        maxLines: mobile ? 2 : null,
                        overflow: mobile ? TextOverflow.ellipsis : null,
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: VideoPlatformTheme.textPrimary,
                        ),
                      ),
                    ),
                  ],
                ),
              ),

            // Active Clipboard Transfer Summary Banner (Real-Time Progress & Instant Cancel)
            if (activeTransfers.isNotEmpty &&
                !short &&
                !(mobile && _showTools && constraints.maxHeight < 400))
              Builder(
                builder: (_) {
                  final primary = activeTransfers.first;
                  final phaseTitle = _resolveClipboardPhaseTitle(primary);
                  final pctLabel =
                      primary.transferState == 'scanning'
                          ? '扫描中'
                          : '${(primary.transferProgress.clamp(0.0, 1.0) * 100).toStringAsFixed(0)}%';
                  final speedLabel = _formatTransferSpeed(
                    primary.transferSpeedBytesPerSec,
                  );
                  final etaLabel = _formatTransferEta(primary);
                  final itemTitle =
                      primary.fileItems.isNotEmpty
                          ? primary.fileItems.first.name
                          : (primary.text.length > 48
                              ? '${primary.text.substring(0, 48)}…'
                              : primary.text);
                  return Container(
                    key: const ValueKey('clip_active_transfer_banner'),
                    padding: const EdgeInsets.fromLTRB(14, 8, 12, 9),
                    decoration: BoxDecoration(
                      color: VideoPlatformTheme.accent.withValues(alpha: 0.11),
                      border: Border(
                        bottom: BorderSide(
                          color: VideoPlatformTheme.accent.withValues(
                            alpha: 0.42,
                          ),
                        ),
                      ),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Icon(
                              primary.transferState == 'packing' ||
                                      primary.transferState == 'extracting'
                                  ? Icons.archive_outlined
                                  : Icons.sync_rounded,
                              size: 16,
                              color: VideoPlatformTheme.accent,
                            ),
                            const SizedBox(width: 7),
                            Expanded(
                              child: Text(
                                activeTransfers.length > 1
                                    ? '[$itemTitle 等 ${activeTransfers.length} 项] $phaseTitle'
                                    : '[$itemTitle] $phaseTitle',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w700,
                                  color: VideoPlatformTheme.textPrimary,
                                ),
                              ),
                            ),
                            if (!mobile && speedLabel.isNotEmpty) ...[
                              const SizedBox(width: 8),
                              Text(
                                speedLabel,
                                style: TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w700,
                                  color: VideoPlatformTheme.accent,
                                ),
                              ),
                            ],
                            if (!mobile && etaLabel.isNotEmpty) ...[
                              const SizedBox(width: 8),
                              Text(
                                etaLabel,
                                style: TextStyle(
                                  fontSize: 11,
                                  color: VideoPlatformTheme.textSecondary,
                                ),
                              ),
                            ],
                            const SizedBox(width: 8),
                            Text(
                              pctLabel,
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w800,
                                color: VideoPlatformTheme.accent,
                              ),
                            ),
                            const SizedBox(width: 8),
                            TextButton.icon(
                              key: ValueKey('clip_banner_cancel_${primary.id}'),
                              style: TextButton.styleFrom(
                                visualDensity: VisualDensity.compact,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                  vertical: 2,
                                ),
                                foregroundColor: VideoPlatformTheme.danger,
                              ),
                              onPressed:
                                  () => _mesh.cancelClipboardEntryTransfer(
                                    primary.id,
                                  ),
                              icon: const Icon(Icons.cancel_outlined, size: 14),
                              label: const Text(
                                '取消',
                                style: TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 5),
                        ClipRRect(
                          borderRadius: BorderRadius.circular(4),
                          child: LinearProgressIndicator(
                            minHeight: 5,
                            value:
                                primary.transferState == 'scanning'
                                    ? null
                                    : primary.transferProgress.clamp(0.01, 0.99),
                            color: VideoPlatformTheme.accent,
                            backgroundColor: VideoPlatformTheme.bgInput,
                          ),
                        ),
                      ],
                    ),
                  );
                },
              ),

            // Main Clipboard History Cards Stream
            Expanded(
              child:
                  filtered.isEmpty
                      ? Center(
                        child: SingleChildScrollView(
                          padding: const EdgeInsets.all(20),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                Icons.content_paste_off_rounded,
                                size: 46,
                                color: VideoPlatformTheme.textMuted,
                              ),
                              const SizedBox(height: 10),
                              Text(
                                all.isEmpty
                                    ? '暂无剪贴板历史记录'
                                    : '没有匹配当前筛选条件的剪贴板记录',
                                style: TextStyle(
                                  fontSize: 14.5,
                                  fontWeight: FontWeight.w700,
                                  color: VideoPlatformTheme.textPrimary,
                                ),
                              ),
                              const SizedBox(height: 6),
                              Text(
                                all.isEmpty
                                    ? (mobile
                                        ? '复制内容后可在这里查看，也可以在工具中添加文件或新建片段'
                                        : '在任意软件或文件管理器复制文字、链接、截图、文件或文件夹后会自动捕获并同步，也可直接将文件/文件夹拖入此处，或点击上方「添加文件 / 添加文件夹」')
                                    : '可尝试清除搜索关键词或切换至「全部」分类',
                                textAlign: TextAlign.center,
                                style: TextStyle(
                                  fontSize: 12,
                                  color: VideoPlatformTheme.textSecondary,
                                  height: 1.45,
                                ),
                              ),
                            ],
                          ),
                        ),
                      )
                      : ListView.separated(
                        key: const ValueKey('clip_history_list'),
                        controller: _listScrollCtrl,
                        keyboardDismissBehavior: mobile
                            ? ScrollViewKeyboardDismissBehavior.onDrag
                            : ScrollViewKeyboardDismissBehavior.manual,
                        padding: EdgeInsets.all(mobile ? 8 : 14),
                        itemCount: filtered.length,
                        separatorBuilder: (_, __) => SizedBox(height: mobile ? 6 : 10),
                        itemBuilder: (ctx, index) {
                          final entry = filtered[index];
                          return _buildClipboardHistoryCard(
                            entry,
                            mobile: mobile,
                            onlinePeers: onlinePeers,
                          );
                        },
                      ),
            ),
          ],
        ),
        if (_mesh.isClipboardDragHovering)
          Positioned.fill(
            key: const ValueKey('clipboard_file_drag_overlay'),
            child: IgnorePointer(
              child: Container(
                margin: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.52),
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(
                    color: VideoPlatformTheme.accent,
                    width: 2.4,
                  ),
                ),
                alignment: Alignment.center,
                child: Container(
                  constraints: const BoxConstraints(maxWidth: 420),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 26,
                    vertical: 22,
                  ),
                  decoration: BoxDecoration(
                    color: VideoPlatformTheme.bgElevated,
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(color: VideoPlatformTheme.borderStrong),
                    boxShadow: [
                      BoxShadow(
                        color: Colors.black.withValues(alpha: 0.36),
                        blurRadius: 22,
                        offset: const Offset(0, 8),
                      ),
                    ],
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.drive_folder_upload_rounded,
                        size: 42,
                        color: VideoPlatformTheme.accent,
                      ),
                      const SizedBox(height: 10),
                      Text(
                        '松开鼠标加入跨设备剪贴板',
                        style: TextStyle(
                          fontSize: 16.5,
                          fontWeight: FontWeight.w800,
                          color: VideoPlatformTheme.textPrimary,
                        ),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        _mesh.clipboardAutoSyncEnabled && onlinePeers.isNotEmpty
                            ? '自动支持文件、嵌套文件夹与图片，并将实时传输至 ${onlinePeers.length} 台在线设备'
                            : '自动支持文件、嵌套文件夹与图片，写入剪贴板历史并支持一键推送至其它设备',
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontSize: 12.2,
                          color: VideoPlatformTheme.textSecondary,
                          height: 1.4,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ],
      );
      }),
    );
  }

  Widget _buildCardTransferStatusPanel(
    PeerClipboardEntry entry, {
    required List<PeerDeviceNode> onlinePeers,
  }) {
    if (entry.isTransferring) {
      final phaseTitle = _resolveClipboardPhaseTitle(entry);
      final isIndeterminate = entry.transferState == 'scanning';
      final pctText =
          isIndeterminate
              ? '扫描中'
              : '${(entry.transferProgress.clamp(0.0, 1.0) * 100).toStringAsFixed(0)}%';
      final speedText = _formatTransferSpeed(entry.transferSpeedBytesPerSec);
      final etaText = _formatTransferEta(entry);
      final totalBytes =
          entry.transferTotalBytes > 0
              ? entry.transferTotalBytes
              : entry.byteSize;
      final bytesMetric =
          totalBytes > 0
              ? (entry.transferredBytes > 0
                  ? '${_PeerMeshScreenState._formatBytes(entry.transferredBytes)} / ${_PeerMeshScreenState._formatBytes(totalBytes)}'
                  : '总大小 ${_PeerMeshScreenState._formatBytes(totalBytes)}')
              : '';
      final totalFiles =
          entry.totalFilesToProcess > 0
              ? entry.totalFilesToProcess
              : entry.totalFileCount;
      final filesMetric =
          (totalFiles > 1 || entry.hasDirectory)
              ? (entry.processedFiles > 0
                  ? '文件 ${entry.processedFiles} / $totalFiles'
                  : '共 $totalFiles 个文件')
              : '';
      final metaParts = <String>[
        if (bytesMetric.isNotEmpty) bytesMetric,
        if (filesMetric.isNotEmpty) filesMetric,
        if (speedText.isNotEmpty) speedText,
        if (etaText.isNotEmpty) etaText,
      ];

      final IconData phaseIcon = switch (entry.transferState) {
        'scanning' => Icons.manage_search_rounded,
        'packing' => Icons.folder_zip_rounded,
        'extracting' => Icons.unarchive_rounded,
        _ =>
          entry.isFromRemote
              ? Icons.downloading_rounded
              : Icons.upload_rounded,
      };

      return Container(
        key: ValueKey('peer_clip_transfer_panel_${entry.id}'),
        margin: const EdgeInsets.only(top: 8),
        padding: const EdgeInsets.fromLTRB(10, 8, 8, 8),
        decoration: BoxDecoration(
          color: VideoPlatformTheme.accent.withValues(alpha: 0.09),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(
            color: VideoPlatformTheme.accent.withValues(alpha: 0.35),
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(phaseIcon, size: 15, color: VideoPlatformTheme.accent),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    phaseTitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11.8,
                      fontWeight: FontWeight.w700,
                      color: VideoPlatformTheme.textPrimary,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Text(
                  pctText,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w800,
                    color: VideoPlatformTheme.accent,
                  ),
                ),
                const SizedBox(width: 6),
                TextButton.icon(
                  key: ValueKey('peer_clip_cancel_${entry.id}'),
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 7,
                      vertical: 2,
                    ),
                    minimumSize: Size.zero,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    foregroundColor: VideoPlatformTheme.danger,
                  ),
                  onPressed:
                      () => _mesh.cancelClipboardEntryTransfer(entry.id),
                  icon: const Icon(Icons.close_rounded, size: 13.5),
                  label: const Text(
                    '取消',
                    style: TextStyle(
                      fontSize: 11.3,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            ClipRRect(
              borderRadius: BorderRadius.circular(4),
              child: LinearProgressIndicator(
                key: ValueKey('peer_clip_progress_${entry.id}'),
                minHeight: 6,
                value:
                    isIndeterminate
                        ? null
                        : entry.transferProgress.clamp(0.01, 0.99),
                color: VideoPlatformTheme.accent,
                backgroundColor: VideoPlatformTheme.bgCard,
              ),
            ),
            if (metaParts.isNotEmpty) ...[
              const SizedBox(height: 5),
              Text(
                metaParts.join(' · '),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  color: VideoPlatformTheme.textSecondary,
                ),
              ),
            ],
          ],
        ),
      );
    }

    if (entry.transferState == 'failed' || entry.transferState == 'cancelled') {
      final isCancelled = entry.transferState == 'cancelled';
      final statusColor =
          isCancelled ? const Color(0xFFF59E0B) : VideoPlatformTheme.danger;
      final statusMsg =
          (entry.transferError ?? '').trim().isNotEmpty
              ? entry.transferError!.trim()
              : (isCancelled ? '已取消传输' : '传输失败');
      return Container(
        key: ValueKey('peer_clip_transfer_panel_${entry.id}'),
        margin: const EdgeInsets.only(top: 8),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: statusColor.withValues(alpha: 0.11),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: statusColor.withValues(alpha: 0.38)),
        ),
        child: Row(
          children: [
            Icon(
              isCancelled
                  ? Icons.info_outline_rounded
                  : Icons.error_outline_rounded,
              size: 14.5,
              color: statusColor,
            ),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                statusMsg,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11.3,
                  fontWeight: FontWeight.w600,
                  color: statusColor,
                ),
              ),
            ),
            if (!entry.isFromRemote && onlinePeers.isNotEmpty)
              TextButton.icon(
                key: ValueKey('peer_clip_retry_${entry.id}'),
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 2,
                  ),
                  minimumSize: Size.zero,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                onPressed: () => _handlePushEntry(entry),
                icon: const Icon(Icons.refresh_rounded, size: 13.5),
                label: const Text(
                  '重试推送',
                  style: TextStyle(fontSize: 11.3, fontWeight: FontWeight.w700),
                ),
              ),
          ],
        ),
      );
    }

    return const SizedBox.shrink();
  }

  Widget _mobileEntryHeader(
    PeerClipboardEntry entry,
    IconData kindIcon,
    Color kindColor,
    bool expanded,
  ) {
    return Row(
      children: [
        Icon(kindIcon, size: 16, color: kindColor),
        const SizedBox(width: 6),
        Expanded(
          child: Text(
            entry.isFromRemote
                ? entry.sourceDeviceName
                : '本机 · ${entry.kindLabel}',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 12,
              color: VideoPlatformTheme.textSecondary,
            ),
          ),
        ),
        Text(
          _formatRelativeTime(entry.updatedAt),
          style: TextStyle(fontSize: 11, color: VideoPlatformTheme.textMuted),
        ),
        if (!expanded) ...[
          IconButton(
            key: ValueKey('peer_clip_copy_${entry.id}'),
            tooltip: '复制',
            visualDensity: VisualDensity.compact,
            onPressed:
                entry.isTransferring ? null : () => _handleCopyEntry(entry),
            icon: const Icon(Icons.copy_rounded, size: 18),
          ),
          IconButton(
            key: ValueKey('peer_clip_pin_${entry.id}'),
            tooltip: entry.isPinned ? '取消收藏固定' : '收藏固定',
            visualDensity: VisualDensity.compact,
            onPressed: () => _mesh.togglePinClipboardEntry(entry.id),
            icon: Icon(
              entry.isPinned ? Icons.star_rounded : Icons.star_border_rounded,
              size: 20,
              color: entry.isPinned ? const Color(0xFFFACC15) : null,
            ),
          ),
        ],
        IconButton(
          key: ValueKey('peer_clip_more_${entry.id}'),
          visualDensity: VisualDensity.compact,
          tooltip: expanded ? '收起详情' : '详情与更多操作',
          onPressed:
              () => setState(() {
                _expandedEntryId = expanded ? null : entry.id;
              }),
          icon: Icon(
            expanded ? Icons.expand_less_rounded : Icons.more_horiz_rounded,
          ),
        ),
      ],
    );
  }

  Widget _buildClipboardHistoryCard(
    PeerClipboardEntry entry, {
    required bool mobile,
    required List<PeerDeviceNode> onlinePeers,
  }) {
    final expanded = !mobile || _expandedEntryId == entry.id;
    final Color kindColor = switch (entry.kind) {
      'folder' => const Color(0xFFF59E0B),
      'files' => const Color(0xFF06B6D4),
      'file' => const Color(0xFF10B981),
      'image' => const Color(0xFFA855F7),
      'stream' => const Color(0xFFF59E0B),
      'url' => const Color(0xFF38BDF8),
      _ => VideoPlatformTheme.accent,
    };
    final IconData kindIcon = switch (entry.kind) {
      'folder' => Icons.folder_rounded,
      'files' => Icons.folder_copy_rounded,
      'file' => _fileExtensionIcon(
        entry.fileItems.isNotEmpty ? entry.fileItems.first.name : entry.text,
      ),
      'image' => Icons.image_rounded,
      'stream' => Icons.play_circle_outline_rounded,
      'url' => Icons.link_rounded,
      _ => Icons.notes_rounded,
    };

    // Zero synchronous disk I/O inside build(): use in-memory bytes or async Image.file decoding!
    final Uint8List? inMemImgBytes = entry.imageBytes;
    final List<String> localPaths =
        entry.isFileOrFolder
            ? <String>[
              for (final f in entry.fileItems)
                if ((f.localPath ?? '').trim().isNotEmpty) f.localPath!.trim(),
            ]
            : ((entry.imageFilePath ?? '').trim().isNotEmpty
                ? <String>[entry.imageFilePath!.trim()]
                : const <String>[]);
    final String? singleFilePreviewImgPath =
        (!kIsWeb &&
                entry.isFile &&
                entry.fileItems.length == 1 &&
                !entry.fileItems.first.isDirectory &&
                localPaths.isNotEmpty &&
                _isPreviewableImageFilePath(localPaths.first))
            ? localPaths.first
            : null;
    final String? diskImagePath =
        (!kIsWeb && entry.isImage && localPaths.isNotEmpty)
            ? localPaths.first
            : singleFilePreviewImgPath;
    final bool firstItemIsDirectory =
        entry.isFolder ||
        (entry.fileItems.isNotEmpty && entry.fileItems.first.isDirectory);
    final bool canDragOutToOs =
        !kIsWeb &&
        !entry.isTransferring &&
        ((entry.isFileOrFolder && localPaths.isNotEmpty) ||
            (entry.isImage &&
                ((inMemImgBytes != null && inMemImgBytes.isNotEmpty) ||
                    localPaths.isNotEmpty)));
    final bool exceedsUserAutoCap =
        !entry.isFromRemote &&
        entry.isFileOrFolder &&
        !entry.isTransferring &&
        entry.syncedToPeerNames.isEmpty &&
        _mesh.clipboardAutoSyncMaxFileMb > 0 &&
        entry.byteSize > _mesh.clipboardAutoSyncMaxFileMb * 1024 * 1024;
    final String cappedPreviewText =
        entry.text.length > 800
            ? '${entry.text.substring(0, 800)}…'
            : entry.text;

    return Container(
      key: ValueKey('peer_clip_card_${entry.id}'),
      padding: mobile
          ? const EdgeInsets.fromLTRB(10, 0, 6, 8)
          : const EdgeInsets.fromLTRB(13, 10, 13, 10),
      decoration: BoxDecoration(
        color: VideoPlatformTheme.bgElevated,
        borderRadius: BorderRadius.circular(13),
        border: Border.all(
          color:
              entry.isTransferring
                  ? VideoPlatformTheme.accent.withValues(alpha: 0.72)
                  : (entry.isPinned
                      ? VideoPlatformTheme.accent.withValues(alpha: 0.65)
                      : VideoPlatformTheme.borderSubtle),
          width: (entry.isPinned || entry.isTransferring) ? 1.3 : 1.0,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (mobile)
            _mobileEntryHeader(entry, kindIcon, kindColor, expanded),
          // Header Metadata Row
          if (expanded)
          Wrap(
            spacing: 7,
            runSpacing: 5,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                decoration: BoxDecoration(
                  color: kindColor.withValues(alpha: 0.15),
                  borderRadius: BorderRadius.circular(7),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(kindIcon, size: 12.5, color: kindColor),
                    const SizedBox(width: 3.5),
                    Text(
                      entry.kindLabel,
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                        color: kindColor,
                      ),
                    ),
                  ],
                ),
              ),
              if (entry.isPinned)
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 7,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: const Color(0xFFFACC15).withValues(alpha: 0.16),
                    borderRadius: BorderRadius.circular(7),
                  ),
                  child: const Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.star_rounded,
                        size: 12,
                        color: Color(0xFFFACC15),
                      ),
                      SizedBox(width: 2.5),
                      Text(
                        '已固定',
                        style: TextStyle(
                          fontSize: 10.5,
                          fontWeight: FontWeight.w700,
                          color: Color(0xFFFACC15),
                        ),
                      ),
                    ],
                  ),
                ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                decoration: BoxDecoration(
                  color:
                      entry.isFromRemote
                          ? const Color(0xFF38BDF8).withValues(alpha: 0.14)
                          : VideoPlatformTheme.bgInput,
                  borderRadius: BorderRadius.circular(7),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      entry.isFromRemote
                          ? Icons.download_done_rounded
                          : _platformIcon(entry.sourcePlatform),
                      size: 12,
                      color:
                          entry.isFromRemote
                              ? const Color(0xFF38BDF8)
                              : VideoPlatformTheme.textSecondary,
                    ),
                    const SizedBox(width: 3.5),
                    Flexible(
                      child: Text(
                        entry.isFromRemote
                            ? '来自 ${entry.sourceDeviceName}'
                            : '本机 · ${entry.sourceDeviceName}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          color:
                              entry.isFromRemote
                                  ? const Color(0xFF38BDF8)
                                  : VideoPlatformTheme.textSecondary,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              if (entry.syncedToPeerNames.isNotEmpty)
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 7,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: const Color(0xFF22C55E).withValues(alpha: 0.13),
                    borderRadius: BorderRadius.circular(7),
                  ),
                  child: Text(
                    '✓ 已同步至 ${entry.syncedToPeerNames.join("、")}',
                    style: const TextStyle(
                      fontSize: 10.5,
                      fontWeight: FontWeight.w600,
                      color: Color(0xFF22C55E),
                    ),
                  ),
                ),
              if (exceedsUserAutoCap)
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 7,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: const Color(0xFFF59E0B).withValues(alpha: 0.15),
                    borderRadius: BorderRadius.circular(7),
                  ),
                  child: const Text(
                    '超出自动同步上限 · 可点击推送',
                    style: TextStyle(
                      fontSize: 10.5,
                      fontWeight: FontWeight.w600,
                      color: Color(0xFFF59E0B),
                    ),
                  ),
                ),
              Text(
                [
                  if (entry.isImage && entry.resolutionLabel.isNotEmpty)
                    entry.resolutionLabel,
                  if (entry.isFolder) '含 ${entry.totalFileCount} 个文件',
                  if (entry.isMultiFiles)
                    '${entry.fileItems.length} 项 (${entry.totalFileCount} 个文件)',
                  if (!entry.isImage && !entry.isFileOrFolder)
                    '${entry.charCount} 字',
                  entry.formattedSize,
                  _formatRelativeTime(entry.updatedAt),
                ].join(' · '),
                style: TextStyle(
                  fontSize: 11,
                  color: VideoPlatformTheme.textMuted,
                ),
              ),
            ],
          ),

          if (expanded) const SizedBox(height: 8),

          // Body Preview (File/Folder Manifest OR Thumbnail Image OR Text/Code/Link Preview)
          if (entry.isFileOrFolder)
            Container(
              key: ValueKey('peer_clip_file_box_${entry.id}'),
              width: double.infinity,
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: VideoPlatformTheme.bgInput,
                borderRadius: BorderRadius.circular(9),
                border: Border.all(color: VideoPlatformTheme.borderSubtle),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            for (final fItem in (entry.fileItems.isNotEmpty
                                    ? entry.fileItems.take(4)
                                    : [
                                      PeerClipboardFileItem(
                                        name: entry.text,
                                        isDirectory: entry.isFolder,
                                        byteSize: entry.byteSize,
                                      ),
                                    ]))
                              Padding(
                                padding: const EdgeInsets.symmetric(
                                  vertical: 3,
                                ),
                                child: Row(
                                  children: [
                                    Icon(
                                      _fileExtensionIcon(
                                        fItem.name,
                                        isDirectory: fItem.isDirectory,
                                      ),
                                      size: 16,
                                      color:
                                          fItem.isDirectory
                                              ? const Color(0xFFF59E0B)
                                              : kindColor,
                                    ),
                                    const SizedBox(width: 7),
                                    Expanded(
                                      child: Text(
                                        fItem.name,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 12.5,
                                          fontWeight: FontWeight.w700,
                                          color: VideoPlatformTheme.textPrimary,
                                        ),
                                      ),
                                    ),
                                    const SizedBox(width: 8),
                                    Text(
                                      fItem.isDirectory
                                          ? '文件夹 · ${fItem.fileCount} 个文件'
                                          : _PeerMeshScreenState._formatBytes(
                                            fItem.byteSize,
                                          ),
                                      style: TextStyle(
                                        fontSize: 11,
                                        color: VideoPlatformTheme.textSecondary,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            if (entry.fileItems.length > 4)
                              Padding(
                                padding: const EdgeInsets.only(top: 3),
                                child: Text(
                                  '+ 另有 ${entry.fileItems.length - 4} 个文件/文件夹',
                                  style: TextStyle(
                                    fontSize: 11,
                                    fontWeight: FontWeight.w600,
                                    color: VideoPlatformTheme.textMuted,
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ),
                      if (singleFilePreviewImgPath != null &&
                          !entry.isTransferring) ...[
                        const SizedBox(width: 10),
                        TvInkWell(
                          borderRadius: BorderRadius.circular(7),
                          onTap: () => _showImageLightboxDialog(entry),
                          child: ClipRRect(
                            borderRadius: BorderRadius.circular(7),
                            child: Image.file(
                              File(singleFilePreviewImgPath),
                              width: 72,
                              height: 54,
                              cacheWidth: 180,
                              fit: BoxFit.cover,
                              gaplessPlayback: true,
                              errorBuilder: (_, __, ___) =>
                                  const SizedBox.shrink(),
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                  if (localPaths.isNotEmpty) ...[
                    const SizedBox(height: 5),
                    Text(
                      localPaths.length == 1
                          ? '本地路径：${localPaths.first}'
                          : '本地已就绪 ${localPaths.length} 项：${localPaths.first} 等',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 10.8,
                        color: VideoPlatformTheme.textMuted,
                      ),
                    ),
                  ],
                  _buildCardTransferStatusPanel(
                    entry,
                    onlinePeers: onlinePeers,
                  ),
                ],
              ),
            )
          else if (entry.isImage)
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                TvInkWell(
                  borderRadius: BorderRadius.circular(9),
                  onTap:
                      entry.isTransferring
                          ? null
                          : () => _showImageLightboxDialog(entry),
                  child: Container(
                    height: 132,
                    width: double.infinity,
                    decoration: BoxDecoration(
                      color: VideoPlatformTheme.bgInput,
                      borderRadius: BorderRadius.circular(9),
                      border: Border.all(
                        color: VideoPlatformTheme.borderSubtle,
                      ),
                    ),
                    clipBehavior: Clip.antiAlias,
                    alignment: Alignment.center,
                    child:
                        (inMemImgBytes != null && inMemImgBytes.isNotEmpty)
                            ? Image.memory(
                              inMemImgBytes,
                              cacheWidth: 520,
                              fit: BoxFit.contain,
                              gaplessPlayback: true,
                            )
                            : (diskImagePath != null
                                ? Image.file(
                                  File(diskImagePath),
                                  cacheWidth: 520,
                                  fit: BoxFit.contain,
                                  gaplessPlayback: true,
                                  errorBuilder:
                                      (_, __, ___) => Text(
                                        entry.isTransferring
                                            ? '正在接收高清图片...'
                                            : '图片缓存已清理',
                                        style: TextStyle(
                                          fontSize: 12,
                                          color: VideoPlatformTheme.textMuted,
                                        ),
                                      ),
                                )
                                : Text(
                                  entry.isTransferring
                                      ? '正在接收高清图片...'
                                      : '图片缓存已清理',
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: VideoPlatformTheme.textMuted,
                                  ),
                                )),
                  ),
                ),
                _buildCardTransferStatusPanel(entry, onlinePeers: onlinePeers),
              ],
            )
          else
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                TvInkWell(
                  borderRadius: BorderRadius.circular(8),
                  onTap:
                      entry.isTransferring
                          ? null
                          : () => _showCreateOrEditTextDialog(existing: entry),
                  child: Container(
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 8,
                    ),
                    decoration: BoxDecoration(
                      color: VideoPlatformTheme.bgInput,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Text(
                      cappedPreviewText,
                      maxLines: expanded ? 4 : 3,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12.5,
                        height: 1.42,
                        fontFamily:
                            (entry.isLink || cappedPreviewText.contains('\n'))
                                ? VideoPlatformTheme.monospaceFontFamily
                                : null,
                        fontFamilyFallback:
                            (entry.isLink || cappedPreviewText.contains('\n'))
                                ? VideoPlatformTheme.monospaceFontFallback
                                : null,
                        color:
                            entry.isLink
                                ? const Color(0xFF38BDF8)
                                : VideoPlatformTheme.textPrimary,
                      ),
                    ),
                  ),
                ),
                _buildCardTransferStatusPanel(entry, onlinePeers: onlinePeers),
              ],
            ),

          if (expanded) const SizedBox(height: 8),

          // Action Buttons Row
          if (expanded)
          Wrap(
            spacing: 8,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              FilledButton.tonalIcon(
                key: ValueKey('peer_clip_copy_${entry.id}'),
                style: FilledButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                ),
                onPressed:
                    entry.isTransferring ? null : () => _handleCopyEntry(entry),
                icon: const Icon(Icons.copy_rounded, size: 14),
                label: Text(
                  entry.isFolder
                      ? '复制文件夹'
                      : (entry.isFileOrFolder
                          ? '复制文件'
                          : (entry.isImage ? '复制图片' : '复制')),
                ),
              ),

              if (canDragOutToOs)
                Tooltip(
                  message:
                      '按住鼠标左键直接将${entry.kindLabel}拖出到桌面、访达/资源管理器、浏览器或聊天软件',
                  child: MouseRegion(
                    cursor: SystemMouseCursors.grab,
                    child: GestureDetector(
                      key: ValueKey('peer_clip_drag_out_${entry.id}'),
                      behavior: HitTestBehavior.opaque,
                      onPanStart: (_) => _handleStartOutboundFileDrag(entry),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 5,
                        ),
                        decoration: BoxDecoration(
                          color: kindColor.withValues(alpha: 0.12),
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(
                            color: kindColor.withValues(alpha: 0.55),
                          ),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.drag_indicator_rounded,
                              size: 14,
                              color: kindColor,
                            ),
                            const SizedBox(width: 3),
                            Text(
                              '按住拖出',
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w700,
                                color: kindColor,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),

              if (onlinePeers.length <= 1)
                OutlinedButton.icon(
                  key: ValueKey('peer_clip_push_${entry.id}'),
                  style: OutlinedButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                  ),
                  onPressed:
                      (onlinePeers.isEmpty || entry.isTransferring)
                          ? null
                          : () => _handlePushEntry(
                            entry,
                            targets: [onlinePeers.first],
                          ),
                  icon: const Icon(Icons.send_rounded, size: 13.5),
                  label: Text(
                    onlinePeers.isEmpty
                        ? '推送设备'
                        : '推至 ${onlinePeers.first.deviceName}',
                  ),
                )
              else
                PopupMenuButton<String>(
                  key: ValueKey('peer_clip_push_${entry.id}'),
                  enabled: !entry.isTransferring,
                  onSelected: (targetId) {
                    if (targetId == '__all__') {
                      _handlePushEntry(entry);
                    } else {
                      final match =
                          onlinePeers
                              .where((p) => p.deviceId == targetId)
                              .toList();
                      if (match.isNotEmpty) {
                        _handlePushEntry(entry, targets: match);
                      }
                    }
                  },
                  itemBuilder:
                      (_) => [
                        PopupMenuItem<String>(
                          value: '__all__',
                          child: Text(
                            '📡 推送给全部授权在线设备 (${onlinePeers.length})',
                          ),
                        ),
                        const PopupMenuDivider(),
                        for (final p in onlinePeers)
                          PopupMenuItem<String>(
                            value: p.deviceId,
                            child: Text('📲 仅推送给「${p.deviceName}」'),
                          ),
                      ],
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 5,
                    ),
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(
                        color: VideoPlatformTheme.borderStrong,
                      ),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.send_rounded,
                          size: 13.5,
                          color: VideoPlatformTheme.accent,
                        ),
                        const SizedBox(width: 5),
                        Text(
                          '推送设备 (${onlinePeers.length})',
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: VideoPlatformTheme.textPrimary,
                          ),
                        ),
                        const Icon(Icons.arrow_drop_down, size: 15),
                      ],
                    ),
                  ),
                ),

              if (entry.isFileOrFolder &&
                  localPaths.isNotEmpty &&
                  !entry.isTransferring &&
                  !kIsWeb) ...[
                OutlinedButton.icon(
                  key: ValueKey('peer_clip_open_${entry.id}'),
                  style: OutlinedButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                  ),
                  onPressed: () async {
                    final first = localPaths.first;
                    final isDir = Directory(first).existsSync();
                    if (isDir) {
                      await NativeUtilsChannelHub.revealOrOpenLocalPath(
                        first,
                        isDirectory: true,
                      );
                    } else {
                      await NativeUtilsChannelHub.openLocalFile(first);
                    }
                  },
                  icon: Icon(
                    firstItemIsDirectory
                        ? Icons.folder_open_rounded
                        : Icons.open_in_new_rounded,
                    size: 14,
                  ),
                  label: Text(firstItemIsDirectory ? '打开文件夹' : '打开'),
                ),
                OutlinedButton.icon(
                  key: ValueKey('peer_clip_reveal_${entry.id}'),
                  style: OutlinedButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                  ),
                  onPressed: () {
                    NativeUtilsChannelHub.revealOrOpenLocalPath(
                      localPaths.first,
                      isDirectory: false,
                    );
                  },
                  icon: const Icon(Icons.drive_file_move_outline, size: 14),
                  label: Text(
                    (!kIsWeb && Platform.isMacOS) ? '在访达显示' : '所在位置',
                  ),
                ),
              ],

              if (entry.isStreamLink)
                OutlinedButton.icon(
                  key: ValueKey('peer_clip_download_${entry.id}'),
                  style: OutlinedButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                  ),
                  onPressed: () async {
                    try {
                      final uri = Uri.tryParse(entry.text.trim());
                      final seg =
                          uri != null && uri.pathSegments.isNotEmpty
                              ? uri.pathSegments.last
                              : '剪贴板流媒体_${entry.id}';
                      await widget.appState.api.createDownloadTask(
                        url: entry.text.trim(),
                        name: seg.isEmpty ? '剪贴板流媒体' : seg,
                      );
                      _showHud('已加入下载工作台队列');
                    } catch (e) {
                      _showHud('添加下载失败：$e', isError: true);
                    }
                  },
                  icon: const Icon(Icons.download_for_offline_outlined, size: 14),
                  label: const Text('加入下载'),
                ),

              if (entry.isLink)
                OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                  ),
                  onPressed: () async {
                    final uri = Uri.tryParse(entry.text.trim());
                    if (uri != null) {
                      await launchUrl(
                        uri,
                        mode: LaunchMode.externalApplication,
                      );
                    }
                  },
                  icon: const Icon(Icons.open_in_new_rounded, size: 13.5),
                  label: const Text('打开链接'),
                ),

              if (entry.isImage && !kIsWeb)
                OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                  ),
                  onPressed: () => _handleSaveImageToLocal(entry),
                  icon: const Icon(Icons.save_alt_rounded, size: 14),
                  label: const Text('另存为'),
                ),

              if (!entry.isImage && !entry.isFileOrFolder)
                TextButton.icon(
                  key: ValueKey('peer_clip_edit_${entry.id}'),
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                  ),
                  onPressed:
                      () => _showCreateOrEditTextDialog(existing: entry),
                  icon: const Icon(Icons.edit_note_rounded, size: 15),
                  label: const Text('查看/编辑'),
                ),

              IconButton(
                key: ValueKey('peer_clip_pin_${entry.id}'),
                visualDensity: VisualDensity.compact,
                tooltip: entry.isPinned ? '取消收藏固定' : '收藏固定（防自动清理）',
                onPressed: () => _mesh.togglePinClipboardEntry(entry.id),
                icon: Icon(
                  entry.isPinned
                      ? Icons.star_rounded
                      : Icons.star_border_rounded,
                  size: 18,
                  color:
                      entry.isPinned
                          ? const Color(0xFFFACC15)
                          : VideoPlatformTheme.textSecondary,
                ),
              ),

              IconButton(
                key: ValueKey('peer_clip_del_${entry.id}'),
                visualDensity: VisualDensity.compact,
                tooltip: '删除此条记录',
                onPressed: () => _mesh.deleteClipboardEntry(entry.id),
                icon: Icon(
                  Icons.delete_outline_rounded,
                  size: 18,
                  color: VideoPlatformTheme.danger,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _PeerClipboardTextEditorDialog extends StatefulWidget {
  final String initialText;
  final bool isEditingExisting;
  final bool initialPushImmediately;

  const _PeerClipboardTextEditorDialog({
    required this.initialText,
    required this.isEditingExisting,
    required this.initialPushImmediately,
  });

  @override
  State<_PeerClipboardTextEditorDialog> createState() =>
      _PeerClipboardTextEditorDialogState();
}

class _PeerClipboardTextEditorDialogState
    extends State<_PeerClipboardTextEditorDialog> {
  static const int _kMaxEditableChars = 120000;
  late final bool _isOversizedReadOnly =
      widget.isEditingExisting && widget.initialText.length > _kMaxEditableChars;
  late final TextEditingController _ctrl = TextEditingController(
    text:
        _isOversizedReadOnly
            ? widget.initialText.substring(0, _kMaxEditableChars)
            : widget.initialText,
  );
  late bool _pushImmediately = widget.initialPushImmediately;

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: VideoPlatformTheme.bgCard,
      title: Text(
        widget.isEditingExisting ? '查看与编辑剪贴板内容' : '新建剪贴板文本 / 常用片段',
        style: TextStyle(
          fontSize: 15.5,
          fontWeight: FontWeight.w800,
          color: VideoPlatformTheme.textPrimary,
        ),
      ),
      content: SizedBox(
        width: 520,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (_isOversizedReadOnly)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Text(
                  '文本内容较大 (${widget.initialText.length} 字)，为保持界面流畅仅预览前 $_kMaxEditableChars 字；点击卡片「复制」可复制完整内容。',
                  style: TextStyle(
                    fontSize: 11.5,
                    color: VideoPlatformTheme.accent,
                  ),
                ),
              ),
            TextField(
              key: const ValueKey('clip_editor_textfield'),
              controller: _ctrl,
              readOnly: _isOversizedReadOnly,
              autofocus: !_isOversizedReadOnly,
              minLines: 5,
              maxLines: 12,
              style: TextStyle(
                fontSize: 13,
                height: 1.45,
                fontFamily: VideoPlatformTheme.monospaceFontFamily,
                fontFamilyFallback: VideoPlatformTheme.monospaceFontFallback,
                color: VideoPlatformTheme.textPrimary,
              ),
              decoration: InputDecoration(
                hintText: '输入或粘贴文本、代码片段、网址、流地址...',
                filled: true,
                fillColor: VideoPlatformTheme.bgInput,
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(10),
                ),
              ),
            ),
            if (!widget.isEditingExisting) ...[
              const SizedBox(height: 10),
              CheckboxListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                value: _pushImmediately,
                onChanged: (v) {
                  setState(() => _pushImmediately = v == true);
                },
                title: Text(
                  '保存后同时写入本机剪贴板并推送给在线设备',
                  style: TextStyle(
                    fontSize: 12.5,
                    color: VideoPlatformTheme.textSecondary,
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton.icon(
          key: const ValueKey('clip_editor_save_btn'),
          onPressed: () {
            final val = _ctrl.text;
            if (val.trim().isEmpty) return;
            Navigator.of(context).pop((
              text: val,
              pushImmediately: _pushImmediately,
            ));
          },
          icon: const Icon(Icons.check_rounded, size: 16),
          label: Text(widget.isEditingExisting ? '保存修改' : '保存片段'),
        ),
      ],
    );
  }
}
