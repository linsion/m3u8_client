import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import '../models/models.dart';

typedef TelegramLinkPreviewFetcher = Future<TelegramWebPage?> Function(
  String url,
);

/// Fetches, parses, and caches website metadata (`og:*`, `twitter:*`, `<title>`,
/// `<meta name="description">`, favicon, and Telegram `t.me` page info) so links
/// inside Telegram messages render rich preview cards matching the official client.
class TelegramLinkPreviewService {
  TelegramLinkPreviewService._();

  static final TelegramLinkPreviewService instance =
      TelegramLinkPreviewService._();

  static const int _maxCacheEntries = 400;
  static const int _maxConcurrentFetches = 4;
  static const int _maxHtmlBytes = 256 * 1024;
  static const Duration _negativeCacheTtl = Duration(minutes: 5);
  static const Duration _requestTimeout = Duration(seconds: 6);

  /// Optional test hook to override network fetches.
  static TelegramLinkPreviewFetcher? debugFetcher;

  /// Optional hook to disable network fetches completely in headless tests.
  static bool disableNetworkFetch = false;

  final LinkedHashMap<String, TelegramWebPage> _cache =
      LinkedHashMap<String, TelegramWebPage>();
  final Map<String, DateTime> _failedAt = <String, DateTime>{};
  final Map<String, Future<TelegramWebPage?>> _inFlight =
      <String, Future<TelegramWebPage?>>{};
  final Queue<Completer<void>> _waitQueue = Queue<Completer<void>>();
  int _activeFetches = 0;

  void clearCache() {
    _cache.clear();
    _failedAt.clear();
    _inFlight.clear();
  }

  /// Stores a known preview (for example, one returned by the MTProto backend).
  void seed(TelegramWebPage page) {
    final key = normalizeUrl(page.url);
    if (key.isEmpty || !page.hasUsefulMetadata) return;
    _putCache(key, page);
  }

  /// Returns a cached preview synchronously if already available.
  TelegramWebPage? getCached(String rawUrl) {
    final key = normalizeUrl(rawUrl);
    if (key.isEmpty) return null;
    final hit = _cache.remove(key);
    if (hit != null) {
      // Refresh LRU position.
      _cache[key] = hit;
    }
    return hit;
  }

  bool isLoading(String rawUrl) {
    final key = normalizeUrl(rawUrl);
    return key.isNotEmpty && _inFlight.containsKey(key);
  }

  bool hasRecentFailure(String rawUrl) {
    final key = normalizeUrl(rawUrl);
    if (key.isEmpty) return false;
    final at = _failedAt[key];
    if (at == null) return false;
    if (DateTime.now().difference(at) >= _negativeCacheTtl) {
      _failedAt.remove(key);
      return false;
    }
    return true;
  }

  /// Normalizes a link for preview caching and fetching.
  static String normalizeUrl(String raw) {
    var u = TelegramTextLink.sanitizeUrl(raw);
    if (u.isEmpty) return '';
    final lower = u.toLowerCase();
    if (lower.startsWith('magnet:') ||
        lower.startsWith('ed2k:') ||
        lower.startsWith('thunder:') ||
        lower.startsWith('tg:') ||
        lower.startsWith('telegram:') ||
        lower.startsWith('#') ||
        lower.startsWith('@')) {
      return '';
    }
    if (!lower.startsWith('http://') && !lower.startsWith('https://')) {
      if (lower.startsWith('t.me/') ||
          lower.startsWith('telegram.me/') ||
          lower.startsWith('telegram.dog/')) {
        u = 'https://$u';
      } else {
        return '';
      }
    }
    if (RegExp(r'^https?://\d+(?:\.\d+){1,4}/?$').hasMatch(u)) {
      return '';
    }
    final uri = Uri.tryParse(u) ?? Uri.tryParse(Uri.encodeFull(u));
    if (uri == null || !uri.hasAuthority || uri.host.isEmpty) {
      return '';
    }
    if (uri.scheme != 'http' && uri.scheme != 'https') {
      return '';
    }
    return uri.hasFragment ? uri.removeFragment().toString() : uri.toString();
  }

  static bool isPreviewableWebUrl(String raw) => normalizeUrl(raw).isNotEmpty;

  static bool isTelegramHost(String rawUrl) {
    final uri = Uri.tryParse(rawUrl.contains('://') ? rawUrl : 'https://$rawUrl');
    if (uri == null) return false;
    final h = uri.host.toLowerCase().replaceFirst(RegExp(r'^www\.'), '');
    return h == 't.me' || h == 'telegram.me' || h == 'telegram.dog';
  }

  /// Fetches preview metadata for [rawUrl] with LRU caching, deduplication,
  /// and concurrency limiting.
  Future<TelegramWebPage?> fetch(String rawUrl) {
    final key = normalizeUrl(rawUrl);
    if (key.isEmpty) return Future<TelegramWebPage?>.value(null);

    final cached = getCached(key);
    if (cached != null) return Future<TelegramWebPage?>.value(cached);

    if (hasRecentFailure(key)) return Future<TelegramWebPage?>.value(null);

    final existing = _inFlight[key];
    if (existing != null) return existing;

    if (debugFetcher == null && disableNetworkFetch) {
      return Future<TelegramWebPage?>.value(null);
    }

    final future = _runFetch(key);
    _inFlight[key] = future;
    future.whenComplete(() {
      _inFlight.remove(key);
    });
    return future;
  }

  Future<TelegramWebPage?> _runFetch(String normalizedUrl) async {
    final override = debugFetcher;
    if (override != null) {
      try {
        final res = await override(normalizedUrl);
        if (res != null && res.hasUsefulMetadata) {
          _putCache(normalizedUrl, res);
          _failedAt.remove(normalizedUrl);
          return res;
        }
      } catch (_) {}
      _failedAt[normalizedUrl] = DateTime.now();
      return null;
    }

    await _acquireSlot();
    try {
      final res = await _fetchFromNetwork(normalizedUrl);
      if (res != null && res.hasUsefulMetadata) {
        _putCache(normalizedUrl, res);
        _failedAt.remove(normalizedUrl);
        return res;
      }
      _failedAt[normalizedUrl] = DateTime.now();
      return null;
    } catch (_) {
      _failedAt[normalizedUrl] = DateTime.now();
      return null;
    } finally {
      _releaseSlot();
    }
  }

  Future<void> _acquireSlot() async {
    if (_activeFetches < _maxConcurrentFetches) {
      _activeFetches++;
      return;
    }
    final completer = Completer<void>();
    _waitQueue.addLast(completer);
    await completer.future;
  }

  void _releaseSlot() {
    if (_waitQueue.isNotEmpty) {
      final next = _waitQueue.removeFirst();
      next.complete();
    } else if (_activeFetches > 0) {
      _activeFetches--;
    }
  }

  void _putCache(String key, TelegramWebPage value) {
    _cache.remove(key);
    _cache[key] = value;
    while (_cache.length > _maxCacheEntries) {
      _cache.remove(_cache.keys.first);
    }
  }

  Future<TelegramWebPage?> _fetchFromNetwork(String normalizedUrl) async {
    final client = HttpClient()
      ..connectionTimeout = _requestTimeout
      ..autoUncompress = true;
    try {
      var currentUri = Uri.parse(normalizedUrl);
      HttpClientResponse? response;
      for (var hop = 0; hop < 5; hop++) {
        final req = await client.getUrl(currentUri).timeout(_requestTimeout);
        req.followRedirects = false;
        req.headers.set(
          HttpHeaders.userAgentHeader,
          'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) '
          'AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36',
        );
        req.headers.set(
          HttpHeaders.acceptHeader,
          'text/html,application/xhtml+xml,image/*;q=0.8,*/*;q=0.5',
        );
        req.headers.set(
          HttpHeaders.acceptLanguageHeader,
          'zh-CN,zh;q=0.9,en;q=0.8',
        );
        final res = await req.close().timeout(_requestTimeout);
        final isRedirect = res.statusCode == HttpStatus.movedPermanently ||
            res.statusCode == HttpStatus.found ||
            res.statusCode == HttpStatus.seeOther ||
            res.statusCode == HttpStatus.temporaryRedirect ||
            res.statusCode == HttpStatus.permanentRedirect;
        if (isRedirect) {
          final loc = res.headers.value(HttpHeaders.locationHeader);
          await res.drain<void>().timeout(_requestTimeout);
          if (loc == null || loc.trim().isEmpty) return null;
          final nextUri = currentUri.resolve(loc.trim());
          if (nextUri.scheme != 'http' && nextUri.scheme != 'https') {
            return null;
          }
          currentUri = nextUri;
          continue;
        }
        response = res;
        break;
      }
      if (response == null || response.statusCode != HttpStatus.ok) {
        return null;
      }

      final contentType =
          (response.headers.value(HttpHeaders.contentTypeHeader) ?? '')
              .toLowerCase();
      if (contentType.startsWith('image/')) {
        final pathSegs =
            currentUri.pathSegments.where((s) => s.isNotEmpty).toList();
        final fileName =
            pathSegs.isNotEmpty ? Uri.decodeComponent(pathSegs.last) : '';
        return TelegramWebPage(
          url: normalizedUrl,
          displayUrl: currentUri.host.replaceFirst(RegExp(r'^www\.'), ''),
          siteName: currentUri.host.replaceFirst(RegExp(r'^www\.'), ''),
          title: fileName.isNotEmpty ? fileName : '图片预览',
          imageUrl: currentUri.toString(),
          isLargeImage: true,
        );
      }

      if (contentType.isNotEmpty &&
          !contentType.contains('text/html') &&
          !contentType.contains('application/xhtml')) {
        return null;
      }

      final isTg = isTelegramHost(currentUri.toString());
      final bytes = <int>[];
      final completer = Completer<void>();
      late StreamSubscription<List<int>> sub;
      sub = response.listen(
        (chunk) {
          final remaining = _maxHtmlBytes - bytes.length;
          if (remaining > 0) {
            if (chunk.length <= remaining) {
              bytes.addAll(chunk);
            } else {
              bytes.addAll(chunk.sublist(0, remaining));
            }
          }
          if (bytes.length >= _maxHtmlBytes) {
            unawaited(sub.cancel());
            if (!completer.isCompleted) completer.complete();
            return;
          }
          if (!isTg && bytes.length >= 256) {
            final probe = utf8.decode(
              bytes.sublist(bytes.length > 512 ? bytes.length - 512 : 0),
              allowMalformed: true,
            );
            if (probe.toLowerCase().contains('</head>')) {
              unawaited(sub.cancel());
              if (!completer.isCompleted) completer.complete();
            }
          }
        },
        onDone: () {
          if (!completer.isCompleted) completer.complete();
        },
        onError: (_) {
          if (!completer.isCompleted) completer.complete();
        },
        cancelOnError: true,
      );
      await completer.future.timeout(_requestTimeout, onTimeout: () {
        unawaited(sub.cancel());
      });
      if (bytes.isEmpty) return null;

      final html = _decodeHtmlBytes(bytes, contentType);
      return parseHtmlMetadata(
        html,
        originalUrl: normalizedUrl,
        resolvedUrl: currentUri.toString(),
      );
    } finally {
      client.close(force: true);
    }
  }

  static String _decodeHtmlBytes(List<int> bytes, String contentType) {
    final ct = contentType.toLowerCase();
    if (ct.contains('iso-8859-1') || ct.contains('latin1')) {
      return latin1.decode(bytes, allowInvalid: true);
    }
    return utf8.decode(bytes, allowMalformed: true);
  }

  /// Parses HTML `<meta>` / `<title>` / `<link rel="icon">` and Telegram `t.me`
  /// tags into a [TelegramWebPage]. Pure function suitable for unit tests.
  static TelegramWebPage? parseHtmlMetadata(
    String html, {
    required String originalUrl,
    String? resolvedUrl,
  }) {
    if (html.trim().isEmpty) return null;
    final baseUri = Uri.tryParse(resolvedUrl ?? originalUrl) ??
        Uri.tryParse(originalUrl);
    if (baseUri == null) return null;

    final metaByKey = <String, String>{};
    final metaTagRegex = RegExp(r'<meta\b[^>]*>', caseSensitive: false);
    final attrRegex = RegExp(
      r'([a-zA-Z_:][-a-zA-Z0-9_:.]*)\s*=\s*(?:"([^"]*)"|' "'" r"([^']*)" "'" r'|([^\s"' "'" r'=<>`]+))',
    );

    Map<String, String> parseAttrs(String tag) {
      final attrs = <String, String>{};
      for (final m in attrRegex.allMatches(tag)) {
        final name = (m.group(1) ?? '').toLowerCase();
        final value = m.group(2) ?? m.group(3) ?? m.group(4) ?? '';
        if (name.isNotEmpty) {
          attrs[name] = value;
        }
      }
      return attrs;
    }

    for (final m in metaTagRegex.allMatches(html)) {
      final attrs = parseAttrs(m.group(0) ?? '');
      final key = (attrs['property'] ?? attrs['name'] ?? attrs['itemprop'] ?? '')
          .trim()
          .toLowerCase();
      final content = _cleanText(attrs['content'] ?? '');
      if (key.isNotEmpty && content.isNotEmpty && !metaByKey.containsKey(key)) {
        metaByKey[key] = content;
      }
    }

    String pickMeta(List<String> keys) {
      for (final k in keys) {
        final v = metaByKey[k];
        if (v != null && v.isNotEmpty) return v;
      }
      return '';
    }

    // Parse <title>
    String htmlTitle = '';
    final titleMatch = RegExp(
      r'<title\b[^>]*>([\s\S]*?)</title>',
      caseSensitive: false,
    ).firstMatch(html);
    if (titleMatch != null) {
      htmlTitle = _cleanText(titleMatch.group(1) ?? '');
    }

    // Parse favicon <link>
    String favicon = '';
    final linkTagRegex = RegExp(r'<link\b[^>]*>', caseSensitive: false);
    for (final m in linkTagRegex.allMatches(html)) {
      final attrs = parseAttrs(m.group(0) ?? '');
      final rel = (attrs['rel'] ?? '').toLowerCase();
      final href = (attrs['href'] ?? '').trim();
      if (href.isEmpty) continue;
      if (rel == 'apple-touch-icon' ||
          rel.contains('apple-touch-icon') ||
          rel == 'icon' ||
          rel.contains('shortcut icon') ||
          rel.split(RegExp(r'\s+')).contains('icon')) {
        favicon = _resolveUrl(baseUri, _decodeHtmlEntities(href));
        if (rel.contains('apple-touch-icon') || rel == 'icon') break;
      }
    }

    // Parse Telegram t.me rich preview elements when present
    final isTg = isTelegramHost(baseUri.toString());
    String tgTitle = '';
    String tgExtra = '';
    String tgDesc = '';
    String tgPhoto = '';
    if (isTg) {
      tgTitle = _extractClassText(html, 'tgme_page_title');
      tgExtra = _extractClassText(html, 'tgme_page_extra');
      tgDesc = _extractClassText(html, 'tgme_page_description');
      final photoMatch = RegExp(
        r'class="[^"]*tgme_page_photo_image[^"]*"[^>]*src="([^"]+)"',
        caseSensitive: false,
      ).firstMatch(html);
      if (photoMatch != null) {
        tgPhoto = _resolveUrl(
          baseUri,
          _decodeHtmlEntities(photoMatch.group(1) ?? ''),
        );
      }
    }

    final host = baseUri.host.replaceFirst(RegExp(r'^www\.'), '');
    final siteName = pickMeta([
      'og:site_name',
      'application-name',
      'twitter:site',
    ]).replaceFirst(RegExp(r'^@'), '');
    final resolvedSiteName = siteName.isNotEmpty
        ? siteName
        : (isTg ? 'Telegram' : host);

    final title = tgTitle.isNotEmpty
        ? tgTitle
        : pickMeta(['og:title', 'twitter:title', 'name']).isNotEmpty
            ? pickMeta(['og:title', 'twitter:title', 'name'])
            : htmlTitle;
    final description = tgDesc.isNotEmpty
        ? tgDesc
        : pickMeta(['og:description', 'twitter:description', 'description']);
    final rawImage = tgPhoto.isNotEmpty
        ? tgPhoto
        : pickMeta(['og:image:secure_url', 'og:image', 'twitter:image', 'image']);
    final imageUrl = rawImage.isNotEmpty ? _resolveUrl(baseUri, rawImage) : '';
    final type = pickMeta(['og:type', 'twitter:card']);
    final author = pickMeta(['author', 'article:author']);
    final ogWidth = int.tryParse(pickMeta(['og:image:width'])) ?? 0;
    final ogHeight = int.tryParse(pickMeta(['og:image:height'])) ?? 0;
    final twitterCard = (metaByKey['twitter:card'] ?? '').toLowerCase();
    final isLargeImage = !isTg &&
        (twitterCard == 'summary_large_image' ||
            (ogWidth >= 400 && ogWidth > ogHeight));

    final page = TelegramWebPage(
      url: originalUrl,
      displayUrl: host,
      siteName: resolvedSiteName,
      title: title,
      description: description,
      type: type,
      author: author,
      imageUrl: imageUrl,
      faviconUrl: favicon,
      extra: tgExtra,
      isLargeImage: isLargeImage,
    );
    if (!page.hasUsefulMetadata) return null;
    // Avoid returning a hollow preview containing only the bare hostname.
    if (page.title.isEmpty &&
        page.description.isEmpty &&
        page.imageUrl.isEmpty &&
        page.extra.isEmpty) {
      return null;
    }
    return page;
  }

  static String _extractClassText(String html, String className) {
    final re = RegExp(
      '<[a-z0-9]+\\b[^>]*class="[^"]*\\b$className\\b[^"]*"[^>]*>([\\s\\S]*?)</[a-z0-9]+>',
      caseSensitive: false,
    );
    final m = re.firstMatch(html);
    if (m == null) return '';
    final stripped = (m.group(1) ?? '')
        .replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), '\n')
        .replaceAll(RegExp(r'<[^>]+>'), '');
    return _cleanText(stripped);
  }

  static String _resolveUrl(Uri baseUri, String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return '';
    if (trimmed.startsWith('data:')) return trimmed;
    final resolved = baseUri.resolve(trimmed);
    if (resolved.scheme != 'http' && resolved.scheme != 'https') {
      return '';
    }
    return resolved.toString();
  }

  static String _cleanText(String raw) {
    return _decodeHtmlEntities(raw)
        .replaceAll(RegExp(r'[\r\n\t]+'), ' ')
        .replaceAll(RegExp(r'\s{2,}'), ' ')
        .trim();
  }

  static String _decodeHtmlEntities(String input) {
    if (!input.contains('&')) return input;
    var out = input
        .replaceAll('&amp;', '&')
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll('&quot;', '"')
        .replaceAll('&apos;', "'")
        .replaceAll('&#39;', "'")
        .replaceAll('&nbsp;', ' ');
    out = out.replaceAllMapped(RegExp(r'&#x([0-9a-fA-F]+);'), (m) {
      final code = int.tryParse(m.group(1)!, radix: 16);
      if (code == null || code <= 0 || code > 0x10FFFF) return m.group(0)!;
      return String.fromCharCode(code);
    });
    out = out.replaceAllMapped(RegExp(r'&#(\d+);'), (m) {
      final code = int.tryParse(m.group(1)!);
      if (code == null || code <= 0 || code > 0x10FFFF) return m.group(0)!;
      return String.fromCharCode(code);
    });
    return out;
  }
}
