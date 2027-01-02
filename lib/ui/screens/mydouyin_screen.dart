import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../models/mydouyin_models.dart';
import '../../services/mydouyin_service.dart';
import '../../state/app_state.dart';
import '../theme.dart';
import '../widgets/tv_ink_well.dart';
import 'mydouyin_dialogs.dart';
import 'mydouyin_player_screen.dart';

/// Main MyDouyin hub screen mounted as Tab 12 in [MainShell].
/// Connects to a `mydouyin-web` gateway or direct `internal/core` HTTP server.
class MyDouyinScreen extends StatefulWidget {
  final AppState appState;
  final MyDouyinService? service;

  const MyDouyinScreen({
    super.key,
    required this.appState,
    this.service,
  });

  @override
  State<MyDouyinScreen> createState() => _MyDouyinScreenState();
}

class _MyDouyinScreenState extends State<MyDouyinScreen> {
  late final MyDouyinService _service;

  final TextEditingController _urlController = TextEditingController();
  final TextEditingController _secretController = TextEditingController();
  final TextEditingController _localBinController = TextEditingController();
  final TextEditingController _searchController = TextEditingController();
  final ScrollController _feedScrollController = ScrollController();

  MyDouyinAuthMode _selectedAuthMode = MyDouyinAuthMode.serverProxy;
  String _serverUpstreamAuthMode = 'web';
  final TextEditingController _serverUpstreamUrlController = TextEditingController();
  final TextEditingController _serverBinaryController = TextEditingController();
  final TextEditingController _serverProxyController = TextEditingController();
  bool _serverConfigBusy = false;
  MyDouyinSearchSuggest? _searchSuggest;
  bool _showSuggestPanel = false;

  // Browse state
  String _loadedModeId = '';
  List<MyDouyinChannelTab> _channels = const [];
  String _selectedChannelId = '';
  final Map<String, String> _selectedFilters = {};

  MyDouyinFeedPage? _feed;
  List<MyDouyinMediaCard> _gridItems = [];
  final Set<String> _seenGridKeys = {};
  int _autoLoadedPages = 0;
  static const int _maxAutoLoadPages = 3;
  bool _loadingFeed = false;
  bool _loadingMore = false;
  String _feedError = '';

  // Search state
  bool _searchActive = false;
  bool _searchAllModes = false;
  bool _searching = false;
  String _searchQuery = '';
  List<MyDouyinSearchSection> _searchSections = const [];

  @override
  void initState() {
    super.initState();
    _service = widget.service ?? MyDouyinService.instance;
    if (widget.service == null) {
      _service.bindServerApi(widget.appState.api);
    }
    _service.addListener(_onServiceChanged);
    _feedScrollController.addListener(_onFeedScroll);
    _syncControllersFromConfig();
    unawaited(_bootstrap());
  }

  void _syncControllersFromConfig() {
    _urlController.text = _service.config.baseUrl.isNotEmpty
        ? _service.config.baseUrl
        : 'http://127.0.0.1:8080';
    _secretController.text = _service.config.secret;
    _localBinController.text = _service.localBinaryPath.isNotEmpty
        ? _service.localBinaryPath
        : _service.detectLocalBinaryPath();
    _selectedAuthMode = _service.config.authMode;
  }

  Future<void> _bootstrap() async {
    await _service.ensureInitialized();
    if (!mounted) return;
    _syncControllersFromConfig();
    if (_service.connected && _service.selectedMode != null) {
      await _loadMode(_service.selectedMode!.id);
    }
  }

  void _onServiceChanged() {
    if (!mounted) return;
    setState(() {});
  }

  void _onFeedScroll() {
    if (_searchActive || _loadingFeed || _loadingMore) return;
    final feed = _feed;
    if (feed == null || !feed.hasMore || feed.nextCursor.isEmpty) return;
    if (_feedScrollController.position.pixels >=
        _feedScrollController.position.maxScrollExtent - 360) {
      unawaited(_loadMoreFeed());
    }
  }

  @override
  void dispose() {
    _service.removeListener(_onServiceChanged);
    _feedScrollController.dispose();
    _urlController.dispose();
    _secretController.dispose();
    _localBinController.dispose();
    _serverUpstreamUrlController.dispose();
    _serverBinaryController.dispose();
    _serverProxyController.dispose();
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _handleConnect() async {
    bool ok;
    if (_selectedAuthMode == MyDouyinAuthMode.serverProxy) {
      ok = await _service.connectViaServerProxy();
    } else {
      final cfg = MyDouyinServerConfig(
        baseUrl: _urlController.text.trim(),
        authMode: _selectedAuthMode,
        secret: _secretController.text.trim(),
      );
      ok = await _service.connect(cfg);
    }
    if (!mounted) return;
    if (ok && _service.selectedMode != null) {
      await _loadMode(_service.selectedMode!.id);
    }
  }

  Future<void> _handleSaveAndStartServerBackend() async {
    setState(() => _serverConfigBusy = true);
    try {
      final upUrl = _serverUpstreamUrlController.text.trim();
      final bin = _serverBinaryController.text.trim();
      await _service.saveServerBackendConfig(
        mode: upUrl.isNotEmpty ? 'external' : (bin.isNotEmpty ? 'managed' : 'auto'),
        authMode: _serverUpstreamAuthMode,
        upstreamUrl: upUrl,
        secret: _secretController.text.trim(),
        binaryPath: bin,
        proxyUrl: _serverProxyController.text.trim(),
      );
      await _service.startServerBackend();
      final ok = await _service.connectViaServerProxy();
      if (mounted && ok && _service.selectedMode != null) {
        await _loadMode(_service.selectedMode!.id);
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('服务端配置/启动失败：$e')),
        );
      }
    } finally {
      if (mounted) setState(() => _serverConfigBusy = false);
    }
  }

  Future<void> _loadMode(String modeId) async {
    _loadedModeId = modeId;
    await _service.selectMode(modeId);
    setState(() {
      _searchActive = false;
      _loadingFeed = true;
      _feedError = '';
      _channels = const [];
      _selectedChannelId = '';
      _selectedFilters.clear();
      _feed = null;
      _gridItems = [];
      _seenGridKeys.clear();
      _autoLoadedPages = 0;
    });

    try {
      final channels = await _service.fetchChannels(modeId);
      if (!mounted || _loadedModeId != modeId) return;
      final defaultChannel = channels.isNotEmpty ? channels.first.id : '';
      setState(() {
        _channels = channels;
        _selectedChannelId = defaultChannel;
      });
      await _loadFeed(modeId, channel: defaultChannel);
    } catch (e) {
      if (!mounted || _loadedModeId != modeId) return;
      // Fallback: try fetching feed directly even if channels failed.
      await _loadFeed(modeId, channel: '');
      if (mounted && _feed == null && _feedError.isEmpty) {
        setState(() => _feedError = e.toString());
      }
    }
  }

  Future<void> _loadFeed(
    String modeId, {
    required String channel,
    bool resetFilters = false,
  }) async {
    if (resetFilters) _selectedFilters.clear();
    _autoLoadedPages = 0;
    setState(() {
      _loadingFeed = true;
      _feedError = '';
      _selectedChannelId = channel;
      _searchActive = false;
      _seenGridKeys.clear();
      _gridItems = [];
    });
    try {
      final page = await _service.fetchFeed(
        modeId,
        channel: channel,
        filter: Map<String, String>.from(_selectedFilters),
      );
      if (!mounted || _loadedModeId != modeId || _selectedChannelId != channel) {
        return;
      }
      final unique = <MyDouyinMediaCard>[];
      for (final item in page.items) {
        final key = '${item.source}:${item.id}';
        if (_seenGridKeys.add(key)) unique.add(item);
      }
      setState(() {
        _feed = page;
        _gridItems = unique;
        _loadingFeed = false;
      });
      _scheduleAutoFillCheck();
    } catch (e) {
      if (!mounted || _loadedModeId != modeId) return;
      setState(() {
        _loadingFeed = false;
        _feedError = e.toString();
      });
    }
  }

  void _scheduleAutoFillCheck() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _searchActive || _loadingFeed || _loadingMore) return;
      final feed = _feed;
      if (feed == null || !feed.hasMore || feed.nextCursor.isEmpty) return;
      if (_autoLoadedPages >= _maxAutoLoadPages) return;
      final notScrollable = _feedScrollController.hasClients &&
          _feedScrollController.position.maxScrollExtent <= 280;
      final tooFewItems = _gridItems.length < 28 && feed.shelves.isEmpty;
      if (notScrollable || tooFewItems) {
        _autoLoadedPages++;
        unawaited(_loadMoreFeed(fromAutoFill: true));
      }
    });
  }

  Future<List<MyDouyinMediaCard>> _loadMoreFeed({bool fromAutoFill = false}) async {
    final feed = _feed;
    if (feed == null || !feed.hasMore || feed.nextCursor.isEmpty) {
      return const [];
    }
    if (_loadingMore) return const [];
    final modeId = _loadedModeId;
    final channel = _selectedChannelId;
    final prevCursor = feed.nextCursor;
    setState(() => _loadingMore = true);
    try {
      final next = await _service.fetchFeed(
        modeId,
        channel: channel,
        cursor: prevCursor,
        filter: Map<String, String>.from(_selectedFilters),
      );
      if (!mounted || _loadedModeId != modeId || _selectedChannelId != channel) {
        return const [];
      }
      final added = <MyDouyinMediaCard>[];
      for (final item in next.items) {
        final key = '${item.source}:${item.id}';
        if (_seenGridKeys.add(key)) added.add(item);
      }
      final cursorStuck = next.nextCursor == prevCursor ||
          (fromAutoFill && added.isEmpty);
      setState(() {
        _feed = MyDouyinFeedPage(
          hero: next.hero ?? feed.hero,
          shelves: next.shelves.isNotEmpty ? next.shelves : feed.shelves,
          items: next.items,
          filters: next.filters.isNotEmpty ? next.filters : feed.filters,
          nextCursor: cursorStuck ? '' : next.nextCursor,
          hasMore: cursorStuck ? false : next.hasMore,
          prevCursor: next.prevCursor,
          itemsErrorMessage: next.itemsErrorMessage,
        );
        _gridItems = [..._gridItems, ...added];
        _loadingMore = false;
      });
      if (!cursorStuck && fromAutoFill) {
        _scheduleAutoFillCheck();
      }
      return added;
    } catch (_) {
      if (mounted) setState(() => _loadingMore = false);
      return const [];
    }
  }

  Future<void> _runSearch(String raw) async {
    final query = raw.trim();
    if (query.isEmpty) {
      setState(() {
        _searchActive = false;
        _searchQuery = '';
        _searchSections = const [];
      });
      return;
    }
    setState(() {
      _searchActive = true;
      _searching = true;
      _searchQuery = query;
      _searchSections = const [];
    });
    try {
      final mode = _searchAllModes
          ? 'all'
          : (_service.selectedMode?.id ?? 'all');
      final sections = await _service.search(query, mode: mode);
      if (!mounted || _searchQuery != query) return;
      setState(() {
        _searchSections = sections;
        _searching = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _searching = false;
        _searchSections = [
          MyDouyinSearchSection(
            source: _searchAllModes ? 'all' : (_service.selectedMode?.id ?? ''),
            label: '搜索失败',
            error: e.toString(),
          ),
        ];
      });
    }
  }

  void _openCard(
    MyDouyinMediaCard card, {
    List<MyDouyinMediaCard> playlist = const [],
    int initialIndex = -1,
  }) {
    final activeMode = _service.selectedMode;
    if (card.isComic || (card.source == activeMode?.id && (activeMode?.isComicMode ?? false))) {
      Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => MyDouyinComicReaderScreen(
            service: _service,
            comic: card,
          ),
        ),
      );
      return;
    }
    if (card.isBook || (card.source == activeMode?.id && (activeMode?.isReaderMode ?? false))) {
      Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => MyDouyinReaderScreen(
            service: _service,
            book: card,
          ),
        ),
      );
      return;
    }
    final resolvedPlaylist = playlist.isNotEmpty
        ? playlist
        : (_gridItems.isNotEmpty ? _gridItems : [card]);
    final resolvedIdx = initialIndex >= 0
        ? initialIndex
        : resolvedPlaylist.indexWhere(
            (item) => item.source == card.source && item.id == card.id,
          );
    final canLoadMoreFromFeed = !_searchActive &&
        (_feed?.hasMore == true) &&
        (_feed?.nextCursor.isNotEmpty == true);
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => MyDouyinPlayerScreen(
          appState: widget.appState,
          service: _service,
          card: card,
          playlist: resolvedPlaylist,
          initialPlaylistIndex: resolvedIdx,
          onLoadMore: canLoadMoreFromFeed ? () => _loadMoreFeed() : null,
        ),
      ),
    );
  }

  Future<void> _loadSearchSuggest([String query = '']) async {
    try {
      final res = await _service.fetchSearchSuggest(
        mode: _service.selectedMode?.id ?? '',
        query: query,
      );
      if (mounted) {
        setState(() {
          _searchSuggest = res;
          _showSuggestPanel = true;
        });
      }
    } catch (_) {}
  }

  void _openDownloadsDialog() {
    unawaited(
      showMyDouyinPanel<void>(
        context,
        builder: (_) => MyDouyinDownloadsPanel(
          appState: widget.appState,
          service: _service,
        ),
      ),
    );
  }

  void _openTvSourcesDialog() {
    unawaited(
      showMyDouyinPanel<void>(
        context,
        builder: (_) => MyDouyinTvSourcesPanel(
          appState: widget.appState,
          service: _service,
        ),
      ),
    );
  }

  void _openDmDialog() {
    unawaited(
      showMyDouyinPanel<void>(
        context,
        builder: (_) => MyDouyinDmPanel(
          appState: widget.appState,
          service: _service,
        ),
      ),
    );
  }

  Future<void> _switchToLocalEngine() async {
    final bin = _service.usesNativeLocalChannel
        ? _service.localBinaryPath
        : (_localBinController.text.trim().isNotEmpty
            ? _localBinController.text.trim()
            : _service.detectLocalBinaryPath());
    if (!_service.usesNativeLocalChannel && bin.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('未找到本机 mydouyin-web，请在连接设置中指定路径')),
      );
      return;
    }
    if (bin.isNotEmpty) _localBinController.text = bin;
    final ok = await _service.startLocalWebProcess(
      binaryPath: bin,
      port: 18081,
    );
    if (!mounted) return;
    if (ok && _service.selectedMode != null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('已切换到本机极速解析 (127.0.0.1:18081)')),
      );
      await _loadMode(_service.selectedMode!.id);
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('本机启动失败：${_service.localProcessStatus}')),
      );
    }
  }

  void _openConnectionDialog() {
    _syncControllersFromConfig();
    showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          backgroundColor: VideoPlatformTheme.bgElevated,
          title: const Text('MyDouyin 服务连接'),
          content: SizedBox(
            width: 420,
            child: _buildConnectionFormFields(
              onAuthModeChanged: (m) => setDialogState(() => _selectedAuthMode = m),
            ),
          ),
          actions: [
            if (_service.connected)
              TextButton(
                onPressed: () {
                  Navigator.of(ctx).pop();
                  unawaited(_service.disconnect());
                },
                child: Text('断开', style: TextStyle(color: VideoPlatformTheme.danger)),
              ),
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () {
                Navigator.of(ctx).pop();
                unawaited(_handleConnect());
              },
              child: const Text('连接并保存'),
            ),
          ],
        ),
      ),
    );
  }

  void _openAuthDialog() {
    showDialog<void>(
      context: context,
      builder: (_) => _MyDouyinAuthDialog(service: _service),
    );
  }

  void _openLibraryDialog() {
    showDialog<void>(
      context: context,
      builder: (_) => _MyDouyinLibraryDialog(
        service: _service,
        onOpenCard: _openCard,
      ),
    );
  }

  void _openPluginMarketDialog() {
    showDialog<void>(
      context: context,
      builder: (_) => _MyDouyinPluginMarketDialog(service: _service),
    );
  }

  void _openCoreSettingsDialog() {
    unawaited(
      showMyDouyinPanel<void>(
        context,
        builder: (_) => MyDouyinCoreSettingsPanel(service: _service),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (!_service.connected) {
      return _buildSetupView();
    }
    return Column(
      children: [
        _buildHeaderBar(),
        if (_showSuggestPanel && _searchSuggest != null) _buildSuggestStrip(),
        _buildModeBar(),
        if (!_searchActive && _channels.isNotEmpty) _buildChannelBar(),
        if (!_searchActive && (_feed?.filters.isNotEmpty ?? false))
          _buildFilterBar(_feed!.filters),
        Expanded(
          child: _searchActive ? _buildSearchResults() : _buildFeedBody(),
        ),
      ],
    );
  }

  Widget _buildSuggestStrip() {
    final s = _searchSuggest!;
    final chips = <String>[
      ...s.suggestions.take(6),
      ...s.hot.take(6),
      ...s.recent.take(6),
    ];
    if (chips.isEmpty) return const SizedBox.shrink();
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      decoration: BoxDecoration(
        color: VideoPlatformTheme.bgCard,
        border: Border(bottom: BorderSide(color: VideoPlatformTheme.borderSubtle)),
      ),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          children: [
            ...chips.toSet().map(
                  (word) => Padding(
                    padding: const EdgeInsets.only(right: 6),
                    child: ActionChip(
                      label: Text(word, style: const TextStyle(fontSize: 11.5)),
                      visualDensity: VisualDensity.compact,
                      onPressed: () {
                        _searchController.text = word;
                        setState(() => _showSuggestPanel = false);
                        unawaited(_runSearch(word));
                      },
                    ),
                  ),
                ),
            if (s.recent.isNotEmpty)
              TextButton(
                onPressed: () async {
                  await _service.forgetRecentSearch();
                  await _loadSearchSuggest();
                },
                child: const Text('清空历史', style: TextStyle(fontSize: 11)),
              ),
            IconButton(
              icon: const Icon(Icons.close_rounded, size: 15),
              visualDensity: VisualDensity.compact,
              onPressed: () => setState(() => _showSuggestPanel = false),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildSetupView() {
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 520),
          child: Material(
            color: VideoPlatformTheme.bgCard,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(16),
              side: BorderSide(color: VideoPlatformTheme.borderSubtle),
            ),
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Container(
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: const Color(0xFFFE2C55).withValues(alpha: 0.16),
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: const Icon(
                        Icons.video_library_rounded,
                        color: Color(0xFFFE2C55),
                        size: 26,
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'MyDouyin 十合一聚合',
                            style: TextStyle(
                              fontSize: 18,
                              fontWeight: FontWeight.w800,
                              color: VideoPlatformTheme.textPrimary,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            '抖音 · 红果 · TikTok · B站 · YouTube · 人人 · TVBox · 番茄 · 直播 · 喜马拉雅',
                            style: TextStyle(
                              fontSize: 11.5,
                              color: VideoPlatformTheme.textSecondary,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 18),
                _buildConnectionFormFields(
                  onAuthModeChanged: (m) => setState(() => _selectedAuthMode = m),
                ),
                if (_service.errorMessage.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: VideoPlatformTheme.danger.withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Text(
                      _service.errorMessage,
                      style: TextStyle(
                        fontSize: 12,
                        color: VideoPlatformTheme.danger,
                      ),
                    ),
                  ),
                ],
                const SizedBox(height: 18),
                SizedBox(
                  width: double.infinity,
                  child: FilledButton.icon(
                    key: const ValueKey('mydouyin_connect_btn'),
                    onPressed: _service.connecting ? null : _handleConnect,
                    icon: _service.connecting
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.link_rounded, size: 18),
                    label: Text(_service.connecting ? '正在连接...' : '连接 MyDouyin 服务'),
                  ),
                ),
                if (_service.canManageLocalProcess) ...[
                  const SizedBox(height: 16),
                  const Divider(height: 1),
                  const SizedBox(height: 12),
                  Text(
                    _service.usesNativeLocalChannel
                        ? '本机解析服务（Android / iOS / TV 内置 127.0.0.1:18081）'
                        : '桌面端可选：本地拉起 mydouyin-web 进程',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: VideoPlatformTheme.textSecondary,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Row(
                    children: [
                      if (!_service.usesNativeLocalChannel) ...[
                        Expanded(
                          child: TextField(
                            controller: _localBinController,
                            style: const TextStyle(fontSize: 12.5),
                            decoration: InputDecoration(
                              hintText: '/path/to/mydouyin-web',
                              isDense: true,
                              filled: true,
                              fillColor: VideoPlatformTheme.bgInput,
                              border: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(8),
                                borderSide: BorderSide(color: VideoPlatformTheme.borderSubtle),
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                      ] else
                        Expanded(
                          child: Text(
                            '使用 App 内置 MyDouyin 核心在 127.0.0.1:18081 解析（仅 arm64）',
                            style: TextStyle(
                              fontSize: 11.5,
                              color: VideoPlatformTheme.textSecondary,
                            ),
                          ),
                        ),
                      OutlinedButton(
                        onPressed: _service.localProcessRunning
                            ? () => unawaited(_service.stopLocalWebProcess())
                            : () => unawaited(_switchToLocalEngine()),
                        child: Text(_service.localProcessRunning ? '停止' : '启动本机解析'),
                      ),
                    ],
                  ),
                  if (_service.localProcessStatus.isNotEmpty) ...[
                    const SizedBox(height: 4),
                    Text(
                      _service.localProcessStatus,
                      style: TextStyle(
                        fontSize: 11,
                        color: VideoPlatformTheme.textMuted,
                      ),
                    ),
                  ],
                ] else ...[
                  const SizedBox(height: 12),
                  Text(
                    '提示：当前系统（如 iOS / tvOS）禁止启动本地子进程，推荐使用 m3u8_server 代理或局域网 http://192.168.x.x:18081。',
                    style: TextStyle(
                      fontSize: 11.5,
                      color: VideoPlatformTheme.textMuted,
                    ),
                  ),
                ],
              ],
            ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildConnectionFormFields({
    required ValueChanged<MyDouyinAuthMode> onAuthModeChanged,
  }) {
    final isServerProxy = _selectedAuthMode == MyDouyinAuthMode.serverProxy;
    final st = _service.serverBackendStatus;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '连接协议',
          style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w600,
            color: VideoPlatformTheme.textSecondary,
          ),
        ),
        const SizedBox(height: 6),
        Wrap(
          spacing: 8,
          runSpacing: 6,
          children: MyDouyinAuthMode.values.map((m) {
            return ChoiceChip(
              label: Text(m.label),
              selected: _selectedAuthMode == m,
              onSelected: (_) => onAuthModeChanged(m),
            );
          }).toList(),
        ),
        const SizedBox(height: 12),
        if (isServerProxy) ...[
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: VideoPlatformTheme.bgInput,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: VideoPlatformTheme.borderSubtle),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  _service.hasServerApi
                      ? '将自动复用 m3u8_server (${widget.appState.serverConfig.normalizedBaseUrl}) 的登录态与 HTTPS 端口。'
                      : '当前未登录 m3u8_server，请先登录主服务或切换为直连模式。',
                  style: TextStyle(
                    fontSize: 12,
                    color: VideoPlatformTheme.textSecondary,
                  ),
                ),
                if (st != null) ...[
                  const SizedBox(height: 6),
                  Text(
                    '服务端状态：${st.ready ? '已就绪 (${st.version})' : '未就绪'}'
                    ' · ${st.binaryFound ? '已发现 mydouyin-web' : '未找到本地 mydouyin-web'}'
                    '${st.upstreamUrl.isNotEmpty ? ' · 上游 ${st.upstreamUrl}' : ''}',
                    style: TextStyle(
                      fontSize: 11.5,
                      color: st.ready
                          ? VideoPlatformTheme.success
                          : VideoPlatformTheme.warning,
                    ),
                  ),
                ],
              ],
            ),
          ),
          if (_service.hasServerApi) ...[
            const SizedBox(height: 10),
            Theme(
              data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
              child: Material(
                color: Colors.transparent,
                child: ExpansionTile(
                  tilePadding: EdgeInsets.zero,
                  title: const Text(
                    '服务端托管配置（可选：指定 Docker 地址或 binary 路径）',
                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
                  ),
              children: [
                TextField(
                  controller: _serverUpstreamUrlController,
                  decoration: const InputDecoration(
                    labelText: '外部 mydouyin-web / Core 地址（留空则托管本地二进制）',
                    hintText: 'http://127.0.0.1:8080',
                    isDense: true,
                  ),
                ),
                const SizedBox(height: 8),
                TextField(
                  controller: _serverBinaryController,
                  decoration: const InputDecoration(
                    labelText: '服务端 mydouyin-web 可执行文件路径（可选）',
                    hintText: '/opt/m3u8-downloader/mydouyin-web',
                    isDense: true,
                  ),
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 6,
                  children: [
                    ('web', 'Web 网关口令'),
                    ('bearer', 'Core Bearer Token'),
                  ].map((pair) {
                    return ChoiceChip(
                      label: Text(pair.$2, style: const TextStyle(fontSize: 11.5)),
                      selected: _serverUpstreamAuthMode == pair.$1,
                      onSelected: (_) => setState(() => _serverUpstreamAuthMode = pair.$1),
                    );
                  }).toList(),
                ),
                const SizedBox(height: 8),
                TextField(
                  controller: _secretController,
                  obscureText: true,
                  decoration: const InputDecoration(
                    labelText: '上游口令 / Bearer Token（留空保持不变）',
                    isDense: true,
                  ),
                ),
                const SizedBox(height: 8),
                TextField(
                  controller: _serverProxyController,
                  decoration: const InputDecoration(
                    labelText: '服务端 MYDOUYIN_PROXY（可选）',
                    hintText: 'http://127.0.0.1:7890',
                    isDense: true,
                  ),
                ),
                const SizedBox(height: 8),
                Align(
                  alignment: Alignment.centerRight,
                  child: FilledButton.tonalIcon(
                    onPressed: _serverConfigBusy ? null : _handleSaveAndStartServerBackend,
                    icon: const Icon(Icons.play_arrow_rounded, size: 17),
                    label: Text(_serverConfigBusy ? '正在应用...' : '保存并启动服务端 MyDouyin'),
                  ),
                ),
              ],
            ),
              ),
            ),
          ],
        ] else ...[
          Text(
            '服务地址',
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w600,
              color: VideoPlatformTheme.textSecondary,
            ),
          ),
          const SizedBox(height: 6),
          TextField(
            key: const ValueKey('mydouyin_url_input'),
            controller: _urlController,
            decoration: InputDecoration(
              hintText: 'http://192.168.1.10:8080',
              filled: true,
              fillColor: VideoPlatformTheme.bgInput,
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(10),
                borderSide: BorderSide(color: VideoPlatformTheme.borderSubtle),
              ),
              contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            ),
          ),
          const SizedBox(height: 12),
          Text(
            _selectedAuthMode == MyDouyinAuthMode.web
                ? '访问口令 (MYDOUYIN_WEB_PASSWORD，无口令可留空)'
                : 'Core Bearer Token',
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w600,
              color: VideoPlatformTheme.textSecondary,
            ),
          ),
          const SizedBox(height: 6),
          TextField(
            key: const ValueKey('mydouyin_secret_input'),
            controller: _secretController,
            obscureText: true,
            decoration: InputDecoration(
              hintText: _selectedAuthMode == MyDouyinAuthMode.web
                  ? '输入访问口令'
                  : '输入 Core Token',
              filled: true,
              fillColor: VideoPlatformTheme.bgInput,
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(10),
                borderSide: BorderSide(color: VideoPlatformTheme.borderSubtle),
              ),
              contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildHeaderBar() {
    final size = MediaQuery.sizeOf(context);
    final isCompact = size.width < 900 || size.height < 500;
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 10, 14, 8),
      decoration: BoxDecoration(
        color: VideoPlatformTheme.bgElevated,
        border: Border(bottom: BorderSide(color: VideoPlatformTheme.borderSubtle)),
      ),
      child: Row(
        children: [
          if (!isCompact) ...[
            const Icon(Icons.video_library_rounded, color: Color(0xFFFE2C55), size: 20),
            const SizedBox(width: 8),
            Text(
              'MyDouyin',
              style: TextStyle(
                fontSize: 15,
                fontWeight: FontWeight.w800,
                color: VideoPlatformTheme.textPrimary,
              ),
            ),
            if (_service.serverVersion.isNotEmpty) ...[
              const SizedBox(width: 6),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                decoration: BoxDecoration(
                  color: VideoPlatformTheme.success.withValues(alpha: 0.16),
                  borderRadius: BorderRadius.circular(4),
                ),
                child: Text(
                  _service.serverVersion,
                  style: TextStyle(fontSize: 10, color: VideoPlatformTheme.success),
                ),
              ),
            ],
            const SizedBox(width: 14),
          ],
          Expanded(
            child: SizedBox(
              height: 36,
              child: TextField(
                controller: _searchController,
                textInputAction: TextInputAction.search,
                onTap: () => unawaited(_loadSearchSuggest(_searchController.text.trim())),
                onSubmitted: (val) {
                  setState(() => _showSuggestPanel = false);
                  unawaited(_runSearch(val));
                },
                style: const TextStyle(fontSize: 13),
                decoration: InputDecoration(
                  hintText: _searchAllModes
                      ? '全平台聚合搜索...'
                      : '在 ${_service.selectedMode?.displayLabel ?? '当前平台'} 中搜索...',
                  filled: true,
                  fillColor: VideoPlatformTheme.bgInput,
                  prefixIcon: const Icon(Icons.search_rounded, size: 18),
                  suffixIcon: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (_searchActive)
                        IconButton(
                          icon: const Icon(Icons.close_rounded, size: 16),
                          tooltip: '返回推荐流',
                          onPressed: () {
                            _searchController.clear();
                            unawaited(_runSearch(''));
                          },
                        ),
                      TextButton(
                        onPressed: () => setState(() => _searchAllModes = !_searchAllModes),
                        style: TextButton.styleFrom(
                          padding: const EdgeInsets.symmetric(horizontal: 6),
                          minimumSize: Size.zero,
                        ),
                        child: Text(
                          _searchAllModes ? '全网' : '当前',
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w700,
                            color: _searchAllModes
                                ? VideoPlatformTheme.accent
                                : VideoPlatformTheme.textMuted,
                          ),
                        ),
                      ),
                    ],
                  ),
                  contentPadding: const EdgeInsets.symmetric(horizontal: 10),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(8),
                    borderSide: BorderSide.none,
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(width: 6),
          if (!isCompact) ...[
            if (_service.canManageLocalProcess &&
                _service.config.authMode == MyDouyinAuthMode.serverProxy)
              TextButton.icon(
                onPressed: _switchToLocalEngine,
                icon: const Icon(Icons.bolt_rounded, size: 17),
                label: const Text('切到本机解析', style: TextStyle(fontSize: 12)),
                style: TextButton.styleFrom(
                  foregroundColor: VideoPlatformTheme.accent,
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                ),
              )
            else if (_service.hasServerApi &&
                _service.config.authMode == MyDouyinAuthMode.web)
              TextButton.icon(
                onPressed: () async {
                  final ok = await _service.connectViaServerProxy();
                  if (mounted && ok && _service.selectedMode != null) {
                    await _loadMode(_service.selectedMode!.id);
                  }
                },
                icon: const Icon(Icons.cloud_outlined, size: 17),
                label: const Text('切回代理', style: TextStyle(fontSize: 12)),
                style: TextButton.styleFrom(
                  foregroundColor: VideoPlatformTheme.textSecondary,
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                ),
              ),
            IconButton(
              tooltip: '离线下载队列',
              onPressed: _openDownloadsDialog,
              icon: const Icon(Icons.download_for_offline_outlined, size: 20),
            ),
            IconButton(
              tooltip: 'TVBox 片源管理',
              onPressed: _openTvSourcesDialog,
              icon: const Icon(Icons.dns_outlined, size: 20),
            ),
            IconButton(
              tooltip: '抖音私信',
              onPressed: _openDmDialog,
              icon: const Icon(Icons.forum_outlined, size: 20),
            ),
            IconButton(
              tooltip: '收藏与历史',
              onPressed: _openLibraryDialog,
              icon: const Icon(Icons.bookmarks_outlined, size: 20),
            ),
            IconButton(
              tooltip: '账号登录',
              onPressed: _openAuthDialog,
              icon: const Icon(Icons.account_circle_outlined, size: 20),
            ),
            IconButton(
              tooltip: '插件市场',
              onPressed: _openPluginMarketDialog,
              icon: const Icon(Icons.extension_outlined, size: 20),
            ),
            IconButton(
              tooltip: '核心设置与 WebDAV 同步',
              onPressed: _openCoreSettingsDialog,
              icon: const Icon(Icons.tune_rounded, size: 20),
            ),
            IconButton(
              tooltip: '服务连接设置',
              onPressed: _openConnectionDialog,
              icon: const Icon(Icons.settings_ethernet_rounded, size: 20),
            ),
          ] else ...[
            IconButton(
              tooltip: '收藏与历史',
              onPressed: _openLibraryDialog,
              icon: const Icon(Icons.bookmarks_outlined, size: 20),
            ),
            PopupMenuButton<String>(
              tooltip: '更多功能',
              icon: const Icon(Icons.more_vert_rounded, size: 20),
              onSelected: (key) {
                switch (key) {
                  case 'local_engine':
                    unawaited(_switchToLocalEngine());
                  case 'proxy_engine':
                    unawaited(() async {
                      final ok = await _service.connectViaServerProxy();
                      if (mounted && ok && _service.selectedMode != null) {
                        await _loadMode(_service.selectedMode!.id);
                      }
                    }());
                  case 'downloads':
                    _openDownloadsDialog();
                  case 'tvbox':
                    _openTvSourcesDialog();
                  case 'dms':
                    _openDmDialog();
                  case 'auth':
                    _openAuthDialog();
                  case 'plugins':
                    _openPluginMarketDialog();
                  case 'settings':
                    _openCoreSettingsDialog();
                  case 'conn':
                    _openConnectionDialog();
                }
              },
              itemBuilder: (_) => [
                if (_service.canManageLocalProcess &&
                    _service.config.authMode == MyDouyinAuthMode.serverProxy)
                  const PopupMenuItem(
                    value: 'local_engine',
                    child: Text('切到本机解析 (127.0.0.1:18081)'),
                  ),
                if (_service.hasServerApi &&
                    _service.config.authMode == MyDouyinAuthMode.web)
                  const PopupMenuItem(
                    value: 'proxy_engine',
                    child: Text('切回服务端代理'),
                  ),
                const PopupMenuItem(value: 'downloads', child: Text('离线下载队列')),
                const PopupMenuItem(value: 'tvbox', child: Text('TVBox 片源管理')),
                const PopupMenuItem(value: 'dms', child: Text('抖音私信')),
                const PopupMenuItem(value: 'auth', child: Text('账号登录 / 切换')),
                const PopupMenuItem(value: 'plugins', child: Text('插件市场')),
                const PopupMenuItem(value: 'settings', child: Text('核心设置与 WebDAV 同步')),
                const PopupMenuItem(value: 'conn', child: Text('服务连接设置')),
              ],
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildModeBar() {
    final modes = _service.modes;
    return Container(
      height: 46,
      width: double.infinity,
      decoration: BoxDecoration(
        color: VideoPlatformTheme.bgElevated,
        border: Border(bottom: BorderSide(color: VideoPlatformTheme.borderSubtle)),
      ),
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
        itemCount: modes.length,
        separatorBuilder: (_, __) => const SizedBox(width: 6),
        itemBuilder: (context, idx) {
          final mode = modes[idx];
          final active = mode.id == _service.selectedMode?.id && !_searchActive;
          final color = mode.resolvedAccentColor;
          return TvInkWell(
            borderRadius: BorderRadius.circular(99),
            onTap: () => unawaited(_loadMode(mode.id)),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              decoration: BoxDecoration(
                color: active
                    ? color.withValues(alpha: 0.2)
                    : VideoPlatformTheme.bgCard,
                borderRadius: BorderRadius.circular(99),
                border: Border.all(
                  color: active ? color : VideoPlatformTheme.borderSubtle,
                ),
              ),
              alignment: Alignment.center,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 7,
                    height: 7,
                    decoration: BoxDecoration(
                      color: color,
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: 6),
                  Text(
                    mode.displayLabel,
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: active ? FontWeight.w700 : FontWeight.w500,
                      color: active ? color : VideoPlatformTheme.textPrimary,
                    ),
                  ),
                  if (mode.signedIn) ...[
                    const SizedBox(width: 4),
                    Icon(Icons.verified_rounded, size: 12, color: VideoPlatformTheme.success),
                  ],
                  if (mode.isPlugin) ...[
                    const SizedBox(width: 4),
                    Icon(Icons.extension_rounded, size: 11, color: VideoPlatformTheme.textMuted),
                  ],
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _buildChannelBar() {
    return Container(
      height: 38,
      width: double.infinity,
      color: VideoPlatformTheme.bgPrimary,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
        itemCount: _channels.length,
        separatorBuilder: (_, __) => const SizedBox(width: 4),
        itemBuilder: (context, idx) {
          final ch = _channels[idx];
          final active = ch.id == _selectedChannelId;
          return TextButton(
            onPressed: () => unawaited(
              _loadFeed(_loadedModeId, channel: ch.id, resetFilters: true),
            ),
            style: TextButton.styleFrom(
              padding: const EdgeInsets.symmetric(horizontal: 10),
              backgroundColor: active
                  ? VideoPlatformTheme.accent.withValues(alpha: 0.16)
                  : Colors.transparent,
              foregroundColor: active
                  ? VideoPlatformTheme.accent
                  : VideoPlatformTheme.textSecondary,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(6),
              ),
            ),
            child: Text(
              ch.title.isNotEmpty ? ch.title : ch.id,
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: active ? FontWeight.w700 : FontWeight.w500,
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _buildFilterBar(List<MyDouyinFilterGroup> filters) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      color: VideoPlatformTheme.bgPrimary,
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          children: filters.map((group) {
            final current = _selectedFilters[group.key] ?? '';
            return Padding(
              padding: const EdgeInsets.only(right: 10),
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                decoration: BoxDecoration(
                  color: VideoPlatformTheme.bgCard,
                  borderRadius: BorderRadius.circular(6),
                  border: Border.all(color: VideoPlatformTheme.borderSubtle),
                ),
                child: DropdownButtonHideUnderline(
                  child: DropdownButton<String>(
                    value: group.options.any((o) => o.value == current)
                        ? current
                        : (group.options.isNotEmpty ? group.options.first.value : null),
                    hint: Text(group.label, style: const TextStyle(fontSize: 12)),
                    isDense: true,
                    dropdownColor: VideoPlatformTheme.bgElevated,
                    style: TextStyle(
                      fontSize: 12,
                      color: VideoPlatformTheme.textPrimary,
                    ),
                    items: group.options
                        .map(
                          (o) => DropdownMenuItem(
                            value: o.value,
                            child: Text('${group.label}: ${o.label}'),
                          ),
                        )
                        .toList(),
                    onChanged: (val) {
                      if (val == null) return;
                      _selectedFilters[group.key] = val;
                      unawaited(_loadFeed(_loadedModeId, channel: _selectedChannelId));
                    },
                  ),
                ),
              ),
            );
          }).toList(),
        ),
      ),
    );
  }

  Widget _buildFeedBody() {
    if (_loadingFeed) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_feedError.isNotEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.cloud_off_rounded, size: 38, color: VideoPlatformTheme.danger),
              const SizedBox(height: 10),
              Text(
                _feedError,
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 13, color: VideoPlatformTheme.textSecondary),
              ),
              const SizedBox(height: 12),
              Wrap(
                spacing: 10,
                runSpacing: 8,
                alignment: WrapAlignment.center,
                children: [
                  FilledButton.icon(
                    onPressed: () {
                      if (_feedError.toLowerCase().contains('connection refused') &&
                          _service.canManageLocalProcess &&
                          _service.config.authMode == MyDouyinAuthMode.web) {
                        unawaited(_switchToLocalEngine());
                      } else {
                        unawaited(_loadFeed(_loadedModeId, channel: _selectedChannelId));
                      }
                    },
                    icon: const Icon(Icons.refresh_rounded, size: 16),
                    label: const Text('重试加载'),
                  ),
                  if (_service.canManageLocalProcess &&
                      _service.config.authMode == MyDouyinAuthMode.serverProxy)
                    OutlinedButton.icon(
                      onPressed: _switchToLocalEngine,
                      icon: const Icon(Icons.bolt_rounded, size: 16),
                      label: const Text('改用本机极速解析'),
                    ),
                ],
              ),
            ],
          ),
        ),
      );
    }

    final feed = _feed;
    if (feed == null || feed.isEmpty) {
      return Center(
        child: Text(
          '当前频道暂无内容',
          style: TextStyle(fontSize: 13, color: VideoPlatformTheme.textMuted),
        ),
      );
    }

    return RefreshIndicator(
      onRefresh: () => _loadFeed(_loadedModeId, channel: _selectedChannelId),
      child: CustomScrollView(
        controller: _feedScrollController,
        slivers: [
          if (feed.hero != null)
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(14, 12, 14, 8),
                child: _buildHeroBanner(feed.hero!),
              ),
            ),
          for (final shelf in feed.shelves)
            if (shelf.items.isNotEmpty)
              SliverToBoxAdapter(
                child: _buildShelfSection(shelf),
              ),
          if (_gridItems.isNotEmpty)
            SliverPadding(
              padding: const EdgeInsets.all(14),
              sliver: SliverLayoutBuilder(
                builder: (context, constraints) {
                  final firstAspect = _gridItems.first.aspectRatioValue;
                  final portrait = firstAspect < 1.0;
                  final isTv = widget.appState.tvMode;
                  final targetWidth = portrait
                      ? (isTv ? 200.0 : 170.0)
                      : (isTv ? 300.0 : 260.0);
                  final cols = (constraints.crossAxisExtent / targetWidth)
                      .floor()
                      .clamp(2, isTv ? 5 : 7);
                  return SliverGrid(
                    gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                      crossAxisCount: cols,
                      crossAxisSpacing: isTv ? 16 : 12,
                      mainAxisSpacing: isTv ? 18 : 14,
                      childAspectRatio: portrait ? 0.62 : 1.18,
                    ),
                    delegate: SliverChildBuilderDelegate(
                      (context, idx) => _buildMediaCardTile(
                        _gridItems[idx],
                        playlist: _gridItems,
                        index: idx,
                      ),
                      childCount: _gridItems.length,
                    ),
                  );
                },
              ),
            ),
          if (_loadingMore)
            const SliverToBoxAdapter(
              child: Padding(
                padding: EdgeInsets.all(16),
                child: Center(child: CircularProgressIndicator()),
              ),
            )
          else if (feed.hasMore && feed.nextCursor.isNotEmpty)
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 16),
                child: Center(
                  child: OutlinedButton.icon(
                    onPressed: () {
                      _autoLoadedPages = 0;
                      unawaited(_loadMoreFeed());
                    },
                    icon: const Icon(Icons.expand_more_rounded, size: 18),
                    label: Text('加载更多（已加载 ${_gridItems.length} 条）'),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildHeroBanner(MyDouyinMediaCard hero) {
    final cover = _service.resolveMediaUrl(hero.cover);
    return TvInkWell(
      borderRadius: BorderRadius.circular(14),
      onTap: () => _openCard(
        hero,
        playlist: [hero, ..._gridItems.where((c) => c.source != hero.source || c.id != hero.id)],
        initialIndex: 0,
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(14),
        child: SizedBox(
          height: 220,
          child: Stack(
            fit: StackFit.expand,
            children: [
              if (cover.isNotEmpty)
                Image.network(
                  cover,
                  headers: _service.mediaHeaders,
                  fit: BoxFit.cover,
                  errorBuilder: (_, __, ___) =>
                      Container(color: VideoPlatformTheme.bgCard),
                )
              else
                Container(color: VideoPlatformTheme.bgCard),
              Container(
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
              Positioned(
                left: 18,
                right: 18,
                bottom: 16,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      hero.title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 20,
                        fontWeight: FontWeight.w800,
                        color: Colors.white,
                      ),
                    ),
                    if (hero.subtitle.isNotEmpty || hero.author.isNotEmpty) ...[
                      const SizedBox(height: 4),
                      Text(
                        [hero.author, hero.subtitle]
                            .where((e) => e.isNotEmpty)
                            .join(' · '),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 12.5,
                          color: Colors.white70,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildShelfSection(MyDouyinShelf shelf) {
    final portrait = myDouyinAspectRatio(shelf.aspect) < 1.0;
    final cardWidth = portrait ? 148.0 : 230.0;
    final shelfHeight = portrait ? 248.0 : 196.0;

    return Padding(
      padding: const EdgeInsets.only(top: 10, bottom: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
            child: Text(
              shelf.title,
              style: TextStyle(
                fontSize: 15,
                fontWeight: FontWeight.w700,
                color: VideoPlatformTheme.textPrimary,
              ),
            ),
          ),
          SizedBox(
            height: shelfHeight,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 14),
              itemCount: shelf.items.length,
              separatorBuilder: (_, __) => const SizedBox(width: 10),
              itemBuilder: (_, idx) => SizedBox(
                width: cardWidth,
                child: _buildMediaCardTile(
                  shelf.items[idx],
                  playlist: shelf.items,
                  index: idx,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildMediaCardTile(
    MyDouyinMediaCard card, {
    List<MyDouyinMediaCard> playlist = const [],
    int index = -1,
  }) {
    final cover = _service.resolveMediaUrl(card.cover);
    final ratio = card.aspectRatioValue < 1.0 ? 3 / 4 : 16 / 9;

    return TvInkWell(
      borderRadius: BorderRadius.circular(10),
      onTap: () => _openCard(
        card,
        playlist: playlist,
        initialIndex: index,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: ClipRRect(
              borderRadius: BorderRadius.circular(10),
              child: AspectRatio(
                aspectRatio: ratio,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    if (cover.isNotEmpty)
                      Image.network(
                        cover,
                        headers: _service.mediaHeaders,
                        fit: BoxFit.cover,
                        errorBuilder: (_, __, ___) => _buildCoverPlaceholder(card),
                      )
                    else
                      _buildCoverPlaceholder(card),
                    if (card.badge.isNotEmpty || card.isLive)
                      Positioned(
                        top: 6,
                        left: 6,
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                          decoration: BoxDecoration(
                            color: card.isLive
                                ? VideoPlatformTheme.danger
                                : Colors.black.withValues(alpha: 0.7),
                            borderRadius: BorderRadius.circular(5),
                          ),
                          child: Text(
                            card.isLive ? 'LIVE' : card.badge,
                            style: const TextStyle(
                              fontSize: 10,
                              fontWeight: FontWeight.w700,
                              color: Colors.white,
                            ),
                          ),
                        ),
                      ),
                    if (card.score.isNotEmpty)
                      Positioned(
                        top: 6,
                        right: 6,
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
                          decoration: BoxDecoration(
                            color: Colors.black.withValues(alpha: 0.68),
                            borderRadius: BorderRadius.circular(5),
                          ),
                          child: Text(
                            card.score,
                            style: TextStyle(
                              fontSize: 10,
                              fontWeight: FontWeight.w700,
                              color: VideoPlatformTheme.accent,
                            ),
                          ),
                        ),
                      ),
                    if (card.durationSec > 0 && !card.isLive)
                      Positioned(
                        right: 6,
                        bottom: 6,
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
                          decoration: BoxDecoration(
                            color: Colors.black.withValues(alpha: 0.72),
                            borderRadius: BorderRadius.circular(4),
                          ),
                          child: Text(
                            myDouyinFormatDuration(card.durationSec),
                            style: const TextStyle(fontSize: 10, color: Colors.white),
                          ),
                        ),
                      ),
                    if (card.watchProgress != null)
                      Positioned(
                        left: 0,
                        right: 0,
                        bottom: 0,
                        child: LinearProgressIndicator(
                          value: card.watchProgress,
                          minHeight: 3,
                          backgroundColor: Colors.white24,
                          color: VideoPlatformTheme.accent,
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
          const SizedBox(height: 6),
          Text(
            card.title,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w600,
              height: 1.25,
              color: VideoPlatformTheme.textPrimary,
            ),
          ),
          if (card.author.isNotEmpty || card.subtitle.isNotEmpty)
            Text(
              card.author.isNotEmpty ? card.author : card.subtitle,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11,
                color: VideoPlatformTheme.textMuted,
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildCoverPlaceholder(MyDouyinMediaCard card) {
    return Container(
      color: VideoPlatformTheme.bgCard,
      alignment: Alignment.center,
      child: Icon(
        card.isBook ? Icons.menu_book_rounded : Icons.smart_display_outlined,
        color: VideoPlatformTheme.textMuted,
        size: 28,
      ),
    );
  }

  Widget _buildSearchResults() {
    if (_searching) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_searchSections.isEmpty) {
      return Center(
        child: Text(
          '未找到「$_searchQuery」的相关结果',
          style: TextStyle(color: VideoPlatformTheme.textMuted),
        ),
      );
    }
    return ListView.builder(
      padding: const EdgeInsets.all(14),
      itemCount: _searchSections.length,
      itemBuilder: (context, idx) {
        final sec = _searchSections[idx];
        return Padding(
          padding: const EdgeInsets.only(bottom: 18),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Container(
                    width: 4,
                    height: 14,
                    decoration: BoxDecoration(
                      color: myDouyinDefaultModeColor(sec.source),
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    sec.label.isNotEmpty ? sec.label : sec.source,
                    style: TextStyle(
                      fontSize: 14.5,
                      fontWeight: FontWeight.w700,
                      color: VideoPlatformTheme.textPrimary,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    '(${sec.items.length})',
                    style: TextStyle(
                      fontSize: 12,
                      color: VideoPlatformTheme.textMuted,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              if (sec.error.isNotEmpty)
                Text(
                  sec.error,
                  style: TextStyle(fontSize: 12, color: VideoPlatformTheme.danger),
                )
              else if (sec.items.isEmpty)
                Text(
                  '无匹配结果',
                  style: TextStyle(fontSize: 12, color: VideoPlatformTheme.textMuted),
                )
              else
                SizedBox(
                  height: 210,
                  child: ListView.separated(
                    scrollDirection: Axis.horizontal,
                    itemCount: sec.items.length,
                    separatorBuilder: (_, __) => const SizedBox(width: 10),
                    itemBuilder: (_, i) => SizedBox(
                      width: sec.items[i].aspectRatioValue < 1.0 ? 132 : 220,
                      child: _buildMediaCardTile(
                        sec.items[i],
                        playlist: sec.items,
                        index: i,
                      ),
                    ),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }
}

class _MyDouyinAuthDialog extends StatefulWidget {
  final MyDouyinService service;
  const _MyDouyinAuthDialog({required this.service});

  @override
  State<_MyDouyinAuthDialog> createState() => _MyDouyinAuthDialogState();
}

class _MyDouyinAuthDialogState extends State<_MyDouyinAuthDialog> {
  Map<String, MyDouyinAuthState> _states = {};
  bool _loading = true;
  String _error = '';

  String? _qrMode;
  MyDouyinQRStart? _qrStart;
  MyDouyinQRPoll? _qrPoll;
  Uint8List? _qrPng;
  Timer? _pollTimer;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = '';
    });
    try {
      final map = await widget.service.fetchAuthStatus();
      if (!mounted) return;
      setState(() {
        _states = map;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = e.toString();
      });
    }
  }

  Future<void> _startQr(String modeId, {String site = ''}) async {
    _pollTimer?.cancel();
    setState(() {
      _qrMode = modeId;
      _qrStart = null;
      _qrPoll = null;
      _qrPng = null;
      _error = '';
    });
    try {
      final start = await widget.service.startQrLogin(modeId, site: site);
      final png = start.qrUrl.isNotEmpty
          ? await widget.service.fetchQrImagePng(start.qrUrl)
          : null;
      if (!mounted) return;
      setState(() {
        _qrStart = start;
        _qrPng = png;
      });
      final interval = Duration(seconds: start.pollIntervalSec.clamp(2, 10));
      _pollTimer = Timer.periodic(interval, (_) => unawaited(_pollQr()));
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _qrMode = null;
        _error = e.toString();
      });
    }
  }

  Future<void> _pollQr() async {
    final mode = _qrMode;
    final start = _qrStart;
    if (mode == null || start == null) return;
    try {
      final poll = await widget.service.pollQrLogin(mode, start.sessionId);
      if (!mounted) return;
      setState(() => _qrPoll = poll);
      if (poll.qrUrl.isNotEmpty && poll.qrUrl != start.qrUrl) {
        final png = await widget.service.fetchQrImagePng(poll.qrUrl);
        if (mounted && png != null) setState(() => _qrPng = png);
      }
      if (poll.isTerminal) {
        _pollTimer?.cancel();
        if (poll.isConfirmed) {
          await widget.service.fetchModes();
          await _load();
          if (mounted) setState(() => _qrMode = null);
        }
      }
    } catch (_) {}
  }

  Future<void> _openAccountsDialog(String modeId, String label) async {
    List<MyDouyinSavedAccount> accounts = const [];
    try {
      accounts = await widget.service.fetchSavedAccounts(modeId);
    } catch (_) {}
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: VideoPlatformTheme.bgElevated,
        title: Text('$label 多账号切换'),
        content: SizedBox(
          width: 380,
          child: accounts.isEmpty
              ? const Text('暂无已保存的账号')
              : Column(
                  mainAxisSize: MainAxisSize.min,
                  children: accounts.map((acc) {
                    return ListTile(
                      dense: true,
                      title: Text(acc.name.isNotEmpty ? acc.name : acc.id),
                      subtitle: acc.handle.isNotEmpty ? Text(acc.handle) : null,
                      trailing: Wrap(
                        spacing: 4,
                        children: [
                          if (acc.active)
                            Text('当前',
                                style: TextStyle(
                                    color: VideoPlatformTheme.success, fontSize: 12))
                          else
                            TextButton(
                              onPressed: () async {
                                await widget.service.switchAccount(modeId, acc.id);
                                if (ctx.mounted) Navigator.of(ctx).pop();
                                await _load();
                              },
                              child: const Text('切换'),
                            ),
                          IconButton(
                            icon: Icon(Icons.delete_outline_rounded,
                                size: 17, color: VideoPlatformTheme.danger),
                            onPressed: () async {
                              await widget.service.removeSavedAccount(modeId, acc.id);
                              if (ctx.mounted) Navigator.of(ctx).pop();
                              await _load();
                            },
                          ),
                        ],
                      ),
                    );
                  }).toList(),
                ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }

  Future<void> _promptImportCookie(String modeId) async {
    final ctrl = TextEditingController();
    final raw = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: VideoPlatformTheme.bgElevated,
        title: Text('导入 $modeId Cookie'),
        content: TextField(
          controller: ctrl,
          maxLines: 5,
          decoration: const InputDecoration(
            hintText: '粘贴 Cookie 字符串或 JSON',
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.of(ctx).pop(), child: const Text('取消')),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(ctrl.text.trim()),
            child: const Text('导入'),
          ),
        ],
      ),
    );
    ctrl.dispose();
    if (raw == null || raw.isEmpty) return;
    try {
      await widget.service.importAuthCookies(modeId, raw);
      await _load();
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    }
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: VideoPlatformTheme.bgElevated,
      title: const Text('平台账号登录'),
      content: SizedBox(
        width: MediaQuery.sizeOf(context).width < 560
            ? MediaQuery.sizeOf(context).width * 0.88
            : 480,
        height: (MediaQuery.sizeOf(context).height * 0.62).clamp(180.0, 420.0),
        child: _qrMode != null
            ? _buildQrPanel()
            : (_loading
                ? const Center(child: CircularProgressIndicator())
                : Column(
                    children: [
                      if (_error.isNotEmpty)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 8),
                          child: Text(
                            _error,
                            style: TextStyle(fontSize: 12, color: VideoPlatformTheme.danger),
                          ),
                        ),
                      Expanded(
                        child: ListView(
                          children: widget.service.modes.map((m) {
                            final st = _states[m.id] ?? const MyDouyinAuthState();
                            return ListTile(
                              dense: true,
                              leading: CircleAvatar(
                                radius: 14,
                                backgroundColor: m.resolvedAccentColor.withValues(alpha: 0.2),
                                child: Text(
                                  m.displayLabel.characters.first,
                                  style: TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w700,
                                    color: m.resolvedAccentColor,
                                  ),
                                ),
                              ),
                              title: Text(m.displayLabel),
                              subtitle: Text(
                                st.signedIn
                                    ? '已登录${st.account.isNotEmpty ? '：${st.account}' : ''}'
                                    : '未登录',
                                style: TextStyle(
                                  fontSize: 11.5,
                                  color: st.signedIn
                                      ? VideoPlatformTheme.success
                                      : VideoPlatformTheme.textMuted,
                                ),
                              ),
                              trailing: Wrap(
                                spacing: 4,
                                children: [
                                  if (m.qrLogins.isNotEmpty)
                                    ...m.qrLogins.map(
                                      (opt) => TextButton(
                                        onPressed: () => _startQr(m.id, site: opt.id),
                                        child: Text(opt.title.replaceAll('扫码登录', '')),
                                      ),
                                    )
                                  else if (st.canQr)
                                    TextButton(
                                      onPressed: () => _startQr(m.id),
                                      child: const Text('扫码'),
                                    ),
                                  if (st.canImport)
                                    TextButton(
                                      onPressed: () => _promptImportCookie(m.id),
                                      child: const Text('Cookie'),
                                    ),
                                  if (st.multiAccount)
                                    TextButton(
                                      onPressed: () => _openAccountsDialog(m.id, m.displayLabel),
                                      child: const Text('切换'),
                                    ),
                                  if (st.signedIn)
                                    TextButton(
                                      onPressed: () async {
                                        await widget.service.logoutMode(m.id);
                                        await _load();
                                      },
                                      child: Text(
                                        '退出',
                                        style: TextStyle(color: VideoPlatformTheme.danger),
                                      ),
                                    ),
                                ],
                              ),
                            );
                          }).toList(),
                        ),
                      ),
                    ],
                  )),
      ),
      actions: [
        if (_qrMode != null)
          TextButton(
            onPressed: () {
              _pollTimer?.cancel();
              setState(() => _qrMode = null);
            },
            child: const Text('返回列表'),
          ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('关闭'),
        ),
      ],
    );
  }

  Widget _buildQrPanel() {
    final start = _qrStart;
    if (start == null) {
      return const Center(child: CircularProgressIndicator());
    }
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (_qrPng != null)
            ClipRRect(
              borderRadius: BorderRadius.circular(10),
              child: Image.memory(_qrPng!, width: 200, height: 200),
            )
          else if (start.userCode.isNotEmpty)
            SelectableText(
              start.userCode,
              style: TextStyle(
                fontSize: 28,
                fontWeight: FontWeight.w800,
                letterSpacing: 3,
                color: VideoPlatformTheme.accent,
              ),
            )
          else
            Icon(Icons.qr_code_2_rounded, size: 96, color: VideoPlatformTheme.textSecondary),
          const SizedBox(height: 12),
          Text(
            _qrPoll?.message.isNotEmpty == true
                ? _qrPoll!.message
                : (start.hint.isNotEmpty ? start.hint : '请使用对应手机 App 扫码确认登录'),
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 13, color: VideoPlatformTheme.textPrimary),
          ),
          if (start.verificationUrl.isNotEmpty || start.qrUrl.isNotEmpty) ...[
            const SizedBox(height: 8),
            TextButton.icon(
              onPressed: () {
                final text = start.verificationUrl.isNotEmpty
                    ? start.verificationUrl
                    : start.qrUrl;
                Clipboard.setData(ClipboardData(text: text));
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(content: Text('已复制登录链接')),
                );
              },
              icon: const Icon(Icons.copy_rounded, size: 15),
              label: const Text('复制授权链接'),
            ),
          ],
        ],
      ),
    );
  }
}

class _MyDouyinLibraryDialog extends StatefulWidget {
  final MyDouyinService service;
  final ValueChanged<MyDouyinMediaCard> onOpenCard;

  const _MyDouyinLibraryDialog({
    required this.service,
    required this.onOpenCard,
  });

  @override
  State<_MyDouyinLibraryDialog> createState() => _MyDouyinLibraryDialogState();
}

class _MyDouyinLibraryDialogState extends State<_MyDouyinLibraryDialog>
    with SingleTickerProviderStateMixin {
  late final TabController _tabs;
  List<MyDouyinMediaCard> _bookmarks = const [];
  List<MyDouyinMediaCard> _history = const [];
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _tabs = TabController(length: 2, vsync: this);
    unawaited(_load());
  }

  @override
  void dispose() {
    _tabs.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() => _loading = true);
    try {
      final results = await Future.wait([
        widget.service.fetchBookmarks(),
        widget.service.fetchHistory(),
      ]);
      if (!mounted) return;
      setState(() {
        _bookmarks = results[0];
        _history = results[1];
        _loading = false;
      });
    } catch (_) {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: VideoPlatformTheme.bgElevated,
      title: TabBar(
        controller: _tabs,
        tabs: [
          Tab(text: '收藏 (${_bookmarks.length})'),
          Tab(text: '历史 (${_history.length})'),
        ],
      ),
      content: SizedBox(
        width: MediaQuery.sizeOf(context).width < 580
            ? MediaQuery.sizeOf(context).width * 0.88
            : 500,
        height: (MediaQuery.sizeOf(context).height * 0.62).clamp(180.0, 420.0),
        child: _loading
            ? const Center(child: CircularProgressIndicator())
            : TabBarView(
                controller: _tabs,
                children: [
                  _buildList(_bookmarks, isBookmark: true),
                  _buildList(_history, isBookmark: false),
                ],
              ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('关闭'),
        ),
      ],
    );
  }

  Widget _buildList(List<MyDouyinMediaCard> items, {required bool isBookmark}) {
    if (items.isEmpty) {
      return Center(
        child: Text(
          isBookmark ? '暂无收藏' : '暂无观看记录',
          style: TextStyle(color: VideoPlatformTheme.textMuted),
        ),
      );
    }
    return ListView.builder(
      itemCount: items.length,
      itemBuilder: (ctx, i) {
        final item = items[i];
        return ListTile(
          dense: true,
          title: Text(item.title, maxLines: 1, overflow: TextOverflow.ellipsis),
          subtitle: Text(
            [item.source, item.author, item.subtitle]
                .where((e) => e.isNotEmpty)
                .join(' · '),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          trailing: IconButton(
            icon: const Icon(Icons.delete_outline_rounded, size: 18),
            onPressed: () async {
              if (isBookmark) {
                await widget.service.removeBookmark(item.source, item.id);
              } else {
                await widget.service.deleteHistory(source: item.source, id: item.id);
              }
              await _load();
            },
          ),
          onTap: () {
            Navigator.of(context).pop();
            widget.onOpenCard(item);
          },
        );
      },
    );
  }
}

class _MyDouyinPluginMarketDialog extends StatefulWidget {
  final MyDouyinService service;
  const _MyDouyinPluginMarketDialog({required this.service});

  @override
  State<_MyDouyinPluginMarketDialog> createState() =>
      _MyDouyinPluginMarketDialogState();
}

class _MyDouyinPluginMarketDialogState extends State<_MyDouyinPluginMarketDialog> {
  List<MyDouyinMarketPlugin> _plugins = const [];
  String _warning = '';
  String _error = '';
  bool _loading = true;
  String? _busyId;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load({bool refresh = false}) async {
    setState(() {
      _loading = true;
      _error = '';
    });
    try {
      final res = await widget.service.fetchPluginMarket(refresh: refresh);
      if (!mounted) return;
      setState(() {
        _plugins = res.plugins;
        _warning = res.warning;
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

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: VideoPlatformTheme.bgElevated,
      title: Row(
        children: [
          const Expanded(child: Text('MyDouyin 插件市场')),
          IconButton(
            tooltip: '刷新市场',
            onPressed: _loading ? null : () => _load(refresh: true),
            icon: const Icon(Icons.refresh_rounded, size: 19),
          ),
        ],
      ),
      content: SizedBox(
        width: MediaQuery.sizeOf(context).width < 600
            ? MediaQuery.sizeOf(context).width * 0.88
            : 520,
        height: (MediaQuery.sizeOf(context).height * 0.62).clamp(180.0, 420.0),
        child: _loading
            ? const Center(child: CircularProgressIndicator())
            : (_error.isNotEmpty
                ? Center(child: Text(_error, style: TextStyle(color: VideoPlatformTheme.danger)))
                : Column(
                    children: [
                      if (_warning.isNotEmpty)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 8),
                          child: Text(
                            _warning,
                            style: TextStyle(fontSize: 11.5, color: VideoPlatformTheme.warning),
                          ),
                        ),
                      Expanded(
                        child: ListView.builder(
                          itemCount: _plugins.length,
                          itemBuilder: (_, idx) {
                            final p = _plugins[idx];
                            final busy = _busyId == p.id;
                            return ListTile(
                              title: Row(
                                children: [
                                  Text(p.label.isNotEmpty ? p.label : p.id),
                                  const SizedBox(width: 6),
                                  if (p.official)
                                    Container(
                                      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                                      decoration: BoxDecoration(
                                        color: VideoPlatformTheme.accent.withValues(alpha: 0.18),
                                        borderRadius: BorderRadius.circular(4),
                                      ),
                                      child: Text(
                                        '官方',
                                        style: TextStyle(
                                          fontSize: 10,
                                          color: VideoPlatformTheme.accent,
                                        ),
                                      ),
                                    ),
                                ],
                              ),
                              subtitle: Text(
                                '${p.version}${p.description.isNotEmpty ? ' · ${p.description}' : ''}',
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(fontSize: 12),
                              ),
                              trailing: busy
                                  ? const SizedBox(
                                      width: 20,
                                      height: 20,
                                      child: CircularProgressIndicator(strokeWidth: 2),
                                    )
                                  : (p.isInstalled
                                      ? Row(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            IconButton(
                                              tooltip: '插件设置',
                                              icon: const Icon(Icons.settings_outlined, size: 18),
                                              onPressed: () {
                                                showDialog<void>(
                                                  context: context,
                                                  builder: (_) => MyDouyinPluginSettingsPanel(
                                                    service: widget.service,
                                                    modeId: p.id,
                                                    modeLabel: p.label.isNotEmpty ? p.label : p.id,
                                                  ),
                                                );
                                              },
                                            ),
                                            if (p.hasUpdate)
                                              TextButton(
                                                onPressed: () async {
                                                  setState(() => _busyId = p.id);
                                                  try {
                                                    await widget.service.installMarketPlugin(p.id);
                                                    await _load();
                                                  } finally {
                                                    if (mounted) setState(() => _busyId = null);
                                                  }
                                                },
                                                child: const Text('更新'),
                                              ),
                                            TextButton(
                                              onPressed: () async {
                                                setState(() => _busyId = p.id);
                                                try {
                                                  await widget.service.removePlugin(p.id);
                                                  await _load();
                                                } finally {
                                                  if (mounted) setState(() => _busyId = null);
                                                }
                                              },
                                              child: Text(
                                                '卸载',
                                                style: TextStyle(color: VideoPlatformTheme.danger),
                                              ),
                                            ),
                                          ],
                                        )
                                      : FilledButton(
                                          onPressed: p.unsupported.isNotEmpty
                                              ? null
                                              : () async {
                                                  setState(() => _busyId = p.id);
                                                  try {
                                                    await widget.service.installMarketPlugin(p.id);
                                                    await _load();
                                                  } finally {
                                                    if (mounted) setState(() => _busyId = null);
                                                  }
                                                },
                                          child: const Text('安装'),
                                        )),
                            );
                          },
                        ),
                      ),
                    ],
                  )),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('关闭'),
        ),
      ],
    );
  }
}
