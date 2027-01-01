import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../models/wechat_models.dart';
import '../../services/wechat_protocol_service.dart';
import '../../state/app_state.dart';
import '../theme.dart';

const Color _kWeChatGreen = Color(0xFF07C160);
const Color _kWeChatGreenDark = Color(0xFF059E4E);

const List<String> _kQuickWeChatEmojis = [
  '😀', '😂', '🥹', '😊', '😍', '🤔', '😎', '😭', '😤', '🥳',
  '👍', '👌', '🙏', '🤝', '💪', '🎉', '🔥', '❤️', '💯', '✅',
  '👀', '☕', '🚀', '✨',
];

class WeChatScreen extends StatefulWidget {
  final AppState appState;
  final WeChatProtocolService? serviceOverride;

  const WeChatScreen({
    super.key,
    required this.appState,
    this.serviceOverride,
  });

  @override
  State<WeChatScreen> createState() => _WeChatScreenState();
}

class _WeChatScreenState extends State<WeChatScreen> {
  late final WeChatProtocolService _service;
  final TextEditingController _searchCtrl = TextEditingController();
  final TextEditingController _composerCtrl = TextEditingController();
  final TextEditingController _hubUrlCtrl = TextEditingController();
  final TextEditingController _hubTokenCtrl = TextEditingController();
  final TextEditingController _hubAccountCtrl = TextEditingController();
  final ScrollController _msgScrollCtrl = ScrollController();

  int _leftTabIndex = 0; // 0: chats, 1: contacts
  bool _showSettingsPanel = false;
  bool _hubEnabledDraft = false;
  bool _sending = false;
  int _lastMsgCount = 0;
  String? _lastRenderedChatId;
  bool _loadingRoomRoster = false;

  @override
  void initState() {
    super.initState();
    _service = widget.serviceOverride ?? WeChatProtocolService.instance;
    _service.addListener(_onServiceUpdated);
    unawaited(_bootstrap());
  }

  Future<void> _bootstrap() async {
    await _service.ensureInitialized(api: widget.appState.api);
    if (!mounted) return;
    _syncHubDraftFromServer();
    setState(() {});
  }

  void _syncHubDraftFromServer() {
    final info = _service.serverInfo;
    _hubEnabledDraft = info.hubEnabled;
    _hubUrlCtrl.text = info.hubBaseUrl;
    _hubAccountCtrl.text = info.hubAccountId;
  }

  void _onServiceUpdated() {
    if (!mounted) return;
    if (_hubUrlCtrl.text.isEmpty && _service.serverInfo.hubBaseUrl.isNotEmpty) {
      _syncHubDraftFromServer();
    }
    final chatId = _service.selectedChatId;
    final msgs =
        chatId == null ? const <WeChatMessage>[] : _service.messagesFor(chatId);
    final shouldScroll =
        chatId != _lastRenderedChatId || msgs.length != _lastMsgCount;
    _lastRenderedChatId = chatId;
    _lastMsgCount = msgs.length;
    setState(() {});
    if (shouldScroll && chatId != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _scrollToBottom());
    }
  }

  void _scrollToBottom() {
    if (!_msgScrollCtrl.hasClients) return;
    _msgScrollCtrl.animateTo(
      _msgScrollCtrl.position.maxScrollExtent,
      duration: const Duration(milliseconds: 180),
      curve: Curves.easeOut,
    );
  }

  @override
  void dispose() {
    _service.removeListener(_onServiceUpdated);
    _searchCtrl.dispose();
    _composerCtrl.dispose();
    _hubUrlCtrl.dispose();
    _hubTokenCtrl.dispose();
    _hubAccountCtrl.dispose();
    _msgScrollCtrl.dispose();
    super.dispose();
  }

  Future<void> _handleSend() async {
    final chatId = _service.selectedChatId;
    final text = _composerCtrl.text;
    if (chatId == null || text.trim().isEmpty || _sending) return;
    setState(() => _sending = true);
    final ok = await _service.sendText(chatId, text);
    if (mounted) {
      setState(() => _sending = false);
      if (ok) {
        _composerCtrl.clear();
        WidgetsBinding.instance.addPostFrameCallback((_) => _scrollToBottom());
      }
    }
  }

  Future<void> _promptCreateAccount() async {
    final ctrl = TextEditingController();
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: VideoPlatformTheme.bgElevated,
        title: Text(
          '新增服务端微信账号',
          style: TextStyle(color: VideoPlatformTheme.textPrimary, fontSize: 16),
        ),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          style: TextStyle(color: VideoPlatformTheme.textPrimary),
          decoration: const InputDecoration(
            labelText: '账号备注名称',
            hintText: '例如：工作号 / 测试号',
            border: OutlineInputBorder(),
            isDense: true,
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: _kWeChatGreen,
              foregroundColor: Colors.white,
            ),
            onPressed: () => Navigator.of(ctx).pop(ctrl.text.trim()),
            child: const Text('创建'),
          ),
        ],
      ),
    );
    ctrl.dispose();
    if (name != null) {
      await _service.createAccount(name);
    }
  }

  Future<void> _openRoomRosterDialog(WeChatChat chat) async {
    setState(() => _loadingRoomRoster = true);
    final roster = await _service.lookupRoom(chat.id);
    if (!mounted) return;
    setState(() => _loadingRoomRoster = false);
    if (roster == null) return;
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: VideoPlatformTheme.bgElevated,
        title: Text(
          '群成员 (${roster.members.length})',
          style: TextStyle(
            color: VideoPlatformTheme.textPrimary,
            fontSize: 16,
            fontWeight: FontWeight.w700,
          ),
        ),
        content: SizedBox(
          width: 380,
          height: 360,
          child: ListView.builder(
            itemCount: roster.members.length,
            itemBuilder: (_, idx) {
              final m = roster.members[idx];
              final isOwner = roster.owner == m.username;
              return ListTile(
                dense: true,
                leading: _buildAvatar(
                  title: m.displayName,
                  isGroup: false,
                  size: 32,
                ),
                title: Text(
                  m.displayName,
                  style: TextStyle(
                    color: VideoPlatformTheme.textPrimary,
                    fontSize: 13.5,
                  ),
                ),
                subtitle: Text(
                  m.username,
                  style: TextStyle(
                    color: VideoPlatformTheme.textMuted,
                    fontSize: 11,
                  ),
                ),
                trailing:
                    isOwner
                        ? Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: _kWeChatGreen.withValues(alpha: 0.16),
                            borderRadius: BorderRadius.circular(4),
                          ),
                          child: const Text(
                            '群主',
                            style: TextStyle(
                              fontSize: 10.5,
                              color: _kWeChatGreen,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        )
                        : null,
              );
            },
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

  @override
  Widget build(BuildContext context) {
    final isWide = MediaQuery.of(context).size.width >= 760;
    final isReady = _service.status.authState.isLoggedIn;

    return Material(
      color: VideoPlatformTheme.bgPrimary,
      child: Column(
        children: [
          _buildTopBar(),
          if (_service.errorMessage.isNotEmpty)
            _buildBanner(
              text: _service.errorMessage,
              color: VideoPlatformTheme.danger,
              icon: Icons.error_outline_rounded,
            ),
          if (_service.noticeMessage.isNotEmpty)
            _buildBanner(
              text: _service.noticeMessage,
              color: _kWeChatGreen,
              icon: Icons.check_circle_outline_rounded,
            ),
          Expanded(
            child:
                (_showSettingsPanel || !isReady)
                    ? _buildServerSetupAndLoginView(showBackToChats: isReady)
                    : isWide
                    ? _buildWideChatLayout()
                    : _buildNarrowChatLayout(),
          ),
        ],
      ),
    );
  }

  Widget _buildTopBar() {
    final info = _service.serverInfo;
    final st = _service.status;
    final modeLabel = switch (info.backendMode) {
      'daemon' => '服务端 wechat-daemon',
      'hub' => '服务端 Hub 代理',
      _ => '服务端未部署引擎',
    };
    final statusColor =
        st.authState.isLoggedIn
            ? _kWeChatGreen
            : st.authState.isLoginInProgress
            ? VideoPlatformTheme.warning
            : VideoPlatformTheme.textMuted;

    return Container(
      height: 52,
      padding: const EdgeInsets.symmetric(horizontal: 14),
      decoration: BoxDecoration(
        color: VideoPlatformTheme.bgElevated,
        border: Border(
          bottom: BorderSide(color: VideoPlatformTheme.borderSubtle),
        ),
      ),
      child: Row(
        children: [
          Container(
            width: 30,
            height: 30,
            decoration: BoxDecoration(
              color: _kWeChatGreen,
              borderRadius: BorderRadius.circular(8),
            ),
            child: const Icon(
              Icons.wechat_rounded,
              color: Colors.white,
              size: 19,
            ),
          ),
          const SizedBox(width: 10),
          Text(
            '微信客户端',
            style: TextStyle(
              fontSize: 15.5,
              fontWeight: FontWeight.w700,
              color: VideoPlatformTheme.textPrimary,
            ),
          ),
          const SizedBox(width: 8),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
            decoration: BoxDecoration(
              color: VideoPlatformTheme.bgCard,
              borderRadius: BorderRadius.circular(5),
              border: Border.all(color: VideoPlatformTheme.borderSubtle),
            ),
            child: Text(
              modeLabel,
              style: TextStyle(
                fontSize: 11,
                color: VideoPlatformTheme.textSecondary,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          const SizedBox(width: 8),
          Container(
            width: 7,
            height: 7,
            decoration: BoxDecoration(color: statusColor, shape: BoxShape.circle),
          ),
          const SizedBox(width: 5),
          Flexible(
            child: Text(
              st.authState.isLoggedIn
                  ? '${st.ownDisplayName} · 服务端在线'
                  : st.authState.displayLabel,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 12, color: statusColor),
            ),
          ),
          const Spacer(),
          if (st.authState.isLoggedIn) ...[
            IconButton(
              tooltip: '同步消息',
              onPressed: _service.syncing ? null : _service.syncNow,
              icon:
                  _service.syncing
                      ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                      : Icon(
                        Icons.sync_rounded,
                        size: 19,
                        color: VideoPlatformTheme.textSecondary,
                      ),
            ),
            IconButton(
              tooltip: '刷新联系人',
              onPressed: _service.syncing ? null : _service.initContacts,
              icon: Icon(
                Icons.contacts_outlined,
                size: 18,
                color: VideoPlatformTheme.textSecondary,
              ),
            ),
          ],
          IconButton(
            tooltip: '刷新服务端状态',
            onPressed: _service.busy ? null : _service.refreshAll,
            icon: Icon(
              Icons.refresh_rounded,
              size: 19,
              color: VideoPlatformTheme.textSecondary,
            ),
          ),
          IconButton(
            tooltip: _showSettingsPanel ? '返回聊天' : '服务端账号与设置',
            onPressed:
                () => setState(() => _showSettingsPanel = !_showSettingsPanel),
            icon: Icon(
              _showSettingsPanel
                  ? Icons.chat_bubble_outline_rounded
                  : Icons.tune_rounded,
              size: 19,
              color:
                  _showSettingsPanel
                      ? _kWeChatGreen
                      : VideoPlatformTheme.textSecondary,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildBanner({
    required String text,
    required Color color,
    required IconData icon,
  }) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
      color: color.withValues(alpha: 0.14),
      child: Row(
        children: [
          Icon(icon, size: 15, color: color),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              text,
              style: TextStyle(fontSize: 12.5, color: color),
            ),
          ),
          InkWell(
            onTap: _service.clearAlerts,
            child: Icon(Icons.close_rounded, size: 15, color: color),
          ),
        ],
      ),
    );
  }

  Widget _buildServerSetupAndLoginView({required bool showBackToChats}) {
    final info = _service.serverInfo;
    final st = _service.status;
    final qr = _service.qrPngBytes;

    return SingleChildScrollView(
      padding: const EdgeInsets.all(20),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 700),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (showBackToChats) ...[
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton.icon(
                    onPressed:
                        () => setState(() => _showSettingsPanel = false),
                    icon: const Icon(Icons.arrow_back_rounded, size: 17),
                    label: const Text('返回聊天列表'),
                  ),
                ),
                const SizedBox(height: 8),
              ],
              // Multi-account card (hosted on m3u8_server)
              Container(
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: VideoPlatformTheme.bgCard,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: VideoPlatformTheme.borderSubtle),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Container(
                          width: 38,
                          height: 38,
                          decoration: BoxDecoration(
                            color: _kWeChatGreen.withValues(alpha: 0.16),
                            borderRadius: BorderRadius.circular(10),
                          ),
                          child: const Icon(
                            Icons.dns_outlined,
                            color: _kWeChatGreen,
                            size: 20,
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                '服务端托管微信引擎（agent-wechat 协议）',
                                style: TextStyle(
                                  fontSize: 14.5,
                                  fontWeight: FontWeight.w700,
                                  color: VideoPlatformTheme.textPrimary,
                                ),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                '所有会话、凭据与心跳均运行在服务端 · ${info.protocolVersion}',
                                style: TextStyle(
                                  fontSize: 12,
                                  color: VideoPlatformTheme.textMuted,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                    if (_service.accounts.isNotEmpty) ...[
                      const SizedBox(height: 14),
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          ..._service.accounts.map((acc) {
                            final active = acc.id == _service.activeAccountId;
                            return ChoiceChip(
                              selected: active,
                              selectedColor: _kWeChatGreen.withValues(
                                alpha: 0.2,
                              ),
                              label: Text(
                                acc.displayName,
                                style: TextStyle(
                                  color:
                                      active
                                          ? _kWeChatGreen
                                          : VideoPlatformTheme.textPrimary,
                                  fontWeight:
                                      active
                                          ? FontWeight.w700
                                          : FontWeight.w500,
                                  fontSize: 12.5,
                                ),
                              ),
                              onSelected: (_) => _service.switchAccount(acc.id),
                            );
                          }),
                          ActionChip(
                            avatar: const Icon(Icons.add_rounded, size: 16),
                            label: const Text(
                              '新增账号',
                              style: TextStyle(fontSize: 12),
                            ),
                            onPressed: _promptCreateAccount,
                          ),
                        ],
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(height: 16),
              // Login Card
              Container(
                padding: const EdgeInsets.all(20),
                decoration: BoxDecoration(
                  color: VideoPlatformTheme.bgCard,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: VideoPlatformTheme.borderSubtle),
                ),
                child: Column(
                  children: [
                    if (!info.daemonAvailable && !info.hubEnabled) ...[
                      Icon(
                        Icons.cloud_off_rounded,
                        size: 40,
                        color: VideoPlatformTheme.warning,
                      ),
                      const SizedBox(height: 10),
                      Text(
                        '服务端尚未检测到 wechat-daemon 可执行程序',
                        style: TextStyle(
                          fontSize: 14.5,
                          fontWeight: FontWeight.w700,
                          color: VideoPlatformTheme.textPrimary,
                        ),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        '请在 m3u8_server 上编译部署 wechat-daemon（位于 native/wechat_bridge），'
                        '或在下方配置服务端代理的 agent-wechat Hub (wx serve) 地址。',
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontSize: 12.5,
                          color: VideoPlatformTheme.textSecondary,
                          height: 1.5,
                        ),
                      ),
                    ] else if (qr != null) ...[
                      Container(
                        padding: const EdgeInsets.all(14),
                        decoration: BoxDecoration(
                          color: Colors.white,
                          borderRadius: BorderRadius.circular(14),
                          boxShadow: [
                            BoxShadow(
                              color: Colors.black.withValues(alpha: 0.18),
                              blurRadius: 16,
                              offset: const Offset(0, 6),
                            ),
                          ],
                        ),
                        child: Image.memory(
                          qr,
                          width: 210,
                          height: 210,
                          gaplessPlayback: true,
                          fit: BoxFit.contain,
                        ),
                      ),
                      const SizedBox(height: 14),
                      Text(
                        st.authState.displayLabel,
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w700,
                          color: VideoPlatformTheme.textPrimary,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        '请打开手机微信扫描二维码并在手机上确认登录',
                        style: TextStyle(
                          fontSize: 12,
                          color: VideoPlatformTheme.textMuted,
                        ),
                      ),
                      const SizedBox(height: 14),
                      Wrap(
                        spacing: 10,
                        children: [
                          OutlinedButton.icon(
                            onPressed:
                                _service.busy ? null : _service.startQrLogin,
                            icon: const Icon(Icons.refresh_rounded, size: 17),
                            label: const Text('刷新二维码'),
                          ),
                          TextButton.icon(
                            onPressed: _service.cancelLogin,
                            icon: const Icon(Icons.close_rounded, size: 17),
                            label: const Text('取消登录'),
                          ),
                        ],
                      ),
                    ] else ...[
                      Icon(
                        Icons.qr_code_2_rounded,
                        size: 56,
                        color: _kWeChatGreen.withValues(alpha: 0.85),
                      ),
                      const SizedBox(height: 10),
                      Text(
                        st.hasSavedAccount
                            ? '检测到服务端已保存的微信会话'
                            : '扫码登录微信（服务端保持在线）',
                        style: TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w700,
                          color: VideoPlatformTheme.textPrimary,
                        ),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        '凭据仅保存在服务端 wechat-data/（权限 0600），客户端无需打包任何原生协议库。',
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontSize: 12,
                          color: VideoPlatformTheme.textMuted,
                        ),
                      ),
                      const SizedBox(height: 18),
                      Wrap(
                        spacing: 10,
                        runSpacing: 10,
                        alignment: WrapAlignment.center,
                        children: [
                          FilledButton.icon(
                            style: FilledButton.styleFrom(
                              backgroundColor: _kWeChatGreen,
                              foregroundColor: Colors.white,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 20,
                                vertical: 12,
                              ),
                            ),
                            onPressed:
                                _service.busy ? null : _service.startQrLogin,
                            icon:
                                _service.busy
                                    ? const SizedBox(
                                      width: 15,
                                      height: 15,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2,
                                        color: Colors.white,
                                      ),
                                    )
                                    : const Icon(
                                      Icons.qr_code_scanner_rounded,
                                      size: 18,
                                    ),
                            label: const Text('获取登录二维码'),
                          ),
                          if (st.hasSavedAccount) ...[
                            OutlinedButton.icon(
                              onPressed:
                                  _service.busy
                                      ? null
                                      : _service.resumeSavedAccount,
                              icon: const Icon(Icons.restore_rounded, size: 18),
                              label: const Text('恢复已保存会话'),
                            ),
                            OutlinedButton.icon(
                              onPressed:
                                  _service.busy
                                      ? null
                                      : _service.startSavedDeviceLogin,
                              icon: const Icon(
                                Icons.phonelink_lock_rounded,
                                size: 18,
                              ),
                              label: const Text('免扫码手机确认'),
                            ),
                          ],
                        ],
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(height: 16),
              // Optional server-side agent-wechat Hub config
              ExpansionTile(
                collapsedBackgroundColor: VideoPlatformTheme.bgCard,
                backgroundColor: VideoPlatformTheme.bgCard,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(14),
                  side: BorderSide(color: VideoPlatformTheme.borderSubtle),
                ),
                collapsedShape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(14),
                  side: BorderSide(color: VideoPlatformTheme.borderSubtle),
                ),
                title: Text(
                  '服务端代理配置：agent-wechat Hub (wx serve)',
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w600,
                    color: VideoPlatformTheme.textPrimary,
                  ),
                ),
                subtitle: Text(
                  info.hubEnabled
                      ? '已启用代理：${info.hubBaseUrl}'
                      : '可选：若已独立运行 wx serve，可让服务端转发请求',
                  style: TextStyle(
                    fontSize: 11.5,
                    color: VideoPlatformTheme.textMuted,
                  ),
                ),
                childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                children: [
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(
                      '启用服务端 Hub 代理模式',
                      style: TextStyle(
                        fontSize: 13,
                        color: VideoPlatformTheme.textPrimary,
                      ),
                    ),
                    value: _hubEnabledDraft,
                    activeTrackColor: _kWeChatGreen,
                    onChanged: (v) => setState(() => _hubEnabledDraft = v),
                  ),
                  TextField(
                    controller: _hubUrlCtrl,
                    style: TextStyle(
                      color: VideoPlatformTheme.textPrimary,
                      fontSize: 13,
                    ),
                    decoration: const InputDecoration(
                      labelText: 'Hub 地址',
                      hintText: 'http://127.0.0.1:18080',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: _hubTokenCtrl,
                    obscureText: true,
                    style: TextStyle(
                      color: VideoPlatformTheme.textPrimary,
                      fontSize: 13,
                    ),
                    decoration: InputDecoration(
                      labelText:
                          _service.hubHasToken
                              ? 'Bearer Token（留空保留已保存令牌）'
                              : 'Bearer Token（可选）',
                      border: const OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: _hubAccountCtrl,
                    style: TextStyle(
                      color: VideoPlatformTheme.textPrimary,
                      fontSize: 13,
                    ),
                    decoration: const InputDecoration(
                      labelText: 'Hub 账号 ID（可选）',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 12),
                  Align(
                    alignment: Alignment.centerRight,
                    child: FilledButton(
                      style: FilledButton.styleFrom(
                        backgroundColor: _kWeChatGreenDark,
                        foregroundColor: Colors.white,
                      ),
                      onPressed:
                          _service.busy
                              ? null
                              : () => _service.saveServerHubConfig(
                                enabled: _hubEnabledDraft,
                                baseUrl: _hubUrlCtrl.text,
                                token: _hubTokenCtrl.text,
                                accountId: _hubAccountCtrl.text,
                              ),
                      child: const Text('保存服务端配置'),
                    ),
                  ),
                ],
              ),
              if (st.authState.isLoggedIn) ...[
                const SizedBox(height: 16),
                _buildAccountActionsCard(),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildAccountActionsCard() {
    final st = _service.status;
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: VideoPlatformTheme.bgCard,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: VideoPlatformTheme.borderSubtle),
      ),
      child: Row(
        children: [
          _buildAvatar(title: st.ownDisplayName, isGroup: false, size: 42),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  st.ownDisplayName,
                  style: TextStyle(
                    fontSize: 14.5,
                    fontWeight: FontWeight.w700,
                    color: VideoPlatformTheme.textPrimary,
                  ),
                ),
                Text(
                  'ID: ${st.ownUsername.isNotEmpty ? st.ownUsername : '-'} · 会话 ${st.chatCount} · 联系人 ${st.contactCount}',
                  style: TextStyle(
                    fontSize: 11.5,
                    color: VideoPlatformTheme.textMuted,
                  ),
                ),
              ],
            ),
          ),
          OutlinedButton.icon(
            style: OutlinedButton.styleFrom(
              foregroundColor: VideoPlatformTheme.danger,
            ),
            onPressed: _service.busy ? null : _service.logout,
            icon: const Icon(Icons.logout_rounded, size: 16),
            label: const Text('退出登录'),
          ),
          const SizedBox(width: 8),
          TextButton(
            onPressed: _service.busy ? null : _service.forgetLocalAccount,
            child: Text(
              '清除缓存',
              style: TextStyle(
                color: VideoPlatformTheme.textMuted,
                fontSize: 12,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildWideChatLayout() {
    return Row(
      children: [
        SizedBox(width: 290, child: _buildSidebarPane()),
        VerticalDivider(width: 1, color: VideoPlatformTheme.borderSubtle),
        Expanded(child: _buildConversationPane(showBackButton: false)),
      ],
    );
  }

  Widget _buildNarrowChatLayout() {
    if (_service.selectedChatId != null) {
      return _buildConversationPane(showBackButton: true);
    }
    return _buildSidebarPane();
  }

  Widget _buildSidebarPane() {
    final query = _searchCtrl.text.trim().toLowerCase();
    final chats =
        _service.chats.where((c) {
          if (query.isEmpty) return true;
          return c.title.toLowerCase().contains(query) ||
              c.id.toLowerCase().contains(query) ||
              c.lastMessagePreview.toLowerCase().contains(query);
        }).toList();
    final contacts =
        _service.contacts.where((c) {
          if (query.isEmpty) return true;
          return c.displayName.toLowerCase().contains(query) ||
              c.username.toLowerCase().contains(query) ||
              c.alias.toLowerCase().contains(query);
        }).toList();

    return Material(
      color: VideoPlatformTheme.bgElevated,
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 10, 10, 6),
            child: TextField(
              controller: _searchCtrl,
              onChanged: (_) => setState(() {}),
              style: TextStyle(
                color: VideoPlatformTheme.textPrimary,
                fontSize: 13,
              ),
              decoration: InputDecoration(
                hintText: _leftTabIndex == 0 ? '搜索会话或消息' : '搜索联系人或群聊',
                hintStyle: TextStyle(
                  color: VideoPlatformTheme.textMuted,
                  fontSize: 12.5,
                ),
                prefixIcon: Icon(
                  Icons.search_rounded,
                  size: 17,
                  color: VideoPlatformTheme.textMuted,
                ),
                suffixIcon:
                    query.isNotEmpty
                        ? IconButton(
                          icon: const Icon(Icons.close_rounded, size: 15),
                          onPressed: () {
                            _searchCtrl.clear();
                            setState(() {});
                          },
                        )
                        : null,
                filled: true,
                fillColor: VideoPlatformTheme.bgInput,
                contentPadding: const EdgeInsets.symmetric(vertical: 8),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(8),
                  borderSide: BorderSide.none,
                ),
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
            child: Row(
              children: [
                Expanded(
                  child: _buildPaneTab(
                    label: '会话 (${_service.chats.length})',
                    active: _leftTabIndex == 0,
                    onTap: () => setState(() => _leftTabIndex = 0),
                  ),
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: _buildPaneTab(
                    label: '联系人 (${_service.contacts.length})',
                    active: _leftTabIndex == 1,
                    onTap: () => setState(() => _leftTabIndex = 1),
                  ),
                ),
              ],
            ),
          ),
          Divider(height: 1, color: VideoPlatformTheme.borderSubtle),
          Expanded(
            child:
                _leftTabIndex == 0
                    ? _buildChatList(chats)
                    : _buildContactList(contacts),
          ),
        ],
      ),
    );
  }

  Widget _buildPaneTab({
    required String label,
    required bool active,
    required VoidCallback onTap,
  }) {
    return InkWell(
      borderRadius: BorderRadius.circular(7),
      onTap: onTap,
      child: Container(
        height: 30,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color:
              active
                  ? _kWeChatGreen.withValues(alpha: 0.16)
                  : Colors.transparent,
          borderRadius: BorderRadius.circular(7),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 12,
            fontWeight: active ? FontWeight.w700 : FontWeight.w500,
            color:
                active ? _kWeChatGreen : VideoPlatformTheme.textSecondary,
          ),
        ),
      ),
    );
  }

  Widget _buildChatList(List<WeChatChat> chats) {
    if (chats.isEmpty) {
      return Center(
        child: Text(
          '暂无会话，点击右上角同步拉取消息',
          style: TextStyle(fontSize: 12.5, color: VideoPlatformTheme.textMuted),
        ),
      );
    }
    return ListView.builder(
      itemCount: chats.length,
      itemBuilder: (_, idx) {
        final chat = chats[idx];
        final selected = _service.selectedChatId == chat.id;
        final contact = _service.contactFor(chat.id);
        return Material(
          color:
              selected
                  ? _kWeChatGreen.withValues(alpha: 0.14)
                  : chat.isPinned
                  ? VideoPlatformTheme.bgCard.withValues(alpha: 0.5)
                  : Colors.transparent,
          child: InkWell(
            onTap: () => _service.selectChat(chat.id),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              child: Row(
              children: [
                Stack(
                  clipBehavior: Clip.none,
                  children: [
                    _buildAvatar(
                      title: chat.title,
                      isGroup: chat.isGroup,
                      isFileHelper: chat.id == 'filehelper',
                      avatarBytes: contact?.avatarBytes,
                      size: 40,
                    ),
                    if (chat.unreadCount > 0)
                      Positioned(
                        right: -4,
                        top: -4,
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 5,
                            vertical: 1,
                          ),
                          decoration: BoxDecoration(
                            color: const Color(0xFFFA5151),
                            borderRadius: BorderRadius.circular(10),
                          ),
                          child: Text(
                            chat.unreadCount > 99
                                ? '99+'
                                : '${chat.unreadCount}',
                            style: const TextStyle(
                              fontSize: 10,
                              color: Colors.white,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          if (chat.isPinned)
                            Padding(
                              padding: const EdgeInsets.only(right: 4),
                              child: Icon(
                                Icons.push_pin_rounded,
                                size: 12,
                                color: _kWeChatGreen.withValues(alpha: 0.8),
                              ),
                            ),
                          Expanded(
                            child: Text(
                              chat.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 13.5,
                                fontWeight: FontWeight.w600,
                                color: VideoPlatformTheme.textPrimary,
                              ),
                            ),
                          ),
                          if (chat.lastMessageAt > 0)
                            Text(
                              _formatShortTime(chat.lastMessageAt),
                              style: TextStyle(
                                fontSize: 11,
                                color: VideoPlatformTheme.textMuted,
                              ),
                            ),
                        ],
                      ),
                      const SizedBox(height: 3),
                      Text(
                        chat.lastMessagePreview.isEmpty
                            ? (chat.isGroup ? '群聊' : '点击开始聊天')
                            : chat.lastMessagePreview,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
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
      },
    );
  }

  Widget _buildContactList(List<WeChatContact> contacts) {
    if (contacts.isEmpty) {
      return Center(
        child: TextButton.icon(
          onPressed: _service.initContacts,
          icon: const Icon(Icons.refresh_rounded, size: 17),
          label: const Text('拉取微信联系人'),
        ),
      );
    }
    return ListView.builder(
      itemCount: contacts.length,
      itemBuilder: (_, idx) {
        final c = contacts[idx];
        return ListTile(
          dense: true,
          leading: _buildAvatar(
            title: c.displayName,
            isGroup: c.isGroup,
            isFileHelper: c.username == 'filehelper',
            avatarBytes: c.avatarBytes,
            size: 36,
          ),
          title: Text(
            c.displayName,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: VideoPlatformTheme.textPrimary,
              fontSize: 13.5,
              fontWeight: FontWeight.w500,
            ),
          ),
          subtitle: Text(
            c.isGroup ? '群聊' : (c.alias.isNotEmpty ? c.alias : c.username),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: VideoPlatformTheme.textMuted,
              fontSize: 11,
            ),
          ),
          onTap: () {
            _service.openChatWithContact(c);
            setState(() => _leftTabIndex = 0);
          },
        );
      },
    );
  }

  Widget _buildConversationPane({required bool showBackButton}) {
    final chatId = _service.selectedChatId;
    if (chatId == null) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.wechat_rounded,
              size: 56,
              color: _kWeChatGreen.withValues(alpha: 0.35),
            ),
            const SizedBox(height: 10),
            Text(
              '选择一个会话开始聊天',
              style: TextStyle(
                fontSize: 14,
                color: VideoPlatformTheme.textMuted,
              ),
            ),
          ],
        ),
      );
    }

    final chat =
        _service.chats.where((c) => c.id == chatId).firstOrNull ??
        WeChatChat(
          id: chatId,
          title: _service.displayNameFor(chatId),
          isGroup: chatId.endsWith('@chatroom'),
        );
    final msgs = _service.messagesFor(chatId);

    return Column(
      children: [
        Container(
          height: 48,
          padding: const EdgeInsets.symmetric(horizontal: 12),
          decoration: BoxDecoration(
            color: VideoPlatformTheme.bgElevated,
            border: Border(
              bottom: BorderSide(color: VideoPlatformTheme.borderSubtle),
            ),
          ),
          child: Row(
            children: [
              if (showBackButton)
                IconButton(
                  icon: const Icon(Icons.arrow_back_ios_new_rounded, size: 17),
                  onPressed: () => _service.selectChat(null),
                ),
              Expanded(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      chat.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 14.5,
                        fontWeight: FontWeight.w700,
                        color: VideoPlatformTheme.textPrimary,
                      ),
                    ),
                    Text(
                      chat.isGroup ? '群聊 · ${chat.id}' : chat.id,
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
              if (chat.isGroup)
                IconButton(
                  tooltip: '查看群成员',
                  onPressed:
                      _loadingRoomRoster
                          ? null
                          : () => _openRoomRosterDialog(chat),
                  icon:
                      _loadingRoomRoster
                          ? const SizedBox(
                            width: 15,
                            height: 15,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                          : Icon(
                            Icons.group_outlined,
                            size: 19,
                            color: VideoPlatformTheme.textSecondary,
                          ),
                ),
            ],
          ),
        ),
        Expanded(
          child:
              msgs.isEmpty
                  ? Center(
                    child: Text(
                      '暂无消息记录',
                      style: TextStyle(
                        color: VideoPlatformTheme.textMuted,
                        fontSize: 13,
                      ),
                    ),
                  )
                  : ListView.builder(
                    controller: _msgScrollCtrl,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 12,
                    ),
                    itemCount: msgs.length,
                    itemBuilder: (_, idx) {
                      final msg = msgs[idx];
                      final showTime =
                          idx == 0 ||
                          (msg.createdAt - msgs[idx - 1].createdAt).abs() > 300;
                      return Column(
                        children: [
                          if (showTime && msg.createdAt > 0)
                            Padding(
                              padding: const EdgeInsets.symmetric(vertical: 8),
                              child: Text(
                                _formatFullTime(msg.createdAt),
                                style: TextStyle(
                                  fontSize: 11,
                                  color: VideoPlatformTheme.textMuted,
                                ),
                              ),
                            ),
                          _buildMessageItem(msg, isGroup: chat.isGroup),
                        ],
                      );
                    },
                  ),
        ),
        _buildComposer(),
      ],
    );
  }

  Widget _buildMessageItem(WeChatMessage msg, {required bool isGroup}) {
    if (msg.kind == 'system' || msg.recalled) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Center(
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
            decoration: BoxDecoration(
              color: VideoPlatformTheme.bgCard,
              borderRadius: BorderRadius.circular(10),
            ),
            child: Text(
              msg.text,
              style: TextStyle(
                fontSize: 11.5,
                color: VideoPlatformTheme.textMuted,
              ),
            ),
          ),
        ),
      );
    }

    final senderName =
        msg.outgoing
            ? _service.status.ownDisplayName
            : _service.displayNameFor(msg.senderId ?? msg.from);
    final bubbleColor =
        msg.outgoing ? _kWeChatGreen : VideoPlatformTheme.bgCard;
    final textColor =
        msg.outgoing ? Colors.white : VideoPlatformTheme.textPrimary;

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Row(
        mainAxisAlignment:
            msg.outgoing ? MainAxisAlignment.end : MainAxisAlignment.start,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (!msg.outgoing) ...[
            _buildAvatar(title: senderName, isGroup: false, size: 32),
            const SizedBox(width: 8),
          ],
          Flexible(
            child: Column(
              crossAxisAlignment:
                  msg.outgoing
                      ? CrossAxisAlignment.end
                      : CrossAxisAlignment.start,
              children: [
                if (isGroup && !msg.outgoing)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 3, left: 2),
                    child: Text(
                      senderName,
                      style: TextStyle(
                        fontSize: 11,
                        color: VideoPlatformTheme.textMuted,
                      ),
                    ),
                  ),
                GestureDetector(
                  onLongPress: () => _showMessageActions(msg),
                  onSecondaryTap: () => _showMessageActions(msg),
                  child: Container(
                    constraints: const BoxConstraints(maxWidth: 460),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 9,
                    ),
                    decoration: BoxDecoration(
                      color: bubbleColor,
                      borderRadius: BorderRadius.only(
                        topLeft: const Radius.circular(12),
                        topRight: const Radius.circular(12),
                        bottomLeft: Radius.circular(msg.outgoing ? 12 : 3),
                        bottomRight: Radius.circular(msg.outgoing ? 3 : 12),
                      ),
                      border:
                          msg.outgoing
                              ? null
                              : Border.all(
                                color: VideoPlatformTheme.borderSubtle,
                              ),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (msg.quoteText != null &&
                            msg.quoteText!.isNotEmpty) ...[
                          Container(
                            margin: const EdgeInsets.only(bottom: 6),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 4,
                            ),
                            decoration: BoxDecoration(
                              color:
                                  msg.outgoing
                                      ? Colors.black.withValues(alpha: 0.14)
                                      : VideoPlatformTheme.bgElevated,
                              borderRadius: BorderRadius.circular(5),
                            ),
                            child: Text(
                              '${msg.quoteSender != null ? '${msg.quoteSender}: ' : ''}${msg.quoteText}',
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 11.5,
                                color: textColor.withValues(alpha: 0.82),
                              ),
                            ),
                          ),
                        ],
                        SelectableText(
                          msg.text,
                          style: TextStyle(
                            fontSize: 13.5,
                            height: 1.4,
                            color: textColor,
                          ),
                        ),
                        if (msg.url != null &&
                            msg.url!.startsWith('http')) ...[
                          const SizedBox(height: 5),
                          InkWell(
                            onTap: () => launchUrl(Uri.parse(msg.url!)),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  Icons.open_in_new_rounded,
                                  size: 13,
                                  color: textColor.withValues(alpha: 0.85),
                                ),
                                const SizedBox(width: 4),
                                Flexible(
                                  child: Text(
                                    '打开链接',
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      decoration: TextDecoration.underline,
                                      color: textColor.withValues(alpha: 0.9),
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
                ),
              ],
            ),
          ),
          if (msg.outgoing) ...[
            const SizedBox(width: 8),
            _buildAvatar(
              title: _service.status.ownDisplayName,
              isGroup: false,
              size: 32,
            ),
          ],
        ],
      ),
    );
  }

  Future<void> _showMessageActions(WeChatMessage msg) async {
    final action = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: VideoPlatformTheme.bgElevated,
      builder: (ctx) => SafeArea(
        child: Wrap(
          children: [
            ListTile(
              leading: const Icon(Icons.copy_rounded),
              title: const Text('复制文本'),
              onTap: () => Navigator.of(ctx).pop('copy'),
            ),
            if (msg.outgoing &&
                msg.serverId != null &&
                msg.serverId!.isNotEmpty)
              ListTile(
                leading: Icon(
                  Icons.undo_rounded,
                  color: VideoPlatformTheme.danger,
                ),
                title: Text(
                  '撤回消息',
                  style: TextStyle(color: VideoPlatformTheme.danger),
                ),
                onTap: () => Navigator.of(ctx).pop('recall'),
              ),
          ],
        ),
      ),
    );
    if (action == 'copy') {
      await Clipboard.setData(ClipboardData(text: msg.text));
    } else if (action == 'recall') {
      await _service.recallMessage(msg);
    }
  }

  Widget _buildComposer() {
    return Container(
      padding: const EdgeInsets.fromLTRB(10, 8, 10, 10),
      decoration: BoxDecoration(
        color: VideoPlatformTheme.bgElevated,
        border: Border(
          top: BorderSide(color: VideoPlatformTheme.borderSubtle),
        ),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          PopupMenuButton<String>(
            tooltip: '表情',
            color: VideoPlatformTheme.bgCard,
            icon: Icon(
              Icons.sentiment_satisfied_alt_rounded,
              color: VideoPlatformTheme.textSecondary,
              size: 21,
            ),
            onSelected: (emoji) {
              _composerCtrl.text = '${_composerCtrl.text}$emoji';
              _composerCtrl.selection = TextSelection.fromPosition(
                TextPosition(offset: _composerCtrl.text.length),
              );
            },
            itemBuilder: (_) => [
              PopupMenuItem<String>(
                enabled: false,
                padding: const EdgeInsets.all(8),
                child: SizedBox(
                  width: 240,
                  child: Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children:
                        _kQuickWeChatEmojis
                            .map(
                              (e) => InkWell(
                                borderRadius: BorderRadius.circular(6),
                                onTap: () => Navigator.of(context).pop(e),
                                child: Padding(
                                  padding: const EdgeInsets.all(4),
                                  child: Text(
                                    e,
                                    style: const TextStyle(fontSize: 20),
                                  ),
                                ),
                              ),
                            )
                            .toList(),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(width: 4),
          Expanded(
            child: Focus(
              onKeyEvent: (_, event) {
                if (event is KeyDownEvent &&
                    event.logicalKey == LogicalKeyboardKey.enter &&
                    !HardwareKeyboard.instance.isShiftPressed) {
                  unawaited(_handleSend());
                  return KeyEventResult.handled;
                }
                return KeyEventResult.ignored;
              },
              child: TextField(
                controller: _composerCtrl,
                minLines: 1,
                maxLines: 4,
                style: TextStyle(
                  color: VideoPlatformTheme.textPrimary,
                  fontSize: 13.5,
                ),
                decoration: InputDecoration(
                  hintText: '输入消息，Enter 发送（Shift+Enter 换行）',
                  hintStyle: TextStyle(
                    color: VideoPlatformTheme.textMuted,
                    fontSize: 12.5,
                  ),
                  filled: true,
                  fillColor: VideoPlatformTheme.bgInput,
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 9,
                  ),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(10),
                    borderSide: BorderSide.none,
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(width: 8),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: _kWeChatGreen,
              foregroundColor: Colors.white,
              padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(10),
              ),
            ),
            onPressed: _sending ? null : _handleSend,
            child:
                _sending
                    ? const SizedBox(
                      width: 15,
                      height: 15,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: Colors.white,
                      ),
                    )
                    : const Text(
                      '发送',
                      style: TextStyle(fontWeight: FontWeight.w700),
                    ),
          ),
        ],
      ),
    );
  }

  Widget _buildAvatar({
    required String title,
    required bool isGroup,
    bool isFileHelper = false,
    Uint8List? avatarBytes,
    required double size,
  }) {
    if (avatarBytes != null && avatarBytes.isNotEmpty) {
      return ClipRRect(
        borderRadius: BorderRadius.circular(size * 0.22),
        child: Image.memory(
          avatarBytes,
          width: size,
          height: size,
          fit: BoxFit.cover,
        ),
      );
    }
    if (isFileHelper) {
      return Container(
        width: size,
        height: size,
        decoration: BoxDecoration(
          color: _kWeChatGreen,
          borderRadius: BorderRadius.circular(size * 0.22),
        ),
        child: Icon(
          Icons.folder_copy_rounded,
          color: Colors.white,
          size: size * 0.55,
        ),
      );
    }
    final char =
        title.trim().isEmpty ? '微' : title.trim().characters.first.toUpperCase();
    final palette = [
      const Color(0xFF07C160),
      const Color(0xFF10AEFF),
      const Color(0xFFFA9D3B),
      const Color(0xFF6467F0),
      const Color(0xFF2BAE85),
    ];
    final color = palette[title.hashCode.abs() % palette.length];
    return Container(
      width: size,
      height: size,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: isGroup ? const Color(0xFF2BAE85) : color,
        borderRadius: BorderRadius.circular(size * 0.22),
      ),
      child:
          isGroup
              ? Icon(Icons.group_rounded, color: Colors.white, size: size * 0.54)
              : Text(
                char,
                style: TextStyle(
                  color: Colors.white,
                  fontSize: size * 0.42,
                  fontWeight: FontWeight.w700,
                ),
              ),
    );
  }

  String _formatShortTime(int unixSec) {
    if (unixSec <= 0) return '';
    final dt = DateTime.fromMillisecondsSinceEpoch(unixSec * 1000);
    final now = DateTime.now();
    if (dt.year == now.year && dt.month == now.month && dt.day == now.day) {
      return '${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')}';
    }
    return '${dt.month}/${dt.day}';
  }

  String _formatFullTime(int unixSec) {
    if (unixSec <= 0) return '';
    final dt = DateTime.fromMillisecondsSinceEpoch(unixSec * 1000);
    final mm = dt.month.toString().padLeft(2, '0');
    final dd = dt.day.toString().padLeft(2, '0');
    final hh = dt.hour.toString().padLeft(2, '0');
    final mi = dt.minute.toString().padLeft(2, '0');
    return '${dt.year}-$mm-$dd $hh:$mi';
  }
}
