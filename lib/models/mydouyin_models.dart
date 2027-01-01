import 'package:flutter/material.dart';

/// Authentication mode used to connect to a MyDouyin backend.
///
/// - [serverProxy]: Routes through `m3u8_server`'s `/api/mydouyin/proxy/*`
///   endpoints (recommended: reuses server login, HTTPS, and single port).
/// - [web]: Connects directly to `mydouyin-web` (default port 8080). Uses cookie
///   sessions acquired via `POST /login` when password protection is enabled.
/// - [bearer]: Connects directly to a MyDouyin `internal/core` HTTP server.
///   Uses `Authorization: Bearer <token>` (and `?token=` for query-only media URLs).
enum MyDouyinAuthMode {
  serverProxy('server_proxy', 'm3u8_server 托管代理（推荐）'),
  web('web', '直连 Web 网关 (mydouyin-web)'),
  bearer('bearer', '直连 Core API (Bearer Token)');

  final String value;
  final String label;
  const MyDouyinAuthMode(this.value, this.label);

  static MyDouyinAuthMode fromValue(String? raw) {
    if (raw == 'bearer' || raw == 'core') {
      return MyDouyinAuthMode.bearer;
    }
    if (raw == 'web') {
      return MyDouyinAuthMode.web;
    }
    return MyDouyinAuthMode.serverProxy;
  }
}

/// Runtime status returned by `m3u8_server`'s `GET /api/mydouyin/status`.
class MyDouyinServerBackendStatus {
  final bool ready;
  final bool running;
  final String mode;
  final String authMode;
  final String upstreamUrl;
  final String binaryPath;
  final bool binaryFound;
  final int managedPid;
  final String version;
  final String lastError;
  final String proxyUrl;
  final String dataDir;

  const MyDouyinServerBackendStatus({
    this.ready = false,
    this.running = false,
    this.mode = 'auto',
    this.authMode = 'web',
    this.upstreamUrl = '',
    this.binaryPath = '',
    this.binaryFound = false,
    this.managedPid = 0,
    this.version = '',
    this.lastError = '',
    this.proxyUrl = '',
    this.dataDir = '',
  });

  factory MyDouyinServerBackendStatus.fromJson(Map<String, dynamic> json) {
    return MyDouyinServerBackendStatus(
      ready: json['ready'] == true,
      running: json['running'] == true,
      mode: (json['mode'] ?? 'auto').toString(),
      authMode: (json['auth_mode'] ?? 'web').toString(),
      upstreamUrl: (json['upstream_url'] ?? '').toString(),
      binaryPath: (json['binary_path'] ?? '').toString(),
      binaryFound: json['binary_found'] == true,
      managedPid: _readInt(json['managed_pid']),
      version: (json['version'] ?? '').toString(),
      lastError: (json['last_error'] ?? '').toString(),
      proxyUrl: (json['proxy_url'] ?? '').toString(),
      dataDir: (json['data_dir'] ?? '').toString(),
    );
  }
}

/// Persisted connection settings for MyDouyin backend.
class MyDouyinServerConfig {
  final String baseUrl;
  final MyDouyinAuthMode authMode;
  final String secret;

  const MyDouyinServerConfig({
    this.baseUrl = '',
    this.authMode = MyDouyinAuthMode.web,
    this.secret = '',
  });

  bool get isConfigured => normalizedBaseUrl.isNotEmpty;

  String get normalizedBaseUrl {
    var trimmed = baseUrl.trim();
    if (trimmed.isEmpty) return '';
    if (!trimmed.startsWith('http://') && !trimmed.startsWith('https://')) {
      trimmed = 'http://$trimmed';
    }
    while (trimmed.endsWith('/')) {
      trimmed = trimmed.substring(0, trimmed.length - 1);
    }
    return trimmed;
  }

  MyDouyinServerConfig copyWith({
    String? baseUrl,
    MyDouyinAuthMode? authMode,
    String? secret,
  }) {
    return MyDouyinServerConfig(
      baseUrl: baseUrl ?? this.baseUrl,
      authMode: authMode ?? this.authMode,
      secret: secret ?? this.secret,
    );
  }
}

/// Structured error returned by MyDouyin API endpoints.
class MyDouyinApiException implements Exception {
  final int statusCode;
  final String code;
  final String message;

  const MyDouyinApiException({
    required this.statusCode,
    this.code = '',
    required this.message,
  });

  bool get isUnauthorized => statusCode == 401 || code == 'unauthorized';

  @override
  String toString() {
    if (message.isNotEmpty) return message;
    if (code.isNotEmpty) return 'MyDouyin 错误 ($statusCode / $code)';
    return 'MyDouyin 请求失败 (HTTP $statusCode)';
  }
}

/// Site-specific QR login option (e.g. Huya / Douyu inside `live` mode).
class MyDouyinQRLoginOption {
  final String id;
  final String title;

  const MyDouyinQRLoginOption({required this.id, required this.title});

  factory MyDouyinQRLoginOption.fromJson(Map<String, dynamic> json) {
    return MyDouyinQRLoginOption(
      id: (json['id'] ?? '').toString(),
      title: (json['title'] ?? '').toString(),
    );
  }
}

/// Wire model for `ModeInfo` in `GET /api/v1/modes`.
class MyDouyinModeInfo {
  final String id;
  final String name;
  final String label;
  final String group;
  final String accentColor;
  final bool isVertical;
  final bool ready;
  final bool signedIn;
  final bool needsLogin;
  final bool needsProxy;
  final List<String> capabilities;
  final String iconUrl;
  final bool isPlugin;
  final String layout;
  final List<MyDouyinQRLoginOption> qrLogins;

  const MyDouyinModeInfo({
    required this.id,
    this.name = '',
    this.label = '',
    this.group = '',
    this.accentColor = '',
    this.isVertical = false,
    this.ready = true,
    this.signedIn = false,
    this.needsLogin = false,
    this.needsProxy = false,
    this.capabilities = const [],
    this.iconUrl = '',
    this.isPlugin = false,
    this.layout = '',
    this.qrLogins = const [],
  });

  String get displayLabel => label.isNotEmpty ? label : (name.isNotEmpty ? name : id);

  bool get isReaderMode =>
      id == 'fanqie' || id == 'weread' || capabilities.contains('reader');

  bool get isComicMode => capabilities.contains('comic') || id == 'comic';

  bool get isLiveMode => id == 'live';

  Color get resolvedAccentColor =>
      myDouyinParseHexColor(accentColor) ?? myDouyinDefaultModeColor(id);

  factory MyDouyinModeInfo.fromJson(Map<String, dynamic> json) {
    return MyDouyinModeInfo(
      id: (json['id'] ?? '').toString(),
      name: (json['name'] ?? '').toString(),
      label: (json['label'] ?? '').toString(),
      group: (json['group'] ?? '').toString(),
      accentColor: (json['accentColor'] ?? '').toString(),
      isVertical: json['isVertical'] == true,
      ready: json['ready'] != false,
      signedIn: json['signedIn'] == true,
      needsLogin: json['needsLogin'] == true,
      needsProxy: json['needsProxy'] == true,
      capabilities: _readStringList(json['capabilities']),
      iconUrl: (json['iconUrl'] ?? '').toString(),
      isPlugin: json['isPlugin'] == true,
      layout: (json['layout'] ?? '').toString(),
      qrLogins: _readObjectList(json['qrLogins'], MyDouyinQRLoginOption.fromJson),
    );
  }
}

/// Wire model for `ChannelTab` in `GET /api/v1/modes/{mode}/channels`.
class MyDouyinChannelTab {
  final String id;
  final String title;
  final String kind;

  const MyDouyinChannelTab({
    required this.id,
    this.title = '',
    this.kind = '',
  });

  factory MyDouyinChannelTab.fromJson(Map<String, dynamic> json) {
    return MyDouyinChannelTab(
      id: (json['id'] ?? '').toString(),
      title: (json['title'] ?? '').toString(),
      kind: (json['kind'] ?? '').toString(),
    );
  }
}

class MyDouyinFilterOption {
  final String value;
  final String label;

  const MyDouyinFilterOption({required this.value, required this.label});

  factory MyDouyinFilterOption.fromJson(Map<String, dynamic> json) {
    return MyDouyinFilterOption(
      value: (json['value'] ?? '').toString(),
      label: (json['label'] ?? '').toString(),
    );
  }
}

class MyDouyinFilterGroup {
  final String key;
  final String label;
  final List<MyDouyinFilterOption> options;

  const MyDouyinFilterGroup({
    required this.key,
    required this.label,
    this.options = const [],
  });

  factory MyDouyinFilterGroup.fromJson(Map<String, dynamic> json) {
    return MyDouyinFilterGroup(
      key: (json['key'] ?? '').toString(),
      label: (json['label'] ?? '').toString(),
      options: _readObjectList(json['options'], MyDouyinFilterOption.fromJson),
    );
  }
}

/// Wire model for `MediaCard`.
class MyDouyinMediaCard {
  final String source;
  final String id;
  final String title;
  final String subtitle;
  final String author;
  final String authorId;
  final String cover;
  final String coverFormat;
  final String aspect;
  final String badge;
  final String score;
  final int durationSec;
  final int progressSec;
  final int episode;
  final int totalEpisodes;
  final int ref;
  final bool isLive;
  final bool isVertical;
  final DateTime? watchedAt;
  final Map<String, dynamic> extra;

  const MyDouyinMediaCard({
    required this.source,
    required this.id,
    this.title = '',
    this.subtitle = '',
    this.author = '',
    this.authorId = '',
    this.cover = '',
    this.coverFormat = '',
    this.aspect = '16:9',
    this.badge = '',
    this.score = '',
    this.durationSec = 0,
    this.progressSec = 0,
    this.episode = 0,
    this.totalEpisodes = 0,
    this.ref = 0,
    this.isLive = false,
    this.isVertical = false,
    this.watchedAt,
    this.extra = const {},
  });

  bool get isBook =>
      source == 'fanqie' ||
      source == 'weread' ||
      (extra['contentKind']?.toString() == 'book') ||
      (extra['contentKind']?.toString() == 'novel');

  bool get isComic =>
      source == 'comic' || extra['contentKind']?.toString() == 'comic';

  double get aspectRatioValue => myDouyinAspectRatio(aspect, isVertical: isVertical);

  double? get watchProgress {
    if (durationSec <= 0 || progressSec <= 0) return null;
    final ratio = progressSec / durationSec;
    return ratio.clamp(0.0, 1.0);
  }

  factory MyDouyinMediaCard.fromJson(Map<String, dynamic> json) {
    DateTime? watched;
    final rawWatched = json['watchedAt'];
    if (rawWatched is String && rawWatched.isNotEmpty) {
      watched = DateTime.tryParse(rawWatched);
    }
    final rawExtra = json['extra'];
    return MyDouyinMediaCard(
      source: (json['source'] ?? '').toString(),
      id: (json['id'] ?? '').toString(),
      title: (json['title'] ?? '').toString(),
      subtitle: (json['subtitle'] ?? '').toString(),
      author: (json['author'] ?? '').toString(),
      authorId: (json['authorId'] ?? '').toString(),
      cover: (json['cover'] ?? '').toString(),
      coverFormat: (json['coverFormat'] ?? '').toString(),
      aspect: (json['aspect'] ?? '').toString(),
      badge: (json['badge'] ?? '').toString(),
      score: (json['score'] ?? '').toString(),
      durationSec: _readInt(json['durationSec']),
      progressSec: _readInt(json['progressSec']),
      episode: _readInt(json['episode']),
      totalEpisodes: _readInt(json['totalEpisodes']),
      ref: _readInt(json['ref']),
      isLive: json['isLive'] == true,
      isVertical: json['isVertical'] == true,
      watchedAt: watched,
      extra: rawExtra is Map
          ? rawExtra.map((k, v) => MapEntry(k.toString(), v))
          : const {},
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'source': source,
      'id': id,
      'title': title,
      'subtitle': subtitle,
      'author': author,
      'authorId': authorId,
      'cover': cover,
      'coverFormat': coverFormat,
      'aspect': aspect,
      'badge': badge,
      'score': score,
      'durationSec': durationSec,
      'progressSec': progressSec,
      'episode': episode,
      'totalEpisodes': totalEpisodes,
      'ref': ref,
      'isLive': isLive,
      'isVertical': isVertical,
      if (watchedAt != null) 'watchedAt': watchedAt!.toUtc().toIso8601String(),
      'extra': extra,
    };
  }
}

class MyDouyinShelf {
  final String id;
  final String title;
  final String type;
  final String aspect;
  final List<MyDouyinMediaCard> items;
  final bool hasMore;
  final String cursor;

  const MyDouyinShelf({
    required this.id,
    this.title = '',
    this.type = '',
    this.aspect = '',
    this.items = const [],
    this.hasMore = false,
    this.cursor = '',
  });

  factory MyDouyinShelf.fromJson(Map<String, dynamic> json) {
    return MyDouyinShelf(
      id: (json['id'] ?? '').toString(),
      title: (json['title'] ?? '').toString(),
      type: (json['type'] ?? '').toString(),
      aspect: (json['aspect'] ?? '').toString(),
      items: _readObjectList(json['items'], MyDouyinMediaCard.fromJson),
      hasMore: json['hasMore'] == true,
      cursor: (json['cursor'] ?? '').toString(),
    );
  }
}

class MyDouyinFeedPage {
  final MyDouyinMediaCard? hero;
  final List<MyDouyinShelf> shelves;
  final List<MyDouyinMediaCard> items;
  final List<MyDouyinFilterGroup> filters;
  final String nextCursor;
  final bool hasMore;
  final String prevCursor;
  final String itemsErrorMessage;

  const MyDouyinFeedPage({
    this.hero,
    this.shelves = const [],
    this.items = const [],
    this.filters = const [],
    this.nextCursor = '',
    this.hasMore = false,
    this.prevCursor = '',
    this.itemsErrorMessage = '',
  });

  bool get isEmpty => hero == null && shelves.isEmpty && items.isEmpty;

  factory MyDouyinFeedPage.fromJson(Map<String, dynamic> json) {
    final rawHero = json['hero'];
    final rawItemsError = json['itemsError'];
    var errMsg = '';
    if (rawItemsError is Map) {
      errMsg = (rawItemsError['message'] ?? rawItemsError['code'] ?? '').toString();
    }
    return MyDouyinFeedPage(
      hero: rawHero is Map<String, dynamic>
          ? MyDouyinMediaCard.fromJson(rawHero)
          : (rawHero is Map
              ? MyDouyinMediaCard.fromJson(Map<String, dynamic>.from(rawHero))
              : null),
      shelves: _readObjectList(json['shelves'], MyDouyinShelf.fromJson),
      items: _readObjectList(json['items'], MyDouyinMediaCard.fromJson),
      filters: _readObjectList(json['filters'], MyDouyinFilterGroup.fromJson),
      nextCursor: (json['nextCursor'] ?? '').toString(),
      hasMore: json['hasMore'] == true,
      prevCursor: (json['prevCursor'] ?? '').toString(),
      itemsErrorMessage: errMsg,
    );
  }
}

class MyDouyinEpisode {
  final int index;
  final String id;
  final String title;
  final int ref;
  final int durationSec;
  final String url;
  final Map<String, dynamic> extra;
  final bool watched;
  final bool locked;
  final String note;

  const MyDouyinEpisode({
    required this.index,
    this.id = '',
    this.title = '',
    this.ref = 0,
    this.durationSec = 0,
    this.url = '',
    this.extra = const {},
    this.watched = false,
    this.locked = false,
    this.note = '',
  });

  String get displayTitle => title.isNotEmpty ? title : '第 ${index + 1} 集';

  factory MyDouyinEpisode.fromJson(Map<String, dynamic> json) {
    final rawExtra = json['extra'];
    return MyDouyinEpisode(
      index: _readInt(json['index']),
      id: (json['id'] ?? '').toString(),
      title: (json['title'] ?? '').toString(),
      ref: _readInt(json['ref']),
      durationSec: _readInt(json['durationSec']),
      url: (json['url'] ?? '').toString(),
      extra: rawExtra is Map
          ? rawExtra.map((k, v) => MapEntry(k.toString(), v))
          : const {},
      watched: json['watched'] == true,
      locked: json['locked'] == true,
      note: (json['note'] ?? '').toString(),
    );
  }
}

class MyDouyinRoute {
  final String id;
  final String name;
  final List<MyDouyinEpisode> episodes;

  const MyDouyinRoute({
    required this.id,
    this.name = '',
    this.episodes = const [],
  });

  factory MyDouyinRoute.fromJson(Map<String, dynamic> json) {
    return MyDouyinRoute(
      id: (json['id'] ?? '').toString(),
      name: (json['name'] ?? '').toString(),
      episodes: _readObjectList(json['episodes'], MyDouyinEpisode.fromJson),
    );
  }
}

class MyDouyinMediaSource {
  final String id;
  final String name;
  final String note;
  final bool active;

  const MyDouyinMediaSource({
    required this.id,
    this.name = '',
    this.note = '',
    this.active = false,
  });

  factory MyDouyinMediaSource.fromJson(Map<String, dynamic> json) {
    return MyDouyinMediaSource(
      id: (json['id'] ?? '').toString(),
      name: (json['name'] ?? '').toString(),
      note: (json['note'] ?? '').toString(),
      active: json['active'] == true,
    );
  }
}

class MyDouyinDetail {
  final MyDouyinMediaCard card;
  final String description;
  final List<String> tags;
  final String year;
  final String area;
  final List<String> actors;
  final List<MyDouyinRoute> routes;
  final String resumeRouteId;
  final int resumeEpisodeIndex;
  final int resumePositionSec;
  final List<MyDouyinMediaCard> related;
  final bool canCollect;
  final bool collected;
  final bool canFollow;
  final bool followed;
  final List<MyDouyinMediaSource> sources;
  final String notice;

  const MyDouyinDetail({
    required this.card,
    this.description = '',
    this.tags = const [],
    this.year = '',
    this.area = '',
    this.actors = const [],
    this.routes = const [],
    this.resumeRouteId = '',
    this.resumeEpisodeIndex = 0,
    this.resumePositionSec = 0,
    this.related = const [],
    this.canCollect = false,
    this.collected = false,
    this.canFollow = false,
    this.followed = false,
    this.sources = const [],
    this.notice = '',
  });

  factory MyDouyinDetail.fromJson(Map<String, dynamic> json) {
    final rawCard = json['card'];
    return MyDouyinDetail(
      card: rawCard is Map
          ? MyDouyinMediaCard.fromJson(Map<String, dynamic>.from(rawCard))
          : const MyDouyinMediaCard(source: '', id: ''),
      description: (json['description'] ?? '').toString(),
      tags: _readStringList(json['tags']),
      year: (json['year'] ?? '').toString(),
      area: (json['area'] ?? '').toString(),
      actors: _readStringList(json['actors']),
      routes: _readObjectList(json['routes'], MyDouyinRoute.fromJson),
      resumeRouteId: (json['resumeRouteId'] ?? '').toString(),
      resumeEpisodeIndex: _readInt(json['resumeEpisodeIndex']),
      resumePositionSec: _readInt(json['resumePositionSec']),
      related: _readObjectList(json['related'], MyDouyinMediaCard.fromJson),
      canCollect: json['canCollect'] == true,
      collected: json['collected'] == true,
      canFollow: json['canFollow'] == true,
      followed: json['followed'] == true,
      sources: _readObjectList(json['sources'], MyDouyinMediaSource.fromJson),
      notice: (json['notice'] ?? '').toString(),
    );
  }
}

class MyDouyinQuality {
  final String id;
  final String label;
  final bool active;

  const MyDouyinQuality({
    required this.id,
    this.label = '',
    this.active = false,
  });

  factory MyDouyinQuality.fromJson(Map<String, dynamic> json) {
    return MyDouyinQuality(
      id: (json['id'] ?? '').toString(),
      label: (json['label'] ?? '').toString(),
      active: json['active'] == true,
    );
  }
}

class MyDouyinRouteRef {
  final String id;
  final String name;
  final bool active;
  final int episode;
  final List<MyDouyinEpisode> episodes;

  const MyDouyinRouteRef({
    required this.id,
    this.name = '',
    this.active = false,
    this.episode = 0,
    this.episodes = const [],
  });

  factory MyDouyinRouteRef.fromJson(Map<String, dynamic> json) {
    return MyDouyinRouteRef(
      id: (json['id'] ?? '').toString(),
      name: (json['name'] ?? '').toString(),
      active: json['active'] == true,
      episode: _readInt(json['episode']),
      episodes: _readObjectList(json['episodes'], MyDouyinEpisode.fromJson),
    );
  }
}

class MyDouyinSubtitle {
  final String id;
  final String label;
  final String lang;
  final String url;
  final String format;
  final bool bilingual;

  const MyDouyinSubtitle({
    required this.id,
    this.label = '',
    this.lang = '',
    this.url = '',
    this.format = 'vtt',
    this.bilingual = false,
  });

  factory MyDouyinSubtitle.fromJson(Map<String, dynamic> json) {
    return MyDouyinSubtitle(
      id: (json['id'] ?? '').toString(),
      label: (json['label'] ?? '').toString(),
      lang: (json['lang'] ?? '').toString(),
      url: (json['url'] ?? '').toString(),
      format: (json['format'] ?? 'vtt').toString(),
      bilingual: json['bilingual'] == true,
    );
  }
}

class MyDouyinDanmakuInfo {
  final bool supported;
  final String mode;
  final String endpoint;
  final String wsEndpoint;

  const MyDouyinDanmakuInfo({
    this.supported = false,
    this.mode = '',
    this.endpoint = '',
    this.wsEndpoint = '',
  });

  factory MyDouyinDanmakuInfo.fromJson(Map<String, dynamic> json) {
    return MyDouyinDanmakuInfo(
      supported: json['supported'] == true,
      mode: (json['mode'] ?? '').toString(),
      endpoint: (json['endpoint'] ?? '').toString(),
      wsEndpoint: (json['wsEndpoint'] ?? '').toString(),
    );
  }
}

class MyDouyinPlayActions {
  final bool canLike;
  final bool liked;
  final bool canCollect;
  final bool collected;
  final bool canFollow;
  final bool followed;
  final bool coined;
  final int likeCount;
  final int coinCount;
  final int favoriteCount;
  final int shareCount;
  final int commentCount;

  const MyDouyinPlayActions({
    this.canLike = false,
    this.liked = false,
    this.canCollect = false,
    this.collected = false,
    this.canFollow = false,
    this.followed = false,
    this.coined = false,
    this.likeCount = 0,
    this.coinCount = 0,
    this.favoriteCount = 0,
    this.shareCount = 0,
    this.commentCount = 0,
  });

  MyDouyinPlayActions copyWith({
    bool? liked,
    bool? collected,
    bool? followed,
    int? likeCount,
    int? favoriteCount,
  }) {
    return MyDouyinPlayActions(
      canLike: canLike,
      liked: liked ?? this.liked,
      canCollect: canCollect,
      collected: collected ?? this.collected,
      canFollow: canFollow,
      followed: followed ?? this.followed,
      coined: coined,
      likeCount: likeCount ?? this.likeCount,
      coinCount: coinCount,
      favoriteCount: favoriteCount ?? this.favoriteCount,
      shareCount: shareCount,
      commentCount: commentCount,
    );
  }

  factory MyDouyinPlayActions.fromJson(Map<String, dynamic> json) {
    return MyDouyinPlayActions(
      canLike: json['canLike'] == true,
      liked: json['liked'] == true,
      canCollect: json['canCollect'] == true,
      collected: json['collected'] == true,
      canFollow: json['canFollow'] == true,
      followed: json['followed'] == true,
      coined: json['coined'] == true,
      likeCount: _readInt(json['likeCount']),
      coinCount: _readInt(json['coinCount']),
      favoriteCount: _readInt(json['favoriteCount']),
      shareCount: _readInt(json['shareCount']),
      commentCount: _readInt(json['commentCount']),
    );
  }
}

class MyDouyinSessionPhoto {
  final String url;
  final int width;
  final int height;
  final String liveUrl;
  final int liveMs;

  const MyDouyinSessionPhoto({
    required this.url,
    this.width = 0,
    this.height = 0,
    this.liveUrl = '',
    this.liveMs = 0,
  });

  factory MyDouyinSessionPhoto.fromJson(Map<String, dynamic> json) {
    return MyDouyinSessionPhoto(
      url: (json['url'] ?? '').toString(),
      width: _readInt(json['width']),
      height: _readInt(json['height']),
      liveUrl: (json['liveUrl'] ?? '').toString(),
      liveMs: _readInt(json['liveMs']),
    );
  }
}

class MyDouyinSkipSegment {
  final String id;
  final String category;
  final String action;
  final double startSec;
  final double endSec;

  const MyDouyinSkipSegment({
    required this.id,
    this.category = '',
    this.action = 'skip',
    this.startSec = 0,
    this.endSec = 0,
  });

  factory MyDouyinSkipSegment.fromJson(Map<String, dynamic> json) {
    return MyDouyinSkipSegment(
      id: (json['id'] ?? '').toString(),
      category: (json['category'] ?? '').toString(),
      action: (json['action'] ?? 'skip').toString(),
      startSec: _readDouble(json['startSec']),
      endSec: _readDouble(json['endSec']),
    );
  }
}

/// Wire model for `PlaySession` returned by `POST /api/v1/play`.
class MyDouyinPlaySession {
  final String sessionId;
  final String source;
  final String id;
  final String title;
  final String subtitle;
  final String author;
  final String authorId;
  final String authorAvatar;
  final String cover;
  final String description;
  final String pubTime;
  final String ipLabel;
  final bool isLive;
  final bool isVertical;
  final double aspectRatio;
  final String streamUrl;
  final String streamType;
  final String webUrl;
  final String videoCodec;
  final Map<String, String> headers;
  final String audioUrl;
  final int durationSec;
  final int resumePositionSec;
  final int skipIntroSec;
  final int skipOutroSec;
  final bool canSetSkip;
  final List<MyDouyinQuality> qualities;
  final List<MyDouyinQuality> audioTracks;
  final List<MyDouyinRouteRef> routes;
  final List<MyDouyinEpisode> episodes;
  final int currentEpisodeIndex;
  final List<MyDouyinSubtitle> subtitles;
  final MyDouyinDanmakuInfo danmaku;
  final MyDouyinPlayActions actions;
  final MyDouyinMediaCard? nextCard;
  final List<MyDouyinSkipSegment> skipSegments;
  final List<MyDouyinSessionPhoto> photos;

  const MyDouyinPlaySession({
    this.sessionId = '',
    required this.source,
    required this.id,
    this.title = '',
    this.subtitle = '',
    this.author = '',
    this.authorId = '',
    this.authorAvatar = '',
    this.cover = '',
    this.description = '',
    this.pubTime = '',
    this.ipLabel = '',
    this.isLive = false,
    this.isVertical = false,
    this.aspectRatio = 0,
    this.streamUrl = '',
    this.streamType = '',
    this.webUrl = '',
    this.videoCodec = '',
    this.headers = const {},
    this.audioUrl = '',
    this.durationSec = 0,
    this.resumePositionSec = 0,
    this.skipIntroSec = 0,
    this.skipOutroSec = 0,
    this.canSetSkip = false,
    this.qualities = const [],
    this.audioTracks = const [],
    this.routes = const [],
    this.episodes = const [],
    this.currentEpisodeIndex = 0,
    this.subtitles = const [],
    this.danmaku = const MyDouyinDanmakuInfo(),
    this.actions = const MyDouyinPlayActions(),
    this.nextCard,
    this.skipSegments = const [],
    this.photos = const [],
  });

  factory MyDouyinPlaySession.fromJson(Map<String, dynamic> json) {
    final rawHeaders = json['headers'];
    final headers = <String, String>{};
    if (rawHeaders is Map) {
      rawHeaders.forEach((k, v) {
        if (v != null) headers[k.toString()] = v.toString();
      });
    }
    final rawDanmaku = json['danmaku'];
    final rawActions = json['actions'];
    final rawNext = json['nextCard'];
    return MyDouyinPlaySession(
      sessionId: (json['sessionId'] ?? '').toString(),
      source: (json['source'] ?? '').toString(),
      id: (json['id'] ?? '').toString(),
      title: (json['title'] ?? '').toString(),
      subtitle: (json['subtitle'] ?? '').toString(),
      author: (json['author'] ?? '').toString(),
      authorId: (json['authorId'] ?? '').toString(),
      authorAvatar: (json['authorAvatar'] ?? '').toString(),
      cover: (json['cover'] ?? '').toString(),
      description: (json['description'] ?? '').toString(),
      pubTime: (json['pubTime'] ?? '').toString(),
      ipLabel: (json['ipLabel'] ?? '').toString(),
      isLive: json['isLive'] == true,
      isVertical: json['isVertical'] == true,
      aspectRatio: _readDouble(json['aspectRatio']),
      streamUrl: (json['streamUrl'] ?? '').toString(),
      streamType: (json['streamType'] ?? '').toString(),
      webUrl: (json['webUrl'] ?? '').toString(),
      videoCodec: (json['videoCodec'] ?? '').toString(),
      headers: headers,
      audioUrl: (json['audioUrl'] ?? '').toString(),
      durationSec: _readInt(json['durationSec']),
      resumePositionSec: _readInt(json['resumePositionSec']),
      skipIntroSec: _readInt(json['skipIntroSec']),
      skipOutroSec: _readInt(json['skipOutroSec']),
      canSetSkip: json['canSetSkip'] == true,
      qualities: _readObjectList(json['qualities'], MyDouyinQuality.fromJson),
      audioTracks: _readObjectList(json['audioTracks'], MyDouyinQuality.fromJson),
      routes: _readObjectList(json['routes'], MyDouyinRouteRef.fromJson),
      episodes: _readObjectList(json['episodes'], MyDouyinEpisode.fromJson),
      currentEpisodeIndex: _readInt(json['currentEpisodeIndex']),
      subtitles: _readObjectList(json['subtitles'], MyDouyinSubtitle.fromJson),
      danmaku: rawDanmaku is Map
          ? MyDouyinDanmakuInfo.fromJson(Map<String, dynamic>.from(rawDanmaku))
          : const MyDouyinDanmakuInfo(),
      actions: rawActions is Map
          ? MyDouyinPlayActions.fromJson(Map<String, dynamic>.from(rawActions))
          : const MyDouyinPlayActions(),
      nextCard: rawNext is Map
          ? MyDouyinMediaCard.fromJson(Map<String, dynamic>.from(rawNext))
          : null,
      skipSegments: _readObjectList(json['skipSegments'], MyDouyinSkipSegment.fromJson),
      photos: _readObjectList(json['photos'], MyDouyinSessionPhoto.fromJson),
    );
  }
}

class MyDouyinDanmakuItem {
  final double timeSec;
  final String text;
  final String color;
  final int mode;
  final int size;
  final String user;
  final String badge;

  const MyDouyinDanmakuItem({
    required this.timeSec,
    required this.text,
    this.color = '#FFFFFF',
    this.mode = 1,
    this.size = 25,
    this.user = '',
    this.badge = '',
  });

  Color get resolvedColor => myDouyinParseHexColor(color) ?? Colors.white;

  factory MyDouyinDanmakuItem.fromJson(Map<String, dynamic> json) {
    return MyDouyinDanmakuItem(
      timeSec: _readDouble(json['timeSec']),
      text: (json['text'] ?? '').toString(),
      color: (json['color'] ?? '#FFFFFF').toString(),
      mode: _readInt(json['mode'], fallback: 1),
      size: _readInt(json['size'], fallback: 25),
      user: (json['user'] ?? '').toString(),
      badge: (json['badge'] ?? '').toString(),
    );
  }
}

class MyDouyinSubtitleCue {
  final Duration start;
  final Duration end;
  final String text;

  const MyDouyinSubtitleCue({
    required this.start,
    required this.end,
    required this.text,
  });
}

class MyDouyinSearchSection {
  final String source;
  final String kind;
  final String label;
  final List<MyDouyinMediaCard> items;
  final String error;
  final String errorCode;
  final String nextCursor;
  final List<MyDouyinFilterGroup> filters;

  const MyDouyinSearchSection({
    required this.source,
    this.kind = '',
    this.label = '',
    this.items = const [],
    this.error = '',
    this.errorCode = '',
    this.nextCursor = '',
    this.filters = const [],
  });

  factory MyDouyinSearchSection.fromJson(Map<String, dynamic> json) {
    return MyDouyinSearchSection(
      source: (json['source'] ?? '').toString(),
      kind: (json['kind'] ?? '').toString(),
      label: (json['label'] ?? '').toString(),
      items: _readObjectList(json['items'], MyDouyinMediaCard.fromJson),
      error: (json['error'] ?? '').toString(),
      errorCode: (json['errorCode'] ?? '').toString(),
      nextCursor: (json['nextCursor'] ?? '').toString(),
      filters: _readObjectList(json['filters'], MyDouyinFilterGroup.fromJson),
    );
  }
}

class MyDouyinAuthState {
  final bool signedIn;
  final String account;
  final bool canQr;
  final bool canImport;
  final bool multiAccount;

  const MyDouyinAuthState({
    this.signedIn = false,
    this.account = '',
    this.canQr = false,
    this.canImport = false,
    this.multiAccount = false,
  });

  factory MyDouyinAuthState.fromJson(Map<String, dynamic> json) {
    return MyDouyinAuthState(
      signedIn: json['signedIn'] == true,
      account: (json['account'] ?? '').toString(),
      canQr: json['canQr'] == true,
      canImport: json['canImport'] == true,
      multiAccount: json['multiAccount'] == true,
    );
  }
}

class MyDouyinQRStart {
  final String sessionId;
  final String qrUrl;
  final String userCode;
  final String verificationUrl;
  final int expiresInSec;
  final int pollIntervalSec;
  final String hint;

  const MyDouyinQRStart({
    required this.sessionId,
    this.qrUrl = '',
    this.userCode = '',
    this.verificationUrl = '',
    this.expiresInSec = 180,
    this.pollIntervalSec = 2,
    this.hint = '',
  });

  factory MyDouyinQRStart.fromJson(Map<String, dynamic> json) {
    return MyDouyinQRStart(
      sessionId: (json['sessionId'] ?? '').toString(),
      qrUrl: (json['qrUrl'] ?? '').toString(),
      userCode: (json['userCode'] ?? '').toString(),
      verificationUrl: (json['verificationUrl'] ?? '').toString(),
      expiresInSec: _readInt(json['expiresInSec'], fallback: 180),
      pollIntervalSec: _readInt(json['pollIntervalSec'], fallback: 2),
      hint: (json['hint'] ?? '').toString(),
    );
  }
}

class MyDouyinQRPoll {
  final String qrUrl;
  final bool slowDown;
  final String status; // waiting | scanned | confirmed | expired | failed
  final String account;
  final String message;

  const MyDouyinQRPoll({
    this.qrUrl = '',
    this.slowDown = false,
    this.status = 'waiting',
    this.account = '',
    this.message = '',
  });

  bool get isConfirmed => status == 'confirmed';
  bool get isTerminal => status == 'confirmed' || status == 'expired' || status == 'failed';

  factory MyDouyinQRPoll.fromJson(Map<String, dynamic> json) {
    return MyDouyinQRPoll(
      qrUrl: (json['qrUrl'] ?? '').toString(),
      slowDown: json['slowDown'] == true,
      status: (json['status'] ?? 'waiting').toString(),
      account: (json['account'] ?? '').toString(),
      message: (json['message'] ?? '').toString(),
    );
  }
}

/// Wire model for `ReadChapter` returned by `GET /api/v1/modes/{mode}/chapter`.
class MyDouyinReadChapter {
  final String bookId;
  final String bookTitle;
  final String itemId;
  final String title;
  final int index;
  final int total;
  final String prevId;
  final String nextId;
  final List<String> paragraphs;
  final int paragraph;
  final bool locked;
  final String notice;
  final String bookStatus;

  const MyDouyinReadChapter({
    required this.bookId,
    this.bookTitle = '',
    required this.itemId,
    this.title = '',
    this.index = 0,
    this.total = 0,
    this.prevId = '',
    this.nextId = '',
    this.paragraphs = const [],
    this.paragraph = 0,
    this.locked = false,
    this.notice = '',
    this.bookStatus = '',
  });

  factory MyDouyinReadChapter.fromJson(Map<String, dynamic> json) {
    return MyDouyinReadChapter(
      bookId: (json['bookId'] ?? '').toString(),
      bookTitle: (json['bookTitle'] ?? '').toString(),
      itemId: (json['itemId'] ?? '').toString(),
      title: (json['title'] ?? '').toString(),
      index: _readInt(json['index']),
      total: _readInt(json['total']),
      prevId: (json['prevId'] ?? '').toString(),
      nextId: (json['nextId'] ?? '').toString(),
      paragraphs: _readStringList(json['paragraphs']),
      paragraph: _readInt(json['paragraph']),
      locked: json['locked'] == true,
      notice: (json['notice'] ?? '').toString(),
      bookStatus: (json['bookStatus'] ?? '').toString(),
    );
  }
}

/// Wire model for `MarketPlugin` returned by `GET /api/v1/plugins/market`.
class MyDouyinMarketPlugin {
  final String id;
  final String label;
  final String description;
  final String author;
  final String version;
  final String installedVersion;
  final String state; // not_installed | installed | update_available
  final String group;
  final String accentColor;
  final List<String> capabilities;
  final List<String> tags;
  final bool official;
  final String iconUrl;
  final String unsupported;

  const MyDouyinMarketPlugin({
    required this.id,
    this.label = '',
    this.description = '',
    this.author = '',
    this.version = '',
    this.installedVersion = '',
    this.state = 'not_installed',
    this.group = '',
    this.accentColor = '',
    this.capabilities = const [],
    this.tags = const [],
    this.official = false,
    this.iconUrl = '',
    this.unsupported = '',
  });

  bool get isInstalled => state == 'installed' || state == 'update_available';
  bool get hasUpdate => state == 'update_available';

  factory MyDouyinMarketPlugin.fromJson(Map<String, dynamic> json) {
    return MyDouyinMarketPlugin(
      id: (json['id'] ?? '').toString(),
      label: (json['label'] ?? '').toString(),
      description: (json['description'] ?? '').toString(),
      author: (json['author'] ?? '').toString(),
      version: (json['version'] ?? '').toString(),
      installedVersion: (json['installedVersion'] ?? '').toString(),
      state: (json['state'] ?? 'not_installed').toString(),
      group: (json['group'] ?? '').toString(),
      accentColor: (json['accentColor'] ?? '').toString(),
      capabilities: _readStringList(json['capabilities']),
      tags: _readStringList(json['tags']),
      official: json['official'] == true,
      iconUrl: (json['iconUrl'] ?? '').toString(),
      unsupported: (json['unsupported'] ?? '').toString(),
    );
  }
}

/// Wire model for comment replies (`CommentReply`).
class MyDouyinCommentReply {
  final String id;
  final String author;
  final String avatar;
  final String replyTo;
  final String text;
  final String timeText;
  final String location;
  final int likeCount;
  final bool liked;

  const MyDouyinCommentReply({
    this.id = '',
    this.author = '',
    this.avatar = '',
    this.replyTo = '',
    this.text = '',
    this.timeText = '',
    this.location = '',
    this.likeCount = 0,
    this.liked = false,
  });

  factory MyDouyinCommentReply.fromJson(Map<String, dynamic> json) {
    return MyDouyinCommentReply(
      id: (json['id'] ?? '').toString(),
      author: (json['author'] ?? '').toString(),
      avatar: (json['avatar'] ?? '').toString(),
      replyTo: (json['replyTo'] ?? '').toString(),
      text: (json['text'] ?? '').toString(),
      timeText: (json['timeText'] ?? '').toString(),
      location: (json['location'] ?? '').toString(),
      likeCount: _readInt(json['likeCount']),
      liked: json['liked'] == true,
    );
  }
}

/// Wire model for `Comment`.
class MyDouyinComment {
  final String id;
  final String author;
  final String avatar;
  final String text;
  final String timeText;
  final String location;
  final int likeCount;
  final bool liked;
  final int replyCount;
  final bool pinned;
  final bool isAuthor;
  final bool translatable;
  final List<String> images;
  final List<MyDouyinCommentReply> replies;

  const MyDouyinComment({
    required this.id,
    this.author = '',
    this.avatar = '',
    this.text = '',
    this.timeText = '',
    this.location = '',
    this.likeCount = 0,
    this.liked = false,
    this.replyCount = 0,
    this.pinned = false,
    this.isAuthor = false,
    this.translatable = false,
    this.images = const [],
    this.replies = const [],
  });

  MyDouyinComment copyWith({bool? liked, int? likeCount}) {
    return MyDouyinComment(
      id: id,
      author: author,
      avatar: avatar,
      text: text,
      timeText: timeText,
      location: location,
      likeCount: likeCount ?? this.likeCount,
      liked: liked ?? this.liked,
      replyCount: replyCount,
      pinned: pinned,
      isAuthor: isAuthor,
      translatable: translatable,
      images: images,
      replies: replies,
    );
  }

  factory MyDouyinComment.fromJson(Map<String, dynamic> json) {
    return MyDouyinComment(
      id: (json['id'] ?? '').toString(),
      author: (json['author'] ?? '').toString(),
      avatar: (json['avatar'] ?? '').toString(),
      text: (json['text'] ?? '').toString(),
      timeText: (json['timeText'] ?? '').toString(),
      location: (json['location'] ?? '').toString(),
      likeCount: _readInt(json['likeCount']),
      liked: json['liked'] == true,
      replyCount: _readInt(json['replyCount']),
      pinned: json['pinned'] == true,
      isAuthor: json['isAuthor'] == true,
      translatable: json['translatable'] == true,
      images: _readStringList(json['images']),
      replies: _readObjectList(json['replies'], MyDouyinCommentReply.fromJson),
    );
  }
}

class MyDouyinCommentPage {
  final List<MyDouyinComment> items;
  final String nextCursor;
  final bool hasMore;
  final bool canPost;
  final int total;

  const MyDouyinCommentPage({
    this.items = const [],
    this.nextCursor = '',
    this.hasMore = false,
    this.canPost = false,
    this.total = 0,
  });

  factory MyDouyinCommentPage.fromJson(Map<String, dynamic> json) {
    return MyDouyinCommentPage(
      items: _readObjectList(json['items'], MyDouyinComment.fromJson),
      nextCursor: (json['nextCursor'] ?? '').toString(),
      hasMore: json['hasMore'] == true,
      canPost: json['canPost'] == true,
      total: _readInt(json['total']),
    );
  }
}

/// Wire model for `DownloadItem` returned by `/api/v1/downloads`.
class MyDouyinDownloadItem {
  final String jobId;
  final String source;
  final String id;
  final String title;
  final String subtitle;
  final String author;
  final String cover;
  final int episodeIndex;
  final String quality;
  final String mediaType;
  final String streamType;
  final String status; // queued | downloading | completed | failed | canceled
  final double progress;
  final int bytesDone;
  final int bytesTotal;
  final String fileUrl;
  final String danmakuEndpoint;
  final String error;

  const MyDouyinDownloadItem({
    required this.jobId,
    required this.source,
    required this.id,
    this.title = '',
    this.subtitle = '',
    this.author = '',
    this.cover = '',
    this.episodeIndex = 0,
    this.quality = '',
    this.mediaType = 'video',
    this.streamType = 'progressive',
    this.status = 'queued',
    this.progress = 0,
    this.bytesDone = 0,
    this.bytesTotal = 0,
    this.fileUrl = '',
    this.danmakuEndpoint = '',
    this.error = '',
  });

  bool get isCompleted => status == 'completed';
  bool get isActive => status == 'queued' || status == 'downloading';
  bool get canRetry => status == 'failed' || status == 'canceled';

  factory MyDouyinDownloadItem.fromJson(Map<String, dynamic> json) {
    return MyDouyinDownloadItem(
      jobId: (json['jobId'] ?? '').toString(),
      source: (json['source'] ?? '').toString(),
      id: (json['id'] ?? '').toString(),
      title: (json['title'] ?? '').toString(),
      subtitle: (json['subtitle'] ?? '').toString(),
      author: (json['author'] ?? '').toString(),
      cover: (json['cover'] ?? '').toString(),
      episodeIndex: _readInt(json['episodeIndex']),
      quality: (json['quality'] ?? '').toString(),
      mediaType: (json['mediaType'] ?? 'video').toString(),
      streamType: (json['streamType'] ?? 'progressive').toString(),
      status: (json['status'] ?? 'queued').toString(),
      progress: _readDouble(json['progress']),
      bytesDone: _readInt(json['bytesDone']),
      bytesTotal: _readInt(json['bytesTotal']),
      fileUrl: (json['fileUrl'] ?? '').toString(),
      danmakuEndpoint: (json['danmakuEndpoint'] ?? '').toString(),
      error: (json['error'] ?? '').toString(),
    );
  }
}

/// Wire model for Douyin DM conversation (`DMConversation`).
class MyDouyinDMConversation {
  final String id;
  final String name;
  final String avatar;
  final bool group;
  final String lastText;
  final int lastAt;
  final int unread;

  const MyDouyinDMConversation({
    required this.id,
    this.name = '',
    this.avatar = '',
    this.group = false,
    this.lastText = '',
    this.lastAt = 0,
    this.unread = 0,
  });

  factory MyDouyinDMConversation.fromJson(Map<String, dynamic> json) {
    return MyDouyinDMConversation(
      id: (json['id'] ?? '').toString(),
      name: (json['name'] ?? '').toString(),
      avatar: (json['avatar'] ?? '').toString(),
      group: json['group'] == true,
      lastText: (json['lastText'] ?? '').toString(),
      lastAt: _readInt(json['lastAt']),
      unread: _readInt(json['unread']),
    );
  }
}

/// Wire model for Douyin DM message (`DMMessage`).
class MyDouyinDMMessage {
  final String kind;
  final bool mine;
  final String sender;
  final String text;
  final String image;
  final MyDouyinMediaCard? share;
  final int at;

  const MyDouyinDMMessage({
    this.kind = 'text',
    this.mine = false,
    this.sender = '',
    this.text = '',
    this.image = '',
    this.share,
    this.at = 0,
  });

  factory MyDouyinDMMessage.fromJson(Map<String, dynamic> json) {
    final rawShare = json['share'];
    return MyDouyinDMMessage(
      kind: (json['kind'] ?? 'text').toString(),
      mine: json['mine'] == true,
      sender: (json['sender'] ?? '').toString(),
      text: (json['text'] ?? '').toString(),
      image: (json['image'] ?? '').toString(),
      share: rawShare is Map
          ? MyDouyinMediaCard.fromJson(Map<String, dynamic>.from(rawShare))
          : null,
      at: _readInt(json['at']),
    );
  }
}

class MyDouyinDMThread {
  final MyDouyinDMConversation conversation;
  final List<MyDouyinDMMessage> messages;

  const MyDouyinDMThread({
    required this.conversation,
    this.messages = const [],
  });

  factory MyDouyinDMThread.fromJson(Map<String, dynamic> json) {
    final rawConv = json['conversation'];
    return MyDouyinDMThread(
      conversation: rawConv is Map
          ? MyDouyinDMConversation.fromJson(Map<String, dynamic>.from(rawConv))
          : const MyDouyinDMConversation(id: ''),
      messages: _readObjectList(json['messages'], MyDouyinDMMessage.fromJson),
    );
  }
}

/// Saved account for multi-account switching (`GET /api/v1/auth/{mode}/accounts`).
class MyDouyinSavedAccount {
  final String id;
  final String name;
  final String handle;
  final String avatar;
  final bool active;

  const MyDouyinSavedAccount({
    required this.id,
    this.name = '',
    this.handle = '',
    this.avatar = '',
    this.active = false,
  });

  factory MyDouyinSavedAccount.fromJson(Map<String, dynamic> json) {
    return MyDouyinSavedAccount(
      id: (json['id'] ?? '').toString(),
      name: (json['name'] ?? '').toString(),
      handle: (json['handle'] ?? '').toString(),
      avatar: (json['avatar'] ?? '').toString(),
      active: json['active'] == true,
    );
  }
}

/// TVBox source entry (`GET /api/v1/tvbox/sources`).
class MyDouyinTVSource {
  final String id;
  final String name;
  final String url;
  final String kind; // sub | disk | live
  final String type; // openlist | webdav | ''
  final bool active;

  const MyDouyinTVSource({
    required this.id,
    this.name = '',
    this.url = '',
    this.kind = 'sub',
    this.type = '',
    this.active = false,
  });

  factory MyDouyinTVSource.fromJson(Map<String, dynamic> json, {String kind = 'sub', bool active = false}) {
    return MyDouyinTVSource(
      id: (json['id'] ?? '').toString(),
      name: (json['name'] ?? '').toString(),
      url: (json['url'] ?? '').toString(),
      kind: (json['kind'] ?? kind).toString(),
      type: (json['type'] ?? '').toString(),
      active: json['active'] == true || active,
    );
  }
}

class MyDouyinTVSourcesBundle {
  final List<MyDouyinTVSource> subscriptions;
  final List<MyDouyinTVSource> disks;
  final List<MyDouyinTVSource> lives;
  final String activeSubId;

  const MyDouyinTVSourcesBundle({
    this.subscriptions = const [],
    this.disks = const [],
    this.lives = const [],
    this.activeSubId = '',
  });

  factory MyDouyinTVSourcesBundle.fromJson(Map<String, dynamic> json) {
    final activeId = (json['activeSubId'] ?? '').toString();
    List<MyDouyinTVSource> parseList(dynamic raw, String kind) {
      if (raw is! List) return const [];
      return raw.whereType<Map>().map((e) {
        final m = Map<String, dynamic>.from(e);
        return MyDouyinTVSource.fromJson(
          m,
          kind: kind,
          active: kind == 'sub' && (m['id'] ?? '').toString() == activeId,
        );
      }).toList();
    }

    return MyDouyinTVSourcesBundle(
      subscriptions: parseList(json['subscriptions'], 'sub'),
      disks: parseList(json['disks'], 'disk'),
      lives: parseList(json['lives'], 'live'),
      activeSubId: activeId,
    );
  }
}

class MyDouyinDiskEntry {
  final String name;
  final String path;
  final bool isDir;
  final int size;
  final bool isVideo;
  final String url;

  const MyDouyinDiskEntry({
    required this.name,
    this.path = '',
    this.isDir = false,
    this.size = 0,
    this.isVideo = false,
    this.url = '',
  });

  factory MyDouyinDiskEntry.fromJson(Map<String, dynamic> json) {
    return MyDouyinDiskEntry(
      name: (json['name'] ?? '').toString(),
      path: (json['path'] ?? '').toString(),
      isDir: json['isDir'] == true,
      size: _readInt(json['size']),
      isVideo: json['isVideo'] == true,
      url: (json['url'] ?? '').toString(),
    );
  }
}

/// Comic chapter page (`ComicPageWire`).
class MyDouyinComicPage {
  final int index;
  final String url;
  final int width;
  final int height;

  const MyDouyinComicPage({
    required this.index,
    required this.url,
    this.width = 0,
    this.height = 0,
  });

  factory MyDouyinComicPage.fromJson(Map<String, dynamic> json) {
    return MyDouyinComicPage(
      index: _readInt(json['index']),
      url: (json['url'] ?? '').toString(),
      width: _readInt(json['width']),
      height: _readInt(json['height']),
    );
  }
}

/// Comic chapter (`ComicChapterWire`).
class MyDouyinComicChapter {
  final String bookId;
  final String bookTitle;
  final String chapterId;
  final String title;
  final int index;
  final int total;
  final String prevId;
  final String nextId;
  final List<MyDouyinComicPage> pages;

  const MyDouyinComicChapter({
    required this.bookId,
    this.bookTitle = '',
    required this.chapterId,
    this.title = '',
    this.index = 0,
    this.total = 0,
    this.prevId = '',
    this.nextId = '',
    this.pages = const [],
  });

  factory MyDouyinComicChapter.fromJson(Map<String, dynamic> json) {
    return MyDouyinComicChapter(
      bookId: (json['bookId'] ?? '').toString(),
      bookTitle: (json['bookTitle'] ?? '').toString(),
      chapterId: (json['chapterId'] ?? '').toString(),
      title: (json['title'] ?? '').toString(),
      index: _readInt(json['index']),
      total: _readInt(json['total']),
      prevId: (json['prevId'] ?? '').toString(),
      nextId: (json['nextId'] ?? '').toString(),
      pages: _readObjectList(json['pages'], MyDouyinComicPage.fromJson),
    );
  }
}

/// Search suggestions / hot words / recent history (`GET /api/v1/search/suggest`).
class MyDouyinSearchSuggest {
  final List<String> suggestions;
  final List<String> hot;
  final List<String> recent;

  const MyDouyinSearchSuggest({
    this.suggestions = const [],
    this.hot = const [],
    this.recent = const [],
  });

  factory MyDouyinSearchSuggest.fromJson(Map<String, dynamic> json) {
    return MyDouyinSearchSuggest(
      suggestions: _readStringList(json['suggestions']),
      hot: _readStringList(json['hot']),
      recent: _readStringList(json['recent']),
    );
  }
}

String myDouyinFormatBytes(int bytes) {
  if (bytes <= 0) return '0 B';
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  if (bytes < 1024 * 1024 * 1024) {
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }
  return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
}

/// Real-time event frame emitted over `WS /api/v1/events`.
class MyDouyinCoreEvent {
  final String type;
  final dynamic payload;

  const MyDouyinCoreEvent({required this.type, this.payload});

  factory MyDouyinCoreEvent.fromJson(Map<String, dynamic> json) {
    return MyDouyinCoreEvent(
      type: (json['type'] ?? '').toString(),
      payload: json['payload'],
    );
  }
}

/// Folder a video can be collected into (`GET /api/v1/modes/{mode}/folders`).
class MyDouyinCollectFolder {
  final String id;
  final String title;
  final bool isPrivate;
  final bool contains;

  const MyDouyinCollectFolder({
    required this.id,
    this.title = '',
    this.isPrivate = false,
    this.contains = false,
  });

  factory MyDouyinCollectFolder.fromJson(Map<String, dynamic> json) {
    return MyDouyinCollectFolder(
      id: (json['id'] ?? '').toString(),
      title: (json['title'] ?? '').toString(),
      isPrivate: json['private'] == true,
      contains: json['contains'] == true,
    );
  }
}

/// Douyin friend or group target returned by `GET /api/v1/douyin/share/friends`.
class MyDouyinShareFriend {
  final String id;
  final String uid;
  final String name;
  final String nickname;
  final String avatar;
  final bool group;

  const MyDouyinShareFriend({
    required this.id,
    this.uid = '',
    this.name = '',
    this.nickname = '',
    this.avatar = '',
    this.group = false,
  });

  String get displayName =>
      name.isNotEmpty ? name : (nickname.isNotEmpty ? nickname : id);

  factory MyDouyinShareFriend.fromJson(Map<String, dynamic> json) {
    return MyDouyinShareFriend(
      id: (json['id'] ?? '').toString(),
      uid: (json['uid'] ?? '').toString(),
      name: (json['name'] ?? '').toString(),
      nickname: (json['nickname'] ?? '').toString(),
      avatar: (json['avatar'] ?? '').toString(),
      group: json['group'] == true,
    );
  }
}

/// Wire model for `GET/PUT /api/v1/webdav`.
class MyDouyinWebDAVView {
  final String url;
  final String dir;
  final String user;
  final bool passwordSet;
  final bool passphraseSet;
  final bool autoSync;
  final int syncedAt;
  final int syncUp;
  final int syncDown;
  final String syncError;

  const MyDouyinWebDAVView({
    this.url = '',
    this.dir = '',
    this.user = '',
    this.passwordSet = false,
    this.passphraseSet = false,
    this.autoSync = false,
    this.syncedAt = 0,
    this.syncUp = 0,
    this.syncDown = 0,
    this.syncError = '',
  });

  factory MyDouyinWebDAVView.fromJson(Map<String, dynamic> json) {
    return MyDouyinWebDAVView(
      url: (json['url'] ?? '').toString(),
      dir: (json['dir'] ?? '').toString(),
      user: (json['user'] ?? '').toString(),
      passwordSet: json['passwordSet'] == true,
      passphraseSet: json['passphraseSet'] == true,
      autoSync: json['autoSync'] == true,
      syncedAt: _readInt(json['syncedAt']),
      syncUp: _readInt(json['syncUp']),
      syncDown: _readInt(json['syncDown']),
      syncError: (json['syncError'] ?? '').toString(),
    );
  }
}

/// Core settings subset (`GET/PUT /api/v1/settings`).
class MyDouyinCoreSettings {
  final String proxyUrl;
  final bool tvboxUseProxy;
  final bool tvboxLocalT3;
  final bool skipLive;
  final bool autoNext;
  final bool danmaku;
  final bool subtitles;
  final bool subtitleBilingual;
  final bool skipIntroOutro;
  final bool loudnessNorm;
  final double defaultSpeed;
  final int youtubeQuality;
  final List<String> hiddenModes;

  const MyDouyinCoreSettings({
    this.proxyUrl = '',
    this.tvboxUseProxy = false,
    this.tvboxLocalT3 = false,
    this.skipLive = false,
    this.autoNext = true,
    this.danmaku = true,
    this.subtitles = true,
    this.subtitleBilingual = false,
    this.skipIntroOutro = false,
    this.loudnessNorm = false,
    this.defaultSpeed = 1.0,
    this.youtubeQuality = 0,
    this.hiddenModes = const [],
  });

  factory MyDouyinCoreSettings.fromJson(Map<String, dynamic> json) {
    return MyDouyinCoreSettings(
      proxyUrl: (json['proxyUrl'] ?? '').toString(),
      tvboxUseProxy: json['tvboxUseProxy'] == true,
      tvboxLocalT3: json['tvboxLocalT3'] == true,
      skipLive: json['skipLive'] == true,
      autoNext: json['autoNext'] != false,
      danmaku: json['danmaku'] != false,
      subtitles: json['subtitles'] != false,
      subtitleBilingual: json['subtitleBilingual'] == true,
      skipIntroOutro: json['skipIntroOutro'] == true,
      loudnessNorm: json['loudnessNorm'] == true,
      defaultSpeed: _readDouble(json['defaultSpeed'], fallback: 1.0),
      youtubeQuality: _readInt(json['youtubeQuality']),
      hiddenModes: _readStringList(json['hiddenModes']),
    );
  }
}

/// Dynamic plugin settings schema (`GET /api/v1/modes/{mode}/settings`).
class MyDouyinPluginSettingField {
  final String key;
  final String kind;
  final String label;
  final String description;
  final String placeholder;
  final String value;
  final bool boolValue;
  final String actionId;
  final String buttonLabel;
  final List<MyDouyinFilterOption> options;

  const MyDouyinPluginSettingField({
    required this.key,
    required this.kind,
    this.label = '',
    this.description = '',
    this.placeholder = '',
    this.value = '',
    this.boolValue = false,
    this.actionId = '',
    this.buttonLabel = '',
    this.options = const [],
  });

  factory MyDouyinPluginSettingField.fromJson(Map<String, dynamic> json) {
    return MyDouyinPluginSettingField(
      key: (json['key'] ?? '').toString(),
      kind: (json['kind'] ?? 'text').toString(),
      label: (json['label'] ?? '').toString(),
      description: (json['description'] ?? '').toString(),
      placeholder: (json['placeholder'] ?? '').toString(),
      value: (json['value'] ?? '').toString(),
      boolValue: json['boolValue'] == true,
      actionId: (json['actionId'] ?? '').toString(),
      buttonLabel: (json['buttonLabel'] ?? '').toString(),
      options: _readObjectList(json['options'], MyDouyinFilterOption.fromJson),
    );
  }
}

class MyDouyinPluginSettingsSection {
  final String id;
  final String title;
  final String description;
  final List<MyDouyinPluginSettingField> fields;

  const MyDouyinPluginSettingsSection({
    this.id = '',
    this.title = '',
    this.description = '',
    this.fields = const [],
  });

  factory MyDouyinPluginSettingsSection.fromJson(Map<String, dynamic> json) {
    return MyDouyinPluginSettingsSection(
      id: (json['id'] ?? '').toString(),
      title: (json['title'] ?? '').toString(),
      description: (json['description'] ?? '').toString(),
      fields: _readObjectList(json['fields'], MyDouyinPluginSettingField.fromJson),
    );
  }
}

class MyDouyinPluginSettings {
  final String title;
  final String status;
  final String statusTone;
  final List<MyDouyinPluginSettingsSection> sections;

  const MyDouyinPluginSettings({
    this.title = '',
    this.status = '',
    this.statusTone = '',
    this.sections = const [],
  });

  factory MyDouyinPluginSettings.fromJson(Map<String, dynamic> json) {
    return MyDouyinPluginSettings(
      title: (json['title'] ?? '').toString(),
      status: (json['status'] ?? '').toString(),
      statusTone: (json['statusTone'] ?? '').toString(),
      sections: _readObjectList(json['sections'], MyDouyinPluginSettingsSection.fromJson),
    );
  }
}

/// Parses WebVTT or SRT subtitle text into timed cues.
List<MyDouyinSubtitleCue> parseMyDouyinSubtitles(String raw) {
  final normalized = raw.replaceAll('\r\n', '\n').replaceAll('\r', '\n').trim();
  if (normalized.isEmpty) return const [];
  final blocks = normalized.split(RegExp(r'\n{2,}'));
  final cues = <MyDouyinSubtitleCue>[];
  final timeRe = RegExp(
    r'(\d{1,2}:)?(\d{2}):(\d{2})[.,](\d{3})\s*-->\s*(\d{1,2}:)?(\d{2}):(\d{2})[.,](\d{3})',
  );
  final tagRe = RegExp(r'<[^>]+>');

  Duration parseMatchTime(String? hStr, String mStr, String sStr, String msStr) {
    final h = hStr != null ? int.tryParse(hStr.replaceAll(':', '')) ?? 0 : 0;
    final m = int.tryParse(mStr) ?? 0;
    final s = int.tryParse(sStr) ?? 0;
    final ms = int.tryParse(msStr) ?? 0;
    return Duration(hours: h, minutes: m, seconds: s, milliseconds: ms);
  }

  for (final block in blocks) {
    final lines = block.split('\n');
    var timeIdx = -1;
    RegExpMatch? match;
    for (var i = 0; i < lines.length; i++) {
      final m = timeRe.firstMatch(lines[i]);
      if (m != null) {
        timeIdx = i;
        match = m;
        break;
      }
    }
    if (timeIdx < 0 || match == null) continue;
    final start = parseMatchTime(
      match.group(1),
      match.group(2)!,
      match.group(3)!,
      match.group(4)!,
    );
    final end = parseMatchTime(
      match.group(5),
      match.group(6)!,
      match.group(7)!,
      match.group(8)!,
    );
    final text = lines
        .sublist(timeIdx + 1)
        .map((l) => l.replaceAll(tagRe, '').trim())
        .where((l) => l.isNotEmpty)
        .join('\n');
    if (text.isNotEmpty && end >= start) {
      cues.add(MyDouyinSubtitleCue(start: start, end: end, text: text));
    }
  }
  cues.sort((a, b) => a.start.compareTo(b.start));
  return cues;
}

double myDouyinAspectRatio(String aspect, {bool isVertical = false}) {
  switch (aspect.trim()) {
    case '16:9':
      return 16 / 9;
    case '2:3':
      return 2 / 3;
    case '3:4':
      return 3 / 4;
    case '9:16':
      return 9 / 16;
    case '1:1':
      return 1.0;
    default:
      return isVertical ? 9 / 16 : 16 / 9;
  }
}

Color? myDouyinParseHexColor(String raw) {
  var hex = raw.trim().replaceFirst('#', '');
  if (hex.isEmpty) return null;
  if (hex.length == 6) hex = 'FF$hex';
  if (hex.length != 8) return null;
  final val = int.tryParse(hex, radix: 16);
  if (val == null) return null;
  return Color(val);
}

Color myDouyinDefaultModeColor(String modeId) {
  switch (modeId) {
    case 'douyin':
      return const Color(0xFFFE2C55);
    case 'hongguo':
      return const Color(0xFFFF6B35);
    case 'tiktok':
      return const Color(0xFF25F4EE);
    case 'bili':
      return const Color(0xFFFB7299);
    case 'youtube':
      return const Color(0xFFFF0033);
    case 'renren':
      return const Color(0xFF3B82F6);
    case 'tvbox':
      return const Color(0xFF8B5CF6);
    case 'live':
      return const Color(0xFF10B981);
    case 'fanqie':
    case 'weread':
      return const Color(0xFFF59E0B);
    case 'ximalaya':
      return const Color(0xFFEF4444);
    default:
      return const Color(0xFF00AEEC);
  }
}

String myDouyinFormatDuration(int seconds) {
  if (seconds <= 0) return '00:00';
  final h = seconds ~/ 3600;
  final m = (seconds % 3600) ~/ 60;
  final s = seconds % 60;
  if (h > 0) {
    return '${h.toString().padLeft(2, '0')}:${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
  }
  return '${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
}

int _readInt(dynamic value, {int fallback = 0}) {
  if (value is int) return value;
  if (value is num) return value.toInt();
  if (value is String) return int.tryParse(value) ?? fallback;
  return fallback;
}

double _readDouble(dynamic value, {double fallback = 0.0}) {
  if (value is double) return value;
  if (value is num) return value.toDouble();
  if (value is String) return double.tryParse(value) ?? fallback;
  return fallback;
}

List<String> _readStringList(dynamic value) {
  if (value is! List) return const [];
  return value.map((e) => e.toString()).toList();
}

List<T> _readObjectList<T>(
  dynamic value,
  T Function(Map<String, dynamic>) parser,
) {
  if (value is! List) return const [];
  final result = <T>[];
  for (final item in value) {
    if (item is Map<String, dynamic>) {
      result.add(parser(item));
    } else if (item is Map) {
      result.add(parser(Map<String, dynamic>.from(item)));
    }
  }
  return result;
}
