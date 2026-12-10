import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/models.dart';

enum OpenMusicSourceProtocol {
  gdStudio('gdstudio', 'GD / Meting 聚合'),
  metingChart('meting_chart', 'Meting 开放榜单'),
  radioBrowser('radio_browser', 'Radio Browser 开源电台'),
  somaFm('somafm', 'SomaFM 无广告电台'),
  internetArchive('internet_archive', 'Archive.org 开源无损馆'),
  hearThis('hearthis', 'HearThis 独立音乐社区'),
  customMeting('custom_meting', '自建 Meting-API'),
  openSubsonic('opensubsonic', 'Navidrome / OpenSubsonic'),
  customPlaylistUrl('custom_m3u', '开源 M3U / JSON 歌单');

  final String id;
  final String label;
  const OpenMusicSourceProtocol(this.id, this.label);

  static OpenMusicSourceProtocol fromId(String? raw) {
    for (final p in OpenMusicSourceProtocol.values) {
      if (p.id == raw) return p;
    }
    return OpenMusicSourceProtocol.customMeting;
  }
}

class OpenMusicCategory {
  final String id;
  final String label;
  const OpenMusicCategory(this.id, this.label);
}

class OpenMusicSourceConfig {
  final String id; // Always starts with `online_`
  final String name;
  final String subtitle;
  final String badge;
  final OpenMusicSourceProtocol protocol;
  final String baseUrl;
  final String serverParam; // e.g. 'joox', 'netease', 'tencent'
  final String username;
  final String password;
  final bool isBuiltIn;
  final bool supportsSearch;
  final bool isLiveRadio;
  final List<OpenMusicCategory> categories;

  const OpenMusicSourceConfig({
    required this.id,
    required this.name,
    required this.subtitle,
    required this.badge,
    required this.protocol,
    this.baseUrl = '',
    this.serverParam = '',
    this.username = '',
    this.password = '',
    this.isBuiltIn = true,
    this.supportsSearch = true,
    this.isLiveRadio = false,
    this.categories = const [],
  });

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'subtitle': subtitle,
    'badge': badge,
    'protocol': protocol.id,
    'base_url': baseUrl,
    'server_param': serverParam,
    'username': username,
    'password': password,
  };

  factory OpenMusicSourceConfig.fromJson(Map<String, dynamic> json) {
    final proto = OpenMusicSourceProtocol.fromId(json['protocol']?.toString());
    final rawId = (json['id'] ?? '').toString().trim();
    final safeId = rawId.startsWith('online_') ? rawId : 'online_$rawId';
    return OpenMusicSourceConfig(
      id: safeId,
      name: (json['name'] ?? proto.label).toString(),
      subtitle: (json['subtitle'] ?? proto.label).toString(),
      badge: (json['badge'] ?? '自定义').toString(),
      protocol: proto,
      baseUrl: (json['base_url'] ?? '').toString().trim(),
      serverParam: (json['server_param'] ?? 'netease').toString().trim(),
      username: (json['username'] ?? '').toString().trim(),
      password: (json['password'] ?? '').toString(),
      isBuiltIn: false,
      supportsSearch: proto != OpenMusicSourceProtocol.customPlaylistUrl,
      categories: switch (proto) {
        OpenMusicSourceProtocol.openSubsonic => const [
          OpenMusicCategory('random', '🎲 随机推荐'),
          OpenMusicCategory('newest', '✨ 最新入库'),
          OpenMusicCategory('frequent', '🔥 常听热门'),
        ],
        OpenMusicSourceProtocol.customMeting => const [
          OpenMusicCategory('周杰伦', '周杰伦'),
          OpenMusicCategory('陈奕迅', '陈奕迅'),
          OpenMusicCategory('热门华语', '热门华语'),
          OpenMusicCategory('纯音乐', '纯音乐'),
        ],
        _ => const [OpenMusicCategory('all', '全部曲目')],
      },
    );
  }
}

/// Manages built-in & custom open-source online music streaming providers:
/// - JOOX Lossless FLAC + Official HK/Asia Charts & Direct 2000kbps FLAC Hybrid Engine
/// - NetEase / Meting Multi-Mirror Aggregator with Pagination & Dynamic Discovery
/// - Meting Public Music Charts (12+ Full Charts with Multi-Page & Cross-Chart Expansion)
/// - Radio Browser Open Global Radio Directory (40,000+ stations with Offset & Sort Rotation)
/// - SomaFM Listener-Supported Commercial-Free Radio Channels
/// - Internet Archive (Archive.org) Open Lossless Audio Library (35,000+ FLAC / MP3 items)
/// - HearThis.at Open Independent Electronic / Chill / Lo-Fi Streaming API (Multi-Page Parallel Fetch)
/// - User-extensible Custom Meting-API, OpenSubsonic (Navidrome / Gonic), and M3U / JSON Playlists
class OpenMusicSourcesService extends ChangeNotifier {
  OpenMusicSourcesService._();
  static final OpenMusicSourcesService instance = OpenMusicSourcesService._();

  static const String _prefCustomSourcesKey =
      'm3u8_custom_open_music_sources_v1';

  static const String defaultUserAgent =
      'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36';

  static const List<OpenMusicSourceConfig> builtInSources = [
    OpenMusicSourceConfig(
      id: 'online_gd_joox',
      name: 'JOOX 无损音源',
      subtitle: '支持 2000k FLAC 无损直连 · JOOX 港台热榜 · 同步歌词 · 高清封面',
      badge: 'FLAC 无损',
      protocol: OpenMusicSourceProtocol.gdStudio,
      baseUrl: 'https://music-api.gdstudio.xyz/api.php',
      serverParam: 'joox',
      categories: [
        OpenMusicCategory('周杰伦', '周杰伦'),
        OpenMusicCategory('joox_top_1', '🇭🇰 粤语热播榜'),
        OpenMusicCategory('joox_top_3', '🔥 华语热播榜'),
        OpenMusicCategory('陈奕迅', '陈奕迅'),
        OpenMusicCategory('林俊杰', '林俊杰'),
        OpenMusicCategory('邓紫棋', '邓紫棋'),
        OpenMusicCategory('王菲', '王菲'),
        OpenMusicCategory('张学友', '张学友'),
        OpenMusicCategory('Beyond', 'Beyond'),
        OpenMusicCategory('孙燕姿', '孙燕姿'),
        OpenMusicCategory('王力宏', '王力宏'),
        OpenMusicCategory('陶喆', '陶喆'),
        OpenMusicCategory('粤语金曲', '粤语金曲'),
        OpenMusicCategory('华语无损经典', '华语经典'),
        OpenMusicCategory('joox_top_4', '🌍 欧美热播榜'),
        OpenMusicCategory('joox_top_5', '🇯🇵 日韩热播榜'),
      ],
    ),
    OpenMusicSourceConfig(
      id: 'online_gd_netease',
      name: '网易云开放聚合',
      subtitle: '多镜像直连容灾 · 支持无限分页与随机换批 · 全曲库检索',
      badge: 'Meting 聚合',
      protocol: OpenMusicSourceProtocol.gdStudio,
      baseUrl: 'https://music-api.gdstudio.xyz/api.php',
      serverParam: 'netease',
      categories: [
        OpenMusicCategory('华语流行', '华语流行'),
        OpenMusicCategory('经典老歌', '经典老歌'),
        OpenMusicCategory('粤语经典', '粤语经典'),
        OpenMusicCategory('热门飙升', '热门飙升'),
        OpenMusicCategory('民谣吉他', '民谣吉他'),
        OpenMusicCategory('古风国风', '古风国风'),
        OpenMusicCategory('纯音乐钢琴', '纯音乐'),
        OpenMusicCategory('影视原声 OST', '影视原声'),
        OpenMusicCategory('摇滚经典', '摇滚经典'),
        OpenMusicCategory('欧美经典', '欧美金曲'),
        OpenMusicCategory('日韩流行', '日韩流行'),
        OpenMusicCategory('爵士蓝调', '爵士蓝调'),
      ],
    ),
    OpenMusicSourceConfig(
      id: 'online_meting_charts',
      name: '开放音乐热歌榜',
      subtitle: '免输入即点即播 · 12 大全量实时榜单 · 支持跨榜加载更多',
      badge: '实时榜单',
      protocol: OpenMusicSourceProtocol.metingChart,
      baseUrl: 'https://api.injahow.cn/meting/',
      serverParam: 'netease',
      supportsSearch: true,
      categories: [
        OpenMusicCategory('3778678', '🔥 热歌榜'),
        OpenMusicCategory('19723756', '🚀 飙升榜'),
        OpenMusicCategory('3779629', '✨ 新歌榜'),
        OpenMusicCategory('2884035', '🎸 原创榜'),
        OpenMusicCategory('2250011882', '🎵 抖音热歌'),
        OpenMusicCategory('1978921795', '🎧 电音榜'),
        OpenMusicCategory('71384707', '🎻 古典榜'),
        OpenMusicCategory('2809513713', '🌍 欧美热歌'),
        OpenMusicCategory('60198', '🇺🇸 Billboard'),
        OpenMusicCategory('71385702', '🌸 ACG动漫'),
        OpenMusicCategory('745956260', '🇰🇷 韩语榜'),
        OpenMusicCategory('60131', '🇯🇵 Oricon榜'),
      ],
    ),
    OpenMusicSourceConfig(
      id: 'online_radiobrowser',
      name: 'Radio Browser 全球开源电台',
      subtitle: '社区开源 40,000+ 音乐台 · 支持分页翻页与随机探索全球电台',
      badge: '开源电台',
      protocol: OpenMusicSourceProtocol.radioBrowser,
      baseUrl: 'https://de1.api.radio-browser.info',
      isLiveRadio: true,
      categories: [
        OpenMusicCategory('flac', '🏆 无损 FLAC 台'),
        OpenMusicCategory('chinese', '🇨🇳 华语电台'),
        OpenMusicCategory('cantonese', '🇭🇰 粤语港台'),
        OpenMusicCategory('jazz', '🎷 爵士 Jazz'),
        OpenMusicCategory('classical', '🎹 古典交响'),
        OpenMusicCategory('lofi', '☕ Lo-Fi 轻音'),
        OpenMusicCategory('chillout', '🌙 Chillout'),
        OpenMusicCategory('pop', '🎤 流行热歌'),
        OpenMusicCategory('rock', '🎸 经典摇滚'),
        OpenMusicCategory('80s', '📻 复古 80s/90s'),
      ],
    ),
    OpenMusicSourceConfig(
      id: 'online_somafm',
      name: 'SomaFM 独立无广告音乐台',
      subtitle: '旧金山公益无广告 Hi-Fi 电台 · 全频道 MP3 / AAC 高码率直连',
      badge: '无广告电台',
      protocol: OpenMusicSourceProtocol.somaFm,
      baseUrl: 'https://somafm.com/channels.json',
      isLiveRadio: true,
      categories: [
        OpenMusicCategory('all', '✨ 全部频道'),
        OpenMusicCategory('ambient', '🌌 环境冥想'),
        OpenMusicCategory('electronica', '🎛️ 电子律动'),
        OpenMusicCategory('jazz', '🎷 爵士 Lounge'),
        OpenMusicCategory('indie', '🎸 独立摇滚'),
        OpenMusicCategory('chill', '☕ Chill 慢调'),
      ],
    ),
    OpenMusicSourceConfig(
      id: 'online_archive',
      name: 'Archive.org 开源无损馆',
      subtitle: '互联网档案馆 35,000+ 公共无损 FLAC / MP3 · 支持无限翻页与换批',
      badge: '开源馆藏',
      protocol: OpenMusicSourceProtocol.internetArchive,
      baseUrl: 'https://archive.org',
      categories: [
        OpenMusicCategory('piano', '🎹 钢琴独奏'),
        OpenMusicCategory('classical', '🎻 古典交响'),
        OpenMusicCategory('jazz', '🎷 爵士现场'),
        OpenMusicCategory('acoustic guitar', '🎸 原声吉他'),
        OpenMusicCategory('ambient', '🌿 环境纯音'),
        OpenMusicCategory('violin OR cello', '🎼 提琴室内乐'),
        OpenMusicCategory('folk', '🪕 世界民谣'),
        OpenMusicCategory('symphony orchestra', '🎺 管弦乐团'),
      ],
    ),
    OpenMusicSourceConfig(
      id: 'online_hearthis',
      name: 'HearThis 独立电音社区',
      subtitle: '全球独立音乐人与 DJ 直连流媒体 · 双页并发获取更多新曲',
      badge: '独立社区',
      protocol: OpenMusicSourceProtocol.hearThis,
      baseUrl: 'https://api-v2.hearthis.at',
      categories: [
        OpenMusicCategory('popular', '🔥 热门精选'),
        OpenMusicCategory('new', '✨ 最新上传'),
        OpenMusicCategory('chillout', '☕ Chillout'),
        OpenMusicCategory('ambient', '🌌 Ambient'),
        OpenMusicCategory('lofi', '🎧 Lo-Fi'),
        OpenMusicCategory('house', '🎛️ House'),
        OpenMusicCategory('techno', '⚡ Techno'),
        OpenMusicCategory('jazz', '🎷 Jazz'),
        OpenMusicCategory('acoustic', '🎸 Acoustic'),
      ],
    ),
  ];

  /// Genre expansion pools so category browsing & "换一批" (`randomize`) discover
  /// hundreds of varied tracks instead of repeating the same static top 20!
  static const Map<String, List<String>> _genreQueryPools = {
    '粤语金曲': [
      '粤语经典金曲',
      '张学友 陈奕迅 粤语',
      'Beyond 张国荣 谭咏麟',
      '王菲 陈慧娴 杨千嬅',
      '李克勤 古巨基 张敬轩',
      '容祖儿 卫兰 谢安琪',
      '香港 TVB 经典金曲',
    ],
    '华语无损经典': [
      '华语经典老歌',
      '周杰伦 林俊杰 陈奕迅',
      '王菲 孙燕姿 梁静茹',
      '李宗盛 罗大佑 周华健',
      '伍佰 张震岳 许巍',
      '陶喆 王力宏 方大同',
      '蔡琴 邓丽君 费玉清',
    ],
    '华语流行': [
      '华语流行热歌',
      '华语金曲精选',
      '国语热门单曲',
      '林俊杰 邓紫棋 薛之谦',
      '周深 毛不易 李荣浩',
      '孙燕姿 蔡依林 张韶涵',
    ],
    '经典老歌': [
      '华语怀旧经典老歌',
      '90年代经典金曲',
      '80年代怀旧金曲',
      '周华健 张信哲 张宇',
      '邓丽君 蔡琴 齐秦',
      '王杰 姜育恒 赵传',
    ],
    '粤语经典': [
      '粤语怀旧金曲',
      '香港8090粤语经典',
      '张国荣 梅艳芳 陈百强',
      '张学友 刘德华 黎明 郭富城',
      '陈慧娴 林忆莲 叶倩文',
      '谭咏麟 李克勤 Beyond',
    ],
    '热门飙升': ['2025热歌流行', '华语新歌热播', '热门单曲精选', '车载流行热歌', 'KTV必点金曲'],
    '民谣吉他': ['民谣吉他弹唱', '赵雷 宋冬野 马頔', '陈粒 房东的猫 好妹妹', '朴树 许巍 李健', '独立民谣精选'],
    '古风国风': ['古风国风精选', '国风戏腔经典', '银临 河图 双笙', '中国风古筝琵琶', '仙侠古风原声'],
    '纯音乐钢琴': ['纯音乐钢琴曲', '久石让 坂本龙一', '理查德克莱德曼 钢琴', '治愈轻音乐纯音', '班得瑞 自然轻音乐'],
    '影视原声 OST': ['影视原声 OST', '经典电影主题曲', '宫崎骏 久石让 原声', '韩剧经典 OST', '好莱坞电影配乐'],
    '摇滚经典': [
      '华语摇滚经典',
      '伍佰 Beyond 痛仰',
      '汪峰 郑钧 许巍',
      '新裤子 万能青年旅店',
      'Queen Bon Jovi Guns Roses',
    ],
    '欧美经典': [
      '欧美流行经典',
      'Taylor Swift Adele Bruno Mars',
      'Ed Sheeran Coldplay Maroon 5',
      'Westlife Backstreet Boys',
      'Billboard 经典英文歌',
    ],
    '欧美流行': [
      '欧美热门流行',
      'Taylor Swift The Weeknd',
      'Coldplay Imagine Dragons',
      'Billie Eilish Dua Lipa',
      '英文经典金曲',
    ],
    '日韩流行': [
      '日语流行经典 J-Pop',
      '米津玄师 YOASOBI 宇多田光',
      '韩语流行 K-Pop 热门',
      'IU BIGBANG BLACKPINK',
      '动漫主题曲 经典日文',
    ],
    '爵士蓝调': [
      'Jazz Vocal 爵士人声',
      'Norah Jones小野丽莎 Bossa Nova',
      '爵士钢琴萨克斯',
      'Blues 蓝调经典',
    ],
  };

  static const List<String> _allChartIds = [
    '3778678',
    '19723756',
    '3779629',
    '2884035',
    '2250011882',
    '1978921795',
    '71384707',
    '2809513713',
    '60198',
    '71385702',
    '745956260',
    '60131',
  ];

  @visibleForTesting
  Future<String> Function(Uri uri, {Map<String, String>? headers})?
  customHttpGetText;

  @visibleForTesting
  void resetForTesting() {
    customHttpGetText = null;
    _customSources = [];
    _loaded = false;
    _cachedSomaChannels = null;
    _cachedSomaAt = DateTime.fromMillisecondsSinceEpoch(0);
    _gdStudioBlockedUntil = DateTime.fromMillisecondsSinceEpoch(0);
    _chartFullListCache.clear();
    _jooxSingerIdCache.clear();
    _categoryVisitCounts.clear();
  }

  List<OpenMusicSourceConfig> _customSources = [];
  bool _loaded = false;
  List<dynamic>? _cachedSomaChannels;
  DateTime _cachedSomaAt = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _gdStudioBlockedUntil = DateTime.fromMillisecondsSinceEpoch(0);
  final Map<String, ({List<FileEntry> tracks, DateTime fetchedAt})>
  _chartFullListCache = {};
  final Map<String, String> _jooxSingerIdCache = {};
  final Map<String, int> _categoryVisitCounts = {};
  final Random _rng = Random();

  List<OpenMusicSourceConfig> get allSources => [
    ...builtInSources,
    ..._customSources,
  ];

  List<OpenMusicSourceConfig> get customSources =>
      List.unmodifiable(_customSources);

  static bool isOnlineTrack(FileEntry entry) =>
      entry.mountId.startsWith('online_') ||
      entry.rawDownloadUrl.startsWith('online://');

  static bool isLiveStreamTrack(FileEntry entry) =>
      entry.mountId == 'online_radiobrowser' ||
      entry.mountId == 'online_somafm' ||
      entry.path.startsWith('live::');

  OpenMusicSourceConfig? sourceById(String id) {
    for (final s in allSources) {
      if (s.id == id) return s;
    }
    return null;
  }

  String sourceDisplayName(String mountId) {
    return sourceById(mountId)?.name ?? '开源在线音乐';
  }

  Future<void> ensureInitialized() async {
    if (_loaded) return;
    _loaded = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_prefCustomSourcesKey);
      if (raw != null && raw.isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is List) {
          _customSources =
              decoded
                  .whereType<Map<String, dynamic>>()
                  .map(OpenMusicSourceConfig.fromJson)
                  .toList();
        }
      }
    } catch (_) {}
  }

  Future<void> addCustomSource(OpenMusicSourceConfig source) async {
    await ensureInitialized();
    _customSources.removeWhere((s) => s.id == source.id);
    _customSources.add(source);
    await _persistCustomSources();
    notifyListeners();
  }

  Future<void> removeCustomSource(String sourceId) async {
    await ensureInitialized();
    _customSources.removeWhere((s) => s.id == sourceId);
    await _persistCustomSources();
    notifyListeners();
  }

  Future<void> _persistCustomSources() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _prefCustomSourcesKey,
        jsonEncode(_customSources.map((s) => s.toJson()).toList()),
      );
    } catch (_) {}
  }

  Future<String> _httpGetText(
    Uri uri, {
    Map<String, String>? headers,
    Duration timeout = const Duration(seconds: 9),
  }) async {
    if (customHttpGetText != null) {
      return await customHttpGetText!(uri, headers: headers);
    }
    final client =
        HttpClient()
          ..connectionTimeout = timeout
          ..badCertificateCallback = (_, __, ___) => true;
    try {
      final req = await client.getUrl(uri).timeout(timeout);
      req.headers.set('User-Agent', defaultUserAgent);
      headers?.forEach((k, v) {
        if (v.isNotEmpty) req.headers.set(k, v);
      });
      final resp = await req.close().timeout(timeout);
      if (resp.statusCode < 200 || resp.statusCode >= 400) {
        throw HttpException('HTTP ${resp.statusCode}', uri: uri);
      }
      final bytes = await resp
          .fold<List<int>>(<int>[], (acc, chunk) => acc..addAll(chunk))
          .timeout(timeout);
      return utf8.decode(bytes, allowMalformed: true);
    } finally {
      client.close(force: true);
    }
  }

  bool get _isGdStudioCircuitOpen =>
      customHttpGetText == null &&
      DateTime.now().isBefore(_gdStudioBlockedUntil);

  void _tripGdStudioCircuit() {
    if (customHttpGetText == null) {
      _gdStudioBlockedUntil = DateTime.now().add(const Duration(minutes: 20));
    }
  }

  List<FileEntry> _dedupeAndShuffleIfRequested(
    List<FileEntry> items, {
    required bool shuffle,
    int? maxItems,
  }) {
    final seen = <String>{};
    final unique = <FileEntry>[];
    for (final item in items) {
      final key = '${item.mountId}::${item.path}::${item.name.toLowerCase()}';
      if (seen.add(key)) {
        unique.add(item);
      }
    }
    if (shuffle && unique.length > 2) {
      unique.shuffle(_rng);
    }
    if (maxItems != null && unique.length > maxItems) {
      return unique.sublist(0, maxItems);
    }
    return unique;
  }

  // ===========================================================================
  // 1. Category / Chart Discovery & Keyword Search (Multi-Page & Varied Batches)
  // ===========================================================================

  Future<List<FileEntry>> browseCategory({
    required OpenMusicSourceConfig source,
    required String categoryId,
    int limit = 60,
    int page = 1,
    bool randomize = false,
  }) async {
    await ensureInitialized();
    final safePage = max(1, page);

    // Track repeated visits in live mode so re-opening a source/category
    // automatically rotates fresh batches instead of repeating the same few songs!
    int visitSeed = 0;
    if (customHttpGetText == null && safePage == 1) {
      final visitKey = '${source.id}::$categoryId';
      final prev = _categoryVisitCounts[visitKey] ?? 0;
      _categoryVisitCounts[visitKey] = prev + 1;
      visitSeed = randomize ? (prev + 1 + _rng.nextInt(5)) : prev;
    } else if (randomize) {
      visitSeed = 1 + _rng.nextInt(6);
    }

    final shouldShuffle = randomize || visitSeed > 0;
    final effectivePage =
        safePage > 1 ? safePage : (visitSeed > 0 ? (1 + (visitSeed % 5)) : 1);

    switch (source.protocol) {
      case OpenMusicSourceProtocol.gdStudio:
        if (categoryId.startsWith('joox_top_')) {
          final topId =
              int.tryParse(categoryId.replaceFirst('joox_top_', '')) ?? 1;
          final list = await _fetchJooxOfficialToplist(
            source: source,
            topId: topId,
            limit: limit,
            page: effectivePage,
            randomize: shouldShuffle,
          );
          if (list.isNotEmpty) return list;
        }
        final resolvedQuery = _resolveRotatedCategoryQuery(
          categoryId,
          seed: visitSeed + (safePage - 1),
        );
        final list = await searchSource(
          source: source,
          query: resolvedQuery,
          limit: limit,
          page:
              _genreQueryPools.containsKey(categoryId)
                  ? (1 + ((effectivePage - 1) ~/ 2))
                  : effectivePage,
          randomize: shouldShuffle,
        );
        return list;

      case OpenMusicSourceProtocol.metingChart:
        return _fetchMetingPlaylistTracks(
          source: source,
          playlistId: categoryId,
          limit: limit,
          page: safePage,
          visitSeed: visitSeed,
          randomize: shouldShuffle,
        );

      case OpenMusicSourceProtocol.radioBrowser:
        return _browseRadioBrowserCategory(
          source: source,
          categoryId: categoryId,
          limit: limit,
          page: effectivePage,
          randomize: shouldShuffle,
        );

      case OpenMusicSourceProtocol.somaFm:
        return _fetchSomaFmChannels(
          source: source,
          genreFilter: categoryId,
          page: safePage,
          randomize: shouldShuffle,
        );

      case OpenMusicSourceProtocol.internetArchive:
        return _searchInternetArchiveAudio(
          source: source,
          query: categoryId,
          limit: min(max(limit, 40), 60),
          page: effectivePage,
          randomize: shouldShuffle,
        );

      case OpenMusicSourceProtocol.hearThis:
        if (categoryId == 'popular' || categoryId == 'new') {
          return _fetchHearThisFeed(
            source: source,
            feedType: categoryId == 'new' ? '' : 'popular',
            limit: limit,
            page: effectivePage,
            randomize: shouldShuffle,
          );
        }
        return _searchHearThis(
          source: source,
          query: categoryId,
          limit: limit,
          page: effectivePage,
          randomize: shouldShuffle,
        );

      case OpenMusicSourceProtocol.customMeting:
        final resolvedQuery = _resolveRotatedCategoryQuery(
          categoryId,
          seed: visitSeed + (safePage - 1),
        );
        return searchSource(
          source: source,
          query: resolvedQuery,
          limit: limit,
          page: effectivePage,
          randomize: shouldShuffle,
        );

      case OpenMusicSourceProtocol.openSubsonic:
        return _browseOpenSubsonic(
          source: source,
          mode: categoryId,
          limit: limit,
          page: effectivePage,
          randomize: shouldShuffle,
        );

      case OpenMusicSourceProtocol.customPlaylistUrl:
        final all = await _fetchCustomPlaylistUrl(source: source);
        if (shouldShuffle && all.length > 2) {
          final copy = List<FileEntry>.from(all)..shuffle(_rng);
          return copy;
        }
        return all;
    }
  }

  String _resolveRotatedCategoryQuery(String categoryId, {required int seed}) {
    if (customHttpGetText != null && seed == 0) return categoryId;
    final pool = _genreQueryPools[categoryId];
    if (pool == null || pool.isEmpty) return categoryId;
    return pool[seed % pool.length];
  }

  Future<List<FileEntry>> searchSource({
    required OpenMusicSourceConfig source,
    required String query,
    int limit = 60,
    int page = 1,
    bool randomize = false,
  }) async {
    await ensureInitialized();
    final safePage = max(1, page);
    final q = query.trim();
    if (q.isEmpty) {
      final firstCat = source.categories.firstOrNull?.id ?? 'popular';
      return browseCategory(
        source: source,
        categoryId: firstCat,
        limit: limit,
        page: safePage,
        randomize: randomize,
      );
    }

    switch (source.protocol) {
      case OpenMusicSourceProtocol.gdStudio:
        return _searchGdStudioWithFallback(
          source: source,
          query: q,
          limit: limit,
          page: safePage,
          randomize: randomize,
        );
      case OpenMusicSourceProtocol.metingChart:
        return _searchGdStudioWithFallback(
          source: OpenMusicSourceConfig(
            id: source.id,
            name: source.name,
            subtitle: source.subtitle,
            badge: source.badge,
            protocol: OpenMusicSourceProtocol.gdStudio,
            baseUrl: 'https://music-api.gdstudio.xyz/api.php',
            serverParam: 'netease',
          ),
          query: q,
          limit: limit,
          page: safePage,
          randomize: randomize,
        );
      case OpenMusicSourceProtocol.radioBrowser:
        return _searchRadioBrowser(
          source: source,
          query: q,
          limit: limit,
          page: safePage,
          randomize: randomize,
        );
      case OpenMusicSourceProtocol.somaFm:
        final all = await _fetchSomaFmChannels(
          source: source,
          genreFilter: 'all',
          page: safePage,
          randomize: randomize,
        );
        final lower = q.toLowerCase();
        return all
            .where(
              (e) =>
                  e.name.toLowerCase().contains(lower) ||
                  e.path.toLowerCase().contains(lower),
            )
            .toList();
      case OpenMusicSourceProtocol.internetArchive:
        return _searchInternetArchiveAudio(
          source: source,
          query: q,
          limit: min(max(limit, 40), 60),
          page: safePage,
          randomize: randomize,
        );
      case OpenMusicSourceProtocol.hearThis:
        return _searchHearThis(
          source: source,
          query: q,
          limit: limit,
          page: safePage,
          randomize: randomize,
        );
      case OpenMusicSourceProtocol.customMeting:
        return _searchCustomMeting(
          source: source,
          query: q,
          limit: limit,
          page: safePage,
          randomize: randomize,
        );
      case OpenMusicSourceProtocol.openSubsonic:
        return _searchOpenSubsonic(
          source: source,
          query: q,
          limit: limit,
          page: safePage,
        );
      case OpenMusicSourceProtocol.customPlaylistUrl:
        final all = await _fetchCustomPlaylistUrl(source: source);
        final lower = q.toLowerCase();
        return all.where((e) => e.name.toLowerCase().contains(lower)).toList();
    }
  }

  /// Aggregated fast parallel search across the primary online open music sources!
  Future<List<FileEntry>> searchAllOnlineSources({
    required String query,
    int perSourceLimit = 28,
    int page = 1,
  }) async {
    await ensureInitialized();
    final q = query.trim();
    if (q.isEmpty) return const [];

    final targets = <OpenMusicSourceConfig>[
      ...builtInSources.where(
        (s) =>
            s.id == 'online_gd_joox' ||
            s.id == 'online_gd_netease' ||
            s.id == 'online_hearthis' ||
            s.id == 'online_radiobrowser',
      ),
      ..._customSources,
    ];

    final batches = await Future.wait<List<FileEntry>>(
      targets.map((src) async {
        try {
          return await searchSource(
            source: src,
            query: q,
            limit: perSourceLimit,
            page: page,
          );
        } catch (_) {
          return const <FileEntry>[];
        }
      }),
    );

    final merged = <FileEntry>[];
    final seen = <String>{};
    for (final list in batches) {
      for (final item in list) {
        if (seen.add('${item.mountId}::${item.path}')) {
          merged.add(item);
        }
      }
    }
    return merged;
  }

  // ===========================================================================
  // 2. Provider Implementations (JOOX Lossless Hybrid + NetEase + Charts + Radio)
  // ===========================================================================

  Future<List<FileEntry>> _searchGdStudioWithFallback({
    required OpenMusicSourceConfig source,
    required String query,
    required int limit,
    int page = 1,
    bool randomize = false,
  }) async {
    final server = source.serverParam.isEmpty ? 'netease' : source.serverParam;
    final isDefaultGdHost = source.baseUrl.contains('music-api.gdstudio.xyz');

    // Note: GDStudio officially deprecated `source=joox` and placed `.xyz` behind
    // Cloudflare challenges. Only query `music-api.gdstudio.xyz` when a custom test
    // interceptor or custom mirror URL is active and circuit is closed.
    final shouldTryGdEndpoint =
        customHttpGetText != null ||
        (!isDefaultGdHost && source.baseUrl.isNotEmpty) ||
        (!_isGdStudioCircuitOpen && server != 'joox');

    if (shouldTryGdEndpoint) {
      try {
        final uri = Uri.parse(source.baseUrl).replace(
          queryParameters: {
            'types': 'search',
            'source': server,
            'name': query,
            'count': '$limit',
            'pages': '$page',
          },
        );
        final body = await _httpGetText(
          uri,
          timeout: const Duration(seconds: 5),
        );
        final trimmed = body.trimLeft();
        if (trimmed.startsWith('<!DOCTYPE') || trimmed.startsWith('<html')) {
          if (isDefaultGdHost) _tripGdStudioCircuit();
        } else {
          final decoded = jsonDecode(body);
          if (decoded is List && decoded.isNotEmpty) {
            final entries = <FileEntry>[];
            for (final item in decoded) {
              if (item is! Map) continue;
              final id = (item['url_id'] ?? item['id'] ?? '').toString().trim();
              final title = (item['name'] ?? '').toString().trim();
              if (id.isEmpty || title.isEmpty) continue;
              final rawArtist = item['artist'];
              final artist =
                  rawArtist is List
                      ? rawArtist
                          .map((e) => e.toString().trim())
                          .where((s) => s.isNotEmpty)
                          .join(' / ')
                      : (rawArtist ?? '').toString().trim();
              final album = (item['album'] ?? '').toString().trim();
              final picId = (item['pic_id'] ?? '').toString().trim();
              final lyricId = (item['lyric_id'] ?? id).toString().trim();
              final ext = server == 'joox' ? '.flac' : '.mp3';
              final displayName =
                  artist.isNotEmpty ? '$artist - $title$ext' : '$title$ext';
              final resolverUri =
                  Uri(
                    scheme: 'online',
                    host: 'gdstudio',
                    pathSegments: [server, id],
                    queryParameters: {
                      'title': title,
                      if (artist.isNotEmpty) 'artist': artist,
                      if (lyricId.isNotEmpty) 'lyric_id': lyricId,
                      if (picId.isNotEmpty) 'pic_id': picId,
                      if (album.isNotEmpty) 'album': album,
                    },
                  ).toString();
              final thumb =
                  picId.isNotEmpty
                      ? 'online-pic://gdstudio/$server/${Uri.encodeComponent(picId)}'
                      : '';
              entries.add(
                FileEntry(
                  name: displayName,
                  path: 'gd::$server::$id',
                  size: 0,
                  modTime: album,
                  isDir: false,
                  isMp4: false,
                  ext: ext,
                  mountId: source.id,
                  sourceKind: StorageSourceKind.server,
                  rawDownloadUrl: resolverUri,
                  thumbUrl: thumb,
                ),
              );
            }
            if (entries.isNotEmpty) {
              return _dedupeAndShuffleIfRequested(
                entries,
                shuffle: randomize,
                maxItems: limit,
              );
            }
          }
        }
      } catch (_) {
        if (isDefaultGdHost) _tripGdStudioCircuit();
      }
    }

    // 1. Direct JOOX Lossless FLAC Hybrid Engine (`api.joox.com` + 2000k FLAC Direct)
    if (server == 'joox') {
      return _searchJooxLosslessDirect(
        source: source,
        query: query,
        limit: limit,
        page: page,
        randomize: randomize,
      );
    }

    // 2. Direct NetEase Multi-Page Web Engine (with Kuwo Lossless fallback if empty)
    if (server == 'netease') {
      final neList = await _searchNetEaseDirectWeb(
        mountId: source.id,
        query: query,
        limit: limit,
        page: page,
        randomize: randomize,
      );
      if (neList.isNotEmpty) return neList;
      return _searchKuwoLosslessCatalog(
        mountId: source.id,
        query: query,
        limit: limit,
        page: page,
        randomize: randomize,
      );
    }

    // 3. Other servers (`kuwo`, `tencent`, `kugou`, etc.) -> Lossless catalog fallback
    return _searchKuwoLosslessCatalog(
      mountId: source.id,
      query: query,
      limit: limit,
      page: page,
      randomize: randomize,
    );
  }

  // ---------------------------------------------------------------------------
  // JOOX Official API (`api.joox.com`) + 2000kbps Lossless FLAC Engine
  // ---------------------------------------------------------------------------

  static const Map<String, String> _jooxHkHeaders = {
    'Referer': 'https://www.joox.com/',
    'Origin': 'https://www.joox.com',
    'X-Forwarded-For': '203.198.7.66',
  };

  static String _tryDecodeJooxBase64(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return '';
    // Only attempt base64 decode if string looks like base64 without spaces/CJK
    if (trimmed.length % 4 != 0 ||
        !RegExp(r'^[A-Za-z0-9+/]+=*$').hasMatch(trimmed)) {
      return _unescapeMusicText(trimmed);
    }
    try {
      final bytes = base64.decode(trimmed);
      if (bytes.isEmpty) return trimmed;
      final decoded = utf8.decode(bytes, allowMalformed: false).trim();
      if (decoded.isEmpty) return trimmed;
      // Reject accidental binary decodes of short uppercase words like "ABBA" -> [0x00, 0x10, 0x40]
      for (final unit in decoded.codeUnits) {
        if ((unit < 0x20 && unit != 0x09 && unit != 0x0a && unit != 0x0d) ||
            unit == 0xfffd) {
          return trimmed;
        }
      }
      return _unescapeMusicText(decoded);
    } catch (_) {
      return _unescapeMusicText(trimmed);
    }
  }

  static String _unescapeMusicText(String input) {
    if (input.isEmpty) return '';
    return input
        .replaceAll('&nbsp;', ' ')
        .replaceAll('&apos;', "'")
        .replaceAll('&#39;', "'")
        .replaceAll('&quot;', '"')
        .replaceAll('&amp;', '&')
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll(r'\u0026', '&')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
  }

  /// Converts Kuwo's single-quoted JS literal response (`{'HIT':'3600','abslist':[...]}`)
  /// into valid RFC 8259 double-quoted JSON without choking on `\'`, `\"`, or `&apos;`.
  static Map<String, dynamic>? parseKuwoLooseJson(String raw) {
    final start = raw.indexOf('{');
    final end = raw.lastIndexOf('}');
    if (start < 0 || end <= start) return null;
    final slice = raw.substring(start, end + 1);

    try {
      final direct = jsonDecode(slice);
      if (direct is Map<String, dynamic>) return direct;
    } catch (_) {}

    final sb = StringBuffer();
    var inSingle = false;
    var inDouble = false;

    for (var i = 0; i < slice.length; i++) {
      final ch = slice[i];
      if (!inSingle && !inDouble) {
        if (ch == "'") {
          sb.write('"');
          inSingle = true;
        } else if (ch == '"') {
          sb.write('"');
          inDouble = true;
        } else {
          sb.write(ch);
        }
      } else if (inSingle) {
        if (ch == r'\' && i + 1 < slice.length) {
          final next = slice[i + 1];
          if (next == "'") {
            // `\'` is NOT a valid JSON escape; emit literal `'` inside double quotes
            sb.write("'");
            i++;
          } else if (next == '"') {
            sb.write(r'\"');
            i++;
          } else if (next == r'\') {
            sb.write(r'\\');
            i++;
          } else if ('bfnrtu/'.contains(next)) {
            sb.write(r'\');
            sb.write(next);
            i++;
          } else {
            sb.write(r'\\');
            sb.write(next);
            i++;
          }
        } else if (ch == '"') {
          sb.write(r'\"');
        } else if (ch == '\n') {
          sb.write(r'\n');
        } else if (ch == '\r') {
          sb.write(r'\r');
        } else if (ch == '\t') {
          sb.write(r'\t');
        } else if (ch == "'") {
          sb.write('"');
          inSingle = false;
        } else {
          sb.write(ch);
        }
      } else {
        // inDouble
        if (ch == r'\' && i + 1 < slice.length) {
          sb.write(ch);
          sb.write(slice[i + 1]);
          i++;
        } else if (ch == '"') {
          sb.write('"');
          inDouble = false;
        } else {
          sb.write(ch);
        }
      }
    }

    try {
      final decoded = jsonDecode(sb.toString());
      if (decoded is Map<String, dynamic>) return decoded;
    } catch (_) {}
    return null;
  }

  Future<List<FileEntry>> _fetchJooxOfficialToplist({
    required OpenMusicSourceConfig source,
    required int topId,
    required int limit,
    required int page,
    required bool randomize,
  }) async {
    final idsToFetch = <int>[
      topId,
      if (topId == 5) 2, // Combine J-Pop (5) + K-Pop (2) for 日韩热播榜
    ];
    final startIdx = max(0, (page - 1) * limit);
    final endIdx = startIdx + max(limit, 50) - 1;

    final out = <FileEntry>[];
    for (final tid in idsToFetch) {
      try {
        final uri =
            Uri.https('api.joox.com', '/web-fcgi-bin/web_toplist_detail', {
              'topid': '$tid',
              'sin': '${idsToFetch.length > 1 ? (startIdx ~/ 2) : startIdx}',
              'ein': '${idsToFetch.length > 1 ? (endIdx ~/ 2) : endIdx}',
              'country': 'hk',
              'lang': 'zh_TW',
            });
        final body = await _httpGetText(uri, headers: _jooxHkHeaders);
        final decoded = jsonDecode(body);
        final songlist =
            (decoded is Map && decoded['songlist'] is List)
                ? decoded['songlist'] as List
                : const [];
        for (final item in songlist) {
          if (item is! Map) continue;
          final songId = (item['songid'] ?? '').toString().trim();
          final title = _unescapeMusicText((item['name'] ?? '').toString());
          var artist = _unescapeMusicText((item['artist'] ?? '').toString());
          if (artist.isEmpty && item['singer_list'] is List) {
            artist = (item['singer_list'] as List)
                .whereType<Map>()
                .map((s) => _tryDecodeJooxBase64((s['name'] ?? '').toString()))
                .where((s) => s.isNotEmpty)
                .join(' / ');
          }
          if (songId.isEmpty || title.isEmpty) continue;
          final album = _unescapeMusicText(
            (item['albumname'] ?? '').toString(),
          );
          final cover = (item['albumurl'] ?? '').toString().trim();
          final kbpsRaw = (item['kbps_map'] ?? '').toString();
          final hasFlac =
              !kbpsRaw.contains('"flac":0') && kbpsRaw.contains('"flac":');
          final ext = hasFlac ? '.flac' : '.flac';
          final displayName =
              artist.isNotEmpty ? '$artist - $title$ext' : '$title$ext';
          final resolverUri =
              Uri(
                scheme: 'online',
                host: 'joox',
                pathSegments: [songId],
                queryParameters: {
                  'joox_id': songId,
                  'title': title,
                  if (artist.isNotEmpty) 'artist': artist,
                  if (album.isNotEmpty) 'album': album,
                },
              ).toString();
          out.add(
            FileEntry(
              name: displayName,
              path: 'joox::top::$tid::$songId',
              size: 0,
              modTime: album,
              isDir: false,
              isMp4: false,
              ext: ext,
              mountId: source.id,
              sourceKind: StorageSourceKind.server,
              rawDownloadUrl: resolverUri,
              thumbUrl: cover,
            ),
          );
        }
      } catch (_) {}
    }

    // If page > 1 exceeded the JOOX chart's 50-100 items, supplement from lossless search!
    if (out.length < limit ~/ 2) {
      final fallbackKeyword = switch (topId) {
        1 => '粤语热门新歌',
        3 => '华语热门新歌',
        4 => '欧美流行热榜',
        5 || 2 => '日韩热门金曲',
        _ => '华语无损热歌',
      };
      final extra = await _searchKuwoLosslessCatalog(
        mountId: source.id,
        query: fallbackKeyword,
        limit: limit,
        page: page,
        randomize: randomize,
      );
      out.addAll(extra);
    }

    return _dedupeAndShuffleIfRequested(
      out,
      shuffle: randomize,
      maxItems: limit,
    );
  }

  Future<List<FileEntry>> _searchJooxOfficialSingerSongs({
    required String mountId,
    required String query,
    required int limit,
    required int page,
  }) async {
    try {
      String? singerId = _jooxSingerIdCache[query];
      if (singerId == null) {
        final searchUri =
            Uri.https('api.joox.com', '/web-fcgi-bin/web_search', {
              'country': 'hk',
              'lang': 'zh_TW',
              'search_input': query,
              'sin': '0',
              'ein': '5',
            });
        final sBody = await _httpGetText(
          searchUri,
          headers: _jooxHkHeaders,
          timeout: const Duration(seconds: 5),
        );
        final sJson = jsonDecode(sBody);
        if (sJson is Map) {
          final cand = (sJson['dinfo1'] ?? '').toString().trim();
          if (cand.isNotEmpty && int.tryParse(cand) != null) {
            singerId = cand;
            _jooxSingerIdCache[query] = cand;
          }
        }
      }
      if (singerId == null || singerId.isEmpty) return const [];

      final sin = max(0, (page - 1) * limit);
      final ein = sin + limit - 1;
      final trackUri =
          Uri.https('api.joox.com', '/web-fcgi-bin/web_album_singer', {
            'cmd': '2',
            'singerid': singerId,
            'sin': '$sin',
            'ein': '$ein',
            'country': 'hk',
            'lang': 'zh_TW',
          });
      final tBody = await _httpGetText(
        trackUri,
        headers: _jooxHkHeaders,
        timeout: const Duration(seconds: 6),
      );
      final tJson = jsonDecode(tBody);
      final songlist =
          (tJson is Map && tJson['songlist'] is List)
              ? tJson['songlist'] as List
              : const [];

      final out = <FileEntry>[];
      for (final s in songlist) {
        if (s is! Map) continue;
        final songId = (s['songid'] ?? '').toString().trim();
        final title = _tryDecodeJooxBase64((s['songname'] ?? '').toString());
        final artist = _tryDecodeJooxBase64((s['singername'] ?? '').toString());
        final album = _tryDecodeJooxBase64((s['albumname'] ?? '').toString());
        if (songId.isEmpty || title.isEmpty) continue;
        final cover = (s['albummid'] ?? s['singermid'] ?? '').toString().trim();
        final displayName =
            artist.isNotEmpty ? '$artist - $title.flac' : '$title.flac';
        final resolverUri =
            Uri(
              scheme: 'online',
              host: 'joox',
              pathSegments: [songId],
              queryParameters: {
                'joox_id': songId,
                'title': title,
                if (artist.isNotEmpty) 'artist': artist,
                if (album.isNotEmpty) 'album': album,
              },
            ).toString();
        out.add(
          FileEntry(
            name: displayName,
            path: 'joox::singer::$singerId::$songId',
            size: 0,
            modTime: album,
            isDir: false,
            isMp4: false,
            ext: '.flac',
            mountId: mountId,
            sourceKind: StorageSourceKind.server,
            rawDownloadUrl: resolverUri,
            thumbUrl: cover,
          ),
        );
      }
      return out;
    } catch (_) {
      return const [];
    }
  }

  Future<List<FileEntry>> _searchKuwoLosslessCatalog({
    required String mountId,
    required String query,
    required int limit,
    required int page,
    bool randomize = false,
  }) async {
    try {
      final wantAccompaniment = query.contains('伴奏');
      final fetchCount = min(max(limit + 15, 45), 100);
      final uri = Uri.http('search.kuwo.cn', '/r.s', {
        'all': query,
        'ft': 'music',
        'itemset': 'web_2013',
        'client': 'kt',
        'pn': '${max(0, page - 1)}',
        'rn': '$fetchCount',
        'rformat': 'json',
        'encoding': 'utf8',
        'vipver': '1',
        'show_copyright_off': '1',
      });
      final body = await _httpGetText(uri, timeout: const Duration(seconds: 7));
      final parsed = parseKuwoLooseJson(body);
      final abslist =
          (parsed != null && parsed['abslist'] is List)
              ? parsed['abslist'] as List
              : const [];

      final flacTracks = <FileEntry>[];
      final standardTracks = <FileEntry>[];

      for (final rawItem in abslist) {
        if (rawItem is! Map) continue;
        final rid =
            (rawItem['DC_TARGETID'] ?? rawItem['MUSICRID'] ?? '')
                .toString()
                .replaceFirst('MUSIC_', '')
                .trim();
        final rawTitle = _unescapeMusicText(
          (rawItem['SONGNAME'] ?? rawItem['NAME'] ?? '').toString(),
        );
        final artist = _unescapeMusicText(
          (rawItem['ARTIST'] ?? '').toString(),
        ).replaceAll('&', ' / ');
        if (rid.isEmpty || rawTitle.isEmpty) continue;

        final durationSec =
            int.tryParse((rawItem['DURATION'] ?? '0').toString()) ?? 0;
        // Skip short ringtone snippets (< 45s)
        if (durationSec > 0 && durationSec < 45) continue;
        // Skip KTV backing tracks unless user explicitly searched for accompaniment
        if (!wantAccompaniment &&
            (rawTitle.contains('伴奏') || rawTitle.contains('(片段)'))) {
          continue;
        }

        // Clean verbose suffix like "富士山下-《爱情转移》粤语版" -> keep clean song title
        var cleanTitle = rawTitle;
        final dashPromo = cleanTitle.indexOf('-《');
        if (dashPromo > 0) {
          cleanTitle = cleanTitle.substring(0, dashPromo).trim();
        }

        final album = _unescapeMusicText((rawItem['ALBUM'] ?? '').toString());
        final minfo =
            '${rawItem['MINFO'] ?? ''} ${rawItem['FORMATS'] ?? ''}'
                .toLowerCase();
        final hasFlac = minfo.contains('flac') || minfo.contains('2000');
        final ext = hasFlac ? '.flac' : '.mp3';

        String cover = (rawItem['hts_MVPIC'] ?? '').toString().trim();
        final albumShort =
            (rawItem['web_albumpic_short'] ?? '').toString().trim();
        final artistShort =
            (rawItem['web_artistpic_short'] ?? '').toString().trim();
        if (cover.isEmpty && albumShort.isNotEmpty) {
          cover =
              'https://img2.kuwo.cn/star/albumcover/${albumShort.replaceFirst("120/", "500/")}';
        } else if (cover.isEmpty && artistShort.isNotEmpty) {
          cover =
              'https://img1.kuwo.cn/star/starheads/${artistShort.replaceFirst("120/", "500/")}';
        }
        if (cover.isEmpty) {
          cover = 'online-pic://joox/$rid';
        }

        final displayName =
            artist.isNotEmpty ? '$artist - $cleanTitle$ext' : '$cleanTitle$ext';
        final resolverUri =
            Uri(
              scheme: 'online',
              host: 'joox',
              pathSegments: ['kw_$rid'],
              queryParameters: {
                'rid': rid,
                'title': cleanTitle,
                if (artist.isNotEmpty) 'artist': artist,
                if (album.isNotEmpty) 'album': album,
              },
            ).toString();

        final entry = FileEntry(
          name: displayName,
          path: 'joox::kw::$rid',
          size: 0,
          modTime: album,
          isDir: false,
          isMp4: false,
          ext: ext,
          mountId: mountId,
          sourceKind: StorageSourceKind.server,
          rawDownloadUrl: resolverUri,
          thumbUrl: cover,
        );

        if (hasFlac) {
          flacTracks.add(entry);
        } else {
          standardTracks.add(entry);
        }
      }

      if (randomize) {
        flacTracks.shuffle(_rng);
        standardTracks.shuffle(_rng);
      }
      final combined = <FileEntry>[...flacTracks, ...standardTracks];
      return combined.length > limit ? combined.sublist(0, limit) : combined;
    } catch (_) {
      return const [];
    }
  }

  Future<List<FileEntry>> _searchJooxLosslessDirect({
    required OpenMusicSourceConfig source,
    required String query,
    required int limit,
    required int page,
    required bool randomize,
  }) async {
    // Run Lossless 2000k FLAC Direct Catalog + Official JOOX Singer Catalog in parallel!
    final results = await Future.wait<List<FileEntry>>([
      _searchKuwoLosslessCatalog(
        mountId: source.id,
        query: query,
        limit: limit,
        page: page,
        randomize: randomize,
      ),
      _searchJooxOfficialSingerSongs(
        mountId: source.id,
        query: query,
        limit: max(20, limit ~/ 2),
        page: page,
      ),
    ]);

    final kwTracks = results[0];
    final jooxOfficialTracks = results[1];

    // Interleave & deduplicate by normalized (artist + title) so we get both
    // immediate 2000k FLAC RIDs (with direct FLAC streams) and JOOX official tracks/covers!
    final merged = <FileEntry>[];
    final seenNormTitle = <String>{};

    String normKey(FileEntry e) {
      final dot = e.name.lastIndexOf('.');
      final stem = dot > 0 ? e.name.substring(0, dot) : e.name;
      return stem.toLowerCase().replaceAll(RegExp(r'[\s\-_/·()（）]+'), '');
    }

    for (final t in kwTracks) {
      if (seenNormTitle.add(normKey(t))) {
        merged.add(t);
      }
    }
    for (final t in jooxOfficialTracks) {
      if (seenNormTitle.add(normKey(t))) {
        merged.add(t);
      }
    }

    if (merged.isEmpty) {
      // Ultimate fallback to NetEase catalog if both return empty
      return _searchNetEaseDirectWeb(
        mountId: source.id,
        query: query,
        limit: limit,
        page: page,
        randomize: randomize,
      );
    }

    if (randomize && merged.length > 2) {
      merged.shuffle(_rng);
    }
    return merged.length > limit ? merged.sublist(0, limit) : merged;
  }

  // ---------------------------------------------------------------------------
  // NetEase Direct Multi-Page Web Search & Meting Full Charts
  // ---------------------------------------------------------------------------

  Future<List<FileEntry>> _searchNetEaseDirectWeb({
    required String mountId,
    required String query,
    required int limit,
    int page = 1,
    bool randomize = false,
  }) async {
    final safeLimit = min(max(limit, 20), 100);
    final offset = max(0, (page - 1) * safeLimit);
    final uri = Uri.https('music.163.com', '/api/search/get/web', {
      's': query,
      'type': '1',
      'offset': '$offset',
      'limit': '$safeLimit',
    });
    final body = await _httpGetText(
      uri,
      headers: const {'Referer': 'https://music.163.com/'},
    );
    final decoded = jsonDecode(body);
    final songs =
        (decoded is Map &&
                decoded['result'] is Map &&
                decoded['result']['songs'] is List)
            ? decoded['result']['songs'] as List
            : const [];
    final out = <FileEntry>[];
    for (final s in songs) {
      if (s is! Map) continue;
      final id = (s['id'] ?? '').toString().trim();
      final title = (s['name'] ?? '').toString().trim();
      if (id.isEmpty || title.isEmpty) continue;
      final artistsRaw = s['artists'];
      final artist =
          artistsRaw is List
              ? artistsRaw
                  .whereType<Map>()
                  .map((a) => (a['name'] ?? '').toString().trim())
                  .where((n) => n.isNotEmpty)
                  .join(' / ')
              : '';
      final albumMap = s['album'];
      final album =
          albumMap is Map ? (albumMap['name'] ?? '').toString().trim() : '';
      final cover =
          albumMap is Map
              ? (albumMap['picUrl'] ??
                      (albumMap['artist'] is Map
                          ? albumMap['artist']['img1v1Url']
                          : '') ??
                      '')
                  .toString()
                  .trim()
              : '';
      final displayName =
          artist.isNotEmpty ? '$artist - $title.mp3' : '$title.mp3';
      final resolverUri =
          Uri(
            scheme: 'online',
            host: 'netease',
            pathSegments: [id],
            queryParameters: {
              'title': title,
              if (artist.isNotEmpty) 'artist': artist,
            },
          ).toString();
      out.add(
        FileEntry(
          name: displayName,
          path: 'netease::$id',
          size: 0,
          modTime: album,
          isDir: false,
          isMp4: false,
          ext: '.mp3',
          mountId: mountId,
          sourceKind: StorageSourceKind.server,
          rawDownloadUrl: resolverUri,
          thumbUrl: cover,
        ),
      );
    }
    return _dedupeAndShuffleIfRequested(
      out,
      shuffle: randomize,
      maxItems: limit,
    );
  }

  Future<List<FileEntry>> _loadFullChartPlaylistOnce({
    required OpenMusicSourceConfig source,
    required String playlistId,
  }) async {
    final cacheKey = '${source.id}::$playlistId';
    final cached = _chartFullListCache[cacheKey];
    if (cached != null &&
        customHttpGetText == null &&
        DateTime.now().difference(cached.fetchedAt) <
            const Duration(minutes: 10)) {
      return cached.tracks;
    }

    // 1. Primary: Meting full playlist (returns 100-200 tracks)
    try {
      final base =
          source.baseUrl.isEmpty
              ? 'https://api.injahow.cn/meting/'
              : source.baseUrl;
      final uri = Uri.parse(base).replace(
        queryParameters: {
          'server': source.serverParam.isEmpty ? 'netease' : source.serverParam,
          'type': 'playlist',
          'id': playlistId,
        },
      );
      final body = await _httpGetText(uri);
      final decoded = jsonDecode(body);
      if (decoded is List && decoded.isNotEmpty) {
        final out = <FileEntry>[];
        for (final item in decoded) {
          if (item is! Map) continue;
          final title = (item['name'] ?? item['title'] ?? '').toString().trim();
          final artist =
              (item['artist'] ?? item['author'] ?? '').toString().trim();
          final streamUrl = (item['url'] ?? '').toString().trim();
          if (title.isEmpty || streamUrl.isEmpty) continue;
          final pic = (item['pic'] ?? '').toString().trim();
          final lrc = (item['lrc'] ?? '').toString().trim();
          final parsedStream = Uri.tryParse(streamUrl);
          final songId = parsedStream?.queryParameters['id'] ?? '';
          final resolver =
              songId.isNotEmpty
                  ? Uri(
                    scheme: 'online',
                    host: 'netease',
                    pathSegments: [songId],
                    queryParameters: {
                      'meting_url': streamUrl,
                      'title': title,
                      if (artist.isNotEmpty) 'artist': artist,
                      if (lrc.isNotEmpty) 'lrc_url': lrc,
                    },
                  ).toString()
                  : streamUrl;
          final displayName =
              artist.isNotEmpty ? '$artist - $title.mp3' : '$title.mp3';
          out.add(
            FileEntry(
              name: displayName,
              path:
                  'chart::$playlistId::${songId.isNotEmpty ? songId : out.length}',
              size: 0,
              modTime: '',
              isDir: false,
              isMp4: false,
              ext: '.mp3',
              mountId: source.id,
              sourceKind: StorageSourceKind.server,
              rawDownloadUrl: resolver,
              thumbUrl: pic,
            ),
          );
        }
        if (out.isNotEmpty) {
          _chartFullListCache[cacheKey] = (
            tracks: out,
            fetchedAt: DateTime.now(),
          );
          return out;
        }
      }
    } catch (_) {}

    // 2. Fallback: Direct NetEase playlist detail API
    try {
      final uri = Uri.https('music.163.com', '/api/playlist/detail', {
        'id': playlistId,
      });
      final body = await _httpGetText(
        uri,
        headers: const {'Referer': 'https://music.163.com/'},
      );
      final decoded = jsonDecode(body);
      final tracks =
          (decoded is Map &&
                  decoded['result'] is Map &&
                  decoded['result']['tracks'] is List)
              ? decoded['result']['tracks'] as List
              : const [];
      final out = <FileEntry>[];
      for (final s in tracks) {
        if (s is! Map) continue;
        final id = (s['id'] ?? '').toString().trim();
        final title = (s['name'] ?? '').toString().trim();
        if (id.isEmpty || title.isEmpty) continue;
        final artistsRaw = s['artists'];
        final artist =
            artistsRaw is List
                ? artistsRaw
                    .whereType<Map>()
                    .map((a) => (a['name'] ?? '').toString().trim())
                    .where((n) => n.isNotEmpty)
                    .join(' / ')
                : '';
        final albumMap = s['album'];
        final cover =
            albumMap is Map ? (albumMap['picUrl'] ?? '').toString().trim() : '';
        final displayName =
            artist.isNotEmpty ? '$artist - $title.mp3' : '$title.mp3';
        final resolverUri =
            Uri(
              scheme: 'online',
              host: 'netease',
              pathSegments: [id],
              queryParameters: {
                'title': title,
                if (artist.isNotEmpty) 'artist': artist,
              },
            ).toString();
        out.add(
          FileEntry(
            name: displayName,
            path: 'chart::$playlistId::$id',
            size: 0,
            modTime: '',
            isDir: false,
            isMp4: false,
            ext: '.mp3',
            mountId: source.id,
            sourceKind: StorageSourceKind.server,
            rawDownloadUrl: resolverUri,
            thumbUrl: cover,
          ),
        );
      }
      if (out.isNotEmpty) {
        _chartFullListCache[cacheKey] = (
          tracks: out,
          fetchedAt: DateTime.now(),
        );
      }
      return out;
    } catch (_) {
      return const [];
    }
  }

  Future<List<FileEntry>> _fetchMetingPlaylistTracks({
    required OpenMusicSourceConfig source,
    required String playlistId,
    required int limit,
    int page = 1,
    int visitSeed = 0,
    bool randomize = false,
  }) async {
    final fullPrimary = await _loadFullChartPlaylistOnce(
      source: source,
      playlistId: playlistId,
    );

    if (randomize) {
      // Mix primary chart with a rotating sibling chart so "换一批" always brings fresh chart hits!
      final primaryIdx = _allChartIds.indexOf(playlistId);
      final siblingId =
          _allChartIds[((primaryIdx < 0 ? 0 : primaryIdx) +
                  1 +
                  (visitSeed % (_allChartIds.length - 1))) %
              _allChartIds.length];
      final sibling =
          customHttpGetText != null
              ? const <FileEntry>[]
              : await _loadFullChartPlaylistOnce(
                source: source,
                playlistId: siblingId,
              );
      final pool = <FileEntry>[...fullPrimary, ...sibling];
      return _dedupeAndShuffleIfRequested(pool, shuffle: true, maxItems: limit);
    }

    final start = (page - 1) * limit;
    if (start < fullPrimary.length) {
      final slice = fullPrimary.skip(start).take(limit).toList();
      if (slice.length >= limit || customHttpGetText != null) {
        return slice;
      }
      // Supplement remaining slots from next related chart!
      final primaryIdx = _allChartIds.indexOf(playlistId);
      final nextId =
          _allChartIds[((primaryIdx < 0 ? 0 : primaryIdx) + 1) %
              _allChartIds.length];
      final nextTracks = await _loadFullChartPlaylistOnce(
        source: source,
        playlistId: nextId,
      );
      return _dedupeAndShuffleIfRequested(
        [...slice, ...nextTracks],
        shuffle: false,
        maxItems: limit,
      );
    }

    if (customHttpGetText != null) return const [];

    // Page goes beyond primary chart -> seamlessly chain subsequent charts!
    final primaryIdx = max(0, _allChartIds.indexOf(playlistId));
    final extraHop = ((start - fullPrimary.length) ~/ max(limit, 1)) + 1;
    final chainedId =
        _allChartIds[(primaryIdx + extraHop) % _allChartIds.length];
    final chained = await _loadFullChartPlaylistOnce(
      source: source,
      playlistId: chainedId,
    );
    final int subOffset =
        (start - fullPrimary.length) % max<int>(chained.length, 1);
    final rotated = [...chained.skip(subOffset), ...chained.take(subOffset)];
    return rotated.take(limit).toList();
  }

  // ---------------------------------------------------------------------------
  // Radio Browser (40,000+ Global Stations with Offset & Sort Rotation)
  // ---------------------------------------------------------------------------

  Future<List<FileEntry>> _browseRadioBrowserCategory({
    required OpenMusicSourceConfig source,
    required String categoryId,
    required int limit,
    int page = 1,
    bool randomize = false,
  }) async {
    const orders = ['clickcount', 'votes', 'clicktrend', 'bitrate'];
    final order =
        randomize ? orders[_rng.nextInt(orders.length)] : 'clickcount';
    final offset = max(0, (page - 1) * limit);

    final params = <String, String>{
      'limit': '$limit',
      'offset': '$offset',
      'hidebroken': 'true',
      'order': order,
      'reverse': 'true',
    };
    if (categoryId == 'flac') {
      params['codec'] = 'FLAC';
    } else if (categoryId == 'chinese') {
      params['language'] = 'chinese';
    } else if (categoryId == 'cantonese') {
      params['language'] = 'cantonese';
    } else {
      params['tag'] = categoryId;
    }
    final stations = await _queryRadioBrowserStations(
      source: source,
      queryParameters: params,
    );
    return _dedupeAndShuffleIfRequested(
      stations,
      shuffle: randomize,
      maxItems: limit,
    );
  }

  Future<List<FileEntry>> _searchRadioBrowser({
    required OpenMusicSourceConfig source,
    required String query,
    required int limit,
    int page = 1,
    bool randomize = false,
  }) async {
    final list = await _queryRadioBrowserStations(
      source: source,
      queryParameters: {
        'name': query,
        'limit': '$limit',
        'offset': '${max(0, (page - 1) * limit)}',
        'hidebroken': 'true',
        'order': 'clickcount',
        'reverse': 'true',
      },
    );
    return _dedupeAndShuffleIfRequested(
      list,
      shuffle: randomize,
      maxItems: limit,
    );
  }

  Future<List<FileEntry>> _queryRadioBrowserStations({
    required OpenMusicSourceConfig source,
    required Map<String, String> queryParameters,
  }) async {
    const mirrors = [
      'de1.api.radio-browser.info',
      'fi1.api.radio-browser.info',
      'at1.api.radio-browser.info',
    ];
    for (final host in mirrors) {
      try {
        final uri = Uri.https(host, '/json/stations/search', queryParameters);
        final body = await _httpGetText(uri);
        final decoded = jsonDecode(body);
        if (decoded is! List) continue;
        final out = <FileEntry>[];
        final seenUrls = <String>{};
        for (final item in decoded) {
          if (item is! Map) continue;
          final streamUrl =
              (item['url_resolved'] ?? item['url'] ?? '').toString().trim();
          final rawName = (item['name'] ?? '').toString().trim();
          if (streamUrl.isEmpty ||
              rawName.isEmpty ||
              !streamUrl.startsWith('http') ||
              !seenUrls.add(streamUrl)) {
            continue;
          }
          final codec =
              (item['codec'] ?? 'MP3').toString().trim().toUpperCase();
          final bitrate = int.tryParse((item['bitrate'] ?? 0).toString()) ?? 0;
          final country = (item['countrycode'] ?? '').toString().trim();
          final favicon = (item['favicon'] ?? '').toString().trim();
          final uuid = (item['stationuuid'] ?? streamUrl).toString().trim();
          final ext =
              codec.contains('FLAC')
                  ? '.flac'
                  : (codec.contains('AAC')
                      ? '.aac'
                      : (codec.contains('OGG') ? '.ogg' : '.mp3'));
          final tag = [
            if (country.isNotEmpty) country,
            if (bitrate > 0) '${bitrate}k',
          ].join(' ');
          final cleanStation = rawName.replaceAll(RegExp(r'\s+'), ' ');
          final displayName =
              tag.isNotEmpty
                  ? '$tag - $cleanStation$ext'
                  : '全球电台 - $cleanStation$ext';
          out.add(
            FileEntry(
              name: displayName,
              path: 'live::rb::$uuid',
              size: 0,
              modTime: codec,
              isDir: false,
              isMp4: false,
              ext: ext,
              mountId: source.id,
              sourceKind: StorageSourceKind.server,
              rawDownloadUrl: streamUrl,
              thumbUrl: favicon,
            ),
          );
        }
        return out;
      } catch (_) {}
    }
    return const [];
  }

  // ---------------------------------------------------------------------------
  // SomaFM Commercial-Free Radio (All Channels + Multi-Codec Streams + Shuffle)
  // ---------------------------------------------------------------------------

  Future<List<FileEntry>> _fetchSomaFmChannels({
    required OpenMusicSourceConfig source,
    required String genreFilter,
    int page = 1,
    bool randomize = false,
  }) async {
    List<dynamic>? channels = _cachedSomaChannels;
    if (channels == null ||
        DateTime.now().difference(_cachedSomaAt) >
            const Duration(minutes: 15)) {
      final body = await _httpGetText(Uri.parse(source.baseUrl));
      final decoded = jsonDecode(body);
      if (decoded is Map && decoded['channels'] is List) {
        channels = decoded['channels'] as List;
        _cachedSomaChannels = channels;
        _cachedSomaAt = DateTime.now();
      }
    }
    if (channels == null) return const [];

    final filter = genreFilter.trim().toLowerCase();
    final synonyms = switch (filter) {
      'ambient' => const ['ambient', 'drone', 'space', 'chill', 'sleep'],
      'electronica' => const ['electronic', 'synth', 'beat', 'techno', 'idm'],
      'jazz' => const ['jazz', 'lounge', 'bossa', 'soul', 'funk'],
      'indie' => const ['indie', 'rock', 'alternative', 'folk', 'pop'],
      'chill' => const ['chill', 'downtempo', 'lounge', 'ambient', 'groove'],
      _ => <String>[if (filter.isNotEmpty && filter != 'all') filter],
    };

    final out = <FileEntry>[];
    for (final ch in channels) {
      if (ch is! Map) continue;
      final id = (ch['id'] ?? '').toString().trim();
      final title = (ch['title'] ?? '').toString().trim();
      final desc = (ch['description'] ?? '').toString().trim();
      final genre = (ch['genre'] ?? '').toString().trim();
      if (id.isEmpty || title.isEmpty) continue;
      if (synonyms.isNotEmpty) {
        final gLower = '$genre $desc $title'.toLowerCase();
        if (!synonyms.any(gLower.contains)) continue;
      }
      final cover =
          (ch['xlimage'] ?? ch['largeimage'] ?? ch['image'] ?? '')
              .toString()
              .trim();

      if (page <= 1) {
        final directIcecast = 'https://ice2.somafm.com/$id-128-mp3';
        out.add(
          FileEntry(
            name: 'SomaFM - $title ($genre).mp3',
            path: 'live::somafm::$id $desc',
            size: 0,
            modTime: desc,
            isDir: false,
            isMp4: false,
            ext: '.mp3',
            mountId: source.id,
            sourceKind: StorageSourceKind.server,
            rawDownloadUrl: directIcecast,
            thumbUrl: cover,
          ),
        );
      } else if (page == 2) {
        // Page 2 exposes SomaFM's Hi-Fi 128k AAC-LC streams!
        final aacIcecast = 'https://ice2.somafm.com/$id-128-aac';
        out.add(
          FileEntry(
            name: 'SomaFM Hi-Fi - $title ($genre 128k AAC).aac',
            path: 'live::somafm::aac::$id $desc',
            size: 0,
            modTime: desc,
            isDir: false,
            isMp4: false,
            ext: '.aac',
            mountId: source.id,
            sourceKind: StorageSourceKind.server,
            rawDownloadUrl: aacIcecast,
            thumbUrl: cover,
          ),
        );
      }
    }
    if (randomize && out.length > 2) {
      out.shuffle(_rng);
    }
    return out;
  }

  // ---------------------------------------------------------------------------
  // Archive.org Lossless Audio Library (35,000+ Items with Multi-Page & Sort)
  // ---------------------------------------------------------------------------

  Future<List<FileEntry>> _searchInternetArchiveAudio({
    required OpenMusicSourceConfig source,
    required String query,
    required int limit,
    int page = 1,
    bool randomize = false,
  }) async {
    const sorts = [
      'downloads desc',
      'week desc',
      'month desc',
      'avg_rating desc',
      'publicdate desc',
    ];
    final chosenSort =
        randomize ? sorts[_rng.nextInt(sorts.length)] : 'downloads desc';

    final advQuery =
        'mediatype:audio AND (format:FLAC OR format:"VBR MP3") AND ($query) AND NOT access-restricted-item:true';
    final uri = Uri.https('archive.org', '/advancedsearch.php', {
      'q': advQuery,
      'fl[]': ['identifier', 'title', 'creator', 'format'],
      'sort[]': chosenSort,
      'rows': '$limit',
      'page': '${max(1, page)}',
      'output': 'json',
    });
    final body = await _httpGetText(uri);
    final decoded = jsonDecode(body);
    final docs =
        (decoded is Map &&
                decoded['response'] is Map &&
                decoded['response']['docs'] is List)
            ? decoded['response']['docs'] as List
            : const [];

    final out = <FileEntry>[];
    for (final doc in docs) {
      if (doc is! Map) continue;
      final identifier = (doc['identifier'] ?? '').toString().trim();
      final title = (doc['title'] ?? '').toString().trim();
      if (identifier.isEmpty || title.isEmpty) continue;
      final rawCreator = doc['creator'];
      final creator =
          rawCreator is List
              ? rawCreator.firstOrNull?.toString().trim() ?? ''
              : (rawCreator ?? '').toString().trim();
      final rawFormats = doc['format'];
      final hasFlac =
          rawFormats is List &&
          rawFormats.any((f) => f.toString().toUpperCase().contains('FLAC'));
      final ext = hasFlac ? '.flac' : '.mp3';
      final displayName =
          creator.isNotEmpty ? '$creator - $title$ext' : '$title$ext';
      out.add(
        FileEntry(
          name: displayName,
          path: 'archive::$identifier',
          size: 0,
          modTime: 'Archive.org',
          isDir: false,
          isMp4: false,
          ext: ext,
          mountId: source.id,
          sourceKind: StorageSourceKind.server,
          rawDownloadUrl: 'online://archive/$identifier',
          thumbUrl: 'https://archive.org/services/img/$identifier',
        ),
      );
    }
    return _dedupeAndShuffleIfRequested(
      out,
      shuffle: randomize,
      maxItems: limit,
    );
  }

  // ---------------------------------------------------------------------------
  // HearThis.at Independent Music Community (Parallel Dual-Page Fetch)
  // ---------------------------------------------------------------------------

  Future<List<FileEntry>> _fetchHearThisFeed({
    required OpenMusicSourceConfig source,
    required String feedType,
    required int limit,
    int page = 1,
    bool randomize = false,
  }) async {
    // HearThis API returns ~20 items per API page. Fetch 2 consecutive API pages
    // in parallel when limit > 20 so each batch yields 40-50 unique tracks!
    final baseApiPage = (max(1, page) - 1) * 2 + 1;
    final pagesToFetch =
        (limit > 20 && customHttpGetText == null)
            ? [baseApiPage, baseApiPage + 1]
            : [baseApiPage];

    final bodies = await Future.wait<List<FileEntry>>(
      pagesToFetch.map((p) async {
        try {
          final uri = Uri.https('api-v2.hearthis.at', '/feed/', {
            if (feedType.isNotEmpty) 'type': feedType,
            'page': '$p',
            'count': '20',
          });
          final body = await _httpGetText(uri);
          return _parseHearThisTracks(source.id, body);
        } catch (_) {
          return const <FileEntry>[];
        }
      }),
    );

    return _dedupeAndShuffleIfRequested(
      [for (final b in bodies) ...b],
      shuffle: randomize,
      maxItems: limit,
    );
  }

  Future<List<FileEntry>> _searchHearThis({
    required OpenMusicSourceConfig source,
    required String query,
    required int limit,
    int page = 1,
    bool randomize = false,
  }) async {
    final baseApiPage = (max(1, page) - 1) * 2 + 1;
    final pagesToFetch =
        (limit > 20 && customHttpGetText == null)
            ? [baseApiPage, baseApiPage + 1]
            : [baseApiPage];

    final bodies = await Future.wait<List<FileEntry>>(
      pagesToFetch.map((p) async {
        try {
          final uri = Uri.https('api-v2.hearthis.at', '/search', {
            't': query,
            'page': '$p',
            'count': '20',
          });
          final body = await _httpGetText(uri);
          return _parseHearThisTracks(source.id, body);
        } catch (_) {
          return const <FileEntry>[];
        }
      }),
    );

    return _dedupeAndShuffleIfRequested(
      [for (final b in bodies) ...b],
      shuffle: randomize,
      maxItems: limit,
    );
  }

  List<FileEntry> _parseHearThisTracks(String mountId, String rawJson) {
    final decoded = jsonDecode(rawJson);
    if (decoded is! List) return const [];
    final out = <FileEntry>[];
    for (final item in decoded) {
      if (item is! Map) continue;
      final id = (item['id'] ?? '').toString().trim();
      final title = (item['title'] ?? '').toString().trim();
      final streamUrl = (item['stream_url'] ?? '').toString().trim();
      if (id.isEmpty || title.isEmpty || streamUrl.isEmpty) continue;
      final userMap = item['user'];
      final artist =
          userMap is Map ? (userMap['username'] ?? '').toString().trim() : '';
      final genre = (item['genre'] ?? '').toString().trim();
      final thumb =
          (item['artwork_url'] ?? item['thumb'] ?? '').toString().trim();
      final displayName =
          artist.isNotEmpty ? '$artist - $title.mp3' : '$title.mp3';
      out.add(
        FileEntry(
          name: displayName,
          path: 'hearthis::$id',
          size: 0,
          modTime: genre,
          isDir: false,
          isMp4: false,
          ext: '.mp3',
          mountId: mountId,
          sourceKind: StorageSourceKind.server,
          rawDownloadUrl: streamUrl,
          thumbUrl: thumb,
        ),
      );
    }
    return out;
  }

  // ---------------------------------------------------------------------------
  // Custom Meting, OpenSubsonic (Navidrome / Gonic), and Custom M3U / JSON
  // ---------------------------------------------------------------------------

  Future<List<FileEntry>> _searchCustomMeting({
    required OpenMusicSourceConfig source,
    required String query,
    required int limit,
    int page = 1,
    bool randomize = false,
  }) async {
    final base = source.baseUrl.trim();
    if (base.isEmpty) return const [];
    final server = source.serverParam.isEmpty ? 'netease' : source.serverParam;

    if (base.contains('api.php') || base.contains('gdstudio')) {
      return _searchGdStudioWithFallback(
        source: source,
        query: query,
        limit: limit,
        page: page,
        randomize: randomize,
      );
    }

    final uri = Uri.parse(base).replace(
      queryParameters: {
        'server': server,
        'type': 'search',
        'id': query,
        'keyword': query,
        'page': '$page',
        'limit': '$limit',
      },
    );
    final body = await _httpGetText(uri);
    final decoded = jsonDecode(body);
    if (decoded is! List) return const [];
    final out = <FileEntry>[];
    final skipCount =
        page > 1 && decoded.length > limit ? (page - 1) * limit : 0;
    for (final item in decoded.skip(skipCount).take(limit)) {
      if (item is! Map) continue;
      final title = (item['name'] ?? item['title'] ?? '').toString().trim();
      final artist = (item['artist'] ?? item['author'] ?? '').toString().trim();
      final url = (item['url'] ?? '').toString().trim();
      final id = (item['url_id'] ?? item['id'] ?? '').toString().trim();
      if (title.isEmpty || (url.isEmpty && id.isEmpty)) continue;
      final effectiveUrl =
          url.isNotEmpty
              ? url
              : Uri.parse(base)
                  .replace(
                    queryParameters: {
                      'server': server,
                      'type': 'url',
                      'id': id,
                    },
                  )
                  .toString();
      final pic = (item['pic'] ?? '').toString().trim();
      final displayName =
          artist.isNotEmpty ? '$artist - $title.mp3' : '$title.mp3';
      out.add(
        FileEntry(
          name: displayName,
          path:
              'custom_meting::${source.id}::${id.isNotEmpty ? id : out.length}',
          size: 0,
          modTime: '',
          isDir: false,
          isMp4: false,
          ext: '.mp3',
          mountId: source.id,
          sourceKind: StorageSourceKind.server,
          rawDownloadUrl: effectiveUrl,
          thumbUrl: pic,
        ),
      );
    }
    return _dedupeAndShuffleIfRequested(
      out,
      shuffle: randomize,
      maxItems: limit,
    );
  }

  Map<String, String> _subsonicAuthParams(OpenMusicSourceConfig source) {
    const saltChars = 'abcdefghijklmnopqrstuvwxyz0123456789';
    final salt =
        List.generate(
          8,
          (_) => saltChars[_rng.nextInt(saltChars.length)],
        ).join();
    final token =
        md5.convert(utf8.encode('${source.password}$salt')).toString();
    return {
      'u': source.username,
      't': token,
      's': salt,
      'v': '1.16.1',
      'c': 'LiuguangHiFi',
      'f': 'json',
    };
  }

  String _cleanBase(String url) {
    var s = url.trim();
    if (!s.startsWith('http://') && !s.startsWith('https://')) {
      s = 'https://$s';
    }
    while (s.endsWith('/')) {
      s = s.substring(0, s.length - 1);
    }
    return s;
  }

  Future<List<FileEntry>> _browseOpenSubsonic({
    required OpenMusicSourceConfig source,
    required String mode,
    required int limit,
    int page = 1,
    bool randomize = false,
  }) async {
    final base = _cleanBase(source.baseUrl);
    final auth = _subsonicAuthParams(source);
    if (!randomize && (mode == 'newest' || mode == 'frequent')) {
      final albumPageSize = 8;
      final albumOffset = max(0, (page - 1) * 6);
      final albumUri = Uri.parse('$base/rest/getAlbumList2.view').replace(
        queryParameters: {
          ...auth,
          'type': mode,
          'size': '$albumPageSize',
          'offset': '$albumOffset',
        },
      );
      final body = await _httpGetText(albumUri);
      final decoded = jsonDecode(body);
      final resp = decoded is Map ? decoded['subsonic-response'] : null;
      final albums =
          (resp is Map &&
                  resp['albumList2'] is Map &&
                  resp['albumList2']['album'] is List)
              ? resp['albumList2']['album'] as List
              : const [];
      final tracks = <FileEntry>[];
      for (final alb in albums.take(6)) {
        if (alb is! Map) continue;
        final albId = (alb['id'] ?? '').toString().trim();
        if (albId.isEmpty) continue;
        final detailUri = Uri.parse('$base/rest/getAlbum.view').replace(
          queryParameters: {..._subsonicAuthParams(source), 'id': albId},
        );
        try {
          final dBody = await _httpGetText(detailUri);
          final dJson = jsonDecode(dBody);
          final dResp = dJson is Map ? dJson['subsonic-response'] : null;
          final songs =
              (dResp is Map &&
                      dResp['album'] is Map &&
                      dResp['album']['song'] is List)
                  ? dResp['album']['song'] as List
                  : const [];
          tracks.addAll(_parseSubsonicSongs(source, songs));
        } catch (_) {}
      }
      if (tracks.isNotEmpty) return tracks.take(limit).toList();
    }

    final uri = Uri.parse(
      '$base/rest/getRandomSongs.view',
    ).replace(queryParameters: {...auth, 'size': '$limit'});
    final body = await _httpGetText(uri);
    final decoded = jsonDecode(body);
    final resp = decoded is Map ? decoded['subsonic-response'] : null;
    final songs =
        (resp is Map &&
                resp['randomSongs'] is Map &&
                resp['randomSongs']['song'] is List)
            ? resp['randomSongs']['song'] as List
            : const [];
    return _parseSubsonicSongs(source, songs);
  }

  Future<List<FileEntry>> _searchOpenSubsonic({
    required OpenMusicSourceConfig source,
    required String query,
    required int limit,
    int page = 1,
  }) async {
    final base = _cleanBase(source.baseUrl);
    final uri = Uri.parse('$base/rest/search3.view').replace(
      queryParameters: {
        ..._subsonicAuthParams(source),
        'query': query,
        'songCount': '$limit',
        'songOffset': '${max(0, (page - 1) * limit)}',
        'albumCount': '0',
        'artistCount': '0',
      },
    );
    final body = await _httpGetText(uri);
    final decoded = jsonDecode(body);
    final resp = decoded is Map ? decoded['subsonic-response'] : null;
    final songs =
        (resp is Map &&
                resp['searchResult3'] is Map &&
                resp['searchResult3']['song'] is List)
            ? resp['searchResult3']['song'] as List
            : const [];
    return _parseSubsonicSongs(source, songs);
  }

  List<FileEntry> _parseSubsonicSongs(
    OpenMusicSourceConfig source,
    List<dynamic> songs,
  ) {
    final out = <FileEntry>[];
    for (final s in songs) {
      if (s is! Map) continue;
      final id = (s['id'] ?? '').toString().trim();
      final title = (s['title'] ?? '').toString().trim();
      if (id.isEmpty || title.isEmpty) continue;
      final artist = (s['artist'] ?? '').toString().trim();
      final suffix = (s['suffix'] ?? 'mp3').toString().trim().toLowerCase();
      final size = int.tryParse((s['size'] ?? 0).toString()) ?? 0;
      final coverId = (s['coverArt'] ?? id).toString().trim();
      final ext = '.$suffix';
      final displayName =
          artist.isNotEmpty ? '$artist - $title$ext' : '$title$ext';
      out.add(
        FileEntry(
          name: displayName,
          path: 'subsonic::${source.id}::$id',
          size: size,
          modTime: (s['album'] ?? '').toString(),
          isDir: false,
          isMp4: false,
          ext: ext,
          mountId: source.id,
          sourceKind: StorageSourceKind.server,
          rawDownloadUrl:
              'online://subsonic/${Uri.encodeComponent(source.id)}/${Uri.encodeComponent(id)}',
          thumbUrl:
              'online-pic://subsonic/${Uri.encodeComponent(source.id)}/${Uri.encodeComponent(coverId)}',
        ),
      );
    }
    return out;
  }

  Future<List<FileEntry>> _fetchCustomPlaylistUrl({
    required OpenMusicSourceConfig source,
  }) async {
    final url = source.baseUrl.trim();
    if (url.isEmpty) return const [];
    final body = await _httpGetText(Uri.parse(url));
    final trimmed = body.trim();

    if (trimmed.startsWith('[') || trimmed.startsWith('{')) {
      try {
        final decoded = jsonDecode(trimmed);
        final list =
            decoded is List
                ? decoded
                : (decoded is Map && decoded['songs'] is List
                    ? decoded['songs'] as List
                    : (decoded is Map && decoded['tracks'] is List
                        ? decoded['tracks'] as List
                        : const []));
        final out = <FileEntry>[];
        for (final item in list) {
          if (item is! Map) continue;
          final title = (item['name'] ?? item['title'] ?? '').toString().trim();
          final artist =
              (item['artist'] ?? item['author'] ?? '').toString().trim();
          final stream = (item['url'] ?? item['src'] ?? '').toString().trim();
          if (title.isEmpty || stream.isEmpty) continue;
          final pic = (item['pic'] ?? item['cover'] ?? '').toString().trim();
          final ext = stream.toLowerCase().contains('.flac') ? '.flac' : '.mp3';
          out.add(
            FileEntry(
              name: artist.isNotEmpty ? '$artist - $title$ext' : '$title$ext',
              path: 'm3u_json::${source.id}::${out.length}',
              size: 0,
              modTime: '',
              isDir: false,
              isMp4: false,
              ext: ext,
              mountId: source.id,
              sourceKind: StorageSourceKind.server,
              rawDownloadUrl: stream,
              thumbUrl: pic,
            ),
          );
        }
        return out;
      } catch (_) {}
    }

    final lines = trimmed.split(RegExp(r'\r?\n'));
    final out = <FileEntry>[];
    String pendingTitle = '';
    String pendingLogo = '';
    for (final rawLine in lines) {
      final line = rawLine.trim();
      if (line.isEmpty) continue;
      if (line.startsWith('#EXTINF:')) {
        final logoMatch = RegExp(r'tvg-logo="([^"]+)"').firstMatch(line);
        pendingLogo = logoMatch?.group(1)?.trim() ?? '';
        final comma = line.indexOf(',');
        pendingTitle = comma >= 0 ? line.substring(comma + 1).trim() : '';
      } else if (!line.startsWith('#') &&
          (line.startsWith('http://') || line.startsWith('https://'))) {
        final title =
            pendingTitle.isNotEmpty ? pendingTitle : '在线曲目 ${out.length + 1}';
        final ext = line.toLowerCase().contains('.flac') ? '.flac' : '.mp3';
        out.add(
          FileEntry(
            name: title.endsWith(ext) ? title : '$title$ext',
            path: 'm3u::${source.id}::${out.length}',
            size: 0,
            modTime: '',
            isDir: false,
            isMp4: false,
            ext: ext,
            mountId: source.id,
            sourceKind: StorageSourceKind.server,
            rawDownloadUrl: line,
            thumbUrl: pendingLogo,
          ),
        );
        pendingTitle = '';
        pendingLogo = '';
      }
    }
    return out;
  }

  // ===========================================================================
  // 3. On-Demand Direct Stream URL, Cover Art & Synchronized Lyrics Resolution
  // ===========================================================================

  ({String title, String artist}) _extractTitleAndArtistFromEntry(
    FileEntry entry,
    Uri uri,
  ) {
    var title = (uri.queryParameters['title'] ?? '').trim();
    var artist = (uri.queryParameters['artist'] ?? '').trim();
    if (title.isNotEmpty) return (title: title, artist: artist);

    var stem = entry.name.trim();
    final dot = stem.lastIndexOf('.');
    if (dot > 0) stem = stem.substring(0, dot).trim();
    final sep = stem.indexOf(' - ');
    if (sep > 0) {
      artist = stem.substring(0, sep).trim();
      title = stem.substring(sep + 3).trim();
    } else {
      title = stem;
    }
    return (title: title, artist: artist);
  }

  Future<String?> _lookupKuwoRidByTitleArtist(
    String title,
    String artist,
  ) async {
    final q =
        [artist, title].where((s) => s.trim().isNotEmpty).join(' ').trim();
    if (q.isEmpty) return null;
    try {
      final uri = Uri.http('search.kuwo.cn', '/r.s', {
        'all': q,
        'ft': 'music',
        'itemset': 'web_2013',
        'client': 'kt',
        'pn': '0',
        'rn': '10',
        'rformat': 'json',
        'encoding': 'utf8',
        'vipver': '1',
        'show_copyright_off': '1',
      });
      final body = await _httpGetText(uri, timeout: const Duration(seconds: 6));
      final parsed = parseKuwoLooseJson(body);
      final abslist =
          (parsed != null && parsed['abslist'] is List)
              ? parsed['abslist'] as List
              : const [];

      final targetTitleLower = title.toLowerCase().trim();
      final targetArtistLower = artist.toLowerCase().trim();
      String? firstValidRid;
      String? flacMatchRid;

      for (final item in abslist) {
        if (item is! Map) continue;
        final rid =
            (item['DC_TARGETID'] ?? '')
                .toString()
                .replaceFirst('MUSIC_', '')
                .trim();
        if (rid.isEmpty) continue;
        final dur = int.tryParse((item['DURATION'] ?? '0').toString()) ?? 0;
        if (dur > 0 && dur < 45) continue;
        final sName =
            _unescapeMusicText(
              (item['SONGNAME'] ?? '').toString(),
            ).toLowerCase();
        if (!targetTitleLower.contains('伴奏') && sName.contains('伴奏')) continue;

        firstValidRid ??= rid;
        final sArtist =
            _unescapeMusicText((item['ARTIST'] ?? '').toString()).toLowerCase();
        final minfo =
            '${item['MINFO'] ?? ''} ${item['FORMATS'] ?? ''}'.toLowerCase();
        final isFlac = minfo.contains('flac') || minfo.contains('2000');

        final titleMatches =
            targetTitleLower.isEmpty ||
            sName.contains(targetTitleLower) ||
            targetTitleLower.contains(sName);
        final artistMatches =
            targetArtistLower.isEmpty ||
            sArtist.contains(targetArtistLower) ||
            targetArtistLower
                .split('/')
                .any((a) => a.trim().isNotEmpty && sArtist.contains(a.trim()));

        if (titleMatches && artistMatches && isFlac) {
          return rid;
        }
        if (titleMatches && isFlac) {
          flacMatchRid ??= rid;
        }
      }
      return flacMatchRid ?? firstValidRid;
    } catch (_) {
      return null;
    }
  }

  Future<({String url, Map<String, String> headers, String subtitle})?>
  _tryResolveLosslessStreamByRidOrQuery({
    String? rid,
    required String title,
    required String artist,
    required String label,
  }) async {
    var effectiveRid = (rid ?? '').trim();
    if (effectiveRid.isEmpty) {
      effectiveRid = (await _lookupKuwoRidByTitleArtist(title, artist)) ?? '';
    }

    if (effectiveRid.isNotEmpty) {
      // 1. Primary: 2000kbps Lossless FLAC (`audio/x-flac`), falling back to 320kbps MP3
      for (final br in const ['2000kflac', '320kmp3']) {
        try {
          final uri = Uri.http('nmobi.kuwo.cn', '/mobi.s', {
            'f': 'web',
            'user': '0',
            'type': 'convert_url_with_sign',
            'br': br,
            'source': 'kwplayer_ar_5.1.0.0_B_jiakong_vh.apk',
            'rid': effectiveRid,
          });
          final body = await _httpGetText(
            uri,
            timeout: const Duration(seconds: 6),
          );
          final decoded = jsonDecode(body);
          if (decoded is Map && decoded['data'] is Map) {
            final data = decoded['data'] as Map;
            final streamUrl = (data['url'] ?? '').toString().trim();
            final dur = int.tryParse((data['duration'] ?? '0').toString()) ?? 0;
            final fmt = (data['format'] ?? '').toString().toLowerCase();
            final realBr = (data['bitrate'] ?? '').toString();
            // Reject 10-second trial clips (`duration <= 30`)
            if (streamUrl.startsWith('http') && (dur == 0 || dur > 30)) {
              final isFlac =
                  fmt == 'flac' || streamUrl.toLowerCase().contains('.flac');
              final qualityNote =
                  isFlac
                      ? 'FLAC 无损直连${realBr.isNotEmpty ? " (${realBr}kbps)" : ""}'
                      : '${realBr.isNotEmpty ? "${realBr}kbps " : ""}高清直连';
              return (
                url: streamUrl,
                headers: const {'User-Agent': defaultUserAgent},
                subtitle: '$label · $qualityNote',
              );
            }
          }
        } catch (_) {}
      }

      // 2. Secondary: Kuwo AntiServer full-length 320kbps MP3 direct stream
      try {
        final antiUri = Uri.http('antiserver.kuwo.cn', '/anti.s', {
          'type': 'convert_url3',
          'br': '320kmp3',
          'format': 'mp3',
          'rid': 'MUSIC_$effectiveRid',
        });
        final body = await _httpGetText(
          antiUri,
          timeout: const Duration(seconds: 6),
        );
        final decoded = jsonDecode(body);
        if (decoded is Map) {
          final streamUrl = (decoded['url'] ?? '').toString().trim();
          if (streamUrl.startsWith('http')) {
            return (
              url: streamUrl,
              headers: const {'User-Agent': defaultUserAgent},
              subtitle: '$label · 320kbps 高清直连',
            );
          }
        }
      } catch (_) {}
    }

    return null;
  }

  Future<({String url, Map<String, String> headers, String subtitle})>
  resolveOnlineTrackEndpoint(FileEntry entry) async {
    await ensureInitialized();
    final raw = entry.rawDownloadUrl.trim();
    final label = sourceDisplayName(entry.mountId);

    if (raw.startsWith('http://') || raw.startsWith('https://')) {
      final headers = <String, String>{
        'User-Agent': defaultUserAgent,
        if (raw.contains('163.com') || raw.contains('126.net'))
          'Referer': 'https://music.163.com/',
        if (raw.contains('joox.com')) 'Referer': 'https://www.joox.com/',
      };
      return (url: raw, headers: headers, subtitle: '$label · 在线直连');
    }

    final uri = Uri.tryParse(raw);
    if (uri == null || uri.scheme != 'online') {
      throw Exception('无效的在线音源链接: $raw');
    }

    switch (uri.host) {
      case 'joox':
        final rid =
            uri.queryParameters['rid'] ??
            (uri.pathSegments.firstOrNull?.startsWith('kw_') == true
                ? uri.pathSegments.first.substring(3)
                : '');
        final meta = _extractTitleAndArtistFromEntry(entry, uri);
        final lossless = await _tryResolveLosslessStreamByRidOrQuery(
          rid: rid,
          title: meta.title,
          artist: meta.artist,
          label: label,
        );
        if (lossless != null) return lossless;

        // Fallback to NetEase / Meting search if title is known
        if (meta.title.isNotEmpty) {
          final neHits = await _searchNetEaseDirectWeb(
            mountId: entry.mountId,
            query: '${meta.artist} ${meta.title}'.trim(),
            limit: 3,
          );
          if (neHits.isNotEmpty) {
            final neId = neHits.first.path.replaceFirst('netease::', '');
            return _resolveNetEaseFallbackStream(neId, label);
          }
        }
        throw Exception('该曲目暂无可用无损直链，请尝试切换其他曲目或音源');

      case 'gdstudio':
        final segs = uri.pathSegments;
        final server = segs.isNotEmpty ? segs[0] : 'netease';
        final songId = segs.length > 1 ? segs[1] : '';

        if (customHttpGetText != null ||
            (!_isGdStudioCircuitOpen && server != 'joox')) {
          for (final br in const ['999', '320']) {
            try {
              final apiUri = Uri.https('music-api.gdstudio.xyz', '/api.php', {
                'types': 'url',
                'source': server,
                'id': songId,
                'br': br,
              });
              final body = await _httpGetText(
                apiUri,
                timeout: const Duration(seconds: 5),
              );
              if (body.trimLeft().startsWith('<')) {
                _tripGdStudioCircuit();
                break;
              }
              final decoded = jsonDecode(body);
              if (decoded is Map) {
                final resolvedUrl = (decoded['url'] ?? '').toString().trim();
                if (resolvedUrl.startsWith('http')) {
                  final realBr = decoded['br']?.toString() ?? '';
                  final qualityNote =
                      resolvedUrl.toLowerCase().contains('.flac')
                          ? 'FLAC 无损直连'
                          : (realBr.isNotEmpty ? '${realBr}kbps 直连' : '高清直连');
                  return (
                    url: resolvedUrl,
                    headers: <String, String>{
                      'User-Agent': defaultUserAgent,
                      if (server == 'joox') 'Referer': 'https://www.joox.com/',
                      if (server == 'netease')
                        'Referer': 'https://music.163.com/',
                    },
                    subtitle: '$label · $qualityNote',
                  );
                }
              }
            } catch (_) {
              _tripGdStudioCircuit();
              break;
            }
          }
        }

        // Seamless lossless FLAC recovery for previously saved `online://gdstudio/joox/...` tracks!
        final meta = _extractTitleAndArtistFromEntry(entry, uri);
        if (meta.title.isNotEmpty) {
          final lossless = await _tryResolveLosslessStreamByRidOrQuery(
            title: meta.title,
            artist: meta.artist,
            label: label,
          );
          if (lossless != null) return lossless;
        }

        if (server == 'netease' && songId.isNotEmpty) {
          return _resolveNetEaseFallbackStream(songId, label);
        }
        throw Exception('该曲目暂无可用在线直链，请尝试切换其他音源');

      case 'netease':
        final songId = uri.pathSegments.firstOrNull ?? '';
        final metingHint = uri.queryParameters['meting_url'] ?? '';
        if (songId.isNotEmpty &&
            (customHttpGetText != null || !_isGdStudioCircuitOpen)) {
          try {
            final apiUri = Uri.https('music-api.gdstudio.xyz', '/api.php', {
              'types': 'url',
              'source': 'netease',
              'id': songId,
              'br': '999',
            });
            final body = await _httpGetText(
              apiUri,
              timeout: const Duration(seconds: 5),
            );
            if (body.trimLeft().startsWith('<')) {
              _tripGdStudioCircuit();
            } else {
              final decoded = jsonDecode(body);
              if (decoded is Map) {
                final u = (decoded['url'] ?? '').toString().trim();
                if (u.startsWith('http')) {
                  return (
                    url: u,
                    headers: const {
                      'User-Agent': defaultUserAgent,
                      'Referer': 'https://music.163.com/',
                    },
                    subtitle: '$label · 高清直连',
                  );
                }
              }
            }
          } catch (_) {
            _tripGdStudioCircuit();
          }
        }
        if (metingHint.startsWith('http')) {
          return (
            url: metingHint,
            headers: const {'User-Agent': defaultUserAgent},
            subtitle: '$label · Meting 直连',
          );
        }
        // Try Lossless / 320k upgrade if title/artist metadata is available (handles NetEase VIP songs too!)
        if (customHttpGetText == null) {
          final meta = _extractTitleAndArtistFromEntry(entry, uri);
          if (meta.title.isNotEmpty) {
            final lossless = await _tryResolveLosslessStreamByRidOrQuery(
              title: meta.title,
              artist: meta.artist,
              label: label,
            );
            if (lossless != null) return lossless;
          }
        }
        return _resolveNetEaseFallbackStream(songId, label);

      case 'archive':
        final identifier = uri.pathSegments.firstOrNull ?? '';
        final metaUri = Uri.https('archive.org', '/metadata/$identifier');
        final body = await _httpGetText(metaUri);
        final decoded = jsonDecode(body);
        final files =
            (decoded is Map && decoded['files'] is List)
                ? decoded['files'] as List
                : const [];
        String? bestFlac;
        String? bestMp3;
        String? bestOgg;
        for (final f in files) {
          if (f is! Map) continue;
          final name = (f['name'] ?? '').toString().trim();
          if (name.isEmpty || name.startsWith('_')) continue;
          final lower = name.toLowerCase();
          if (lower.endsWith('.flac')) {
            bestFlac ??= name;
          } else if (lower.endsWith('.mp3')) {
            bestMp3 ??= name;
          } else if (lower.endsWith('.ogg') || lower.endsWith('.opus')) {
            bestOgg ??= name;
          }
        }
        final chosen = bestFlac ?? bestMp3 ?? bestOgg;
        if (chosen == null) {
          throw Exception('该 Archive.org 条目内未找到可直接流式播放的 FLAC/MP3 音轨');
        }
        final encodedFile = chosen
            .split('/')
            .map(Uri.encodeComponent)
            .join('/');
        final streamUrl =
            'https://archive.org/download/${Uri.encodeComponent(identifier)}/$encodedFile';
        final qNote = bestFlac != null ? 'FLAC 无损馆藏' : 'MP3 馆藏直连';
        return (
          url: streamUrl,
          headers: const {'User-Agent': defaultUserAgent},
          subtitle: '$label · $qNote',
        );

      case 'subsonic':
        final segs = uri.pathSegments;
        final srcId = segs.isNotEmpty ? Uri.decodeComponent(segs[0]) : '';
        final songId = segs.length > 1 ? Uri.decodeComponent(segs[1]) : '';
        final src = sourceById(srcId);
        if (src == null) throw Exception('未找到对应的 OpenSubsonic 音源配置');
        final base = _cleanBase(src.baseUrl);
        final streamUri = Uri.parse(
          '$base/rest/stream.view',
        ).replace(queryParameters: {..._subsonicAuthParams(src), 'id': songId});
        return (
          url: streamUri.toString(),
          headers: const {'User-Agent': defaultUserAgent},
          subtitle: '${src.name} · OpenSubsonic 原生无损流',
        );

      default:
        throw Exception('未知的在线音乐协议: ${uri.host}');
    }
  }

  ({String url, Map<String, String> headers, String subtitle})
  _resolveNetEaseFallbackStream(String songId, String label) {
    final outerUrl =
        'https://music.163.com/song/media/outer/url?id=$songId.mp3';
    return (
      url: outerUrl,
      headers: const {
        'User-Agent': defaultUserAgent,
        'Referer': 'https://music.163.com/',
      },
      subtitle: '$label · 官方外链直连',
    );
  }

  Future<String?> resolveTrackCoverUrl(FileEntry entry) async {
    final rawThumb = entry.thumbUrl.trim();
    if (rawThumb.isEmpty) return null;
    if (rawThumb.startsWith('http://') || rawThumb.startsWith('https://')) {
      return rawThumb;
    }
    final normalizedThumb = rawThumb.replaceFirst(
      'online_pic://',
      'online-pic://',
    );
    if (normalizedThumb.startsWith('online-pic://')) {
      final uri = Uri.tryParse(normalizedThumb);
      if (uri == null) return null;
      if (uri.host == 'joox' && uri.pathSegments.isNotEmpty) {
        final rid = Uri.decodeComponent(uri.pathSegments.first);
        try {
          final infoUri = Uri.http(
            'm.kuwo.cn',
            '/newh5/singles/songinfoandlrc',
            {'musicId': rid},
          );
          final body = await _httpGetText(
            infoUri,
            timeout: const Duration(seconds: 5),
          );
          final decoded = jsonDecode(body.trim());
          final pic =
              (decoded is Map &&
                      decoded['data'] is Map &&
                      decoded['data']['songinfo'] is Map)
                  ? (decoded['data']['songinfo']['pic'] ?? '').toString().trim()
                  : '';
          if (pic.startsWith('http')) {
            return pic.replaceFirst('/240/', '/500/');
          }
        } catch (_) {}
      } else if (uri.host == 'gdstudio' && uri.pathSegments.length >= 2) {
        final server = uri.pathSegments[0];
        final picId = Uri.decodeComponent(uri.pathSegments[1]);
        if (customHttpGetText != null || !_isGdStudioCircuitOpen) {
          try {
            final apiUri = Uri.https('music-api.gdstudio.xyz', '/api.php', {
              'types': 'pic',
              'source': server,
              'id': picId,
              'size': '500',
            });
            final body = await _httpGetText(
              apiUri,
              timeout: const Duration(seconds: 5),
            );
            final decoded = jsonDecode(body);
            if (decoded is Map) {
              final u = (decoded['url'] ?? '').toString().trim();
              if (u.startsWith('http')) return u;
            }
          } catch (_) {
            _tripGdStudioCircuit();
          }
        }
      } else if (uri.host == 'subsonic' && uri.pathSegments.length >= 2) {
        await ensureInitialized();
        final srcId = Uri.decodeComponent(uri.pathSegments[0]);
        final coverId = Uri.decodeComponent(uri.pathSegments[1]);
        final src = sourceById(srcId);
        if (src != null) {
          final base = _cleanBase(src.baseUrl);
          return Uri.parse('$base/rest/getCoverArt.view')
              .replace(
                queryParameters: {
                  ..._subsonicAuthParams(src),
                  'id': coverId,
                  'size': '500',
                },
              )
              .toString();
        }
      }
    }
    return null;
  }

  Future<String?> fetchTrackRawLrc(FileEntry entry) async {
    final raw = entry.rawDownloadUrl.trim();
    final uri = Uri.tryParse(raw);
    if (uri == null || uri.scheme != 'online') return null;

    if (uri.host == 'joox') {
      // 1. Official JOOX Base64 LRC API (`api.joox.com/web-fcgi-bin/web_lyric`)
      final jooxId = (uri.queryParameters['joox_id'] ?? '').trim();
      if (jooxId.isNotEmpty) {
        try {
          final lrcUri = Uri.https('api.joox.com', '/web-fcgi-bin/web_lyric', {
            'musicid': jooxId,
            'lang': 'zh_TW',
            'country': 'hk',
          });
          final body = await _httpGetText(
            lrcUri,
            headers: _jooxHkHeaders,
            timeout: const Duration(seconds: 5),
          );
          final start = body.indexOf('{');
          final end = body.lastIndexOf('}');
          if (start >= 0 && end > start) {
            final decoded = jsonDecode(body.substring(start, end + 1));
            if (decoded is Map) {
              final b64 = (decoded['lyric'] ?? '').toString().trim();
              if (b64.isNotEmpty) {
                final lrc =
                    utf8
                        .decode(base64.decode(b64), allowMalformed: true)
                        .trim();
                if (lrc.isNotEmpty) return lrc;
              }
            }
          }
        } catch (_) {}
      }

      // 2. Lossless RID Timestamped LRC (`m.kuwo.cn/newh5/singles/songinfoandlrc`)
      var rid = (uri.queryParameters['rid'] ?? '').trim();
      if (rid.isEmpty) {
        final meta = _extractTitleAndArtistFromEntry(entry, uri);
        rid =
            (await _lookupKuwoRidByTitleArtist(meta.title, meta.artist)) ?? '';
      }
      if (rid.isNotEmpty) {
        final kwLrc = await _fetchKuwoFormattedLrc(rid);
        if (kwLrc != null && kwLrc.isNotEmpty) return kwLrc;
      }
      return null;
    }

    if (uri.host == 'gdstudio' && uri.pathSegments.length >= 2) {
      final server = uri.pathSegments[0];
      final lyricId = uri.queryParameters['lyric_id'] ?? uri.pathSegments[1];
      if (lyricId.isNotEmpty &&
          (customHttpGetText != null || !_isGdStudioCircuitOpen)) {
        try {
          final apiUri = Uri.https('music-api.gdstudio.xyz', '/api.php', {
            'types': 'lyric',
            'source': server,
            'id': lyricId,
          });
          final body = await _httpGetText(
            apiUri,
            timeout: const Duration(seconds: 5),
          );
          final decoded = jsonDecode(body);
          if (decoded is Map) {
            final lrc = (decoded['lyric'] ?? '').toString().trim();
            if (lrc.isNotEmpty) return lrc;
          }
        } catch (_) {
          _tripGdStudioCircuit();
        }
      }
      final meta = _extractTitleAndArtistFromEntry(entry, uri);
      if (meta.title.isNotEmpty) {
        final rid = await _lookupKuwoRidByTitleArtist(meta.title, meta.artist);
        if (rid != null) return _fetchKuwoFormattedLrc(rid);
      }
    } else if (uri.host == 'netease') {
      final lrcUrl = uri.queryParameters['lrc_url'] ?? '';
      if (lrcUrl.startsWith('http')) {
        try {
          final lrc = await _httpGetText(Uri.parse(lrcUrl));
          if (lrc.trim().isNotEmpty) return lrc;
        } catch (_) {}
      }
      final songId = uri.pathSegments.firstOrNull ?? '';
      if (songId.isNotEmpty) {
        try {
          final apiUri = Uri.https('music.163.com', '/api/song/lyric', {
            'id': songId,
            'lv': '1',
            'kv': '1',
            'tv': '-1',
          });
          final body = await _httpGetText(
            apiUri,
            headers: const {'Referer': 'https://music.163.com/'},
          );
          final decoded = jsonDecode(body);
          if (decoded is Map && decoded['lrc'] is Map) {
            final lrc = (decoded['lrc']['lyric'] ?? '').toString().trim();
            if (lrc.isNotEmpty) return lrc;
          }
        } catch (_) {}
      }
    }
    return null;
  }

  Future<String?> _fetchKuwoFormattedLrc(String rid) async {
    try {
      final infoUri = Uri.http('m.kuwo.cn', '/newh5/singles/songinfoandlrc', {
        'musicId': rid,
      });
      final body = await _httpGetText(
        infoUri,
        timeout: const Duration(seconds: 5),
      );
      final decoded = jsonDecode(body.trim());
      final lrclist =
          (decoded is Map &&
                  decoded['data'] is Map &&
                  decoded['data']['lrclist'] is List)
              ? decoded['data']['lrclist'] as List
              : const [];
      if (lrclist.isEmpty) return null;
      final sb = StringBuffer();
      for (final row in lrclist) {
        if (row is! Map) continue;
        final sec = double.tryParse((row['time'] ?? '0').toString()) ?? 0.0;
        final text = _unescapeMusicText((row['lineLyric'] ?? '').toString());
        if (text.isEmpty) continue;
        final mins = (sec ~/ 60).toString().padLeft(2, '0');
        final remSec = (sec % 60).toStringAsFixed(2).padLeft(5, '0');
        sb.writeln('[$mins:$remSec]$text');
      }
      final out = sb.toString().trim();
      return out.isNotEmpty ? out : null;
    } catch (_) {
      return null;
    }
  }
}
