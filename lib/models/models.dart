import 'dart:convert';
import 'dart:typed_data';

enum AuthMode {
  password,
  token,
  none,
}

class ServerConfig {
  final String baseUrl;
  final AuthMode authMode;
  final String secret;
  final bool preferDirectPlayback;

  const ServerConfig({
    this.baseUrl = 'https://jp2.linsionwinwin.top:8081',
    this.authMode = AuthMode.password,
    this.secret = '',
    this.preferDirectPlayback = true,
  });

  String get normalizedBaseUrl {
    var trimmed = baseUrl.trim();
    while (trimmed.endsWith('/')) {
      trimmed = trimmed.substring(0, trimmed.length - 1);
    }
    return trimmed;
  }

  ServerConfig copyWith({
    String? baseUrl,
    AuthMode? authMode,
    String? secret,
    bool? preferDirectPlayback,
  }) {
    return ServerConfig(
      baseUrl: baseUrl ?? this.baseUrl,
      authMode: authMode ?? this.authMode,
      secret: secret ?? this.secret,
      preferDirectPlayback: preferDirectPlayback ?? this.preferDirectPlayback,
    );
  }

  Map<String, dynamic> toJson() => {
        'baseUrl': baseUrl,
        'authMode': authMode.name,
        'secret': secret,
        'preferDirectPlayback': preferDirectPlayback,
      };

  factory ServerConfig.fromJson(Map<String, dynamic> json) {
    final modeStr = (json['authMode'] ?? 'password').toString();
    final mode = AuthMode.values.firstWhere(
      (e) => e.name == modeStr,
      orElse: () => AuthMode.password,
    );
    return ServerConfig(
      baseUrl: (json['baseUrl'] ?? 'https://jp2.linsionwinwin.top:8081').toString(),
      authMode: mode,
      secret: (json['secret'] ?? '').toString(),
      preferDirectPlayback: json['preferDirectPlayback'] != false,
    );
  }
}

class VodSource {
  final String id; // e.g., "custom_0" or "tvbox_0_10"
  final String name;
  final String api;
  final bool isTvBox;
  final int customIndex;
  final int tvboxType;
  final int tvboxSiteIndex;
  final int tvboxSourceIndex;
  final String tvboxSourceName;
  final bool searchable;

  const VodSource({
    required this.id,
    required this.name,
    required this.api,
    this.isTvBox = false,
    this.customIndex = 0,
    this.tvboxType = 1,
    this.tvboxSiteIndex = -1,
    this.tvboxSourceIndex = -1,
    this.tvboxSourceName = '',
    this.searchable = true,
  });

  String get displayName {
    if (isTvBox && tvboxSourceName.isNotEmpty) {
      return '$name ($tvboxSourceName)';
    }
    return name;
  }

  String get groupLabel => isTvBox ? (tvboxSourceName.isNotEmpty ? 'TVBox · $tvboxSourceName' : 'TVBox 聚合') : '资源站';

  Map<String, String> toQueryParameters() {
    if (isTvBox) {
      return {
        'api': api,
        'tvbox_type': tvboxType.toString(),
        'tvbox_site': tvboxSiteIndex.toString(),
        'tvbox_source': tvboxSourceIndex.toString(),
      };
    }
    return {
      'src': customIndex.toString(),
    };
  }

  /// Key used by `/api/tvbox/library` (`custom_0` or `tvbox_10`)
  String get librarySourceKey {
    if (isTvBox) {
      return 'tvbox_$tvboxSiteIndex';
    }
    return 'custom_$customIndex';
  }
}

class VodCategory {
  final String typeId;
  final String typeName;

  const VodCategory({
    required this.typeId,
    required this.typeName,
  });

  factory VodCategory.fromJson(Map<String, dynamic> json) {
    final rawId = json['type_id'] ?? json['id'] ?? json['tid'] ?? '';
    final rawName =
        json['type_name'] ?? json['name'] ?? json['title'] ?? '未分类';
    var idStr = rawId.toString().trim();
    if (idStr.toLowerCase() == 'null') idStr = '';
    return VodCategory(
      typeId: idStr,
      typeName: rawName.toString().trim(),
    );
  }
}

class VodItem {
  final String vodId;
  final String vodName;
  final String vodPic;
  final String vodRemarks;
  final String vodYear;
  final String typeName;
  final String vodClass;
  final VodSource? source;

  const VodItem({
    required this.vodId,
    required this.vodName,
    this.vodPic = '',
    this.vodRemarks = '',
    this.vodYear = '',
    this.typeName = '',
    this.vodClass = '',
    this.source,
  });

  bool get isAlistDirectory => vodId.startsWith('alistdir:');

  /// True when a TVBox recommendation spider (e.g. `csp_DouDouGuard`) returns an
  /// item without a direct `vod_id` that should jump to aggregated search by title.
  bool get isSearchJumpItem => vodId.startsWith('msearch:');

  VodItem withSource(VodSource src) => VodItem(
        vodId: vodId,
        vodName: vodName,
        vodPic: vodPic,
        vodRemarks: vodRemarks,
        vodYear: vodYear,
        typeName: typeName,
        vodClass: vodClass,
        source: src,
      );

  factory VodItem.fromJson(Map<String, dynamic> json, {VodSource? source}) {
    final rawIdObj = json['vod_id'] ?? json['id'];
    var rawId = rawIdObj == null ? '' : rawIdObj.toString().trim();
    if (rawId.toLowerCase() == 'null') {
      rawId = '';
    }
    final rawNameObj = json['vod_name'] ?? json['name'] ?? json['title'];
    final vodName = (rawNameObj ?? '未知视频').toString().trim();
    if (rawId.isEmpty && vodName.isNotEmpty && vodName != '未知视频') {
      rawId = 'msearch:$vodName';
    }
    return VodItem(
      vodId: rawId,
      vodName: vodName,
      vodPic: (json['vod_pic'] ?? json['pic'] ?? '').toString().trim(),
      vodRemarks:
          (json['vod_remarks'] ?? json['remarks'] ?? '').toString().trim(),
      vodYear: (json['vod_year'] ?? json['year'] ?? '').toString().trim(),
      typeName: (json['type_name'] ?? '').toString().trim(),
      vodClass: (json['vod_class'] ?? '').toString().trim(),
      source: source,
    );
  }
}

class VodListResponse {
  final int page;
  final int pageCount;
  final int total;
  final List<VodCategory> categories;
  final List<VodItem> items;
  final String? resolvedTypeId;

  const VodListResponse({
    required this.page,
    required this.pageCount,
    required this.total,
    required this.categories,
    required this.items,
    this.resolvedTypeId,
  });

  VodListResponse copyWith({
    int? page,
    int? pageCount,
    int? total,
    List<VodCategory>? categories,
    List<VodItem>? items,
    String? resolvedTypeId,
  }) {
    return VodListResponse(
      page: page ?? this.page,
      pageCount: pageCount ?? this.pageCount,
      total: total ?? this.total,
      categories: categories ?? this.categories,
      items: items ?? this.items,
      resolvedTypeId: resolvedTypeId ?? this.resolvedTypeId,
    );
  }

  factory VodListResponse.fromJson(
    Map<String, dynamic> json, {
    VodSource? source,
  }) {
    final rawClass = json['class'] ?? json['categories'] ?? json['typelist'];
    final categories = <VodCategory>[];
    final seenCatIds = <String>{};
    if (rawClass is List) {
      for (final c in rawClass) {
        if (c is Map<String, dynamic>) {
          final cat = VodCategory.fromJson(c);
          if (cat.typeId.isNotEmpty &&
              cat.typeName.isNotEmpty &&
              seenCatIds.add(cat.typeId)) {
            categories.add(cat);
          }
        }
      }
    }

    final rawList = json['list'];
    final items = <VodItem>[];
    if (rawList is List) {
      for (final item in rawList) {
        if (item is Map<String, dynamic>) {
          final parsed = VodItem.fromJson(item, source: source);
          if (parsed.vodId.isNotEmpty) {
            items.add(parsed);
          }
          // Fallback: if `class` was omitted or timed out on `ac=detail`,
          // synthesize categories from item `type_id` + `type_name`.
          if (rawClass == null || (rawClass is List && rawClass.isEmpty)) {
            final itemTypeId = (item['type_id'] ?? '').toString().trim();
            final itemTypeName = (item['type_name'] ?? '').toString().trim();
            if (itemTypeId.isNotEmpty &&
                itemTypeId.toLowerCase() != 'null' &&
                itemTypeName.isNotEmpty &&
                seenCatIds.add(itemTypeId)) {
              categories.add(
                VodCategory(typeId: itemTypeId, typeName: itemTypeName),
              );
            }
          }
        }
      }
    }

    final page = int.tryParse((json['page'] ?? json['pg'] ?? 1).toString()) ?? 1;
    final total =
        int.tryParse((json['total'] ?? items.length).toString()) ?? items.length;
    final rawPageCount =
        json['pagecount'] ?? json['page_count'] ?? json['totalpage'];
    int pageCount = int.tryParse((rawPageCount ?? '').toString()) ?? 0;

    if (pageCount <= 1) {
      if (total > items.length && items.isNotEmpty) {
        final limit =
            int.tryParse((json['limit'] ?? items.length).toString()) ??
                items.length;
        final safeLimit = limit > 0 ? limit : items.length;
        pageCount = ((total + safeLimit - 1) ~/ safeLimit).clamp(page, 9999);
      } else if (rawPageCount == null && items.length >= 15) {
        // Many TVBox spider sources omit `pagecount` when more pages exist
        pageCount = page + 1;
      } else if (pageCount <= 0) {
        pageCount = 1;
      }
    }

    return VodListResponse(
      page: page,
      pageCount: pageCount,
      total: total,
      categories: categories,
      items: items,
    );
  }
}

class Episode {
  final String title;
  final String rawUrl;
  final String groupName;
  final int index;

  const Episode({
    required this.title,
    required this.rawUrl,
    required this.groupName,
    required this.index,
  });
}

class PlayGroup {
  final String name;
  final List<Episode> episodes;

  const PlayGroup({
    required this.name,
    required this.episodes,
  });
}

class VodDetail {
  final String vodId;
  final String vodName;
  final String vodPic;
  final String typeName;
  final String vodYear;
  final String vodArea;
  final String vodRemarks;
  final String vodActor;
  final String vodDirector;
  final String vodContent;
  final List<PlayGroup> playGroups;

  const VodDetail({
    required this.vodId,
    required this.vodName,
    this.vodPic = '',
    this.typeName = '',
    this.vodYear = '',
    this.vodArea = '',
    this.vodRemarks = '',
    this.vodActor = '',
    this.vodDirector = '',
    this.vodContent = '',
    this.playGroups = const [],
  });

  static String _stripHtml(String input) {
    return input
        .replaceAll(RegExp(r'<[^>]*>'), '')
        .replaceAll('&nbsp;', ' ')
        .replaceAll('&amp;', '&')
        .replaceAll('&quot;', '"')
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .trim();
  }

  static String normalizeTvboxEpisodeUrl(String raw) {
    var u = raw.trim().replaceAll('&amp;', '&');
    if (u.startsWith('//') && u.length > 4) {
      u = 'https:$u';
    }
    return u;
  }

  static List<PlayGroup> parsePlayGroups(
    String playFrom,
    String playUrl, {
    String playNote = '',
  }) {
    if (playUrl.trim().isEmpty) return const [];
    final note = playNote.trim();
    final groupDelimiter =
        (!playUrl.contains(r'$$$') && note.isNotEmpty && playUrl.contains(note))
            ? note
            : r'$$$';
    final fromDelimiter = (!playFrom.contains(r'$$$') &&
            note.isNotEmpty &&
            playFrom.contains(note))
        ? note
        : r'$$$';
    final urlParts = playUrl.split(groupDelimiter);
    List<String> fromParts;
    if (playFrom.isEmpty) {
      fromParts = <String>['默认线路'];
    } else if (playFrom.contains(fromDelimiter)) {
      fromParts = playFrom.split(fromDelimiter).map((e) => e.trim()).toList();
    } else if (urlParts.length > 1 && playFrom.contains(',')) {
      fromParts = playFrom.split(',').map((e) => e.trim()).toList();
    } else if (urlParts.length > 1 && playFrom.contains('|')) {
      fromParts = playFrom.split('|').map((e) => e.trim()).toList();
    } else {
      fromParts = <String>[playFrom.trim()];
    }

    final groups = <PlayGroup>[];
    for (var i = 0; i < urlParts.length; i++) {
      final groupName = (i < fromParts.length && fromParts[i].isNotEmpty)
          ? fromParts[i]
          : '线路 ${i + 1}';
      final groupRaw = urlParts[i].trim();
      if (groupRaw.isEmpty) continue;

      final rawLines = groupRaw.contains('#')
          ? groupRaw.split('#')
          : groupRaw.split(RegExp(r'[\r\n]+'));
      final epStrings = <String>[];
      for (final item in rawLines) {
        final trimmedItem = item.trim();
        if (trimmedItem.isEmpty) continue;
        if (trimmedItem.contains('\n')) {
          epStrings.addAll(
            trimmedItem
                .split(RegExp(r'[\r\n]+'))
                .map((s) => s.trim())
                .where((s) => s.isNotEmpty),
          );
        } else {
          epStrings.add(trimmedItem);
        }
      }
      final episodes = <Episode>[];
      for (var j = 0; j < epStrings.length; j++) {
        final seg = epStrings[j].trim();
        if (seg.isEmpty) continue;
        final dollarIdx = seg.indexOf(r'$');
        final schemeIdx = seg.indexOf('://');
        final protoRelIdx = seg.indexOf('//');
        final effectiveSchemeIdx = schemeIdx >= 0
            ? schemeIdx
            : (protoRelIdx >= 0 ? protoRelIdx : -1);
        String title;
        String url;
        if (dollarIdx >= 0 &&
            (effectiveSchemeIdx < 0 || dollarIdx < effectiveSchemeIdx)) {
          title = seg.substring(0, dollarIdx).trim();
          url = normalizeTvboxEpisodeUrl(seg.substring(dollarIdx + 1));
        } else {
          title = '第 ${j + 1} 集';
          url = normalizeTvboxEpisodeUrl(seg);
        }
        if (title.isEmpty) title = '第 ${j + 1} 集';
        if (url.isNotEmpty) {
          episodes.add(
            Episode(
              title: title,
              rawUrl: url,
              groupName: groupName,
              index: episodes.length,
            ),
          );
        }
      }
      if (episodes.isNotEmpty) {
        groups.add(PlayGroup(name: groupName, episodes: episodes));
      }
    }

    // Prefer direct playable `.m3u8` / `.mp4` stream groups over HTML share-page wrappers (`/share/`)
    int scorePlayGroup(PlayGroup g) {
      if (g.episodes.isEmpty) return 0;
      final firstUrl = g.episodes.first.rawUrl.toLowerCase();
      final nameLower = g.name.toLowerCase();
      final isHtmlOrShare = firstUrl.contains('/share/') ||
          firstUrl.endsWith('.html') ||
          firstUrl.endsWith('.htm') ||
          firstUrl.endsWith('.shtml');
      if (firstUrl.contains('.m3u8') ||
          firstUrl.contains('.mp4') ||
          firstUrl.contains('.flv')) {
        return 4;
      }
      if (nameLower.contains('m3u8') && !isHtmlOrShare) {
        return 3;
      }
      if (!isHtmlOrShare) {
        return 2;
      }
      if (nameLower.contains('m3u8')) {
        return 1;
      }
      return 0;
    }

    groups.sort((a, b) => scorePlayGroup(b).compareTo(scorePlayGroup(a)));

    return groups;
  }

  static String _normalizePlayField(Object? raw) {
    if (raw == null) return '';
    if (raw is List) {
      return raw
          .map((item) {
            if (item is Map) {
              final name = (item['name'] ?? item['title'] ?? '').toString().trim();
              final url = (item['url'] ?? item['play_url'] ?? '').toString().trim();
              if (name.isNotEmpty && url.isNotEmpty) return '$name\$$url';
              return url.isNotEmpty ? url : name;
            }
            return item?.toString().trim() ?? '';
          })
          .where((s) => s.isNotEmpty)
          .join(r'$$$');
    }
    return raw.toString();
  }

  factory VodDetail.fromJson(Map<String, dynamic> json) {
    final playFrom =
        _normalizePlayField(json['vod_play_from'] ?? json['play_from']);
    final playUrl = _normalizePlayField(
      json['vod_play_url'] ?? json['vod_url'] ?? json['play_url'],
    );
    final playNote =
        (json['vod_play_note'] ?? json['play_note'] ?? '').toString().trim();
    final vodId = (json['vod_id'] ?? json['id'] ?? '').toString().trim();
    var groups = parsePlayGroups(playFrom, playUrl, playNote: playNote);
    if (groups.isEmpty &&
        (vodId.startsWith('http://') ||
            vodId.startsWith('https://') ||
            vodId.startsWith('push://'))) {
      groups = [
        PlayGroup(
          name: playFrom.trim().isNotEmpty ? playFrom.trim() : '默认线路',
          episodes: [
            Episode(
              title: '正片',
              rawUrl: vodId,
              groupName: playFrom.trim().isNotEmpty ? playFrom.trim() : '默认线路',
              index: 0,
            ),
          ],
        ),
      ];
    }
    return VodDetail(
      vodId: vodId,
      vodName: (json['vod_name'] ?? json['name'] ?? '未知视频').toString().trim(),
      vodPic: (json['vod_pic'] ?? json['pic'] ?? '').toString().trim(),
      typeName: (json['vod_type'] ?? json['type_name'] ?? '').toString().trim(),
      vodYear: (json['vod_year'] ?? '').toString().trim(),
      vodArea: (json['vod_area'] ?? '').toString().trim(),
      vodRemarks: (json['vod_remarks'] ?? '').toString().trim(),
      vodActor: (json['vod_actor'] ?? '').toString().trim(),
      vodDirector: (json['vod_director'] ?? '').toString().trim(),
      vodContent:
          _stripHtml((json['vod_content'] ?? json['vod_blurb'] ?? '').toString()),
      playGroups: groups,
    );
  }
}

class ResolvedPlayback {
  final String directUrl;
  final String proxyUrl;
  final String serverProxyUrl;
  final Map<String, String> headers;
  final String parseVia;
  final bool backendProxyPlayback;
  final int proxyBufferSeconds;

  const ResolvedPlayback({
    required this.directUrl,
    required this.proxyUrl,
    required this.serverProxyUrl,
    this.headers = const {},
    this.parseVia = '',
    this.backendProxyPlayback = false,
    this.proxyBufferSeconds = 120,
  });

  static void _putNormalizedHeader(
    Map<String, String> target,
    String rawKey,
    Object? rawValue,
  ) {
    if (rawValue == null) return;
    final k = rawKey.trim();
    final v = rawValue.toString().trim();
    if (k.isEmpty || v.isEmpty) return;
    final lower = k.toLowerCase();
    if (lower == 'user-agent' || lower == 'ua' || lower == 'user_agent' || lower == 'useragent') {
      target['User-Agent'] = v;
    } else if (lower == 'referer' || lower == 'referrer') {
      target['Referer'] = v;
    } else if (lower == 'origin') {
      target['Origin'] = v;
    } else if (lower == 'cookie') {
      target['Cookie'] = v;
    } else {
      target[k] = v;
    }
  }

  static void _mergeDynamicHeaders(
    Map<String, String> target,
    Object? rawHeader,
  ) {
    if (rawHeader == null) return;
    if (rawHeader is Map) {
      rawHeader.forEach((key, value) {
        if (key != null) {
          _putNormalizedHeader(target, key.toString(), value);
        }
      });
    } else if (rawHeader is String && rawHeader.trim().isNotEmpty) {
      final trimmed = rawHeader.trim();
      if (trimmed.startsWith('{')) {
        try {
          final decoded = jsonDecode(trimmed);
          if (decoded is Map) {
            decoded.forEach((key, value) {
              if (key != null) {
                _putNormalizedHeader(target, key.toString(), value);
              }
            });
            return;
          }
        } catch (_) {}
      }
      for (final line in trimmed.split(RegExp(r'[\r\n&]+'))) {
        final sep = line.contains(':') ? ':' : '=';
        final idx = line.indexOf(sep);
        if (idx > 0) {
          _putNormalizedHeader(
            target,
            line.substring(0, idx),
            line.substring(idx + 1),
          );
        }
      }
    }
  }

  static String _extractResolvedUrlField(Object? rawField) {
    if (rawField == null) return '';
    if (rawField is List) {
      for (final item in rawField) {
        if (item is Map) {
          final u = (item['url'] ?? item['direct_url'] ?? '').toString().trim();
          if (u.startsWith('http://') ||
              u.startsWith('https://') ||
              u.startsWith('//') ||
              u.startsWith('/')) {
            return VodDetail.normalizeTvboxEpisodeUrl(u);
          }
        } else if (item != null) {
          final s = item.toString().trim();
          if (s.startsWith('http://') ||
              s.startsWith('https://') ||
              s.startsWith('//') ||
              s.startsWith('/')) {
            return VodDetail.normalizeTvboxEpisodeUrl(s);
          }
        }
      }
      return rawField.isNotEmpty
          ? VodDetail.normalizeTvboxEpisodeUrl(rawField.first.toString())
          : '';
    }
    if (rawField is Map) {
      final inner = rawField['url'] ?? rawField['direct_url'] ?? '';
      return _extractResolvedUrlField(inner);
    }
    return VodDetail.normalizeTvboxEpisodeUrl(rawField.toString());
  }

  factory ResolvedPlayback.fromJson(Map<String, dynamic> json) {
    final headers = <String, String>{};
    _mergeDynamicHeaders(headers, json['header']);
    _mergeDynamicHeaders(headers, json['headers']);
    for (final k in const [
      'ua',
      'user-agent',
      'user_agent',
      'userAgent',
      'referer',
      'referrer',
      'origin',
      'cookie',
    ]) {
      if (json[k] != null) {
        _putNormalizedHeader(headers, k, json[k]);
      }
    }
    final cfg = json['player_config'];
    bool backendProxy = json['force_proxy'] == true;
    int bufferSec = 120;
    if (cfg is Map) {
      if (cfg['backend_proxy_playback'] == true) {
        backendProxy = true;
      }
      final b = int.tryParse((cfg['proxy_buffer_seconds'] ?? '120').toString());
      if (b != null && b > 0) bufferSec = b;
      _mergeDynamicHeaders(headers, cfg['header'] ?? cfg['headers']);
    }

    var directUrl = _extractResolvedUrlField(
      json['direct_url'] ?? json['url'] ?? json['play_url'],
    );
    if (directUrl.isEmpty && json['data'] is Map) {
      final dataMap = json['data'] as Map;
      directUrl = _extractResolvedUrlField(
        dataMap['direct_url'] ?? dataMap['url'] ?? dataMap['play_url'],
      );
      _mergeDynamicHeaders(headers, dataMap['header'] ?? dataMap['headers']);
    }

    return ResolvedPlayback(
      directUrl: directUrl,
      proxyUrl: (json['proxy_url'] ?? '').toString().trim(),
      serverProxyUrl:
          (json['server_proxy_url'] ?? json['proxy_url'] ?? '').toString().trim(),
      headers: headers,
      parseVia: (json['parse_via'] ?? '').toString(),
      backendProxyPlayback: backendProxy,
      proxyBufferSeconds: bufferSec,
    );
  }
}

class LibraryItem {
  final String source;
  final String vodId;
  final String title;
  final String poster;
  final String remark;
  final String episode;
  final String line;
  final double position;
  final double duration;
  final int updated;

  const LibraryItem({
    required this.source,
    required this.vodId,
    required this.title,
    this.poster = '',
    this.remark = '',
    this.episode = '',
    this.line = '',
    this.position = 0,
    this.duration = 0,
    this.updated = 0,
  });

  factory LibraryItem.fromJson(Map<String, dynamic> json) {
    return LibraryItem(
      source: (json['source'] ?? '').toString(),
      vodId: (json['vod_id'] ?? '').toString(),
      title: (json['title'] ?? '').toString(),
      poster: (json['poster'] ?? '').toString(),
      remark: (json['remark'] ?? '').toString(),
      episode: (json['episode'] ?? '').toString(),
      line: (json['line'] ?? '').toString(),
      position: double.tryParse((json['position'] ?? 0).toString()) ?? 0,
      duration: double.tryParse((json['duration'] ?? 0).toString()) ?? 0,
      updated: int.tryParse((json['updated'] ?? 0).toString()) ?? 0,
    );
  }

  Map<String, dynamic> toJson() => {
        'source': source,
        'vod_id': vodId,
        'title': title,
        'poster': poster,
        'remark': remark,
        'episode': episode,
        'line': line,
        'position': position,
        'duration': duration,
        'updated': updated,
      };
}

class LiveSource {
  final String name;
  final String url;
  final int sourceIndex;
  final int liveIndex;
  final String sourceName;
  final String ua;
  final String origin;
  final String referer;
  final int playerType;
  final bool isCustom;

  const LiveSource({
    required this.name,
    this.url = '',
    required this.sourceIndex,
    required this.liveIndex,
    this.sourceName = '',
    this.ua = '',
    this.origin = '',
    this.referer = '',
    this.playerType = 1,
    this.isCustom = false,
  });

  String get key => isCustom ? 'custom_live_$url' : 'tvbox_${sourceIndex}_$liveIndex';

  String get displayName =>
      sourceName.isNotEmpty ? '$name ($sourceName)' : name;

  Map<String, String> get defaultHeaders {
    final headers = <String, String>{
      'User-Agent': ua.trim().isNotEmpty ? ua.trim() : 'okhttp/3.15',
    };
    if (origin.trim().isNotEmpty) {
      headers['Origin'] = origin.trim();
    }
    if (referer.trim().isNotEmpty) {
      headers['Referer'] = referer.trim();
    }
    return headers;
  }

  Map<String, dynamic> toJson() => {
        'name': name,
        'url': url,
        'source_index': sourceIndex,
        'live_index': liveIndex,
        'source_name': sourceName,
        'ua': ua,
        'origin': origin,
        'referer': referer,
        'playerType': playerType,
        'is_custom': isCustom,
      };

  factory LiveSource.fromJson(Map<String, dynamic> json) {
    return LiveSource(
      name: (json['name'] ?? '直播源').toString().trim(),
      url: (json['url'] ?? '').toString().trim(),
      sourceIndex: int.tryParse((json['source_index'] ?? 0).toString()) ?? 0,
      liveIndex: int.tryParse((json['live_index'] ?? 0).toString()) ?? 0,
      sourceName: (json['source_name'] ?? '').toString().trim(),
      ua: (json['ua'] ?? '').toString().trim(),
      origin: (json['origin'] ?? '').toString().trim(),
      referer: (json['referer'] ?? '').toString().trim(),
      playerType: int.tryParse((json['playerType'] ?? 1).toString()) ?? 1,
      isCustom: json['is_custom'] == true,
    );
  }
}

class LiveChannel {
  final String name;
  final String group;
  final List<String> urls;
  final String logo;
  final Map<String, String> headers;

  const LiveChannel({
    required this.name,
    required this.group,
    required this.urls,
    this.logo = '',
    this.headers = const {},
  });

  factory LiveChannel.fromJson(Map<String, dynamic> json) {
    final rawUrls = json['urls'];
    final urls = <String>[];
    if (rawUrls is List) {
      for (final u in rawUrls) {
        final s = u?.toString().trim() ?? '';
        if (s.isNotEmpty) urls.add(s);
      }
    }
    final headers = <String, String>{};
    if (json['headers'] is Map) {
      (json['headers'] as Map).forEach((k, v) {
        if (v != null && v.toString().isNotEmpty) {
          headers[k.toString()] = v.toString();
        }
      });
    }
    return LiveChannel(
      name: (json['name'] ?? '未知频道').toString().trim(),
      group: (json['group'] ?? '默认分组').toString().trim(),
      urls: urls,
      logo: (json['logo'] ?? '').toString().trim(),
      headers: headers,
    );
  }
}

class DownloadTask {
  final String id;
  final String url;
  final String name;
  final String status;
  final double progress;
  final double speed; // bytes per second
  final int totalSegments;
  final int downloadedSegments;
  final String urlType;
  final String outputFile;
  final String error;
  final String duplicateOfTaskId;
  final bool uploaded115;
  final bool uploading115;
  final DateTime? createdAt;

  const DownloadTask({
    required this.id,
    required this.url,
    required this.name,
    required this.status,
    this.progress = 0,
    this.speed = 0,
    this.totalSegments = 0,
    this.downloadedSegments = 0,
    this.urlType = 'm3u8',
    this.outputFile = '',
    this.error = '',
    this.duplicateOfTaskId = '',
    this.uploaded115 = false,
    this.uploading115 = false,
    this.createdAt,
  });

  bool get isActive =>
      status == 'Pending' ||
      status == 'Downloading' ||
      status == 'Converting' ||
      status == 'Uploading';

  bool get isCompleted => status == 'Completed';
  bool get isFailed => status == 'Failed' || status == 'Duplicate';

  String get statusLabel {
    switch (status) {
      case 'Pending':
        return '等待中';
      case 'Downloading':
        return '下载中';
      case 'Converting':
        return '转码封装中';
      case 'Uploading':
        return '上传 115 中';
      case 'Completed':
        return '已完成';
      case 'Failed':
        return '失败';
      case 'Duplicate':
        return '重复任务';
      default:
        return status;
    }
  }

  String get formattedSpeed {
    if (speed <= 0) return '0 B/s';
    if (speed < 1024) return '${speed.toStringAsFixed(0)} B/s';
    if (speed < 1024 * 1024) {
      return '${(speed / 1024).toStringAsFixed(1)} KB/s';
    }
    return '${(speed / (1024 * 1024)).toStringAsFixed(2)} MB/s';
  }

  factory DownloadTask.fromJson(Map<String, dynamic> json) {
    return DownloadTask(
      id: (json['id'] ?? '').toString(),
      url: (json['url'] ?? '').toString(),
      name: (json['name'] ?? '未命名任务').toString(),
      status: (json['status'] ?? 'Pending').toString(),
      progress: double.tryParse((json['progress'] ?? 0).toString()) ?? 0,
      speed: double.tryParse((json['speed'] ?? 0).toString()) ?? 0,
      totalSegments: int.tryParse((json['total_segments'] ?? 0).toString()) ?? 0,
      downloadedSegments:
          int.tryParse((json['downloaded_segments'] ?? 0).toString()) ?? 0,
      urlType: (json['url_type'] ?? 'm3u8').toString(),
      outputFile: (json['output_file'] ?? '').toString(),
      error: (json['error'] ?? '').toString(),
      duplicateOfTaskId: (json['duplicate_of_task_id'] ?? '').toString(),
      uploaded115: json['uploaded_115'] == true,
      uploading115:
          json['uploading_115'] == true ||
          (json['status'] ?? '').toString() == 'Uploading',
      createdAt: json['created_at'] != null
          ? DateTime.tryParse(json['created_at'].toString())
          : null,
    );
  }
}

enum StorageSourceKind {
  server('server', '流光服务端', '服务端'),
  alist('alist', 'AList / OpenList', 'AList'),
  webdav('webdav', 'WebDAV 远程盘', 'WebDAV'),
  smb('smb', 'SMB 局域网共享', 'SMB'),
  cloud115('cloud115', '115 网盘直连', '115网盘'),
  localCache('localCache', '本机离线目录', '本机');

  final String id;
  final String title;
  final String badge;
  const StorageSourceKind(this.id, this.title, this.badge);

  static StorageSourceKind fromId(String? raw) {
    for (final k in StorageSourceKind.values) {
      if (k.id == raw) return k;
    }
    return StorageSourceKind.server;
  }
}

class StorageMount {
  final String id;
  final String name;
  final StorageSourceKind kind;
  final String baseUrl;
  final String username;
  final String password;
  final String token;
  final String rootPath;
  final bool enabled;

  const StorageMount({
    required this.id,
    required this.name,
    required this.kind,
    this.baseUrl = '',
    this.username = '',
    this.password = '',
    this.token = '',
    this.rootPath = '/',
    this.enabled = true,
  });

  bool get isBuiltIn =>
      kind == StorageSourceKind.server ||
      kind == StorageSourceKind.cloud115 ||
      kind == StorageSourceKind.localCache;

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'kind': kind.id,
        'base_url': baseUrl,
        'username': username,
        'password': password,
        'token': token,
        'root_path': rootPath,
        'enabled': enabled,
      };

  factory StorageMount.fromJson(Map<String, dynamic> json) {
    final kind = StorageSourceKind.fromId(json['kind']?.toString());
    final rawRoot = (json['root_path'] ?? '/').toString().trim();
    return StorageMount(
      id: (json['id'] ?? '').toString(),
      name: (json['name'] ?? kind.title).toString(),
      kind: kind,
      baseUrl: (json['base_url'] ?? '').toString().trim(),
      username: (json['username'] ?? '').toString().trim(),
      password: (json['password'] ?? '').toString(),
      token: (json['token'] ?? '').toString().trim(),
      rootPath: rawRoot.isEmpty ? '/' : rawRoot,
      enabled: json['enabled'] != false,
    );
  }
}

enum FileTransferDirection {
  upload('upload', '上传'),
  download('download', '下载');

  final String id;
  final String label;
  const FileTransferDirection(this.id, this.label);
}

enum FileTransferStatus {
  running('running', '进行中'),
  completed('completed', '已完成'),
  failed('failed', '失败'),
  cancelled('cancelled', '已取消');

  final String id;
  final String label;
  const FileTransferStatus(this.id, this.label);
}

class FileTransferTask {
  final String id;
  final String name;
  final FileTransferDirection direction;
  final String sourceLabel;
  final String targetLabel;
  int totalBytes;
  int transferredBytes;
  double speedBytesPerSec;
  FileTransferStatus status;
  String detailMessage;
  String? localSavedPath;
  final DateTime createdAt;
  void Function()? onCancel;

  FileTransferTask({
    required this.id,
    required this.name,
    required this.direction,
    required this.sourceLabel,
    required this.targetLabel,
    this.totalBytes = 0,
    this.transferredBytes = 0,
    this.speedBytesPerSec = 0,
    this.status = FileTransferStatus.running,
    this.detailMessage = '',
    this.localSavedPath,
    DateTime? createdAt,
    this.onCancel,
  }) : createdAt = createdAt ?? DateTime.now();

  double get progress {
    if (totalBytes <= 0) {
      return status == FileTransferStatus.completed ? 1.0 : 0.0;
    }
    return (transferredBytes / totalBytes).clamp(0.0, 1.0);
  }

  String get percentText => '${(progress * 100).toStringAsFixed(1)}%';

  String get formattedSpeed {
    if (speedBytesPerSec <= 0) return '0 KB/s';
    if (speedBytesPerSec < 1024 * 1024) {
      return '${(speedBytesPerSec / 1024).toStringAsFixed(1)} KB/s';
    }
    return '${(speedBytesPerSec / (1024 * 1024)).toStringAsFixed(2)} MB/s';
  }

  String get formattedBytesProgress {
    final cur = formatByteCount(transferredBytes);
    if (totalBytes > 0) {
      return '$cur / ${formatByteCount(totalBytes)}';
    }
    return cur;
  }

  static String formatByteCount(int bytes) {
    final b = bytes < 0 ? 0 : bytes;
    if (b < 1024) return '$b B';
    if (b < 1024 * 1024) return '${(b / 1024).toStringAsFixed(1)} KB';
    if (b < 1024 * 1024 * 1024) {
      return '${(b / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(b / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }
}

class FileClipboardItem {
  final String mountId;
  final String sourceDirectory;
  final List<FileEntry> entries;
  final bool isMove;

  const FileClipboardItem({
    required this.mountId,
    required this.sourceDirectory,
    required this.entries,
    required this.isMove,
  });
}

class FileEntry {
  final String name;
  final String path;
  final int size;
  final String modTime;
  final bool isDir;
  final bool isMp4;
  final String ext;
  final String mountId;
  final StorageSourceKind sourceKind;
  final String rawDownloadUrl;
  final String thumbUrl;
  final String pickcode115;
  final String fid115;
  final String cid115;
  final StorageUsage? mountUsage;
  final String archiveContainerPath;
  final String archiveContainerName;
  final String archiveInnerPath;
  final int archiveOffset;
  final int archiveCompressedSize;
  final int archiveCompressionMethod;

  const FileEntry({
    required this.name,
    required this.path,
    required this.size,
    required this.modTime,
    required this.isDir,
    required this.isMp4,
    required this.ext,
    this.mountId = 'builtin_server',
    this.sourceKind = StorageSourceKind.server,
    this.rawDownloadUrl = '',
    this.thumbUrl = '',
    this.pickcode115 = '',
    this.fid115 = '',
    this.cid115 = '',
    this.mountUsage,
    this.archiveContainerPath = '',
    this.archiveContainerName = '',
    this.archiveInnerPath = '',
    this.archiveOffset = 0,
    this.archiveCompressedSize = 0,
    this.archiveCompressionMethod = 0,
  });

  bool get isInsideArchive => archiveContainerPath.isNotEmpty;

  String get normalizedExt {
    final dotIdx = name.lastIndexOf('.');
    if (dotIdx > 0 && dotIdx < name.length - 1) {
      final fromName = name.substring(dotIdx).trim().toLowerCase();
      if (fromName.length >= 2 && fromName.length <= 7) {
        return fromName;
      }
    }
    final lower = ext.trim().toLowerCase();
    if (lower.isNotEmpty) {
      return lower.startsWith('.') ? lower : '.$lower';
    }
    return '';
  }

  bool get isVideo {
    if (isDir) return false;
    final e = normalizedExt;
    return isMp4 ||
        const {
          '.mp4',
          '.mkv',
          '.ts',
          '.m3u8',
          '.mov',
          '.flv',
          '.webm',
          '.avi',
          '.rmvb',
          '.wmv',
          '.m4v',
          '.iso',
        }.contains(e);
  }

  bool get isAudio {
    if (isDir) return false;
    final e = normalizedExt;
    return const {
      '.mp3',
      '.m4a',
      '.flac',
      '.wav',
      '.wave',
      '.aac',
      '.ogg',
      '.oga',
      '.ape',
      '.mac',
      '.alac',
      '.opus',
      '.wma',
      '.dsf',
      '.dff',
      '.aiff',
      '.aif',
      '.aifc',
      '.wv',
      '.tta',
      '.tak',
      '.ac3',
      '.dts',
      '.mka',
      '.amr',
      '.mid',
    }.contains(e);
  }

  bool get isPlayableVideo => isVideo || isAudio;

  bool get isImage {
    if (isDir) return false;
    final e = normalizedExt;
    return const {
      '.jpg',
      '.jpeg',
      '.png',
      '.webp',
      '.gif',
      '.bmp',
      '.heic',
      '.tiff',
    }.contains(e);
  }

  bool get isTextPreviewable {
    if (isDir) return false;
    final e = normalizedExt;
    return const {
      '.txt',
      '.srt',
      '.ass',
      '.ssa',
      '.vtt',
      '.lrc',
      '.json',
      '.yaml',
      '.yml',
      '.m3u',
      '.m3u8',
      '.xml',
      '.nfo',
      '.log',
      '.md',
      '.conf',
      '.ini',
      '.sh',
      '.py',
      '.js',
      '.csv',
    }.contains(e);
  }

  bool get isArchive {
    if (isDir) return false;
    final e = normalizedExt;
    return const {
      '.zip',
      '.cbz',
      '.rar',
      '.7z',
      '.tar',
      '.gz',
      '.bz2',
      '.xz',
    }.contains(e);
  }

  bool get isStreamableMusicArchive {
    if (isDir) return false;
    final e = normalizedExt;
    return const {
      '.zip',
      '.cbz',
      '.tar',
    }.contains(e);
  }

  String get typeTagText {
    if (isDir) return '文件夹';
    final clean = normalizedExt.replaceAll('.', '').toUpperCase();
    if (clean.isNotEmpty) return clean;
    if (isVideo) return 'VIDEO';
    if (isAudio) return 'AUDIO';
    if (isImage) return 'IMAGE';
    return 'FILE';
  }

  String get formattedSize {
    if (isDir) return '文件夹';
    if (size <= 0) return '--';
    if (size < 1024) return '$size B';
    if (size < 1024 * 1024) return '${(size / 1024).toStringAsFixed(1)} KB';
    if (size < 1024 * 1024 * 1024) {
      return '${(size / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(size / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }

  factory FileEntry.fromJson(Map<String, dynamic> json) {
    final mountId = (json['mount_id'] ?? 'builtin_server').toString();
    final sourceKind = json['source_kind'] != null
        ? StorageSourceKind.fromId(json['source_kind']?.toString())
        : StorageSourceKind.server;
    return FileEntry(
      name: (json['name'] ?? '').toString(),
      path: (json['path'] ?? '').toString(),
      size: int.tryParse((json['size'] ?? 0).toString()) ?? 0,
      modTime: (json['mod_time'] ?? '').toString(),
      isDir: json['is_dir'] == true,
      isMp4: json['is_mp4'] == true,
      ext: (json['ext'] ?? '').toString(),
      mountId: mountId.isEmpty ? 'builtin_server' : mountId,
      sourceKind: sourceKind,
      rawDownloadUrl: (json['raw_download_url'] ?? '').toString(),
      thumbUrl: (json['thumb_url'] ?? '').toString(),
      pickcode115: (json['pickcode_115'] ?? '').toString(),
      fid115: (json['fid_115'] ?? '').toString(),
      cid115: (json['cid_115'] ?? '').toString(),
      archiveContainerPath: (json['archive_container_path'] ?? '').toString(),
      archiveContainerName: (json['archive_container_name'] ?? '').toString(),
      archiveInnerPath: (json['archive_inner_path'] ?? '').toString(),
      archiveOffset: int.tryParse((json['archive_offset'] ?? 0).toString()) ?? 0,
      archiveCompressedSize:
          int.tryParse((json['archive_compressed_size'] ?? 0).toString()) ?? 0,
      archiveCompressionMethod:
          int.tryParse((json['archive_compression_method'] ?? 0).toString()) ??
              0,
    );
  }

  Map<String, dynamic> toJson() => {
        'name': name,
        'path': path,
        'size': size,
        'mod_time': modTime,
        'is_dir': isDir,
        'is_mp4': isMp4,
        'ext': ext,
        'mount_id': mountId,
        'source_kind': sourceKind.id,
        'raw_download_url': rawDownloadUrl,
        'thumb_url': thumbUrl,
        'pickcode_115': pickcode115,
        'fid_115': fid115,
        'cid_115': cid115,
        'archive_container_path': archiveContainerPath,
        'archive_container_name': archiveContainerName,
        'archive_inner_path': archiveInnerPath,
        'archive_offset': archiveOffset,
        'archive_compressed_size': archiveCompressedSize,
        'archive_compression_method': archiveCompressionMethod,
      };
}

/// Filesystem capacity or account quota in bytes. Reserved space is not used space.
class StorageUsage {
  final int totalBytes;
  final int usedBytes;
  final int availableBytes;

  const StorageUsage._(this.totalBytes, this.usedBytes, this.availableBytes);

  static String formatBytes(int bytes) {
    const tebibyte = 1 << 40;
    if (bytes >= tebibyte) {
      return '${(bytes / tebibyte).toStringAsFixed(2)} TB';
    }
    return FileTransferTask.formatByteCount(bytes);
  }

  String get summary =>
      '已用 ${formatBytes(usedBytes)} / ${formatBytes(totalBytes)}';

  // Some cloud providers encode byte counts as strings or integral doubles.
  static StorageUsage? fromQuota({
    Object? total,
    Object? used,
    Object? available,
  }) {
    int? bytes(Object? value) {
      if (value is Map) value = value['size'];
      final n = value is num ? value : num.tryParse('$value');
      if (n == null || !n.isFinite || n < 0 || n != n.toInt()) return null;
      return n.toInt();
    }

    final capacity = bytes(total);
    final consumed = bytes(used);
    final free = bytes(available);
    if (total != null && capacity == null ||
        used != null && consumed == null ||
        available != null && free == null) {
      return null;
    }
    return tryParse({
      'total_bytes':
          capacity ??
          (consumed != null && free != null ? consumed + free : null),
      'used_bytes':
          consumed ??
          (capacity != null && free != null ? capacity - free : null),
      'available_bytes':
          free ??
          (capacity != null && consumed != null ? capacity - consumed : null),
    });
  }

  static StorageUsage? tryParse(Object? raw) {
    if (raw is! Map) return null;
    final total = raw['total_bytes'];
    final used = raw['used_bytes'];
    final available = raw['available_bytes'];
    if (total is! int ||
        total <= 0 ||
        used is! int ||
        used < 0 ||
        used > total ||
        available is! int ||
        available < 0 ||
        available > total - used) {
      return null;
    }
    return StorageUsage._(total, used, available);
  }
}

class FileDirectoryListing {
  final String path;
  final String parent;
  final String root;
  final List<FileEntry> entries;
  final StorageUsage? diskUsage;

  const FileDirectoryListing({
    required this.path,
    required this.parent,
    required this.root,
    required this.entries,
    this.diskUsage,
  });

  factory FileDirectoryListing.fromJson(Map<String, dynamic> json) {
    final rawEntries = json['entries'];
    final entries = <FileEntry>[];
    if (rawEntries is List) {
      for (final item in rawEntries) {
        if (item is Map<String, dynamic>) {
          entries.add(FileEntry.fromJson(item));
        }
      }
    }
    return FileDirectoryListing(
      path: (json['path'] ?? '').toString(),
      parent: (json['parent'] ?? '').toString(),
      root: (json['root'] ?? '/').toString(),
      entries: entries,
      diskUsage: StorageUsage.tryParse(json['disk_usage']),
    );
  }
}

class ExtractedVideoCandidate {
  final String url;
  final String title;
  final String type;
  final Map<String, String> headers;

  const ExtractedVideoCandidate({
    required this.url,
    this.title = '',
    this.type = '',
    this.headers = const {},
  });

  factory ExtractedVideoCandidate.fromJson(Map<String, dynamic> json) {
    final headers = <String, String>{};
    final rawHeaders = json['headers'] ?? json['header'];
    if (rawHeaders is Map) {
      rawHeaders.forEach((k, v) {
        if (v != null && v.toString().isNotEmpty) {
          headers[k.toString()] = v.toString();
        }
      });
    }
    return ExtractedVideoCandidate(
      url: (json['url'] ?? '').toString(),
      title: (json['title'] ?? json['name'] ?? '').toString(),
      type: (json['type'] ?? json['url_type'] ?? '').toString(),
      headers: headers,
    );
  }
}

class ServerSettings {
  final Map<String, dynamic> raw;

  const ServerSettings(this.raw);

  int get maxConcurrentTasks =>
      int.tryParse((raw['max_concurrent_tasks'] ?? 3).toString()) ?? 3;
  int get maxSegmentWorkers =>
      int.tryParse((raw['max_segment_workers'] ?? 16).toString()) ?? 16;
  bool get convertToMp4 => raw['convert_to_mp4'] == true;
  bool get autoMove => raw['auto_move'] == true;
  bool get vodBackendProxyPlayback => raw['vod_backend_proxy_playback'] == true;
  int get vodProxyBufferSeconds =>
      int.tryParse((raw['vod_proxy_buffer_seconds'] ?? 120).toString()) ?? 120;
  String get mountPath => (raw['mount_path'] ?? '').toString();
  String get fileManagerRoot => (raw['file_manager_root'] ?? '').toString();
  bool get disable115Api => raw['disable_115_api'] == true;
  String get elevenDirId => (raw['eleven_dir_id'] ?? '0').toString();

  String toPrettyJson() => const JsonEncoder.withIndent('  ').convert(raw);
}

class ProxyServiceConfig {
  final String id;
  final String name;
  final String protocol; // http, socks5, ss, trojan
  final String listenHost;
  final int port;
  final bool enabled;
  final String username;
  final String password;
  final String cipher;
  final String certFile;
  final String keyFile;

  const ProxyServiceConfig({
    required this.id,
    required this.name,
    this.protocol = 'http',
    this.listenHost = '127.0.0.1',
    this.port = 3128,
    this.enabled = true,
    this.username = '',
    this.password = '',
    this.cipher = 'aes-256-gcm',
    this.certFile = 'certs/origin.pem',
    this.keyFile = 'certs/origin.key',
  });

  String get protocolLabel {
    switch (protocol) {
      case 'socks5':
        return 'SOCKS5';
      case 'ss':
        return 'Shadowsocks';
      case 'trojan':
        return 'Trojan';
      default:
        return 'HTTP';
    }
  }

  ProxyServiceConfig copyWith({
    String? id,
    String? name,
    String? protocol,
    String? listenHost,
    int? port,
    bool? enabled,
    String? username,
    String? password,
    String? cipher,
    String? certFile,
    String? keyFile,
  }) {
    return ProxyServiceConfig(
      id: id ?? this.id,
      name: name ?? this.name,
      protocol: protocol ?? this.protocol,
      listenHost: listenHost ?? this.listenHost,
      port: port ?? this.port,
      enabled: enabled ?? this.enabled,
      username: username ?? this.username,
      password: password ?? this.password,
      cipher: cipher ?? this.cipher,
      certFile: certFile ?? this.certFile,
      keyFile: keyFile ?? this.keyFile,
    );
  }

  factory ProxyServiceConfig.fromJson(Map<String, dynamic> json) {
    final rawProto = (json['protocol'] ?? 'http').toString().toLowerCase();
    String proto = rawProto;
    if (rawProto == 'socket5' || rawProto == 'socks') proto = 'socks5';
    if (rawProto == 'shadowsocks') proto = 'ss';
    if (rawProto == 'tronjan') proto = 'trojan';

    return ProxyServiceConfig(
      id: (json['id'] ?? '').toString(),
      name: (json['name'] ?? '').toString(),
      protocol: proto,
      listenHost: (json['listen_host'] ?? '127.0.0.1').toString(),
      port: int.tryParse((json['port'] ?? 1080).toString()) ?? 1080,
      enabled: json['enabled'] == true,
      username: (json['username'] ?? '').toString(),
      password: (json['password'] ?? '').toString(),
      cipher: (json['cipher'] ?? 'aes-256-gcm').toString(),
      certFile: (json['cert_file'] ?? 'certs/origin.pem').toString(),
      keyFile: (json['key_file'] ?? 'certs/origin.key').toString(),
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'protocol': protocol,
        'listen_host': listenHost,
        'port': port,
        'enabled': enabled,
        'username': username,
        'password': password,
        'cipher': cipher,
        'cert_file': certFile,
        'key_file': keyFile,
      };
}

class ProxyRuntimeStatus {
  final String id;
  final bool running;
  final String address;
  final String error;
  final int activeConnections;
  final int totalConnections;

  const ProxyRuntimeStatus({
    required this.id,
    this.running = false,
    this.address = '',
    this.error = '',
    this.activeConnections = 0,
    this.totalConnections = 0,
  });

  factory ProxyRuntimeStatus.fromJson(Map<String, dynamic> json) {
    return ProxyRuntimeStatus(
      id: (json['id'] ?? '').toString(),
      running: json['running'] == true || json['status'] == 'running',
      address: (json['address'] ?? json['listen_address'] ?? '').toString(),
      error: (json['error'] ?? json['last_error'] ?? '').toString(),
      activeConnections:
          int.tryParse((json['active_connections'] ?? 0).toString()) ?? 0,
      totalConnections:
          int.tryParse((json['total_connections'] ?? 0).toString()) ?? 0,
    );
  }
}

class TelegramAccount {
  final String id;
  final String name;
  final String username;
  final String userId;
  final String avatar;

  const TelegramAccount({
    required this.id,
    required this.name,
    this.username = '',
    this.userId = '',
    this.avatar = '',
  });

  String get displayLabel {
    if (username.isNotEmpty) return '$name (@$username)';
    if (userId.isNotEmpty && userId != '0') return '$name ($userId)';
    return name;
  }

  factory TelegramAccount.fromJson(Map<String, dynamic> json) {
    return TelegramAccount(
      id: (json['id'] ?? 'default').toString(),
      name: (json['name'] ?? '默认账号').toString(),
      username: (json['username'] ?? '').toString(),
      userId: (json['user_id'] ?? '').toString(),
      avatar: (json['avatar'] ?? json['photo'] ?? json['icon'] ?? '')
          .toString()
          .trim(),
    );
  }
}

class TelegramAuthStatus {
  final bool configured;
  final bool authorized;
  final bool codeSent;
  final bool passwordRequired;

  const TelegramAuthStatus({
    this.configured = false,
    this.authorized = false,
    this.codeSent = false,
    this.passwordRequired = false,
  });

  factory TelegramAuthStatus.fromJson(Map<String, dynamic> json) {
    return TelegramAuthStatus(
      configured: json['configured'] == true,
      authorized: json['authorized'] == true,
      codeSent: json['code_sent'] == true,
      passwordRequired: json['password_required'] == true,
    );
  }
}

class TelegramFolder {
  final String key;
  final String title;
  final String emoji;

  const TelegramFolder({
    required this.key,
    required this.title,
    this.emoji = '',
  });

  String get displayTitle => emoji.isNotEmpty ? '$emoji $title' : title;

  factory TelegramFolder.fromJson(Map<String, dynamic> json) {
    return TelegramFolder(
      key: (json['key'] ?? '0').toString(),
      title: (json['title'] ?? '全部会话').toString(),
      emoji: (json['emoji'] ?? '').toString(),
    );
  }
}

class TelegramGroupParticipant {
  final String peer;
  final String name;
  final String username;
  final String avatar;
  final String avatarPhotoId;
  final int avatarDcId;
  final int lastActiveDate;
  final bool isOnline;
  final bool isSelf;
  final bool bot;
  final bool isCreatorOrAdmin;
  final String customTitle;

  const TelegramGroupParticipant({
    required this.peer,
    required this.name,
    this.username = '',
    this.avatar = '',
    this.avatarPhotoId = '',
    this.avatarDcId = 0,
    this.lastActiveDate = 0,
    this.isOnline = false,
    this.isSelf = false,
    this.bot = false,
    this.isCreatorOrAdmin = false,
    this.customTitle = '',
  });

  factory TelegramGroupParticipant.fromJson(Map<String, dynamic> json) {
    final nestedUser = json['user'] is Map
        ? Map<String, dynamic>.from(json['user'] as Map)
        : const <String, dynamic>{};
    final nestedChannel = json['channel'] is Map
        ? Map<String, dynamic>.from(json['channel'] as Map)
        : (json['chat'] is Map
            ? Map<String, dynamic>.from(json['chat'] as Map)
            : const <String, dynamic>{});
    final typeHint = (json['type'] ??
            json['peer_type'] ??
            json['chat_type'] ??
            json['kind'] ??
            nestedChannel['type'] ??
            nestedChannel['kind'] ??
            '')
        .toString()
        .trim()
        .toLowerCase();
    final isChannelEntity = json['broadcast'] == true ||
        json['is_channel'] == true ||
        json['megagroup'] == true ||
        nestedChannel['broadcast'] == true ||
        typeHint.contains('channel') ||
        typeHint.contains('broadcast') ||
        typeHint.contains('supergroup') ||
        typeHint.contains('megagroup') ||
        typeHint.contains('频道') ||
        typeHint.contains('超级群') ||
        json['channel_id'] != null ||
        json['channelId'] != null;
    final isChatEntity = !isChannelEntity &&
        (typeHint == 'chat' ||
            typeHint == 'group' ||
            typeHint.contains('群') ||
            json['chat_id'] != null ||
            json['chatId'] != null);
    final rawChannelId = json['channel_id'] ??
        json['channelId'] ??
        nestedChannel['channel_id'] ??
        nestedChannel['id'];
    final rawChatId = json['chat_id'] ?? json['chatId'];
    final rawUserId =
        json['user_id'] ??
        json['userId'] ??
        nestedUser['user_id'] ??
        nestedUser['id'] ??
        json['id'];
    final explicitPeer = (json['peer'] ??
            json['user_peer'] ??
            nestedUser['peer'] ??
            nestedChannel['peer'] ??
            '')
        .toString()
        .trim();
    String rawPeer = explicitPeer;
    if (rawPeer.isEmpty) {
      if (isChannelEntity) {
        final cid = (rawChannelId ?? rawUserId ?? '').toString().trim();
        if (cid.isNotEmpty) {
          rawPeer = cid.startsWith('-') ? cid : 'channel:$cid';
        }
      } else if (isChatEntity) {
        final gid = (rawChatId ?? rawUserId ?? '').toString().trim();
        if (gid.isNotEmpty) {
          rawPeer = gid.startsWith('-') ? gid : 'chat:$gid';
        }
      } else if (rawUserId != null) {
        final uidStr = rawUserId.toString().trim();
        if (uidStr.startsWith('-')) {
          rawPeer = uidStr;
        } else if (uidStr.isNotEmpty) {
          rawPeer = 'user:$uidStr';
        }
      }
    }
    var normPeer = TelegramChat.normalizePeerIdentifier(rawPeer);
    if (isChannelEntity && normPeer.startsWith('user:')) {
      normPeer = 'channel:${normPeer.substring(5)}';
    } else if (isChatEntity && normPeer.startsWith('user:')) {
      normPeer = 'chat:${normPeer.substring(5)}';
    }
    final firstName = (json['first_name'] ??
            json['firstName'] ??
            nestedUser['first_name'] ??
            nestedUser['firstName'] ??
            '')
        .toString()
        .trim();
    final lastName = (json['last_name'] ??
            json['lastName'] ??
            nestedUser['last_name'] ??
            nestedUser['lastName'] ??
            '')
        .toString()
        .trim();
    final fullName = [
      if (firstName.isNotEmpty) firstName,
      if (lastName.isNotEmpty) lastName,
    ].join(' ').trim();
    final username = (json['username'] ??
            json['user_name'] ??
            json['userName'] ??
            nestedUser['username'] ??
            nestedUser['userName'] ??
            '')
        .toString()
        .trim();
    final rawName = (json['name'] ??
            json['title'] ??
            json['display_name'] ??
            json['displayName'] ??
            json['full_name'] ??
            json['fullName'] ??
            json['nick'] ??
            nestedUser['name'] ??
            nestedUser['display_name'] ??
            (fullName.isNotEmpty ? fullName : (username.isNotEmpty ? username : null)) ??
            '')
        .toString()
        .trim();
    final fallbackUserLabel = normPeer.startsWith('user:')
        ? '用户 ${normPeer.substring(5)}'
        : normPeer;
    final role = (json['role'] ?? json['rank'] ?? '').toString().trim().toLowerCase();
    final isAdmin = json['is_admin'] == true ||
        json['isAdmin'] == true ||
        json['is_creator'] == true ||
        json['isCreator'] == true ||
        json['admin'] == true ||
        json['creator'] == true ||
        role == 'creator' ||
        role == 'owner' ||
        role == 'admin' ||
        role == 'administrator';
    final rawTitle =
        (json['custom_title'] ?? json['customTitle'] ?? json['rank_title'] ?? '')
            .toString()
            .trim();
    return TelegramGroupParticipant(
      peer: normPeer,
      name: rawName.isNotEmpty ? rawName : fallbackUserLabel,
      username: username,
      avatar: (json['avatar'] ??
              json['photo'] ??
              json['avatar_url'] ??
              nestedUser['avatar'] ??
              nestedUser['photo'] ??
              '')
          .toString()
          .trim(),
      avatarPhotoId: (json['avatar_photo_id'] ??
              nestedUser['avatar_photo_id'] ??
              '')
          .toString()
          .trim(),
      avatarDcId: int.tryParse(
            (json['avatar_dc_id'] ?? nestedUser['avatar_dc_id'] ?? 0).toString(),
          ) ??
          0,
      lastActiveDate: int.tryParse(
            (json['last_active_date'] ??
                    json['lastActiveDate'] ??
                    json['last_seen'] ??
                    json['was_online'] ??
                    nestedUser['last_seen'] ??
                    nestedUser['was_online'] ??
                    json['date'] ??
                    0)
                .toString(),
          ) ??
          0,
      isOnline: json['online'] == true ||
          json['is_online'] == true ||
          json['isOnline'] == true ||
          nestedUser['online'] == true ||
          nestedUser['is_online'] == true,
      isSelf: json['self'] == true ||
          json['is_self'] == true ||
          json['isSelf'] == true ||
          nestedUser['self'] == true,
      bot: json['bot'] == true ||
          json['is_bot'] == true ||
          json['isBot'] == true ||
          nestedUser['bot'] == true ||
          nestedUser['is_bot'] == true,
      isCreatorOrAdmin: isAdmin,
      customTitle: rawTitle.isNotEmpty
          ? rawTitle
          : ((role == 'creator' || role == 'owner' || json['is_creator'] == true)
              ? '群主'
              : (isAdmin ? '管理员' : '')),
    );
  }
}

class TelegramChat {
  static final RegExp _positiveIntRegex = RegExp(r'^[1-9][0-9]*$');
  static final RegExp _rawPeerIdentifierRegex = RegExp(
    r'^:?(user|chat|channel|supergroup|megagroup|broadcast):\d+$',
    caseSensitive: false,
  );
  static final RegExp _prefixedPeerCaptureRegex = RegExp(
    r'^:?(user|chat|channel|supergroup|megagroup|broadcast):([1-9]\d*)$',
    caseSensitive: false,
  );
  static final RegExp _tdlibChannelIdRegex = RegExp(r'^-100([1-9]\d*)$');
  static final RegExp _tdlibChatIdRegex = RegExp(r'^-([1-9]\d*)$');

  /// Returns true if [value] is a raw Telegram peer identifier such as `user:123456` or `:user:123456`.
  static bool isRawPeerIdentifier(String value) {
    final clean = value.trim();
    return clean.isNotEmpty && _rawPeerIdentifierRegex.hasMatch(clean);
  }

  /// Normalizes raw peer identifiers (`:user:123` -> `user:123`, `CHANNEL:123` -> `channel:123`,
  /// `supergroup:123` -> `channel:123`, `-100123` -> `channel:123`, `-123` -> `chat:123`).
  static String normalizePeerIdentifier(String value) {
    final clean = value.trim();
    if (clean.isEmpty) return '';
    final prefixed = _prefixedPeerCaptureRegex.firstMatch(clean);
    if (prefixed != null) {
      final rawKind = prefixed.group(1)!.toLowerCase();
      final id = prefixed.group(2)!;
      final canonicalKind = (rawKind == 'supergroup' ||
              rawKind == 'megagroup' ||
              rawKind == 'broadcast')
          ? 'channel'
          : rawKind;
      return '$canonicalKind:$id';
    }
    final tdChannel = _tdlibChannelIdRegex.firstMatch(clean);
    if (tdChannel != null) {
      return 'channel:${tdChannel.group(1)!}';
    }
    final tdChat = _tdlibChatIdRegex.firstMatch(clean);
    if (tdChat != null) {
      return 'chat:${tdChat.group(1)!}';
    }
    if (clean.startsWith(':') && _rawPeerIdentifierRegex.hasMatch(clean)) {
      return clean.substring(1).toLowerCase();
    }
    return clean;
  }

  /// Extracts the positive numeric Telegram entity ID from any peer string (or empty string if none).
  static String extractNumericPeerId(String peer) {
    final norm = normalizePeerIdentifier(peer);
    final colonIdx = norm.indexOf(':');
    final candidate = colonIdx >= 0 ? norm.substring(colonIdx + 1).trim() : norm;
    return _positiveIntRegex.hasMatch(candidate) ? candidate : '';
  }

  /// Repairs a peer identifier using authoritative chat/channel metadata so subscribed channels
  /// or groups are never misclassified as `user:<id>` friends.
  static String resolveCanonicalPeer({
    required String rawPeer,
    String kind = '',
    String typeHint = '',
    bool broadcast = false,
    bool readOnly = false,
    bool self = false,
    int memberCount = 0,
  }) {
    final norm = normalizePeerIdentifier(rawPeer);
    if (self || norm == 'self' || norm.startsWith('self:')) {
      return norm;
    }
    final kindLower = kind.trim().toLowerCase();
    final typeLower = typeHint.trim().toLowerCase();
    final isBot = kindLower.contains('机器人') ||
        kindLower == 'bot' ||
        typeLower == 'bot';
    final isChannelMeta = broadcast ||
        kindLower.contains('频道') ||
        kindLower.contains('channel') ||
        kindLower.contains('broadcast') ||
        typeLower == 'channel' ||
        typeLower == 'broadcast';
    final isSupergroupMeta = kindLower.contains('超级群') ||
        kindLower.contains('supergroup') ||
        kindLower.contains('megagroup') ||
        kindLower.contains('论坛') ||
        typeLower == 'supergroup' ||
        typeLower == 'megagroup';
    final isBasicGroupMeta = !isChannelMeta &&
        !isSupergroupMeta &&
        (kindLower.contains('群') ||
            kindLower == 'group' ||
            kindLower == 'chat' ||
            typeLower == 'group' ||
            typeLower == 'chat');
    final isReadOnlyChannel =
        readOnly && !self && !isBot && !isBasicGroupMeta;

    final numId = extractNumericPeerId(norm);
    if (isChannelMeta || isSupergroupMeta || isReadOnlyChannel) {
      if (numId.isNotEmpty && !norm.startsWith('channel:')) {
        return 'channel:$numId';
      }
      return norm;
    }
    if (isBasicGroupMeta) {
      if (numId.isNotEmpty &&
          !norm.startsWith('chat:') &&
          !norm.startsWith('channel:')) {
        return 'chat:$numId';
      }
      return norm;
    }
    if (memberCount > 0 &&
        !isBot &&
        numId.isNotEmpty &&
        (norm.startsWith('user:') || _positiveIntRegex.hasMatch(norm))) {
      return 'channel:$numId';
    }
    return norm;
  }

  /// Human-readable fallback title when only a raw `user:xxx` / `chat:xxx` / `channel:xxx` ID is known.
  static String friendlyFallbackTitleForPeer(String peer, {String kind = ''}) {
    final norm = normalizePeerIdentifier(peer).toLowerCase();
    if (norm.startsWith('channel:')) {
      return kind.contains('群') ? '超级群会话' : '频道会话';
    }
    if (norm.startsWith('chat:')) {
      return '群组会话';
    }
    if (norm.startsWith('user:')) {
      return 'Telegram 用户';
    }
    return 'Telegram 会话';
  }

  final String peer;
  final String title;
  final String kind;
  final String username;
  final String preview;
  final String avatar;
  final String avatarPhotoId;
  final int avatarDcId;
  final int date;
  final int unread;
  final bool readOnly;
  final bool broadcast;
  final bool self;
  final bool contact;
  final bool bot;
  final bool pinned;
  final bool muted;
  final int topMessageId;
  final int readOutboxMaxId;
  final int memberCount;
  final int onlineCount;

  const TelegramChat({
    required this.peer,
    required this.title,
    this.kind = '',
    this.username = '',
    this.preview = '',
    this.avatar = '',
    this.avatarPhotoId = '',
    this.avatarDcId = 0,
    this.date = 0,
    this.unread = 0,
    this.readOnly = false,
    this.broadcast = false,
    this.self = false,
    this.contact = false,
    this.bot = false,
    this.pinned = false,
    this.muted = false,
    this.topMessageId = 0,
    this.readOutboxMaxId = 0,
    this.memberCount = 0,
    this.onlineCount = 0,
  });

  bool get hasSharpAvatar =>
      _positiveIntRegex.hasMatch(avatarPhotoId) &&
      avatarDcId > 0 &&
      avatarDcId <= 10;

  static bool looksLikeBotIdentity({
    String title = '',
    String username = '',
    String preview = '',
  }) {
    final cleanUser = username.trim().replaceFirst(RegExp(r'^@+'), '');
    if (cleanUser.length >= 3 &&
        RegExp(r'^[a-zA-Z0-9_]+bot$', caseSensitive: false)
            .hasMatch(cleanUser)) {
      return true;
    }
    final cleanTitle = title.trim();
    if (cleanTitle.isNotEmpty) {
      if (cleanTitle.contains('机器人')) return true;
      if (RegExp(r'^@[a-zA-Z0-9_]{3,}bot$', caseSensitive: false)
          .hasMatch(cleanTitle)) {
        return true;
      }
      if (RegExp(r'@[a-zA-Z0-9_]{3,}bot\b', caseSensitive: false)
          .hasMatch(cleanTitle)) {
        return true;
      }
      if (RegExp(
        r'(?:_bot|\bBotFather\b|[\u4e00-\u9fff0-9\s\-_]Bot|[a-z]Bot)$',
      ).hasMatch(cleanTitle)) {
        return true;
      }
    }
    final cleanPreview = preview.trim();
    if (cleanPreview == '/start' || cleanPreview.startsWith('/start ')) {
      return true;
    }
    return false;
  }

  bool get isBot {
    if (self || broadcast) return false;
    if (bot) return true;
    final k = kind.trim().toLowerCase();
    if (k.contains('机器人') || k == 'bot') return true;
    final norm = normalizePeerIdentifier(peer);
    if (norm.startsWith('channel:') || norm.startsWith('chat:')) return false;
    return looksLikeBotIdentity(
      title: title,
      username: username,
      preview: preview,
    );
  }

  String get displayKindLabel {
    if (self) return '收藏夹';
    if (isBot) return '机器人';
    if (kind.trim().isNotEmpty) return kind.trim();
    if (isBroadcastChannel) return '频道';
    if (isSupergroup) return '超级群';
    if (isBasicGroup) return '群组';
    return '私聊';
  }

  bool get isSupergroup {
    final k = kind.trim().toLowerCase();
    return k.contains('超级群') ||
        k.contains('supergroup') ||
        k.contains('megagroup') ||
        k.contains('论坛');
  }

  bool get isBasicGroup {
    if (broadcast || kind.contains('频道') || isSupergroup) return false;
    final norm = normalizePeerIdentifier(peer);
    if (norm.startsWith('chat:')) return true;
    final k = kind.trim().toLowerCase();
    return !norm.startsWith('channel:') &&
        (k.contains('群') || k == 'group' || k == 'chat');
  }

  bool get isBroadcastChannel {
    if (self || isBot) return false;
    final k = kind.trim().toLowerCase();
    if (broadcast ||
        k.contains('频道') ||
        k.contains('channel') ||
        k.contains('broadcast')) {
      return true;
    }
    if (readOnly && !isSupergroup && !isBasicGroup) {
      return true;
    }
    return false;
  }

  /// Canonical peer identifier accounting for channel/group metadata (`channel:<id>`, `chat:<id>`, `user:<id>`).
  String get effectivePeer => resolveCanonicalPeer(
        rawPeer: peer,
        kind: kind,
        broadcast: broadcast,
        readOnly: readOnly,
        self: self,
        memberCount: memberCount,
      );

  /// Action type supported for conversation management (`'leave'`, `'delete_bot'`, `'delete_chat'`, or `'clear_history'`).
  String get conversationActionType {
    final eff = effectivePeer;
    if (isBroadcastChannel ||
        isSupergroup ||
        isBasicGroup ||
        eff.startsWith('channel:') ||
        eff.startsWith('chat:')) {
      return 'leave';
    }
    if (isBot) {
      return 'delete_bot';
    }
    if (self) {
      return 'clear_history';
    }
    if (eff.startsWith('user:')) {
      return 'delete_chat';
    }
    return '';
  }

  /// Human-readable label for the conversation action (`退出频道` / `退出超级群` / `退出群组` / `删除对话` / `清空记录`).
  String get conversationActionLabel {
    final eff = effectivePeer;
    if (isBroadcastChannel) {
      return '退出频道';
    }
    if (eff.startsWith('channel:') || isSupergroup) {
      return (broadcast || kind.contains('频道')) ? '退出频道' : '退出超级群';
    }
    if (eff.startsWith('chat:') || isBasicGroup) {
      return '退出群组';
    }
    if (isBot) {
      return '删除对话';
    }
    if (self) {
      return '清空记录';
    }
    if (eff.startsWith('user:')) {
      return '删除对话';
    }
    return '';
  }

  TelegramChat copyWith({
    String? peer,
    String? title,
    String? kind,
    String? username,
    String? preview,
    String? avatar,
    String? avatarPhotoId,
    int? avatarDcId,
    int? date,
    int? unread,
    bool? readOnly,
    bool? broadcast,
    bool? self,
    bool? contact,
    bool? bot,
    bool? pinned,
    bool? muted,
    int? topMessageId,
    int? readOutboxMaxId,
    int? memberCount,
    int? onlineCount,
  }) {
    return TelegramChat(
      peer: peer ?? this.peer,
      title: title ?? this.title,
      kind: kind ?? this.kind,
      username: username ?? this.username,
      preview: preview ?? this.preview,
      avatar: avatar ?? this.avatar,
      avatarPhotoId: avatarPhotoId ?? this.avatarPhotoId,
      avatarDcId: avatarDcId ?? this.avatarDcId,
      date: date ?? this.date,
      unread: unread ?? this.unread,
      readOnly: readOnly ?? this.readOnly,
      broadcast: broadcast ?? this.broadcast,
      self: self ?? this.self,
      contact: contact ?? this.contact,
      bot: bot ?? this.bot,
      pinned: pinned ?? this.pinned,
      muted: muted ?? this.muted,
      topMessageId: topMessageId ?? this.topMessageId,
      readOutboxMaxId: readOutboxMaxId ?? this.readOutboxMaxId,
      memberCount: memberCount ?? this.memberCount,
      onlineCount: onlineCount ?? this.onlineCount,
    );
  }

  static int parseMemberCountFromMap(Map<String, dynamic> json) {
    final raw = json['member_count'] ??
        json['members_count'] ??
        json['participants_count'] ??
        json['participant_count'] ??
        json['subscribers_count'] ??
        json['user_count'] ??
        json['count'];
    if (raw != null) {
      final parsed = int.tryParse(raw.toString().trim()) ?? 0;
      if (parsed > 0) return parsed;
    }
    final kindStr = (json['kind'] ?? '').toString();
    if (kindStr.isNotEmpty) {
      final m = RegExp(
        r'(\d+)\s*(?:位成员|名成员|人|members)\b',
        caseSensitive: false,
      ).firstMatch(kindStr);
      if (m != null) {
        return int.tryParse(m.group(1) ?? '') ?? 0;
      }
    }
    return 0;
  }

  static int parseOnlineCountFromMap(Map<String, dynamic> json) {
    final raw = json['online_count'] ?? json['online_members'];
    if (raw != null) {
      return int.tryParse(raw.toString().trim()) ?? 0;
    }
    return 0;
  }

  static bool _isTruthyMuteFlag(dynamic value) {
    if (value == true || value == 1) return true;
    if (value is String) {
      final lower = value.trim().toLowerCase();
      return lower == 'true' || lower == '1' || lower == 'yes' || lower == 'muted';
    }
    return false;
  }

  static bool parseMutedFromMap(Map<String, dynamic> json) {
    if (_isTruthyMuteFlag(json['muted']) ||
        _isTruthyMuteFlag(json['is_muted']) ||
        _isTruthyMuteFlag(json['isMuted']) ||
        _isTruthyMuteFlag(json['notification_muted']) ||
        _isTruthyMuteFlag(json['notifications_muted']) ||
        _isTruthyMuteFlag(json['silent']) ||
        _isTruthyMuteFlag(json['ignored']) ||
        _isTruthyMuteFlag(json['ignore']) ||
        _isTruthyMuteFlag(json['archived']) ||
        _isTruthyMuteFlag(json['is_archived'])) {
      return true;
    }
    final folderId = int.tryParse(
      (json['folder_id'] ?? json['folder'] ?? '').toString().trim(),
    );
    if (folderId == 1) {
      return true;
    }
    final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final muteUntil = int.tryParse(
      (json['mute_until'] ?? json['muteUntil'] ?? 0).toString().trim(),
    );
    if (muteUntil != null && muteUntil > nowSec) {
      return true;
    }
    final rawNotify = json['notify_settings'] ?? json['peer_notify_settings'];
    if (rawNotify is Map) {
      final notify = Map<String, dynamic>.from(rawNotify);
      if (_isTruthyMuteFlag(notify['muted']) ||
          _isTruthyMuteFlag(notify['silent']) ||
          _isTruthyMuteFlag(notify['ignored'])) {
        return true;
      }
      final nestedUntil = int.tryParse(
        (notify['mute_until'] ?? notify['muteUntil'] ?? 0).toString().trim(),
      );
      if (nestedUntil != null && nestedUntil > nowSec) {
        return true;
      }
    }
    return false;
  }

  factory TelegramChat.fromJson(Map<String, dynamic> json) {
    final kindStr = (json['kind'] ?? '').toString();
    final typeHint = (json['type'] ??
            json['peer_type'] ??
            json['chat_type'] ??
            '')
        .toString()
        .trim();
    final typeLower = typeHint.toLowerCase();
    final kindLower = kindStr.trim().toLowerCase();
    final isSelf = json['self'] == true || json['is_self'] == true;
    final isReadOnly = json['read_only'] == true || json['readOnly'] == true;
    final isSupergroup = json['megagroup'] == true ||
        json['supergroup'] == true ||
        typeLower == 'supergroup' ||
        typeLower == 'megagroup' ||
        kindLower.contains('超级群') ||
        kindLower.contains('supergroup') ||
        kindLower.contains('megagroup') ||
        kindLower.contains('论坛');
    final isBroadcast = json['broadcast'] == true ||
        json['is_broadcast'] == true ||
        (json['is_channel'] == true && !isSupergroup) ||
        typeLower == 'channel' ||
        typeLower == 'broadcast' ||
        kindLower.contains('频道') ||
        kindLower.contains('channel') ||
        kindLower.contains('broadcast');
    final parsedMemberCount = parseMemberCountFromMap(json);
    String rawPeerStr = (json['peer'] ?? '').toString().trim();
    if (rawPeerStr.isEmpty) {
      if (json['channel_id'] != null) {
        rawPeerStr = 'channel:${json['channel_id']}';
      } else if (json['chat_id'] != null) {
        rawPeerStr = 'chat:${json['chat_id']}';
      } else if (json['user_id'] != null) {
        rawPeerStr = 'user:${json['user_id']}';
      } else if (json['id'] != null) {
        rawPeerStr = json['id'].toString().trim();
      }
    }
    final canonicalPeer = resolveCanonicalPeer(
      rawPeer: rawPeerStr,
      kind: kindStr,
      typeHint: typeHint,
      broadcast: isBroadcast,
      readOnly: isReadOnly,
      self: isSelf,
      memberCount: parsedMemberCount,
    );
    final parsedTitle = (json['title'] ?? '未命名会话').toString();
    final parsedUsername = (json['username'] ?? '')
        .toString()
        .trim()
        .replaceFirst(RegExp(r'^@+'), '');
    final parsedPreview = (json['preview'] ?? '').toString();
    final isBotPeer = !isSelf &&
        !isBroadcast &&
        !isSupergroup &&
        !canonicalPeer.startsWith('channel:') &&
        !canonicalPeer.startsWith('chat:') &&
        (json['bot'] == true ||
            json['is_bot'] == true ||
            typeLower == 'bot' ||
            kindLower.contains('机器人') ||
            kindLower == 'bot' ||
            looksLikeBotIdentity(
              title: parsedTitle,
              username: parsedUsername,
              preview: parsedPreview,
            ));
    final normalizedKind =
        isBotPeer && (kindStr.trim().isEmpty || kindStr.trim() == '私聊')
            ? '机器人'
            : kindStr;
    return TelegramChat(
      peer: canonicalPeer,
      title: parsedTitle,
      kind: normalizedKind,
      username: parsedUsername,
      preview: parsedPreview,
      avatar: (json['avatar'] ??
              json['photo'] ??
              json['icon'] ??
              json['avatar_url'] ??
              '')
          .toString()
          .trim(),
      avatarPhotoId: (json['avatar_photo_id'] ?? '').toString().trim(),
      avatarDcId: int.tryParse((json['avatar_dc_id'] ?? 0).toString()) ?? 0,
      date: int.tryParse((json['date'] ?? 0).toString()) ?? 0,
      unread: int.tryParse((json['unread'] ?? 0).toString()) ?? 0,
      readOnly: isReadOnly,
      broadcast: isBroadcast ||
          (isReadOnly &&
              !isSelf &&
              !isSupergroup &&
              canonicalPeer.startsWith('channel:')),
      self: isSelf,
      contact: json['contact'] == true,
      bot: isBotPeer,
      pinned: json['pinned'] == true || json['is_pinned'] == true,
      muted: parseMutedFromMap(json),
      topMessageId: int.tryParse((json['top_message_id'] ?? 0).toString()) ?? 0,
      readOutboxMaxId:
          int.tryParse((json['read_outbox_max_id'] ?? 0).toString()) ?? 0,
      memberCount: parsedMemberCount,
      onlineCount: parseOnlineCountFromMap(json),
    );
  }
}

class TelegramAttachment {
  final String kind; // video, photo, file, audio
  final String name;
  final String fileName;
  final String title;
  final String performer;
  final bool voice;
  final int size;
  final String mimeType;
  final int duration;
  final int width;
  final int height;
  final String url;
  final String thumbnail;
  final bool hasThumbnail;

  const TelegramAttachment({
    required this.kind,
    this.name = '',
    this.fileName = '',
    this.title = '',
    this.performer = '',
    this.voice = false,
    this.size = 0,
    this.mimeType = '',
    this.duration = 0,
    this.width = 0,
    this.height = 0,
    this.url = '',
    this.thumbnail = '',
    this.hasThumbnail = false,
  });

  String get displayName =>
      fileName.isNotEmpty
          ? fileName
          : (name.isNotEmpty
              ? name
              : (title.isNotEmpty ? title : '媒体文件'));

  bool get isVideo {
    final k = kind.toLowerCase();
    final m = mimeType.toLowerCase();
    if (k == 'video' || k == 'video_note' || k == 'round_video') return true;
    if ((k == 'gif' || k == 'animation') && m != 'image/gif') return true;
    if (m.startsWith('video/')) return true;
    final lowerName = displayName.toLowerCase();
    return RegExp(
      r'\.(mp4|mkv|mov|webm|m4v|avi|flv|ts|m2ts|mts|rmvb|rm|wmv|3gp|mpg|mpeg|vob|ogv)$',
    ).hasMatch(lowerName);
  }

  /// True for Telegram animated GIFs (either `image/gif` or Telegram's silent looping `.mp4` animations).
  bool get isGifAnimation {
    if (isSticker) return false;
    final k = kind.toLowerCase();
    if (k == 'gif' || k == 'animation') return true;
    final m = mimeType.toLowerCase();
    if (m == 'image/gif') return true;
    final lowerName = displayName.toLowerCase();
    if (lowerName.endsWith('.gif') || lowerName.endsWith('.gif.mp4')) {
      return true;
    }
    if (isVideo &&
        duration > 0 &&
        duration <= 30 &&
        (lowerName.startsWith('animation') || lowerName.startsWith('gif_'))) {
      return true;
    }
    return false;
  }

  /// True for circular Telegram Video Notes (`video_note` / `round_video`).
  bool get isVideoNote {
    final k = kind.toLowerCase();
    if (k == 'video_note' || k == 'round_video') return true;
    final lowerName = displayName.toLowerCase();
    return isVideo &&
        width > 0 &&
        width == height &&
        width <= 480 &&
        lowerName.contains('video_note');
  }

  String get resolutionLabel =>
      (width > 0 && height > 0) ? '$width×$height' : '';

  String get formatBadge {
    if (isGifAnimation) return 'GIF';
    final lower = displayName.toLowerCase();
    final dot = lower.lastIndexOf('.');
    if (dot >= 0 && dot + 1 < lower.length) {
      final ext = lower.substring(dot + 1).toUpperCase();
      if (ext.length <= 5) return ext;
    }
    final m = mimeType.toLowerCase();
    if (m.contains('/')) {
      final sub = m.split('/').last.split(';').first.trim().toUpperCase();
      if (sub.isNotEmpty && sub.length <= 6) return sub;
    }
    return isVideo ? 'VIDEO' : (isPhoto ? 'PHOTO' : 'FILE');
  }

  bool get isPhoto {
    final k = kind.toLowerCase();
    if (k == 'photo' || k == 'image') return true;
    final m = mimeType.toLowerCase();
    if (m.startsWith('image/')) return true;
    final lowerName = displayName.toLowerCase();
    return RegExp(
      r'\.(jpg|jpeg|png|webp|gif|bmp|heic|heif|avif|ico|tif|tiff)$',
    ).hasMatch(lowerName);
  }

  bool get isAudio {
    final k = kind.toLowerCase();
    if (k == 'audio' || k == 'voice') return true;
    final m = mimeType.toLowerCase();
    if (m.startsWith('audio/')) return true;
    final lowerName = displayName.toLowerCase();
    return RegExp(
      r'\.(mp3|m4a|aac|ogg|oga|opus|wav|wave|flac|wma|ape|mac|alac|aiff|aif|aifc|dsf|dff|wv|tta|tak|ac3|dts|mka|amr|mid|midi)$',
    ).hasMatch(lowerName);
  }

  /// True for voice notes (Telegram voice messages: `.ogg`/`.oga`/`.opus`/`.m4a`/`.wav` recorded voice notes, or `voice == true`).
  bool get isVoiceMessage {
    if (!isAudio) return false;
    if (voice || kind.toLowerCase() == 'voice') return true;
    if (title.trim().isNotEmpty || performer.trim().isNotEmpty) return false;
    final m = mimeType.toLowerCase();
    final lowerName = displayName.toLowerCase();
    if (lowerName.startsWith('voice_') || lowerName.startsWith('voice-')) {
      return true;
    }
    if (m.contains('ogg') ||
        m.contains('opus') ||
        RegExp(r'\.(ogg|oga|opus)$').hasMatch(lowerName)) {
      // Official Telegram names voice messages `audio_YYYY-MM-DD_HH-MM-SS.ogg` or leaves fileName empty
      if (fileName.isEmpty ||
          lowerName.startsWith('audio_') ||
          lowerName.startsWith('voice')) {
        return true;
      }
    }
    return false;
  }

  /// True for music tracks (songs / audio files with ID3 metadata or standard music formats like MP3/FLAC/M4A/WAV).
  bool get isMusic => isAudio && !isVoiceMessage;

  /// True for Telegram `.tgs` animated Lottie stickers (`AnimatedSticker.tgs`, `application/x-tgsticker`).
  bool get isTgsSticker {
    final k = kind.toLowerCase();
    final m = mimeType.toLowerCase();
    final lowerName = displayName.toLowerCase();
    return m == 'application/x-tgsticker' ||
        lowerName.endsWith('.tgs') ||
        lowerName == 'animatedsticker.tgs' ||
        (k == 'sticker' &&
            (m.contains('tgsticker') || lowerName.endsWith('.tgs')));
  }

  /// True for Telegram `.webm` video stickers (`AnimatedSticker.webm`, `sticker.webm`).
  bool get isWebmSticker {
    final k = kind.toLowerCase();
    final lowerName = displayName.toLowerCase();
    return lowerName == 'animatedsticker.webm' ||
        lowerName == 'sticker.webm' ||
        (k == 'sticker' && lowerName.endsWith('.webm')) ||
        (lowerName.contains('sticker') && lowerName.endsWith('.webm'));
  }

  /// True for Telegram `.webp` static stickers (`sticker.webp`).
  bool get isWebpSticker {
    final k = kind.toLowerCase();
    final m = mimeType.toLowerCase();
    final lowerName = displayName.toLowerCase();
    return lowerName == 'sticker.webp' ||
        lowerName == 'animatedsticker.webp' ||
        (k == 'sticker' &&
            (lowerName.endsWith('.webp') || m == 'image/webp')) ||
        (lowerName.contains('sticker') && lowerName.endsWith('.webp'));
  }

  /// True for any Telegram sticker (`.tgs` animated Lottie sticker, `.webm` video sticker, or `.webp` sticker).
  bool get isSticker =>
      isTgsSticker ||
      isWebmSticker ||
      isWebpSticker ||
      kind.toLowerCase() == 'sticker';

  /// Official Telegram music title resolution:
  /// 1. ID3 `title` if present
  /// 2. Parsed track title from `"Performer - Title.ext"` filename pattern
  /// 3. Filename with extension stripped
  String get musicTitle {
    final cleanTitle = title.trim();
    if (cleanTitle.isNotEmpty) return cleanTitle;
    final raw = fileName.trim().isNotEmpty ? fileName.trim() : name.trim();
    if (raw.isEmpty) return isVoiceMessage ? '语音消息' : '未知曲目';
    final withoutExt = raw.replaceFirst(
      RegExp(r'\.[a-zA-Z0-9]{2,5}$'),
      '',
    );
    final dashIdx = withoutExt.indexOf(' - ');
    if (dashIdx > 0 && dashIdx + 3 < withoutExt.length) {
      return withoutExt.substring(dashIdx + 3).trim();
    }
    return withoutExt.trim().isNotEmpty ? withoutExt.trim() : raw;
  }

  /// Official Telegram music performer/artist resolution:
  /// 1. ID3 `performer` if present
  /// 2. Parsed artist from `"Performer - Title.ext"` filename pattern
  /// 3. Fallback `'未知艺术家'` (or `'语音消息'` for voice notes)
  String get musicPerformer {
    final cleanPerformer = performer.trim();
    if (cleanPerformer.isNotEmpty) return cleanPerformer;
    final raw = fileName.trim().isNotEmpty ? fileName.trim() : name.trim();
    if (raw.isNotEmpty) {
      final withoutExt = raw.replaceFirst(
        RegExp(r'\.[a-zA-Z0-9]{2,5}$'),
        '',
      );
      final dashIdx = withoutExt.indexOf(' - ');
      if (dashIdx > 0 && dashIdx + 3 < withoutExt.length) {
        final artist = withoutExt.substring(0, dashIdx).trim();
        if (artist.isNotEmpty) return artist;
      }
    }
    return isVoiceMessage ? '语音消息' : '未知艺术家';
  }

  bool get isVisualMedia => isVideo || isPhoto;

  bool get isValid =>
      url.trim().isNotEmpty ||
      thumbnail.trim().isNotEmpty ||
      hasThumbnail ||
      size > 0 ||
      name.trim().isNotEmpty ||
      fileName.trim().isNotEmpty ||
      title.trim().isNotEmpty ||
      duration > 0;

  String get formattedSize {
    if (size <= 0) return '';
    if (size < 1024) return '$size B';
    if (size < 1024 * 1024) return '${(size / 1024).toStringAsFixed(1)} KB';
    if (size < 1024 * 1024 * 1024) {
      return '${(size / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(size / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }

  factory TelegramAttachment.fromJson(Map<String, dynamic> json) {
    return TelegramAttachment(
      kind: (json['kind'] ?? 'file').toString(),
      name: (json['name'] ?? '').toString(),
      fileName: (json['file_name'] ?? '').toString(),
      title: (json['title'] ?? '').toString(),
      performer: (json['performer'] ?? '').toString(),
      voice: json['voice'] == true,
      size: int.tryParse((json['size'] ?? 0).toString()) ?? 0,
      mimeType: (json['mime_type'] ?? '').toString(),
      duration: int.tryParse((json['duration'] ?? 0).toString()) ?? 0,
      width: int.tryParse((json['width'] ?? 0).toString()) ?? 0,
      height: int.tryParse((json['height'] ?? 0).toString()) ?? 0,
      url: (json['url'] ?? '').toString(),
      thumbnail: (json['thumbnail'] ?? '').toString(),
      hasThumbnail: json['has_thumbnail'] == true,
    );
  }
}

class TelegramMessageButton {
  final String text;
  final String kind; // 'callback', 'url', 'text', or unsupported
  final String url;
  final String token;

  const TelegramMessageButton({
    required this.text,
    this.kind = 'callback',
    this.url = '',
    this.token = '',
  });

  bool get isUrl => kind == 'url' && url.isNotEmpty;
  bool get isInteractive => kind == 'callback' || kind == 'text';
  bool get isReplyKeyboardText => kind == 'text';
  bool get isInlineButton => kind != 'text';
  bool get isSupported => isUrl || isInteractive;

  factory TelegramMessageButton.fromJson(Map<String, dynamic> json) {
    final rawUrl = (json['url'] ?? '').toString().trim();
    final rawKind = (json['kind'] ??
            json['type'] ??
            (rawUrl.isNotEmpty ? 'url' : 'callback'))
        .toString()
        .trim()
        .toLowerCase();
    return TelegramMessageButton(
      text: (json['text'] ?? json['label'] ?? '').toString(),
      kind: rawKind,
      url: rawUrl,
      token:
          (json['token'] ?? json['data'] ?? json['callback_data'] ?? '').toString(),
    );
  }
}

class TelegramButtonActionResult {
  final String notice;
  final bool alert;
  final String url;
  final TelegramMessage? message;

  const TelegramButtonActionResult({
    this.notice = '',
    this.alert = false,
    this.url = '',
    this.message,
  });

  factory TelegramButtonActionResult.fromJson(Map<String, dynamic> json) {
    final rawMsg = json['message'];
    return TelegramButtonActionResult(
      notice: (json['notice'] ?? json['message_text'] ?? '').toString(),
      alert: json['alert'] == true,
      url: (json['url'] ?? '').toString().trim(),
      message: rawMsg is Map<String, dynamic>
          ? TelegramMessage.fromJson(rawMsg)
          : null,
    );
  }
}

class TelegramTextLink {
  final int offset;
  final int length;
  final String url;

  const TelegramTextLink({
    required this.offset,
    required this.length,
    required this.url,
  });

  bool get isValid => offset >= 0 && length > 0 && url.trim().isNotEmpty;

  static String sanitizeUrl(String raw) {
    var u = raw.trim();
    if (u.isEmpty) return '';
    // Strip unclosed trailing Chinese parenthesis annotation e.g. `https://api.cottoken.com（无免费额度，支持`
    final openParenIdx = u.indexOf('（');
    if (openParenIdx > 0 && !u.substring(openParenIdx).contains('）')) {
      u = u.substring(0, openParenIdx).trim();
    }
    return u;
  }

  factory TelegramTextLink.fromJson(Map<String, dynamic> json) {
    return TelegramTextLink(
      offset: int.tryParse((json['offset'] ?? -1).toString()) ?? -1,
      length: int.tryParse((json['length'] ?? 0).toString()) ?? 0,
      url: sanitizeUrl((json['url'] ?? '').toString()),
    );
  }

  Map<String, dynamic> toJson() => {
        'offset': offset,
        'length': length,
        'url': url,
      };
}

class TelegramWebPage {
  final String url;
  final String displayUrl;
  final String siteName;
  final String title;
  final String description;
  final String type;
  final String author;
  final String imageUrl;
  final String thumbnail;
  final String faviconUrl;
  final String extra;
  final int duration;
  final bool isLargeImage;

  const TelegramWebPage({
    required this.url,
    this.displayUrl = '',
    this.siteName = '',
    this.title = '',
    this.description = '',
    this.type = '',
    this.author = '',
    this.imageUrl = '',
    this.thumbnail = '',
    this.faviconUrl = '',
    this.extra = '',
    this.duration = 0,
    this.isLargeImage = false,
  });

  bool get isValid => url.trim().isNotEmpty;

  bool get hasUsefulMetadata =>
      title.trim().isNotEmpty ||
      description.trim().isNotEmpty ||
      siteName.trim().isNotEmpty ||
      hasImage;

  bool get hasImage => imageUrl.trim().isNotEmpty || thumbnail.trim().isNotEmpty;

  String get resolvedImageSource =>
      imageUrl.trim().isNotEmpty ? imageUrl.trim() : thumbnail.trim();

  String get resolvedDisplayUrl {
    final explicit = displayUrl.trim();
    if (explicit.isNotEmpty) return explicit;
    final uri = Uri.tryParse(url.contains('://') ? url : 'https://$url');
    if (uri == null || uri.host.isEmpty) return url.trim();
    return uri.host.replaceFirst(RegExp(r'^www\.'), '');
  }

  String get resolvedSiteName {
    final s = siteName.trim();
    if (s.isNotEmpty) return s;
    final uri = Uri.tryParse(url.contains('://') ? url : 'https://$url');
    if (uri == null || uri.host.isEmpty) return '';
    final host = uri.host.replaceFirst(RegExp(r'^www\.'), '');
    if (host == 't.me' || host == 'telegram.me' || host == 'telegram.dog') {
      return 'Telegram';
    }
    return host;
  }

  TelegramWebPage copyWith({
    String? url,
    String? displayUrl,
    String? siteName,
    String? title,
    String? description,
    String? type,
    String? author,
    String? imageUrl,
    String? thumbnail,
    String? faviconUrl,
    String? extra,
    int? duration,
    bool? isLargeImage,
  }) {
    return TelegramWebPage(
      url: url ?? this.url,
      displayUrl: displayUrl ?? this.displayUrl,
      siteName: siteName ?? this.siteName,
      title: title ?? this.title,
      description: description ?? this.description,
      type: type ?? this.type,
      author: author ?? this.author,
      imageUrl: imageUrl ?? this.imageUrl,
      thumbnail: thumbnail ?? this.thumbnail,
      faviconUrl: faviconUrl ?? this.faviconUrl,
      extra: extra ?? this.extra,
      duration: duration ?? this.duration,
      isLargeImage: isLargeImage ?? this.isLargeImage,
    );
  }

  factory TelegramWebPage.fromJson(Map<String, dynamic> json) {
    String pickString(List<String> keys) {
      for (final k in keys) {
        final v = json[k];
        if (v != null) {
          final s = v.toString().trim();
          if (s.isNotEmpty) return s;
        }
      }
      return '';
    }

    final rawPhoto = json['photo'];
    String nestedImage = '';
    String nestedThumb = '';
    if (rawPhoto is String) {
      if (rawPhoto.startsWith('data:') || rawPhoto.length > 160) {
        nestedThumb = rawPhoto.trim();
      } else {
        nestedImage = rawPhoto.trim();
      }
    } else if (rawPhoto is Map) {
      nestedImage = (rawPhoto['url'] ??
              rawPhoto['image_url'] ??
              rawPhoto['photo_url'] ??
              '')
          .toString()
          .trim();
      nestedThumb = (rawPhoto['thumbnail'] ?? rawPhoto['thumb'] ?? '')
          .toString()
          .trim();
    }

    final rawUrl = TelegramTextLink.sanitizeUrl(
      pickString(['url', 'href', 'link', 'display_url']),
    );
    final rawImage = pickString(['image_url', 'photo_url', 'image', 'cover']);
    final rawThumb = pickString(['thumbnail', 'thumb', 'preview_image']);
    final rawWidth = int.tryParse(
          (json['width'] ?? json['embed_width'] ?? 0).toString(),
        ) ??
        0;
    final rawHeight = int.tryParse(
          (json['height'] ?? json['embed_height'] ?? 0).toString(),
        ) ??
        0;

    return TelegramWebPage(
      url: rawUrl,
      displayUrl: pickString(['display_url', 'displayUrl', 'host', 'domain']),
      siteName: pickString(['site_name', 'siteName', 'site', 'publisher']),
      title: pickString(['title', 'name']),
      description: pickString(['description', 'summary', 'excerpt']),
      type: pickString(['type', 'kind']),
      author: pickString(['author', 'creator']),
      imageUrl: rawImage.isNotEmpty ? rawImage : nestedImage,
      thumbnail: rawThumb.isNotEmpty ? rawThumb : nestedThumb,
      faviconUrl: pickString(['favicon_url', 'favicon', 'icon', 'icon_url']),
      extra: pickString(['extra', 'subtitle', 'meta']),
      duration: int.tryParse((json['duration'] ?? 0).toString()) ?? 0,
      isLargeImage: json['is_large_image'] == true ||
          json['large_media'] == true ||
          (rawWidth >= 320 && rawWidth > rawHeight),
    );
  }

  Map<String, dynamic> toJson() => {
        'url': url,
        if (displayUrl.isNotEmpty) 'display_url': displayUrl,
        if (siteName.isNotEmpty) 'site_name': siteName,
        if (title.isNotEmpty) 'title': title,
        if (description.isNotEmpty) 'description': description,
        if (type.isNotEmpty) 'type': type,
        if (author.isNotEmpty) 'author': author,
        if (imageUrl.isNotEmpty) 'image_url': imageUrl,
        if (thumbnail.isNotEmpty) 'thumbnail': thumbnail,
        if (faviconUrl.isNotEmpty) 'favicon_url': faviconUrl,
        if (extra.isNotEmpty) 'extra': extra,
        if (duration > 0) 'duration': duration,
        if (isLargeImage) 'is_large_image': true,
      };
}

class TelegramMessage {
  final int id;
  final int date;
  final String sender;
  final String senderAvatar;
  final String text;
  final bool outgoing;
  final bool silent;
  final String groupedId;
  final int replyToId;
  final String replyToSender;
  final String replyToText;
  final List<String> links;
  final List<TelegramTextLink> textLinks;
  final List<List<TelegramMessageButton>> buttons;
  final TelegramAttachment? attachment;
  final TelegramWebPage? webPage;
  final String actionType;
  final String callReason;
  final int callDuration;
  final bool callVideo;
  final String forwardedFrom;
  final String forwardedFromPeer;
  final int views;
  final bool edited;
  final bool pinned;

  const TelegramMessage({
    required this.id,
    this.date = 0,
    this.sender = '',
    this.senderAvatar = '',
    this.text = '',
    this.outgoing = false,
    this.silent = false,
    this.groupedId = '',
    this.replyToId = 0,
    this.replyToSender = '',
    this.replyToText = '',
    this.links = const [],
    this.textLinks = const [],
    this.buttons = const [],
    this.attachment,
    this.webPage,
    this.actionType = '',
    this.callReason = '',
    this.callDuration = 0,
    this.callVideo = false,
    this.forwardedFrom = '',
    this.forwardedFromPeer = '',
    this.views = 0,
    this.edited = false,
    this.pinned = false,
  });

  static const String kUnsupportedPlaceholder = '[暂不支持的消息类型]';

  bool get hasButtons => buttons.any((row) => row.isNotEmpty);

  bool get hasInlineButtons =>
      buttons.any((row) => row.any((b) => b.isInlineButton));

  bool get hasReplyKeyboardButtons =>
      buttons.any((row) => row.any((b) => b.isReplyKeyboardText));

  List<List<TelegramMessageButton>> get inlineButtonRows => [
        for (final row in buttons)
          if (row.any((b) => b.isInlineButton))
            [
              for (final b in row)
                if (b.isInlineButton) b,
            ],
      ];

  List<List<TelegramMessageButton>> get replyKeyboardRows => [
        for (final row in buttons)
          if (row.any((b) => b.isReplyKeyboardText))
            [
              for (final b in row)
                if (b.isReplyKeyboardText) b,
            ],
      ];

  bool get isUnsupportedPlaceholderText =>
      text.trim() == kUnsupportedPlaceholder;

  bool get isStandaloneUnsupportedCard =>
      isUnsupportedPlaceholderText &&
      !hasButtons &&
      links.isEmpty &&
      textLinks.isEmpty &&
      (attachment == null || !attachment!.isValid);

  static final RegExp _clientForwardHeaderRegex = RegExp(
    r'^📤\s*\[转发自\s+([^\]]+)\]\s*(?:\r?\n|$)',
  );

  String get effectiveForwardedFrom {
    if (forwardedFrom.trim().isNotEmpty) return forwardedFrom.trim();
    final match = _clientForwardHeaderRegex.firstMatch(text);
    if (match != null) {
      return (match.group(1) ?? '').trim();
    }
    return '';
  }

  String get bodyTextWithoutForwardPrefix {
    if (textLinks.isNotEmpty) return text;
    final match = _clientForwardHeaderRegex.firstMatch(text);
    if (match != null) {
      return text.substring(match.end);
    }
    return text;
  }

  /// Body text safe for bubble rendering: suppresses backend `[暂不支持的消息类型]`
  /// placeholder whenever the message carries bot buttons, links, or valid media.
  String get cleanBodyTextForBubble {
    final raw = bodyTextWithoutForwardPrefix;
    if (raw.trim() == kUnsupportedPlaceholder &&
        (hasButtons ||
            links.isNotEmpty ||
            textLinks.isNotEmpty ||
            (attachment != null && attachment!.isValid))) {
      return '';
    }
    return raw;
  }

  String get formattedViews {
    if (views <= 0) return '';
    if (views < 1000) return '$views';
    if (views < 10000) return '${(views / 1000).toStringAsFixed(1)}K';
    if (views < 1000000) return '${(views / 10000).toStringAsFixed(1)}W';
    return '${(views / 1000000).toStringAsFixed(1)}M';
  }

  /// True if this message is a voice/video call record (e.g. Missed Call `未接来电`, cancelled/declined call, or completed call).
  bool get isPhoneCall {
    final act = actionType.toLowerCase();
    if (act.contains('call') || callReason.isNotEmpty || callDuration > 0) {
      return true;
    }
    final t = text.trim();
    if (t.isEmpty) return false;
    return t.contains('未接来电') ||
        t.contains('未接通话') ||
        t.contains('未接视频通话') ||
        t.contains('未接语音通话') ||
        t.contains('已取消通话') ||
        t.contains('已取消语音通话') ||
        t.contains('已取消视频通话') ||
        t.contains('已拒绝通话') ||
        t.contains('已拒绝语音通话') ||
        t.contains('已拒绝视频通话') ||
        t.contains('对方忙线') ||
        t.contains('通话中断') ||
        t.startsWith('📞') ||
        t.startsWith('📹') ||
        RegExp(
          r'^(语音通话|视频通话|通话时长|Missed Call|Outgoing Call|Incoming Call|Cancelled Call|Declined Call)',
          caseSensitive: false,
        ).hasMatch(t);
  }

  /// True if this call was missed, declined, busy, or cancelled without connecting.
  bool get isMissedOrFailedCall {
    if (!isPhoneCall) return false;
    final r = callReason.toLowerCase();
    if (r.contains('missed') || r.contains('busy') || r.contains('disconnect')) {
      return true;
    }
    if (r.contains('hangup') && callDuration <= 0) {
      return true;
    }
    final t = text.trim();
    return t.contains('未接') ||
        t.contains('已取消') ||
        t.contains('已拒绝') ||
        t.contains('忙线') ||
        t.contains('中断') ||
        t.toLowerCase().contains('missed') ||
        t.toLowerCase().contains('declined') ||
        t.toLowerCase().contains('cancelled');
  }

  /// True if this call is a video call (`视频通话`).
  bool get isVideoCall {
    if (callVideo) return true;
    final t = text.trim();
    return t.contains('视频通话') || t.startsWith('📹');
  }

  /// True if this message is a Telegram service/system notification (`[服务消息]`, pin message, member join/leave/invite/create, etc.).
  bool get isServiceMessage {
    if (isPhoneCall) return false;
    final act = actionType.trim().toLowerCase();
    if (act.isNotEmpty && act != 'message') return true;
    final t = text.trim();
    if (t == '[服务消息]') return true;
    if (attachment == null && t.isNotEmpty && !t.contains('\n')) {
      if (t.startsWith('📌') ||
          t.startsWith('👤') ||
          t.startsWith('✏️') ||
          t.startsWith('🖼️') ||
          t.startsWith('✨') ||
          t.startsWith('🧹') ||
          t.startsWith('📸') ||
          t.startsWith('👋')) {
        return true;
      }
      if (sender.trim().isEmpty &&
          (t.contains('置顶了一条消息') ||
              t.contains('加入了群组') ||
              t.contains('退出了群组') ||
              t.contains('清空了聊天记录') ||
              t.contains('截取了聊天屏幕'))) {
        return true;
      }
      if (RegExp(
        r'^(?:.+?\s+)?(?:邀请(?:了)?\s+.+?\s+加入(?:了)?(?:群组|本群)|加入了群组|通过邀请链接加入(?:了)?群组|批准了\s+.+?\s+加入(?:了)?群组|将\s+.+?\s+(?:移出了|添加到(?:了)?|拉进(?:了)?)群组|退出了群组|离开了群组|被移出了群组|创建了群组|置顶了一条消息|清空了聊天记录|截取了聊天屏幕|joined the group|left the group|was removed|added\s+.+?\s+to the group)$',
        caseSensitive: false,
      ).hasMatch(t)) {
        return true;
      }
    }
    return false;
  }

  /// Human-readable primary title for a call or service message.
  /// Note: In 1-on-1 user chats (`peer.startsWith('user:')`), when the backend returns generic `"[服务消息]"`
  /// with `sender: ""`, it is almost always a Phone/Video Call (`MessageActionPhoneCall` such as `未接来电`)!
  String resolvedCallTitle({required bool isPrivateUserChat}) {
    final t = text.trim();
    if (t.isNotEmpty && t != '[服务消息]') {
      return t
          .replaceFirst(RegExp(r'^[📞📹]\s*'), '')
          .replaceFirst(RegExp(r'\s*\([0-9:]+\)\s*$'), '')
          .trim();
    }
    final callLabel = isVideoCall ? '视频通话' : '语音通话';
    final r = callReason.toLowerCase();
    if (r.contains('missed')) {
      return outgoing ? '已取消$callLabel' : (isVideoCall ? '未接视频通话' : '未接来电');
    }
    if (r.contains('busy')) {
      return outgoing ? '对方忙线' : '未接来电 (忙线)';
    }
    if (r.contains('disconnect')) {
      return '通话中断';
    }
    if (callDuration > 0) {
      return callLabel;
    }
    if (t == '[服务消息]' && isPrivateUserChat) {
      return outgoing ? '已取消语音通话' : '未接来电 / 语音通话';
    }
    return outgoing ? '已取消$callLabel' : '未接来电';
  }

  /// Human-readable subtitle for a call card (duration or call status).
  String resolvedCallSubtitle({required bool isPrivateUserChat}) {
    if (callDuration > 0) {
      final m = (callDuration ~/ 60).toString().padLeft(2, '0');
      final s = (callDuration % 60).toString().padLeft(2, '0');
      return '通话时长 $m:$s';
    }
    final durMatch = RegExp(r'\(([0-9]{1,2}:[0-9]{2}(?::[0-9]{2})?)\)').firstMatch(text);
    if (durMatch != null) {
      return '通话时长 ${durMatch.group(1)}';
    }
    if (text.trim() == '[服务消息]' && isPrivateUserChat) {
      return outgoing ? '拨出的通话' : '未接来电或通话记录';
    }
    if (isMissedOrFailedCall) {
      return outgoing ? '对方未接听' : '未接听，点击可回复消息';
    }
    return isVideoCall ? 'Telegram 视频通话' : 'Telegram 语音通话';
  }

  /// Human-readable preview text for the dialog sidebar and notifications.
  String resolvedPreviewText({
    required bool isPrivateUserChat,
    bool isBotChat = false,
  }) {
    final t = text.trim();
    if (t == '[服务消息]' && isBotChat) {
      return '🤖 机器人服务通知';
    }
    if (isPhoneCall || (t == '[服务消息]' && isPrivateUserChat && !isBotChat)) {
      final icon = isVideoCall ? '📹' : '📞';
      final title = resolvedCallTitle(isPrivateUserChat: isPrivateUserChat);
      if (callDuration > 0) {
        final m = (callDuration ~/ 60).toString().padLeft(2, '0');
        final s = (callDuration % 60).toString().padLeft(2, '0');
        return '$icon $title ($m:$s)';
      }
      return '$icon $title';
    }
    if (t == '[服务消息]') {
      return '系统服务消息';
    }
    if (t == kUnsupportedPlaceholder) {
      if (hasButtons) {
        final labels = buttons
            .expand((r) => r)
            .map((b) => b.text.trim())
            .where((s) => s.isNotEmpty)
            .take(3)
            .toList();
        if (labels.isNotEmpty) {
          return '🤖 ${labels.join(' / ')}';
        }
      }
      return '🤖 互动卡片消息';
    }
    if (t.isNotEmpty) {
      if (t.contains('||')) {
        return t.replaceAll(RegExp(r'\|\|([^\n|]+?)\|\|'), '▒▒剧透▒▒');
      }
      return t;
    }
    if (attachment != null && attachment!.isValid) {
      if (attachment!.isSticker) {
        return attachment!.isTgsSticker ? '[动态贴纸]' : '[表情贴纸]';
      }
      if (attachment!.isVideo) return '[视频] ${attachment!.displayName}';
      if (attachment!.isPhoto) return '[图片] ${attachment!.displayName}';
      if (attachment!.isVoiceMessage) return '[语音消息]';
      if (attachment!.isMusic) return '[音乐] ${attachment!.musicTitle}';
      return '[文件] ${attachment!.displayName}';
    }
    if (hasButtons) {
      final labels = buttons
          .expand((r) => r)
          .map((b) => b.text.trim())
          .where((s) => s.isNotEmpty)
          .take(3)
          .toList();
      if (labels.isNotEmpty) {
        return '🤖 ${labels.join(' / ')}';
      }
    }
    return '';
  }

  bool get hasRenderableContent =>
      text.trim().isNotEmpty ||
      (attachment != null && attachment!.isValid) ||
      (webPage != null && webPage!.isValid) ||
      hasButtons ||
      links.isNotEmpty ||
      textLinks.isNotEmpty ||
      isPhoneCall ||
      isServiceMessage;

  TelegramMessage copyWith({
    int? id,
    int? date,
    String? sender,
    String? senderAvatar,
    String? text,
    bool? outgoing,
    bool? silent,
    String? groupedId,
    int? replyToId,
    String? replyToSender,
    String? replyToText,
    List<String>? links,
    List<TelegramTextLink>? textLinks,
    List<List<TelegramMessageButton>>? buttons,
    TelegramAttachment? attachment,
    TelegramWebPage? webPage,
    String? actionType,
    String? callReason,
    int? callDuration,
    bool? callVideo,
    String? forwardedFrom,
    String? forwardedFromPeer,
    int? views,
    bool? edited,
    bool? pinned,
  }) {
    return TelegramMessage(
      id: id ?? this.id,
      date: date ?? this.date,
      sender: sender ?? this.sender,
      senderAvatar: senderAvatar ?? this.senderAvatar,
      text: text ?? this.text,
      outgoing: outgoing ?? this.outgoing,
      silent: silent ?? this.silent,
      groupedId: groupedId ?? this.groupedId,
      replyToId: replyToId ?? this.replyToId,
      replyToSender: replyToSender ?? this.replyToSender,
      replyToText: replyToText ?? this.replyToText,
      links: links ?? this.links,
      textLinks: textLinks ?? this.textLinks,
      buttons: buttons ?? this.buttons,
      attachment: attachment ?? this.attachment,
      webPage: webPage ?? this.webPage,
      actionType: actionType ?? this.actionType,
      callReason: callReason ?? this.callReason,
      callDuration: callDuration ?? this.callDuration,
      callVideo: callVideo ?? this.callVideo,
      forwardedFrom: forwardedFrom ?? this.forwardedFrom,
      forwardedFromPeer: forwardedFromPeer ?? this.forwardedFromPeer,
      views: views ?? this.views,
      edited: edited ?? this.edited,
      pinned: pinned ?? this.pinned,
    );
  }

  Map<String, dynamic> toPinCacheJson() {
    final att = attachment;
    return <String, dynamic>{
      'id': id,
      'date': date,
      'sender': sender,
      'text': text,
      'outgoing': outgoing,
      'silent': silent,
      'grouped_id': groupedId,
      'reply_to_id': replyToId,
      'forwarded_from': forwardedFrom,
      'views': views,
      'edited': edited,
      'pinned': true,
      if (att != null && att.isValid)
        'attachment': <String, dynamic>{
          'kind': att.kind,
          'name': att.name,
          'file_name': att.fileName,
          'title': att.title,
          'performer': att.performer,
          'voice': att.voice,
          'size': att.size,
          'mime_type': att.mimeType,
          'duration': att.duration,
          'width': att.width,
          'height': att.height,
          'url': att.url,
          if (att.thumbnail.length <= 4096) 'thumbnail': att.thumbnail,
          'has_thumbnail': att.hasThumbnail,
        },
    };
  }

  static List<List<TelegramMessageButton>> _parseButtonRows(dynamic rawButtons) {
    if (rawButtons == null) return const [];
    final rows = <List<TelegramMessageButton>>[];
    if (rawButtons is List) {
      final flatRow = <TelegramMessageButton>[];
      for (final rowItem in rawButtons) {
        if (rowItem is List) {
          final parsedRow = <TelegramMessageButton>[];
          for (final cell in rowItem) {
            if (cell is Map<String, dynamic>) {
              final btn = TelegramMessageButton.fromJson(cell);
              if (btn.text.isNotEmpty) parsedRow.add(btn);
            } else if (cell is Map) {
              final btn = TelegramMessageButton.fromJson(
                Map<String, dynamic>.from(cell),
              );
              if (btn.text.isNotEmpty) parsedRow.add(btn);
            }
          }
          if (parsedRow.isNotEmpty) rows.add(parsedRow);
        } else if (rowItem is Map) {
          final map = Map<String, dynamic>.from(rowItem);
          final nested = map['buttons'];
          if (nested is List) {
            final parsedRow = <TelegramMessageButton>[];
            for (final cell in nested) {
              if (cell is Map) {
                final btn = TelegramMessageButton.fromJson(
                  Map<String, dynamic>.from(cell),
                );
                if (btn.text.isNotEmpty) parsedRow.add(btn);
              }
            }
            if (parsedRow.isNotEmpty) rows.add(parsedRow);
          } else {
            final btn = TelegramMessageButton.fromJson(map);
            if (btn.text.isNotEmpty) flatRow.add(btn);
          }
        }
      }
      if (flatRow.isNotEmpty) {
        rows.add(flatRow);
      }
    } else if (rawButtons is Map) {
      final map = Map<String, dynamic>.from(rawButtons);
      return _parseButtonRows(
        map['rows'] ?? map['inline_keyboard'] ?? map['buttons'],
      );
    }
    return rows;
  }

  factory TelegramMessage.fromJson(Map<String, dynamic> json) {
    final links = <String>[];
    final textLinks = <TelegramTextLink>[];
    final rawLinks = json['links'];
    if (rawLinks is List) {
      for (final l in rawLinks) {
        final s = TelegramTextLink.sanitizeUrl(l?.toString() ?? '');
        if (s.isNotEmpty && !links.contains(s)) links.add(s);
      }
    }
    final rawTextLinks = json['text_links'] ?? json['entities'];
    if (rawTextLinks is List) {
      for (final item in rawTextLinks) {
        if (item is Map) {
          final tl = TelegramTextLink.fromJson(Map<String, dynamic>.from(item));
          if (tl.isValid) {
            textLinks.add(tl);
            if (!links.contains(tl.url)) {
              links.add(tl.url);
            }
          } else if (tl.url.isNotEmpty && !links.contains(tl.url)) {
            links.add(tl.url);
          }
        }
      }
    }
    final rawAtt = json['attachment'];
    final parsedAtt = rawAtt is Map<String, dynamic>
        ? TelegramAttachment.fromJson(rawAtt)
        : (rawAtt is Map
            ? TelegramAttachment.fromJson(Map<String, dynamic>.from(rawAtt))
            : null);
    final buttons = _parseButtonRows(
      json['buttons'] ?? json['reply_markup'] ?? json['inline_keyboard'],
    );
    final rawReplyTo = json['reply_to'];
    int parsedReplyToId =
        int.tryParse(
          (json['reply_to_id'] ?? json['reply_to_msg_id'] ?? 0).toString(),
        ) ??
        0;
    String parsedReplySender =
        (json['reply_to_sender'] ?? json['reply_sender'] ?? '')
            .toString()
            .trim();
    String parsedReplyText =
        (json['reply_to_text'] ??
                json['reply_text'] ??
                json['quote_text'] ??
                json['quote'] ??
                '')
            .toString()
            .trim();
    if (rawReplyTo is num || rawReplyTo is String) {
      if (parsedReplyToId <= 0) {
        parsedReplyToId = int.tryParse(rawReplyTo.toString()) ?? 0;
      }
    } else if (rawReplyTo is Map) {
      if (parsedReplyToId <= 0) {
        parsedReplyToId =
            int.tryParse(
              (rawReplyTo['id'] ??
                      rawReplyTo['reply_to_msg_id'] ??
                      rawReplyTo['message_id'] ??
                      0)
                  .toString(),
            ) ??
            0;
      }
      if (parsedReplySender.isEmpty) {
        parsedReplySender =
            (rawReplyTo['sender'] ?? rawReplyTo['author'] ?? '')
                .toString()
                .trim();
      }
      if (parsedReplyText.isEmpty) {
        parsedReplyText =
            (rawReplyTo['text'] ??
                    rawReplyTo['quote_text'] ??
                    rawReplyTo['preview'] ??
                    '')
                .toString()
                .trim();
      }
    }
    String parsedForwardedFrom = '';
    String parsedForwardedFromPeer = (json['forwarded_from_peer'] ??
            json['forward_from_peer'] ??
            '')
        .toString()
        .trim();
    final rawFwd =
        json['forwarded_from'] ??
        json['fwd_from'] ??
        json['forward_sender_name'] ??
        json['forward_from'];
    if (rawFwd is String) {
      parsedForwardedFrom = rawFwd.trim();
    } else if (rawFwd is Map) {
      parsedForwardedFrom =
          (rawFwd['from_name'] ??
                  rawFwd['sender'] ??
                  rawFwd['title'] ??
                  rawFwd['name'] ??
                  '')
              .toString()
              .trim();
      if (parsedForwardedFromPeer.isEmpty) {
        parsedForwardedFromPeer =
            (rawFwd['peer'] ?? rawFwd['from_id'] ?? '').toString().trim();
      }
    }
    parsedForwardedFromPeer =
        TelegramChat.normalizePeerIdentifier(parsedForwardedFromPeer);
    TelegramWebPage? parsedWebPage;
    final rawWebPage = json['web_page'] ??
        json['webpage'] ??
        json['link_preview'] ??
        (json['media'] is Map
            ? ((json['media'] as Map)['web_page'] ??
                (json['media'] as Map)['webpage'])
            : null);
    if (rawWebPage is Map) {
      final wp = TelegramWebPage.fromJson(Map<String, dynamic>.from(rawWebPage));
      if (wp.isValid) {
        parsedWebPage = wp;
        if (!links.contains(wp.url)) {
          links.add(wp.url);
        }
      }
    }
    final parsedViews = int.tryParse((json['views'] ?? 0).toString()) ?? 0;
    final parsedEditDate =
        int.tryParse((json['edit_date'] ?? 0).toString()) ?? 0;
    final parsedEdited =
        json['edited'] == true || json['is_edited'] == true || parsedEditDate > 0;

    return TelegramMessage(
      id: int.tryParse((json['id'] ?? 0).toString()) ?? 0,
      date: int.tryParse((json['date'] ?? 0).toString()) ?? 0,
      sender: TelegramChat.normalizePeerIdentifier(
        (json['sender'] ?? '').toString(),
      ),
      senderAvatar: (json['sender_avatar'] ?? json['avatar'] ?? '')
          .toString()
          .trim(),
      text: (json['text'] ?? '').toString(),
      outgoing: json['outgoing'] == true,
      silent: json['silent'] == true,
      groupedId: (json['grouped_id'] ?? '').toString(),
      replyToId: parsedReplyToId,
      replyToSender: TelegramChat.normalizePeerIdentifier(parsedReplySender),
      replyToText: parsedReplyText,
      links: links,
      textLinks: textLinks,
      buttons: buttons,
      attachment: (parsedAtt != null && parsedAtt.isValid) ? parsedAtt : null,
      webPage: parsedWebPage,
      actionType: (json['action'] ?? json['service_type'] ?? json['kind'] ?? '')
          .toString()
          .trim(),
      callReason: (json['call_reason'] ?? json['reason'] ?? '').toString().trim(),
      callDuration:
          int.tryParse((json['call_duration'] ?? json['duration'] ?? 0).toString()) ??
              0,
      callVideo: json['call_video'] == true || json['video_call'] == true,
      forwardedFrom: parsedForwardedFrom,
      forwardedFromPeer: parsedForwardedFromPeer,
      views: parsedViews,
      edited: parsedEdited,
      pinned: json['pinned'] == true || json['is_pinned'] == true,
    );
  }
}

class TelegramOutgoingFile {
  final String name;
  final Uint8List bytes;
  final String mimeType;
  final String? filePath;
  final int? fileSize;
  final bool isVoiceNote;
  final int durationSeconds;

  const TelegramOutgoingFile({
    required this.name,
    required this.bytes,
    this.mimeType = 'application/octet-stream',
    this.filePath,
    this.fileSize,
    this.isVoiceNote = false,
    this.durationSeconds = 0,
  });

  int get size =>
      (fileSize != null && fileSize! > 0) ? fileSize! : bytes.length;

  bool get isImage {
    final lower = name.toLowerCase();
    return mimeType.startsWith('image/') ||
        lower.endsWith('.png') ||
        lower.endsWith('.jpg') ||
        lower.endsWith('.jpeg') ||
        lower.endsWith('.gif') ||
        lower.endsWith('.webp') ||
        lower.endsWith('.bmp');
  }

  bool get isVideo {
    final lower = name.toLowerCase();
    return mimeType.startsWith('video/') ||
        lower.endsWith('.mp4') ||
        lower.endsWith('.mkv') ||
        lower.endsWith('.mov') ||
        lower.endsWith('.webm');
  }

  bool get isAudio {
    final lower = name.toLowerCase();
    return mimeType.startsWith('audio/') ||
        lower.endsWith('.mp3') ||
        lower.endsWith('.m4a') ||
        lower.endsWith('.aac') ||
        lower.endsWith('.wav') ||
        lower.endsWith('.wave') ||
        lower.endsWith('.flac') ||
        lower.endsWith('.ape') ||
        lower.endsWith('.mac') ||
        lower.endsWith('.alac') ||
        lower.endsWith('.aiff') ||
        lower.endsWith('.aif') ||
        lower.endsWith('.wma') ||
        lower.endsWith('.dsf') ||
        lower.endsWith('.dff') ||
        lower.endsWith('.wv') ||
        lower.endsWith('.tta') ||
        lower.endsWith('.ogg') ||
        lower.endsWith('.opus');
  }

  String get formattedSize {
    final s = size;
    if (s <= 0) return '0 B';
    if (s < 1024) return '$s B';
    if (s < 1024 * 1024) return '${(s / 1024).toStringAsFixed(1)} KB';
    if (s < 1024 * 1024 * 1024) {
      return '${(s / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(s / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }
}

class TelegramFilePreview {
  final String name;
  final int size;
  final String encoding;
  final bool truncated;
  final String kind;
  final String text;
  final List<String> entries;

  const TelegramFilePreview({
    required this.name,
    this.size = 0,
    this.encoding = '',
    this.truncated = false,
    this.kind = 'text',
    this.text = '',
    this.entries = const [],
  });

  factory TelegramFilePreview.fromJson(Map<String, dynamic> json) {
    final entriesList = <String>[];
    final rawEntries = json['entries'];
    if (rawEntries is List) {
      for (final e in rawEntries) {
        if (e is Map) {
          final n = (e['name'] ?? e['path'] ?? '').toString().trim();
          if (n.isNotEmpty) entriesList.add(n);
        } else if (e != null) {
          final s = e.toString().trim();
          if (s.isNotEmpty) entriesList.add(s);
        }
      }
    }
    return TelegramFilePreview(
      name: (json['name'] ?? '预览文件').toString(),
      size: int.tryParse((json['size'] ?? 0).toString()) ?? 0,
      encoding: (json['encoding'] ?? '').toString(),
      truncated: json['truncated'] == true,
      kind: (json['kind'] ?? 'text').toString(),
      text: (json['text'] ?? '').toString(),
      entries: entriesList,
    );
  }
}

class TelegramNotificationEvent {
  final String accountId;
  final String peer;
  final String chatTitle;
  final bool newMessage;
  final bool notificationMuted;
  final bool notificationSettingsChanged;
  final bool foldersChanged;
  final int readMaxId;
  final int readOutboxMaxId;
  final bool refresh;
  final List<int> deletedIds;
  final List<int> pinnedIds;
  final bool? pinnedState;
  final bool dialogsPinChanged;
  final TelegramMessage? message;

  const TelegramNotificationEvent({
    required this.accountId,
    this.peer = '',
    this.chatTitle = '',
    this.newMessage = false,
    this.notificationMuted = false,
    this.notificationSettingsChanged = false,
    this.foldersChanged = false,
    this.readMaxId = 0,
    this.readOutboxMaxId = 0,
    this.refresh = false,
    this.deletedIds = const [],
    this.pinnedIds = const [],
    this.pinnedState,
    this.dialogsPinChanged = false,
    this.message,
  });

  factory TelegramNotificationEvent.fromJson(Map<String, dynamic> json) {
    final deleted = <int>[];
    final rawDeleted = json['deleted_ids'];
    if (rawDeleted is List) {
      for (final item in rawDeleted) {
        final id = int.tryParse(item.toString());
        if (id != null && id > 0) deleted.add(id);
      }
    }
    final pinned = <int>[];
    final rawPinned = json['pinned_ids'];
    if (rawPinned is List) {
      for (final item in rawPinned) {
        final id = int.tryParse(item.toString());
        if (id != null && id > 0) pinned.add(id);
      }
    }
    final bool? parsedPinnedState =
        json['pinned'] is bool ? json['pinned'] as bool : null;
    final rawMsg = json['message'];
    return TelegramNotificationEvent(
      accountId: (json['account_id'] ?? 'default').toString().trim().isEmpty
          ? 'default'
          : (json['account_id'] ?? 'default').toString().trim(),
      peer: TelegramChat.normalizePeerIdentifier(
        (json['peer'] ?? '').toString(),
      ),
      chatTitle: (json['chat_title'] ?? '').toString(),
      newMessage: json['new_message'] == true,
      notificationMuted:
          json['notification_muted'] == true || TelegramChat.parseMutedFromMap(json),
      notificationSettingsChanged:
          json['notification_settings_changed'] == true,
      foldersChanged: json['folders_changed'] == true,
      readMaxId: int.tryParse((json['read_max_id'] ?? 0).toString()) ?? 0,
      readOutboxMaxId:
          int.tryParse((json['read_outbox_max_id'] ?? 0).toString()) ?? 0,
      refresh: json['refresh'] == true,
      deletedIds: deleted,
      pinnedIds: pinned,
      pinnedState: parsedPinnedState,
      dialogsPinChanged: json['dialogs_pin_changed'] == true,
      message: rawMsg is Map<String, dynamic>
          ? TelegramMessage.fromJson(rawMsg)
          : null,
    );
  }
}

class TelegramNotificationItem {
  final String key;
  final String accountId;
  final String accountName;
  final String peer;
  final String title;
  final String preview;
  final TelegramMessage message;
  final int count;
  final int updatedAtMs;

  const TelegramNotificationItem({
    required this.key,
    required this.accountId,
    required this.accountName,
    required this.peer,
    required this.title,
    required this.preview,
    required this.message,
    this.count = 1,
    required this.updatedAtMs,
  });
}

