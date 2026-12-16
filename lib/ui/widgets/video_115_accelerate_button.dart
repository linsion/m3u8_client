import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';

import '../../services/api_client.dart';
import '../../services/local_115_direct_service.dart';
import '../theme.dart';

class Video115AccelerateButton extends StatefulWidget {
  final ApiClient api;
  final String Function() downloadUrlBuilder;
  final List<String> Function()? fallbackUrlsBuilder;
  final String Function() videoNameBuilder;
  final Map<String, String> Function()? headersBuilder;
  final String? telegramAccountId;
  final Player? player;
  final String? selected115Url;
  final bool compact;
  final bool overlayStyle;
  final FocusNode? focusNode;
  final FocusNode? upFocusNode;
  final FocusNode? downFocusNode;
  final FocusNode? leftFocusNode;
  final FocusNode? rightFocusNode;
  final VoidCallback? onInteraction;
  final FutureOr<void> Function(Resolved115Stream) onResolved;

  const Video115AccelerateButton({
    super.key,
    required this.api,
    required this.downloadUrlBuilder,
    this.fallbackUrlsBuilder,
    required this.videoNameBuilder,
    this.headersBuilder,
    this.telegramAccountId,
    required this.player,
    this.selected115Url,
    this.compact = false,
    this.overlayStyle = true,
    this.focusNode,
    this.upFocusNode,
    this.downFocusNode,
    this.leftFocusNode,
    this.rightFocusNode,
    this.onInteraction,
    required this.onResolved,
  });

  @override
  State<Video115AccelerateButton> createState() =>
      _Video115AccelerateButtonState();
}

class _Video115AccelerateButtonState extends State<Video115AccelerateButton> {
  bool _isFocused = false;
  bool _confirmed115Playback = false;
  StreamSubscription<Duration>? _positionSub;

  @override
  void initState() {
    super.initState();
    _observe115Playback();
  }

  @override
  void didUpdateWidget(covariant Video115AccelerateButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.player != widget.player ||
        oldWidget.selected115Url != widget.selected115Url) {
      _observe115Playback();
    }
  }

  void _observe115Playback() {
    _positionSub?.cancel();
    _positionSub = null;
    _confirmed115Playback = false;
    final player = widget.player;
    final sourceUrl = widget.selected115Url;
    if (player == null || sourceUrl == null) return;

    bool hasStarted(Duration position) {
      final state = player.state;
      final playlist = state.playlist;
      if (playlist.index < 0 || playlist.index >= playlist.medias.length) {
        return false;
      }
      final media = playlist.medias[playlist.index];
      return media.uri == sourceUrl &&
          position > Duration.zero &&
          position != media.start &&
          !state.buffering;
    }

    _confirmed115Playback = hasStarted(player.state.position);
    if (_confirmed115Playback) return;
    _positionSub = player.stream.position.listen((position) {
      if (!mounted || !hasStarted(position)) return;
      _positionSub?.cancel();
      _positionSub = null;
      setState(() => _confirmed115Playback = true);
    });
  }

  @override
  void dispose() {
    _positionSub?.cancel();
    super.dispose();
  }

  Future<void> _handleTap() async {
    widget.onInteraction?.call();
    final svc = Local115DirectService.instance;
    await svc.ensureInitialized();

    if (!mounted) return;
    if (svc.isAccelerating) {
      svc.cancelAcceleration();
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('已取消 115 云端加速任务'),
          duration: Duration(seconds: 2),
        ),
      );
      return;
    }

    if (!svc.hasLocalCookie) {
      final loggedIn = await show115QuickLoginDialog(
        context: context,
        api: widget.api,
      );
      if (!loggedIn || !mounted) return;
    }

    final downloadUrl = widget.downloadUrlBuilder().trim();
    final fallbackUrls =
        widget.fallbackUrlsBuilder?.call() ?? const <String>[];
    if (downloadUrl.isEmpty && fallbackUrls.isEmpty) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('当前视频地址尚未就绪，请稍候再试')),
        );
      }
      return;
    }

    final videoName = widget.videoNameBuilder().trim();
    final headers = widget.headersBuilder?.call() ?? const <String, String>{};

    Future<void> applyStreamWhenReady(Resolved115Stream stream) async {
      if (!mounted) return;
      try {
        await widget.onResolved(stream);
      } catch (error) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('切换到 115 播放失败：$error')),
        );
      }
    }

    final resolved = await show115AccelerationProgressDialog(
      context: context,
      api: widget.api,
      downloadUrl: downloadUrl.isNotEmpty ? downloadUrl : fallbackUrls.first,
      fallbackDownloadUrls: fallbackUrls,
      videoName: videoName.isEmpty ? '视频资源' : videoName,
      headers: headers,
      telegramAccountId: widget.telegramAccountId,
      onBackgroundResolved: applyStreamWhenReady,
    );

    if (resolved != null && mounted) {
      await applyStreamWhenReady(resolved);
    }
  }

  @override
  Widget build(BuildContext context) {
    final svc = Local115DirectService.instance;
    return ListenableBuilder(
      listenable: svc,
      builder: (context, _) {
        final active = _confirmed115Playback;
        final running = svc.isAccelerating;
        final pct = (svc.progress.clamp(0.02, 1.0) * 100).round();
        final label = active
            ? '115 播放中'
            : (running
                ? (widget.compact ? '⚡加速$pct%' : '⚡ 115加速中 $pct%')
                : (widget.compact ? '⚡115加速' : '⚡ 115加速播放'));

        final isDarkTheme = VideoPlatformTheme.isDark;
        final useDarkSurface = widget.overlayStyle || isDarkTheme;

        final Color bgColor;
        final Color borderColor;
        final Color fgColor;
        final Color iconColor;

        if (active) {
          bgColor = const Color(0xFF10B981).withValues(
            alpha: useDarkSurface
                ? (_isFocused ? 0.38 : 0.28)
                : (_isFocused ? 0.24 : 0.14),
          );
          borderColor = useDarkSurface
              ? const Color(0xFF34D399)
              : const Color(0xFF059669);
          fgColor = useDarkSurface
              ? const Color(0xFF6EE7B7)
              : const Color(0xFF047857);
          iconColor = fgColor;
        } else if (_isFocused) {
          bgColor = Color.lerp(
            useDarkSurface ? const Color(0xFF172030) : VideoPlatformTheme.bgCard,
            VideoPlatformTheme.accent,
            0.55,
          )!;
          borderColor = VideoPlatformTheme.tvFocusBorderColor;
          fgColor = Colors.white;
          iconColor = VideoPlatformTheme.tvFocusBorderColor;
        } else if (running) {
          bgColor = widget.overlayStyle
              ? const Color(0xCC0F172A)
              : VideoPlatformTheme.accent.withValues(
                  alpha: isDarkTheme ? 0.20 : 0.12,
                );
          borderColor = VideoPlatformTheme.accent;
          fgColor = widget.overlayStyle
              ? Colors.white
              : (isDarkTheme ? Colors.white : VideoPlatformTheme.textPrimary);
          iconColor = VideoPlatformTheme.accent;
        } else {
          bgColor = widget.overlayStyle
              ? const Color(0xAA000000)
              : (isDarkTheme
                  ? VideoPlatformTheme.bgElevated
                  : VideoPlatformTheme.bgInput);
          borderColor = widget.overlayStyle
              ? Colors.white.withValues(alpha: 0.24)
              : VideoPlatformTheme.borderStrong;
          fgColor = widget.overlayStyle
              ? Colors.white
              : VideoPlatformTheme.textPrimary;
          iconColor = widget.overlayStyle
              ? const Color(0xFFFBBF24)
              : VideoPlatformTheme.accent;
        }

        return Focus(
          focusNode: widget.focusNode,
          onFocusChange: (f) {
            if (mounted) setState(() => _isFocused = f);
            if (f) {
              widget.onInteraction?.call();
              if (VideoPlatformTheme.isTvMode) {
                WidgetsBinding.instance.addPostFrameCallback((_) {
                  if (!mounted || !_isFocused) return;
                  try {
                    Scrollable.ensureVisible(
                      context,
                      alignmentPolicy:
                          ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
                      duration: const Duration(milliseconds: 110),
                    );
                    Scrollable.ensureVisible(
                      context,
                      alignmentPolicy:
                          ScrollPositionAlignmentPolicy.keepVisibleAtStart,
                      duration: const Duration(milliseconds: 110),
                    );
                  } catch (_) {}
                });
              }
            }
          },
          onKeyEvent: (node, event) {
            if (event is! KeyDownEvent) return KeyEventResult.ignored;
            final key = event.logicalKey;
            if (key == LogicalKeyboardKey.select ||
                key == LogicalKeyboardKey.enter ||
                key == LogicalKeyboardKey.numpadEnter ||
                key == LogicalKeyboardKey.space ||
                key == LogicalKeyboardKey.gameButtonA) {
              _handleTap();
              return KeyEventResult.handled;
            }
            if (key == LogicalKeyboardKey.arrowUp &&
                widget.upFocusNode != null) {
              widget.upFocusNode!.requestFocus();
              return KeyEventResult.handled;
            }
            if (key == LogicalKeyboardKey.arrowDown &&
                widget.downFocusNode != null) {
              widget.downFocusNode!.requestFocus();
              return KeyEventResult.handled;
            }
            if (key == LogicalKeyboardKey.arrowLeft &&
                widget.leftFocusNode != null) {
              widget.leftFocusNode!.requestFocus();
              return KeyEventResult.handled;
            }
            if (key == LogicalKeyboardKey.arrowRight &&
                widget.rightFocusNode != null) {
              widget.rightFocusNode!.requestFocus();
              return KeyEventResult.handled;
            }
            return KeyEventResult.ignored;
          },
          child: ExcludeFocus(
            excluding: true,
            child: Tooltip(
            message: active
                ? '当前视频来自 115 网盘 (MP4 直连)'
                : (running
                    ? '正在下载并转码 MP4 上传至 115（点击可取消加速）'
                    : '先由服务器下载并转为 MP4 上传至 115 网盘，再从 115 直连播放'),
            child: Material(
              color: Colors.transparent,
              child: InkWell(
                canRequestFocus: false,
                borderRadius: BorderRadius.circular(18),
                onTap: _handleTap,
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 140),
                  padding: EdgeInsets.symmetric(
                    horizontal: widget.compact ? 8 : 11,
                    vertical: widget.compact ? 4 : 5.5,
                  ),
                  decoration: BoxDecoration(
                    color: bgColor,
                    borderRadius: BorderRadius.circular(18),
                    border: Border.all(
                      color: borderColor,
                      width: 1.0,
                    ),
                    boxShadow: _isFocused
                        ? [
                            BoxShadow(
                              color: VideoPlatformTheme.tvFocusBorderColor
                                  .withValues(alpha: 0.40),
                              blurRadius: 10,
                              spreadRadius: 0.5,
                            ),
                          ]
                        : null,
                  ),
                  foregroundDecoration: _isFocused
                      ? BoxDecoration(
                          borderRadius: BorderRadius.circular(18),
                          border: Border.all(
                            color: VideoPlatformTheme.tvFocusBorderColor,
                            width: 2.2,
                          ),
                        )
                      : null,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        active
                            ? Icons.cloud_done_rounded
                            : Icons.bolt_rounded,
                        size: widget.compact ? 13 : 14,
                        color: iconColor,
                      ),
                      const SizedBox(width: 4),
                      Flexible(
                        fit: FlexFit.loose,
                        child: Text(
                          label,
                          maxLines: 1,
                          softWrap: false,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: widget.compact ? 11 : 12,
                            height: 1.15,
                            fontWeight: FontWeight.w600,
                            color: fgColor,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          ),
        );
      },
    );
  }
}

/// Shows the interactive 115 QR Code / Cookie Login dialog directly inside any player or screen.
/// Returns `true` if login succeeded.
Future<bool> show115QuickLoginDialog({
  required BuildContext context,
  ApiClient? api,
}) async {
  final svc = Local115DirectService.instance;
  await svc.ensureInitialized();
  if (!context.mounted) return false;

  final res = await showDialog<bool>(
    context: context,
    builder: (_) => _QuickLogin115Dialog(api: api),
  );
  return res == true;
}

class _QuickLogin115Dialog extends StatefulWidget {
  final ApiClient? api;

  const _QuickLogin115Dialog({
    this.api,
  });

  @override
  State<_QuickLogin115Dialog> createState() => _QuickLogin115DialogState();
}

class _QuickLogin115DialogState extends State<_QuickLogin115Dialog> {
  final TextEditingController _cookieCtrl = TextEditingController();
  String _statusText = '正在获取 115 官方扫码二维码...';
  String _imageUrl = '';
  int _activeQrFlowId = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_startQrFlow(forceRefresh: false));
  }

  @override
  void dispose() {
    _activeQrFlowId++;
    _cookieCtrl.dispose();
    super.dispose();
  }

  Future<void> _startQrFlow({required bool forceRefresh}) async {
    final flowId = ++_activeQrFlowId;
    final svc = Local115DirectService.instance;
    if (mounted && (_imageUrl.isEmpty || forceRefresh)) {
      setState(() {
        _statusText = '正在获取 115 官方扫码二维码...';
        if (forceRefresh) {
          _imageUrl = '';
        }
      });
    }
    try {
      final session = await svc.startQrCodeSession(forceRefresh: forceRefresh);
      if (!mounted || flowId != _activeQrFlowId) return;
      const initialPrompt = '请使用手机 115 网盘 App 扫描二维码（确认后将自动完成登录）';
      if (_imageUrl != session.imageUrl || _statusText != initialPrompt) {
        setState(() {
          _imageUrl = session.imageUrl;
          _statusText = initialPrompt;
        });
      }

      // Poll calmly every 2.5s for up to 5 minutes (120 attempts) without refreshing the QR code
      for (var i = 0; i < 120; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 2500));
        if (!mounted || flowId != _activeQrFlowId) break;
        final poll = await svc.pollQrCodeStatus(
          uid: session.uid,
          time: session.time,
          sign: session.sign,
          syncToServerApi: widget.api,
        );
        if (!mounted || flowId != _activeQrFlowId) break;
        if (_statusText != poll.message) {
          setState(() {
            _statusText = poll.message;
          });
        }
        if (poll.status == 2 && poll.cookie != null) {
          svc.invalidateCachedQrSession();
          if (mounted) {
            Navigator.of(context).pop(true);
          }
          break;
        } else if (poll.status < 0) {
          svc.invalidateCachedQrSession();
          break;
        }
      }
    } catch (e) {
      if (mounted && flowId == _activeQrFlowId) {
        setState(() {
          _statusText = '获取 115 二维码失败：$e';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final svc = Local115DirectService.instance;
    final mqSize = MediaQuery.sizeOf(context);
    final isMobile = mqSize.width < 600 || mqSize.height < 500;
    final qrBoxSize = mqSize.height < 440 ? 136.0 : (isMobile ? 168.0 : 200.0);
    return AlertDialog(
      scrollable: true,
      backgroundColor: VideoPlatformTheme.bgElevated,
      insetPadding: EdgeInsets.symmetric(
        horizontal: isMobile ? 14 : 40,
        vertical: isMobile ? 10 : 24,
      ),
      title: Row(
        children: [
          Icon(Icons.bolt_rounded, color: VideoPlatformTheme.accent, size: 20),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              isMobile
                  ? '登录 115 开启云端加速直连播放'
                  : '登录 115 网盘开启「云端下载 + 本地直连 115 播放」',
              style: TextStyle(
                fontSize: isMobile ? 14 : 15,
                fontWeight: FontWeight.w600,
                color: VideoPlatformTheme.textPrimary,
              ),
            ),
          ),
        ],
      ),
      content: SizedBox(
        width: isMobile ? mqSize.width : 480,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              '先由服务器高速下载资源并上传至 115 网盘，再由本地客户端直接请求 115 国内 CDN 高速播放',
              style: TextStyle(
                fontSize: isMobile ? 11.5 : 12.5,
                color: VideoPlatformTheme.textSecondary,
              ),
            ),
            SizedBox(height: isMobile ? 10 : 16),
            Container(
              width: qrBoxSize,
              height: qrBoxSize,
              padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: _imageUrl.isNotEmpty
                    ? Image.network(
                        _imageUrl,
                        key: ValueKey<String>(_imageUrl),
                        gaplessPlayback: true,
                        fit: BoxFit.contain,
                        errorBuilder: (_, __, ___) => const Center(
                          child: Icon(
                            Icons.qr_code_2_rounded,
                            size: 64,
                            color: Colors.black54,
                          ),
                        ),
                      )
                    : const Center(
                        child: CircularProgressIndicator(),
                      ),
              ),
              const SizedBox(height: 12),
              Text(
                _statusText,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: VideoPlatformTheme.accent,
                ),
              ),
              const SizedBox(height: 8),
              TextButton.icon(
                onPressed: () => _startQrFlow(forceRefresh: true),
                icon: const Icon(Icons.refresh_rounded, size: 16),
                label: const Text('刷新二维码'),
              ),
              const Divider(height: 24),
              Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  '或者直接粘贴 115 浏览器 Cookie (包含 UID, CID, SEID)：',
                  style: TextStyle(
                    fontSize: 12,
                    color: VideoPlatformTheme.textSecondary,
                  ),
                ),
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _cookieCtrl,
                      style: TextStyle(
                        fontSize: 12.5,
                        color: VideoPlatformTheme.textPrimary,
                      ),
                      decoration: InputDecoration(
                        hintText: 'UID=...; CID=...; SEID=...',
                        hintStyle: TextStyle(
                          color: VideoPlatformTheme.textMuted,
                        ),
                        isDense: true,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    onPressed: () async {
                      final raw = _cookieCtrl.text.trim();
                      if (raw.isEmpty) return;
                      await svc.saveCookie(
                        raw,
                        syncToServerApi: widget.api,
                      );
                      if (svc.hasLocalCookie && context.mounted) {
                        Navigator.of(context).pop(true);
                      }
                    },
                    child: const Text('保存并启用'),
                  ),
                ],
              ),
            ],
          ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text('关闭'),
        ),
      ],
    );
  }
}

/// Runs the "Server Download -> Convert to MP4 -> Upload to 115 -> Local 115 Direct MP4 Play" pipeline
/// while displaying a live progress dialog. Continues uninterrupted until completion unless the user
/// explicitly clicks "取消加速" (even if the user hides the dialog to run in the background).
Future<Resolved115Stream?> show115AccelerationProgressDialog({
  required BuildContext context,
  required ApiClient api,
  required String downloadUrl,
  List<String> fallbackDownloadUrls = const [],
  required String videoName,
  Map<String, String> headers = const {},
  String? telegramAccountId,
  FutureOr<void> Function(Resolved115Stream)? onBackgroundResolved,
}) async {
  final svc = Local115DirectService.instance;
  String? pipelineError;
  bool dialogActive = true;
  bool backgroundedByUser = false;
  bool cancelledByUser = false;
  bool started = false;
  bool finished = false;

  final out = await showDialog<Resolved115Stream?>(
    context: context,
    barrierDismissible: false,
    builder: (dialogCtx) {
      if (!started) {
        started = true;
        WidgetsBinding.instance.addPostFrameCallback((_) async {
          if (cancelledByUser) return;
          Resolved115Stream? resolved;
          try {
            resolved = await svc.run115CloudAccelerationPipeline(
              api: api,
              downloadUrl: downloadUrl,
              fallbackDownloadUrls: fallbackDownloadUrls,
              videoName: videoName,
              headers: headers,
              telegramAccountId: telegramAccountId,
              onError: (error) => pipelineError = error,
            );
          } catch (error) {
            pipelineError = '115 加速失败：$error';
          }
          finished = true;
          if (dialogActive && dialogCtx.mounted) {
            Navigator.of(dialogCtx).pop(resolved);
          } else if (backgroundedByUser && !cancelledByUser) {
            if (resolved != null && onBackgroundResolved != null) {
              await onBackgroundResolved(resolved);
            } else if (pipelineError != null && context.mounted) {
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(content: Text(pipelineError!)),
              );
            }
          }
        });
      }
      return PopScope(
        canPop: false,
        child: ListenableBuilder(
          listenable: svc,
          builder: (ctx, _) {
            final mqSize = MediaQuery.sizeOf(ctx);
            final isMobile = mqSize.width < 600 || mqSize.height < 500;
            final isDark = VideoPlatformTheme.isDark;
            final pct =
                (svc.progress.clamp(0.02, 1.0) * 100).toStringAsFixed(0);
            return AlertDialog(
              scrollable: true,
              backgroundColor: VideoPlatformTheme.bgElevated,
              insetPadding: EdgeInsets.symmetric(
                horizontal: isMobile ? 14 : 40,
                vertical: isMobile ? 10 : 24,
              ),
              title: Row(
                children: [
                  SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(
                      strokeWidth: 2.2,
                      color: VideoPlatformTheme.accent,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      svc.stageTitle.isEmpty
                          ? '⚡ 正在准备 115 云端加速播放...'
                          : svc.stageTitle,
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                        color: VideoPlatformTheme.textPrimary,
                      ),
                    ),
                  ),
                  Text(
                    '$pct%',
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.bold,
                      color: VideoPlatformTheme.accent,
                    ),
                  ),
                ],
              ),
              content: SizedBox(
                width: isMobile ? mqSize.width : 440,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    ClipRRect(
                      borderRadius: BorderRadius.circular(6),
                      child: LinearProgressIndicator(
                        value: svc.progress.clamp(0.03, 1.0),
                        minHeight: 8,
                        backgroundColor: isDark
                            ? Colors.white12
                            : VideoPlatformTheme.borderStrong
                                .withValues(alpha: 0.45),
                        valueColor: AlwaysStoppedAnimation<Color>(
                          VideoPlatformTheme.accent,
                        ),
                      ),
                    ),
                    const SizedBox(height: 12),
                    Text(
                      svc.detailText.isEmpty ? videoName : svc.detailText,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12.5,
                        color: VideoPlatformTheme.textSecondary,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        Icon(
                          Icons.folder_special_rounded,
                          size: 14,
                          color: VideoPlatformTheme.accent,
                        ),
                        const SizedBox(width: 5),
                        Expanded(
                          child: Text(
                            '115 存放目录：/${svc.targetFolderName}（自动转为 MP4 后播放）',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11.5,
                              color: VideoPlatformTheme.textMuted,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              actions: [
                if (onBackgroundResolved != null)
                  TextButton(
                    onPressed: () {
                      backgroundedByUser = true;
                      dialogActive = false;
                      Navigator.of(dialogCtx).pop(null);
                    },
                    child: Text(
                      '后台继续',
                      style: TextStyle(color: VideoPlatformTheme.textSecondary),
                    ),
                  ),
                TextButton.icon(
                  onPressed: () {
                    cancelledByUser = true;
                    dialogActive = false;
                    if (!finished && svc.isAccelerating) {
                      svc.cancelAcceleration();
                    }
                    Navigator.of(dialogCtx).pop(null);
                  },
                  style: TextButton.styleFrom(
                    foregroundColor: VideoPlatformTheme.danger,
                  ),
                  icon: const Icon(Icons.close_rounded, size: 16),
                  label: const Text('取消加速'),
                ),
              ],
            );
          },
        ),
      );
    },
  );

  dialogActive = false;
  if (cancelledByUser && !finished && svc.isAccelerating) {
    svc.cancelAcceleration();
  }
  if (!backgroundedByUser && pipelineError != null && context.mounted) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(pipelineError!)),
    );
  }
  return out;
}

/// Ensures either the local client or the backend server is logged into 115 Cloud Drive,
/// prompting `show115QuickLoginDialog` if neither is logged in.
Future<bool> ensure115AuthenticatedForDownload({
  required BuildContext context,
  required ApiClient api,
}) async {
  final svc = Local115DirectService.instance;
  await svc.ensureInitialized();
  if (svc.hasLocalCookie) return true;
  if (await svc.syncCookieFromServerIfNeeded(api)) return true;

  try {
    final status = await api.fetch115Status();
    if (status['logged_in'] == true ||
        (status['Id'] != null && status['Id'].toString().isNotEmpty) ||
        (status['user_id'] != null &&
            status['user_id'].toString().isNotEmpty) ||
        (status['uid'] != null && status['uid'].toString().isNotEmpty)) {
      return true;
    }
  } catch (_) {}

  if (!kIsWeb && Platform.environment.containsKey('FLUTTER_TEST')) {
    return true;
  }

  if (!context.mounted) return false;
  return show115QuickLoginDialog(context: context, api: api);
}

/// Unified UI helper for "115云下载":
/// Checks 115 login status, submits the download/upload to 115 Cloud Drive (`submit115CloudDownload`),
/// and optionally shows a SnackBar feedback toast (suppressed when `showSnackBar == false`, e.g. in Telegram).
Future<({bool ok, String message, String? taskId})> trigger115CloudDownload({
  required BuildContext context,
  required ApiClient api,
  required String downloadUrl,
  required String fileName,
  Map<String, String> headers = const {},
  String? telegramAccountId,
  String? telegramByteStreamUrl,
  Map<String, dynamic>? videoContext,
  String? localFilePath,
  Uint8List? rawBytes,
  bool showSnackBar = true,
  void Function(int sent, int total, double speed)? onUploadProgress,
}) async {
  final authed = await ensure115AuthenticatedForDownload(
    context: context,
    api: api,
  );
  if (!authed) {
    return (ok: false, message: '未登录 115 网盘账号', taskId: null);
  }
  try {
    final res = await Local115DirectService.instance.submit115CloudDownload(
      api: api,
      downloadUrl: downloadUrl,
      fileName: fileName,
      headers: headers,
      telegramAccountId: telegramAccountId,
      telegramByteStreamUrl: telegramByteStreamUrl,
      videoContext: videoContext,
      localFilePath: localFilePath,
      rawBytes: rawBytes,
      onUploadProgress: onUploadProgress,
    );
    if (showSnackBar && context.mounted) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            duration: const Duration(seconds: 2),
            content: Text('☁️ ${res.message}'),
          ),
        );
    }
    return res;
  } catch (e) {
    final errMsg = '115云下载失败：$e';
    if (showSnackBar && context.mounted) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(content: Text('⚠️ $errMsg')),
        );
    }
    return (ok: false, message: errMsg, taskId: null);
  }
}
