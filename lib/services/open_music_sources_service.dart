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
    final proto =
        OpenMusicSourceProtocol.fromId(json['protocol']?.toString());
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
/// - GDStudio / Meting Open Aggregator (JOOX Lossless FLAC + NetEase Multi-Mirror)
/// - Meting Public Music Charts (热歌榜 / 飙升榜 / 新歌榜 / 原创榜 / 古典榜 / 电音榜 / 欧美榜)
/// - Radio Browser Open Global Radio Directory (40,000+ stations including Lossless FLAC & Chinese stations)
/// - SomaFM Listener-Supported Commercial-Free Radio Channels
/// - Internet Archive (Archive.org) Open Lossless Audio Library (FLAC / MP3)
/// - HearThis.at Open Independent Electronic / Chill / Lo-Fi Streaming API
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
      subtitle: '支持 FLAC 无损直连 · 同步歌词 · 高清封面',
      badge: 'FLAC 无损',
      protocol: OpenMusicSourceProtocol.gdStudio,
      baseUrl: 'https://music-api.gdstudio.xyz/api.php',
      serverParam: 'joox',
      categories: [
        OpenMusicCategory('周杰伦', '周杰伦'),
        OpenMusicCategory('陈奕迅', '陈奕迅'),
        OpenMusicCategory('林俊杰', '林俊杰'),
        OpenMusicCategory('邓紫棋', '邓紫棋'),
        OpenMusicCategory('王菲', '王菲'),
        OpenMusicCategory('张学友', '张学友'),
        OpenMusicCategory('Beyond', 'Beyond'),
        OpenMusicCategory('孙燕姿', '孙燕姿'),
        OpenMusicCategory('粤语金曲', '粤语金曲'),
        OpenMusicCategory('欧美流行', '欧美流行'),
      ],
    ),
    OpenMusicSourceConfig(
      id: 'online_gd_netease',
      name: '网易云开放聚合',
      subtitle: 'Meting 多镜像直连容灾 · 华语/欧美/日韩全曲库',
      badge: 'Meting 聚合',
      protocol: OpenMusicSourceProtocol.gdStudio,
      baseUrl: 'https://music-api.gdstudio.xyz/api.php',
      serverParam: 'netease',
      categories: [
        OpenMusicCategory('华语流行', '华语流行'),
        OpenMusicCategory('经典老歌', '经典老歌'),
        OpenMusicCategory('粤语经典', '粤语经典'),
        OpenMusicCategory('民谣吉他', '民谣吉他'),
        OpenMusicCategory('古风国风', '古风国风'),
        OpenMusicCategory('纯音乐钢琴', '纯音乐'),
        OpenMusicCategory('影视原声 OST', '影视原声'),
        OpenMusicCategory('摇滚经典', '摇滚经典'),
      ],
    ),
    OpenMusicSourceConfig(
      id: 'online_meting_charts',
      name: '开放音乐热歌榜',
      subtitle: '免输入即点即播 · 热歌榜 / 飙升榜 / 新歌榜 / 古典电音',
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
        OpenMusicCategory('71384707', '🎻 古典榜'),
        OpenMusicCategory('1978921795', '🎧 电音榜'),
        OpenMusicCategory('2809513713', '🌍 欧美热歌'),
        OpenMusicCategory('71385702', '🌸 ACG动漫'),
      ],
    ),
    OpenMusicSourceConfig(
      id: 'online_radiobrowser',
      name: 'Radio Browser 全球开源电台',
      subtitle: '社区开源 40,000+ 音乐台 · 含 FLAC 无损台与华语音乐台',
      badge: '开源电台',
      protocol: OpenMusicSourceProtocol.radioBrowser,
      baseUrl: 'https://de1.api.radio-browser.info',
      isLiveRadio: true,
      categories: [
        OpenMusicCategory('flac', '🏆 无损 FLAC 台'),
        OpenMusicCategory('chinese', '🇨🇳 华语电台'),
        OpenMusicCategory('jazz', '🎷 爵士 Jazz'),
        OpenMusicCategory('classical', '🎹 古典交响'),
        OpenMusicCategory('lofi', '☕ Lo-Fi 轻音'),
        OpenMusicCategory('chillout', '🌙 Chillout'),
        OpenMusicCategory('pop', '🎤 流行热歌'),
        OpenMusicCategory('rock', '🎸 经典摇滚'),
      ],
    ),
    OpenMusicSourceConfig(
      id: 'online_somafm',
      name: 'SomaFM 独立无广告音乐台',
      subtitle: '旧金山公益无广告 Hi-Fi 电台 · Chill / Ambient / Jazz / Synth',
      badge: '无广告电台',
      protocol: OpenMusicSourceProtocol.somaFm,
      baseUrl: 'https://somafm.com/channels.json',
      isLiveRadio: true,
      categories: [
        OpenMusicCategory('all', '✨ 热门频道'),
        OpenMusicCategory('ambient', '🌌 环境冥想'),
        OpenMusicCategory('electronica', '🎛️ 电子律动'),
        OpenMusicCategory('jazz', '🎷 爵士 Lounge'),
        OpenMusicCategory('indie', '🎸 独立摇滚'),
      ],
    ),
    OpenMusicSourceConfig(
      id: 'online_archive',
      name: 'Archive.org 开源无损馆',
      subtitle: '互联网档案馆公共版权无损 FLAC / MP3 · 古典/钢琴/现场',
      badge: '开源馆藏',
      protocol: OpenMusicSourceProtocol.internetArchive,
      baseUrl: 'https://archive.org',
      categories: [
        OpenMusicCategory('piano', '🎹 钢琴独奏'),
        OpenMusicCategory('classical', '🎻 古典交响'),
        OpenMusicCategory('jazz', '🎷 爵士现场'),
        OpenMusicCategory('acoustic guitar', '🎸 原声吉他'),
        OpenMusicCategory('ambient', '🌿 环境纯音'),
      ],
    ),
    OpenMusicSourceConfig(
      id: 'online_hearthis',
      name: 'HearThis 独立电音社区',
      subtitle: '全球独立音乐人与 DJ 直连流媒体 · 免登录高清直放',
      badge: '独立社区',
      protocol: OpenMusicSourceProtocol.hearThis,
      baseUrl: 'https://api-v2.hearthis.at',
      categories: [
        OpenMusicCategory('popular', '🔥 热门精选'),
        OpenMusicCategory('new', '✨ 最新上传'),
        OpenMusicCategory('chillout', '☕ Chillout'),
        OpenMusicCategory('ambient', '🌌 Ambient'),
        OpenMusicCategory('house', '🎧 House'),
        OpenMusicCategory('acoustic', '🎸 Acoustic'),
      ],
    ),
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
  }

  List<OpenMusicSourceConfig> _customSources = [];
  bool _loaded = false;
  List<dynamic>? _cachedSomaChannels;
  DateTime _cachedSomaAt = DateTime.fromMillisecondsSinceEpoch(0);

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
          _customSources = decoded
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
    Duration timeout = const Duration(seconds: 10),
  }) async {
    if (customHttpGetText != null) {
      return await customHttpGetText!(uri, headers: headers);
    }
    final client = HttpClient()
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

  // ===========================================================================
  // 1. Category / Chart Discovery & Keyword Search
  // ===========================================================================

  Future<List<FileEntry>> browseCategory({
    required OpenMusicSourceConfig source,
    required String categoryId,
    int limit = 35,
  }) async {
    await ensureInitialized();
    switch (source.protocol) {
      case OpenMusicSourceProtocol.gdStudio:
        return searchSource(source: source, query: categoryId, limit: limit);
      case OpenMusicSourceProtocol.metingChart:
        return _fetchMetingPlaylistTracks(
          source: source,
          playlistId: categoryId,
          limit: limit,
        );
      case OpenMusicSourceProtocol.radioBrowser:
        return _browseRadioBrowserCategory(
          source: source,
          categoryId: categoryId,
          limit: limit,
        );
      case OpenMusicSourceProtocol.somaFm:
        return _fetchSomaFmChannels(
          source: source,
          genreFilter: categoryId,
        );
      case OpenMusicSourceProtocol.internetArchive:
        return _searchInternetArchiveAudio(
          source: source,
          query: categoryId,
          limit: min(limit, 24),
        );
      case OpenMusicSourceProtocol.hearThis:
        if (categoryId == 'popular' || categoryId == 'new') {
          return _fetchHearThisFeed(
            source: source,
            feedType: categoryId == 'new' ? '' : 'popular',
            limit: limit,
          );
        }
        return _searchHearThis(
          source: source,
          query: categoryId,
          limit: limit,
        );
      case OpenMusicSourceProtocol.customMeting:
        return searchSource(source: source, query: categoryId, limit: limit);
      case OpenMusicSourceProtocol.openSubsonic:
        return _browseOpenSubsonic(
          source: source,
          mode: categoryId,
          limit: limit,
        );
      case OpenMusicSourceProtocol.customPlaylistUrl:
        return _fetchCustomPlaylistUrl(source: source);
    }
  }

  Future<List<FileEntry>> searchSource({
    required OpenMusicSourceConfig source,
    required String query,
    int limit = 30,
  }) async {
    await ensureInitialized();
    final q = query.trim();
    if (q.isEmpty) {
      final firstCat = source.categories.firstOrNull?.id ?? 'popular';
      return browseCategory(source: source, categoryId: firstCat, limit: limit);
    }

    switch (source.protocol) {
      case OpenMusicSourceProtocol.gdStudio:
        return _searchGdStudioWithFallback(
          source: source,
          query: q,
          limit: limit,
        );
      case OpenMusicSourceProtocol.metingChart:
        // Search via NetEase/Meting when typing a query on the chart tab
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
        );
      case OpenMusicSourceProtocol.radioBrowser:
        return _searchRadioBrowser(source: source, query: q, limit: limit);
      case OpenMusicSourceProtocol.somaFm:
        final all = await _fetchSomaFmChannels(source: source, genreFilter: 'all');
        final lower = q.toLowerCase();
        return all
            .where((e) =>
                e.name.toLowerCase().contains(lower) ||
                e.path.toLowerCase().contains(lower))
            .toList();
      case OpenMusicSourceProtocol.internetArchive:
        return _searchInternetArchiveAudio(
          source: source,
          query: q,
          limit: min(limit, 24),
        );
      case OpenMusicSourceProtocol.hearThis:
        return _searchHearThis(source: source, query: q, limit: limit);
      case OpenMusicSourceProtocol.customMeting:
        return _searchCustomMeting(source: source, query: q, limit: limit);
      case OpenMusicSourceProtocol.openSubsonic:
        return _searchOpenSubsonic(source: source, query: q, limit: limit);
      case OpenMusicSourceProtocol.customPlaylistUrl:
        final all = await _fetchCustomPlaylistUrl(source: source);
        final lower = q.toLowerCase();
        return all.where((e) => e.name.toLowerCase().contains(lower)).toList();
    }
  }

  /// Aggregated fast parallel search across the primary online open music sources!
  Future<List<FileEntry>> searchAllOnlineSources({
    required String query,
    int perSourceLimit = 15,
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
  // 2. Provider Implementations
  // ===========================================================================

  Future<List<FileEntry>> _searchGdStudioWithFallback({
    required OpenMusicSourceConfig source,
    required String query,
    required int limit,
  }) async {
    final server = source.serverParam.isEmpty ? 'netease' : source.serverParam;
    try {
      final uri = Uri.parse(source.baseUrl).replace(
        queryParameters: {
          'types': 'search',
          'source': server,
          'name': query,
          'count': '$limit',
          'pages': '1',
        },
      );
      final body = await _httpGetText(uri);
      final decoded = jsonDecode(body);
      if (decoded is List && decoded.isNotEmpty) {
        final entries = <FileEntry>[];
        for (final item in decoded) {
          if (item is! Map) continue;
          final id = (item['url_id'] ?? item['id'] ?? '').toString().trim();
          final title = (item['name'] ?? '').toString().trim();
          if (id.isEmpty || title.isEmpty) continue;
          final rawArtist = item['artist'];
          final artist = rawArtist is List
              ? rawArtist.map((e) => e.toString().trim()).where((s) => s.isNotEmpty).join(' / ')
              : (rawArtist ?? '').toString().trim();
          final album = (item['album'] ?? '').toString().trim();
          final picId = (item['pic_id'] ?? '').toString().trim();
          final lyricId = (item['lyric_id'] ?? id).toString().trim();
          final ext = server == 'joox' ? '.flac' : '.mp3';
          final displayName = artist.isNotEmpty
              ? '$artist - $title$ext'
              : '$title$ext';
          final resolverUri = Uri(
            scheme: 'online',
            host: 'gdstudio',
            pathSegments: [server, id],
            queryParameters: {
              if (lyricId.isNotEmpty) 'lyric_id': lyricId,
              if (picId.isNotEmpty) 'pic_id': picId,
              if (album.isNotEmpty) 'album': album,
            },
          ).toString();
          final thumb = picId.isNotEmpty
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
        if (entries.isNotEmpty) return entries;
      }
    } catch (_) {}

    // Automatic fallback for NetEase if GDStudio is unreachable
    if (server == 'netease') {
      return _searchNetEaseDirectWeb(
        mountId: source.id,
        query: query,
        limit: limit,
      );
    }
    return const [];
  }

  Future<List<FileEntry>> _searchNetEaseDirectWeb({
    required String mountId,
    required String query,
    required int limit,
  }) async {
    final uri = Uri.https('music.163.com', '/api/search/get/web', {
      's': query,
      'type': '1',
      'offset': '0',
      'limit': '$limit',
    });
    final body = await _httpGetText(
      uri,
      headers: const {'Referer': 'https://music.163.com/'},
    );
    final decoded = jsonDecode(body);
    final songs = (decoded is Map &&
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
      final artist = artistsRaw is List
          ? artistsRaw
              .whereType<Map>()
              .map((a) => (a['name'] ?? '').toString().trim())
              .where((n) => n.isNotEmpty)
              .join(' / ')
          : '';
      final albumMap = s['album'];
      final album =
          albumMap is Map ? (albumMap['name'] ?? '').toString().trim() : '';
      final cover = albumMap is Map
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
          rawDownloadUrl: 'online://netease/$id',
          thumbUrl: cover,
        ),
      );
    }
    return out;
  }

  Future<List<FileEntry>> _fetchMetingPlaylistTracks({
    required OpenMusicSourceConfig source,
    required String playlistId,
    required int limit,
  }) async {
    try {
      final base = source.baseUrl.isEmpty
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
        for (final item in decoded.take(limit)) {
          if (item is! Map) continue;
          final title = (item['name'] ?? item['title'] ?? '').toString().trim();
          final artist =
              (item['artist'] ?? item['author'] ?? '').toString().trim();
          final streamUrl = (item['url'] ?? '').toString().trim();
          if (title.isEmpty || streamUrl.isEmpty) continue;
          final pic = (item['pic'] ?? '').toString().trim();
          final lrc = (item['lrc'] ?? '').toString().trim();
          // Extract song id if present for multi-mirror failover
          final parsedStream = Uri.tryParse(streamUrl);
          final songId = parsedStream?.queryParameters['id'] ?? '';
          final resolver = songId.isNotEmpty
              ? Uri(
                  scheme: 'online',
                  host: 'netease',
                  pathSegments: [songId],
                  queryParameters: {
                    'meting_url': streamUrl,
                    if (lrc.isNotEmpty) 'lrc_url': lrc,
                  },
                ).toString()
              : streamUrl;
          final displayName =
              artist.isNotEmpty ? '$artist - $title.mp3' : '$title.mp3';
          out.add(
            FileEntry(
              name: displayName,
              path: 'chart::$playlistId::${songId.isNotEmpty ? songId : out.length}',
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
        if (out.isNotEmpty) return out;
      }
    } catch (_) {}

    // Fallback: direct NetEase playlist detail API
    try {
      final uri = Uri.https('music.163.com', '/api/playlist/detail', {
        'id': playlistId,
      });
      final body = await _httpGetText(
        uri,
        headers: const {'Referer': 'https://music.163.com/'},
      );
      final decoded = jsonDecode(body);
      final tracks = (decoded is Map &&
              decoded['result'] is Map &&
              decoded['result']['tracks'] is List)
          ? decoded['result']['tracks'] as List
          : const [];
      final out = <FileEntry>[];
      for (final s in tracks.take(limit)) {
        if (s is! Map) continue;
        final id = (s['id'] ?? '').toString().trim();
        final title = (s['name'] ?? '').toString().trim();
        if (id.isEmpty || title.isEmpty) continue;
        final artistsRaw = s['artists'];
        final artist = artistsRaw is List
            ? artistsRaw
                .whereType<Map>()
                .map((a) => (a['name'] ?? '').toString().trim())
                .where((n) => n.isNotEmpty)
                .join(' / ')
            : '';
        final albumMap = s['album'];
        final cover = albumMap is Map
            ? (albumMap['picUrl'] ?? '').toString().trim()
            : '';
        final displayName =
            artist.isNotEmpty ? '$artist - $title.mp3' : '$title.mp3';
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
            rawDownloadUrl: 'online://netease/$id',
            thumbUrl: cover,
          ),
        );
      }
      return out;
    } catch (_) {
      return const [];
    }
  }

  Future<List<FileEntry>> _browseRadioBrowserCategory({
    required OpenMusicSourceConfig source,
    required String categoryId,
    required int limit,
  }) async {
    final params = <String, String>{
      'limit': '$limit',
      'hidebroken': 'true',
      'order': 'clickcount',
      'reverse': 'true',
    };
    if (categoryId == 'flac') {
      params['codec'] = 'FLAC';
    } else if (categoryId == 'chinese') {
      params['language'] = 'chinese';
    } else {
      params['tag'] = categoryId;
    }
    return _queryRadioBrowserStations(
      source: source,
      queryParameters: params,
    );
  }

  Future<List<FileEntry>> _searchRadioBrowser({
    required OpenMusicSourceConfig source,
    required String query,
    required int limit,
  }) async {
    return _queryRadioBrowserStations(
      source: source,
      queryParameters: {
        'name': query,
        'limit': '$limit',
        'hidebroken': 'true',
        'order': 'clickcount',
        'reverse': 'true',
      },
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
        final uri =
            Uri.https(host, '/json/stations/search', queryParameters);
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
          final ext = codec.contains('FLAC')
              ? '.flac'
              : (codec.contains('AAC')
                  ? '.aac'
                  : (codec.contains('OGG') ? '.ogg' : '.mp3'));
          final tag = [
            if (country.isNotEmpty) country,
            if (bitrate > 0) '${bitrate}k',
          ].join(' ');
          final cleanStation = rawName.replaceAll(RegExp(r'\s+'), ' ');
          final displayName = tag.isNotEmpty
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

  Future<List<FileEntry>> _fetchSomaFmChannels({
    required OpenMusicSourceConfig source,
    required String genreFilter,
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
    final out = <FileEntry>[];
    for (final ch in channels) {
      if (ch is! Map) continue;
      final id = (ch['id'] ?? '').toString().trim();
      final title = (ch['title'] ?? '').toString().trim();
      final desc = (ch['description'] ?? '').toString().trim();
      final genre = (ch['genre'] ?? '').toString().trim();
      if (id.isEmpty || title.isEmpty) continue;
      if (filter.isNotEmpty && filter != 'all') {
        final gLower = '$genre $desc $title'.toLowerCase();
        if (!gLower.contains(filter)) continue;
      }
      final cover =
          (ch['xlimage'] ?? ch['largeimage'] ?? ch['image'] ?? '')
              .toString()
              .trim();
      // SomaFM official direct Icecast MP3 stream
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
    }
    return out;
  }

  Future<List<FileEntry>> _searchInternetArchiveAudio({
    required OpenMusicSourceConfig source,
    required String query,
    required int limit,
  }) async {
    final advQuery =
        'mediatype:audio AND (format:FLAC OR format:"VBR MP3") AND ($query) AND NOT access-restricted-item:true';
    final uri = Uri.https('archive.org', '/advancedsearch.php', {
      'q': advQuery,
      'fl[]': ['identifier', 'title', 'creator', 'format'],
      'sort[]': 'downloads desc',
      'rows': '$limit',
      'page': '1',
      'output': 'json',
    });
    final body = await _httpGetText(uri);
    final decoded = jsonDecode(body);
    final docs = (decoded is Map &&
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
      final creator = rawCreator is List
          ? rawCreator.firstOrNull?.toString().trim() ?? ''
          : (rawCreator ?? '').toString().trim();
      final rawFormats = doc['format'];
      final hasFlac = rawFormats is List &&
          rawFormats.any((f) => f.toString().toUpperCase().contains('FLAC'));
      final ext = hasFlac ? '.flac' : '.mp3';
      final displayName = creator.isNotEmpty
          ? '$creator - $title$ext'
          : '$title$ext';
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
    return out;
  }

  Future<List<FileEntry>> _fetchHearThisFeed({
    required OpenMusicSourceConfig source,
    required String feedType,
    required int limit,
  }) async {
    final uri = Uri.https('api-v2.hearthis.at', '/feed/', {
      if (feedType.isNotEmpty) 'type': feedType,
      'page': '1',
      'count': '$limit',
    });
    final body = await _httpGetText(uri);
    return _parseHearThisTracks(source.id, body);
  }

  Future<List<FileEntry>> _searchHearThis({
    required OpenMusicSourceConfig source,
    required String query,
    required int limit,
  }) async {
    final uri = Uri.https('api-v2.hearthis.at', '/search', {
      't': query,
      'page': '1',
      'count': '$limit',
    });
    final body = await _httpGetText(uri);
    return _parseHearThisTracks(source.id, body);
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
      final artist = userMap is Map
          ? (userMap['username'] ?? '').toString().trim()
          : '';
      final genre = (item['genre'] ?? '').toString().trim();
      final thumb = (item['artwork_url'] ?? item['thumb'] ?? '').toString().trim();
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

  Future<List<FileEntry>> _searchCustomMeting({
    required OpenMusicSourceConfig source,
    required String query,
    required int limit,
  }) async {
    final base = source.baseUrl.trim();
    if (base.isEmpty) return const [];
    final server = source.serverParam.isEmpty ? 'netease' : source.serverParam;

    // Support both GDStudio style (`types=search&source=...&name=...`) and standard Meting (`type=search&server=...&id=...`)
    if (base.contains('api.php') || base.contains('gdstudio')) {
      return _searchGdStudioWithFallback(
        source: source,
        query: query,
        limit: limit,
      );
    }

    final uri = Uri.parse(base).replace(
      queryParameters: {
        'server': server,
        'type': 'search',
        'id': query,
        'keyword': query,
      },
    );
    final body = await _httpGetText(uri);
    final decoded = jsonDecode(body);
    if (decoded is! List) return const [];
    final out = <FileEntry>[];
    for (final item in decoded.take(limit)) {
      if (item is! Map) continue;
      final title = (item['name'] ?? item['title'] ?? '').toString().trim();
      final artist = (item['artist'] ?? item['author'] ?? '').toString().trim();
      final url = (item['url'] ?? '').toString().trim();
      final id = (item['url_id'] ?? item['id'] ?? '').toString().trim();
      if (title.isEmpty || (url.isEmpty && id.isEmpty)) continue;
      final effectiveUrl = url.isNotEmpty
          ? url
          : Uri.parse(base).replace(
              queryParameters: {
                'server': server,
                'type': 'url',
                'id': id,
              },
            ).toString();
      final pic = (item['pic'] ?? '').toString().trim();
      final displayName =
          artist.isNotEmpty ? '$artist - $title.mp3' : '$title.mp3';
      out.add(
        FileEntry(
          name: displayName,
          path: 'custom_meting::${source.id}::${id.isNotEmpty ? id : out.length}',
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
    return out;
  }

  Map<String, String> _subsonicAuthParams(OpenMusicSourceConfig source) {
    final saltChars = 'abcdefghijklmnopqrstuvwxyz0123456789';
    final rng = Random();
    final salt = List.generate(
      8,
      (_) => saltChars[rng.nextInt(saltChars.length)],
    ).join();
    final token = md5.convert(utf8.encode('${source.password}$salt')).toString();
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
  }) async {
    final base = _cleanBase(source.baseUrl);
    final auth = _subsonicAuthParams(source);
    if (mode == 'newest' || mode == 'frequent') {
      final albumUri = Uri.parse('$base/rest/getAlbumList2.view').replace(
        queryParameters: {
          ...auth,
          'type': mode,
          'size': '8',
        },
      );
      final body = await _httpGetText(albumUri);
      final decoded = jsonDecode(body);
      final resp = decoded is Map ? decoded['subsonic-response'] : null;
      final albums = (resp is Map &&
              resp['albumList2'] is Map &&
              resp['albumList2']['album'] is List)
          ? resp['albumList2']['album'] as List
          : const [];
      final tracks = <FileEntry>[];
      for (final alb in albums.take(4)) {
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
          final songs = (dResp is Map &&
                  dResp['album'] is Map &&
                  dResp['album']['song'] is List)
              ? dResp['album']['song'] as List
              : const [];
          tracks.addAll(_parseSubsonicSongs(source, songs));
        } catch (_) {}
      }
      if (tracks.isNotEmpty) return tracks.take(limit).toList();
    }

    final uri = Uri.parse('$base/rest/getRandomSongs.view').replace(
      queryParameters: {
        ...auth,
        'size': '$limit',
      },
    );
    final body = await _httpGetText(uri);
    final decoded = jsonDecode(body);
    final resp = decoded is Map ? decoded['subsonic-response'] : null;
    final songs = (resp is Map &&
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
  }) async {
    final base = _cleanBase(source.baseUrl);
    final uri = Uri.parse('$base/rest/search3.view').replace(
      queryParameters: {
        ..._subsonicAuthParams(source),
        'query': query,
        'songCount': '$limit',
        'albumCount': '0',
        'artistCount': '0',
      },
    );
    final body = await _httpGetText(uri);
    final decoded = jsonDecode(body);
    final resp = decoded is Map ? decoded['subsonic-response'] : null;
    final songs = (resp is Map &&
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

    // 1. JSON array (Meting/APlayer style `[{"name":"...","artist":"...","url":"..."}]`)
    if (trimmed.startsWith('[') || trimmed.startsWith('{')) {
      try {
        final decoded = jsonDecode(trimmed);
        final list = decoded is List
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

    // 2. Standard M3U / M3U8 audio playlist (`#EXTINF:-1,Artist - Title` + URL)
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
        final title = pendingTitle.isNotEmpty
            ? pendingTitle
            : '在线曲目 ${out.length + 1}';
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
      case 'gdstudio':
        final segs = uri.pathSegments;
        final server = segs.isNotEmpty ? segs[0] : 'netease';
        final songId = segs.length > 1 ? segs[1] : '';
        // Try lossless 999 -> 320 -> fallback
        for (final br in const ['999', '320']) {
          try {
            final apiUri =
                Uri.https('music-api.gdstudio.xyz', '/api.php', {
              'types': 'url',
              'source': server,
              'id': songId,
              'br': br,
            });
            final body = await _httpGetText(apiUri);
            final decoded = jsonDecode(body);
            if (decoded is Map) {
              final resolvedUrl = (decoded['url'] ?? '').toString().trim();
              if (resolvedUrl.startsWith('http')) {
                final realBr = decoded['br']?.toString() ?? '';
                final qualityNote = resolvedUrl.toLowerCase().contains('.flac')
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
          } catch (_) {}
        }
        if (server == 'netease' && songId.isNotEmpty) {
          return _resolveNetEaseFallbackStream(songId, label);
        }
        throw Exception('该曲目暂无可用在线直链，请尝试切换其他音源');

      case 'netease':
        final songId = uri.pathSegments.firstOrNull ?? '';
        final metingHint = uri.queryParameters['meting_url'] ?? '';
        // 1. Try GDStudio high-bitrate first
        if (songId.isNotEmpty) {
          try {
            final apiUri =
                Uri.https('music-api.gdstudio.xyz', '/api.php', {
              'types': 'url',
              'source': 'netease',
              'id': songId,
              'br': '999',
            });
            final body = await _httpGetText(apiUri);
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
          } catch (_) {}
        }
        if (metingHint.startsWith('http')) {
          return (
            url: metingHint,
            headers: const {'User-Agent': defaultUserAgent},
            subtitle: '$label · Meting 直连',
          );
        }
        return _resolveNetEaseFallbackStream(songId, label);

      case 'archive':
        final identifier = uri.pathSegments.firstOrNull ?? '';
        final metaUri =
            Uri.https('archive.org', '/metadata/$identifier');
        final body = await _httpGetText(metaUri);
        final decoded = jsonDecode(body);
        final files = (decoded is Map && decoded['files'] is List)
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
        final encodedFile =
            chosen.split('/').map(Uri.encodeComponent).join('/');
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
        final streamUri = Uri.parse('$base/rest/stream.view').replace(
          queryParameters: {
            ..._subsonicAuthParams(src),
            'id': songId,
          },
        );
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
    final normalizedThumb =
        rawThumb.replaceFirst('online_pic://', 'online-pic://');
    if (normalizedThumb.startsWith('online-pic://')) {
      final uri = Uri.tryParse(normalizedThumb);
      if (uri == null) return null;
      if (uri.host == 'gdstudio' && uri.pathSegments.length >= 2) {
        final server = uri.pathSegments[0];
        final picId = Uri.decodeComponent(uri.pathSegments[1]);
        try {
          final apiUri = Uri.https('music-api.gdstudio.xyz', '/api.php', {
            'types': 'pic',
            'source': server,
            'id': picId,
            'size': '500',
          });
          final body = await _httpGetText(apiUri);
          final decoded = jsonDecode(body);
          if (decoded is Map) {
            final u = (decoded['url'] ?? '').toString().trim();
            if (u.startsWith('http')) return u;
          }
        } catch (_) {}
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

    if (uri.host == 'gdstudio' && uri.pathSegments.length >= 2) {
      final server = uri.pathSegments[0];
      final lyricId = uri.queryParameters['lyric_id'] ?? uri.pathSegments[1];
      if (lyricId.isEmpty) return null;
      try {
        final apiUri = Uri.https('music-api.gdstudio.xyz', '/api.php', {
          'types': 'lyric',
          'source': server,
          'id': lyricId,
        });
        final body = await _httpGetText(apiUri);
        final decoded = jsonDecode(body);
        if (decoded is Map) {
          final lrc = (decoded['lyric'] ?? '').toString().trim();
          if (lrc.isNotEmpty) return lrc;
        }
      } catch (_) {}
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
}
