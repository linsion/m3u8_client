import 'dart:async';

import 'package:flutter/material.dart';

import '../../models/mydouyin_models.dart';
import '../../services/mydouyin_service.dart';
import '../../state/app_state.dart';
import '../theme.dart';
import '../widgets/tv_ink_well.dart';
import 'mydouyin_player_screen.dart';

/// Responsive container helper: renders as a centered dialog on desktop/TV
/// and expands cleanly on compact mobile viewports.
Future<T?> showMyDouyinPanel<T>(
  BuildContext context, {
  required WidgetBuilder builder,
}) {
  final size = MediaQuery.sizeOf(context);
  if (size.width < 640 || size.height < 500) {
    return showModalBottomSheet<T>(
      context: context,
      isScrollControlled: true,
      backgroundColor: VideoPlatformTheme.bgElevated,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (ctx) => SafeArea(
        child: SizedBox(
          height: MediaQuery.sizeOf(ctx).height * (size.height < 500 ? 0.90 : 0.85),
          child: builder(ctx),
        ),
      ),
    );
  }
  return showDialog<T>(
    context: context,
    builder: builder,
  );
}

/// Offline downloads queue panel (`GET/POST/DELETE /api/v1/downloads`).
class MyDouyinDownloadsPanel extends StatefulWidget {
  final AppState appState;
  final MyDouyinService service;

  const MyDouyinDownloadsPanel({
    super.key,
    required this.appState,
    required this.service,
  });

  @override
  State<MyDouyinDownloadsPanel> createState() => _MyDouyinDownloadsPanelState();
}

class _MyDouyinDownloadsPanelState extends State<MyDouyinDownloadsPanel> {
  List<MyDouyinDownloadItem> _items = const [];
  bool _loading = true;
  String _error = '';
  Timer? _refreshTimer;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
    _refreshTimer = Timer.periodic(
      const Duration(seconds: 4),
      (_) => unawaited(_load(silent: true)),
    );
  }

  @override
  void dispose() {
    _refreshTimer?.cancel();
    super.dispose();
  }

  Future<void> _load({bool silent = false}) async {
    if (!silent) {
      setState(() {
        _loading = true;
        _error = '';
      });
    }
    try {
      final list = await widget.service.fetchDownloads();
      if (!mounted) return;
      setState(() {
        _items = list;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      if (!silent) {
        setState(() {
          _error = e.toString();
          _loading = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final isCompact = MediaQuery.sizeOf(context).width < 640;
    final body = _loading
        ? const Center(child: CircularProgressIndicator())
        : (_error.isNotEmpty
            ? Center(
                child: Text(
                  _error,
                  style: TextStyle(color: VideoPlatformTheme.danger, fontSize: 13),
                ),
              )
            : (_items.isEmpty
                ? Center(
                    child: Text(
                      '暂无离线下载任务',
                      style: TextStyle(color: VideoPlatformTheme.textMuted),
                    ),
                  )
                : ListView.separated(
                    itemCount: _items.length,
                    separatorBuilder: (_, __) => const Divider(height: 1),
                    itemBuilder: (_, idx) {
                      final item = _items[idx];
                      final pct = (item.progress * 100).clamp(0, 100).toStringAsFixed(0);
                      return ListTile(
                        title: Text(
                          item.title.isNotEmpty ? item.title : item.id,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
                        ),
                        subtitle: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              [
                                item.source,
                                item.quality,
                                _statusLabel(item.status),
                                if (item.bytesTotal > 0)
                                  '${myDouyinFormatBytes(item.bytesDone)} / ${myDouyinFormatBytes(item.bytesTotal)}'
                                else if (item.isActive)
                                  '$pct%',
                              ].where((e) => e.isNotEmpty).join(' · '),
                              style: TextStyle(
                                fontSize: 11.5,
                                color: VideoPlatformTheme.textSecondary,
                              ),
                            ),
                            if (item.isActive) ...[
                              const SizedBox(height: 4),
                              LinearProgressIndicator(
                                value: item.progress > 0 ? item.progress.clamp(0, 1) : null,
                                minHeight: 3,
                              ),
                            ],
                            if (item.error.isNotEmpty)
                              Text(
                                item.error,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 11,
                                  color: VideoPlatformTheme.danger,
                                ),
                              ),
                          ],
                        ),
                        trailing: Wrap(
                          spacing: 2,
                          children: [
                            if (item.isCompleted && item.fileUrl.isNotEmpty)
                              IconButton(
                                tooltip: '播放离线文件',
                                icon: Icon(Icons.play_circle_fill_rounded,
                                    color: VideoPlatformTheme.accent),
                                onPressed: () {
                                  Navigator.of(context).pop();
                                  Navigator.of(context).push(
                                    MaterialPageRoute(
                                      builder: (_) => MyDouyinPlayerScreen(
                                        appState: widget.appState,
                                        service: widget.service,
                                        card: MyDouyinMediaCard(
                                          source: item.source,
                                          id: item.id,
                                          title: item.title,
                                          author: item.author,
                                          cover: item.cover,
                                        ),
                                        directStreamUrl: item.fileUrl,
                                        directDanmakuEndpoint: item.danmakuEndpoint,
                                      ),
                                    ),
                                  );
                                },
                              ),
                            if (item.isActive)
                              IconButton(
                                tooltip: '取消',
                                icon: const Icon(Icons.stop_circle_outlined, size: 19),
                                onPressed: () async {
                                  await widget.service.cancelDownload(item.jobId);
                                  await _load();
                                },
                              ),
                            if (item.canRetry)
                              IconButton(
                                tooltip: '重试',
                                icon: const Icon(Icons.refresh_rounded, size: 19),
                                onPressed: () async {
                                  await widget.service.retryDownload(item.jobId);
                                  await _load();
                                },
                              ),
                            IconButton(
                              tooltip: '删除',
                              icon: const Icon(Icons.delete_outline_rounded, size: 19),
                              onPressed: () async {
                                await widget.service.deleteDownload(item.jobId);
                                await _load();
                              },
                            ),
                          ],
                        ),
                      );
                    },
                  )));

    if (isCompact) {
      return Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          children: [
            Row(
              children: [
                const Expanded(
                  child: Text('离线下载队列',
                      style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
                ),
                IconButton(
                  onPressed: () => _load(),
                  icon: const Icon(Icons.refresh_rounded, size: 20),
                ),
                IconButton(
                  onPressed: () => Navigator.of(context).pop(),
                  icon: const Icon(Icons.close_rounded, size: 20),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Expanded(child: body),
          ],
        ),
      );
    }

    return AlertDialog(
      backgroundColor: VideoPlatformTheme.bgElevated,
      title: Row(
        children: [
          const Expanded(child: Text('离线下载队列')),
          IconButton(
            tooltip: '刷新',
            onPressed: () => _load(),
            icon: const Icon(Icons.refresh_rounded, size: 19),
          ),
        ],
      ),
      content: SizedBox(
        width: (MediaQuery.sizeOf(context).width * 0.88).clamp(240.0, 560.0),
        height: (MediaQuery.sizeOf(context).height * 0.62).clamp(180.0, 420.0),
        child: body,
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('关闭'),
        ),
      ],
    );
  }

  static String _statusLabel(String status) {
    return switch (status) {
      'queued' => '排队中',
      'downloading' => '下载中',
      'completed' => '已完成',
      'failed' => '失败',
      'canceled' => '已取消',
      _ => status,
    };
  }
}

/// Douyin direct messages inbox & thread panel (`/api/v1/douyin/dms`).
class MyDouyinDmPanel extends StatefulWidget {
  final AppState appState;
  final MyDouyinService service;

  const MyDouyinDmPanel({
    super.key,
    required this.appState,
    required this.service,
  });

  @override
  State<MyDouyinDmPanel> createState() => _MyDouyinDmPanelState();
}

class _MyDouyinDmPanelState extends State<MyDouyinDmPanel> {
  final TextEditingController _msgCtrl = TextEditingController();
  List<MyDouyinDMConversation> _conversations = const [];
  MyDouyinDMThread? _activeThread;
  bool _loading = true;
  bool _loadingThread = false;
  bool _sending = false;
  String _error = '';

  @override
  void initState() {
    super.initState();
    unawaited(_loadInbox());
  }

  @override
  void dispose() {
    _msgCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadInbox() async {
    setState(() {
      _loading = true;
      _error = '';
    });
    try {
      final list = await widget.service.fetchDmInbox();
      if (!mounted) return;
      setState(() {
        _conversations = list;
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

  Future<void> _openThread(MyDouyinDMConversation conv) async {
    setState(() {
      _loadingThread = true;
      _error = '';
    });
    try {
      final thread = await widget.service.fetchDmThread(conv.id);
      if (!mounted) return;
      setState(() {
        _activeThread = thread;
        _loadingThread = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.toString();
        _loadingThread = false;
      });
    }
  }

  Future<void> _send() async {
    final thread = _activeThread;
    final text = _msgCtrl.text.trim();
    if (thread == null || text.isEmpty || _sending) return;
    setState(() => _sending = true);
    try {
      await widget.service.sendDm(thread.conversation.id, text);
      _msgCtrl.clear();
      await _openThread(thread.conversation);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('发送失败：$e')),
        );
      }
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final isCompact = MediaQuery.sizeOf(context).width < 640;
    final thread = _activeThread;

    final content = _loading
        ? const Center(child: CircularProgressIndicator())
        : (_error.isNotEmpty && _conversations.isEmpty
            ? Center(
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Text(
                    _error,
                    textAlign: TextAlign.center,
                    style: TextStyle(color: VideoPlatformTheme.danger, fontSize: 13),
                  ),
                ),
              )
            : (thread != null
                ? _buildThreadView(thread)
                : _buildInboxList()));

    if (isCompact) {
      return Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          children: [
            Row(
              children: [
                if (thread != null)
                  IconButton(
                    icon: const Icon(Icons.arrow_back_rounded, size: 20),
                    onPressed: () => setState(() => _activeThread = null),
                  ),
                Expanded(
                  child: Text(
                    thread != null ? thread.conversation.name : '抖音私信',
                    style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
                  ),
                ),
                IconButton(
                  icon: const Icon(Icons.close_rounded, size: 20),
                  onPressed: () => Navigator.of(context).pop(),
                ),
              ],
            ),
            Expanded(child: content),
          ],
        ),
      );
    }

    return AlertDialog(
      backgroundColor: VideoPlatformTheme.bgElevated,
      title: Row(
        children: [
          if (thread != null)
            IconButton(
              icon: const Icon(Icons.arrow_back_rounded, size: 19),
              onPressed: () => setState(() => _activeThread = null),
            ),
          Expanded(
            child: Text(thread != null ? thread.conversation.name : '抖音私信'),
          ),
          IconButton(
            tooltip: '刷新',
            icon: const Icon(Icons.refresh_rounded, size: 19),
            onPressed: () =>
                thread != null ? _openThread(thread.conversation) : _loadInbox(),
          ),
        ],
      ),
      content: SizedBox(
        width: (MediaQuery.sizeOf(context).width * 0.88).clamp(240.0, 520.0),
        height: (MediaQuery.sizeOf(context).height * 0.62).clamp(180.0, 440.0),
        child: content,
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('关闭'),
        ),
      ],
    );
  }

  Widget _buildInboxList() {
    if (_conversations.isEmpty) {
      return Center(
        child: Text('暂无私信会话（需先登录抖音）',
            style: TextStyle(color: VideoPlatformTheme.textMuted)),
      );
    }
    return ListView.separated(
      itemCount: _conversations.length,
      separatorBuilder: (_, __) => const Divider(height: 1),
      itemBuilder: (_, idx) {
        final c = _conversations[idx];
        return ListTile(
          leading: CircleAvatar(
            radius: 18,
            backgroundColor: VideoPlatformTheme.bgCard,
            child: Text(c.name.isNotEmpty ? c.name.characters.first : '?'),
          ),
          title: Text(c.name, maxLines: 1, overflow: TextOverflow.ellipsis),
          subtitle: Text(
            c.lastText,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 12, color: VideoPlatformTheme.textSecondary),
          ),
          trailing: c.unread > 0
              ? CircleAvatar(
                  radius: 10,
                  backgroundColor: VideoPlatformTheme.danger,
                  child: Text(
                    '${c.unread}',
                    style: const TextStyle(fontSize: 10, color: Colors.white),
                  ),
                )
              : null,
          onTap: () => unawaited(_openThread(c)),
        );
      },
    );
  }

  Widget _buildThreadView(MyDouyinDMThread thread) {
    return Column(
      children: [
        Expanded(
          child: _loadingThread
              ? const Center(child: CircularProgressIndicator())
              : ListView.builder(
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  itemCount: thread.messages.length,
                  itemBuilder: (_, idx) {
                    final m = thread.messages[idx];
                    return Align(
                      alignment:
                          m.mine ? Alignment.centerRight : Alignment.centerLeft,
                      child: Container(
                        constraints: const BoxConstraints(maxWidth: 320),
                        margin: const EdgeInsets.symmetric(vertical: 4, horizontal: 6),
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                        decoration: BoxDecoration(
                          color: m.mine
                              ? VideoPlatformTheme.accent.withValues(alpha: 0.22)
                              : VideoPlatformTheme.bgCard,
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            if (!m.mine && m.sender.isNotEmpty)
                              Text(
                                m.sender,
                                style: TextStyle(
                                  fontSize: 10.5,
                                  color: VideoPlatformTheme.textMuted,
                                ),
                              ),
                            if (m.share != null)
                              TextButton.icon(
                                onPressed: () {
                                  Navigator.of(context).pop();
                                  Navigator.of(context).push(
                                    MaterialPageRoute(
                                      builder: (_) => MyDouyinPlayerScreen(
                                        appState: widget.appState,
                                        service: widget.service,
                                        card: m.share!,
                                      ),
                                    ),
                                  );
                                },
                                icon: const Icon(Icons.play_arrow_rounded, size: 16),
                                label: Text(
                                  m.share!.title.isNotEmpty
                                      ? m.share!.title
                                      : '打开分享作品',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                            if (m.text.isNotEmpty)
                              SelectableText(m.text, style: const TextStyle(fontSize: 13)),
                          ],
                        ),
                      ),
                    );
                  },
                ),
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            Expanded(
              child: TextField(
                controller: _msgCtrl,
                textInputAction: TextInputAction.send,
                onSubmitted: (_) => _send(),
                decoration: InputDecoration(
                  hintText: '输入消息...',
                  filled: true,
                  fillColor: VideoPlatformTheme.bgInput,
                  isDense: true,
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(8),
                    borderSide: BorderSide.none,
                  ),
                ),
              ),
            ),
            const SizedBox(width: 8),
            FilledButton(
              onPressed: _sending ? null : _send,
              child: const Text('发送'),
            ),
          ],
        ),
      ],
    );
  }
}

/// TVBox subscription / disk / live source manager & disk directory browser.
class MyDouyinTvSourcesPanel extends StatefulWidget {
  final AppState appState;
  final MyDouyinService service;

  const MyDouyinTvSourcesPanel({
    super.key,
    required this.appState,
    required this.service,
  });

  @override
  State<MyDouyinTvSourcesPanel> createState() => _MyDouyinTvSourcesPanelState();
}

class _MyDouyinTvSourcesPanelState extends State<MyDouyinTvSourcesPanel>
    with SingleTickerProviderStateMixin {
  late final TabController _tabs;
  MyDouyinTVSourcesBundle _bundle = const MyDouyinTVSourcesBundle();
  bool _loading = true;
  String _error = '';

  // Disk browser state
  MyDouyinTVSource? _browsingDisk;
  String _diskPath = '/';
  List<MyDouyinDiskEntry> _diskEntries = const [];

  @override
  void initState() {
    super.initState();
    _tabs = TabController(length: 3, vsync: this);
    unawaited(_load());
  }

  @override
  void dispose() {
    _tabs.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = '';
    });
    try {
      final b = await widget.service.fetchTvSources();
      if (!mounted) return;
      setState(() {
        _bundle = b;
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

  Future<void> _openAddDialog(String defaultKind) async {
    final nameCtrl = TextEditingController();
    final urlCtrl = TextEditingController();
    final tokenCtrl = TextEditingController();
    var kind = defaultKind;
    var diskType = 'openlist';

    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setS) => AlertDialog(
          backgroundColor: VideoPlatformTheme.bgElevated,
          title: const Text('添加 TVBox 片源'),
          content: SizedBox(
            width: 400,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Wrap(
                  spacing: 6,
                  children: [
                    ('sub', '订阅源'),
                    ('disk', '网盘'),
                    ('live', '直播源'),
                  ].map((pair) {
                    return ChoiceChip(
                      label: Text(pair.$2),
                      selected: kind == pair.$1,
                      onSelected: (_) => setS(() => kind = pair.$1),
                    );
                  }).toList(),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: nameCtrl,
                  decoration: const InputDecoration(labelText: '名称'),
                ),
                TextField(
                  controller: urlCtrl,
                  decoration: const InputDecoration(labelText: 'URL 地址'),
                ),
                if (kind == 'disk') ...[
                  const SizedBox(height: 8),
                  DropdownButtonFormField<String>(
                    initialValue: diskType,
                    decoration: const InputDecoration(labelText: '网盘类型'),
                    items: const [
                      DropdownMenuItem(value: 'openlist', child: Text('OpenList / Alist')),
                      DropdownMenuItem(value: 'webdav', child: Text('WebDAV')),
                    ],
                    onChanged: (v) {
                      if (v != null) setS(() => diskType = v);
                    },
                  ),
                  TextField(
                    controller: tokenCtrl,
                    decoration: const InputDecoration(labelText: 'Token / 密码（可选）'),
                  ),
                ],
              ],
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.of(ctx).pop(false), child: const Text('取消')),
            FilledButton(onPressed: () => Navigator.of(ctx).pop(true), child: const Text('添加')),
          ],
        ),
      ),
    );
    if (ok == true && urlCtrl.text.trim().isNotEmpty) {
      try {
        await widget.service.addTvSource(
          kind: kind,
          name: nameCtrl.text.trim().isNotEmpty ? nameCtrl.text.trim() : urlCtrl.text.trim(),
          url: urlCtrl.text.trim(),
          type: kind == 'disk' ? diskType : '',
          token: tokenCtrl.text.trim(),
        );
        await _load();
      } catch (e) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('添加失败：$e')),
          );
        }
      }
    }
    nameCtrl.dispose();
    urlCtrl.dispose();
    tokenCtrl.dispose();
  }

  Future<void> _browseDisk(MyDouyinTVSource disk, String path) async {
    setState(() {
      _browsingDisk = disk;
      _diskPath = path;
      _loading = true;
    });
    try {
      final entries = await widget.service.fetchDiskList(disk.id, path: path);
      if (!mounted) return;
      setState(() {
        _diskEntries = entries;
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
    final isCompact = MediaQuery.sizeOf(context).width < 640;

    final body = _browsingDisk != null
        ? Column(
            children: [
              Row(
                children: [
                  IconButton(
                    icon: const Icon(Icons.arrow_back_rounded, size: 19),
                    onPressed: () => setState(() => _browsingDisk = null),
                  ),
                  Expanded(
                    child: Text(
                      '${_browsingDisk!.name} · $_diskPath',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13),
                    ),
                  ),
                ],
              ),
              Expanded(
                child: _loading
                    ? const Center(child: CircularProgressIndicator())
                    : ListView.builder(
                        itemCount: _diskEntries.length,
                        itemBuilder: (_, idx) {
                          final entry = _diskEntries[idx];
                          return ListTile(
                            dense: true,
                            leading: Icon(
                              entry.isDir
                                  ? Icons.folder_rounded
                                  : (entry.isVideo
                                      ? Icons.movie_outlined
                                      : Icons.insert_drive_file_outlined),
                              size: 20,
                            ),
                            title: Text(entry.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                            subtitle: entry.isDir
                                ? null
                                : Text(myDouyinFormatBytes(entry.size),
                                    style: const TextStyle(fontSize: 11)),
                            onTap: () {
                              if (entry.isDir) {
                                unawaited(_browseDisk(_browsingDisk!, entry.path));
                              } else if (entry.isVideo && entry.url.isNotEmpty) {
                                Navigator.of(context).pop();
                                Navigator.of(context).push(
                                  MaterialPageRoute(
                                    builder: (_) => MyDouyinPlayerScreen(
                                      appState: widget.appState,
                                      service: widget.service,
                                      card: MyDouyinMediaCard(
                                        source: 'tvbox',
                                        id: entry.path,
                                        title: entry.name,
                                      ),
                                      directStreamUrl: entry.url,
                                    ),
                                  ),
                                );
                              }
                            },
                          );
                        },
                      ),
              ),
            ],
          )
        : (_loading
            ? const Center(child: CircularProgressIndicator())
            : (_error.isNotEmpty
                ? Center(
                    child: Text(_error,
                        style: TextStyle(color: VideoPlatformTheme.danger, fontSize: 13)),
                  )
                : TabBarView(
                    controller: _tabs,
                    children: [
                      _buildSourceList(_bundle.subscriptions, kind: 'sub'),
                      _buildSourceList(_bundle.disks, kind: 'disk'),
                      _buildSourceList(_bundle.lives, kind: 'live'),
                    ],
                  )));

    final header = _browsingDisk == null
        ? TabBar(
            controller: _tabs,
            tabs: [
              Tab(text: '订阅 (${_bundle.subscriptions.length})'),
              Tab(text: '网盘 (${_bundle.disks.length})'),
              Tab(text: '直播 (${_bundle.lives.length})'),
            ],
          )
        : null;

    if (isCompact) {
      return Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          children: [
            Row(
              children: [
                const Expanded(
                  child: Text('TVBox 片源管理',
                      style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
                ),
                IconButton(
                  tooltip: '添加',
                  onPressed: () => _openAddDialog('sub'),
                  icon: const Icon(Icons.add_rounded),
                ),
                IconButton(
                  onPressed: () => Navigator.of(context).pop(),
                  icon: const Icon(Icons.close_rounded),
                ),
              ],
            ),
            if (header != null) header,
            Expanded(child: body),
          ],
        ),
      );
    }

    return AlertDialog(
      backgroundColor: VideoPlatformTheme.bgElevated,
      title: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              const Expanded(child: Text('TVBox 片源管理')),
              TextButton.icon(
                onPressed: () => _openAddDialog('sub'),
                icon: const Icon(Icons.add_rounded, size: 17),
                label: const Text('添加'),
              ),
            ],
          ),
          if (header != null) header,
        ],
      ),
      content: SizedBox(
        width: (MediaQuery.sizeOf(context).width * 0.88).clamp(240.0, 560.0),
        height: (MediaQuery.sizeOf(context).height * 0.62).clamp(180.0, 420.0),
        child: body,
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('关闭'),
        ),
      ],
    );
  }

  Widget _buildSourceList(List<MyDouyinTVSource> list, {required String kind}) {
    if (list.isEmpty) {
      return Center(
        child: Text('暂无配置', style: TextStyle(color: VideoPlatformTheme.textMuted)),
      );
    }
    return ListView.separated(
      itemCount: list.length,
      separatorBuilder: (_, __) => const Divider(height: 1),
      itemBuilder: (_, idx) {
        final s = list[idx];
        return ListTile(
          dense: true,
          title: Row(
            children: [
              Expanded(
                child: Text(s.name, maxLines: 1, overflow: TextOverflow.ellipsis),
              ),
              if (s.active)
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                  decoration: BoxDecoration(
                    color: VideoPlatformTheme.success.withValues(alpha: 0.18),
                    borderRadius: BorderRadius.circular(4),
                  ),
                  child: Text('当前',
                      style: TextStyle(fontSize: 10, color: VideoPlatformTheme.success)),
                ),
            ],
          ),
          subtitle: Text(s.url, maxLines: 1, overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 11)),
          trailing: Wrap(
            spacing: 2,
            children: [
              if (kind == 'sub' && !s.active)
                TextButton(
                  onPressed: () async {
                    await widget.service.activateTvSource(s.id);
                    await _load();
                  },
                  child: const Text('启用'),
                ),
              if (kind == 'disk')
                TextButton(
                  onPressed: () => _browseDisk(s, '/'),
                  child: const Text('浏览'),
                ),
              IconButton(
                icon: Icon(Icons.delete_outline_rounded,
                    size: 18, color: VideoPlatformTheme.danger),
                onPressed: () async {
                  await widget.service.removeTvSource(s.id, kind);
                  await _load();
                },
              ),
            ],
          ),
        );
      },
    );
  }
}

/// Vertical comic chapter reader for MyDouyin comic plugins.
class MyDouyinComicReaderScreen extends StatefulWidget {
  final MyDouyinService service;
  final MyDouyinMediaCard comic;

  const MyDouyinComicReaderScreen({
    super.key,
    required this.service,
    required this.comic,
  });

  @override
  State<MyDouyinComicReaderScreen> createState() =>
      _MyDouyinComicReaderScreenState();
}

class _MyDouyinComicReaderScreenState extends State<MyDouyinComicReaderScreen> {
  final ScrollController _scroll = ScrollController();
  MyDouyinComicChapter? _chapter;
  bool _loading = true;
  String _error = '';

  @override
  void initState() {
    super.initState();
    unawaited(_loadChapter());
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _loadChapter({String chapterId = ''}) async {
    setState(() {
      _loading = true;
      _error = '';
    });
    try {
      final ch = await widget.service.fetchComicChapter(
        widget.comic.source,
        widget.comic.id,
        chapterId: chapterId,
      );
      if (!mounted) return;
      setState(() {
        _chapter = ch;
        _loading = false;
      });
      if (_scroll.hasClients) _scroll.jumpTo(0);
      unawaited(
        widget.service.saveComicProgress(
          widget.comic.source,
          bookId: ch.bookId,
          chapterId: ch.chapterId,
          totalPages: ch.pages.length,
        ),
      );
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = e.toString();
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final ch = _chapter;
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: const Color(0xFF101114),
        foregroundColor: Colors.white,
        title: Text(
          ch?.title.isNotEmpty == true ? ch!.title : widget.comic.title,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontSize: 15),
        ),
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : (_error.isNotEmpty
              ? Center(
                  child: Text(_error, style: const TextStyle(color: Colors.white70)),
                )
              : (ch == null
                  ? const SizedBox.shrink()
                  : ListView(
                      controller: _scroll,
                      children: [
                        ...ch.pages.map((p) {
                          final url = widget.service.resolveMediaUrl(p.url);
                          return Image.network(
                            url,
                            headers: widget.service.mediaHeaders,
                            fit: BoxFit.fitWidth,
                            errorBuilder: (_, __, ___) => const SizedBox(
                              height: 160,
                              child: Center(
                                child: Icon(Icons.broken_image_outlined,
                                    color: Colors.white38, size: 36),
                              ),
                            ),
                          );
                        }),
                        Padding(
                          padding: const EdgeInsets.all(20),
                          child: Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              TvInkWell(
                                borderRadius: BorderRadius.circular(8),
                                onTap: ch.prevId.isNotEmpty
                                    ? () => _loadChapter(chapterId: ch.prevId)
                                    : null,
                                child: OutlinedButton.icon(
                                  onPressed: ch.prevId.isNotEmpty
                                      ? () => _loadChapter(chapterId: ch.prevId)
                                      : null,
                                  icon: const Icon(Icons.chevron_left_rounded),
                                  label: const Text('上一话'),
                                ),
                              ),
                              TvInkWell(
                                borderRadius: BorderRadius.circular(8),
                                onTap: ch.nextId.isNotEmpty
                                    ? () => _loadChapter(chapterId: ch.nextId)
                                    : null,
                                child: FilledButton.icon(
                                  onPressed: ch.nextId.isNotEmpty
                                      ? () => _loadChapter(chapterId: ch.nextId)
                                      : null,
                                  icon: const Icon(Icons.chevron_right_rounded),
                                  label: const Text('下一话'),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ))),
    );
  }
}

/// Core settings & WebDAV sync panel (`/api/v1/settings` & `/api/v1/webdav`).
class MyDouyinCoreSettingsPanel extends StatefulWidget {
  final MyDouyinService service;
  const MyDouyinCoreSettingsPanel({super.key, required this.service});

  @override
  State<MyDouyinCoreSettingsPanel> createState() =>
      _MyDouyinCoreSettingsPanelState();
}

class _MyDouyinCoreSettingsPanelState extends State<MyDouyinCoreSettingsPanel>
    with SingleTickerProviderStateMixin {
  late final TabController _tabs;
  MyDouyinCoreSettings _settings = const MyDouyinCoreSettings();
  MyDouyinWebDAVView _webdav = const MyDouyinWebDAVView();

  final TextEditingController _proxyCtrl = TextEditingController();
  final TextEditingController _davUrlCtrl = TextEditingController();
  final TextEditingController _davDirCtrl = TextEditingController();
  final TextEditingController _davUserCtrl = TextEditingController();
  final TextEditingController _davPwdCtrl = TextEditingController();
  final TextEditingController _davPassphraseCtrl = TextEditingController();

  bool _loading = true;
  bool _busy = false;
  String _message = '';
  String _error = '';

  @override
  void initState() {
    super.initState();
    _tabs = TabController(length: 2, vsync: this);
    unawaited(_load());
  }

  @override
  void dispose() {
    _tabs.dispose();
    _proxyCtrl.dispose();
    _davUrlCtrl.dispose();
    _davDirCtrl.dispose();
    _davUserCtrl.dispose();
    _davPwdCtrl.dispose();
    _davPassphraseCtrl.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = '';
    });
    try {
      final s = await widget.service.fetchCoreSettings();
      final d = await widget.service.fetchWebDAV();
      if (!mounted) return;
      _proxyCtrl.text = s.proxyUrl;
      _davUrlCtrl.text = d.url;
      _davDirCtrl.text = d.dir;
      _davUserCtrl.text = d.user;
      setState(() {
        _settings = s;
        _webdav = d;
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

  Future<void> _patchSetting(Map<String, dynamic> patch) async {
    setState(() {
      _busy = true;
      _error = '';
      _message = '';
    });
    try {
      final next = await widget.service.updateCoreSettings(patch);
      if (!mounted) return;
      setState(() {
        _settings = next;
        _message = '设置已保存';
      });
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _saveWebDAV() async {
    setState(() {
      _busy = true;
      _error = '';
      _message = '';
    });
    try {
      final patch = <String, dynamic>{
        'url': _davUrlCtrl.text.trim(),
        'dir': _davDirCtrl.text.trim(),
        'user': _davUserCtrl.text.trim(),
        'autoSync': _webdav.autoSync,
      };
      if (_davPwdCtrl.text.isNotEmpty) patch['password'] = _davPwdCtrl.text;
      if (_davPassphraseCtrl.text.isNotEmpty) {
        patch['passphrase'] = _davPassphraseCtrl.text;
      }
      final next = await widget.service.updateWebDAV(patch);
      if (!mounted) return;
      _davPwdCtrl.clear();
      _davPassphraseCtrl.clear();
      setState(() {
        _webdav = next;
        _message = 'WebDAV 配置已保存';
      });
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final isCompact = MediaQuery.sizeOf(context).width < 640;
    final body = _loading
        ? const Center(child: CircularProgressIndicator())
        : Column(
            children: [
              if (_error.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(bottom: 6),
                  child: Text(_error,
                      style: TextStyle(fontSize: 12, color: VideoPlatformTheme.danger)),
                ),
              if (_message.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(bottom: 6),
                  child: Text(_message,
                      style: TextStyle(fontSize: 12, color: VideoPlatformTheme.success)),
                ),
              Expanded(
                child: TabBarView(
                  controller: _tabs,
                  children: [
                    ListView(
                      children: [
                        Row(
                          children: [
                            Expanded(
                              child: TextField(
                                controller: _proxyCtrl,
                                decoration: const InputDecoration(
                                  labelText: '海外代理地址 (HTTP/SOCKS5)',
                                  hintText: 'http://127.0.0.1:7890',
                                ),
                              ),
                            ),
                            const SizedBox(width: 8),
                            FilledButton(
                              onPressed: _busy
                                  ? null
                                  : () => _patchSetting({'proxyUrl': _proxyCtrl.text.trim()}),
                              child: const Text('保存'),
                            ),
                          ],
                        ),
                        SwitchListTile(
                          dense: true,
                          title: const Text('TVBox 走代理'),
                          value: _settings.tvboxUseProxy,
                          onChanged: (v) => _patchSetting({'tvboxUseProxy': v}),
                        ),
                        SwitchListTile(
                          dense: true,
                          title: const Text('启用 TVBox 本地 T3 引擎'),
                          value: _settings.tvboxLocalT3,
                          onChanged: (v) => _patchSetting({'tvboxLocalT3': v}),
                        ),
                        SwitchListTile(
                          dense: true,
                          title: const Text('默认开启弹幕'),
                          value: _settings.danmaku,
                          onChanged: (v) => _patchSetting({'danmaku': v}),
                        ),
                        SwitchListTile(
                          dense: true,
                          title: const Text('默认开启字幕'),
                          value: _settings.subtitles,
                          onChanged: (v) => _patchSetting({'subtitles': v}),
                        ),
                        SwitchListTile(
                          dense: true,
                          title: const Text('双语字幕'),
                          value: _settings.subtitleBilingual,
                          onChanged: (v) => _patchSetting({'subtitleBilingual': v}),
                        ),
                        SwitchListTile(
                          dense: true,
                          title: const Text('自动跳过片头片尾'),
                          value: _settings.skipIntroOutro,
                          onChanged: (v) => _patchSetting({'skipIntroOutro': v}),
                        ),
                        SwitchListTile(
                          dense: true,
                          title: const Text('自动连播下一集'),
                          value: _settings.autoNext,
                          onChanged: (v) => _patchSetting({'autoNext': v}),
                        ),
                        SwitchListTile(
                          dense: true,
                          title: const Text('响度均衡'),
                          value: _settings.loudnessNorm,
                          onChanged: (v) => _patchSetting({'loudnessNorm': v}),
                        ),
                      ],
                    ),
                    ListView(
                      children: [
                        TextField(
                          controller: _davUrlCtrl,
                          decoration: const InputDecoration(labelText: 'WebDAV 地址'),
                        ),
                        TextField(
                          controller: _davDirCtrl,
                          decoration: const InputDecoration(labelText: '同步目录（可选）'),
                        ),
                        TextField(
                          controller: _davUserCtrl,
                          decoration: const InputDecoration(labelText: '用户名'),
                        ),
                        TextField(
                          controller: _davPwdCtrl,
                          obscureText: true,
                          decoration: InputDecoration(
                            labelText: _webdav.passwordSet ? '密码（已设置，留空保持）' : '密码',
                          ),
                        ),
                        TextField(
                          controller: _davPassphraseCtrl,
                          obscureText: true,
                          decoration: InputDecoration(
                            labelText: _webdav.passphraseSet
                                ? '加密口令（已设置，留空保持）'
                                : '加密口令（至少 8 位）',
                          ),
                        ),
                        SwitchListTile(
                          dense: true,
                          title: const Text('自动同步账号与历史'),
                          value: _webdav.autoSync,
                          onChanged: (v) {
                            setState(() {
                              _webdav = MyDouyinWebDAVView(
                                url: _webdav.url,
                                dir: _webdav.dir,
                                user: _webdav.user,
                                passwordSet: _webdav.passwordSet,
                                passphraseSet: _webdav.passphraseSet,
                                autoSync: v,
                                syncedAt: _webdav.syncedAt,
                                syncUp: _webdav.syncUp,
                                syncDown: _webdav.syncDown,
                                syncError: _webdav.syncError,
                              );
                            });
                          },
                        ),
                        const SizedBox(height: 10),
                        Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: [
                            FilledButton(
                              onPressed: _busy ? null : _saveWebDAV,
                              child: const Text('保存配置'),
                            ),
                            OutlinedButton(
                              onPressed: _busy
                                  ? null
                                  : () async {
                                      setState(() {
                                        _busy = true;
                                        _error = '';
                                        _message = '';
                                      });
                                      try {
                                        await widget.service.testWebDAV();
                                        if (mounted) {
                                          setState(() => _message = 'WebDAV 连接测试成功');
                                        }
                                      } catch (e) {
                                        if (mounted) setState(() => _error = e.toString());
                                      } finally {
                                        if (mounted) setState(() => _busy = false);
                                      }
                                    },
                              child: const Text('测试连接'),
                            ),
                            OutlinedButton(
                              onPressed: _busy
                                  ? null
                                  : () async {
                                      setState(() {
                                        _busy = true;
                                        _error = '';
                                        _message = '';
                                      });
                                      try {
                                        final res = await widget.service.syncWebDAVNow();
                                        if (mounted) {
                                          setState(() {
                                            _webdav = res;
                                            _message =
                                                '同步完成（上传 ${res.syncUp} / 拉取 ${res.syncDown}）';
                                          });
                                        }
                                      } catch (e) {
                                        if (mounted) setState(() => _error = e.toString());
                                      } finally {
                                        if (mounted) setState(() => _busy = false);
                                      }
                                    },
                              child: const Text('立即同步'),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          );

    final tabBar = TabBar(
      controller: _tabs,
      tabs: const [
        Tab(text: '核心设置'),
        Tab(text: 'WebDAV 同步'),
      ],
    );

    if (isCompact) {
      return Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          children: [
            Row(
              children: [
                const Expanded(
                  child: Text('MyDouyin 设置与同步',
                      style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
                ),
                IconButton(
                  onPressed: () => Navigator.of(context).pop(),
                  icon: const Icon(Icons.close_rounded),
                ),
              ],
            ),
            tabBar,
            const SizedBox(height: 8),
            Expanded(child: body),
          ],
        ),
      );
    }

    return AlertDialog(
      backgroundColor: VideoPlatformTheme.bgElevated,
      title: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Align(
            alignment: Alignment.centerLeft,
            child: Text('MyDouyin 设置与同步'),
          ),
          tabBar,
        ],
      ),
      content: SizedBox(
        width: (MediaQuery.sizeOf(context).width * 0.88).clamp(240.0, 540.0),
        height: (MediaQuery.sizeOf(context).height * 0.62).clamp(180.0, 440.0),
        child: body,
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

/// Dynamic plugin settings panel (`/api/v1/modes/{mode}/settings`).
class MyDouyinPluginSettingsPanel extends StatefulWidget {
  final MyDouyinService service;
  final String modeId;
  final String modeLabel;

  const MyDouyinPluginSettingsPanel({
    super.key,
    required this.service,
    required this.modeId,
    required this.modeLabel,
  });

  @override
  State<MyDouyinPluginSettingsPanel> createState() =>
      _MyDouyinPluginSettingsPanelState();
}

class _MyDouyinPluginSettingsPanelState
    extends State<MyDouyinPluginSettingsPanel> {
  MyDouyinPluginSettings? _schema;
  bool _loading = true;
  String _error = '';
  String _notice = '';
  final Map<String, TextEditingController> _textCtrls = {};

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void dispose() {
    for (final c in _textCtrls.values) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = '';
    });
    try {
      final schema = await widget.service.fetchPluginSettings(widget.modeId);
      if (!mounted) return;
      _applySchema(schema);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.toString();
        _loading = false;
      });
    }
  }

  void _applySchema(MyDouyinPluginSettings schema) {
    for (final sec in schema.sections) {
      for (final f in sec.fields) {
        if (f.kind == 'text' || f.kind == 'password' || f.kind == 'textarea') {
          _textCtrls.putIfAbsent(f.key, () => TextEditingController(text: f.value));
        }
      }
    }
    setState(() {
      _schema = schema;
      _loading = false;
    });
  }

  Future<void> _runAction(String actionId, [Map<String, String> payload = const {}]) async {
    try {
      final res = await widget.service.runPluginSettingAction(
        widget.modeId,
        actionId: actionId,
        payload: payload,
      );
      if (!mounted) return;
      if (res.message.isNotEmpty) {
        setState(() => _notice = res.message);
      }
      if (res.schema != null) {
        _applySchema(res.schema!);
      } else if (res.reload) {
        await _load();
      }
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    }
  }

  @override
  Widget build(BuildContext context) {
    final schema = _schema;
    return AlertDialog(
      backgroundColor: VideoPlatformTheme.bgElevated,
      title: Text(
        schema?.title.isNotEmpty == true
            ? schema!.title
            : '${widget.modeLabel} 插件设置',
      ),
      content: SizedBox(
        width: (MediaQuery.sizeOf(context).width * 0.88).clamp(240.0, 500.0),
        height: (MediaQuery.sizeOf(context).height * 0.60).clamp(180.0, 400.0),
        child: _loading
            ? const Center(child: CircularProgressIndicator())
            : (_error.isNotEmpty
                ? Center(
                    child: Text(_error,
                        style: TextStyle(color: VideoPlatformTheme.danger)),
                  )
                : ListView(
                    children: [
                      if (_notice.isNotEmpty)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 8),
                          child: Text(_notice,
                              style: TextStyle(
                                  fontSize: 12, color: VideoPlatformTheme.success)),
                        ),
                      if (schema?.status.isNotEmpty == true)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 10),
                          child: Text(schema!.status,
                              style: TextStyle(
                                  fontSize: 12, color: VideoPlatformTheme.textSecondary)),
                        ),
                      for (final sec in schema?.sections ?? const []) ...[
                        Padding(
                          padding: const EdgeInsets.only(top: 8, bottom: 4),
                          child: Text(sec.title,
                              style: const TextStyle(
                                  fontSize: 13.5, fontWeight: FontWeight.w700)),
                        ),
                        for (final f in sec.fields)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 8),
                            child: _buildField(f),
                          ),
                      ],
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

  Widget _buildField(MyDouyinPluginSettingField f) {
    if (f.kind == 'button' || f.kind == 'action') {
      return Align(
        alignment: Alignment.centerLeft,
        child: FilledButton.tonal(
          onPressed: f.actionId.isNotEmpty ? () => _runAction(f.actionId) : null,
          child: Text(f.buttonLabel.isNotEmpty ? f.buttonLabel : f.label),
        ),
      );
    }
    if (f.kind == 'toggle' || f.kind == 'switch') {
      return SwitchListTile(
        dense: true,
        contentPadding: EdgeInsets.zero,
        title: Text(f.label),
        subtitle: f.description.isNotEmpty ? Text(f.description) : null,
        value: f.boolValue,
        onChanged: f.actionId.isNotEmpty
            ? (v) => _runAction(f.actionId, {f.key: v.toString()})
            : null,
      );
    }
    final ctrl = _textCtrls.putIfAbsent(f.key, () => TextEditingController(text: f.value));
    return Row(
      children: [
        Expanded(
          child: TextField(
            controller: ctrl,
            obscureText: f.kind == 'password',
            decoration: InputDecoration(
              labelText: f.label,
              hintText: f.placeholder,
              isDense: true,
            ),
          ),
        ),
        if (f.actionId.isNotEmpty) ...[
          const SizedBox(width: 8),
          OutlinedButton(
            onPressed: () => _runAction(f.actionId, {f.key: ctrl.text.trim()}),
            child: Text(f.buttonLabel.isNotEmpty ? f.buttonLabel : '保存'),
          ),
        ],
      ],
    );
  }
}
