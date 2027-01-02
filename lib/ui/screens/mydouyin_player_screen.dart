import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show FontFeature, ImageFilter;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

import '../../models/mydouyin_models.dart';
import '../../services/mydouyin_service.dart';
import '../../state/app_state.dart';
import '../theme.dart';
import '../widgets/cloud_music_player.dart';
import '../widgets/tv_ink_well.dart';
import '../widgets/video_download_speed_badge.dart';

/// Detail & playback screen for MyDouyin video, live stream, audio, and photo
/// posts (`图文`). Reuses `m3u8_client`'s built-in `media_kit` pipeline.
class MyDouyinPlayerScreen extends StatefulWidget {
  final AppState appState;
  final MyDouyinService service;
  final MyDouyinMediaCard card;
  final String? directStreamUrl;
  final String? directDanmakuEndpoint;
  final List<MyDouyinMediaCard> playlist;
  final int initialPlaylistIndex;
  final bool? initialImmersive;
  final Future<List<MyDouyinMediaCard>> Function()? onLoadMore;
  final bool testSkipPlayerInit;
  @visibleForTesting
  final Stream<bool>? testCompletedStream;

  const MyDouyinPlayerScreen({
    super.key,
    required this.appState,
    required this.service,
    required this.card,
    this.directStreamUrl,
    this.directDanmakuEndpoint,
    this.playlist = const [],
    this.initialPlaylistIndex = -1,
    this.initialImmersive,
    this.onLoadMore,
    this.testSkipPlayerInit = false,
    this.testCompletedStream,
  });

  @override
  State<MyDouyinPlayerScreen> createState() => _MyDouyinPlayerScreenState();
}

class _MyDouyinPlayerScreenState extends State<MyDouyinPlayerScreen> {
  Player? _player;
  VideoController? _videoController;
  Future<void>? _nativePlayerConfigFuture;
  bool _useSoftwareDecode = false;

  StreamSubscription<Duration>? _posSub;
  StreamSubscription<Duration>? _durSub;
  StreamSubscription<bool>? _playingSub;
  StreamSubscription<bool>? _completedSub;
  Timer? _progressTimer;
  Timer? _danmakuTickTimer;
  WebSocket? _liveDanmakuWs;

  late List<MyDouyinMediaCard> _playlist;
  int _playlistIndex = -1;
  bool _playlistHasMore = false;
  bool _loadingMorePlaylist = false;
  Future<List<MyDouyinMediaCard>>? _loadMorePlaylistFuture;
  bool _isCompleted = false;
  late bool _isImmersiveMode;
  bool _verticalFillCover = false;
  bool _verticalDescExpanded = false;
  final FocusNode _verticalFocusNode = FocusNode(debugLabel: 'ImmersiveRoot');
  final FocusScopeNode _hudFocusScopeNode =
      FocusScopeNode(debugLabel: 'ImmersiveHudScope');
  final FocusNode _followActionFocusNode =
      FocusNode(debugLabel: 'ImmersiveFollowAction');
  final FocusNode _likeActionFocusNode =
      FocusNode(debugLabel: 'ImmersiveLikeAction');
  final FocusNode _commentActionFocusNode =
      FocusNode(debugLabel: 'ImmersiveCommentAction');
  final FocusNode _collectActionFocusNode =
      FocusNode(debugLabel: 'ImmersiveCollectAction');
  final FocusNode _episodesActionFocusNode =
      FocusNode(debugLabel: 'ImmersiveEpisodesAction');
  final FocusNode _shareActionFocusNode =
      FocusNode(debugLabel: 'ImmersiveShareAction');
  final FocusNode _downloadActionFocusNode =
      FocusNode(debugLabel: 'ImmersiveDownloadAction');
  final FocusNode _topBackFocusNode = FocusNode(debugLabel: 'ImmersiveTopBack');
  bool _buttonSelectMode = false;
  bool _pendingFocusInitialHudButton = false;
  Timer? _confirmLongPressTimer;
  bool _confirmKeyHeld = false;
  bool _confirmLongPressFired = false;
  bool _activatingViaShortConfirm = false;
  Timer? _seekOsdTimer;
  int _seekAccumSeconds = 0;
  Duration? _seekPreviewTarget;
  String _remoteNoticeText = '';
  Timer? _remoteNoticeTimer;
  static const Duration _confirmLongPressDuration = Duration(milliseconds: 500);
  DateTime _lastWheelSwitchAt = DateTime.fromMillisecondsSinceEpoch(0);
  double _wheelDeltaAccum = 0;
  bool _controlsVisible = true;
  Timer? _controlsHideTimer;
  bool _autoNextEpisode = true;
  bool _autoAdvancingEpisode = false;
  Timer? _autoNextTimer;
  bool _showSystemStatus = true;
  Timer? _statusClockTimer;
  String _currentTimeText = '';
  int _batteryLevel = -1;
  bool _batteryCharging = false;
  static const MethodChannel _tvPlatformChannel =
      MethodChannel('com.linsion.m3u8_client/tv_platform');

  MyDouyinMediaCard? _activeCard;
  MyDouyinDetail? _detail;
  MyDouyinPlaySession? _session;
  MyDouyinPlayActions _actions = const MyDouyinPlayActions();

  bool _loadingDetail = true;
  bool _loadingStream = false;
  String _errorMessage = '';

  String _selectedRouteId = '';
  int _selectedEpisodeIndex = 0;
  String _selectedQualityId = '';
  String _selectedAudioTrackId = '';

  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  bool _isPlaying = false;
  bool _isFullscreen = false;
  double _playbackRate = 1.0;
  double _videoVolume = GlobalVideoVolumeController.instance.effectiveVolume;
  bool _videoMuted = GlobalVideoVolumeController.instance.isMuted;

  // Danmaku state
  bool _danmakuEnabled = true;
  List<MyDouyinDanmakuItem> _vodDanmaku = const [];
  final List<_ActiveDanmaku> _activeDanmaku = [];
  int _lastDanmakuCursorIdx = 0;
  int _lastDanmakuLane = 0;
  int _danmakuSeq = 0;

  // Subtitle state
  String _selectedSubtitleId = '';
  List<MyDouyinSubtitleCue> _subtitleCues = const [];
  String _currentSubtitleText = '';

  // Photo post state
  int _photoIndex = 0;
  final PageController _photoPageController = PageController();

  // Comments & live chat & skip segments
  int _sideTabIndex = 0; // 0 = episodes/related, 1 = comments
  List<MyDouyinComment> _comments = const [];
  bool _loadingComments = false;
  bool _commentsCanPost = false;
  String _commentsCursor = '';
  bool _commentsHasMore = false;
  final Map<String, String> _translatedComments = {};
  final TextEditingController _commentInputCtrl = TextEditingController();
  final TextEditingController _liveChatCtrl = TextEditingController();
  bool _sendingComment = false;
  bool _sendingLiveChat = false;
  final Set<String> _skippedSegmentIds = {};
  final ValueNotifier<int> _commentsVersion = ValueNotifier<int>(0);
  bool _isH5eEncryptedCctv = false;
  bool _h5eBannerDismissed = false;

  @override
  void initState() {
    super.initState();
    _activeCard = widget.card;
    final initSrc = widget.card.source.toLowerCase();
    _isImmersiveMode = widget.initialImmersive ??
        (widget.directStreamUrl == null &&
            !widget.card.isLive &&
            (widget.card.isVertical ||
                initSrc == 'douyin' ||
                initSrc == 'tiktok' ||
                initSrc == 'hongguo'));
    _playlist = widget.playlist.isNotEmpty
        ? List<MyDouyinMediaCard>.from(widget.playlist)
        : [widget.card];
    _playlistIndex = widget.initialPlaylistIndex >= 0 &&
            widget.initialPlaylistIndex < _playlist.length
        ? widget.initialPlaylistIndex
        : _playlist.indexWhere(
            (c) => c.source == widget.card.source && c.id == widget.card.id,
          );
    _playlistHasMore = widget.onLoadMore != null;
    if (!widget.testSkipPlayerInit) {
      unawaited(CloudMusicController.stopAllBackgroundAudioForVideo());
      if (widget.appState.miniPlayerSession != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) widget.appState.closeMiniPlayer();
        });
      }
      _initPlayer();
    } else if (widget.testCompletedStream != null) {
      _completedSub = widget.testCompletedStream!.listen((completed) {
        if (completed) _handlePlaybackCompleted();
      });
    }
    _progressTimer = Timer.periodic(
      const Duration(seconds: 15),
      (_) => unawaited(_reportCurrentProgress()),
    );
    _danmakuTickTimer = Timer.periodic(
      const Duration(milliseconds: 250),
      (_) => _tickDanmaku(),
    );
    _updateClockText();
    GlobalVideoVolumeController.instance.addListener(_onGlobalVolumeChanged);
    if (!Platform.environment.containsKey('FLUTTER_TEST')) {
      unawaited(_refreshBatteryStatus());
      _statusClockTimer = Timer.periodic(const Duration(seconds: 30), (_) {
        if (!mounted) return;
        _updateClockText();
        unawaited(_refreshBatteryStatus());
      });
    }
    if (widget.directStreamUrl != null && widget.directStreamUrl!.isNotEmpty) {
      unawaited(_openDirectStream(widget.directStreamUrl!));
    } else {
      unawaited(_loadDetailAndAutoPlay(widget.card));
      _prefetchMoreIfNearEnd();
    }
    HardwareKeyboard.instance.addHandler(_handleHardwareKey);
  }

  void _initPlayer() {
    try {
      final player = Player(
        configuration: PlayerConfiguration(
          bufferSize: (Platform.isAndroid || Platform.isIOS)
              ? 64 * 1024 * 1024
              : 128 * 1024 * 1024,
        ),
      );
      final controller = VideoController(
        player,
        configuration: VideoControllerConfiguration(
          hwdec: Platform.isAndroid ? 'mediacodec-copy' : null,
          enableHardwareAcceleration: true,
        ),
      );
      _player = player;
      _videoController = controller;
      _nativePlayerConfigFuture = _configureNativePlayer(
        player,
        softwareOnly: _useSoftwareDecode,
      );
      GlobalVideoVolumeController.instance.attachVideoPlayer(player);

      _posSub = player.stream.position.listen((pos) {
        if (!mounted) return;
        _position = pos;
        _updateSubtitleForPosition(pos);
        _checkAutoSkipSegments(pos);
        setState(() {});
      });
      _durSub = player.stream.duration.listen((dur) {
        if (!mounted) return;
        _duration = dur;
        setState(() {});
      });
      _playingSub = player.stream.playing.listen((playing) {
        if (!mounted) return;
        _isPlaying = playing;
        if (playing && _isCompleted) {
          _isCompleted = false;
        }
        if (playing) {
          _scheduleControlsAutoHide();
        } else {
          _controlsHideTimer?.cancel();
          _controlsVisible = true;
        }
        setState(() {});
      });
      _completedSub = player.stream.completed.listen((completed) {
        if (!mounted || !completed) return;
        _handlePlaybackCompleted();
      });
    } catch (e) {
      _errorMessage = '播放器初始化失败：$e';
    }
  }

  @override
  void dispose() {
    GlobalVideoVolumeController.instance.removeListener(_onGlobalVolumeChanged);
    HardwareKeyboard.instance.removeHandler(_handleHardwareKey);
    _progressTimer?.cancel();
    _danmakuTickTimer?.cancel();
    _controlsHideTimer?.cancel();
    _autoNextTimer?.cancel();
    _statusClockTimer?.cancel();
    _confirmLongPressTimer?.cancel();
    _seekOsdTimer?.cancel();
    _remoteNoticeTimer?.cancel();
    unawaited(_reportCurrentProgress(flush: true));
    unawaited(_closeLiveDanmaku());
    if (_session != null && _session!.sessionId.isNotEmpty) {
      unawaited(widget.service.closePlay(_session!.sessionId));
    }
    _posSub?.cancel();
    _durSub?.cancel();
    _playingSub?.cancel();
    _completedSub?.cancel();
    _verticalFocusNode.dispose();
    _hudFocusScopeNode.dispose();
    _followActionFocusNode.dispose();
    _likeActionFocusNode.dispose();
    _commentActionFocusNode.dispose();
    _collectActionFocusNode.dispose();
    _episodesActionFocusNode.dispose();
    _shareActionFocusNode.dispose();
    _downloadActionFocusNode.dispose();
    _topBackFocusNode.dispose();
    _commentsVersion.dispose();
    _photoPageController.dispose();
    _commentInputCtrl.dispose();
    _liveChatCtrl.dispose();
    final player = _player;
    if (player != null) {
      GlobalVideoVolumeController.instance.detachVideoPlayer(player);
      unawaited(player.dispose());
    }
    super.dispose();
  }

  Future<void> _configureNativePlayer(
    Player target, {
    required bool softwareOnly,
    bool isLive = false,
  }) async {
    try {
      final dynamic platform = target.platform;
      if (platform is! NativePlayer) return;
      final isMobileOrTv = Platform.isAndroid || Platform.isIOS;
      final effectiveHwdec = softwareOnly
          ? 'no'
          : (Platform.isAndroid ? 'mediacodec-copy' : 'auto-safe');
      final props = <String, String>{
        'aid': 'auto',
        'sid': 'auto',
        'hwdec': effectiveHwdec,
        'hwdec-codecs': 'h264,hevc,vp8,vp9,av1',
        'vd-lavc-check-hw-profile': 'yes',
        'vd-lavc-software-fallback': 'yes',
        'vd-lavc-dr': softwareOnly ? 'no' : 'yes',
        'vd-lavc-fast': 'yes',
        'vd-lavc-threads': '0',
        'ad-lavc-downmix': 'yes',
        'audio-channels': 'stereo',
        'audio-normalize-downmix': 'yes',
        'audio-spdif': '',
        'deinterlace': isLive ? 'auto' : 'no',
        'cache': 'yes',
        'cache-on-disk': 'no',
        'cache-secs': isLive ? (isMobileOrTv ? '25' : '40') : '60',
        'cache-pause': 'yes',
        'cache-pause-initial': 'no',
        'cache-pause-wait': '0.8',
        'demuxer-thread': 'yes',
        'demuxer-max-bytes': isMobileOrTv ? '67108864' : '134217728',
        'demuxer-max-back-bytes': '8388608',
        'demuxer-readahead-secs': isLive ? '20' : '40',
        'demuxer-lavf-probesize': isLive ? '1048576' : '524288',
        'demuxer-lavf-analyzeduration': isLive ? '1.5' : '0.8',
        'demuxer-lavf-o': isLive
            ? 'fflags=+genpts+discardcorrupt'
            : 'fflags=+genpts',
        'framedrop': 'vo',
        'network-timeout': '15',
        'tls-verify': 'no',
        'keep-open': 'no',
      };
      for (final entry in props.entries) {
        try {
          await platform.setProperty(entry.key, entry.value);
        } catch (_) {}
      }
    } catch (_) {}
  }

  Future<void> _toggleSoftwareDecode() async {
    final next = !_useSoftwareDecode;
    setState(() => _useSoftwareDecode = next);
    final player = _player;
    final session = _session;
    if (player == null || session == null) return;
    await _configureNativePlayer(
      player,
      softwareOnly: next,
      isLive: session.isLive,
    );
    final url = widget.service.resolveMediaUrl(session.streamUrl);
    if (url.isNotEmpty && session.photos.isEmpty) {
      final mergedHeaders = <String, String>{
        ...widget.service.mediaHeaders,
        ...session.headers,
      };
      final resume = session.isLive ? Duration.zero : _position;
      await player.open(
        Media(url, httpHeaders: mergedHeaders),
        play: true,
      );
      if (resume.inSeconds > 2 && !session.isLive) {
        Future<void>.delayed(const Duration(milliseconds: 400), () {
          if (mounted && _player != null) {
            unawaited(_player!.seek(resume));
          }
        });
      }
    }
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          duration: const Duration(seconds: 2),
          content: Text(next ? '已切换至软解模式（兼容性更好）' : '已切换至硬解模式'),
        ),
      );
    }
  }

  Future<void> _openDirectStream(String rawUrl) async {
    setState(() {
      _loadingDetail = false;
      _loadingStream = false;
      _session = MyDouyinPlaySession(
        source: widget.card.source,
        id: widget.card.id,
        title: widget.card.title,
        author: widget.card.author,
        cover: widget.card.cover,
        streamUrl: rawUrl,
        danmaku: widget.directDanmakuEndpoint != null &&
                widget.directDanmakuEndpoint!.isNotEmpty
            ? MyDouyinDanmakuInfo(
                supported: true,
                mode: 'vod',
                endpoint: widget.directDanmakuEndpoint!,
              )
            : const MyDouyinDanmakuInfo(),
      );
    });
    final resolved = widget.service.resolveMediaUrl(rawUrl);
    if (_player != null && resolved.isNotEmpty) {
      await _player!.open(
        Media(resolved, httpHeaders: widget.service.mediaHeaders),
        play: true,
      );
    }
    if (widget.directDanmakuEndpoint != null &&
        widget.directDanmakuEndpoint!.isNotEmpty) {
      unawaited(_loadVodDanmaku(widget.directDanmakuEndpoint!));
    }
  }

  void _checkAutoSkipSegments(Duration pos) {
    final s = _session;
    if (s == null || s.isLive || _player == null) return;
    final sec = pos.inMilliseconds / 1000.0;
    for (final seg in s.skipSegments) {
      if (seg.action == 'skip' &&
          !_skippedSegmentIds.contains(seg.id) &&
          sec >= seg.startSec &&
          sec < seg.endSec - 1.0) {
        _skippedSegmentIds.add(seg.id);
        unawaited(_player!.seek(Duration(milliseconds: (seg.endSec * 1000).round())));
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              duration: const Duration(seconds: 2),
              content: Text('已自动跳过片段 (${seg.category})'),
            ),
          );
        }
        break;
      }
    }
  }

  Future<void> _loadComments({bool append = false}) async {
    final card = _activeCard ?? widget.card;
    if (_loadingComments) return;
    setState(() => _loadingComments = true);
    _commentsVersion.value++;
    try {
      final page = await widget.service.fetchComments(
        card.source,
        card.id,
        cursor: append ? _commentsCursor : '',
      );
      if (!mounted) return;
      setState(() {
        _comments = append ? [..._comments, ...page.items] : page.items;
        _commentsCanPost = page.canPost;
        _commentsCursor = page.nextCursor;
        _commentsHasMore = page.hasMore;
        _loadingComments = false;
      });
      _commentsVersion.value++;
    } catch (_) {
      if (mounted) {
        setState(() => _loadingComments = false);
        _commentsVersion.value++;
      }
    }
  }

  Future<void> _submitComment() async {
    final text = _commentInputCtrl.text.trim();
    if (text.isEmpty || _sendingComment) return;
    final card = _activeCard ?? widget.card;
    setState(() => _sendingComment = true);
    try {
      await widget.service.postComment(card.source, id: card.id, text: text);
      _commentInputCtrl.clear();
      await _loadComments();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('发送评论失败：$e')),
        );
      }
    } finally {
      if (mounted) setState(() => _sendingComment = false);
    }
  }

  Future<void> _submitLiveChat() async {
    final text = _liveChatCtrl.text.trim();
    final s = _session;
    if (text.isEmpty || s == null || _sendingLiveChat) return;
    setState(() => _sendingLiveChat = true);
    try {
      final item = await widget.service.sendLiveComment(
        source: s.source,
        id: s.id,
        text: text,
      );
      _liveChatCtrl.clear();
      if (mounted) {
        _pushDanmakuItem(item);
        setState(() {});
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('直播发评失败：$e')),
        );
      }
    } finally {
      if (mounted) setState(() => _sendingLiveChat = false);
    }
  }

  Future<void> _queueOfflineDownload() async {
    final card = _detail?.card ?? _activeCard ?? widget.card;
    try {
      await widget.service.addDownload(
        card: card,
        routeId: _selectedRouteId,
        episodeIndex: _selectedEpisodeIndex,
        quality: _selectedQualityId,
      );
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('已加入 MyDouyin 离线下载队列')),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('添加下载失败：$e')),
        );
      }
    }
  }

  Future<void> _openDouyinShareDialog() async {
    _resetConfirmKeyState();
    final card = _detail?.card ?? _activeCard ?? widget.card;
    List<MyDouyinShareFriend> friends = const [];
    try {
      friends = await widget.service.fetchShareFriends();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('获取好友列表失败：$e')),
        );
      }
      return;
    }
    if (!mounted) return;
    final noteCtrl = TextEditingController();
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: VideoPlatformTheme.bgElevated,
        title: const Text('分享给抖音好友'),
        content: SizedBox(
          width: (MediaQuery.sizeOf(ctx).width * 0.85).clamp(220.0, 400.0),
          height: (MediaQuery.sizeOf(ctx).height * 0.56).clamp(160.0, 360.0),
          child: Column(
            children: [
              TextField(
                controller: noteCtrl,
                decoration: const InputDecoration(
                  hintText: '附言（可选）',
                  isDense: true,
                ),
              ),
              const SizedBox(height: 8),
              Expanded(
                child: friends.isEmpty
                    ? const Center(child: Text('暂无可分享好友'))
                    : ListView.builder(
                        itemCount: friends.length,
                        itemBuilder: (_, idx) {
                          final f = friends[idx];
                          return ListTile(
                            dense: true,
                            title: Text(f.displayName),
                            subtitle: f.group ? const Text('群聊') : null,
                            trailing: const Icon(Icons.send_rounded, size: 16),
                            onTap: () async {
                              try {
                                final msg = await widget.service.shareVideoToFriend(
                                  videoId: card.id,
                                  target: f,
                                  note: noteCtrl.text.trim(),
                                );
                                if (ctx.mounted) Navigator.of(ctx).pop();
                                if (mounted) {
                                  ScaffoldMessenger.of(context).showSnackBar(
                                    SnackBar(content: Text(msg)),
                                  );
                                }
                              } catch (e) {
                                if (mounted) {
                                  ScaffoldMessenger.of(context).showSnackBar(
                                    SnackBar(content: Text('分享失败：$e')),
                                  );
                                }
                              }
                            },
                          );
                        },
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
        ],
      ),
    );
    noteCtrl.dispose();
  }

  Future<void> _openSkipDialog() async {
    final s = _session;
    if (s == null) return;
    final introCtrl = TextEditingController(text: s.skipIntroSec.toString());
    final outroCtrl = TextEditingController(text: s.skipOutroSec.toString());
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: VideoPlatformTheme.bgElevated,
        title: const Text('跳过片头片尾 (秒)'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: introCtrl,
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(labelText: '片头秒数'),
            ),
            TextField(
              controller: outroCtrl,
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(labelText: '片尾秒数'),
            ),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.of(ctx).pop(false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.of(ctx).pop(true), child: const Text('保存')),
        ],
      ),
    );
    if (ok == true) {
      final intro = int.tryParse(introCtrl.text.trim()) ?? 0;
      final outro = int.tryParse(outroCtrl.text.trim()) ?? 0;
      try {
        await widget.service.setSkipRule(
          s.source,
          id: s.id,
          introSec: intro,
          outroSec: outro,
        );
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('片头片尾设置已保存')),
          );
        }
      } catch (e) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('保存失败：$e')),
          );
        }
      }
    }
    introCtrl.dispose();
    outroCtrl.dispose();
  }

  Future<void> _loadDetailAndAutoPlay(MyDouyinMediaCard card) async {
    final idxInPlaylist = _playlist.indexWhere(
      (item) => item.source == card.source && item.id == card.id,
    );
    _cancelAutoNextEpisode();
    setState(() {
      _activeCard = card;
      if (idxInPlaylist >= 0) {
        _playlistIndex = idxInPlaylist;
      }
      _loadingDetail = true;
      _errorMessage = '';
      _isCompleted = false;
      _verticalDescExpanded = false;
      _detail = null;
      _comments = const [];
      _commentsCursor = '';
      _commentsHasMore = false;
      _selectedQualityId = '';
      _selectedAudioTrackId = '';
    });
    _prefetchMoreIfNearEnd();

    try {
      final detail = await widget.service.fetchDetail(
        card.source,
        card.id,
        extra: card.extra,
      );
      if (!mounted) return;
      final defaultRoute = detail.resumeRouteId.isNotEmpty &&
              detail.routes.any((r) => r.id == detail.resumeRouteId)
          ? detail.resumeRouteId
          : (detail.routes.isNotEmpty ? detail.routes.first.id : '');
      final defaultEp = detail.resumeEpisodeIndex;
      setState(() {
        _detail = detail;
        _selectedRouteId = defaultRoute;
        _selectedEpisodeIndex = defaultEp;
        _loadingDetail = false;
        _actions = _actions.copyWith(
          collected: detail.collected,
          followed: detail.followed,
        );
      });
      await _startPlaySession(
        routeId: defaultRoute,
        episodeIndex: defaultEp,
      );
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loadingDetail = false;
      });
      // Some feeds (e.g. short videos / live rooms) can play directly even if detail fails.
      await _startPlaySession(routeId: '', episodeIndex: 0);
      if (mounted && _session == null && _errorMessage.isEmpty) {
        setState(() => _errorMessage = e.toString());
      }
    }
  }

  List<MyDouyinEpisode> get _currentEpisodes {
    final detail = _detail;
    if (detail != null && detail.routes.isNotEmpty) {
      for (final r in detail.routes) {
        if (r.id == _selectedRouteId) return r.episodes;
      }
      return detail.routes.first.episodes;
    }
    return _session?.episodes ?? const [];
  }

  Future<void> _startPlaySession({
    required String routeId,
    required int episodeIndex,
    String episodeId = '',
    String quality = '',
    String audioTrack = '',
    bool keepPosition = false,
  }) async {
    final card = _activeCard ?? widget.card;
    final previousSession = _session;
    final seekTarget = keepPosition ? _position : Duration.zero;

    _cancelAutoNextEpisode();
    setState(() {
      _loadingStream = true;
      _errorMessage = '';
      _isCompleted = false;
    });

    try {
      String resolvedEpId = episodeId;
      if (resolvedEpId.isEmpty) {
        for (final ep in _currentEpisodes) {
          if (ep.index == episodeIndex) {
            resolvedEpId = ep.id;
            break;
          }
        }
      }

      final session = await widget.service.startPlay(
        source: card.source,
        id: card.id,
        routeId: routeId,
        episodeIndex: episodeIndex,
        episodeId: resolvedEpId,
        quality: quality,
        audioTrack: audioTrack,
        extra: card.extra,
      );

      if (!mounted) {
        unawaited(widget.service.closePlay(session.sessionId));
        return;
      }

      if (previousSession != null && previousSession.sessionId.isNotEmpty) {
        unawaited(widget.service.closePlay(previousSession.sessionId));
      }

      unawaited(_closeLiveDanmaku());
      _activeDanmaku.clear();
      _vodDanmaku = const [];
      _lastDanmakuCursorIdx = 0;
      _subtitleCues = const [];
      _selectedSubtitleId = '';
      _currentSubtitleText = '';
      _photoIndex = 0;
      _isH5eEncryptedCctv = false;
      _h5eBannerDismissed = false;

      String activeQuality = quality;
      if (activeQuality.isEmpty) {
        for (final q in session.qualities) {
          if (q.active) {
            activeQuality = q.id;
            break;
          }
        }
      }
      String activeTrack = audioTrack;
      if (activeTrack.isEmpty) {
        for (final t in session.audioTracks) {
          if (t.active) {
            activeTrack = t.id;
            break;
          }
        }
      }

      setState(() {
        _session = session;
        _selectedRouteId = routeId;
        _selectedEpisodeIndex = session.currentEpisodeIndex;
        _selectedQualityId = activeQuality;
        _selectedAudioTrackId = activeTrack;
        _actions = session.actions;
        _loadingStream = false;
      });

      final streamUrl = widget.service.resolveMediaUrl(session.streamUrl);
      if (_player != null && streamUrl.isNotEmpty && session.photos.isEmpty) {
        if (_nativePlayerConfigFuture != null) {
          await _nativePlayerConfigFuture;
        }
        await _configureNativePlayer(
          _player!,
          softwareOnly: _useSoftwareDecode,
          isLive: session.isLive,
        );
        final mergedHeaders = <String, String>{
          ...widget.service.mediaHeaders,
          ...session.headers,
        };
        await _player!.open(
          Media(streamUrl, httpHeaders: mergedHeaders),
          play: true,
        );
        if (session.audioUrl.isNotEmpty) {
          final audioResolved = widget.service.resolveMediaUrl(session.audioUrl);
          try {
            final platform = _player!.platform;
            if (platform is NativePlayer) {
              await platform.setProperty('audio-file', audioResolved);
            }
          } catch (_) {}
        }
        await _player!.setRate(_playbackRate);
        final resume = keepPosition
            ? seekTarget
            : Duration(seconds: session.resumePositionSec);
        if (resume.inSeconds > 2 && !session.isLive) {
          Future<void>.delayed(const Duration(milliseconds: 500), () {
            if (mounted && _player != null) {
              unawaited(_player!.seek(resume));
            }
          });
        }
      }

      if (session.danmaku.supported) {
        if (session.isLive && session.danmaku.wsEndpoint.isNotEmpty) {
          unawaited(_connectLiveDanmaku(session.danmaku.wsEndpoint));
        } else if (session.danmaku.endpoint.isNotEmpty) {
          unawaited(_loadVodDanmaku(session.danmaku.endpoint));
        }
      }

      if (session.subtitles.isNotEmpty) {
        unawaited(_selectSubtitle(session.subtitles.first));
      }
      if (session.source == 'cctv' &&
          session.isLive &&
          activeQuality != 'audio' &&
          streamUrl.isNotEmpty) {
        unawaited(_probeCctvH5eEncryption(session.sessionId, streamUrl));
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loadingStream = false;
        _errorMessage = e.toString();
      });
    }
  }

  Future<void> _probeCctvH5eEncryption(
    String sessionId,
    String streamUrl,
  ) async {
    try {
      final text = await widget.service.fetchText(
        streamUrl,
        timeout: const Duration(seconds: 6),
      );
      if (!mounted || _session?.sessionId != sessionId) return;
      final encrypted = _playlistContainsCctvH5e(text);
      if (encrypted && mounted && _session?.sessionId == sessionId) {
        setState(() => _isH5eEncryptedCctv = true);
      }
    } catch (_) {}
  }

  static bool _playlistContainsCctvH5e(String playlist) {
    final lower = playlist.toLowerCase();
    if (lower.contains('cdrm') || lower.contains('cctvwbcd')) {
      return true;
    }
    final reg = RegExp(r'[?&]u=([A-Za-z0-9_\-=]+)');
    for (final m in reg.allMatches(playlist)) {
      final raw = m.group(1);
      if (raw == null || raw.isEmpty) continue;
      try {
        final normalized = base64Url.normalize(raw);
        final decoded = utf8.decode(
          base64Url.decode(normalized),
          allowMalformed: true,
        ).toLowerCase();
        if (decoded.contains('cdrm') || decoded.contains('cctvwbcd')) {
          return true;
        }
      } catch (_) {}
    }
    return false;
  }

  Future<void> _loadVodDanmaku(String endpoint) async {
    try {
      final items = await widget.service.fetchDanmaku(endpoint: endpoint);
      if (!mounted) return;
      items.sort((a, b) => a.timeSec.compareTo(b.timeSec));
      setState(() {
        _vodDanmaku = items;
        _lastDanmakuCursorIdx = 0;
      });
    } catch (_) {}
  }

  Future<void> _connectLiveDanmaku(String wsEndpoint) async {
    try {
      final url = widget.service.resolveMediaUrl(wsEndpoint, forWebSocket: true);
      final ws = await WebSocket.connect(
        url,
        headers: widget.service.mediaHeaders,
      );
      if (!mounted) {
        await ws.close();
        return;
      }
      _liveDanmakuWs = ws;
      ws.listen(
        (dynamic data) {
          if (!mounted || !_danmakuEnabled) return;
          try {
            final map = jsonDecode(data.toString());
            if (map is Map) {
              final item = MyDouyinDanmakuItem.fromJson(
                Map<String, dynamic>.from(map),
              );
              if (item.text.isNotEmpty) {
                _pushDanmakuItem(item);
              }
            }
          } catch (_) {}
        },
        onError: (_) {},
        onDone: () {},
      );
    } catch (_) {}
  }

  Future<void> _closeLiveDanmaku() async {
    final ws = _liveDanmakuWs;
    _liveDanmakuWs = null;
    if (ws != null) {
      try {
        await ws.close();
      } catch (_) {}
    }
  }

  void _pushDanmakuItem(MyDouyinDanmakuItem item) {
    final lane = _lastDanmakuLane % 8;
    _lastDanmakuLane++;
    _activeDanmaku.add(
      _ActiveDanmaku(
        id: ++_danmakuSeq,
        item: item,
        lane: lane,
        spawnedAt: DateTime.now(),
      ),
    );
    if (_activeDanmaku.length > 36) {
      _activeDanmaku.removeAt(0);
    }
  }

  void _tickDanmaku() {
    if (!mounted) return;
    final now = DateTime.now();
    _activeDanmaku.removeWhere(
      (d) => now.difference(d.spawnedAt).inMilliseconds > 7000,
    );
    if (_danmakuEnabled &&
        _vodDanmaku.isNotEmpty &&
        _isPlaying &&
        _session != null &&
        !_session!.isLive) {
      final sec = _position.inMilliseconds / 1000.0;
      if (_lastDanmakuCursorIdx > _vodDanmaku.length ||
          (_lastDanmakuCursorIdx > 0 &&
              _vodDanmaku[_lastDanmakuCursorIdx - 1].timeSec > sec + 2)) {
        _lastDanmakuCursorIdx = 0;
        while (_lastDanmakuCursorIdx < _vodDanmaku.length &&
            _vodDanmaku[_lastDanmakuCursorIdx].timeSec < sec - 0.5) {
          _lastDanmakuCursorIdx++;
        }
      }
      var spawned = 0;
      while (_lastDanmakuCursorIdx < _vodDanmaku.length && spawned < 4) {
        final item = _vodDanmaku[_lastDanmakuCursorIdx];
        if (item.timeSec > sec) break;
        if (sec - item.timeSec < 1.5 && item.text.isNotEmpty) {
          _pushDanmakuItem(item);
          spawned++;
        }
        _lastDanmakuCursorIdx++;
      }
    }
    if (_activeDanmaku.isNotEmpty) {
      setState(() {});
    }
  }

  Future<void> _selectSubtitle(MyDouyinSubtitle? sub) async {
    if (sub == null) {
      setState(() {
        _selectedSubtitleId = '';
        _subtitleCues = const [];
        _currentSubtitleText = '';
      });
      return;
    }
    setState(() => _selectedSubtitleId = sub.id);
    try {
      final cues = await widget.service.fetchSubtitleCues(sub.url);
      if (!mounted || _selectedSubtitleId != sub.id) return;
      _subtitleCues = cues;
      _updateSubtitleForPosition(_position);
      setState(() {});
    } catch (_) {}
  }

  void _updateSubtitleForPosition(Duration pos) {
    if (_subtitleCues.isEmpty) {
      _currentSubtitleText = '';
      return;
    }
    for (final cue in _subtitleCues) {
      if (pos >= cue.start && pos <= cue.end) {
        _currentSubtitleText = cue.text;
        return;
      }
      if (cue.start > pos) break;
    }
    _currentSubtitleText = '';
  }

  Future<void> _reportCurrentProgress({bool flush = false}) async {
    final s = _session;
    final card = _activeCard ?? widget.card;
    if (s == null || s.isLive || _position.inSeconds < 2) return;
    final durSec = _duration.inSeconds > 0 ? _duration.inSeconds : s.durationSec;
    await widget.service.reportProgress(
      sessionId: s.sessionId,
      source: s.source,
      id: s.id,
      episodeIndex: s.currentEpisodeIndex,
      positionSec: _position.inSeconds,
      durationSec: durSec,
      finished: durSec > 0 && _position.inSeconds >= durSec - 5,
      card: card,
    );
  }

  Future<void> _toggleInteraction(String action) async {
    final card = _detail?.card ?? _activeCard ?? widget.card;
    final current = switch (action) {
      'like' => _actions.liked,
      'collect' => _actions.collected,
      'follow' => _actions.followed,
      _ => false,
    };
    final next = !current;
    try {
      if (action == 'collect' && !_actions.canCollect) {
        if (next) {
          await widget.service.saveBookmark(card);
        } else {
          await widget.service.removeBookmark(card.source, card.id);
        }
      } else {
        await widget.service.interact(
          source: card.source,
          id: card.id,
          authorId: card.authorId.isNotEmpty
              ? card.authorId
              : (_session?.authorId ?? ''),
          action: action,
          on: next,
        );
      }
      if (!mounted) return;
      setState(() {
        if (action == 'like') {
          _actions = _actions.copyWith(
            liked: next,
            likeCount: (_actions.likeCount + (next ? 1 : -1)).clamp(0, 1 << 30),
          );
        } else if (action == 'collect') {
          _actions = _actions.copyWith(collected: next);
        } else if (action == 'follow') {
          _actions = _actions.copyWith(followed: next);
        }
      });
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('操作失败：$e')),
      );
    }
  }

  _PlayableNavTarget? _nextPlayableTarget() {
    final eps = _currentEpisodes;
    if (eps.isNotEmpty) {
      final curPos = eps.indexWhere((e) => e.index == _selectedEpisodeIndex);
      if (curPos >= 0) {
        for (var i = curPos + 1; i < eps.length; i++) {
          if (!eps[i].locked) {
            return _PlayableNavTarget.episode(eps[i]);
          }
        }
      }
    }
    final active = _activeCard ?? widget.card;
    final sessionNext = _session?.nextCard;
    if (sessionNext != null &&
        sessionNext.id.isNotEmpty &&
        (sessionNext.source != active.source || sessionNext.id != active.id)) {
      return _PlayableNavTarget.card(sessionNext);
    }
    if (_playlistIndex >= 0 && _playlistIndex + 1 < _playlist.length) {
      return _PlayableNavTarget.card(_playlist[_playlistIndex + 1]);
    }
    final related = _detail?.related ?? const <MyDouyinMediaCard>[];
    for (final r in related) {
      if (r.source != active.source || r.id != active.id) {
        return _PlayableNavTarget.card(r);
      }
    }
    return null;
  }

  _PlayableNavTarget? _prevPlayableTarget() {
    final eps = _currentEpisodes;
    if (eps.isNotEmpty) {
      final curPos = eps.indexWhere((e) => e.index == _selectedEpisodeIndex);
      if (curPos > 0) {
        for (var i = curPos - 1; i >= 0; i--) {
          if (!eps[i].locked) {
            return _PlayableNavTarget.episode(eps[i]);
          }
        }
      }
    }
    if (_playlistIndex > 0 && _playlistIndex <= _playlist.length) {
      return _PlayableNavTarget.card(_playlist[_playlistIndex - 1]);
    }
    return null;
  }

  void _updateClockText() {
    final now = DateTime.now();
    final hh = now.hour.toString().padLeft(2, '0');
    final mm = now.minute.toString().padLeft(2, '0');
    final text = '$hh:$mm';
    if (text != _currentTimeText) {
      if (mounted) {
        setState(() => _currentTimeText = text);
      } else {
        _currentTimeText = text;
      }
    }
  }

  Future<void> _refreshBatteryStatus() async {
    try {
      if (Platform.isAndroid || Platform.isIOS) {
        final res = await _tvPlatformChannel
            .invokeMapMethod<String, dynamic>('getBatteryInfo');
        final level = (res?['level'] as num?)?.toInt() ?? -1;
        final charging = res?['charging'] == true;
        if (mounted && (level != _batteryLevel || charging != _batteryCharging)) {
          setState(() {
            _batteryLevel = level;
            _batteryCharging = charging;
          });
        }
        return;
      }
      if (Platform.isMacOS) {
        final proc = await Process.run('pmset', const ['-g', 'batt']);
        if (proc.exitCode == 0) {
          final out = proc.stdout.toString();
          final pctMatch = RegExp(r'(\d{1,3})%').firstMatch(out);
          if (pctMatch != null) {
            final level = int.tryParse(pctMatch.group(1)!) ?? -1;
            final charging =
                out.contains('charging') && !out.contains('discharging');
            if (mounted &&
                (level != _batteryLevel || charging != _batteryCharging)) {
              setState(() {
                _batteryLevel = level;
                _batteryCharging = charging;
              });
            }
          }
        }
        return;
      }
      if (Platform.isLinux) {
        for (final name in const ['BAT0', 'BAT1']) {
          final capFile = File('/sys/class/power_supply/$name/capacity');
          if (capFile.existsSync()) {
            final level = int.tryParse(capFile.readAsStringSync().trim()) ?? -1;
            final statusFile = File('/sys/class/power_supply/$name/status');
            final status = statusFile.existsSync()
                ? statusFile.readAsStringSync().trim().toLowerCase()
                : '';
            final charging = status == 'charging' || status == 'full';
            if (mounted &&
                (level != _batteryLevel || charging != _batteryCharging)) {
              setState(() {
                _batteryLevel = level;
                _batteryCharging = charging;
              });
            }
            return;
          }
        }
      }
    } catch (_) {}
  }

  Widget _buildSystemStatusPill({bool subtle = false}) {
    final level = _batteryLevel;
    final iconData = _batteryCharging
        ? Icons.battery_charging_full_rounded
        : (level >= 85
            ? Icons.battery_full_rounded
            : (level >= 50
                ? Icons.battery_5_bar_rounded
                : (level >= 20
                    ? Icons.battery_3_bar_rounded
                    : Icons.battery_1_bar_rounded)));
    final batteryColor = _batteryCharging
        ? Colors.greenAccent
        : (level >= 0 && level <= 15 ? Colors.redAccent : Colors.white);
    return Container(
      key: ValueKey(subtle ? 'immersive_status_subtle' : 'immersive_status_pill'),
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: subtle ? 0.35 : 0.45),
        borderRadius: BorderRadius.circular(99),
        border: Border.all(
          color: Colors.white.withValues(alpha: subtle ? 0.14 : 0.22),
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            _currentTimeText,
            style: TextStyle(
              color: Colors.white.withValues(alpha: subtle ? 0.72 : 0.95),
              fontSize: 11.5,
              fontWeight: FontWeight.w600,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
          if (level >= 0 && level <= 100) ...[
            const SizedBox(width: 6),
            Icon(
              iconData,
              size: 14,
              color: batteryColor.withValues(alpha: subtle ? 0.75 : 0.95),
            ),
            const SizedBox(width: 2),
            Text(
              '$level%',
              style: TextStyle(
                color: Colors.white.withValues(alpha: subtle ? 0.72 : 0.95),
                fontSize: 11,
                fontWeight: FontWeight.w600,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ],
        ],
      ),
    );
  }

  void _scheduleControlsAutoHide() {
    _controlsHideTimer?.cancel();
    if (_buttonSelectMode) return;
    if (!_isPlaying || _isCompleted || _loadingStream) return;
    if (!_isImmersiveMode && !_isFullscreen) return;
    final delay = Duration(seconds: widget.appState.tvMode ? 5 : 4);
    _controlsHideTimer = Timer(delay, () {
      if (!mounted ||
          _buttonSelectMode ||
          !_isPlaying ||
          _isCompleted ||
          _loadingStream) {
        return;
      }
      if (_isImmersiveMode || _isFullscreen) {
        setState(() => _controlsVisible = false);
      }
    });
  }

  void _wakeControls({bool scheduleHide = true}) {
    if (!mounted) return;
    if (!_controlsVisible) {
      setState(() => _controlsVisible = true);
    }
    if (scheduleHide && !_buttonSelectMode) {
      _scheduleControlsAutoHide();
    } else {
      _controlsHideTimer?.cancel();
    }
  }

  Widget _hudLayer({
    required bool visible,
    required Widget child,
    bool allowFocus = false,
  }) {
    return ExcludeFocus(
      excluding: !visible || !allowFocus,
      child: IgnorePointer(
        ignoring: !visible,
        child: AnimatedOpacity(
          opacity: visible ? 1.0 : 0.0,
          duration: const Duration(milliseconds: 240),
          child: child,
        ),
      ),
    );
  }

  bool _isConfirmKey(LogicalKeyboardKey key) =>
      key == LogicalKeyboardKey.select ||
      key == LogicalKeyboardKey.enter ||
      key == LogicalKeyboardKey.numpadEnter ||
      key == LogicalKeyboardKey.gameButtonA;

  bool _isDirectionalKey(LogicalKeyboardKey key) =>
      key == LogicalKeyboardKey.arrowUp ||
      key == LogicalKeyboardKey.arrowDown ||
      key == LogicalKeyboardKey.arrowLeft ||
      key == LogicalKeyboardKey.arrowRight;

  void _resetConfirmKeyState() {
    _confirmLongPressTimer?.cancel();
    _confirmLongPressTimer = null;
    _confirmKeyHeld = false;
    _confirmLongPressFired = false;
  }

  void _showRemoteNotice(
    String message, {
    Duration duration = const Duration(milliseconds: 1200),
  }) {
    if (!mounted) return;
    _remoteNoticeTimer?.cancel();
    setState(() => _remoteNoticeText = message);
    _remoteNoticeTimer = Timer(duration, () {
      if (!mounted) return;
      setState(() => _remoteNoticeText = '');
    });
  }

  void _focusInitialHudButton({int retriesLeft = 2}) {
    if (!mounted || !_buttonSelectMode) return;
    final candidates = <FocusNode>[
      _likeActionFocusNode,
      _commentActionFocusNode,
      _collectActionFocusNode,
      _episodesActionFocusNode,
      _shareActionFocusNode,
      _downloadActionFocusNode,
      _followActionFocusNode,
      _topBackFocusNode,
    ];
    for (final node in candidates) {
      if (node.context != null && node.canRequestFocus) {
        node.requestFocus();
        return;
      }
    }
    if (retriesLeft > 0) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _focusInitialHudButton(retriesLeft: retriesLeft - 1);
      });
      return;
    }
    _hudFocusScopeNode.requestFocus();
    _hudFocusScopeNode.nextFocus();
  }

  void _enterButtonSelectMode() {
    if (!mounted || _buttonSelectMode) return;
    _controlsHideTimer?.cancel();
    _remoteNoticeTimer?.cancel();
    setState(() {
      _buttonSelectMode = true;
      _pendingFocusInitialHudButton = true;
      _controlsVisible = true;
      _remoteNoticeText = '';
    });
  }

  void _exitButtonSelectMode({bool showHint = false}) {
    _resetConfirmKeyState();
    _pendingFocusInitialHudButton = false;
    if (!_buttonSelectMode) return;
    setState(() => _buttonSelectMode = false);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _isImmersiveMode && !_buttonSelectMode) {
        _verticalFocusNode.requestFocus();
      }
    });
    _scheduleControlsAutoHide();
    if (showHint) {
      _showRemoteNotice('已返回播放控制模式');
    }
  }

  void _ensureRootFocusInPlaybackMode() {
    if (!_buttonSelectMode &&
        _isImmersiveMode &&
        ModalRoute.of(context)?.isCurrent == true &&
        !_verticalFocusNode.hasPrimaryFocus) {
      _verticalFocusNode.requestFocus();
    }
  }

  void _runHudAction(VoidCallback action) {
    if (_buttonSelectMode && _confirmKeyHeld && !_activatingViaShortConfirm) {
      return;
    }
    _wakeControls();
    action();
  }

  void _activateFocusedHudControl() {
    final current = FocusManager.instance.primaryFocus;
    if (current == null ||
        current == _verticalFocusNode ||
        current == _hudFocusScopeNode) {
      _focusInitialHudButton();
      return;
    }
    final ctx = current.context;
    if (ctx != null) {
      _activatingViaShortConfirm = true;
      try {
        Actions.maybeInvoke<ActivateIntent>(ctx, const ActivateIntent());
      } finally {
        _activatingViaShortConfirm = false;
      }
    }
  }

  void _togglePlayPauseByRemote() {
    _wakeControls();
    if (_isCompleted) {
      final next = _nextPlayableTarget();
      if (next != null) {
        _showRemoteNotice(
          next.episode != null
              ? '下一集：${next.episode!.displayTitle}'
              : '下一条：${next.card?.title ?? ''}',
        );
        unawaited(_playNextTarget());
      } else {
        _showRemoteNotice('重新播放');
        unawaited(_replayCurrent());
      }
      return;
    }
    if (_player == null) {
      _showRemoteNotice(_isPlaying ? '已暂停' : '继续播放');
      return;
    }
    if (_isPlaying) {
      _player!.pause();
      _showRemoteNotice('已暂停');
    } else {
      _player!.play();
      _showRemoteNotice('继续播放');
    }
  }

  void _seekByRemote(int deltaSeconds) {
    final session = _session;
    if (session?.isLive == true) {
      _wakeControls();
      _showRemoteNotice('直播不支持快进/快退');
      return;
    }
    if (session != null && session.photos.isNotEmpty) {
      final nextIdx = (_photoIndex + (deltaSeconds > 0 ? 1 : -1))
          .clamp(0, session.photos.length - 1);
      if (nextIdx != _photoIndex && _photoPageController.hasClients) {
        unawaited(
          _photoPageController.animateToPage(
            nextIdx,
            duration: const Duration(milliseconds: 220),
            curve: Curves.easeOut,
          ),
        );
      }
      _wakeControls();
      _showRemoteNotice('第 ${nextIdx + 1} / ${session.photos.length} 张');
      return;
    }
    _cancelAutoNextEpisode();
    final maxDur = _duration > Duration.zero
        ? _duration
        : Duration(seconds: session?.durationSec ?? 0);
    final basePos = (_seekOsdTimer != null && _seekPreviewTarget != null)
        ? _seekPreviewTarget!
        : _position;
    var target = basePos + Duration(seconds: deltaSeconds);
    if (target < Duration.zero) {
      target = Duration.zero;
    }
    if (maxDur > Duration.zero && target > maxDur) {
      target = maxDur;
    }
    final isContinuing = _seekOsdTimer != null && _seekOsdTimer!.isActive;
    final nextAccum = isContinuing
        ? (((_seekAccumSeconds > 0) == (deltaSeconds > 0))
            ? _seekAccumSeconds + deltaSeconds
            : deltaSeconds)
        : deltaSeconds;
    _seekOsdTimer?.cancel();
    _remoteNoticeTimer?.cancel();
    setState(() {
      _isCompleted = false;
      _position = target;
      _seekPreviewTarget = target;
      _seekAccumSeconds = nextAccum;
      _remoteNoticeText = '';
    });
    _player?.seek(target);
    _wakeControls();
    _seekOsdTimer = Timer(const Duration(milliseconds: 1200), () {
      if (!mounted) return;
      setState(() {
        _seekAccumSeconds = 0;
        _seekPreviewTarget = null;
      });
    });
  }

  void _handleRemoteSwitchTarget({required bool next}) {
    _wakeControls();
    final hasEpisodes = _currentEpisodes.isNotEmpty;
    if (next) {
      final target = _nextPlayableTarget();
      if (target == null && _canAttemptLoadMore) {
        _showRemoteNotice('正在加载更多视频...');
      } else if (target == null && (_detail?.related.isEmpty ?? true)) {
        _showRemoteNotice(hasEpisodes ? '已经是最后一集' : '已经是最后一条');
      } else if (target != null) {
        _showRemoteNotice(
          target.episode != null
              ? '下一集：${target.episode!.displayTitle}'
              : '下一条：${target.card?.title ?? ''}',
        );
      }
      unawaited(_playNextTarget());
    } else {
      final target = _prevPlayableTarget();
      if (target == null) {
        _showRemoteNotice(hasEpisodes ? '已经是第一集' : '已经是第一条');
        return;
      }
      _showRemoteNotice(
        target.episode != null
            ? '上一集：${target.episode!.displayTitle}'
            : '上一条：${target.card?.title ?? ''}',
      );
      unawaited(_playPreviousTarget());
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _ensureRootFocusInPlaybackMode();
    });
  }

  bool _handleHardwareKey(KeyEvent event) {
    if (!mounted || !_isImmersiveMode) return false;
    final route = ModalRoute.of(context);
    if (route == null || !route.isCurrent) return false;

    final key = event.logicalKey;
    // Always intercept confirm KeyUp/KeyRepeat when we are tracking a long-press
    // (critical so releasing OK after entering button-select mode never clicks the
    // newly focused action button).
    if (_isConfirmKey(key) && (_confirmKeyHeld || _confirmLongPressFired)) {
      if (event is KeyRepeatEvent) return true;
      if (event is KeyUpEvent) {
        _confirmLongPressTimer?.cancel();
        _confirmLongPressTimer = null;
        _confirmKeyHeld = false;
        if (_confirmLongPressFired) {
          _confirmLongPressFired = false;
          return true;
        }
        if (_buttonSelectMode) {
          _activateFocusedHudControl();
        } else {
          _togglePlayPauseByRemote();
        }
        return true;
      }
      return true;
    }

    // Intercept button-select mode keys BEFORE child IconButton/TvInkWell widgets
    // can fire ActivateIntent on KeyDownEvent (so long-press OK exits mode cleanly).
    if (_buttonSelectMode) {
      final handled = _handleVerticalKeyEvent(
        _verticalFocusNode,
        event,
        fromHardwareHandler: true,
      );
      return handled == KeyEventResult.handled;
    }

    // In playback control mode, if focus somehow drifted off _verticalFocusNode
    // (e.g., after a route transition or Android TV window refocus), reclaim focus
    // and handle remote playback keys directly so the remote never feels "dead".
    if (!_verticalFocusNode.hasPrimaryFocus &&
        (_isDirectionalKey(key) ||
            _isConfirmKey(key) ||
            key == LogicalKeyboardKey.space ||
            key == LogicalKeyboardKey.pageUp ||
            key == LogicalKeyboardKey.pageDown ||
            key == LogicalKeyboardKey.mediaPlayPause ||
            key == LogicalKeyboardKey.mediaPlay ||
            key == LogicalKeyboardKey.mediaPause ||
            key == LogicalKeyboardKey.mediaFastForward ||
            key == LogicalKeyboardKey.mediaRewind ||
            key == LogicalKeyboardKey.mediaTrackNext ||
            key == LogicalKeyboardKey.mediaTrackPrevious ||
            key == LogicalKeyboardKey.channelUp ||
            key == LogicalKeyboardKey.channelDown)) {
      _verticalFocusNode.requestFocus();
      final handled = _handleVerticalKeyEvent(
        _verticalFocusNode,
        event,
        fromHardwareHandler: true,
      );
      return handled == KeyEventResult.handled;
    }
    return false;
  }

  KeyEventResult _handleVerticalKeyEvent(
    FocusNode node,
    KeyEvent event, {
    bool fromHardwareHandler = false,
  }) {
    if (ModalRoute.of(context)?.isCurrent != true) {
      return KeyEventResult.ignored;
    }
    // Button-select mode keys are dispatched exclusively by _handleHardwareKey
    // so they are never processed twice (and never intercepted by child InkWells).
    if (_buttonSelectMode && !fromHardwareHandler) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;

    if (event is KeyUpEvent) {
      if (_isConfirmKey(key) && _confirmKeyHeld) {
        _confirmLongPressTimer?.cancel();
        _confirmLongPressTimer = null;
        _confirmKeyHeld = false;
        if (_confirmLongPressFired) {
          _confirmLongPressFired = false;
          return KeyEventResult.handled;
        }
        if (_buttonSelectMode) {
          _activateFocusedHudControl();
        } else {
          _togglePlayPauseByRemote();
        }
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }

    if (event is KeyRepeatEvent) {
      if (_isConfirmKey(key)) {
        return KeyEventResult.handled;
      }
      if (!_buttonSelectMode) {
        if (key == LogicalKeyboardKey.arrowRight) {
          _seekByRemote(15);
          return KeyEventResult.handled;
        }
        if (key == LogicalKeyboardKey.arrowLeft) {
          _seekByRemote(-15);
          return KeyEventResult.handled;
        }
      } else if (_isDirectionalKey(key)) {
        final primary = FocusManager.instance.primaryFocus;
        if (primary == null ||
            primary == _verticalFocusNode ||
            primary == _hudFocusScopeNode) {
          _focusInitialHudButton();
          return KeyEventResult.handled;
        }
        // Let Flutter's built-in DirectionalFocusAction handle repeats once so
        // focus never double-advances.
        return KeyEventResult.ignored;
      }
      return KeyEventResult.ignored;
    }

    if (event is! KeyDownEvent) {
      return KeyEventResult.ignored;
    }

    // Confirm key (OK / Enter / Select / GameButtonA):
    // Short press -> Play/Pause (or activate focused button in button-select mode).
    // Long press (500ms) -> Toggle between playback control mode & button-select mode.
    if (_isConfirmKey(key)) {
      if (!_confirmKeyHeld) {
        _confirmKeyHeld = true;
        _confirmLongPressFired = false;
        _confirmLongPressTimer?.cancel();
        _confirmLongPressTimer = Timer(_confirmLongPressDuration, () {
          if (!mounted || !_confirmKeyHeld) return;
          _confirmLongPressFired = true;
          if (_buttonSelectMode) {
            _exitButtonSelectMode(showHint: true);
          } else {
            _enterButtonSelectMode();
          }
        });
      }
      return KeyEventResult.handled;
    }

    // Dedicated TV media keys work in both modes.
    if (key == LogicalKeyboardKey.mediaPlayPause) {
      _togglePlayPauseByRemote();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.mediaPlay) {
      _wakeControls();
      _player?.play();
      _showRemoteNotice('继续播放');
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.mediaPause) {
      _wakeControls(scheduleHide: false);
      _player?.pause();
      _showRemoteNotice('已暂停');
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.mediaFastForward) {
      _seekByRemote(10);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.mediaRewind) {
      _seekByRemote(-10);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.mediaTrackNext ||
        key == LogicalKeyboardKey.channelDown) {
      _handleRemoteSwitchTarget(next: true);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.mediaTrackPrevious ||
        key == LogicalKeyboardKey.channelUp) {
      _handleRemoteSwitchTarget(next: false);
      return KeyEventResult.handled;
    }

    // Button-select mode: arrows navigate HUD buttons, Back/Escape exits back to playback mode.
    if (_buttonSelectMode) {
      if (key == LogicalKeyboardKey.escape ||
          key == LogicalKeyboardKey.goBack) {
        _exitButtonSelectMode(showHint: true);
        return KeyEventResult.handled;
      }
      if (_isDirectionalKey(key)) {
        final primary = FocusManager.instance.primaryFocus;
        if (primary == null ||
            primary == _verticalFocusNode ||
            primary == _hudFocusScopeNode) {
          _focusInitialHudButton();
          return KeyEventResult.handled;
        }
        // Let Flutter's built-in DirectionalFocusAction handle arrow navigation
        // natively so each D-Pad press moves exactly one button (no double step).
        return KeyEventResult.ignored;
      }
      if (key == LogicalKeyboardKey.space) {
        _activateFocusedHudControl();
        return KeyEventResult.handled;
      }
      if (key == LogicalKeyboardKey.pageDown) {
        _handleRemoteSwitchTarget(next: true);
        return KeyEventResult.handled;
      }
      if (key == LogicalKeyboardKey.pageUp) {
        _handleRemoteSwitchTarget(next: false);
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }

    // Playback control mode (default):
    // Up/Down switch episodes or videos, Left/Right seek, Space toggles play/pause.
    if (key == LogicalKeyboardKey.arrowDown ||
        key == LogicalKeyboardKey.pageDown) {
      _handleRemoteSwitchTarget(next: true);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowUp ||
        key == LogicalKeyboardKey.pageUp) {
      _handleRemoteSwitchTarget(next: false);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowRight) {
      _seekByRemote(10);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowLeft) {
      _seekByRemote(-10);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.space) {
      _togglePlayPauseByRemote();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  ButtonStyle _hudIconButtonStyle({
    Color backgroundColor = Colors.black38,
    Color foregroundColor = Colors.white,
  }) {
    return ButtonStyle(
      backgroundColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.focused)) {
          return Colors.black.withValues(alpha: 0.78);
        }
        return backgroundColor;
      }),
      foregroundColor: WidgetStatePropertyAll(foregroundColor),
      side: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.focused)) {
          return const BorderSide(
            color: VideoPlatformTheme.tvFocusBorderColor,
            width: 2.2,
          );
        }
        return BorderSide.none;
      }),
    );
  }

  void _onGlobalVolumeChanged() {
    if (!mounted) return;
    final ctrl = GlobalVideoVolumeController.instance;
    final nextVol = ctrl.effectiveVolume;
    final nextMuted = ctrl.isMuted;
    if (nextVol != _videoVolume || nextMuted != _videoMuted) {
      setState(() {
        _videoVolume = nextVol;
        _videoMuted = nextMuted;
      });
    }
  }

  void _setPlaybackRate(double rate) {
    final clamped = rate.clamp(0.25, 4.0);
    setState(() => _playbackRate = clamped);
    _player?.setRate(clamped);
    _showRemoteNotice('播放速率：${_formatRateLabel(clamped)}');
    _wakeControls();
  }

  static String _formatRateLabel(double rate) {
    if (rate == rate.roundToDouble()) {
      return '${rate.toStringAsFixed(1)}x';
    }
    return '${rate}x';
  }

  IconData _volumeIcon() {
    if (_videoMuted || _videoVolume <= 0.5) {
      return Icons.volume_off_rounded;
    }
    if (_videoVolume < 50) {
      return Icons.volume_down_rounded;
    }
    return Icons.volume_up_rounded;
  }

  Future<void> _openSeekOptionsSheet() async {
    _resetConfirmKeyState();
    _wakeControls(scheduleHide: false);
    final isShortHeight = MediaQuery.sizeOf(context).height < 520;
    final maxSec = _duration.inSeconds > 0
        ? _duration.inSeconds
        : (_session?.durationSec ?? 0);
    const presets = <int>[-60, -30, -15, -10, 10, 15, 30, 60, 120];
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: VideoPlatformTheme.bgElevated,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: EdgeInsets.fromLTRB(
            16,
            isShortHeight ? 10 : 14,
            16,
            isShortHeight ? 10 : 16,
          ),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Icon(Icons.fast_forward_rounded, size: 18),
                    const SizedBox(width: 8),
                    Text(
                      maxSec > 0
                          ? '快进 / 快退 (${myDouyinFormatDuration(_position.inSeconds)} / ${myDouyinFormatDuration(maxSec)})'
                          : '快进 / 快退',
                      style: TextStyle(
                        fontSize: 14.5,
                        fontWeight: FontWeight.w700,
                        color: VideoPlatformTheme.textPrimary,
                      ),
                    ),
                    const Spacer(),
                    IconButton(
                      icon: const Icon(Icons.close_rounded, size: 19),
                      onPressed: () => Navigator.of(ctx).pop(),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: presets.map((sec) {
                    final label = sec > 0 ? '快进 +${sec}s' : '快退 ${sec}s';
                    return ActionChip(
                      key: ValueKey('seek_preset_$sec'),
                      avatar: Icon(
                        sec > 0
                            ? Icons.fast_forward_rounded
                            : Icons.fast_rewind_rounded,
                        size: 16,
                      ),
                      label: Text(label, style: const TextStyle(fontSize: 12)),
                      onPressed: () {
                        Navigator.of(ctx).pop();
                        _seekByRemote(sec);
                      },
                    );
                  }).toList(),
                ),
                if (maxSec > 0) ...[
                  const SizedBox(height: 12),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [0, 25, 50, 75, 90].map((pct) {
                      final targetSec = (maxSec * pct / 100).round();
                      return OutlinedButton(
                        onPressed: () {
                          Navigator.of(ctx).pop();
                          final delta = targetSec - _position.inSeconds;
                          _seekByRemote(delta);
                        },
                        child: Text(
                          pct == 0 ? '回到开头' : '跳至 $pct%',
                          style: const TextStyle(fontSize: 12),
                        ),
                      );
                    }).toList(),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
    _wakeControls();
  }

  Future<void> _openVolumeSheet() async {
    _resetConfirmKeyState();
    _wakeControls(scheduleHide: false);
    final isShortHeight = MediaQuery.sizeOf(context).height < 520;
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: VideoPlatformTheme.bgElevated,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheetState) {
          final ctrl = GlobalVideoVolumeController.instance;
          final eff = ctrl.effectiveVolume;
          final muted = ctrl.isMuted;
          void updateVol(double v) {
            ctrl.setVolume(v);
            setSheetState(() {});
          }

          return SafeArea(
            child: Padding(
              padding: EdgeInsets.fromLTRB(
                16,
                isShortHeight ? 10 : 14,
                16,
                isShortHeight ? 10 : 16,
              ),
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Icon(
                          muted || eff <= 0.5
                              ? Icons.volume_off_rounded
                              : (eff < 50
                                  ? Icons.volume_down_rounded
                                  : Icons.volume_up_rounded),
                          size: 19,
                        ),
                        const SizedBox(width: 8),
                        Text(
                          muted ? '音量：已静音' : '音量：${eff.round()}%',
                          style: TextStyle(
                            fontSize: 14.5,
                            fontWeight: FontWeight.w700,
                            color: VideoPlatformTheme.textPrimary,
                          ),
                        ),
                        const Spacer(),
                        TextButton.icon(
                          key: const ValueKey('volume_mute_toggle_btn'),
                          onPressed: () {
                            ctrl.toggleMute();
                            setSheetState(() {});
                          },
                          icon: Icon(
                            muted
                                ? Icons.volume_up_rounded
                                : Icons.volume_off_rounded,
                            size: 16,
                          ),
                          label: Text(muted ? '取消静音' : '静音'),
                        ),
                        IconButton(
                          icon: const Icon(Icons.close_rounded, size: 19),
                          onPressed: () => Navigator.of(ctx).pop(),
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    Row(
                      children: [
                        IconButton.filledTonal(
                          key: const ValueKey('volume_minus_btn'),
                          tooltip: '音量 -10%',
                          onPressed: () => updateVol(eff - 10),
                          icon: const Icon(Icons.remove_rounded, size: 18),
                        ),
                        Expanded(
                          child: Slider(
                            key: const ValueKey('volume_slider'),
                            value: eff.clamp(0.0, 100.0),
                            max: 100.0,
                            divisions: 20,
                            label: '${eff.round()}%',
                            onChanged: updateVol,
                          ),
                        ),
                        IconButton.filledTonal(
                          key: const ValueKey('volume_plus_btn'),
                          tooltip: '音量 +10%',
                          onPressed: () => updateVol(eff + 10),
                          icon: const Icon(Icons.add_rounded, size: 18),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [0, 25, 50, 75, 100].map((pct) {
                        final selected = (muted && pct == 0) ||
                            (!muted && (eff - pct).abs() < 2.5);
                        return ChoiceChip(
                          key: ValueKey('volume_preset_$pct'),
                          label: Text(pct == 0 ? '静音' : '$pct%'),
                          selected: selected,
                          onSelected: (_) => updateVol(pct.toDouble()),
                        );
                      }).toList(),
                    ),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
    _wakeControls();
  }

  Future<void> _openSpeedSheet() async {
    _resetConfirmKeyState();
    _wakeControls(scheduleHide: false);
    final isShortHeight = MediaQuery.sizeOf(context).height < 520;
    const speeds = <double>[0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 2.5, 3.0];
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: VideoPlatformTheme.bgElevated,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: EdgeInsets.fromLTRB(
            16,
            isShortHeight ? 10 : 14,
            16,
            isShortHeight ? 10 : 16,
          ),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Icon(Icons.speed_rounded, size: 18),
                    const SizedBox(width: 8),
                    Text(
                      '播放速率（当前 ${_formatRateLabel(_playbackRate)}）',
                      style: TextStyle(
                        fontSize: 14.5,
                        fontWeight: FontWeight.w700,
                        color: VideoPlatformTheme.textPrimary,
                      ),
                    ),
                    const Spacer(),
                    IconButton(
                      icon: const Icon(Icons.close_rounded, size: 19),
                      onPressed: () => Navigator.of(ctx).pop(),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: speeds.map((rate) {
                    final selected = (_playbackRate - rate).abs() < 0.01;
                    return ChoiceChip(
                      key: ValueKey('speed_preset_${rate.toString().replaceAll('.', '_')}'),
                      label: Text(_formatRateLabel(rate)),
                      selected: selected,
                      onSelected: (_) {
                        Navigator.of(ctx).pop();
                        _setPlaybackRate(rate);
                      },
                    );
                  }).toList(),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    _wakeControls();
  }

  Widget _buildImmersiveQuickChip({
    Key? key,
    required IconData icon,
    required String label,
    required VoidCallback onTap,
    bool active = false,
  }) {
    return TvInkWell(
      key: key,
      borderRadius: BorderRadius.circular(99),
      onFocusChange: (focused) {
        if (focused) _wakeControls();
      },
      onTap: () => _runHudAction(onTap),
      child: Builder(
        builder: (ctx) {
          final focused = Focus.of(ctx).hasPrimaryFocus;
          return Container(
            padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4.5),
            decoration: BoxDecoration(
              color: focused
                  ? Colors.black.withValues(alpha: 0.82)
                  : (active
                      ? const Color(0xFFFE2C55).withValues(alpha: 0.36)
                      : Colors.black.withValues(alpha: 0.52)),
              borderRadius: BorderRadius.circular(99),
              border: Border.all(
                color: focused
                    ? VideoPlatformTheme.tvFocusBorderColor
                    : (active
                        ? const Color(0xFFFE2C55).withValues(alpha: 0.8)
                        : Colors.white24),
                width: focused ? 2.0 : 1.0,
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  icon,
                  size: 14,
                  color: active ? const Color(0xFFFFE066) : Colors.white,
                ),
                if (label.isNotEmpty) ...[
                  const SizedBox(width: 4),
                  Text(
                    label,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      fontFeatures: [FontFeature.tabularFigures()],
                    ),
                  ),
                ],
              ],
            ),
          );
        },
      ),
    );
  }

  Widget _buildImmersiveQuickControlsBar({
    required MyDouyinPlaySession? session,
    required bool hasEpisodes,
  }) {
    final isLive = session?.isLive ?? false;
    final hasPhotos = session?.photos.isNotEmpty ?? false;
    final canSeekOrSpeed = !isLive && !hasPhotos;
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (!hasPhotos) ...[
            _buildImmersiveQuickChip(
              key: const ValueKey('immersive_play_pause_btn'),
              icon: _isPlaying
                  ? Icons.pause_rounded
                  : Icons.play_arrow_rounded,
              label: _isPlaying ? '暂停' : '播放',
              onTap: _togglePlayPauseByRemote,
            ),
            const SizedBox(width: 6),
          ],
          if (canSeekOrSpeed) ...[
            _buildImmersiveQuickChip(
              key: const ValueKey('immersive_rewind_btn'),
              icon: Icons.replay_10_rounded,
              label: '-10s',
              onTap: () => _seekByRemote(-10),
            ),
            const SizedBox(width: 6),
            _buildImmersiveQuickChip(
              key: const ValueKey('immersive_forward_btn'),
              icon: Icons.forward_10_rounded,
              label: '+10s',
              onTap: () => _seekByRemote(10),
            ),
            const SizedBox(width: 6),
            _buildImmersiveQuickChip(
              key: const ValueKey('immersive_seek_menu_btn'),
              icon: Icons.fast_forward_rounded,
              label: '快进',
              onTap: _openSeekOptionsSheet,
            ),
            const SizedBox(width: 6),
          ],
          _buildImmersiveQuickChip(
            key: const ValueKey('immersive_volume_btn'),
            icon: _volumeIcon(),
            label: _videoMuted ? '静音' : '${_videoVolume.round()}%',
            active: _videoMuted,
            onTap: _openVolumeSheet,
          ),
          if (canSeekOrSpeed) ...[
            const SizedBox(width: 6),
            _buildImmersiveQuickChip(
              key: const ValueKey('immersive_speed_btn'),
              icon: Icons.speed_rounded,
              label: _formatRateLabel(_playbackRate),
              active: (_playbackRate - 1.0).abs() > 0.01,
              onTap: _openSpeedSheet,
            ),
          ],
          if (hasEpisodes && canSeekOrSpeed) ...[
            const SizedBox(width: 6),
            _buildImmersiveQuickChip(
              key: const ValueKey('immersive_autonext_btn'),
              icon: Icons.autorenew_rounded,
              label: _autoNextEpisode ? '连播:开' : '连播:关',
              active: _autoNextEpisode,
              onTap: () {
                final next = !_autoNextEpisode;
                setState(() => _autoNextEpisode = next);
                if (!next) _cancelAutoNextEpisode();
                _showRemoteNotice(next ? '已开启自动连播' : '已关闭自动连播');
              },
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildSeekOsdOverlay(double totalMs) {
    final isForward = _seekAccumSeconds >= 0;
    final absSec = _seekAccumSeconds.abs();
    final progress = totalMs > 0
        ? (_position.inMilliseconds / totalMs).clamp(0.0, 1.0)
        : 0.0;
    return IgnorePointer(
      child: Center(
        child: Container(
          key: const ValueKey('immersive_seek_osd'),
          constraints: const BoxConstraints(minWidth: 168, maxWidth: 260),
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          decoration: BoxDecoration(
            color: Colors.black.withValues(alpha: 0.76),
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: Colors.white24),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    isForward
                        ? Icons.fast_forward_rounded
                        : Icons.fast_rewind_rounded,
                    color: const Color(0xFFFFE066),
                    size: 24,
                  ),
                  const SizedBox(width: 8),
                  Text(
                    '${isForward ? '+' : '-'}${absSec}s',
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 18,
                      fontWeight: FontWeight.w700,
                      fontFeatures: [FontFeature.tabularFigures()],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Text(
                totalMs > 0
                    ? '${myDouyinFormatDuration(_position.inSeconds)} / ${myDouyinFormatDuration((totalMs / 1000).round())}'
                    : myDouyinFormatDuration(_position.inSeconds),
                style: const TextStyle(
                  color: Colors.white70,
                  fontSize: 12,
                  fontFeatures: [FontFeature.tabularFigures()],
                ),
              ),
              if (totalMs > 0) ...[
                const SizedBox(height: 8),
                ClipRRect(
                  borderRadius: BorderRadius.circular(99),
                  child: LinearProgressIndicator(
                    value: progress,
                    minHeight: 3.5,
                    backgroundColor: Colors.white24,
                    valueColor: const AlwaysStoppedAnimation<Color>(
                      Color(0xFFFE2C55),
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  void _handleVerticalPointerSignal(PointerSignalEvent event) {
    if (event is! PointerScrollEvent) return;
    if (_loadingStream) return;
    final dx = event.scrollDelta.dx;
    final dy = event.scrollDelta.dy;
    if (dy == 0 || dx.abs() > dy.abs()) return;
    final now = DateTime.now();
    if (now.difference(_lastWheelSwitchAt) < const Duration(milliseconds: 650)) {
      _wheelDeltaAccum = 0;
      return;
    }
    if ((_wheelDeltaAccum > 0 && dy < 0) || (_wheelDeltaAccum < 0 && dy > 0)) {
      _wheelDeltaAccum = 0;
    }
    _wheelDeltaAccum += dy;
    if (_wheelDeltaAccum.abs() < 40) return;

    final goNext = _wheelDeltaAccum > 0;
    _wheelDeltaAccum = 0;
    _lastWheelSwitchAt = now;
    if (goNext) {
      unawaited(_playNextTarget());
    } else {
      unawaited(_playPreviousTarget());
    }
  }

  bool get _canAttemptLoadMore => widget.onLoadMore != null && _playlistHasMore;

  void _prefetchMoreIfNearEnd() {
    if (!_canAttemptLoadMore || _loadingMorePlaylist) return;
    if (_playlistIndex >= 0 && _playlistIndex >= _playlist.length - 3) {
      unawaited(_loadMorePlaylistItems());
    }
  }

  Future<List<MyDouyinMediaCard>> _loadMorePlaylistItems() async {
    final existingFuture = _loadMorePlaylistFuture;
    if (existingFuture != null) return await existingFuture;
    final loader = widget.onLoadMore;
    if (loader == null || !_playlistHasMore) return const [];

    final future = () async {
      if (mounted) setState(() => _loadingMorePlaylist = true);
      try {
        final more = await loader();
        final seen = {
          for (final item in _playlist) '${item.source}:${item.id}',
        };
        final added = <MyDouyinMediaCard>[];
        for (final item in more) {
          if (seen.add('${item.source}:${item.id}')) {
            added.add(item);
          }
        }
        if (mounted) {
          setState(() {
            if (added.isNotEmpty) {
              _playlist = [..._playlist, ...added];
            } else {
              _playlistHasMore = false;
            }
            _loadingMorePlaylist = false;
          });
        }
        return added;
      } catch (_) {
        if (mounted) setState(() => _loadingMorePlaylist = false);
        return const <MyDouyinMediaCard>[];
      }
    }();

    _loadMorePlaylistFuture = future;
    try {
      return await future;
    } finally {
      if (_loadMorePlaylistFuture == future) {
        _loadMorePlaylistFuture = null;
      }
    }
  }

  Future<void> _playNextTarget() async {
    var target = _nextPlayableTarget();
    if (target == null && _canAttemptLoadMore) {
      await _loadMorePlaylistItems();
      if (!mounted) return;
      target = _nextPlayableTarget();
    }
    if (target == null) {
      final related = _detail?.related ?? const <MyDouyinMediaCard>[];
      if (related.isNotEmpty) {
        final seen = {
          for (final item in _playlist) '${item.source}:${item.id}',
        };
        final added = <MyDouyinMediaCard>[];
        for (final r in related) {
          if (seen.add('${r.source}:${r.id}')) added.add(r);
        }
        if (added.isNotEmpty) {
          setState(() => _playlist = [..._playlist, ...added]);
          target = _PlayableNavTarget.card(added.first);
        }
      }
    }
    if (target == null) return;
    if (target.episode != null) {
      await _startPlaySession(
        routeId: _selectedRouteId,
        episodeIndex: target.episode!.index,
        episodeId: target.episode!.id,
      );
    } else if (target.card != null) {
      await _loadDetailAndAutoPlay(target.card!);
    }
  }

  Future<void> _playPreviousTarget() async {
    final target = _prevPlayableTarget();
    if (target == null) return;
    if (target.episode != null) {
      await _startPlaySession(
        routeId: _selectedRouteId,
        episodeIndex: target.episode!.index,
        episodeId: target.episode!.id,
      );
    } else if (target.card != null) {
      await _loadDetailAndAutoPlay(target.card!);
    }
  }

  void _cancelAutoNextEpisode() {
    _autoNextTimer?.cancel();
    _autoNextTimer = null;
    if (_autoAdvancingEpisode && mounted) {
      setState(() => _autoAdvancingEpisode = false);
    } else {
      _autoAdvancingEpisode = false;
    }
  }

  void _handlePlaybackCompleted() {
    if (!mounted) return;
    if (_session?.isLive == true || (_session?.photos.isNotEmpty ?? false)) {
      return;
    }
    _controlsHideTimer?.cancel();
    final next = _nextPlayableTarget();
    final shouldAutoPlayNextEpisode =
        _autoNextEpisode && next != null && next.episode != null;
    setState(() {
      _isCompleted = true;
      _controlsVisible = true;
      _autoAdvancingEpisode = shouldAutoPlayNextEpisode;
    });
    if (shouldAutoPlayNextEpisode) {
      _autoNextTimer?.cancel();
      _autoNextTimer = Timer(const Duration(milliseconds: 500), () {
        _autoNextTimer = null;
        if (!mounted || !_autoAdvancingEpisode) return;
        _autoAdvancingEpisode = false;
        unawaited(_playNextTarget());
      });
    }
  }

  Future<void> _replayCurrent() async {
    _cancelAutoNextEpisode();
    setState(() => _isCompleted = false);
    final player = _player;
    if (player != null) {
      await player.seek(Duration.zero);
      await player.play();
    } else {
      await _startPlaySession(
        routeId: _selectedRouteId,
        episodeIndex: _selectedEpisodeIndex,
      );
    }
  }

  static String _formatCompactCount(int value) {
    if (value <= 0) return '';
    if (value >= 10000) {
      final w = value / 10000.0;
      return '${w.toStringAsFixed(w >= 10 ? 0 : 1)}w';
    }
    return value.toString();
  }

  String _modeDisplayName(String source) {
    switch (source.toLowerCase()) {
      case 'douyin':
        return '抖音';
      case 'hongguo':
        return '红果';
      case 'tiktok':
        return 'TikTok';
      default:
        return source.toUpperCase();
    }
  }

  @override
  Widget build(BuildContext context) {
    final card = _detail?.card ?? _activeCard ?? widget.card;
    if (_isImmersiveMode) {
      return _buildVerticalOfficialPlayer(card);
    }
    final isWide = MediaQuery.sizeOf(context).width >= 960;

    return Scaffold(
      backgroundColor: VideoPlatformTheme.bgPrimary,
      appBar: _isFullscreen
          ? null
          : AppBar(
              backgroundColor: VideoPlatformTheme.bgElevated,
              foregroundColor: VideoPlatformTheme.textPrimary,
              title: Text(
                _session?.title.isNotEmpty == true
                    ? _session!.title
                    : card.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
              ),
              actions: [
                TextButton.icon(
                  key: const ValueKey('enter_immersive_mode_btn'),
                  onPressed: () {
                    _resetConfirmKeyState();
                    setState(() {
                      _buttonSelectMode = false;
                      _isImmersiveMode = true;
                    });
                    WidgetsBinding.instance.addPostFrameCallback((_) {
                      if (mounted && _isImmersiveMode) {
                        _verticalFocusNode.requestFocus();
                      }
                    });
                  },
                  icon: const Icon(Icons.smartphone_rounded, size: 16),
                  label: const Text('沉浸模式', style: TextStyle(fontSize: 12)),
                ),
                if (_player != null && (_session?.photos.isEmpty ?? true))
                  TextButton(
                    onPressed: _toggleSoftwareDecode,
                    child: Text(
                      _useSoftwareDecode ? '软解' : '硬解',
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w700,
                        color: _useSoftwareDecode
                            ? VideoPlatformTheme.warning
                            : VideoPlatformTheme.accent,
                      ),
                    ),
                  ),
                if (_session != null && _session!.subtitles.isNotEmpty)
                  PopupMenuButton<String>(
                    icon: Icon(
                      _selectedSubtitleId.isNotEmpty
                          ? Icons.subtitles_rounded
                          : Icons.subtitles_outlined,
                      size: 20,
                    ),
                    tooltip: '字幕选择',
                    onSelected: (id) {
                      if (id == '_off') {
                        unawaited(_selectSubtitle(null));
                      } else {
                        for (final sub in _session!.subtitles) {
                          if (sub.id == id) {
                            unawaited(_selectSubtitle(sub));
                            break;
                          }
                        }
                      }
                    },
                    itemBuilder: (_) => [
                      const PopupMenuItem(value: '_off', child: Text('关闭字幕')),
                      ..._session!.subtitles.map(
                        (s) => PopupMenuItem(
                          value: s.id,
                          child: Text(
                            '${s.label.isNotEmpty ? s.label : s.lang}'
                            '${s.id == _selectedSubtitleId ? ' ✓' : ''}',
                          ),
                        ),
                      ),
                    ],
                  ),
                IconButton(
                  tooltip: _danmakuEnabled ? '关闭弹幕' : '开启弹幕',
                  icon: Icon(
                    _danmakuEnabled
                        ? Icons.comment_rounded
                        : Icons.comments_disabled_outlined,
                    size: 20,
                    color: _danmakuEnabled
                        ? VideoPlatformTheme.accent
                        : VideoPlatformTheme.textMuted,
                  ),
                  onPressed: () {
                    setState(() {
                      _danmakuEnabled = !_danmakuEnabled;
                      if (!_danmakuEnabled) _activeDanmaku.clear();
                    });
                  },
                ),
              ],
            ),
      body: _isFullscreen
          ? _buildPlayerStage(fullscreen: true)
          : (isWide
              ? Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      flex: 7,
                      child: SingleChildScrollView(
                        padding: const EdgeInsets.all(16),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            _buildPlayerStage(),
                            const SizedBox(height: 12),
                            _buildControlsBar(),
                            const SizedBox(height: 14),
                            _buildInfoAndActions(card),
                          ],
                        ),
                      ),
                    ),
                    Container(
                      width: 340,
                      decoration: BoxDecoration(
                        color: VideoPlatformTheme.bgElevated,
                        border: Border(
                          left: BorderSide(color: VideoPlatformTheme.borderSubtle),
                        ),
                      ),
                      child: _buildSidePanel(),
                    ),
                  ],
                )
              : ListView(
                  children: [
                    _buildPlayerStage(),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(12, 10, 12, 6),
                      child: _buildControlsBar(),
                    ),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      child: _buildInfoAndActions(card),
                    ),
                    const SizedBox(height: 12),
                    _buildSidePanel(scrollable: false),
                  ],
                )),
    );
  }

  Widget _buildPlayerStage({bool fullscreen = false}) {
    final session = _session;
    final hasPhotos = session != null && session.photos.isNotEmpty;

    Widget stageContent;
    if (hasPhotos) {
      stageContent = _buildPhotoGallery(session.photos);
    } else if (_loadingStream || (_loadingDetail && session == null)) {
      stageContent = const Center(
        child: CircularProgressIndicator(),
      );
    } else if (_errorMessage.isNotEmpty && session == null) {
      stageContent = Center(
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.error_outline_rounded, size: 36, color: VideoPlatformTheme.danger),
              const SizedBox(height: 8),
              Text(
                _errorMessage,
                textAlign: TextAlign.center,
                style: TextStyle(color: VideoPlatformTheme.textSecondary, fontSize: 13),
              ),
              const SizedBox(height: 12),
              FilledButton.icon(
                onPressed: () => _startPlaySession(
                  routeId: _selectedRouteId,
                  episodeIndex: _selectedEpisodeIndex,
                ),
                icon: const Icon(Icons.refresh_rounded, size: 16),
                label: const Text('重试播放'),
              ),
            ],
          ),
        ),
      );
    } else if (_videoController != null) {
      stageContent = Video(
        controller: _videoController!,
        controls: (_session?.isLive == true)
            ? NoVideoControls
            : AdaptiveVideoControls,
      );
    } else {
      stageContent = Center(
        child: Text(
          session != null ? '已就绪：${session.title}' : '等待加载播放源',
          style: const TextStyle(color: Colors.white70, fontSize: 13),
        ),
      );
    }

    final box = Container(
      color: Colors.black,
      child: Stack(
        fit: StackFit.expand,
        children: [
          stageContent,
          if (_danmakuEnabled && _activeDanmaku.isNotEmpty && !hasPhotos)
            IgnorePointer(
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final now = DateTime.now();
                  return Stack(
                    children: _activeDanmaku.map((d) {
                      final elapsed = now.difference(d.spawnedAt).inMilliseconds / 7000.0;
                      final progress = elapsed.clamp(0.0, 1.0);
                      final top = 12.0 + d.lane * 28.0;
                      final left = d.item.mode == 4 || d.item.mode == 5
                          ? constraints.maxWidth * 0.25
                          : constraints.maxWidth * (1.0 - progress * 1.35);
                      return Positioned(
                        key: ValueKey('dm_${d.id}'),
                        top: top,
                        left: left,
                        child: Text(
                          d.item.text,
                          style: TextStyle(
                            color: d.item.resolvedColor,
                            fontSize: 15,
                            fontWeight: FontWeight.w600,
                            shadows: const [
                              Shadow(blurRadius: 3, color: Colors.black87, offset: Offset(1, 1)),
                            ],
                          ),
                        ),
                      );
                    }).toList(),
                  );
                },
              ),
            ),
          if (_currentSubtitleText.isNotEmpty && !hasPhotos)
            Positioned(
              left: 20,
              right: 20,
              bottom: fullscreen ? 52 : 42,
              child: IgnorePointer(
                child: Center(
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                    decoration: BoxDecoration(
                      color: Colors.black.withValues(alpha: 0.65),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Text(
                      _currentSubtitleText,
                      textAlign: TextAlign.center,
                      style: const TextStyle(color: Colors.white, fontSize: 14, height: 1.3),
                    ),
                  ),
                ),
              ),
            ),
          if (_isH5eEncryptedCctv && !_h5eBannerDismissed && !hasPhotos)
            Positioned(
              left: 16,
              right: 16,
              top: 16,
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 540),
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                    decoration: BoxDecoration(
                      color: Colors.black.withValues(alpha: 0.82),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(
                        color: VideoPlatformTheme.warning.withValues(alpha: 0.7),
                      ),
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Icon(
                              Icons.lock_outline_rounded,
                              size: 18,
                              color: VideoPlatformTheme.warning,
                            ),
                            const SizedBox(width: 8),
                            const Expanded(
                              child: Text(
                                '央视 H5E 加密直播流（暂无法解密视频画面）',
                                style: TextStyle(
                                  color: Colors.white,
                                  fontSize: 13,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ),
                            IconButton(
                              onPressed: () =>
                                  setState(() => _h5eBannerDismissed = true),
                              icon: const Icon(Icons.close_rounded,
                                  size: 16, color: Colors.white70),
                              visualDensity: VisualDensity.compact,
                              padding: EdgeInsets.zero,
                              constraints: const BoxConstraints(),
                            ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        const Text(
                          '该线路（cdrm）为 H.264 NAL 加密流，无界面版 mydouyin-web 未内置浏览器 WASM 解密模块，播放器会显示灰屏（仅声音正常）。建议切换到「伴音」收听，或使用主界面的「电视直播」标签观看明文源。',
                          style: TextStyle(
                            color: Colors.white70,
                            fontSize: 12,
                            height: 1.4,
                          ),
                        ),
                        if (session != null &&
                            session.qualities.any((q) => q.id == 'audio'))
                          Padding(
                            padding: const EdgeInsets.only(top: 8),
                            child: Wrap(
                              spacing: 8,
                              children: [
                                FilledButton.tonalIcon(
                                  onPressed: () => unawaited(
                                    _startPlaySession(
                                      routeId: _selectedRouteId,
                                      episodeIndex: _selectedEpisodeIndex,
                                      quality: 'audio',
                                    ),
                                  ),
                                  icon: const Icon(Icons.headphones_rounded, size: 16),
                                  label: const Text('切到伴音收听'),
                                ),
                              ],
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          if (_isCompleted && !hasPhotos && !(_session?.isLive ?? false))
            _buildCompletionOverlay(),
          if (fullscreen)
            Positioned(
              top: 16,
              right: 16,
              child: _hudLayer(
                visible: _controlsVisible || !_isPlaying || _isCompleted,
                child: IconButton.filledTonal(
                  onPressed: () {
                    _controlsHideTimer?.cancel();
                    setState(() {
                      _isFullscreen = false;
                      _controlsVisible = true;
                    });
                  },
                  icon: const Icon(Icons.fullscreen_exit_rounded),
                ),
              ),
            ),
        ],
      ),
    );

    if (fullscreen) {
      return MouseRegion(
        onHover: (_) => _wakeControls(),
        onEnter: (_) => _wakeControls(),
        child: GestureDetector(
          behavior: HitTestBehavior.translucent,
          onTap: () {
            if (!_controlsVisible) {
              _wakeControls();
            } else {
              _scheduleControlsAutoHide();
            }
          },
          child: box,
        ),
      );
    }
    return ClipRRect(
      borderRadius: BorderRadius.circular(12),
      child: AspectRatio(
        aspectRatio: 16 / 9,
        child: box,
      ),
    );
  }

  Widget _buildPhotoGallery(List<MyDouyinSessionPhoto> photos) {
    return Stack(
      children: [
        PageView.builder(
          controller: _photoPageController,
          itemCount: photos.length,
          onPageChanged: (idx) => setState(() => _photoIndex = idx),
          itemBuilder: (context, index) {
            final url = widget.service.resolveMediaUrl(photos[index].url);
            return InteractiveViewer(
              child: Image.network(
                url,
                headers: widget.service.mediaHeaders,
                fit: BoxFit.contain,
                errorBuilder: (_, __, ___) => const Center(
                  child: Icon(Icons.broken_image_outlined, color: Colors.white54, size: 40),
                ),
              ),
            );
          },
        ),
        Positioned(
          top: 12,
          right: 12,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
            decoration: BoxDecoration(
              color: Colors.black.withValues(alpha: 0.6),
              borderRadius: BorderRadius.circular(99),
            ),
            child: Text(
              '${_photoIndex + 1} / ${photos.length}',
              style: const TextStyle(color: Colors.white, fontSize: 12),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildControlsBar() {
    final session = _session;
    if (session == null) return const SizedBox.shrink();
    final totalMs = (_duration.inMilliseconds > 0
            ? _duration.inMilliseconds
            : session.durationSec * 1000)
        .toDouble();
    final curMs = _position.inMilliseconds.toDouble().clamp(0.0, totalMs > 0 ? totalMs : 1.0);

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: VideoPlatformTheme.bgCard,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: VideoPlatformTheme.borderSubtle),
      ),
      child: Column(
        children: [
          if (!session.isLive && totalMs > 0 && session.photos.isEmpty)
            Row(
              children: [
                Text(
                  myDouyinFormatDuration(_position.inSeconds),
                  style: TextStyle(fontSize: 11.5, color: VideoPlatformTheme.textSecondary),
                ),
                Expanded(
                  child: Slider(
                    value: curMs,
                    max: totalMs,
                    onChanged: (v) {
                      _player?.seek(Duration(milliseconds: v.round()));
                    },
                  ),
                ),
                Text(
                  myDouyinFormatDuration((totalMs / 1000).round()),
                  style: TextStyle(fontSize: 11.5, color: VideoPlatformTheme.textSecondary),
                ),
              ],
            ),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              if (session.photos.isEmpty)
                IconButton.filledTonal(
                  onPressed: () {
                    if (_isPlaying) {
                      _player?.pause();
                    } else {
                      if (_isCompleted) {
                        unawaited(_replayCurrent());
                      } else {
                        _player?.play();
                      }
                    }
                  },
                  icon: Icon(_isPlaying ? Icons.pause_rounded : Icons.play_arrow_rounded, size: 18),
                  visualDensity: VisualDensity.compact,
                ),
              if (!session.isLive && _prevPlayableTarget() != null)
                IconButton(
                  tooltip: '上一个',
                  onPressed: () => unawaited(_playPreviousTarget()),
                  icon: const Icon(Icons.skip_previous_rounded, size: 20),
                  visualDensity: VisualDensity.compact,
                ),
              if (!session.isLive && _nextPlayableTarget() != null)
                IconButton(
                  tooltip: _nextPlayableTarget()!.label,
                  onPressed: () => unawaited(_playNextTarget()),
                  icon: const Icon(Icons.skip_next_rounded, size: 20),
                  visualDensity: VisualDensity.compact,
                ),
              if (session.isLive)
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                  decoration: BoxDecoration(
                    color: VideoPlatformTheme.danger.withValues(alpha: 0.2),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Text(
                    '直播中',
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w700,
                      color: VideoPlatformTheme.danger,
                    ),
                  ),
                ),
              if (session.qualities.isNotEmpty)
                DropdownButtonHideUnderline(
                  child: DropdownButton<String>(
                    value: session.qualities.any((q) => q.id == _selectedQualityId)
                        ? _selectedQualityId
                        : session.qualities.first.id,
                    dropdownColor: VideoPlatformTheme.bgElevated,
                    style: TextStyle(fontSize: 12.5, color: VideoPlatformTheme.textPrimary),
                    items: session.qualities
                        .map(
                          (q) => DropdownMenuItem(
                            value: q.id,
                            child: Text(q.label.isNotEmpty ? q.label : q.id),
                          ),
                        )
                        .toList(),
                    onChanged: (qId) {
                      if (qId == null || qId == _selectedQualityId) return;
                      unawaited(
                        _startPlaySession(
                          routeId: _selectedRouteId,
                          episodeIndex: _selectedEpisodeIndex,
                          quality: qId,
                          audioTrack: _selectedAudioTrackId,
                          keepPosition: !session.isLive,
                        ),
                      );
                    },
                  ),
                ),
              if (session.audioTracks.length > 1)
                DropdownButtonHideUnderline(
                  child: DropdownButton<String>(
                    value: session.audioTracks.any((t) => t.id == _selectedAudioTrackId)
                        ? _selectedAudioTrackId
                        : session.audioTracks.first.id,
                    dropdownColor: VideoPlatformTheme.bgElevated,
                    style: TextStyle(fontSize: 12.5, color: VideoPlatformTheme.textPrimary),
                    items: session.audioTracks
                        .map(
                          (t) => DropdownMenuItem(
                            value: t.id,
                            child: Text(t.label.isNotEmpty ? t.label : t.id),
                          ),
                        )
                        .toList(),
                    onChanged: (tId) {
                      if (tId == null || tId == _selectedAudioTrackId) return;
                      unawaited(
                        _startPlaySession(
                          routeId: _selectedRouteId,
                          episodeIndex: _selectedEpisodeIndex,
                          quality: _selectedQualityId,
                          audioTrack: tId,
                          keepPosition: true,
                        ),
                      );
                    },
                  ),
                ),
              if (!session.isLive && session.photos.isEmpty)
                PopupMenuButton<double>(
                  initialValue: _playbackRate,
                  tooltip: '倍速',
                  onSelected: (rate) {
                    setState(() => _playbackRate = rate);
                    _player?.setRate(rate);
                  },
                  itemBuilder: (_) => const [0.75, 1.0, 1.25, 1.5, 2.0]
                      .map(
                        (r) => PopupMenuItem(value: r, child: Text('${r}x')),
                      )
                      .toList(),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                    child: Text(
                      '${_playbackRate}x',
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: VideoPlatformTheme.accent,
                      ),
                    ),
                  ),
                ),
              IconButton(
                tooltip: '网页全屏',
                onPressed: () => setState(() => _isFullscreen = true),
                icon: const Icon(Icons.fullscreen_rounded, size: 20),
                visualDensity: VisualDensity.compact,
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildInfoAndActions(MyDouyinMediaCard card) {
    final detail = _detail;
    final session = _session;
    final title = session?.title.isNotEmpty == true ? session!.title : card.title;
    final author = session?.author.isNotEmpty == true ? session!.author : card.author;
    final desc = detail?.description.isNotEmpty == true
        ? detail!.description
        : (session?.description ?? '');

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          title,
          style: TextStyle(
            fontSize: 18,
            fontWeight: FontWeight.w700,
            color: VideoPlatformTheme.textPrimary,
          ),
        ),
        const SizedBox(height: 6),
        Wrap(
          spacing: 8,
          runSpacing: 6,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
              decoration: BoxDecoration(
                color: myDouyinDefaultModeColor(card.source).withValues(alpha: 0.2),
                borderRadius: BorderRadius.circular(5),
              ),
              child: Text(
                card.source.toUpperCase(),
                style: TextStyle(
                  fontSize: 10.5,
                  fontWeight: FontWeight.w700,
                  color: myDouyinDefaultModeColor(card.source),
                ),
              ),
            ),
            if (author.isNotEmpty)
              Text(
                author,
                style: TextStyle(fontSize: 13, color: VideoPlatformTheme.textSecondary),
              ),
            if (detail != null && detail.year.isNotEmpty)
              Text(detail.year, style: TextStyle(fontSize: 12, color: VideoPlatformTheme.textMuted)),
            if (detail != null && detail.area.isNotEmpty)
              Text(detail.area, style: TextStyle(fontSize: 12, color: VideoPlatformTheme.textMuted)),
            if (session != null && session.pubTime.isNotEmpty)
              Text(session.pubTime, style: TextStyle(fontSize: 12, color: VideoPlatformTheme.textMuted)),
          ],
        ),
        const SizedBox(height: 12),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            if (_actions.canLike)
              OutlinedButton.icon(
                onPressed: () => _toggleInteraction('like'),
                icon: Icon(
                  _actions.liked ? Icons.thumb_up_rounded : Icons.thumb_up_outlined,
                  size: 16,
                  color: _actions.liked ? VideoPlatformTheme.accent : null,
                ),
                label: Text(_actions.likeCount > 0 ? '${_actions.likeCount}' : '点赞'),
              ),
            OutlinedButton.icon(
              onPressed: () => _toggleInteraction('collect'),
              icon: Icon(
                _actions.collected ? Icons.bookmark_rounded : Icons.bookmark_outline_rounded,
                size: 16,
                color: _actions.collected ? VideoPlatformTheme.accent : null,
              ),
              label: Text(_actions.collected ? '已收藏' : '收藏'),
            ),
            if (_actions.canFollow)
              OutlinedButton.icon(
                onPressed: () => _toggleInteraction('follow'),
                icon: Icon(
                  _actions.followed ? Icons.check_rounded : Icons.add_rounded,
                  size: 16,
                  color: _actions.followed ? VideoPlatformTheme.success : null,
                ),
                label: Text(_actions.followed ? '已关注' : '关注'),
              ),
            if (widget.directStreamUrl == null && !(_session?.isLive ?? false))
              OutlinedButton.icon(
                onPressed: _queueOfflineDownload,
                icon: const Icon(Icons.download_rounded, size: 16),
                label: const Text('离线下载'),
              ),
            if (card.source == 'douyin' && widget.directStreamUrl == null)
              OutlinedButton.icon(
                onPressed: _openDouyinShareDialog,
                icon: const Icon(Icons.share_rounded, size: 16),
                label: const Text('分享给好友'),
              ),
            if (_session?.canSetSkip == true)
              OutlinedButton.icon(
                onPressed: _openSkipDialog,
                icon: const Icon(Icons.skip_next_rounded, size: 16),
                label: const Text('片头片尾'),
              ),
          ],
        ),
        if (_session?.isLive == true) ...[
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _liveChatCtrl,
                  textInputAction: TextInputAction.send,
                  onSubmitted: (_) => _submitLiveChat(),
                  decoration: InputDecoration(
                    hintText: '发送直播弹幕...',
                    isDense: true,
                    filled: true,
                    fillColor: VideoPlatformTheme.bgInput,
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(8),
                      borderSide: BorderSide.none,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              FilledButton(
                onPressed: _sendingLiveChat ? null : _submitLiveChat,
                child: const Text('发送'),
              ),
            ],
          ),
        ],
        if (detail != null && detail.sources.length > 1) ...[
          const SizedBox(height: 14),
          Text(
            '多源切换',
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w600,
              color: VideoPlatformTheme.textPrimary,
            ),
          ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: detail.sources.map((src) {
              return ChoiceChip(
                label: Text(src.name),
                selected: src.active,
                onSelected: (_) {
                  unawaited(
                    _loadDetailAndAutoPlay(
                      MyDouyinMediaCard(
                        source: card.source,
                        id: src.id,
                        title: card.title,
                        cover: card.cover,
                      ),
                    ),
                  );
                },
              );
            }).toList(),
          ),
        ],
        if (desc.isNotEmpty) ...[
          const SizedBox(height: 14),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: VideoPlatformTheme.bgCard,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: VideoPlatformTheme.borderSubtle),
            ),
            child: SelectableText(
              desc,
              style: TextStyle(
                fontSize: 12.5,
                height: 1.5,
                color: VideoPlatformTheme.textSecondary,
              ),
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildSidePanel({bool scrollable = true}) {
    final tabBar = Padding(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 6),
      child: Row(
        children: [
          ChoiceChip(
            label: const Text('选集 / 推荐'),
            selected: _sideTabIndex == 0,
            onSelected: (_) => setState(() => _sideTabIndex = 0),
          ),
          const SizedBox(width: 8),
          ChoiceChip(
            label: Text('评论${_comments.isNotEmpty ? ' (${_comments.length})' : ''}'),
            selected: _sideTabIndex == 1,
            onSelected: (_) {
              setState(() => _sideTabIndex = 1);
              if (_comments.isEmpty && widget.directStreamUrl == null) {
                unawaited(_loadComments());
              }
            },
          ),
        ],
      ),
    );

    if (_sideTabIndex == 1) {
      final commentsContent = _buildCommentsSection();
      if (scrollable) {
        return Column(
          children: [
            tabBar,
            Expanded(child: commentsContent),
          ],
        );
      }
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          tabBar,
          SizedBox(height: 360, child: commentsContent),
        ],
      );
    }

    final detail = _detail;
    final routes = detail?.routes ?? const [];
    final episodes = _currentEpisodes;
    final related = detail?.related ?? const [];

    final children = <Widget>[
      if (routes.length > 1) ...[
        Text(
          '播放线路',
          style: TextStyle(
            fontSize: 13,
            fontWeight: FontWeight.w700,
            color: VideoPlatformTheme.textPrimary,
          ),
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 6,
          runSpacing: 6,
          children: routes.map((r) {
            final selected = r.id == _selectedRouteId;
            return ChoiceChip(
              label: Text(r.name.isNotEmpty ? r.name : r.id),
              selected: selected,
              onSelected: (_) {
                setState(() => _selectedRouteId = r.id);
                if (r.episodes.isNotEmpty) {
                  unawaited(
                    _startPlaySession(
                      routeId: r.id,
                      episodeIndex: r.episodes.first.index,
                      episodeId: r.episodes.first.id,
                    ),
                  );
                }
              },
            );
          }).toList(),
        ),
        const SizedBox(height: 14),
      ],
      if (episodes.isNotEmpty) ...[
        Text(
          '选集 (${episodes.length})',
          style: TextStyle(
            fontSize: 13,
            fontWeight: FontWeight.w700,
            color: VideoPlatformTheme.textPrimary,
          ),
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 6,
          runSpacing: 6,
          children: episodes.map((ep) {
            final active = ep.index == _selectedEpisodeIndex;
            return TvInkWell(
              borderRadius: BorderRadius.circular(8),
              onTap: ep.locked
                  ? null
                  : () {
                      unawaited(
                        _startPlaySession(
                          routeId: _selectedRouteId,
                          episodeIndex: ep.index,
                          episodeId: ep.id,
                        ),
                      );
                    },
              child: Container(
                constraints: const BoxConstraints(minWidth: 56, maxWidth: 150),
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                decoration: BoxDecoration(
                  color: active
                      ? VideoPlatformTheme.accent.withValues(alpha: 0.2)
                      : VideoPlatformTheme.bgCard,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(
                    color: active
                        ? VideoPlatformTheme.accent
                        : VideoPlatformTheme.borderSubtle,
                  ),
                ),
                child: Text(
                  ep.displayTitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: active ? FontWeight.w700 : FontWeight.w500,
                    color: ep.locked
                        ? VideoPlatformTheme.textMuted
                        : (active
                            ? VideoPlatformTheme.accent
                            : VideoPlatformTheme.textPrimary),
                  ),
                ),
              ),
            );
          }).toList(),
        ),
        const SizedBox(height: 16),
      ],
      if (related.isNotEmpty) ...[
        Text(
          '相关推荐',
          style: TextStyle(
            fontSize: 13,
            fontWeight: FontWeight.w700,
            color: VideoPlatformTheme.textPrimary,
          ),
        ),
        const SizedBox(height: 8),
        ...related.take(12).map((item) {
          final coverUrl = widget.service.resolveMediaUrl(item.cover);
          return Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: TvInkWell(
              borderRadius: BorderRadius.circular(8),
              onTap: () => _loadDetailAndAutoPlay(item),
              child: Container(
                padding: const EdgeInsets.all(6),
                decoration: BoxDecoration(
                  color: VideoPlatformTheme.bgCard,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: VideoPlatformTheme.borderSubtle),
                ),
                child: Row(
                  children: [
                    ClipRRect(
                      borderRadius: BorderRadius.circular(6),
                      child: SizedBox(
                        width: 88,
                        height: 50,
                        child: coverUrl.isNotEmpty
                            ? Image.network(
                                coverUrl,
                                headers: widget.service.mediaHeaders,
                                fit: BoxFit.cover,
                                errorBuilder: (_, __, ___) => Container(
                                  color: VideoPlatformTheme.bgInput,
                                  child: const Icon(Icons.movie_outlined, size: 18),
                                ),
                              )
                            : Container(
                                color: VideoPlatformTheme.bgInput,
                                child: const Icon(Icons.movie_outlined, size: 18),
                              ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            item.title,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: VideoPlatformTheme.textPrimary,
                            ),
                          ),
                          if (item.author.isNotEmpty)
                            Text(
                              item.author,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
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
            ),
          );
        }),
      ],
    ];

    if (children.isEmpty) {
      return Padding(
        padding: const EdgeInsets.all(16),
        child: Text(
          _loadingDetail ? '正在加载剧集与推荐...' : '暂无更多选集或推荐',
          style: TextStyle(fontSize: 12.5, color: VideoPlatformTheme.textMuted),
        ),
      );
    }

    if (scrollable) {
      return Column(
        children: [
          tabBar,
          Expanded(
            child: ListView(
              padding: const EdgeInsets.all(14),
              children: children,
            ),
          ),
        ],
      );
    }
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          tabBar,
          ...children,
        ],
      ),
    );
  }

  Widget _buildCommentsSection() {
    final card = _activeCard ?? widget.card;
    return Column(
      children: [
        Expanded(
          child: _loadingComments && _comments.isEmpty
              ? const Center(child: CircularProgressIndicator())
              : (_comments.isEmpty
                  ? Center(
                      child: Text(
                        '暂无评论',
                        style: TextStyle(fontSize: 12.5, color: VideoPlatformTheme.textMuted),
                      ),
                    )
                  : ListView.separated(
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                      itemCount: _comments.length + (_commentsHasMore ? 1 : 0),
                      separatorBuilder: (_, __) => const Divider(height: 1),
                      itemBuilder: (_, idx) {
                        if (idx >= _comments.length) {
                          return TextButton(
                            onPressed: _loadingComments ? null : () => _loadComments(append: true),
                            child: const Text('加载更多评论'),
                          );
                        }
                        final c = _comments[idx];
                        final translated = _translatedComments[c.id];
                        return Padding(
                          padding: const EdgeInsets.symmetric(vertical: 8),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  Expanded(
                                    child: Text(
                                      c.author,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 12,
                                        fontWeight: FontWeight.w700,
                                        color: VideoPlatformTheme.textPrimary,
                                      ),
                                    ),
                                  ),
                                  Text(
                                    c.timeText,
                                    style: TextStyle(
                                      fontSize: 10.5,
                                      color: VideoPlatformTheme.textMuted,
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 4),
                              SelectableText(
                                c.text,
                                style: TextStyle(
                                  fontSize: 12.5,
                                  color: VideoPlatformTheme.textSecondary,
                                  height: 1.4,
                                ),
                              ),
                              if (translated != null && translated.isNotEmpty) ...[
                                const SizedBox(height: 4),
                                Text(
                                  '译：$translated',
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: VideoPlatformTheme.accent,
                                  ),
                                ),
                              ],
                              const SizedBox(height: 4),
                              Row(
                                children: [
                                  InkWell(
                                    onTap: () async {
                                      try {
                                        final next = !c.liked;
                                        await widget.service.likeComment(
                                          card.source,
                                          id: card.id,
                                          commentId: c.id,
                                          like: next,
                                        );
                                        if (!mounted) return;
                                        setState(() {
                                          _comments = _comments.map((it) {
                                            if (it.id != c.id) return it;
                                            return it.copyWith(
                                              liked: next,
                                              likeCount: (it.likeCount + (next ? 1 : -1))
                                                  .clamp(0, 1 << 30),
                                            );
                                          }).toList();
                                        });
                                        _commentsVersion.value++;
                                      } catch (_) {}
                                    },
                                    child: Row(
                                      children: [
                                        Icon(
                                          c.liked
                                              ? Icons.thumb_up_rounded
                                              : Icons.thumb_up_outlined,
                                          size: 13,
                                          color: c.liked
                                              ? VideoPlatformTheme.accent
                                              : VideoPlatformTheme.textMuted,
                                        ),
                                        const SizedBox(width: 4),
                                        Text(
                                          '${c.likeCount}',
                                          style: TextStyle(
                                            fontSize: 11,
                                            color: VideoPlatformTheme.textMuted,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                  if (c.translatable) ...[
                                    const SizedBox(width: 12),
                                    InkWell(
                                      onTap: () async {
                                        try {
                                          final res = await widget.service
                                              .translateComments(card.source, [c.text]);
                                          if (mounted && res.isNotEmpty && res.first.isNotEmpty) {
                                            setState(() => _translatedComments[c.id] = res.first);
                                            _commentsVersion.value++;
                                          }
                                        } catch (_) {}
                                      },
                                      child: Text(
                                        '翻译',
                                        style: TextStyle(
                                          fontSize: 11,
                                          color: VideoPlatformTheme.accent,
                                        ),
                                      ),
                                    ),
                                  ],
                                ],
                              ),
                            ],
                          ),
                        );
                      },
                    )),
        ),
        if (_commentsCanPost)
          Padding(
            padding: const EdgeInsets.all(8),
            child: Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _commentInputCtrl,
                    textInputAction: TextInputAction.send,
                    onSubmitted: (_) => _submitComment(),
                    style: const TextStyle(fontSize: 12.5),
                    decoration: InputDecoration(
                      hintText: '发表评论...',
                      isDense: true,
                      filled: true,
                      fillColor: VideoPlatformTheme.bgInput,
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(8),
                        borderSide: BorderSide.none,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                IconButton.filledTonal(
                  onPressed: _sendingComment ? null : _submitComment,
                  icon: const Icon(Icons.send_rounded, size: 17),
                ),
              ],
            ),
          ),
      ],
    );
  }

  Widget _buildCompletionOverlay() {
    final next = _nextPlayableTarget();
    final prev = _prevPlayableTarget();
    return Positioned.fill(
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () {
          if (next != null) {
            unawaited(_playNextTarget());
          } else {
            unawaited(_replayCurrent());
          }
        },
        child: Container(
          color: Colors.black.withValues(alpha: 0.62),
          alignment: Alignment.center,
          padding: const EdgeInsets.all(20),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  _autoAdvancingEpisode && next?.episode != null
                      ? '即将自动播放下一集：${next!.episode!.displayTitle}'
                      : (next != null ? '播放完毕，点击屏幕继续观看' : '播放完毕'),
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                    color: Colors.white70,
                    fontSize: 13,
                    fontWeight: FontWeight.w500,
                  ),
                ),
                const SizedBox(height: 14),
                if (next != null) ...[
                  FilledButton.icon(
                    style: FilledButton.styleFrom(
                      backgroundColor: const Color(0xFFFE2C55),
                      foregroundColor: Colors.white,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 22,
                        vertical: 12,
                      ),
                    ),
                    onPressed: () => unawaited(_playNextTarget()),
                    icon: const Icon(Icons.skip_next_rounded, size: 22),
                    label: Text(
                      next.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 14.5,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  const SizedBox(height: 10),
                ],
                Wrap(
                  spacing: 10,
                  runSpacing: 8,
                  alignment: WrapAlignment.center,
                  children: [
                    if (next != null && next.episode != null)
                      FilterChip(
                        label: Text(
                          _autoNextEpisode ? '自动连播: 开' : '自动连播: 关',
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 11.5,
                          ),
                        ),
                        selected: _autoNextEpisode,
                        backgroundColor: Colors.white12,
                        selectedColor: const Color(0xFFFE2C55).withValues(alpha: 0.45),
                        checkmarkColor: Colors.white,
                        onSelected: (v) {
                          setState(() => _autoNextEpisode = v);
                          if (!v) _cancelAutoNextEpisode();
                        },
                      ),
                    OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(
                        foregroundColor: Colors.white,
                        side: const BorderSide(color: Colors.white38),
                      ),
                      onPressed: () => unawaited(_replayCurrent()),
                      icon: const Icon(Icons.replay_rounded, size: 17),
                      label: const Text('重播'),
                    ),
                    if (_autoAdvancingEpisode)
                      OutlinedButton.icon(
                        style: OutlinedButton.styleFrom(
                          foregroundColor: Colors.white,
                          side: const BorderSide(color: Colors.white38),
                        ),
                        onPressed: _cancelAutoNextEpisode,
                        icon: const Icon(Icons.close_rounded, size: 17),
                        label: const Text('取消连播'),
                      ),
                    if (prev != null)
                      OutlinedButton.icon(
                        style: OutlinedButton.styleFrom(
                          foregroundColor: Colors.white,
                          side: const BorderSide(color: Colors.white38),
                        ),
                        onPressed: () => unawaited(_playPreviousTarget()),
                        icon: const Icon(Icons.skip_previous_rounded, size: 17),
                        label: const Text('上一个'),
                      ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildVerticalOfficialPlayer(MyDouyinMediaCard card) {
    final session = _session;
    final detail = _detail;
    final title =
        session?.title.isNotEmpty == true ? session!.title : card.title;
    final author =
        session?.author.isNotEmpty == true ? session!.author : card.author;
    final avatarUrl = widget.service.resolveMediaUrl(
      session?.authorAvatar ?? '',
    );
    final coverUrl = widget.service.resolveMediaUrl(
      session?.cover.isNotEmpty == true ? session!.cover : card.cover,
    );
    final desc = detail?.description.isNotEmpty == true
        ? detail!.description
        : (session?.description ?? '');
    final episodes = _currentEpisodes;
    final curEpPos = episodes.indexWhere((e) => e.index == _selectedEpisodeIndex);
    final nextTarget = _nextPlayableTarget();
    final prevTarget = _prevPlayableTarget();
    final totalMs = (_duration.inMilliseconds > 0
            ? _duration.inMilliseconds
            : (session?.durationSec ?? 0) * 1000)
        .toDouble();
    final curMs = _position.inMilliseconds
        .toDouble()
        .clamp(0.0, totalMs > 0 ? totalMs : 1.0);
    final screenSize = MediaQuery.sizeOf(context);
    final isWide = screenSize.width >= 720;
    final isShortHeight = screenSize.height < 520;
    final showHud = _buttonSelectMode ||
        _controlsVisible ||
        !_isPlaying ||
        _isCompleted ||
        _loadingStream ||
        (_errorMessage.isNotEmpty && session == null);

    if (_pendingFocusInitialHudButton && _buttonSelectMode && showHud) {
      _pendingFocusInitialHudButton = false;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _focusInitialHudButton();
      });
    }

    final showSeekBar = totalMs > 0 &&
        !(session?.isLive ?? false) &&
        (session?.photos.isEmpty ?? true);
    final quickBarBottom = showSeekBar ? 34.0 : 10.0;
    final metaBottom = showSeekBar
        ? (isShortHeight ? 66.0 : 72.0)
        : (isShortHeight ? 44.0 : 48.0);
    final railBottom = showSeekBar
        ? (isShortHeight ? 68.0 : 78.0)
        : (isShortHeight ? 46.0 : 54.0);

    return PopScope(
      canPop: !_buttonSelectMode,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _buttonSelectMode) {
          _exitButtonSelectMode(showHint: true);
        }
      },
      child: Scaffold(
        backgroundColor: Colors.black,
        body: Focus(
          focusNode: _verticalFocusNode,
          autofocus: true,
          onKeyEvent: _handleVerticalKeyEvent,
          child: MouseRegion(
            onHover: (_) {
              if (!_buttonSelectMode) _wakeControls();
            },
            onEnter: (_) {
              if (!_buttonSelectMode) _wakeControls();
            },
            child: SafeArea(
              child: FocusScope(
                node: _hudFocusScopeNode,
                descendantsAreFocusable: _buttonSelectMode,
                canRequestFocus: _buttonSelectMode,
                child: Stack(
            fit: StackFit.expand,
            children: [
              // Ambient blurred cover backdrop on wide desktop screens (Douyin/Hongguo web look)
              if (coverUrl.isNotEmpty)
                Positioned.fill(
                  child: ImageFiltered(
                    imageFilter: ImageFilter.blur(sigmaX: 28, sigmaY: 28),
                    child: Opacity(
                      opacity: isWide ? 0.34 : 0.18,
                      child: Image.network(
                        coverUrl,
                        headers: widget.service.mediaHeaders,
                        fit: BoxFit.cover,
                        errorBuilder: (_, __, ___) =>
                            const ColoredBox(color: Colors.black),
                      ),
                    ),
                  ),
                ),
              // Main interactive video canvas (tap play/pause, double-tap like, swipe up/down)
              Positioned.fill(
                child: Listener(
                  onPointerSignal: _handleVerticalPointerSignal,
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                  onTap: () {
                    if (_buttonSelectMode) {
                      _exitButtonSelectMode();
                      return;
                    }
                    if (_isCompleted) {
                      if (nextTarget != null) {
                        unawaited(_playNextTarget());
                      } else {
                        unawaited(_replayCurrent());
                      }
                      return;
                    }
                    if (!showHud) {
                      _wakeControls();
                      return;
                    }
                    _wakeControls();
                    if (_player != null) {
                      if (_isPlaying) {
                        _player!.pause();
                      } else {
                        _player!.play();
                      }
                    }
                  },
                  onDoubleTap: () {
                    if (_actions.canLike && !_actions.liked) {
                      unawaited(_toggleInteraction('like'));
                    }
                  },
                  onVerticalDragEnd: (details) {
                    final v = details.primaryVelocity ?? 0;
                    if (v < -260) {
                      unawaited(_playNextTarget());
                    } else if (v > 260) {
                      unawaited(_playPreviousTarget());
                    }
                  },
                  child: Center(
                    child: (session != null && session.photos.isNotEmpty)
                        ? _buildPhotoGallery(session.photos)
                        : (_loadingStream || (_loadingDetail && session == null))
                        ? const CircularProgressIndicator(color: Colors.white)
                        : (_errorMessage.isNotEmpty && session == null)
                            ? Padding(
                                padding: const EdgeInsets.all(24),
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    const Icon(
                                      Icons.error_outline_rounded,
                                      size: 40,
                                      color: Colors.redAccent,
                                    ),
                                    const SizedBox(height: 10),
                                    Text(
                                      _errorMessage,
                                      textAlign: TextAlign.center,
                                      style: const TextStyle(
                                        color: Colors.white70,
                                        fontSize: 13,
                                      ),
                                    ),
                                    const SizedBox(height: 14),
                                    FilledButton.icon(
                                      onPressed: () => _startPlaySession(
                                        routeId: _selectedRouteId,
                                        episodeIndex: _selectedEpisodeIndex,
                                      ),
                                      icon: const Icon(Icons.refresh_rounded,
                                          size: 16),
                                      label: const Text('重试播放'),
                                    ),
                                  ],
                                ),
                              )
                            : (_videoController != null
                                ? Video(
                                    controller: _videoController!,
                                    fit: (!isWide && _verticalFillCover)
                                        ? BoxFit.cover
                                        : BoxFit.contain,
                                    controls: NoVideoControls,
                                  )
                                : Column(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      if (coverUrl.isNotEmpty)
                                        ClipRRect(
                                          borderRadius:
                                              BorderRadius.circular(12),
                                          child: Image.network(
                                            coverUrl,
                                            headers:
                                                widget.service.mediaHeaders,
                                            height: 260,
                                            fit: BoxFit.contain,
                                            errorBuilder: (_, __, ___) =>
                                                const SizedBox.shrink(),
                                          ),
                                        ),
                                      const SizedBox(height: 12),
                                      Text(
                                        session != null
                                            ? '已就绪：$title'
                                            : '等待加载播放源',
                                        style: const TextStyle(
                                          color: Colors.white70,
                                          fontSize: 13,
                                        ),
                                      ),
                                    ],
                                  )),
                  ),
                ),
                ),
              ),
              // Subtle paused icon cue
              if (!_isPlaying &&
                  !_isCompleted &&
                  !_loadingStream &&
                  _errorMessage.isEmpty &&
                  _videoController != null)
                const IgnorePointer(
                  child: Center(
                    child: Icon(
                      Icons.play_arrow_rounded,
                      size: 76,
                      color: Colors.white54,
                    ),
                  ),
                ),
              // Danmaku overlay
              if (_danmakuEnabled && _activeDanmaku.isNotEmpty)
                IgnorePointer(
                  child: LayoutBuilder(
                    builder: (context, constraints) {
                      final now = DateTime.now();
                      return Stack(
                        children: _activeDanmaku.map((d) {
                          final elapsed =
                              now.difference(d.spawnedAt).inMilliseconds /
                                  7000.0;
                          final progress = elapsed.clamp(0.0, 1.0);
                          final top = 64.0 + d.lane * 28.0;
                          final left = d.item.mode == 4 || d.item.mode == 5
                              ? constraints.maxWidth * 0.2
                              : constraints.maxWidth * (1.0 - progress * 1.35);
                          return Positioned(
                            key: ValueKey('vdm_${d.id}'),
                            top: top,
                            left: left,
                            child: Text(
                              d.item.text,
                              style: TextStyle(
                                color: d.item.resolvedColor,
                                fontSize: 15,
                                fontWeight: FontWeight.w600,
                                shadows: const [
                                  Shadow(
                                    blurRadius: 3,
                                    color: Colors.black87,
                                    offset: Offset(1, 1),
                                  ),
                                ],
                              ),
                            ),
                          );
                        }).toList(),
                      );
                    },
                  ),
                ),
              // Subtitle overlay positioned above bottom info block
              if (_currentSubtitleText.isNotEmpty)
                Positioned(
                  left: 16,
                  right: 84,
                  bottom: 136,
                  child: IgnorePointer(
                    child: Center(
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 4,
                        ),
                        decoration: BoxDecoration(
                          color: Colors.black.withValues(alpha: 0.62),
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Text(
                          _currentSubtitleText,
                          textAlign: TextAlign.center,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 14,
                            height: 1.3,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              // Bottom gradient scrim for readable metadata
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                height: 220,
                child: _hudLayer(
                  visible: showHud,
                  child: IgnorePointer(
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          colors: [
                            Colors.transparent,
                            Colors.black.withValues(alpha: 0.78),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              // Top floating translucent bar
              Positioned(
                left: 8,
                right: 8,
                top: 8,
                child: _hudLayer(
                  visible: showHud,
                  allowFocus: _buttonSelectMode,
                  child: Row(
                  children: [
                    IconButton(
                      focusNode: _topBackFocusNode,
                      onPressed: () => _runHudAction(() {
                        if (_buttonSelectMode) {
                          _exitButtonSelectMode();
                        } else {
                          Navigator.of(context).maybePop();
                        }
                      }),
                      style: _hudIconButtonStyle(),
                      icon: const Icon(Icons.arrow_back_rounded, size: 22),
                    ),
                    const SizedBox(width: 8),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 4,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.black45,
                        borderRadius: BorderRadius.circular(99),
                        border: Border.all(color: Colors.white24),
                      ),
                      child: Text(
                        episodes.isNotEmpty && curEpPos >= 0
                            ? '${_modeDisplayName(card.source)} · 第${curEpPos + 1}/${episodes.length}集'
                            : (session?.isLive == true
                                ? '${_modeDisplayName(card.source)} · 直播中'
                                : _modeDisplayName(card.source)),
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    if (_showSystemStatus) ...[
                      const SizedBox(width: 6),
                      _buildSystemStatusPill(),
                    ],
                    const Spacer(),
                    IconButton(
                      key: const ValueKey('toggle_system_status_btn'),
                      tooltip: _showSystemStatus ? '隐藏时间与电量' : '显示时间与电量',
                      style: _hudIconButtonStyle(
                        foregroundColor: _showSystemStatus
                            ? VideoPlatformTheme.accent
                            : Colors.white70,
                      ),
                      onPressed: () => _runHudAction(
                        () => setState(
                          () => _showSystemStatus = !_showSystemStatus,
                        ),
                      ),
                      icon: const Icon(Icons.schedule_rounded, size: 19),
                    ),
                    if (!isWide)
                      IconButton(
                        tooltip: _verticalFillCover ? '完整画面' : '铺满屏幕',
                        style: _hudIconButtonStyle(),
                        onPressed: () => _runHudAction(
                          () => setState(
                            () => _verticalFillCover = !_verticalFillCover,
                          ),
                        ),
                        icon: Icon(
                          _verticalFillCover
                              ? Icons.fit_screen_rounded
                              : Icons.crop_free_rounded,
                          size: 19,
                        ),
                      ),
                    IconButton(
                      tooltip: _danmakuEnabled ? '关闭弹幕' : '开启弹幕',
                      style: _hudIconButtonStyle(
                        foregroundColor: _danmakuEnabled
                            ? const Color(0xFFFE2C55)
                            : Colors.white70,
                      ),
                      onPressed: () => _runHudAction(() {
                        setState(() {
                          _danmakuEnabled = !_danmakuEnabled;
                          if (!_danmakuEnabled) _activeDanmaku.clear();
                        });
                      }),
                      icon: Icon(
                        _danmakuEnabled
                            ? Icons.comment_rounded
                            : Icons.comments_disabled_outlined,
                        size: 19,
                      ),
                    ),
                    if (_player != null)
                      TextButton(
                        style: _hudIconButtonStyle().copyWith(
                          minimumSize: const WidgetStatePropertyAll(Size(44, 34)),
                          padding: const WidgetStatePropertyAll(
                            EdgeInsets.symmetric(horizontal: 10),
                          ),
                        ),
                        onPressed: () => _runHudAction(_toggleSoftwareDecode),
                        child: Text(
                          _useSoftwareDecode ? '软解' : '硬解',
                          style: const TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                    const SizedBox(width: 4),
                    IconButton(
                      key: const ValueKey('exit_immersive_mode_btn'),
                      tooltip: '切换普通详情布局',
                      style: _hudIconButtonStyle(),
                      onPressed: () => _runHudAction(() {
                        _resetConfirmKeyState();
                        setState(() {
                          _buttonSelectMode = false;
                          _isImmersiveMode = false;
                        });
                      }),
                      icon: const Icon(Icons.view_sidebar_outlined, size: 19),
                    ),
                  ],
                ),
                ),
              ),
              // Desktop floating prev/next vertical switcher (just like Douyin Web)
              if (isWide && (prevTarget != null || nextTarget != null || _canAttemptLoadMore))
                Positioned(
                  right: 22,
                  top: 0,
                  bottom: 0,
                  child: _hudLayer(
                    visible: showHud,
                    allowFocus: _buttonSelectMode,
                    child: Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        IconButton.filledTonal(
                          tooltip: '上一条 (↑)',
                          style: _hudIconButtonStyle(
                            backgroundColor: Colors.white12,
                            foregroundColor:
                                prevTarget != null ? Colors.white : Colors.white24,
                          ),
                          onPressed: prevTarget == null
                              ? null
                              : () => unawaited(_playPreviousTarget()),
                          icon: const Icon(Icons.keyboard_arrow_up_rounded,
                              size: 28),
                        ),
                        const SizedBox(height: 12),
                        IconButton.filledTonal(
                          tooltip: nextTarget != null
                              ? '下一条 (↓)'
                              : '加载更多并播放 (↓)',
                          style: _hudIconButtonStyle(
                            backgroundColor: Colors.white12,
                            foregroundColor:
                                (nextTarget != null || _canAttemptLoadMore)
                                    ? Colors.white
                                    : Colors.white24,
                          ),
                          onPressed: (nextTarget == null && !_canAttemptLoadMore)
                              ? null
                              : () => unawaited(_playNextTarget()),
                          icon: _loadingMorePlaylist
                              ? const SizedBox(
                                  width: 20,
                                  height: 20,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                    color: Colors.white,
                                  ),
                                )
                              : const Icon(Icons.keyboard_arrow_down_rounded,
                                  size: 28),
                        ),
                      ],
                    ),
                  ),
                  ),
                ),
              // Right-side official Douyin / Hongguo vertical action rail
              Positioned(
                top: isShortHeight ? 52 : 56,
                right: isWide ? (isShortHeight ? 68 : 82) : 12,
                bottom: railBottom,
                child: _hudLayer(
                  visible: showHud,
                  allowFocus: _buttonSelectMode,
                  child: Align(
                    alignment: Alignment.bottomCenter,
                    child: SingleChildScrollView(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                    // Author avatar + follow badge
                    if (author.isNotEmpty || avatarUrl.isNotEmpty) ...[
                      SizedBox(
                        width: 48,
                        height: 56,
                        child: Stack(
                          alignment: Alignment.topCenter,
                          children: [
                            Container(
                              width: 46,
                              height: 46,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                border:
                                    Border.all(color: Colors.white, width: 1.5),
                                color: Colors.white24,
                              ),
                              clipBehavior: Clip.antiAlias,
                              child: avatarUrl.isNotEmpty
                                  ? Image.network(
                                      avatarUrl,
                                      headers: widget.service.mediaHeaders,
                                      fit: BoxFit.cover,
                                      errorBuilder: (_, __, ___) => const Icon(
                                        Icons.person_rounded,
                                        color: Colors.white,
                                      ),
                                    )
                                  : const Icon(
                                      Icons.person_rounded,
                                      color: Colors.white,
                                    ),
                            ),
                            if (_actions.canFollow)
                              Positioned(
                                bottom: 0,
                                child: TvInkWell(
                                  focusNode: _followActionFocusNode,
                                  borderRadius: BorderRadius.circular(99),
                                  onFocusChange: (focused) {
                                    if (focused) _wakeControls();
                                  },
                                  onTap: () => _runHudAction(
                                    () => unawaited(_toggleInteraction('follow')),
                                  ),
                                  child: Builder(
                                    builder: (ctx) {
                                      final focused =
                                          Focus.of(ctx).hasPrimaryFocus;
                                      return Container(
                                        width: 24,
                                        height: 24,
                                        decoration: BoxDecoration(
                                          shape: BoxShape.circle,
                                          color: _actions.followed
                                              ? Colors.green
                                              : const Color(0xFFFE2C55),
                                          border: focused
                                              ? Border.all(
                                                  color: const Color(0xFFFFE066),
                                                  width: 2.2,
                                                )
                                              : null,
                                        ),
                                        child: Icon(
                                          _actions.followed
                                              ? Icons.check_rounded
                                              : Icons.add_rounded,
                                          size: 14,
                                          color: Colors.white,
                                        ),
                                      );
                                    },
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 14),
                    ],
                    if (_actions.canLike)
                      _buildVerticalActionButton(
                        focusNode: _likeActionFocusNode,
                        icon: Icons.favorite_rounded,
                        color: _actions.liked
                            ? const Color(0xFFFE2C55)
                            : Colors.white,
                        label: _formatCompactCount(_actions.likeCount).isNotEmpty
                            ? _formatCompactCount(_actions.likeCount)
                            : '赞',
                        compact: isShortHeight,
                        onTap: () => unawaited(_toggleInteraction('like')),
                      ),
                    _buildVerticalActionButton(
                      focusNode: _commentActionFocusNode,
                      icon: Icons.chat_bubble_rounded,
                      color: Colors.white,
                      label: _formatCompactCount(_actions.commentCount).isNotEmpty
                          ? _formatCompactCount(_actions.commentCount)
                          : (_comments.isNotEmpty
                              ? '${_comments.length}'
                              : '评论'),
                      compact: isShortHeight,
                      onTap: _openVerticalCommentsSheet,
                    ),
                    _buildVerticalActionButton(
                      focusNode: _collectActionFocusNode,
                      icon: Icons.star_rounded,
                      color: _actions.collected
                          ? const Color(0xFFFFC107)
                          : Colors.white,
                      label: _formatCompactCount(_actions.favoriteCount)
                              .isNotEmpty
                          ? _formatCompactCount(_actions.favoriteCount)
                          : (_actions.collected ? '已藏' : '收藏'),
                      compact: isShortHeight,
                      onTap: () => unawaited(_toggleInteraction('collect')),
                    ),
                    if (episodes.isNotEmpty ||
                        (detail != null && detail.routes.length > 1))
                      _buildVerticalActionButton(
                        focusNode: _episodesActionFocusNode,
                        icon: Icons.playlist_play_rounded,
                        color: Colors.white,
                        label: episodes.isNotEmpty
                            ? '选集(${episodes.length})'
                            : '选集',
                        compact: isShortHeight,
                        onTap: _openVerticalEpisodesSheet,
                      ),
                    if (card.source == 'douyin' &&
                        widget.directStreamUrl == null)
                      _buildVerticalActionButton(
                        focusNode: _shareActionFocusNode,
                        icon: Icons.reply_rounded,
                        color: Colors.white,
                        label: _formatCompactCount(_actions.shareCount)
                                .isNotEmpty
                            ? _formatCompactCount(_actions.shareCount)
                            : '分享',
                        compact: isShortHeight,
                        onTap: _openDouyinShareDialog,
                      ),
                    if (widget.directStreamUrl == null)
                      _buildVerticalActionButton(
                        focusNode: _downloadActionFocusNode,
                        icon: Icons.download_rounded,
                        color: Colors.white,
                        label: '下载',
                        compact: isShortHeight,
                        onTap: _queueOfflineDownload,
                      ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
              // Bottom-left metadata block (Douyin / Hongguo official layout)
              Positioned(
                left: 16,
                right: isWide ? (isShortHeight ? 132 : 150) : 80,
                bottom: metaBottom,
                child: _hudLayer(
                  visible: showHud,
                  allowFocus: _buttonSelectMode,
                  child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (author.isNotEmpty)
                      Row(
                        children: [
                          Flexible(
                            child: Text(
                              '@$author',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 16,
                                fontWeight: FontWeight.w700,
                                shadows: [
                                  Shadow(
                                    blurRadius: 4,
                                    color: Colors.black87,
                                  ),
                                ],
                              ),
                            ),
                          ),
                          if (session?.pubTime.isNotEmpty == true) ...[
                            const SizedBox(width: 8),
                            Text(
                              session!.pubTime,
                              style: const TextStyle(
                                color: Colors.white70,
                                fontSize: 12,
                              ),
                            ),
                          ],
                        ],
                      ),
                    if (title.isNotEmpty) ...[
                      const SizedBox(height: 6),
                      Text(
                        title,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 14.5,
                          fontWeight: FontWeight.w600,
                          height: 1.3,
                          shadows: [
                            Shadow(blurRadius: 4, color: Colors.black87),
                          ],
                        ),
                      ),
                    ],
                    if (desc.isNotEmpty && desc != title) ...[
                      const SizedBox(height: 4),
                      GestureDetector(
                        onTap: () => setState(
                          () => _verticalDescExpanded = !_verticalDescExpanded,
                        ),
                        child: Text(
                          desc,
                          maxLines: _verticalDescExpanded ? 6 : 2,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: Colors.white70,
                            fontSize: 12.5,
                            height: 1.35,
                            shadows: [
                              Shadow(blurRadius: 3, color: Colors.black87),
                            ],
                          ),
                        ),
                      ),
                    ],
                    if (_loadingMorePlaylist)
                      Padding(
                        padding: const EdgeInsets.only(top: 8),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 4,
                          ),
                          decoration: BoxDecoration(
                            color: Colors.white.withValues(alpha: 0.16),
                            borderRadius: BorderRadius.circular(99),
                          ),
                          child: const Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              SizedBox(
                                width: 12,
                                height: 12,
                                child: CircularProgressIndicator(
                                  strokeWidth: 1.8,
                                  color: Colors.white,
                                ),
                              ),
                              SizedBox(width: 6),
                              Text(
                                '正在加载更多视频...',
                                style: TextStyle(
                                  color: Colors.white,
                                  fontSize: 11.5,
                                ),
                              ),
                            ],
                          ),
                        ),
                      )
                    else if (nextTarget != null) ...[
                      const SizedBox(height: 8),
                      TvInkWell(
                        borderRadius: BorderRadius.circular(99),
                        onTap: () => unawaited(_playNextTarget()),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 4,
                          ),
                          decoration: BoxDecoration(
                            color: Colors.white.withValues(alpha: 0.16),
                            borderRadius: BorderRadius.circular(99),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const Icon(
                                Icons.skip_next_rounded,
                                size: 15,
                                color: Colors.white,
                              ),
                              const SizedBox(width: 4),
                              Flexible(
                                child: Text(
                                  nextTarget.label,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 11.5,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                    if (!_buttonSelectMode && widget.appState.tvMode) ...[
                      const SizedBox(height: 6),
                      Text(
                        '↑↓ 切集 · ←→ 快进/退 · 确定 暂停 · 长按确定 选按钮',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: Colors.white.withValues(alpha: 0.65),
                          fontSize: 10.5,
                          shadows: const [
                            Shadow(blurRadius: 3, color: Colors.black87),
                          ],
                        ),
                      ),
                    ],
                  ],
                ),
                ),
              ),
              // Compact immersive playback quick-controls bar (play/pause, seek, volume, speed, auto-next)
              Positioned(
                left: 10,
                right: 10,
                bottom: quickBarBottom,
                child: _hudLayer(
                  visible: showHud,
                  allowFocus: _buttonSelectMode,
                  child: _buildImmersiveQuickControlsBar(
                    session: session,
                    hasEpisodes: episodes.isNotEmpty,
                  ),
                ),
              ),
              // Slim progress bar pinned to bottom edge (excluded from D-Pad focus so Left/Right seek directly)
              if (showSeekBar)
                Positioned(
                  left: 10,
                  right: 10,
                  bottom: 6,
                  child: _hudLayer(
                    visible: showHud,
                    allowFocus: false,
                    child: Row(
                    children: [
                      Text(
                        myDouyinFormatDuration(_position.inSeconds),
                        style: const TextStyle(
                          color: Colors.white70,
                          fontSize: 10.5,
                        ),
                      ),
                      Expanded(
                        child: SliderTheme(
                          data: SliderTheme.of(context).copyWith(
                            trackHeight: 2.5,
                            thumbShape: const RoundSliderThumbShape(
                              enabledThumbRadius: 5,
                            ),
                            overlayShape: const RoundSliderOverlayShape(
                              overlayRadius: 10,
                            ),
                            activeTrackColor: const Color(0xFFFE2C55),
                            inactiveTrackColor: Colors.white24,
                            thumbColor: Colors.white,
                          ),
                          child: Slider(
                            value: curMs,
                            max: totalMs,
                            onChanged: (v) {
                              _isCompleted = false;
                              _player?.seek(Duration(milliseconds: v.round()));
                            },
                          ),
                        ),
                      ),
                      Text(
                        myDouyinFormatDuration((totalMs / 1000).round()),
                        style: const TextStyle(
                          color: Colors.white70,
                          fontSize: 10.5,
                        ),
                      ),
                    ],
                  ),
                  ),
                ),
              if (_isCompleted &&
                  !(session?.isLive ?? false) &&
                  (session?.photos.isEmpty ?? true))
                ExcludeFocus(
                  excluding: !_buttonSelectMode,
                  child: _buildCompletionOverlay(),
                ),
              if (_buttonSelectMode)
                Positioned(
                  top: isShortHeight ? 50 : 58,
                  left: 12,
                  right: 12,
                  child: IgnorePointer(
                    child: Center(
                      child: Container(
                        key: const ValueKey('immersive_button_select_banner'),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 5,
                        ),
                        decoration: BoxDecoration(
                          color: Colors.black.withValues(alpha: 0.78),
                          borderRadius: BorderRadius.circular(99),
                          border: Border.all(
                            color: const Color(0xFFFFE066).withValues(alpha: 0.85),
                            width: 1.2,
                          ),
                        ),
                        child: const Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.gamepad_rounded,
                              size: 14,
                              color: Color(0xFFFFE066),
                            ),
                            SizedBox(width: 6),
                            Flexible(
                              child: Text(
                                '按钮选择模式 · 方向键选按钮 · 短按确定执行 · 长按确定/返回退出',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  color: Colors.white,
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              if (_seekAccumSeconds != 0 && _seekOsdTimer?.isActive == true)
                _buildSeekOsdOverlay(totalMs)
              else if (_remoteNoticeText.isNotEmpty)
                Positioned(
                  top: _buttonSelectMode
                      ? (isShortHeight ? 84 : 94)
                      : (isShortHeight ? 50 : 58),
                  left: 16,
                  right: 16,
                  child: IgnorePointer(
                    child: Center(
                      child: Container(
                        key: const ValueKey('immersive_remote_notice'),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 6,
                        ),
                        decoration: BoxDecoration(
                          color: Colors.black.withValues(alpha: 0.72),
                          borderRadius: BorderRadius.circular(99),
                          border: Border.all(color: Colors.white24),
                        ),
                        child: Text(
                          _remoteNoticeText,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              if (!showHud && _showSystemStatus)
                Positioned(
                  right: 12,
                  top: 10,
                  child: IgnorePointer(
                    child: _buildSystemStatusPill(subtle: true),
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
  }

  Widget _buildVerticalActionButton({
    FocusNode? focusNode,
    required IconData icon,
    required Color color,
    required String label,
    required VoidCallback onTap,
    bool compact = false,
  }) {
    return Padding(
      padding: EdgeInsets.only(bottom: compact ? 4 : 12),
      child: TvInkWell(
        focusNode: focusNode,
        borderRadius: BorderRadius.circular(12),
        onFocusChange: (focused) {
          if (focused) _wakeControls();
        },
        onTap: () => _runHudAction(onTap),
        child: Builder(
          builder: (ctx) {
            final isFocused = Focus.of(ctx).hasPrimaryFocus;
            return Container(
              padding: EdgeInsets.symmetric(
                horizontal: compact ? 5 : 6,
                vertical: compact ? 2 : 4,
              ),
              decoration: BoxDecoration(
                color: isFocused
                    ? Colors.black.withValues(alpha: 0.65)
                    : Colors.transparent,
                borderRadius: BorderRadius.circular(12),
                border: isFocused
                    ? Border.all(color: const Color(0xFFFFE066), width: 2.2)
                    : null,
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    icon,
                    size: compact ? 22 : 30,
                    color: color,
                    shadows: const [
                      Shadow(blurRadius: 6, color: Colors.black54),
                    ],
                  ),
                  SizedBox(height: compact ? 1 : 2),
                  Text(
                    label,
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: compact ? 10 : 11.5,
                      fontWeight: FontWeight.w600,
                      shadows: const [
                        Shadow(blurRadius: 4, color: Colors.black87),
                      ],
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

  void _openVerticalCommentsSheet() {
    _resetConfirmKeyState();
    if (_comments.isEmpty && widget.directStreamUrl == null) {
      unawaited(_loadComments());
    }
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: VideoPlatformTheme.bgElevated,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (ctx) => SizedBox(
        height: MediaQuery.sizeOf(ctx).height *
            (MediaQuery.sizeOf(ctx).height < 520 ? 0.86 : 0.62),
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 8, 6),
              child: Row(
                children: [
                  Text(
                    '评论${_actions.commentCount > 0 ? ' (${_formatCompactCount(_actions.commentCount)})' : ''}',
                    style: TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w700,
                      color: VideoPlatformTheme.textPrimary,
                    ),
                  ),
                  const Spacer(),
                  IconButton(
                    icon: const Icon(Icons.close_rounded, size: 20),
                    onPressed: () => Navigator.of(ctx).pop(),
                  ),
                ],
              ),
            ),
            const Divider(height: 1),
            Expanded(
              child: ValueListenableBuilder<int>(
                valueListenable: _commentsVersion,
                builder: (_, __, ___) => _buildCommentsSection(),
              ),
            ),
          ],
        ),
      ),
    );
  }

  void _openVerticalEpisodesSheet() {
    _resetConfirmKeyState();
    final detail = _detail;
    final routes = detail?.routes ?? const <MyDouyinRoute>[];
    final episodes = _currentEpisodes;
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: VideoPlatformTheme.bgElevated,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (ctx) => SizedBox(
        height: MediaQuery.sizeOf(ctx).height *
            (MediaQuery.sizeOf(ctx).height < 520 ? 0.86 : 0.56),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 8, 6),
              child: Row(
                children: [
                  Text(
                    '选集 (${episodes.length})',
                    style: TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w700,
                      color: VideoPlatformTheme.textPrimary,
                    ),
                  ),
                  const Spacer(),
                  IconButton(
                    icon: const Icon(Icons.close_rounded, size: 20),
                    onPressed: () => Navigator.of(ctx).pop(),
                  ),
                ],
              ),
            ),
            const Divider(height: 1),
            Expanded(
              child: ListView(
                padding: const EdgeInsets.all(14),
                children: [
                  if (routes.length > 1) ...[
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: routes.map((r) {
                        return ChoiceChip(
                          label: Text(r.name.isNotEmpty ? r.name : r.id),
                          selected: r.id == _selectedRouteId,
                          onSelected: (_) {
                            setState(() => _selectedRouteId = r.id);
                            Navigator.of(ctx).pop();
                            if (r.episodes.isNotEmpty) {
                              unawaited(
                                _startPlaySession(
                                  routeId: r.id,
                                  episodeIndex: r.episodes.first.index,
                                  episodeId: r.episodes.first.id,
                                ),
                              );
                            }
                          },
                        );
                      }).toList(),
                    ),
                    const SizedBox(height: 12),
                  ],
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: episodes.map((ep) {
                      final active = ep.index == _selectedEpisodeIndex;
                      return TvInkWell(
                        borderRadius: BorderRadius.circular(8),
                        onTap: ep.locked
                            ? null
                            : () {
                                Navigator.of(ctx).pop();
                                unawaited(
                                  _startPlaySession(
                                    routeId: _selectedRouteId,
                                    episodeIndex: ep.index,
                                    episodeId: ep.id,
                                  ),
                                );
                              },
                        child: Container(
                          constraints: const BoxConstraints(
                            minWidth: 64,
                            maxWidth: 160,
                          ),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 8,
                          ),
                          decoration: BoxDecoration(
                            color: active
                                ? const Color(0xFFFE2C55)
                                    .withValues(alpha: 0.22)
                                : VideoPlatformTheme.bgCard,
                            borderRadius: BorderRadius.circular(8),
                            border: Border.all(
                              color: active
                                  ? const Color(0xFFFE2C55)
                                  : VideoPlatformTheme.borderSubtle,
                            ),
                          ),
                          child: Text(
                            ep.displayTitle,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight:
                                  active ? FontWeight.w700 : FontWeight.w500,
                              color: ep.locked
                                  ? VideoPlatformTheme.textMuted
                                  : (active
                                      ? const Color(0xFFFE2C55)
                                      : VideoPlatformTheme.textPrimary),
                            ),
                          ),
                        ),
                      );
                    }).toList(),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _PlayableNavTarget {
  final MyDouyinEpisode? episode;
  final MyDouyinMediaCard? card;

  const _PlayableNavTarget._({this.episode, this.card});

  factory _PlayableNavTarget.episode(MyDouyinEpisode ep) =>
      _PlayableNavTarget._(episode: ep);

  factory _PlayableNavTarget.card(MyDouyinMediaCard card) =>
      _PlayableNavTarget._(card: card);

  String get label => episode != null
      ? '下一集：${episode!.displayTitle}'
      : '下一个：${card?.title ?? ''}';

  String get shortLabel => episode != null ? '播放下一集' : '播放下一个';
}

class _ActiveDanmaku {
  final int id;
  final MyDouyinDanmakuItem item;
  final int lane;
  final DateTime spawnedAt;

  const _ActiveDanmaku({
    required this.id,
    required this.item,
    required this.lane,
    required this.spawnedAt,
  });
}

/// Novel / text chapter reader for MyDouyin `fanqie` and reader plugins.
class MyDouyinReaderScreen extends StatefulWidget {
  final MyDouyinService service;
  final MyDouyinMediaCard book;

  const MyDouyinReaderScreen({
    super.key,
    required this.service,
    required this.book,
  });

  @override
  State<MyDouyinReaderScreen> createState() => _MyDouyinReaderScreenState();
}

class _MyDouyinReaderScreenState extends State<MyDouyinReaderScreen> {
  final ScrollController _scrollController = ScrollController();
  MyDouyinReadChapter? _chapter;
  MyDouyinDetail? _detail;
  bool _loading = true;
  String _error = '';
  double _fontSize = 17.0;
  int _themeMode = 0; // 0 dark, 1 sepia, 2 light

  @override
  void initState() {
    super.initState();
    unawaited(_loadBookAndChapter());
  }

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  Future<void> _loadBookAndChapter({String itemId = ''}) async {
    setState(() {
      _loading = true;
      _error = '';
    });
    try {
      final chapter = await widget.service.fetchChapter(
        widget.book.source,
        widget.book.id,
        itemId: itemId,
      );
      if (!mounted) return;
      setState(() {
        _chapter = chapter;
        _loading = false;
      });
      if (_scrollController.hasClients) {
        _scrollController.jumpTo(0);
      }
      unawaited(
        widget.service.saveReadProgress(
          widget.book.source,
          bookId: chapter.bookId,
          itemId: chapter.itemId,
        ),
      );
      if (_detail == null) {
        widget.service.fetchDetail(widget.book.source, widget.book.id).then((d) {
          if (mounted) setState(() => _detail = d);
        }).catchError((_) {});
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = e.toString();
      });
    }
  }

  Color get _bgColor => switch (_themeMode) {
        1 => const Color(0xFFF3E9D2),
        2 => const Color(0xFFFAFAFA),
        _ => const Color(0xFF14151A),
      };

  Color get _fgColor => switch (_themeMode) {
        1 => const Color(0xFF3E3122),
        2 => const Color(0xFF1E2025),
        _ => const Color(0xFFD8DAE0),
      };

  @override
  Widget build(BuildContext context) {
    final chapter = _chapter;
    final episodes = _detail?.routes.isNotEmpty == true
        ? _detail!.routes.first.episodes
        : const <MyDouyinEpisode>[];

    return Scaffold(
      backgroundColor: _bgColor,
      appBar: AppBar(
        backgroundColor: _bgColor,
        foregroundColor: _fgColor,
        elevation: 0,
        title: Text(
          chapter?.title.isNotEmpty == true ? chapter!.title : widget.book.title,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(fontSize: 15, color: _fgColor),
        ),
        actions: [
          IconButton(
            tooltip: '减小字号',
            onPressed: () => setState(() => _fontSize = (_fontSize - 1).clamp(13, 28)),
            icon: const Icon(Icons.text_decrease_rounded, size: 19),
          ),
          IconButton(
            tooltip: '增大字号',
            onPressed: () => setState(() => _fontSize = (_fontSize + 1).clamp(13, 28)),
            icon: const Icon(Icons.text_increase_rounded, size: 19),
          ),
          IconButton(
            tooltip: '切换阅读背景',
            onPressed: () => setState(() => _themeMode = (_themeMode + 1) % 3),
            icon: Icon(
              _themeMode == 0
                  ? Icons.wb_sunny_outlined
                  : (_themeMode == 1 ? Icons.auto_stories_outlined : Icons.dark_mode_outlined),
              size: 19,
            ),
          ),
        ],
      ),
      endDrawer: Drawer(
        backgroundColor: VideoPlatformTheme.bgElevated,
        child: SafeArea(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.all(14),
                child: Text(
                  '目录 (${episodes.length})',
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w700,
                    color: VideoPlatformTheme.textPrimary,
                  ),
                ),
              ),
              const Divider(height: 1),
              Expanded(
                child: ListView.builder(
                  itemCount: episodes.length,
                  itemBuilder: (ctx, i) {
                    final ep = episodes[i];
                    final active = ep.id == chapter?.itemId;
                    return ListTile(
                      dense: true,
                      selected: active,
                      title: Text(
                        ep.displayTitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 13,
                          color: active
                              ? VideoPlatformTheme.accent
                              : VideoPlatformTheme.textPrimary,
                        ),
                      ),
                      onTap: () {
                        Navigator.of(ctx).pop();
                        unawaited(_loadBookAndChapter(itemId: ep.id));
                      },
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : (_error.isNotEmpty
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(_error, style: TextStyle(color: _fgColor)),
                        const SizedBox(height: 12),
                        FilledButton(
                          onPressed: () => _loadBookAndChapter(),
                          child: const Text('重试'),
                        ),
                      ],
                    ),
                  ),
                )
              : ListView(
                  controller: _scrollController,
                  padding: const EdgeInsets.fromLTRB(24, 16, 24, 36),
                  children: [
                    Center(
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 760),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            if (chapter != null) ...[
                              Text(
                                chapter.title,
                                style: TextStyle(
                                  fontSize: _fontSize + 5,
                                  fontWeight: FontWeight.w700,
                                  color: _fgColor,
                                ),
                              ),
                              const SizedBox(height: 6),
                              Text(
                                '${chapter.bookTitle} · ${chapter.index + 1}/${chapter.total}'
                                '${chapter.bookStatus.isNotEmpty ? ' · ${chapter.bookStatus}' : ''}',
                                style: TextStyle(
                                  fontSize: 12,
                                  color: _fgColor.withValues(alpha: 0.6),
                                ),
                              ),
                              if (chapter.notice.isNotEmpty) ...[
                                const SizedBox(height: 12),
                                Container(
                                  padding: const EdgeInsets.all(10),
                                  decoration: BoxDecoration(
                                    color: VideoPlatformTheme.warning.withValues(alpha: 0.15),
                                    borderRadius: BorderRadius.circular(8),
                                  ),
                                  child: Text(
                                    chapter.notice,
                                    style: TextStyle(fontSize: 12.5, color: _fgColor),
                                  ),
                                ),
                              ],
                              const SizedBox(height: 20),
                              ...chapter.paragraphs.map(
                                (p) => Padding(
                                  padding: const EdgeInsets.only(bottom: 14),
                                  child: SelectableText(
                                    p,
                                    style: TextStyle(
                                      fontSize: _fontSize,
                                      height: 1.85,
                                      color: _fgColor,
                                    ),
                                  ),
                                ),
                              ),
                              const SizedBox(height: 24),
                              Row(
                                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                children: [
                                  OutlinedButton.icon(
                                    onPressed: chapter.prevId.isNotEmpty
                                        ? () => _loadBookAndChapter(itemId: chapter.prevId)
                                        : null,
                                    icon: const Icon(Icons.chevron_left_rounded),
                                    label: const Text('上一章'),
                                  ),
                                  Builder(
                                    builder: (ctx) => TextButton.icon(
                                      onPressed: episodes.isNotEmpty
                                          ? () => Scaffold.of(ctx).openEndDrawer()
                                          : null,
                                      icon: const Icon(Icons.list_rounded),
                                      label: const Text('目录'),
                                    ),
                                  ),
                                  FilledButton.icon(
                                    onPressed: chapter.nextId.isNotEmpty
                                        ? () => _loadBookAndChapter(itemId: chapter.nextId)
                                        : null,
                                    icon: const Icon(Icons.chevron_right_rounded),
                                    label: const Text('下一章'),
                                  ),
                                ],
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),
                  ],
                )),
    );
  }
}
