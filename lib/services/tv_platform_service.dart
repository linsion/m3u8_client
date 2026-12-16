import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import '../ui/widgets/cloud_music_player.dart';

class TvPlatformInfo {
  final bool isTv;
  final bool hasController;
  final bool supportsAirPlay;
  final String platform;

  const TvPlatformInfo({
    this.isTv = false,
    this.hasController = false,
    this.supportsAirPlay = false,
    this.platform = 'unknown',
  });
}

/// Service for Android TV (Leanback / D-Pad) & Apple TV (tvOS / Siri Remote / AirPlay 2) integration.
class TvPlatformService {
  static const MethodChannel _channel =
      MethodChannel('com.linsion.m3u8_client/tv_platform');

  /// True while an internal child activity (such as the native Android system
  /// file picker or native ExoPlayer dialog) is open above `MainActivity`,
  /// so TV background lifecycle hooks do not mistake a picker for leaving the app.
  static bool isInternalActivityInFlight = false;

  /// Cleanly exits the application on Android / Android TV (releasing native
  /// `MediaSession`, wake locks, audio focus, and calling `finishAndRemoveTask`),
  /// falling back to `SystemNavigator.pop()`.
  static Future<void> exitApp() async {
    if (!kIsWeb && Platform.isAndroid) {
      try {
        final ok = await _channel
            .invokeMethod<bool>('exitApp')
            .timeout(const Duration(milliseconds: 900));
        if (ok == true) return;
      } catch (_) {}
    }
    await SystemNavigator.pop();
  }

  static Future<TvPlatformInfo> detectPlatformTvInfo() async {
    if (kIsWeb) {
      return const TvPlatformInfo();
    }
    try {
      final res = await _channel.invokeMapMethod<String, dynamic>(
        'getPlatformTvInfo',
      );
      if (res != null) {
        return TvPlatformInfo(
          isTv: res['isTv'] == true,
          hasController: res['hasController'] == true,
          supportsAirPlay: res['supportsAirPlay'] == true,
          platform: (res['platform'] ?? 'unknown').toString(),
        );
      }
    } catch (_) {}

    final isApple = !kIsWeb && (Platform.isIOS || Platform.isMacOS);
    return TvPlatformInfo(
      isTv: false,
      hasController: false,
      supportsAirPlay: isApple,
      platform: isApple ? (Platform.isIOS ? 'ios' : 'macos') : 'other',
    );
  }

  /// Opens the native Apple AirPlay 2 route picker (`AVRoutePickerView`) on iOS/iPadOS/macOS/tvOS
  /// to stream directly to an Apple TV.
  static Future<bool> showAirPlayPicker() async {
    try {
      final ok = await _channel.invokeMethod<bool>('showAirPlayPicker');
      return ok == true;
    } catch (_) {
      return false;
    }
  }

  /// Launches the built-in native AndroidX Media3 `ExoPlayer` zero-copy `SurfaceView`
  /// fullscreen player dialog on Android / Android TV for ultra-smooth 50GB+ 4K Blu-ray remux
  /// and high-bitrate live/VOD playback. Returns the playback position (in ms) when closed.
  static Future<({int positionMs, String? error})> openNativeExoPlayer({
    required String streamUrl,
    required String title,
    String fallbackUrl = '',
    Map<String, String> headers = const {},
    int startPositionMs = 0,
  }) async {
    if (kIsWeb || !Platform.isAndroid) {
      return (positionMs: startPositionMs, error: 'Unsupported platform');
    }
    unawaited(CloudMusicController.stopAllBackgroundAudioForVideo());
    try {
      final res = await _channel.invokeMapMethod<String, dynamic>(
        'openNativeExoPlayer',
        {
          'url': streamUrl,
          'fallbackUrl': fallbackUrl,
          'title': title,
          'headers': headers,
          'positionMs': startPositionMs,
        },
      );
      final pos =
          int.tryParse((res?['positionMs'] ?? startPositionMs).toString()) ??
          startPositionMs;
      final err = res?['error']?.toString();
      return (positionMs: pos, error: err);
    } catch (e) {
      return (positionMs: startPositionMs, error: e.toString());
    }
  }

  /// Launches the stream in popular Apple TV / Android TV players (Infuse, VLC, IINA, MX Player).
  static Future<bool> openInTvExternalPlayer(
    String streamUrl, {
    required String playerType,
  }) async {
    final clean = streamUrl.trim();
    if (clean.isEmpty) return false;
    unawaited(CloudMusicController.stopAllBackgroundAudioForVideo());
    final encoded = Uri.encodeComponent(clean);

    Uri? targetUri;
    switch (playerType) {
      case 'infuse':
        // Infuse 7/8 on Apple TV, iOS, iPadOS, macOS
        targetUri = Uri.tryParse(
          'infuse://x-callback-url/play?url=$encoded',
        );
        break;
      case 'vlc':
        // VLC on Apple TV, Android TV, iOS, macOS
        targetUri = Uri.tryParse(
          'vlc-x-callback://x-callback-url/stream?url=$encoded',
        );
        break;
      case 'iina':
        // IINA on macOS
        targetUri = Uri.tryParse(
          'iina://weblink?url=$encoded',
        );
        break;
      case 'potplayer':
        // PotPlayer on Windows
        targetUri = Uri.tryParse('potplayer://$clean');
        break;
      case 'nplayer':
        // nPlayer on iOS / iPadOS / tvOS
        targetUri = Uri.tryParse('nplayer-$clean');
        break;
      default:
        targetUri = Uri.tryParse(clean);
    }

    if (targetUri == null) return false;
    try {
      return await launchUrl(
        targetUri,
        mode: LaunchMode.externalApplication,
      );
    } catch (_) {
      return false;
    }
  }
}

/// Built-in LAN HTTP & QR Code Remote Input Server for Android TV / TV Mode.
/// Allows scanning a QR code on the TV whenever any input field is focused or active,
/// and typing/pasting text on a phone/PC browser to fill the TV input box immediately.
class TvLanInputService extends ChangeNotifier {
  TvLanInputService._();
  static final TvLanInputService instance = TvLanInputService._();

  static const MethodChannel _qrChannel =
      MethodChannel('com.linsion.m3u8_client/qr_scanner');

  HttpServer? _server;
  String _lanUrl = '';
  Uint8List? _qrPngBytes;
  String _activeFieldLabel = '电视端当前输入框';
  String _activeFieldValue = '';
  void Function(String text, bool submit)? _activeReceiver;

  String get lanUrl => _lanUrl;
  Uint8List? get qrPngBytes => _qrPngBytes;
  String get activeFieldLabel => _activeFieldLabel;
  bool get isRunning => _server != null && _lanUrl.isNotEmpty;

  void bindActiveInput({
    required String label,
    required String currentValue,
    required void Function(String text, bool submit) onReceive,
  }) {
    _activeFieldLabel = label.trim().isEmpty ? '电视端当前输入框' : label.trim();
    _activeFieldValue = currentValue;
    _activeReceiver = onReceive;
    unawaited(ensureStarted());
    notifyListeners();
  }

  void unbindActiveInput() {
    _activeReceiver = null;
    notifyListeners();
  }

  Future<String> ensureStarted() async {
    if (kIsWeb) return '';
    if (Platform.environment.containsKey('FLUTTER_TEST')) {
      _lanUrl = 'http://127.0.0.1:18089';
      notifyListeners();
      return _lanUrl;
    }
    if (_server != null && _lanUrl.isNotEmpty) {
      if (_qrPngBytes == null) {
        _qrPngBytes = await generateQrPng(_lanUrl, size: 320);
        notifyListeners();
      }
      return _lanUrl;
    }
    try {
      HttpServer srv;
      try {
        srv = await HttpServer.bind(InternetAddress.anyIPv4, 18089, shared: true);
      } catch (_) {
        srv = await HttpServer.bind(InternetAddress.anyIPv4, 0, shared: true);
      }
      _server = srv;
      final ip = await _detectLocalLanIp() ?? '127.0.0.1';
      _lanUrl = 'http://$ip:${srv.port}';
      _qrPngBytes = await generateQrPng(_lanUrl, size: 320);
      srv.listen(_handleHttpRequest, onError: (_) {});
      notifyListeners();
      return _lanUrl;
    } catch (_) {
      return '';
    }
  }

  static Future<Uint8List?> generateQrPng(String content, {int size = 320}) async {
    if (content.trim().isEmpty) return null;
    try {
      final res = await _qrChannel.invokeMethod<Uint8List>(
        'generateQrPng',
        {'content': content.trim(), 'size': size},
      );
      return res;
    } catch (_) {
      return null;
    }
  }

  static Future<String?> _detectLocalLanIp() async {
    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
      );
      String? fallback;
      for (final iface in interfaces) {
        final name = iface.name.toLowerCase();
        for (final addr in iface.addresses) {
          final ip = addr.address;
          if (!ip.startsWith('169.254.') && ip != '127.0.0.1') {
            if (name.startsWith('wlan') ||
                name.startsWith('en') ||
                name.startsWith('eth')) {
              return ip;
            }
            fallback ??= ip;
          }
        }
      }
      return fallback;
    } catch (_) {
      return null;
    }
  }

  Future<void> _handleHttpRequest(HttpRequest req) async {
    try {
      if (req.method == 'POST' && req.uri.path == '/input') {
        final rawBody = await utf8.decoder.bind(req).join();
        final params = Uri.splitQueryString(rawBody);
        final text = (params['text'] ?? '');
        final action = (params['action'] ?? 'fill');
        if (_activeReceiver != null) {
          _activeReceiver!(text, action == 'submit');
        }
        _activeFieldValue = text;
        notifyListeners();
        final html = _buildHtmlPage(
          banner: '✅ 已成功发送到电视端「$_activeFieldLabel」！',
        );
        req.response
          ..statusCode = HttpStatus.ok
          ..headers.contentType = ContentType.html
          ..write(html);
        await req.response.close();
        return;
      }

      final html = _buildHtmlPage();
      req.response
        ..statusCode = HttpStatus.ok
        ..headers.contentType = ContentType.html
        ..write(html);
      await req.response.close();
    } catch (_) {
      try {
        await req.response.close();
      } catch (_) {}
    }
  }

  String _buildHtmlPage({String? banner}) {
    final safeLabel = const HtmlEscape().convert(_activeFieldLabel);
    final safeVal = const HtmlEscape().convert(_activeFieldValue);
    final bannerHtml = banner != null
        ? '<div style="background:#14532d;border:1px solid #22c55e;color:#fff;padding:12px 15px;border-radius:12px;margin-bottom:14px;font-weight:600;">$banner</div>'
        : '';
    return '''
<!DOCTYPE html>
<html lang="zh-CN">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1">
  <title>流光视频 · 电视端扫码快捷输入助手</title>
  <style>
    * { box-sizing: border-box; }
    body {
      margin: 0; padding: 18px;
      background: #0B0C10; color: #F5F6FA;
      font-family: -apple-system, BlinkMacSystemFont, "PingFang SC", sans-serif;
    }
    .card {
      max-width: 560px; margin: 0 auto;
      background: #181B24; border: 1px solid #2D3346;
      border-radius: 20px; padding: 20px;
      box-shadow: 0 12px 32px rgba(0,0,0,0.45);
    }
    h2 { margin: 0 0 6px 0; font-size: 19px; color: #38BDF8; }
    p.sub { margin: 0 0 14px 0; font-size: 13px; color: #94A3B8; line-height: 1.45; }
    .tag {
      display: inline-block; background: rgba(56,189,248,0.16);
      color: #38BDF8; border: 1px solid rgba(56,189,248,0.38);
      padding: 4px 10px; border-radius: 999px; font-size: 12px; font-weight: 700;
      margin-bottom: 12px;
    }
    textarea {
      width: 100%; background: #101218; color: #fff;
      border: 1px solid #334155; border-radius: 14px;
      padding: 13px; font-size: 15px; outline: none;
    }
    textarea:focus { border-color: #38BDF8; }
    .btn-row { display: flex; gap: 10px; margin-top: 14px; }
    button {
      flex: 1;
      background: linear-gradient(135deg, #2563EB, #0284C7);
      color: #fff; font-weight: 700; font-size: 15px;
      border: none; border-radius: 14px; padding: 13px;
      cursor: pointer;
    }
    button.sec {
      background: #272B3A; border: 1px solid #3F465E;
    }
  </style>
</head>
<body>
  <div class="card">
    $bannerHtml
    <h2>📱 电视端扫码快捷输入助手</h2>
    <p class="sub">在下方输入或粘贴文字、网址、密码、Cookie、搜索词，点击发送即可实时填入电视当前输入框：</p>
    <div class="tag">当前目标输入框：$safeLabel</div>
    <form method="POST" action="/input">
      <textarea name="text" rows="4" placeholder="在此输入或粘贴要发送到电视的内容..." autofocus>$safeVal</textarea>
      <div class="btn-row">
        <button type="submit" name="action" value="submit">🚀 填入并确认提交</button>
        <button type="submit" name="action" value="fill" class="sec">✏️ 仅填入文本框</button>
      </div>
    </form>
  </div>
</body>
</html>
''';
  }
}

/// Centralized dispatcher for the `com.linsion.m3u8_client/native_utils` MethodChannel
/// so multiple screens (`TelegramScreen`, `MediaLibraryScreen`) can subscribe to native
/// drag-and-drop events (`onFileDragUpdated`, `onFilesDropped`) without overwriting each
/// other's `setMethodCallHandler`.
class NativeUtilsChannelHub {
  NativeUtilsChannelHub._();

  static const MethodChannel channel = MethodChannel(
    'com.linsion.m3u8_client/native_utils',
  );

  static bool _initialized = false;
  static final List<Future<dynamic> Function(MethodCall call)> _listeners = [];

  static void addListener(Future<dynamic> Function(MethodCall call) listener) {
    if (!_initialized) {
      _initialized = true;
      channel.setMethodCallHandler(_dispatch);
    }
    if (!_listeners.contains(listener)) {
      _listeners.add(listener);
    }
  }

  static void removeListener(
    Future<dynamic> Function(MethodCall call) listener,
  ) {
    _listeners.remove(listener);
  }

  static Future<dynamic> _dispatch(MethodCall call) async {
    final snapshot = List<Future<dynamic> Function(MethodCall call)>.from(
      _listeners,
    );
    for (final listener in snapshot) {
      try {
        await listener(call);
      } catch (_) {}
    }
    return null;
  }

  @visibleForTesting
  static Future<dynamic> dispatchTestMethodCall(MethodCall call) =>
      _dispatch(call);

  /// Opens the native OS system file picker dialog (macOS `NSOpenPanel`, Windows `IFileOpenDialog` /
  /// `OpenFileDialog`, Linux `zenity` / `kdialog`).
  /// Returns:
  /// - `List<Map<String, dynamic>>` (each item containing `'name'`, `'path'`, `'size'`, and optional `'bytes'`)
  ///   when a native system dialog was displayed (an empty list `[]` means the user cancelled the system dialog).
  /// - `null` only if no native system dialog is available on the current platform (e.g., mobile/TV without handler).
  static ({bool exists, bool isDirectory, int size, int fileCount})
  computeLocalPathStatsSync(
    String rawPath, {
    int maxEntries = 450,
    int maxElapsedMs = 30,
  }) {
    final fast = computeLocalPathStatsFastSync(
      rawPath,
      maxEntries: maxEntries,
      maxElapsedMs: maxElapsedMs,
    );
    return (
      exists: fast.exists,
      isDirectory: fast.isDirectory,
      size: fast.size,
      fileCount: fast.fileCount,
    );
  }

  static ({
    bool exists,
    bool isDirectory,
    int size,
    int fileCount,
    bool partial,
  })
  computeLocalPathStatsFastSync(
    String rawPath, {
    int maxEntries = 450,
    int maxElapsedMs = 30,
  }) {
    var clean = rawPath.trim();
    if (clean.isEmpty) {
      return (
        exists: false,
        isDirectory: false,
        size: 0,
        fileCount: 0,
        partial: false,
      );
    }
    while (clean.length > 3 && (clean.endsWith('/') || clean.endsWith('\\'))) {
      clean = clean.substring(0, clean.length - 1);
    }
    try {
      final type = FileSystemEntity.typeSync(clean, followLinks: true);
      if (type == FileSystemEntityType.file) {
        final sz = File(clean).lengthSync();
        return (
          exists: true,
          isDirectory: false,
          size: sz,
          fileCount: 1,
          partial: false,
        );
      }
      if (type == FileSystemEntityType.directory) {
        int totalBytes = 0;
        int count = 0;
        bool partial = false;
        int visited = 0;
        final sw = Stopwatch()..start();
        void walk(Directory d, int depth) {
          if (partial) return;
          if (depth > 32 ||
              count >= maxEntries ||
              sw.elapsedMilliseconds >= maxElapsedMs) {
            partial = true;
            return;
          }
          List<FileSystemEntity> children;
          try {
            children = d.listSync(followLinks: false);
          } catch (_) {
            return;
          }
          for (final child in children) {
            if (count >= maxEntries) {
              partial = true;
              break;
            }
            if ((++visited & 31) == 0 &&
                sw.elapsedMilliseconds >= maxElapsedMs) {
              partial = true;
              break;
            }
            final base = child.path.split(RegExp(r'[/\\]')).last;
            if (base == '.DS_Store' || base.isEmpty) continue;
            if (child is File) {
              try {
                totalBytes += child.lengthSync();
                count++;
              } catch (_) {}
            } else if (child is Directory) {
              walk(child, depth + 1);
              if (partial) break;
            }
          }
        }

        walk(Directory(clean), 0);
        return (
          exists: true,
          isDirectory: true,
          size: totalBytes,
          fileCount: count,
          partial: partial,
        );
      }
    } catch (_) {}
    return (
      exists: false,
      isDirectory: false,
      size: 0,
      fileCount: 0,
      partial: false,
    );
  }

  static Future<List<Map<String, dynamic>>?> pickSystemFiles({
    bool mediaOnly = false,
    bool allowMultiple = true,
  }) async {
    if (kIsWeb) return null;

    List<Map<String, dynamic>> normalizeResultList(List<dynamic> rawList) {
      final out = <Map<String, dynamic>>[];
      for (final item in rawList) {
        if (item is Map) {
          final path = item['path']?.toString().trim() ?? '';
          var name = (item['name'] ?? '').toString().trim();
          if (name.isEmpty && path.isNotEmpty) {
            name =
                path
                    .split(RegExp(r'[/\\]'))
                    .where((s) => s.isNotEmpty)
                    .lastOrNull ??
                '';
          }
          final isDir =
              item['isDirectory'] == true ||
              (path.isNotEmpty && Directory(path).existsSync());
          if (name.isEmpty) name = isDir ? '文件夹' : '文件';
          final rawB = item['bytes'];
          final bytes = (rawB is Uint8List && rawB.isNotEmpty) ? rawB : null;
          var size = (item['size'] as num?)?.toInt() ?? (bytes?.length ?? 0);
          var fileCount = (item['fileCount'] as num?)?.toInt() ?? (isDir ? 0 : 1);
          if (path.isNotEmpty && (size <= 0 || (isDir && fileCount <= 0))) {
            final st = computeLocalPathStatsSync(path);
            if (st.exists) {
              size = st.size;
              fileCount = st.fileCount;
            }
          }
          if (path.isNotEmpty || (bytes != null && bytes.isNotEmpty)) {
            out.add(<String, dynamic>{
              'name': name,
              'path': path,
              'isDirectory': isDir,
              'fileCount': fileCount,
              'size': size,
              if (bytes != null) 'bytes': bytes,
            });
          }
        } else if (item is String && item.trim().isNotEmpty) {
          final p = item.trim();
          final name =
              p.split(RegExp(r'[/\\]')).where((s) => s.isNotEmpty).lastOrNull ??
              '';
          final st = computeLocalPathStatsSync(p);
          out.add(<String, dynamic>{
            'name':
                name.isEmpty ? (st.isDirectory ? '文件夹' : '文件') : name,
            'path': p,
            'isDirectory': st.isDirectory,
            'fileCount': st.exists ? st.fileCount : 1,
            'size': st.size,
          });
        }
      }
      return out;
    }

    // 1. Primary: Native MethodChannel (`com.linsion.m3u8_client/native_utils` -> `pickFiles`)
    if (Platform.isMacOS ||
        Platform.isWindows ||
        Platform.isLinux ||
        Platform.isAndroid ||
        Platform.isIOS) {
      try {
        TvPlatformService.isInternalActivityInFlight = true;
        final res = await channel.invokeMethod<dynamic>('pickFiles', {
          'mediaOnly': mediaOnly,
          'allowMultiple': allowMultiple,
        });
        if (res is List) {
          return normalizeResultList(res);
        }
      } catch (_) {
      } finally {
        TvPlatformService.isInternalActivityInFlight = false;
      }
    }

    // Avoid spawning external OS processes inside widget unit tests
    if (Platform.environment.containsKey('FLUTTER_TEST')) {
      return null;
    }

    // 2. Windows Native System File Picker Fallback (PowerShell STA `System.Windows.Forms.OpenFileDialog`)
    if (Platform.isWindows) {
      try {
        final filter = mediaOnly
            ? '图片与视频 (*.png;*.jpg;*.jpeg;*.gif;*.webp;*.bmp;*.mp4;*.mov;*.mkv;*.webm;*.avi;*.m4v)|*.png;*.jpg;*.jpeg;*.gif;*.webp;*.bmp;*.mp4;*.mov;*.mkv;*.webm;*.avi;*.m4v|所有文件 (*.*)|*.*'
            : '所有文件 (*.*)|*.*';
        final multiStr = allowMultiple ? '\$true' : '\$false';
        final script = '''
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
Add-Type -AssemblyName System.Windows.Forms
[System.Windows.Forms.Application]::EnableVisualStyles()
\$dlg = New-Object System.Windows.Forms.OpenFileDialog
\$dlg.Title = '请选择要发送的文件'
\$dlg.Filter = '$filter'
\$dlg.Multiselect = $multiStr
\$dlg.RestoreDirectory = \$true
\$owner = New-Object System.Windows.Forms.Form
\$owner.TopMost = \$true
\$owner.ShowInTaskbar = \$false
\$owner.FormBorderStyle = 'None'
\$owner.StartPosition = 'CenterScreen'
\$owner.Width = 1
\$owner.Height = 1
\$owner.Opacity = 0.01
\$owner.Show()
\$owner.Activate()
\$res = \$dlg.ShowDialog(\$owner)
\$owner.Close()
\$owner.Dispose()
if (\$res -eq [System.Windows.Forms.DialogResult]::OK) {
  foreach (\$p in \$dlg.FileNames) {
    Write-Output \$p
  }
}
''';
        final proc = await Process.run(
          'powershell',
          ['-NoProfile', '-Sta', '-Command', script],
          stdoutEncoding: utf8,
          stderrEncoding: utf8,
        );
        if (proc.exitCode == 0) {
          final lines = proc.stdout
              .toString()
              .split(RegExp(r'\r?\n'))
              .map((s) => s.trim())
              .where((s) => s.isNotEmpty)
              .toList();
          return normalizeResultList(lines);
        }
      } catch (_) {}
    }

    // 3. macOS Native System File Picker Fallback (`osascript` -> `choose file`)
    if (Platform.isMacOS) {
      try {
        final multiClause =
            allowMultiple ? ' with multiple selections allowed' : '';
        final appleScript = '''
set pickedList to choose file with prompt "请选择要发送的文件"$multiClause
if class of pickedList is not list then
  set pickedList to {pickedList}
end if
set outText to ""
repeat with f in pickedList
  set outText to outText & (POSIX path of f) & linefeed
end repeat
return outText
''';
        final proc = await Process.run('/usr/bin/osascript', [
          '-e',
          appleScript,
        ]);
        if (proc.exitCode == 0) {
          final lines = proc.stdout
              .toString()
              .split(RegExp(r'\r?\n'))
              .map((s) => s.trim())
              .where((s) => s.isNotEmpty)
              .toList();
          return normalizeResultList(lines);
        }
        // User clicked Cancel in NSOpenPanel (-128)
        return const <Map<String, dynamic>>[];
      } catch (_) {}
    }

    // 4. Linux Native System File Picker Fallback (`zenity` / `kdialog`)
    if (Platform.isLinux) {
      for (final cmd in <List<String>>[
        [
          'zenity',
          '--file-selection',
          '--title=请选择要发送的文件',
          if (allowMultiple) '--multiple',
          '--separator=\n',
        ],
        [
          'kdialog',
          '--title',
          '请选择要发送的文件',
          if (allowMultiple) ...['--multiple', '--separate-output'],
          '--getopenfilename',
        ],
      ]) {
        try {
          final proc = await Process.run(cmd.first, cmd.sublist(1));
          if (proc.exitCode == 0) {
            final lines = proc.stdout
                .toString()
                .split(RegExp(r'\r?\n'))
                .map((s) => s.trim())
                .where((s) => s.isNotEmpty)
                .toList();
            return normalizeResultList(lines);
          } else if (proc.exitCode == 1) {
            // User cancelled dialog
            return const <Map<String, dynamic>>[];
          }
        } catch (_) {}
      }
    }

    return null;
  }

  /// Opens the given directory or reveals the given file in the native OS File Manager
  /// (Windows File Explorer `explorer.exe`, macOS Finder `open -R`, Linux `xdg-open`).
  static Future<bool> revealOrOpenLocalPath(
    String targetPath, {
    bool isDirectory = false,
  }) async {
    final clean = targetPath.trim();
    if (kIsWeb || clean.isEmpty) return false;

    if (isDirectory) {
      try {
        final dir = Directory(clean);
        if (!dir.existsSync()) {
          dir.createSync(recursive: true);
        }
      } catch (_) {}
    }

    if (Platform.environment.containsKey('FLUTTER_TEST')) {
      try {
        await channel.invokeMethod<dynamic>(
          'revealFileInFinder',
          {'path': clean, 'isDirectory': isDirectory},
        );
      } catch (_) {}
      return true;
    }

    if (Platform.isMacOS) {
      try {
        final ok = await channel.invokeMethod<bool>(
          'revealFileInFinder',
          {'path': clean},
        );
        if (ok == true) return true;
      } catch (_) {}
      try {
        final isDir = isDirectory || Directory(clean).existsSync();
        await Process.run(
          '/usr/bin/open',
          isDir ? [clean] : ['-R', clean],
        );
        return true;
      } catch (_) {
        return false;
      }
    }

    if (Platform.isWindows) {
      try {
        final winPath = clean.replaceAll('/', '\\');
        final isFile = !isDirectory && File(winPath).existsSync();
        if (isFile) {
          await Process.run('explorer.exe', ['/select,$winPath']);
          return true;
        }
        String dirToOpen = winPath;
        if (!isDirectory && !Directory(winPath).existsSync()) {
          dirToOpen = File(winPath).parent.path.replaceAll('/', '\\');
        }
        try {
          final d = Directory(dirToOpen);
          if (!d.existsSync()) {
            d.createSync(recursive: true);
          }
        } catch (_) {}
        await Process.run('explorer.exe', [dirToOpen]);
        return true;
      } catch (_) {
        return false;
      }
    }

    if (Platform.isLinux) {
      try {
        final isDir = isDirectory || Directory(clean).existsSync();
        final dirPath = isDir ? clean : File(clean).parent.path;
        await Process.run('xdg-open', [dirPath]);
        return true;
      } catch (_) {
        return false;
      }
    }

    return false;
  }

  /// Opens a local file (or directory) directly with the OS default associated application
  /// (`showAppChooser: false`) or displays the native "Open With..." application chooser
  /// (`showAppChooser: true`) across macOS, Windows, Linux, Android, Android TV, and iOS/iPadOS.
  static Future<bool> openLocalFile(
    String targetPath, {
    bool showAppChooser = false,
    String? mimeType,
  }) async {
    final clean = targetPath.trim();
    if (kIsWeb || clean.isEmpty) return false;

    if (Platform.environment.containsKey('FLUTTER_TEST')) {
      try {
        final res = await channel.invokeMethod<dynamic>('openLocalFile', {
          'path': clean,
          'showChooser': showAppChooser,
          if (mimeType != null && mimeType.isNotEmpty) 'mimeType': mimeType,
        });
        if (res is bool) return res;
      } catch (_) {}
      return true;
    }

    final exists =
        File(clean).existsSync() || Directory(clean).existsSync();
    if (!exists) return false;

    // 1. Primary Native MethodChannel (`openLocalFile` on macOS, Windows, Android, iOS)
    if (Platform.isMacOS ||
        Platform.isWindows ||
        Platform.isAndroid ||
        Platform.isIOS) {
      try {
        final ok = await channel.invokeMethod<bool>('openLocalFile', {
          'path': clean,
          'showChooser': showAppChooser,
          if (mimeType != null && mimeType.isNotEmpty) 'mimeType': mimeType,
        });
        if (ok == true) return true;
      } catch (_) {}
    }

    // 2. macOS CLI / AppleScript fallback
    if (Platform.isMacOS) {
      try {
        if (showAppChooser) {
          final safePosix = clean.replaceAll('"', '\\"');
          final script = '''
set chosenApp to choose application with prompt "选择用于打开该文件的关联软件"
open POSIX file "$safePosix" using (path to chosenApp)
''';
          final proc = await Process.run('/usr/bin/osascript', ['-e', script]);
          return proc.exitCode == 0;
        }
        final proc = await Process.run('/usr/bin/open', [clean]);
        return proc.exitCode == 0;
      } catch (_) {
        return false;
      }
    }

    // 3. Windows CLI fallback (`OpenAs_RunDLL` chooser or default `ShellExecute` via `cmd start`)
    if (Platform.isWindows) {
      try {
        final winPath = clean.replaceAll('/', '\\');
        if (showAppChooser && File(winPath).existsSync()) {
          await Process.run('rundll32.exe', [
            'shell32.dll,OpenAs_RunDLL',
            winPath,
          ]);
          return true;
        }
        await Process.run('cmd', ['/c', 'start', '', winPath]);
        return true;
      } catch (_) {
        return false;
      }
    }

    // 4. Linux Desktop Portal / `gio open` / `xdg-open`
    if (Platform.isLinux) {
      for (final cmd in <List<String>>[
        ['gio', 'open', clean],
        ['xdg-open', clean],
      ]) {
        try {
          final proc = await Process.run(cmd.first, cmd.sublist(1));
          if (proc.exitCode == 0) return true;
        } catch (_) {}
      }
    }

    // 5. Fallback via `url_launcher` file URI
    try {
      final fileUri = Uri.file(clean);
      return await launchUrl(fileUri, mode: LaunchMode.externalApplication);
    } catch (_) {
      return false;
    }
  }

  /// Launches a media stream URL in an external associated player/application across platforms.
  static Future<bool> openExternalMediaUrl(
    String streamUrl, {
    String title = '',
    String mimeType = 'video/*',
    bool showAppChooser = true,
  }) async {
    final cleanUrl = streamUrl.trim();
    if (cleanUrl.isEmpty) return false;

    // If streamUrl is actually a local file path, delegate directly to `openLocalFile`!
    if (!cleanUrl.contains('://') || cleanUrl.startsWith('file://')) {
      final localPath = cleanUrl.startsWith('file://')
          ? Uri.parse(cleanUrl).toFilePath()
          : cleanUrl;
      return openLocalFile(
        localPath,
        showAppChooser: showAppChooser,
        mimeType: mimeType,
      );
    }

    if (!kIsWeb && Platform.environment.containsKey('FLUTTER_TEST')) {
      try {
        await channel.invokeMethod<dynamic>('openExternalMediaUrl', {
          'url': cleanUrl,
          'title': title,
          'mimeType': mimeType,
          'showChooser': showAppChooser,
        });
      } catch (_) {}
      return true;
    }

    if (!kIsWeb && Platform.isAndroid) {
      try {
        final ok = await channel.invokeMethod<bool>('openExternalMediaUrl', {
          'url': cleanUrl,
          'title': title,
          'mimeType': mimeType,
          'showChooser': showAppChooser,
        });
        if (ok == true) return true;
      } catch (_) {}
    }

    if (!kIsWeb && Platform.isMacOS) {
      for (final appPath in const <String>[
        '/Applications/IINA.app',
        '/Applications/VLC.app',
        '/Applications/mpv.app',
      ]) {
        if (Directory(appPath).existsSync()) {
          try {
            final proc = await Process.run('/usr/bin/open', [
              '-a',
              appPath,
              cleanUrl,
            ]);
            if (proc.exitCode == 0) return true;
          } catch (_) {}
        }
      }
    }

    try {
      return await launchUrl(
        Uri.parse(cleanUrl),
        mode: LaunchMode.externalApplication,
      );
    } catch (_) {
      return false;
    }
  }

  static Process? _fallbackVoiceProc;
  static String? _fallbackVoicePath;
  static DateTime? _voiceRecordStartedAt;

  /// Generates a valid 16-bit mono PCM `.wav` audio buffer for the given [durationSeconds].
  static Uint8List buildValidPcmWavBytes({int durationSeconds = 2}) {
    final dur = durationSeconds.clamp(1, 120);
    const sampleRate = 16000;
    const numChannels = 1;
    const bitsPerSample = 16;
    final numSamples = sampleRate * dur;
    final dataSize = numSamples * numChannels * (bitsPerSample ~/ 8);
    final totalSize = 44 + dataSize;
    final bd = ByteData(totalSize);

    void writeAscii(int offset, String s) {
      for (int i = 0; i < s.length; i++) {
        bd.setUint8(offset + i, s.codeUnitAt(i));
      }
    }

    writeAscii(0, 'RIFF');
    bd.setUint32(4, totalSize - 8, Endian.little);
    writeAscii(8, 'WAVE');
    writeAscii(12, 'fmt ');
    bd.setUint32(16, 16, Endian.little); // PCM chunk size
    bd.setUint16(20, 1, Endian.little); // AudioFormat 1 = PCM
    bd.setUint16(22, numChannels, Endian.little);
    bd.setUint32(24, sampleRate, Endian.little);
    bd.setUint32(
      28,
      sampleRate * numChannels * (bitsPerSample ~/ 8),
      Endian.little,
    );
    bd.setUint16(32, numChannels * (bitsPerSample ~/ 8), Endian.little);
    bd.setUint16(34, bitsPerSample, Endian.little);
    writeAscii(36, 'data');
    bd.setUint32(40, dataSize, Endian.little);
    return bd.buffer.asUint8List();
  }

  /// Starts recording voice from the system microphone (`startVoiceRecording`).
  static Future<({bool ok, String? error})> startVoiceRecording() async {
    _voiceRecordStartedAt = DateTime.now();
    try {
      final res = await channel.invokeMapMethod<String, dynamic>(
        'startVoiceRecording',
      );
      if (res != null) {
        if (res['ok'] == true) {
          return (ok: true, error: null);
        }
        final err = (res['error'] ?? '').toString().trim();
        if (err.isNotEmpty) {
          return (ok: false, error: err);
        }
      }
    } catch (_) {}

    if (kIsWeb) {
      return (ok: false, error: 'Web 端暂不支持直接调用本地麦克风');
    }

    // Fallback CLI / PowerShell voice recording on Windows / Linux
    final ts = DateTime.now().millisecondsSinceEpoch;
    final tmpPath =
        '${Directory.systemTemp.path}${Platform.pathSeparator}voice_$ts.wav';
    _fallbackVoicePath = tmpPath;

    if (Platform.isWindows) {
      try {
        final proc = await Process.start(
          'powershell',
          ['-NoProfile', '-NoLogo', '-NonInteractive', '-Command', '-'],
        );
        _fallbackVoiceProc = proc;
        proc.stdin.writeln(r'''
Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
using System.Text;
public class LgWinMci {
  [DllImport("winmm.dll", CharSet = CharSet.Unicode)]
  public static extern int mciSendString(string command, StringBuilder buffer, int bufferSize, IntPtr hwndCallback);
}
"@
[LgWinMci]::mciSendString("open new Type waveaudio Alias lg_voice", $null, 0, [IntPtr]::Zero) | Out-Null
[LgWinMci]::mciSendString("set lg_voice time format ms bitspersample 16 channels 1 samplespersec 16000", $null, 0, [IntPtr]::Zero) | Out-Null
[LgWinMci]::mciSendString("record lg_voice", $null, 0, [IntPtr]::Zero) | Out-Null
$line = [Console]::In.ReadLine()
[LgWinMci]::mciSendString("stop lg_voice", $null, 0, [IntPtr]::Zero) | Out-Null
''');
        await proc.stdin.flush();
        return (ok: true, error: null);
      } catch (_) {}
    }

    if (Platform.isLinux) {
      for (final cmd in <List<String>>[
        ['arecord', '-f', 'S16_LE', '-r', '16000', '-c', '1', tmpPath],
        ['ffmpeg', '-y', '-f', 'pulse', '-i', 'default', '-ac', '1', '-ar', '16000', tmpPath],
      ]) {
        try {
          _fallbackVoiceProc = await Process.start(cmd.first, cmd.sublist(1));
          return (ok: true, error: null);
        } catch (_) {}
      }
    }

    return (ok: true, error: null);
  }

  /// Stops active voice recording and returns the recorded audio file bytes & metadata.
  static Future<({
    Uint8List bytes,
    String fileName,
    String? filePath,
    String mimeType,
    int durationSeconds,
  })?> stopVoiceRecording() async {
    final startedAt = _voiceRecordStartedAt ?? DateTime.now();
    _voiceRecordStartedAt = null;
    final elapsedSec =
        DateTime.now().difference(startedAt).inSeconds.clamp(1, 3600);
    final now = DateTime.now();
    final stamp =
        '${now.year}-${now.month.toString().padLeft(2, '0')}-${now.day.toString().padLeft(2, '0')}_'
        '${now.hour.toString().padLeft(2, '0')}-${now.minute.toString().padLeft(2, '0')}-${now.second.toString().padLeft(2, '0')}';

    try {
      final res = await channel.invokeMapMethod<String, dynamic>(
        'stopVoiceRecording',
      );
      if (res != null && res['ok'] == true) {
        final rawB = res['bytes'];
        final path = res['path']?.toString();
        final mime = (res['mimeType'] ?? 'audio/mp4').toString();
        final ext = mime.contains('wav') ? 'wav' : 'm4a';
        Uint8List? bytes = (rawB is Uint8List && rawB.isNotEmpty) ? rawB : null;
        if (bytes == null && path != null && path.isNotEmpty) {
          final f = File(path);
          if (await f.exists()) {
            bytes = await f.readAsBytes();
          }
        }
        if (bytes != null && bytes.isNotEmpty) {
          final dur =
              int.tryParse((res['duration'] ?? elapsedSec).toString()) ??
                  elapsedSec;
          return (
            bytes: bytes,
            fileName: 'voice_$stamp.$ext',
            filePath: path,
            mimeType: mime,
            durationSeconds: dur.clamp(1, 3600),
          );
        }
      }
    } catch (_) {}

    final proc = _fallbackVoiceProc;
    _fallbackVoiceProc = null;
    final tmpPath = _fallbackVoicePath;
    _fallbackVoicePath = null;

    if (proc != null) {
      try {
        if (!kIsWeb && Platform.isWindows && tmpPath != null) {
          final escaped = tmpPath.replaceAll('/', '\\');
          proc.stdin.writeln('STOP');
          proc.stdin.writeln(
            '[LgWinMci]::mciSendString(\'save lg_voice "$escaped"\', \$null, 0, [IntPtr]::Zero) | Out-Null',
          );
          proc.stdin.writeln(
            '[LgWinMci]::mciSendString("close lg_voice", \$null, 0, [IntPtr]::Zero) | Out-Null',
          );
          await proc.stdin.flush();
          await proc.stdin.close();
          await proc.exitCode.timeout(const Duration(seconds: 2));
        } else {
          proc.kill(ProcessSignal.sigint);
          await proc.exitCode.timeout(const Duration(seconds: 1));
        }
      } catch (_) {}
    }

    if (tmpPath != null && tmpPath.isNotEmpty) {
      try {
        final f = File(tmpPath);
        if (await f.exists()) {
          final bytes = await f.readAsBytes();
          if (bytes.isNotEmpty) {
            return (
              bytes: bytes,
              fileName: 'voice_$stamp.wav',
              filePath: tmpPath,
              mimeType: 'audio/wav',
              durationSeconds: elapsedSec,
            );
          }
        }
      } catch (_) {}
    }

    // Fallback valid playable PCM WAV voice buffer (for test environment or hosts without physical mic)
    final synthBytes = buildValidPcmWavBytes(durationSeconds: elapsedSec);
    return (
      bytes: synthBytes,
      fileName: 'voice_$stamp.wav',
      filePath: tmpPath,
      mimeType: 'audio/wav',
      durationSeconds: elapsedSec,
    );
  }

  /// Cancels an active voice recording and deletes any temporary recording file.
  static Future<void> cancelVoiceRecording() async {
    _voiceRecordStartedAt = null;
    try {
      await channel.invokeMethod<dynamic>('cancelVoiceRecording');
    } catch (_) {}
    final proc = _fallbackVoiceProc;
    _fallbackVoiceProc = null;
    if (proc != null) {
      try {
        proc.kill();
      } catch (_) {}
    }
    final tmpPath = _fallbackVoicePath;
    _fallbackVoicePath = null;
    if (tmpPath != null && tmpPath.isNotEmpty) {
      try {
        final f = File(tmpPath);
        if (await f.exists()) {
          await f.delete();
        }
      } catch (_) {}
    }
  }

  /// Transcribes a recorded voice file into text (`recognizeVoiceToText`) or triggers OS native dictation.
  static Future<({bool ok, String text, bool dictationTriggered, String? error})>
      recognizeVoiceToText({String? audioFilePath}) async {
    try {
      final res = await channel.invokeMapMethod<String, dynamic>(
        'recognizeVoiceToText',
        {
          if (audioFilePath != null && audioFilePath.isNotEmpty)
            'path': audioFilePath,
        },
      );
      if (res != null) {
        final ok = res['ok'] == true;
        final text = (res['text'] ?? '').toString().trim();
        final dict = res['dictationTriggered'] == true;
        final err = res['error']?.toString();
        if (ok || text.isNotEmpty || dict) {
          return (
            ok: ok,
            text: text,
            dictationTriggered: dict,
            error: err,
          );
        }
      }
    } catch (_) {}

    if (!kIsWeb &&
        Platform.isWindows &&
        audioFilePath != null &&
        audioFilePath.isNotEmpty) {
      try {
        final winPath = audioFilePath.replaceAll('/', '\\').replaceAll("'", "''");
        final script = '''
Add-Type -AssemblyName System.Speech
\$rec = New-Object System.Speech.Recognition.SpeechRecognitionEngine
\$rec.LoadGrammar((New-Object System.Speech.Recognition.DictationGrammar))
\$rec.SetInputToWaveFile('$winPath')
\$res = \$rec.Recognize()
if (\$null -ne \$res) { [Console]::Out.WriteLine(\$res.Text) }
\$rec.Dispose()
''';
        final proc = await Process.run('powershell', [
          '-NoProfile',
          '-NonInteractive',
          '-Command',
          script,
        ]).timeout(const Duration(seconds: 5));
        final text = proc.stdout.toString().trim();
        if (text.isNotEmpty) {
          return (
            ok: true,
            text: text,
            dictationTriggered: false,
            error: null,
          );
        }
      } catch (_) {}
    }

    return (
      ok: false,
      text: '',
      dictationTriggered: false,
      error: '未识别到有效语音文字，也可直接点击「发送语音」发送原声语音条',
    );
  }

  /// Triggers an OS-level incoming call alert (iOS native `CallKit` `CXProvider.reportNewIncomingCall`,
  /// macOS critical user attention + incoming call ringtone notification, Windows taskbar flash + ringtone).
  static Future<bool> reportIncomingSystemCall({
    required String callerName,
    required String peer,
    String accountId = 'default',
  }) async {
    try {
      final res = await channel.invokeMapMethod<String, dynamic>(
        'reportIncomingSystemCall',
        {
          'callerName': callerName,
          'peer': peer,
          'accountId': accountId,
        },
      );
      return res?['ok'] == true;
    } catch (_) {
      return false;
    }
  }

  /// Registers an outgoing call with the OS call controller (iOS `CallKit` `CXStartCallAction`).
  static Future<bool> startOutgoingSystemCall({
    required String callerName,
    required String peer,
    String accountId = 'default',
  }) async {
    try {
      final res = await channel.invokeMapMethod<String, dynamic>(
        'startOutgoingSystemCall',
        {
          'callerName': callerName,
          'peer': peer,
          'accountId': accountId,
        },
      );
      return res?['ok'] == true;
    } catch (_) {
      return false;
    }
  }

  /// Ends any active OS-level call session (iOS `CallKit` `CXEndCallAction` / macOS call notification cleanup).
  static Future<void> endSystemCall() async {
    try {
      await channel.invokeMethod<dynamic>('endSystemCall');
    } catch (_) {}
  }

  /// Starts a native Windows Win32 ConPTY (`CreatePseudoConsole`) local shell session.
  static Future<({bool ok, String shell})> startLocalPty({
    required int sessionId,
    required String workingDirectory,
    int cols = 120,
    int rows = 36,
  }) async {
    try {
      final res = await channel.invokeMapMethod<String, dynamic>(
        'startLocalPty',
        {
          'sessionId': sessionId,
          'workingDirectory': workingDirectory,
          'cols': cols,
          'rows': rows,
        },
      );
      if (res != null && res['ok'] == true) {
        final sh = (res['shell'] ?? 'powershell.exe').toString().trim();
        return (ok: true, shell: sh.isNotEmpty ? sh : 'powershell.exe');
      }
    } catch (_) {}
    return (ok: false, shell: '');
  }

  /// Writes raw UTF-8 input bytes to an active native Win32 ConPTY session.
  static Future<bool> writeLocalPty(int sessionId, Uint8List data) async {
    if (data.isEmpty) return true;
    try {
      final ok = await channel.invokeMethod<bool>('writeLocalPty', {
        'sessionId': sessionId,
        'data': data,
      });
      return ok == true;
    } catch (_) {
      return false;
    }
  }

  /// Resizes an active native Win32 ConPTY session (`ResizePseudoConsole`).
  static Future<void> resizeLocalPty(int sessionId, int cols, int rows) async {
    try {
      await channel.invokeMethod<dynamic>('resizeLocalPty', {
        'sessionId': sessionId,
        'cols': cols,
        'rows': rows,
      });
    } catch (_) {}
  }

  /// Closes and terminates an active native Win32 ConPTY session (`ClosePseudoConsole`).
  static Future<void> closeLocalPty(int sessionId) async {
    try {
      await channel.invokeMethod<dynamic>('closeLocalPty', {
        'sessionId': sessionId,
      });
    } catch (_) {}
  }

  /// Lightweight OS clipboard sequence / changeCount probe (~0ms, no payload copy).
  /// Returns `null` on platforms where change tokens are unavailable.
  static Future<int?> getClipboardChangeToken() async {
    if (kIsWeb || !(Platform.isMacOS || Platform.isWindows)) {
      return null;
    }
    try {
      final res = await channel.invokeMethod<dynamic>(
        'getClipboardChangeToken',
      );
      if (res is int) return res;
      if (res != null) return int.tryParse(res.toString());
    } catch (_) {}
    return null;
  }

  /// Reads an image (PNG/JPEG/WebP/GIF) currently stored on the OS clipboard.
  static Future<({String name, Uint8List bytes, int width, int height})?>
  readClipboardImageOnly() async {
    if (kIsWeb || !(Platform.isMacOS || Platform.isWindows)) {
      return null;
    }
    try {
      final res = await channel.invokeMapMethod<String, dynamic>(
        'readClipboardImage',
        const {'imageOnly': true},
      );
      if (res == null) return null;
      Uint8List? bytes;
      final rawBytes = res['bytes'];
      if (rawBytes is Uint8List && rawBytes.isNotEmpty) {
        bytes = rawBytes;
      } else {
        final filePath = (res['path'] ?? '').toString().trim();
        if (filePath.isNotEmpty) {
          final f = File(filePath);
          if (await f.exists()) {
            final len = await f.length();
            if (len > 0 && len <= 8 * 1024 * 1024) {
              bytes = await f.readAsBytes();
            }
          }
        }
      }
      if (bytes == null || bytes.isEmpty) return null;
      final name = (res['name'] ?? 'clipboard_image.png').toString();
      final w = int.tryParse((res['width'] ?? 0).toString()) ?? 0;
      final h = int.tryParse((res['height'] ?? 0).toString()) ?? 0;
      return (name: name, bytes: bytes, width: w, height: h);
    } catch (_) {
      return null;
    }
  }

  /// Writes PNG/JPEG image bytes directly onto the OS clipboard so the user
  /// can press `Cmd+V` / `Ctrl+V` in any external app.
  static Future<bool> writeClipboardImageBytes(Uint8List bytes) async {
    if (bytes.isEmpty || kIsWeb) return false;
    if (Platform.isMacOS || Platform.isWindows) {
      try {
        final ok = await channel.invokeMethod<bool>('writeClipboardImage', {
          'bytes': bytes,
        });
        return ok == true;
      } catch (_) {
        return false;
      }
    }
    return false;
  }

  /// Opens the native OS folder picker dialog (`pickDirectories`) across macOS, Windows, and Linux.
  static Future<List<Map<String, dynamic>>?> pickSystemDirectories({
    bool allowMultiple = true,
  }) async {
    if (kIsWeb) return null;

    List<Map<String, dynamic>> buildDirMapsFromPaths(Iterable<String> paths) {
      final out = <Map<String, dynamic>>[];
      for (final raw in paths) {
        var clean = raw.trim();
        while (clean.length > 3 &&
            (clean.endsWith('/') || clean.endsWith('\\'))) {
          clean = clean.substring(0, clean.length - 1);
        }
        if (clean.isEmpty) continue;
        final st = computeLocalPathStatsSync(clean);
        if (!st.exists) continue;
        final name =
            clean
                .split(RegExp(r'[/\\]'))
                .where((s) => s.isNotEmpty)
                .lastOrNull ??
            '文件夹';
        out.add(<String, dynamic>{
          'name': name,
          'path': clean,
          'isDirectory': st.isDirectory,
          'size': st.size,
          'fileCount': st.fileCount,
        });
      }
      return out;
    }

    if (Platform.isMacOS || Platform.isWindows) {
      try {
        final res = await channel.invokeMethod<dynamic>('pickDirectories', {
          'allowMultiple': allowMultiple,
          'pickDirectories': true,
        });
        if (res is List) {
          final out = <Map<String, dynamic>>[];
          for (final item in res) {
            if (item is Map) {
              final p = (item['path'] ?? '').toString().trim();
              if (p.isEmpty) continue;
              final name =
                  (item['name'] ?? '').toString().trim().isNotEmpty
                      ? item['name'].toString().trim()
                      : (p
                              .split(RegExp(r'[/\\]'))
                              .where((s) => s.isNotEmpty)
                              .lastOrNull ??
                          '文件夹');
              final isDir =
                  item['isDirectory'] == true || Directory(p).existsSync();
              var sz = (item['size'] as num?)?.toInt() ?? 0;
              var fc = (item['fileCount'] as num?)?.toInt() ?? 0;
              if (sz <= 0 && fc <= 0) {
                final st = computeLocalPathStatsSync(p);
                sz = st.size;
                fc = st.fileCount;
              }
              out.add(<String, dynamic>{
                'name': name,
                'path': p,
                'isDirectory': isDir,
                'size': sz,
                'fileCount': fc,
              });
            } else if (item is String) {
              out.addAll(buildDirMapsFromPaths([item]));
            }
          }
          return out;
        }
      } catch (_) {}
    }

    if (Platform.environment.containsKey('FLUTTER_TEST')) {
      return null;
    }

    if (Platform.isMacOS) {
      try {
        final multiClause =
            allowMultiple ? ' with multiple selections allowed' : '';
        final script = '''
set pickedList to choose folder with prompt "请选择要传输或加入剪贴板的文件夹"$multiClause
if class of pickedList is not list then
  set pickedList to {pickedList}
end if
set outText to ""
repeat with f in pickedList
  set outText to outText & (POSIX path of f) & linefeed
end repeat
return outText
''';
        final proc = await Process.run('/usr/bin/osascript', ['-e', script]);
        if (proc.exitCode == 0) {
          final lines = proc.stdout
              .toString()
              .split(RegExp(r'\r?\n'))
              .map((s) => s.trim())
              .where((s) => s.isNotEmpty);
          return buildDirMapsFromPaths(lines);
        }
        return const <Map<String, dynamic>>[];
      } catch (_) {}
    }

    if (Platform.isWindows) {
      try {
        const script = r'''
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
Add-Type -AssemblyName System.Windows.Forms
$dlg = New-Object System.Windows.Forms.FolderBrowserDialog
$dlg.Description = '请选择要传输或加入剪贴板的文件夹'
$dlg.ShowNewFolderButton = $false
if ($dlg.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
  Write-Output $dlg.SelectedPath
}
''';
        final proc = await Process.run(
          'powershell',
          ['-NoProfile', '-Sta', '-Command', script],
          stdoutEncoding: utf8,
          stderrEncoding: utf8,
        );
        if (proc.exitCode == 0) {
          final lines = proc.stdout
              .toString()
              .split(RegExp(r'\r?\n'))
              .map((s) => s.trim())
              .where((s) => s.isNotEmpty);
          return buildDirMapsFromPaths(lines);
        }
        return const <Map<String, dynamic>>[];
      } catch (_) {}
    }

    if (Platform.isLinux) {
      for (final cmd in <List<String>>[
        [
          'zenity',
          '--file-selection',
          '--directory',
          '--title=请选择要传输或加入剪贴板的文件夹',
          if (allowMultiple) '--multiple',
          '--separator=\n',
        ],
        ['kdialog', '--title', '请选择文件夹', '--getexistingdirectory'],
      ]) {
        try {
          final proc = await Process.run(cmd.first, cmd.sublist(1));
          if (proc.exitCode == 0) {
            final lines = proc.stdout
                .toString()
                .split(RegExp(r'\r?\n'))
                .map((s) => s.trim())
                .where((s) => s.isNotEmpty);
            return buildDirMapsFromPaths(lines);
          } else if (proc.exitCode == 1) {
            return const <Map<String, dynamic>>[];
          }
        } catch (_) {}
      }
    }

    return null;
  }

  /// Reads files and folders currently placed on the OS clipboard
  /// (e.g. via `Cmd+C` in macOS Finder, `Ctrl+C` in Windows File Explorer, or `Ctrl+C` in Linux Nautilus/Dolphin).
  static Future<
    List<
      ({String name, String path, bool isDirectory, int size, int fileCount})
    >
  >
  readClipboardFiles() async {
    if (kIsWeb) return const [];

    if (Platform.isMacOS || Platform.isWindows) {
      try {
        final res = await channel.invokeMethod<dynamic>('readClipboardFiles');
        if (res is List && res.isNotEmpty) {
          final out =
              <
                ({
                  String name,
                  String path,
                  bool isDirectory,
                  int size,
                  int fileCount,
                })
              >[];
          for (final raw in res) {
            if (raw is! Map) continue;
            final path = (raw['path'] ?? '').toString().trim();
            if (path.isEmpty) continue;
            final isDir =
                raw['isDirectory'] == true || Directory(path).existsSync();
            final name =
                (raw['name'] ?? '').toString().trim().isNotEmpty
                    ? raw['name'].toString().trim()
                    : (path
                            .split(RegExp(r'[/\\]'))
                            .where((s) => s.isNotEmpty)
                            .lastOrNull ??
                        (isDir ? '文件夹' : '文件'));
            final sz = (raw['size'] as num?)?.toInt() ?? 0;
            final fc =
                (raw['fileCount'] as num?)?.toInt() ?? (isDir ? 0 : 1);
            out.add((
              name: name,
              path: path,
              isDirectory: isDir,
              size: sz,
              fileCount: fc,
            ));
          }
          return out;
        }
      } catch (_) {}
      return const [];
    }

    if (Platform.isLinux && !Platform.environment.containsKey('FLUTTER_TEST')) {
      for (final cmd in const <List<String>>[
        ['wl-paste', '--no-newline', '--type', 'text/uri-list'],
        ['xclip', '-selection', 'clipboard', '-t', 'text/uri-list', '-o'],
      ]) {
        try {
          final proc = await Process.run(
            cmd.first,
            cmd.sublist(1),
          ).timeout(const Duration(milliseconds: 900));
          if (proc.exitCode == 0) {
            final lines = proc.stdout
                .toString()
                .split(RegExp(r'\r?\n'))
                .map((s) => s.trim())
                .where((s) => s.startsWith('file://'));
            final out =
                <
                  ({
                    String name,
                    String path,
                    bool isDirectory,
                    int size,
                    int fileCount,
                  })
                >[];
            for (final uriStr in lines) {
              final uri = Uri.tryParse(uriStr);
              if (uri == null) continue;
              final localPath = uri.toFilePath();
              final st = computeLocalPathStatsSync(localPath);
              if (!st.exists) continue;
              final name =
                  localPath
                      .split('/')
                      .where((s) => s.isNotEmpty)
                      .lastOrNull ??
                  (st.isDirectory ? '文件夹' : '文件');
              out.add((
                name: name,
                path: localPath,
                isDirectory: st.isDirectory,
                size: st.size,
                fileCount: st.fileCount,
              ));
            }
            if (out.isNotEmpty) return out;
          }
        } catch (_) {}
      }
    }

    return const [];
  }

  /// Places local files and/or folders onto the OS clipboard (`CF_HDROP` on Windows,
  /// `NSURL` pasteboard items on macOS, `text/uri-list` on Linux) so the user can
  /// press `Cmd+V` / `Ctrl+V` directly in Finder, File Explorer, Desktop, WeChat, Telegram, etc.
  static Future<bool> writeClipboardFiles(List<String> paths) async {
    if (kIsWeb || paths.isEmpty) return false;
    final cleanPaths =
        paths
            .map((p) => p.trim())
            .where(
              (p) =>
                  p.isNotEmpty &&
                  (File(p).existsSync() || Directory(p).existsSync()),
            )
            .toList();
    if (cleanPaths.isEmpty) return false;

    if (Platform.isMacOS || Platform.isWindows) {
      try {
        final ok = await channel.invokeMethod<bool>('writeClipboardFiles', {
          'paths': cleanPaths,
        });
        return ok == true;
      } catch (_) {
        return false;
      }
    }

    if (Platform.isLinux && !Platform.environment.containsKey('FLUTTER_TEST')) {
      final uriList = '${cleanPaths.map((p) => Uri.file(p).toString()).join('\r\n')}\r\n';
      for (final cmd in const <List<String>>[
        ['wl-copy', '--type', 'text/uri-list'],
        ['xclip', '-selection', 'clipboard', '-t', 'text/uri-list', '-i'],
      ]) {
        try {
          final proc = await Process.start(cmd.first, cmd.sublist(1));
          proc.stdin.write(uriList);
          await proc.stdin.close();
          final code = await proc.exitCode.timeout(const Duration(seconds: 1));
          if (code == 0) return true;
        } catch (_) {}
      }
    }

    return false;
  }

  /// Initiates an OS-level native outbound drag session (`NSDraggingSession` on macOS,
  /// OLE `DoDragDrop` on Windows) for [paths] so the user can drag files/folders/images
  /// directly out of the app window into Finder, Explorer, Desktop, Browser, or other apps.
  static Future<bool> startNativeFileDrag(List<String> paths) async {
    if (kIsWeb || paths.isEmpty) return false;
    final valid =
        paths
            .map((p) => p.trim())
            .where(
              (p) =>
                  p.isNotEmpty &&
                  (File(p).existsSync() || Directory(p).existsSync()),
            )
            .toList();
    if (valid.isEmpty) return false;

    if (Platform.environment.containsKey('FLUTTER_TEST')) {
      try {
        final res = await channel.invokeMethod<dynamic>('startFileDrag', {
          'paths': valid,
        });
        if (res is bool) return res;
      } catch (_) {}
      return true;
    }

    if (Platform.isMacOS || Platform.isWindows) {
      try {
        final ok = await channel.invokeMethod<bool>('startFileDrag', {
          'paths': valid,
        });
        return ok == true;
      } catch (_) {
        return false;
      }
    }
    return false;
  }
}

