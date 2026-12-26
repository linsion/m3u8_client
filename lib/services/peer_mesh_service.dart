import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'api_client.dart';
import 'desktop_stream_flow.dart';
import 'localsend_v2_service.dart';
import 'remote_storage_service.dart';
import 'terminal_host_sync_service.dart';
import 'tv_platform_service.dart';

class PeerDeviceNode {
  final String deviceId;
  final String deviceName;
  final String platform;
  final String host;
  final int port;
  final String scheme; // 'http' or 'https'
  final bool isTv;
  final int activeTabIndex;
  final String activeTabName;
  final String nowPlayingTitle;
  final bool isPlaying;
  final bool supportsDesktopCapture;
  final DateTime lastSeenAt;
  final bool isManual;
  final bool isLanReachable;
  final List<String> candidateIps;
  final String
  directPathType; // 'lan', 'ipv6', 'domain', 'p2p_udp', 'wan_relay'
  final String publicUdpEndpoint; // 'ip:port' via STUN for UDP hole-punching

  const PeerDeviceNode({
    required this.deviceId,
    required this.deviceName,
    required this.platform,
    required this.host,
    required this.port,
    this.scheme = 'http',
    this.isTv = false,
    this.activeTabIndex = 0,
    this.activeTabName = '影视片库',
    this.nowPlayingTitle = '',
    this.isPlaying = false,
    this.supportsDesktopCapture = false,
    required this.lastSeenAt,
    this.isManual = false,
    this.isLanReachable = true,
    this.candidateIps = const [],
    this.directPathType = '',
    this.publicUdpEndpoint = '',
  });

  bool get isLocalSendPeer =>
      directPathType == 'localsend' ||
      deviceId.startsWith(kLocalSendPeerPrefix);

  bool get isOnline =>
      DateTime.now().difference(lastSeenAt).inSeconds <
      (isLocalSendPeer ? 75 : 25);

  bool get isIpv6Host => host.contains(':');

  String get formattedHost =>
      (host.contains(':') && !host.startsWith('[')) ? '[$host]' : host;

  String get connectionModeLabel {
    if (isLocalSendPeer) return 'LocalSend 互传';
    if (isLanReachable) {
      if (directPathType == 'ipv6' || isIpv6Host) return '跨网 IPv6 直连';
      if (directPathType == 'domain' || scheme == 'https') return '跨网公网直连';
      return '局域网直连';
    }
    if (directPathType == 'p2p_udp') return '跨网 P2P 直连';
    return '跨网云端互通';
  }

  String get baseUrl {
    final omitPort =
        (scheme == 'https' && port == 443) || (scheme == 'http' && port == 80);
    return omitPort
        ? '$scheme://$formattedHost'
        : '$scheme://$formattedHost:$port';
  }

  String get wsUrl {
    final wsScheme = scheme == 'https' ? 'wss' : 'ws';
    final omitPort =
        (scheme == 'https' && port == 443) || (scheme == 'http' && port == 80);
    final authority = omitPort ? formattedHost : '$formattedHost:$port';
    return '$wsScheme://$authority/api/peer/ws';
  }

  String get platformLabel {
    switch (platform.toLowerCase()) {
      case 'macos':
        return 'macOS';
      case 'ios':
        return 'iOS / iPadOS';
      case 'android':
        return isTv ? 'Android TV' : 'Android';
      case 'windows':
        return 'Windows';
      case 'linux':
        return 'Linux';
      case 'tvos':
        return 'Apple TV';
      default:
        return platform;
    }
  }

  PeerDeviceNode copyWith({
    String? deviceName,
    String? platform,
    String? host,
    int? port,
    String? scheme,
    bool? isTv,
    int? activeTabIndex,
    String? activeTabName,
    String? nowPlayingTitle,
    bool? isPlaying,
    bool? supportsDesktopCapture,
    DateTime? lastSeenAt,
    bool? isManual,
    bool? isLanReachable,
    List<String>? candidateIps,
    String? directPathType,
    String? publicUdpEndpoint,
  }) {
    return PeerDeviceNode(
      deviceId: deviceId,
      deviceName: deviceName ?? this.deviceName,
      platform: platform ?? this.platform,
      host: host ?? this.host,
      port: port ?? this.port,
      scheme: scheme ?? this.scheme,
      isTv: isTv ?? this.isTv,
      activeTabIndex: activeTabIndex ?? this.activeTabIndex,
      activeTabName: activeTabName ?? this.activeTabName,
      nowPlayingTitle: nowPlayingTitle ?? this.nowPlayingTitle,
      isPlaying: isPlaying ?? this.isPlaying,
      supportsDesktopCapture:
          supportsDesktopCapture ?? this.supportsDesktopCapture,
      lastSeenAt: lastSeenAt ?? this.lastSeenAt,
      isManual: isManual ?? this.isManual,
      isLanReachable: isLanReachable ?? this.isLanReachable,
      candidateIps: candidateIps ?? this.candidateIps,
      directPathType: directPathType ?? this.directPathType,
      publicUdpEndpoint: publicUdpEndpoint ?? this.publicUdpEndpoint,
    );
  }

  Map<String, dynamic> toJson() => {
    'deviceId': deviceId,
    'deviceName': deviceName,
    'platform': platform,
    'host': host,
    'port': port,
    'scheme': scheme,
    'isTv': isTv,
    'activeTabIndex': activeTabIndex,
    'activeTabName': activeTabName,
    'nowPlayingTitle': nowPlayingTitle,
    'isPlaying': isPlaying,
    'supportsDesktopCapture': supportsDesktopCapture,
    'lastSeenAtMs': lastSeenAt.millisecondsSinceEpoch,
    'isManual': isManual,
    'isLanReachable': isLanReachable,
    'candidateIps': candidateIps,
    if (directPathType.isNotEmpty) 'directPathType': directPathType,
    if (publicUdpEndpoint.isNotEmpty) 'publicUdp': publicUdpEndpoint,
  };

  factory PeerDeviceNode.fromJson(
    Map<String, dynamic> json, {
    String? fallbackHost,
    bool? isManualOverride,
    bool? isLanReachableOverride,
  }) {
    final hostRaw = (json['host'] ?? '')
        .toString()
        .trim()
        .replaceAll('[', '')
        .replaceAll(']', '');
    final cleanFallback = fallbackHost
        ?.trim()
        .replaceAll('[', '')
        .replaceAll(']', '');
    final effectiveHost =
        (cleanFallback != null &&
                cleanFallback.isNotEmpty &&
                (hostRaw.isEmpty ||
                    hostRaw == '127.0.0.1' ||
                    hostRaw == '0.0.0.0' ||
                    hostRaw == '::1'))
            ? cleanFallback
            : (hostRaw.isNotEmpty ? hostRaw : (cleanFallback ?? '127.0.0.1'));
    final rawIps = json['candidateIps'];
    final ips =
        rawIps is List
            ? rawIps
                .map(
                  (e) => e
                      .toString()
                      .trim()
                      .replaceAll('[', '')
                      .replaceAll(']', ''),
                )
                .where((e) => e.isNotEmpty)
                .toList()
            : const <String>[];
    final rawScheme = (json['scheme'] ?? 'http').toString().toLowerCase();
    return PeerDeviceNode(
      deviceId: (json['deviceId'] ?? '').toString(),
      deviceName: (json['deviceName'] ?? '流光客户端').toString(),
      platform: (json['platform'] ?? 'unknown').toString(),
      host: effectiveHost,
      port: int.tryParse((json['port'] ?? 18190).toString()) ?? 18190,
      scheme: rawScheme == 'https' ? 'https' : 'http',
      isTv: json['isTv'] == true,
      activeTabIndex:
          int.tryParse((json['activeTabIndex'] ?? 0).toString()) ?? 0,
      activeTabName: (json['activeTabName'] ?? '影视片库').toString(),
      nowPlayingTitle: (json['nowPlayingTitle'] ?? '').toString(),
      isPlaying: json['isPlaying'] == true,
      supportsDesktopCapture: json['supportsDesktopCapture'] == true,
      lastSeenAt: DateTime.fromMillisecondsSinceEpoch(
        int.tryParse((json['lastSeenAtMs'] ?? 0).toString()) ??
            DateTime.now().millisecondsSinceEpoch,
      ),
      isManual: isManualOverride ?? (json['isManual'] == true),
      isLanReachable:
          isLanReachableOverride ?? (json['isLanReachable'] != false),
      candidateIps: ips,
      directPathType: (json['directPathType'] ?? '').toString(),
      publicUdpEndpoint:
          (json['publicUdp'] ?? json['publicUdpEndpoint'] ?? '')
              .toString()
              .trim(),
    );
  }
}

class PeerChatMessage {
  final String id;
  final String senderId;
  final String senderName;
  final String senderPlatform;
  final String targetId; // 'all' or specific peer deviceId
  final String text;
  final String type; // 'text', 'file', 'media_cast', 'clipboard'
  final String fileName;
  final int fileSize;
  final String localFilePath;
  final String remoteDownloadUrl;
  final String mediaUrl;
  final DateTime timestamp;
  final bool isOutgoing;

  const PeerChatMessage({
    required this.id,
    required this.senderId,
    required this.senderName,
    this.senderPlatform = 'unknown',
    this.targetId = 'all',
    required this.text,
    this.type = 'text',
    this.fileName = '',
    this.fileSize = 0,
    this.localFilePath = '',
    this.remoteDownloadUrl = '',
    this.mediaUrl = '',
    required this.timestamp,
    this.isOutgoing = false,
  });

  Map<String, dynamic> toJson() => {
    'id': id,
    'senderId': senderId,
    'senderName': senderName,
    'senderPlatform': senderPlatform,
    'targetId': targetId,
    'text': text,
    'type': type,
    'fileName': fileName,
    'fileSize': fileSize,
    'localFilePath': localFilePath,
    'remoteDownloadUrl': remoteDownloadUrl,
    'mediaUrl': mediaUrl,
    'timestampMs': timestamp.millisecondsSinceEpoch,
    'isOutgoing': isOutgoing,
  };

  factory PeerChatMessage.fromJson(
    Map<String, dynamic> json, {
    bool? isOutgoingOverride,
  }) {
    return PeerChatMessage(
      id: (json['id'] ?? '').toString(),
      senderId: (json['senderId'] ?? '').toString(),
      senderName: (json['senderName'] ?? '未知设备').toString(),
      senderPlatform: (json['senderPlatform'] ?? 'unknown').toString(),
      targetId: (json['targetId'] ?? 'all').toString(),
      text: (json['text'] ?? '').toString(),
      type: (json['type'] ?? 'text').toString(),
      fileName: (json['fileName'] ?? '').toString(),
      fileSize: int.tryParse((json['fileSize'] ?? 0).toString()) ?? 0,
      localFilePath: (json['localFilePath'] ?? '').toString(),
      remoteDownloadUrl: (json['remoteDownloadUrl'] ?? '').toString(),
      mediaUrl: (json['mediaUrl'] ?? '').toString(),
      timestamp: DateTime.fromMillisecondsSinceEpoch(
        int.tryParse((json['timestampMs'] ?? 0).toString()) ??
            DateTime.now().millisecondsSinceEpoch,
      ),
      isOutgoing: isOutgoingOverride ?? (json['isOutgoing'] == true),
    );
  }
}

class PeerDroppedFileItem {
  final String name;
  final String? localFilePath;
  final Uint8List? rawBytes;
  final int size;
  final bool isDirectory;
  final int fileCount;

  const PeerDroppedFileItem({
    required this.name,
    this.localFilePath,
    this.rawBytes,
    this.size = 0,
    this.isDirectory = false,
    this.fileCount = 1,
  });

  Map<String, dynamic> toNativeDropMap() => <String, dynamic>{
    'name': name,
    if (localFilePath != null && localFilePath!.isNotEmpty)
      'path': localFilePath,
    if (rawBytes != null && rawBytes!.isNotEmpty) 'bytes': rawBytes,
    'size': size,
    'isDirectory': isDirectory,
    'fileCount': fileCount,
  };

  static List<PeerDroppedFileItem> parseFromNativeDropArguments(
    dynamic rawArgs,
  ) {
    if (rawArgs is! List) return const [];
    final out = <PeerDroppedFileItem>[];
    for (final item in rawArgs) {
      if (item is Map) {
        var rawPath = item['path']?.toString().trim() ?? '';
        while (rawPath.length > 3 &&
            (rawPath.endsWith('/') || rawPath.endsWith('\\'))) {
          rawPath = rawPath.substring(0, rawPath.length - 1);
        }
        final path = rawPath.isEmpty ? null : rawPath;
        final isDir =
            item['isDirectory'] == true ||
            (path != null && Directory(path).existsSync());
        var name = (item['name'] ?? '').toString().trim();
        if (name.isEmpty && path != null) {
          name =
              path
                  .split(RegExp(r'[/\\]'))
                  .where((s) => s.isNotEmpty)
                  .lastOrNull ??
              '';
        }
        if (name.isEmpty) name = isDir ? '传输文件夹' : '传输文件';
        final rawB = item['bytes'];
        final bytes = (rawB is Uint8List && rawB.isNotEmpty) ? rawB : null;
        var size = (item['size'] as num?)?.toInt() ?? (bytes?.length ?? 0);
        var fileCount =
            (item['fileCount'] as num?)?.toInt() ?? (isDir ? 0 : 1);
        if (path != null && (size <= 0 || (isDir && fileCount <= 0))) {
          final st = NativeUtilsChannelHub.computeLocalPathStatsSync(path);
          if (st.exists) {
            size = st.size;
            fileCount = st.fileCount;
          }
        }
        if (path != null || bytes != null) {
          out.add(
            PeerDroppedFileItem(
              name: name,
              localFilePath: path,
              rawBytes: bytes,
              size: size,
              isDirectory: isDir,
              fileCount: fileCount,
            ),
          );
        }
      } else if (item is String && item.trim().isNotEmpty) {
        var path = item.trim();
        while (path.length > 3 &&
            (path.endsWith('/') || path.endsWith('\\'))) {
          path = path.substring(0, path.length - 1);
        }
        final name =
            path
                .split(RegExp(r'[/\\]'))
                .where((s) => s.isNotEmpty)
                .lastOrNull ??
            '';
        final st = NativeUtilsChannelHub.computeLocalPathStatsSync(path);
        out.add(
          PeerDroppedFileItem(
            name:
                name.isEmpty
                    ? (st.isDirectory ? '传输文件夹' : '传输文件')
                    : name,
            localFilePath: path,
            size: st.size,
            isDirectory: st.isDirectory,
            fileCount: st.exists ? st.fileCount : 1,
          ),
        );
      }
    }
    return out;
  }
}

/// Pure-Dart Standard PKZIP (`.zip`) Directory Tree & Multi-File Packer / Extractor.
/// Supports nested directories, empty directories, UTF-8 filenames (`0x0800`),
/// `STORE` (`0`) & `DEFLATE` (`8`, via `dart:io` raw `ZLibCodec`), and Zip-Slip path sanitization.
class PeerClipboardArchiveProgress {
  final String phase; // 'scanning', 'packing', 'extracting'
  final int processedBytes;
  final int totalBytes;
  final int processedFiles;
  final int totalFiles;
  final double speedBytesPerSec;
  final List<({String path, bool isDirectory, int byteSize, int fileCount})>?
  rootStats;

  const PeerClipboardArchiveProgress({
    required this.phase,
    this.processedBytes = 0,
    this.totalBytes = 0,
    this.processedFiles = 0,
    this.totalFiles = 0,
    this.speedBytesPerSec = 0,
    this.rootStats,
  });

  double get fraction {
    if (totalBytes > 0) {
      return (processedBytes / totalBytes).clamp(0.0, 1.0);
    }
    if (totalFiles > 0) {
      return (processedFiles / totalFiles).clamp(0.0, 1.0);
    }
    return 0.0;
  }
}

class PeerClipboardZipArchive {
  PeerClipboardZipArchive._();

  static const int _kZip32Max = 0xFFFFFFFF;
  static const int _kZip16Max = 0xFFFF;

  static final Uint32List _crcTable = _buildCrc32Table();

  static Uint32List _buildCrc32Table() {
    final table = Uint32List(256);
    for (int n = 0; n < 256; n++) {
      int c = n;
      for (int k = 0; k < 8; k++) {
        if ((c & 1) != 0) {
          c = 0xEDB88320 ^ (c >>> 1);
        } else {
          c = c >>> 1;
        }
      }
      table[n] = c;
    }
    return table;
  }

  static int _updateCrc32(int crc, List<int> buf, [int start = 0, int? end]) {
    int c = crc ^ 0xFFFFFFFF;
    final limit = end ?? buf.length;
    for (int i = start; i < limit; i++) {
      c = _crcTable[(c ^ buf[i]) & 0xFF] ^ (c >>> 8);
    }
    return (c ^ 0xFFFFFFFF) & 0xFFFFFFFF;
  }

  static ({int dosTime, int dosDate}) _encodeDosDateTime(DateTime dt) {
    final local = dt.toLocal();
    final year = local.year.clamp(1980, 2107);
    final dosDate =
        ((year - 1980) << 9) |
        ((local.month.clamp(1, 12)) << 5) |
        (local.day.clamp(1, 31));
    final dosTime =
        ((local.hour.clamp(0, 23)) << 11) |
        ((local.minute.clamp(0, 59)) << 5) |
        ((local.second.clamp(0, 59)) ~/ 2);
    return (dosTime: dosTime & 0xFFFF, dosDate: dosDate & 0xFFFF);
  }

  static bool _shouldDeflateFile(
    String fileName,
    int byteLength, {
    bool fastStoreBulkMode = false,
  }) {
    if (fastStoreBulkMode) return false;
    if (byteLength <= 32 || byteLength > 2 * 1024 * 1024) return false;
    final lower = fileName.toLowerCase();
    const preCompressedExts = <String>[
      '.zip',
      '.gz',
      '.7z',
      '.rar',
      '.xz',
      '.bz2',
      '.png',
      '.jpg',
      '.jpeg',
      '.webp',
      '.gif',
      '.heic',
      '.mp4',
      '.mkv',
      '.mov',
      '.webm',
      '.avi',
      '.ts',
      '.m4v',
      '.mp3',
      '.flac',
      '.m4a',
      '.aac',
      '.ogg',
      '.apk',
      '.ipa',
      '.dmg',
      '.iso',
      '.exe',
      '.dll',
      '.so',
      '.dylib',
      '.pdf',
    ];
    return !preCompressedExts.any(lower.endsWith);
  }

  static ({
    List<
      ({
        String zipRelPath,
        File? sourceFile,
        bool isDir,
        DateTime mtime,
        int fileSize,
      })
    >
    entries,
    int totalBytes,
    int totalFiles,
    List<({String path, bool isDirectory, int byteSize, int fileCount})>
    rootStats,
  })
  _collectTreeEntriesWithStats(
    List<String> sourcePaths, {
    void Function(int scannedFiles, int scannedBytes)? onScanProgress,
    bool Function()? isCancelled,
  }) {
    final entries =
        <
          ({
            String zipRelPath,
            File? sourceFile,
            bool isDir,
            DateTime mtime,
            int fileSize,
          })
        >[];
    final rootStats =
        <({String path, bool isDirectory, int byteSize, int fileCount})>[];
    final usedTopNames = <String>{};
    int grandTotalBytes = 0;
    int grandTotalFiles = 0;
    int lastScanReportMs = 0;

    String uniqueTopName(String rawBase) {
      final clean =
          rawBase.replaceAll(RegExp(r'[/\\:\x00-\x1f]'), '_').trim().isEmpty
              ? 'item'
              : rawBase.replaceAll(RegExp(r'[/\\:\x00-\x1f]'), '_').trim();
      if (usedTopNames.add(clean)) return clean;
      final dot = clean.lastIndexOf('.');
      final stem = dot > 0 ? clean.substring(0, dot) : clean;
      final ext = dot > 0 ? clean.substring(dot) : '';
      for (int i = 2; i < 10000; i++) {
        final cand = '${stem}_$i$ext';
        if (usedTopNames.add(cand)) return cand;
      }
      return '${clean}_${DateTime.now().millisecondsSinceEpoch}';
    }

    ({int bytes, int files}) walkDir(Directory dir, String relPrefix, int depth) {
      if (depth > 64) return (bytes: 0, files: 0);
      if (isCancelled != null && isCancelled()) {
        throw StateError('已取消打包传输');
      }
      DateTime dirMtime = DateTime.now();
      try {
        dirMtime = dir.statSync().modified;
      } catch (_) {}
      entries.add((
        zipRelPath: '$relPrefix/',
        sourceFile: null,
        isDir: true,
        mtime: dirMtime,
        fileSize: 0,
      ));
      List<FileSystemEntity> children;
      try {
        children = dir.listSync(followLinks: false);
      } catch (_) {
        return (bytes: 0, files: 0);
      }
      children.sort((a, b) => a.path.compareTo(b.path));
      int subBytes = 0;
      int subFiles = 0;
      for (final child in children) {
        if (isCancelled != null && isCancelled()) {
          throw StateError('已取消打包传输');
        }
        final seg =
            child.path
                .split(RegExp(r'[/\\]'))
                .where((s) => s.isNotEmpty)
                .lastOrNull ??
            '';
        if (seg.isEmpty || seg == '.DS_Store') continue;
        final safeSeg = seg.replaceAll(RegExp(r'[/\\:\x00-\x1f]'), '_');
        final childRel = '$relPrefix/$safeSeg';
        if (child is File) {
          DateTime fm = dirMtime;
          int fLen = 0;
          try {
            final st = child.statSync();
            fm = st.modified;
            fLen = max(0, st.size);
          } catch (_) {
            continue;
          }
          entries.add((
            zipRelPath: childRel,
            sourceFile: child,
            isDir: false,
            mtime: fm,
            fileSize: fLen,
          ));
          subBytes += fLen;
          subFiles += 1;
          grandTotalBytes += fLen;
          grandTotalFiles += 1;
          if (onScanProgress != null && (grandTotalFiles & 63) == 0) {
            final nowMs = DateTime.now().millisecondsSinceEpoch;
            if (nowMs - lastScanReportMs >= 100) {
              lastScanReportMs = nowMs;
              onScanProgress(grandTotalFiles, grandTotalBytes);
            }
          }
        } else if (child is Directory) {
          final sub = walkDir(child, childRel, depth + 1);
          subBytes += sub.bytes;
          subFiles += sub.files;
        }
      }
      return (bytes: subBytes, files: subFiles);
    }

    for (final raw in sourcePaths) {
      if (isCancelled != null && isCancelled()) {
        throw StateError('已取消打包传输');
      }
      var clean = raw.trim();
      while (clean.length > 3 &&
          (clean.endsWith('/') || clean.endsWith('\\'))) {
        clean = clean.substring(0, clean.length - 1);
      }
      if (clean.isEmpty) continue;
      final base =
          clean
              .split(RegExp(r'[/\\]'))
              .where((s) => s.isNotEmpty)
              .lastOrNull ??
          'item';
      final topName = uniqueTopName(base);
      final type = FileSystemEntity.typeSync(clean, followLinks: true);
      if (type == FileSystemEntityType.file) {
        final f = File(clean);
        DateTime fm = DateTime.now();
        int fLen = 0;
        try {
          final st = f.statSync();
          fm = st.modified;
          fLen = max(0, st.size);
        } catch (_) {
          continue;
        }
        entries.add((
          zipRelPath: topName,
          sourceFile: f,
          isDir: false,
          mtime: fm,
          fileSize: fLen,
        ));
        grandTotalBytes += fLen;
        grandTotalFiles += 1;
        rootStats.add((
          path: clean,
          isDirectory: false,
          byteSize: fLen,
          fileCount: 1,
        ));
      } else if (type == FileSystemEntityType.directory) {
        final dirRes = walkDir(Directory(clean), topName, 0);
        rootStats.add((
          path: clean,
          isDirectory: true,
          byteSize: dirRes.bytes,
          fileCount: dirRes.files,
        ));
      }
    }
    return (
      entries: entries,
      totalBytes: grandTotalBytes,
      totalFiles: grandTotalFiles,
      rootStats: rootStats,
    );
  }

  static void _setUint64LE(ByteData bd, int byteOffset, int value) {
    final lo = value & 0xFFFFFFFF;
    final hi = (value >>> 32) & 0xFFFFFFFF;
    bd.setUint32(byteOffset, lo, Endian.little);
    bd.setUint32(byteOffset + 4, hi, Endian.little);
  }

  static int _getUint64LE(ByteData bd, int byteOffset) {
    final lo = bd.getUint32(byteOffset, Endian.little);
    final hi = bd.getUint32(byteOffset + 4, Endian.little);
    return (hi * 0x100000000) + lo;
  }

  static Uint8List _buildLocalFileHeader({
    required Uint8List nameUtf8,
    required int method,
    required int dosTime,
    required int dosDate,
    required int crc32,
    required int compSize,
    required int uncompSize,
    bool forceZip64 = false,
  }) {
    final useZip64 =
        forceZip64 || compSize >= _kZip32Max || uncompSize >= _kZip32Max;
    final extraLen = useZip64 ? 20 : 0;
    final hdr = ByteData(30 + nameUtf8.length + extraLen);
    hdr.setUint32(0, 0x04034b50, Endian.little);
    hdr.setUint16(4, useZip64 ? 45 : 20, Endian.little);
    hdr.setUint16(6, 0x0800, Endian.little); // UTF-8 filename bit
    hdr.setUint16(8, method, Endian.little);
    hdr.setUint16(10, dosTime, Endian.little);
    hdr.setUint16(12, dosDate, Endian.little);
    hdr.setUint32(14, crc32, Endian.little);
    hdr.setUint32(18, useZip64 ? _kZip32Max : compSize, Endian.little);
    hdr.setUint32(22, useZip64 ? _kZip32Max : uncompSize, Endian.little);
    hdr.setUint16(26, nameUtf8.length, Endian.little);
    hdr.setUint16(28, extraLen, Endian.little);
    final bytes = hdr.buffer.asUint8List();
    bytes.setRange(30, 30 + nameUtf8.length, nameUtf8);
    if (useZip64) {
      final extOff = 30 + nameUtf8.length;
      hdr.setUint16(extOff, 0x0001, Endian.little);
      hdr.setUint16(extOff + 2, 16, Endian.little);
      _setUint64LE(hdr, extOff + 4, uncompSize);
      _setUint64LE(hdr, extOff + 12, compSize);
    }
    return bytes;
  }

  static Uint8List _buildCentralDirHeader({
    required Uint8List nameUtf8,
    required int method,
    required int dosTime,
    required int dosDate,
    required int crc32,
    required int compSize,
    required int uncompSize,
    required bool isDir,
    required int localHeaderOffset,
    bool forceZip64 = false,
  }) {
    final needUncomp64 = forceZip64 || uncompSize >= _kZip32Max;
    final needComp64 = forceZip64 || compSize >= _kZip32Max;
    final needOff64 = forceZip64 || localHeaderOffset >= _kZip32Max;
    final z64FieldCount =
        (needUncomp64 ? 1 : 0) + (needComp64 ? 1 : 0) + (needOff64 ? 1 : 0);
    final useZip64 = z64FieldCount > 0;
    final extraLen = useZip64 ? (4 + z64FieldCount * 8) : 0;

    final cd = ByteData(46 + nameUtf8.length + extraLen);
    cd.setUint32(0, 0x02014b50, Endian.little);
    cd.setUint16(4, useZip64 ? 45 : 20, Endian.little);
    cd.setUint16(6, useZip64 ? 45 : 20, Endian.little);
    cd.setUint16(8, 0x0800, Endian.little);
    cd.setUint16(10, method, Endian.little);
    cd.setUint16(12, dosTime, Endian.little);
    cd.setUint16(14, dosDate, Endian.little);
    cd.setUint32(16, crc32, Endian.little);
    cd.setUint32(20, needComp64 ? _kZip32Max : compSize, Endian.little);
    cd.setUint32(24, needUncomp64 ? _kZip32Max : uncompSize, Endian.little);
    cd.setUint16(28, nameUtf8.length, Endian.little);
    cd.setUint16(30, extraLen, Endian.little);
    cd.setUint16(32, 0, Endian.little);
    cd.setUint16(34, 0, Endian.little);
    cd.setUint16(36, 0, Endian.little);
    cd.setUint32(38, isDir ? 0x10 : 0x00, Endian.little);
    cd.setUint32(
      42,
      needOff64 ? _kZip32Max : localHeaderOffset,
      Endian.little,
    );
    final bytes = cd.buffer.asUint8List();
    bytes.setRange(46, 46 + nameUtf8.length, nameUtf8);
    if (useZip64) {
      int cursor = 46 + nameUtf8.length;
      cd.setUint16(cursor, 0x0001, Endian.little);
      cd.setUint16(cursor + 2, z64FieldCount * 8, Endian.little);
      cursor += 4;
      if (needUncomp64) {
        _setUint64LE(cd, cursor, uncompSize);
        cursor += 8;
      }
      if (needComp64) {
        _setUint64LE(cd, cursor, compSize);
        cursor += 8;
      }
      if (needOff64) {
        _setUint64LE(cd, cursor, localHeaderOffset);
        cursor += 8;
      }
    }
    return bytes;
  }

  static Uint8List _buildEocdTail({
    required int entryCount,
    required int cdByteLength,
    required int cdOffset,
    bool forceZip64 = false,
  }) {
    final needZip64 =
        forceZip64 ||
        entryCount >= _kZip16Max ||
        cdByteLength >= _kZip32Max ||
        cdOffset >= _kZip32Max;
    final out = BytesBuilder(copy: false);

    if (needZip64) {
      final zip64EocdOffset = cdOffset + cdByteLength;
      final z64 = ByteData(56);
      z64.setUint32(0, 0x06064b50, Endian.little);
      _setUint64LE(z64, 4, 44);
      z64.setUint16(12, 45, Endian.little);
      z64.setUint16(14, 45, Endian.little);
      z64.setUint32(16, 0, Endian.little);
      z64.setUint32(20, 0, Endian.little);
      _setUint64LE(z64, 24, entryCount);
      _setUint64LE(z64, 32, entryCount);
      _setUint64LE(z64, 40, cdByteLength);
      _setUint64LE(z64, 48, cdOffset);
      out.add(z64.buffer.asUint8List());

      final loc = ByteData(20);
      loc.setUint32(0, 0x07064b50, Endian.little);
      loc.setUint32(4, 0, Endian.little);
      _setUint64LE(loc, 8, zip64EocdOffset);
      loc.setUint32(16, 1, Endian.little);
      out.add(loc.buffer.asUint8List());
    }

    final eocdCount = entryCount >= _kZip16Max ? _kZip16Max : entryCount;
    final eocdCdLen = cdByteLength >= _kZip32Max ? _kZip32Max : cdByteLength;
    final eocdCdOff = cdOffset >= _kZip32Max ? _kZip32Max : cdOffset;
    final eocd = ByteData(22);
    eocd.setUint32(0, 0x06054b50, Endian.little);
    eocd.setUint16(4, 0, Endian.little);
    eocd.setUint16(6, 0, Endian.little);
    eocd.setUint16(8, eocdCount, Endian.little);
    eocd.setUint16(10, eocdCount, Endian.little);
    eocd.setUint32(12, eocdCdLen, Endian.little);
    eocd.setUint32(16, eocdCdOff, Endian.little);
    eocd.setUint16(20, 0, Endian.little);
    out.add(eocd.buffer.asUint8List());
    return out.takeBytes();
  }

  /// Packs one or more small files/directories into an in-memory `.zip` buffer.
  static Uint8List packPathsToZipBytes(List<String> sourcePaths) {
    final collected = _collectTreeEntriesWithStats(sourcePaths);
    final tree = collected.entries;
    final out = BytesBuilder(copy: false);
    final centralDir = BytesBuilder(copy: false);
    final rawDeflate = ZLibCodec(raw: true);
    int offset = 0;
    int count = 0;

    for (final node in tree) {
      final nameUtf8 = Uint8List.fromList(utf8.encode(node.zipRelPath));
      final dos = _encodeDosDateTime(node.mtime);
      if (node.isDir || node.sourceFile == null) {
        final localHdr = _buildLocalFileHeader(
          nameUtf8: nameUtf8,
          method: 0,
          dosTime: dos.dosTime,
          dosDate: dos.dosDate,
          crc32: 0,
          compSize: 0,
          uncompSize: 0,
        );
        out.add(localHdr);
        centralDir.add(
          _buildCentralDirHeader(
            nameUtf8: nameUtf8,
            method: 0,
            dosTime: dos.dosTime,
            dosDate: dos.dosDate,
            crc32: 0,
            compSize: 0,
            uncompSize: 0,
            isDir: true,
            localHeaderOffset: offset,
          ),
        );
        offset += localHdr.length;
        count++;
        continue;
      }

      Uint8List rawBytes;
      try {
        rawBytes = node.sourceFile!.readAsBytesSync();
      } catch (_) {
        continue;
      }
      final crc = _updateCrc32(0, rawBytes);
      int method = 0;
      Uint8List payload = rawBytes;
      if (_shouldDeflateFile(node.zipRelPath, rawBytes.length)) {
        final deflated = Uint8List.fromList(rawDeflate.encode(rawBytes));
        if (deflated.length < rawBytes.length) {
          method = 8;
          payload = deflated;
        }
      }
      final localHdr = _buildLocalFileHeader(
        nameUtf8: nameUtf8,
        method: method,
        dosTime: dos.dosTime,
        dosDate: dos.dosDate,
        crc32: crc,
        compSize: payload.length,
        uncompSize: rawBytes.length,
      );
      out.add(localHdr);
      out.add(payload);
      centralDir.add(
        _buildCentralDirHeader(
          nameUtf8: nameUtf8,
          method: method,
          dosTime: dos.dosTime,
          dosDate: dos.dosDate,
          crc32: crc,
          compSize: payload.length,
          uncompSize: rawBytes.length,
          isDir: false,
          localHeaderOffset: offset,
        ),
      );
      offset += localHdr.length + payload.length;
      count++;
    }

    final cdBytes = centralDir.takeBytes();
    out.add(cdBytes);
    out.add(
      _buildEocdTail(
        entryCount: count,
        cdByteLength: cdBytes.length,
        cdOffset: offset,
      ),
    );
    return out.takeBytes();
  }

  /// Streams one or more files and/or recursive directories into [destZipFile]
  /// with full PKWARE ZIP64 support (`> 4 GB` & `> 65,535` files), constant `< 2 MB` RAM usage,
  /// and real-time progress reporting.
  static Future<File> packPathsToZipFile({
    required List<String> sourcePaths,
    required File destZipFile,
    void Function(PeerClipboardArchiveProgress progress)? onProgress,
    bool Function()? isCancelled,
    bool forceZip64ForTesting = false,
  }) async {
    if (!await destZipFile.parent.exists()) {
      await destZipFile.parent.create(recursive: true);
    }
    final collected = _collectTreeEntriesWithStats(
      sourcePaths,
      isCancelled: isCancelled,
      onScanProgress: (scannedFiles, scannedBytes) {
        onProgress?.call(
          PeerClipboardArchiveProgress(
            phase: 'scanning',
            processedBytes: 0,
            totalBytes: scannedBytes,
            processedFiles: 0,
            totalFiles: scannedFiles,
          ),
        );
      },
    );
    final tree = collected.entries;
    final totalBytes = collected.totalBytes;
    final totalFiles = collected.totalFiles;

    onProgress?.call(
      PeerClipboardArchiveProgress(
        phase: 'packing',
        processedBytes: 0,
        totalBytes: totalBytes,
        processedFiles: 0,
        totalFiles: totalFiles,
        rootStats: collected.rootStats,
      ),
    );

    final fastStoreBulkMode =
        totalBytes > 48 * 1024 * 1024 || totalFiles > 300;
    final raf = await destZipFile.open(mode: FileMode.writeOnly);
    final centralDir = BytesBuilder(copy: false);
    final rawDeflate = ZLibCodec(raw: true);
    int count = 0;
    int packedBytes = 0;
    int packedFiles = 0;
    final startedAtMs = DateTime.now().millisecondsSinceEpoch;
    int lastReportMs = 0;

    void maybeEmitPackProgress({bool force = false}) {
      if (onProgress == null) return;
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      if (!force && nowMs - lastReportMs < 100) return;
      lastReportMs = nowMs;
      final elapsedSec = ((nowMs - startedAtMs) / 1000.0).clamp(0.05, 86400.0);
      onProgress(
        PeerClipboardArchiveProgress(
          phase: 'packing',
          processedBytes: packedBytes,
          totalBytes: max(totalBytes, packedBytes),
          processedFiles: packedFiles,
          totalFiles: max(totalFiles, packedFiles),
          speedBytesPerSec: packedBytes / elapsedSec,
        ),
      );
    }

    try {
      for (final node in tree) {
        if (isCancelled != null && isCancelled()) {
          throw StateError('已取消打包传输');
        }
        final localOffset = await raf.position();
        final nameUtf8 = Uint8List.fromList(utf8.encode(node.zipRelPath));
        final dos = _encodeDosDateTime(node.mtime);

        if (node.isDir || node.sourceFile == null) {
          final hdr = _buildLocalFileHeader(
            nameUtf8: nameUtf8,
            method: 0,
            dosTime: dos.dosTime,
            dosDate: dos.dosDate,
            crc32: 0,
            compSize: 0,
            uncompSize: 0,
          );
          await raf.writeFrom(hdr);
          centralDir.add(
            _buildCentralDirHeader(
              nameUtf8: nameUtf8,
              method: 0,
              dosTime: dos.dosTime,
              dosDate: dos.dosDate,
              crc32: 0,
              compSize: 0,
              uncompSize: 0,
              isDir: true,
              localHeaderOffset: localOffset,
            ),
          );
          count++;
          continue;
        }

        final srcFile = node.sourceFile!;
        if (!await srcFile.exists()) continue;
        final statLen = await srcFile.length();

        if (_shouldDeflateFile(
          node.zipRelPath,
          statLen,
          fastStoreBulkMode: fastStoreBulkMode,
        )) {
          final rawBytes = await srcFile.readAsBytes();
          final crc = _updateCrc32(0, rawBytes);
          final deflated = Uint8List.fromList(rawDeflate.encode(rawBytes));
          final useDeflate = deflated.length < rawBytes.length;
          final method = useDeflate ? 8 : 0;
          final payload = useDeflate ? deflated : rawBytes;
          final hdr = _buildLocalFileHeader(
            nameUtf8: nameUtf8,
            method: method,
            dosTime: dos.dosTime,
            dosDate: dos.dosDate,
            crc32: crc,
            compSize: payload.length,
            uncompSize: rawBytes.length,
            forceZip64: forceZip64ForTesting,
          );
          await raf.writeFrom(hdr);
          await raf.writeFrom(payload);
          centralDir.add(
            _buildCentralDirHeader(
              nameUtf8: nameUtf8,
              method: method,
              dosTime: dos.dosTime,
              dosDate: dos.dosDate,
              crc32: crc,
              compSize: payload.length,
              uncompSize: rawBytes.length,
              isDir: false,
              localHeaderOffset: localOffset,
              forceZip64: forceZip64ForTesting,
            ),
          );
          count++;
          packedFiles++;
          packedBytes += rawBytes.length;
          maybeEmitPackProgress();
        } else {
          // Zero-memory-bloat chunked STORE streaming for large files & bulk folders (ZIP32 + ZIP64)
          final useZip64Lfh =
              forceZip64ForTesting || statLen >= 0xEFFFFFFF;
          final placeholderHdr = _buildLocalFileHeader(
            nameUtf8: nameUtf8,
            method: 0,
            dosTime: dos.dosTime,
            dosDate: dos.dosDate,
            crc32: 0,
            compSize: 0,
            uncompSize: 0,
            forceZip64: useZip64Lfh,
          );
          await raf.writeFrom(placeholderHdr);
          int crc = 0;
          int written = 0;
          final srcRaf = await srcFile.open(mode: FileMode.read);
          final readBuf = Uint8List(1024 * 1024); // 1 MB streaming buffer
          try {
            while (true) {
              if (isCancelled != null && isCancelled()) {
                throw StateError('已取消打包传输');
              }
              final n = await srcRaf.readInto(readBuf);
              if (n <= 0) break;
              crc = _updateCrc32(crc, readBuf, 0, n);
              await raf.writeFrom(readBuf, 0, n);
              written += n;
              packedBytes += n;
              maybeEmitPackProgress();
            }
          } finally {
            await srcRaf.close();
          }

          final endPos = await raf.position();
          if (useZip64Lfh) {
            final crcPatch = ByteData(4)..setUint32(0, crc, Endian.little);
            await raf.setPosition(localOffset + 14);
            await raf.writeFrom(crcPatch.buffer.asUint8List());
            final size64Patch = ByteData(16);
            _setUint64LE(size64Patch, 0, written);
            _setUint64LE(size64Patch, 8, written);
            await raf.setPosition(localOffset + 30 + nameUtf8.length + 4);
            await raf.writeFrom(size64Patch.buffer.asUint8List());
          } else {
            final patch = ByteData(12);
            patch.setUint32(0, crc, Endian.little);
            patch.setUint32(4, written, Endian.little);
            patch.setUint32(8, written, Endian.little);
            await raf.setPosition(localOffset + 14);
            await raf.writeFrom(patch.buffer.asUint8List());
          }
          await raf.setPosition(endPos);

          centralDir.add(
            _buildCentralDirHeader(
              nameUtf8: nameUtf8,
              method: 0,
              dosTime: dos.dosTime,
              dosDate: dos.dosDate,
              crc32: crc,
              compSize: written,
              uncompSize: written,
              isDir: false,
              localHeaderOffset: localOffset,
              forceZip64: forceZip64ForTesting,
            ),
          );
          count++;
          packedFiles++;
          maybeEmitPackProgress();
        }
      }

      final cdOffset = await raf.position();
      final cdBytes = centralDir.takeBytes();
      await raf.writeFrom(cdBytes);
      await raf.writeFrom(
        _buildEocdTail(
          entryCount: count,
          cdByteLength: cdBytes.length,
          cdOffset: cdOffset,
          forceZip64: forceZip64ForTesting,
        ),
      );
      await raf.flush();
      maybeEmitPackProgress(force: true);
    } finally {
      await raf.close();
    }
    return destZipFile;
  }

  static Future<void> _packIsolateEntry(Map<String, dynamic> args) async {
    final sendPort = args['sendPort'] as SendPort;
    final sourcePaths = (args['sourcePaths'] as List).cast<String>();
    final destZipPath = args['destZipPath'] as String;
    final forceZip64 = args['forceZip64'] == true;
    try {
      await packPathsToZipFile(
        sourcePaths: sourcePaths,
        destZipFile: File(destZipPath),
        forceZip64ForTesting: forceZip64,
        onProgress: (p) {
          sendPort.send({
            'type': 'progress',
            'phase': p.phase,
            'processedBytes': p.processedBytes,
            'totalBytes': p.totalBytes,
            'processedFiles': p.processedFiles,
            'totalFiles': p.totalFiles,
            'speedBytesPerSec': p.speedBytesPerSec,
            if (p.rootStats != null)
              'rootStats': [
                for (final r in p.rootStats!)
                  {
                    'path': r.path,
                    'isDirectory': r.isDirectory,
                    'byteSize': r.byteSize,
                    'fileCount': r.fileCount,
                  },
              ],
          });
        },
      );
      sendPort.send({'type': 'done', 'destZipPath': destZipPath});
    } catch (e) {
      sendPort.send({'type': 'error', 'error': e.toString()});
    }
  }

  /// Packs [sourcePaths] into [destZipFile] off the UI thread in a dedicated background [Isolate]
  /// (falling back to in-isolate execution only inside `FLUTTER_TEST` FakeAsync unless [forceIsolate] is true).
  static Future<File> packPathsToZipFileInIsolate({
    required List<String> sourcePaths,
    required File destZipFile,
    void Function(PeerClipboardArchiveProgress progress)? onProgress,
    void Function(void Function() cancelNow)? onCancelHandle,
    bool forceIsolate = false,
    bool forceZip64ForTesting = false,
  }) async {
    final useWorkerIsolate =
        !kIsWeb &&
        (forceIsolate || !Platform.environment.containsKey('FLUTTER_TEST'));
    if (!useWorkerIsolate) {
      bool cancelled = false;
      onCancelHandle?.call(() {
        cancelled = true;
      });
      return packPathsToZipFile(
        sourcePaths: sourcePaths,
        destZipFile: destZipFile,
        onProgress: onProgress,
        isCancelled: () => cancelled,
        forceZip64ForTesting: forceZip64ForTesting,
      );
    }

    final receivePort = ReceivePort();
    final completer = Completer<File>();
    Isolate? worker;
    bool cancelled = false;

    void cleanup() {
      receivePort.close();
    }

    onCancelHandle?.call(() {
      if (cancelled) return;
      cancelled = true;
      worker?.kill(priority: Isolate.immediate);
      worker = null;
      cleanup();
      unawaited(() async {
        try {
          if (await destZipFile.exists()) {
            await destZipFile.delete();
          }
        } catch (_) {}
      }());
      if (!completer.isCompleted) {
        completer.completeError(StateError('已取消打包传输'));
      }
    });

    receivePort.listen((dynamic msg) {
      if (msg is! Map) return;
      final type = msg['type'];
      if (type == 'progress') {
        List<({String path, bool isDirectory, int byteSize, int fileCount})>?
        parsedRoots;
        final rawRoots = msg['rootStats'];
        if (rawRoots is List) {
          parsedRoots = [
            for (final r in rawRoots)
              if (r is Map)
                (
                  path: (r['path'] ?? '').toString(),
                  isDirectory: r['isDirectory'] == true,
                  byteSize: (r['byteSize'] as num?)?.toInt() ?? 0,
                  fileCount: (r['fileCount'] as num?)?.toInt() ?? 0,
                ),
          ];
        }
        onProgress?.call(
          PeerClipboardArchiveProgress(
            phase: (msg['phase'] ?? 'packing').toString(),
            processedBytes: (msg['processedBytes'] as num?)?.toInt() ?? 0,
            totalBytes: (msg['totalBytes'] as num?)?.toInt() ?? 0,
            processedFiles: (msg['processedFiles'] as num?)?.toInt() ?? 0,
            totalFiles: (msg['totalFiles'] as num?)?.toInt() ?? 0,
            speedBytesPerSec:
                (msg['speedBytesPerSec'] as num?)?.toDouble() ?? 0.0,
            rootStats: parsedRoots,
          ),
        );
      } else if (type == 'done') {
        cleanup();
        if (!completer.isCompleted) {
          completer.complete(destZipFile);
        }
      } else if (type == 'error') {
        cleanup();
        if (!completer.isCompleted) {
          completer.completeError(Exception((msg['error'] ?? '打包失败').toString()));
        }
      }
    });

    try {
      worker = await Isolate.spawn(_packIsolateEntry, {
        'sendPort': receivePort.sendPort,
        'sourcePaths': sourcePaths,
        'destZipPath': destZipFile.path,
        'forceZip64': forceZip64ForTesting,
      });
      if (cancelled) {
        worker?.kill(priority: Isolate.immediate);
        worker = null;
      }
    } catch (e) {
      cleanup();
      if (!completer.isCompleted) {
        completer.completeError(e);
      }
    }

    return completer.future;
  }

  static List<String>? _sanitizeZipSegments(String rawEntryName) {
    final normalized = rawEntryName.replaceAll('\\', '/').trim();
    if (normalized.isEmpty ||
        normalized.startsWith('/') ||
        normalized.contains(':') ||
        normalized.contains('\x00')) {
      return null;
    }
    final segs = <String>[];
    for (final part in normalized.split('/')) {
      final s = part.trim();
      if (s.isEmpty || s == '.') continue;
      if (s == '..') return null; // Block Zip-Slip traversal
      segs.add(s);
    }
    return segs.isEmpty ? null : segs;
  }

  /// Extracts an in-memory `.zip` buffer into [destDir] and returns the extracted top-level local paths.
  static Future<List<String>> extractZipBytesToDirectory({
    required Uint8List zipBytes,
    required Directory destDir,
  }) async {
    if (!await destDir.exists()) {
      await destDir.create(recursive: true);
    }
    final tmpZip = File(
      '${destDir.path}${Platform.pathSeparator}.lg_unpack_${DateTime.now().microsecondsSinceEpoch}.zip',
    );
    try {
      await tmpZip.writeAsBytes(zipBytes, flush: true);
      return await extractZipFileToDirectory(zipFile: tmpZip, destDir: destDir);
    } finally {
      try {
        if (await tmpZip.exists()) {
          await tmpZip.delete();
        }
      } catch (_) {}
    }
  }

  /// Extracts a `.zip` / `ZIP64` file on disk into [destDir] (auto-renaming top-level collisions if any)
  /// and returns the ordered list of extracted top-level file/folder paths.
  static Future<List<String>> extractZipFileToDirectory({
    required File zipFile,
    required Directory destDir,
    void Function(PeerClipboardArchiveProgress progress)? onProgress,
    bool Function()? isCancelled,
  }) async {
    if (!await destDir.exists()) {
      await destDir.create(recursive: true);
    }
    final raf = await zipFile.open(mode: FileMode.read);
    final topLevelRemap = <String, String>{};
    final orderedTopPaths = <String>[];
    final seenTopPaths = <String>{};
    final rawInflate = ZLibCodec(raw: true);

    String resolveUniqueTopSegment(String originalTop, bool isTopOnlyFile) {
      final existing = topLevelRemap[originalTop];
      if (existing != null) return existing;
      var candidateName = originalTop;
      final basePath = '${destDir.path}${Platform.pathSeparator}$candidateName';
      if (File(basePath).existsSync() || Directory(basePath).existsSync()) {
        final dot = isTopOnlyFile ? originalTop.lastIndexOf('.') : -1;
        final stem = dot > 0 ? originalTop.substring(0, dot) : originalTop;
        final ext = dot > 0 ? originalTop.substring(dot) : '';
        for (int i = 1; i < 10000; i++) {
          final next = '${stem}_$i$ext';
          final p = '${destDir.path}${Platform.pathSeparator}$next';
          if (!File(p).existsSync() && !Directory(p).existsSync()) {
            candidateName = next;
            break;
          }
        }
      }
      topLevelRemap[originalTop] = candidateName;
      final fullTopPath =
          '${destDir.path}${Platform.pathSeparator}$candidateName';
      if (seenTopPaths.add(fullTopPath)) {
        orderedTopPaths.add(fullTopPath);
      }
      return candidateName;
    }

    try {
      final fileLen = await raf.length();
      if (fileLen < 22) return const [];
      final tailReadLen = min(fileLen, 65633);
      await raf.setPosition(fileLen - tailReadLen);
      final tailBytes = await raf.read(tailReadLen);
      final tailBd = ByteData.sublistView(tailBytes);

      int eocdPosInTail = -1;
      for (int i = tailBytes.length - 22; i >= 0; i--) {
        if (tailBd.getUint32(i, Endian.little) == 0x06054b50) {
          eocdPosInTail = i;
          break;
        }
      }
      if (eocdPosInTail < 0) {
        throw const FormatException('无效的 ZIP 归档结构 (未找到 EOCD)');
      }

      int cdSize = tailBd.getUint32(eocdPosInTail + 12, Endian.little);
      int cdOffset = tailBd.getUint32(eocdPosInTail + 16, Endian.little);

      // Check for ZIP64 End of Central Directory Locator (20 bytes right before EOCD)
      if (eocdPosInTail >= 20 &&
          tailBd.getUint32(eocdPosInTail - 20, Endian.little) == 0x07064b50) {
        final z64EocdOffset = _getUint64LE(tailBd, eocdPosInTail - 20 + 8);
        if (z64EocdOffset + 56 <= fileLen) {
          await raf.setPosition(z64EocdOffset);
          final z64Bytes = await raf.read(56);
          if (z64Bytes.length == 56) {
            final z64Bd = ByteData.sublistView(z64Bytes);
            if (z64Bd.getUint32(0, Endian.little) == 0x06064b50) {
              cdSize = _getUint64LE(z64Bd, 40);
              cdOffset = _getUint64LE(z64Bd, 48);
            }
          }
        }
      }

      if (cdOffset < 0 || cdSize < 0 || cdOffset + cdSize > fileLen) {
        throw const FormatException('ZIP 中央目录偏移超出范围');
      }

      await raf.setPosition(cdOffset);
      final cdBytes = await raf.read(cdSize);
      final cdBd = ByteData.sublistView(cdBytes);

      final cdEntries =
          <
            ({
              String rawName,
              bool isDir,
              int method,
              int compSize,
              int uncompSize,
              int localOffset,
            })
          >[];

      int totalUncompBytes = 0;
      int totalRegularFiles = 0;
      int pos = 0;
      while (pos + 46 <= cdBytes.length) {
        final sig = cdBd.getUint32(pos, Endian.little);
        if (sig != 0x02014b50) break;
        final method = cdBd.getUint16(pos + 10, Endian.little);
        int compSize = cdBd.getUint32(pos + 20, Endian.little);
        int uncompSize = cdBd.getUint32(pos + 24, Endian.little);
        final nameLen = cdBd.getUint16(pos + 28, Endian.little);
        final extraLen = cdBd.getUint16(pos + 30, Endian.little);
        final commentLen = cdBd.getUint16(pos + 32, Endian.little);
        final extAttr = cdBd.getUint32(pos + 38, Endian.little);
        int localOffset = cdBd.getUint32(pos + 42, Endian.little);
        if (pos + 46 + nameLen + extraLen > cdBytes.length) break;

        if ((uncompSize == _kZip32Max ||
                compSize == _kZip32Max ||
                localOffset == _kZip32Max) &&
            extraLen >= 4) {
          int extCur = pos + 46 + nameLen;
          final extEnd = extCur + extraLen;
          while (extCur + 4 <= extEnd) {
            final headerId = cdBd.getUint16(extCur, Endian.little);
            final blockSize = cdBd.getUint16(extCur + 2, Endian.little);
            extCur += 4;
            if (extCur + blockSize > extEnd) break;
            if (headerId == 0x0001) {
              int fCur = extCur;
              final fEnd = extCur + blockSize;
              if (uncompSize == _kZip32Max && fCur + 8 <= fEnd) {
                uncompSize = _getUint64LE(cdBd, fCur);
                fCur += 8;
              }
              if (compSize == _kZip32Max && fCur + 8 <= fEnd) {
                compSize = _getUint64LE(cdBd, fCur);
                fCur += 8;
              }
              if (localOffset == _kZip32Max && fCur + 8 <= fEnd) {
                localOffset = _getUint64LE(cdBd, fCur);
                fCur += 8;
              }
              break;
            }
            extCur += blockSize;
          }
        }

        final nameSlice = Uint8List.sublistView(
          cdBytes,
          pos + 46,
          pos + 46 + nameLen,
        );
        final rawName = utf8.decode(nameSlice, allowMalformed: true);
        final isDir =
            rawName.endsWith('/') ||
            rawName.endsWith('\\') ||
            ((extAttr & 0x10) != 0);
        if (!isDir) {
          totalRegularFiles++;
          totalUncompBytes += max(0, uncompSize);
        }
        cdEntries.add((
          rawName: rawName,
          isDir: isDir,
          method: method,
          compSize: compSize,
          uncompSize: uncompSize,
          localOffset: localOffset,
        ));
        pos += 46 + nameLen + extraLen + commentLen;
      }

      int extractedBytes = 0;
      int extractedFiles = 0;
      final startedAtMs = DateTime.now().millisecondsSinceEpoch;
      int lastReportMs = 0;
      final createdParentDirs = <String>{};

      void maybeEmitExtractProgress({bool force = false}) {
        if (onProgress == null) return;
        final nowMs = DateTime.now().millisecondsSinceEpoch;
        if (!force && nowMs - lastReportMs < 100) return;
        lastReportMs = nowMs;
        final elapsedSec =
            ((nowMs - startedAtMs) / 1000.0).clamp(0.05, 86400.0);
        onProgress(
          PeerClipboardArchiveProgress(
            phase: 'extracting',
            processedBytes: extractedBytes,
            totalBytes: max(totalUncompBytes, extractedBytes),
            processedFiles: extractedFiles,
            totalFiles: max(totalRegularFiles, extractedFiles),
            speedBytesPerSec: extractedBytes / elapsedSec,
          ),
        );
      }

      maybeEmitExtractProgress(force: true);
      final copyBuf = Uint8List(1024 * 1024); // Reusable 1 MB buffer

      for (final item in cdEntries) {
        if (isCancelled != null && isCancelled()) {
          throw StateError('已取消解压传输');
        }
        final segs = _sanitizeZipSegments(item.rawName);
        if (segs == null) continue;
        if (segs.first == '__MACOSX' || segs.last == '.DS_Store') continue;

        final isTopOnlyFile = segs.length == 1 && !item.isDir;
        final mappedTop = resolveUniqueTopSegment(segs.first, isTopOnlyFile);
        final mappedSegs = <String>[mappedTop, ...segs.skip(1)];
        final targetPath =
            '${destDir.path}${Platform.pathSeparator}${mappedSegs.join(Platform.pathSeparator)}';

        if (item.isDir) {
          if (createdParentDirs.add(targetPath)) {
            final d = Directory(targetPath);
            if (!await d.exists()) {
              await d.create(recursive: true);
            }
          }
          continue;
        }

        if (item.localOffset + 30 > fileLen) continue;
        await raf.setPosition(item.localOffset);
        final lfh = await raf.read(30);
        if (lfh.length < 30) continue;
        final lfhBd = ByteData.sublistView(lfh);
        if (lfhBd.getUint32(0, Endian.little) != 0x04034b50) continue;
        final lfhNameLen = lfhBd.getUint16(26, Endian.little);
        final lfhExtraLen = lfhBd.getUint16(28, Endian.little);
        final dataStart = item.localOffset + 30 + lfhNameLen + lfhExtraLen;
        if (dataStart + item.compSize > fileLen) continue;

        final outFile = File(targetPath);
        final parentPath = outFile.parent.path;
        if (createdParentDirs.add(parentPath)) {
          if (!await outFile.parent.exists()) {
            await outFile.parent.create(recursive: true);
          }
        }

        await raf.setPosition(dataStart);
        if (item.method == 0) {
          final outRaf = await outFile.open(mode: FileMode.writeOnly);
          try {
            int remaining = item.compSize;
            while (remaining > 0) {
              if (isCancelled != null && isCancelled()) {
                throw StateError('已取消解压传输');
              }
              final step = min(remaining, copyBuf.length);
              final n = await raf.readInto(copyBuf, 0, step);
              if (n <= 0) break;
              await outRaf.writeFrom(copyBuf, 0, n);
              remaining -= n;
              extractedBytes += n;
              maybeEmitExtractProgress();
            }
          } finally {
            await outRaf.close();
          }
        } else if (item.method == 8) {
          if (item.compSize <= 8 * 1024 * 1024) {
            final compBytes = await raf.read(item.compSize);
            final inflated = rawInflate.decode(compBytes);
            await outFile.writeAsBytes(inflated, flush: true);
            extractedBytes += inflated.length;
          } else {
            final sink = outFile.openWrite();
            Stream<List<int>> readChunks() async* {
              int remaining = item.compSize;
              while (remaining > 0) {
                if (isCancelled != null && isCancelled()) {
                  throw StateError('已取消解压传输');
                }
                final step = min(remaining, 262144);
                final chunk = await raf.read(step);
                if (chunk.isEmpty) break;
                remaining -= chunk.length;
                yield chunk;
              }
            }

            try {
              await for (final decChunk in readChunks().transform(
                rawInflate.decoder,
              )) {
                sink.add(decChunk);
                extractedBytes += decChunk.length;
                maybeEmitExtractProgress();
              }
              await sink.flush();
            } finally {
              try {
                await sink.close();
              } catch (_) {}
            }
          }
        }
        extractedFiles++;
        maybeEmitExtractProgress();
      }
      maybeEmitExtractProgress(force: true);
    } finally {
      await raf.close();
    }
    return orderedTopPaths;
  }

  static Future<void> _extractIsolateEntry(Map<String, dynamic> args) async {
    final sendPort = args['sendPort'] as SendPort;
    final zipPath = args['zipPath'] as String;
    final destDirPath = args['destDirPath'] as String;
    try {
      final topPaths = await extractZipFileToDirectory(
        zipFile: File(zipPath),
        destDir: Directory(destDirPath),
        onProgress: (p) {
          sendPort.send({
            'type': 'progress',
            'phase': p.phase,
            'processedBytes': p.processedBytes,
            'totalBytes': p.totalBytes,
            'processedFiles': p.processedFiles,
            'totalFiles': p.totalFiles,
            'speedBytesPerSec': p.speedBytesPerSec,
          });
        },
      );
      sendPort.send({'type': 'done', 'topPaths': topPaths});
    } catch (e) {
      sendPort.send({'type': 'error', 'error': e.toString()});
    }
  }

  /// Extracts [zipFile] into [destDir] off the UI thread in a dedicated background [Isolate].
  static Future<List<String>> extractZipFileToDirectoryInIsolate({
    required File zipFile,
    required Directory destDir,
    void Function(PeerClipboardArchiveProgress progress)? onProgress,
    void Function(void Function() cancelNow)? onCancelHandle,
    bool forceIsolate = false,
  }) async {
    final useWorkerIsolate =
        !kIsWeb &&
        (forceIsolate || !Platform.environment.containsKey('FLUTTER_TEST'));
    if (!useWorkerIsolate) {
      bool cancelled = false;
      onCancelHandle?.call(() {
        cancelled = true;
      });
      return extractZipFileToDirectory(
        zipFile: zipFile,
        destDir: destDir,
        onProgress: onProgress,
        isCancelled: () => cancelled,
      );
    }

    final receivePort = ReceivePort();
    final completer = Completer<List<String>>();
    Isolate? worker;
    bool cancelled = false;

    void cleanup() {
      receivePort.close();
    }

    onCancelHandle?.call(() {
      if (cancelled) return;
      cancelled = true;
      worker?.kill(priority: Isolate.immediate);
      worker = null;
      cleanup();
      if (!completer.isCompleted) {
        completer.completeError(StateError('已取消解压传输'));
      }
    });

    receivePort.listen((dynamic msg) {
      if (msg is! Map) return;
      final type = msg['type'];
      if (type == 'progress') {
        onProgress?.call(
          PeerClipboardArchiveProgress(
            phase: (msg['phase'] ?? 'extracting').toString(),
            processedBytes: (msg['processedBytes'] as num?)?.toInt() ?? 0,
            totalBytes: (msg['totalBytes'] as num?)?.toInt() ?? 0,
            processedFiles: (msg['processedFiles'] as num?)?.toInt() ?? 0,
            totalFiles: (msg['totalFiles'] as num?)?.toInt() ?? 0,
            speedBytesPerSec:
                (msg['speedBytesPerSec'] as num?)?.toDouble() ?? 0.0,
          ),
        );
      } else if (type == 'done') {
        cleanup();
        final rawList = (msg['topPaths'] as List?) ?? const [];
        if (!completer.isCompleted) {
          completer.complete(rawList.map((e) => e.toString()).toList());
        }
      } else if (type == 'error') {
        cleanup();
        if (!completer.isCompleted) {
          completer.completeError(Exception((msg['error'] ?? '解压失败').toString()));
        }
      }
    });

    try {
      worker = await Isolate.spawn(_extractIsolateEntry, {
        'sendPort': receivePort.sendPort,
        'zipPath': zipFile.path,
        'destDirPath': destDir.path,
      });
      if (cancelled) {
        worker?.kill(priority: Isolate.immediate);
        worker = null;
      }
    } catch (e) {
      cleanup();
      if (!completer.isCompleted) {
        completer.completeError(e);
      }
    }

    return completer.future;
  }
}

class PeerClipboardFileItem {
  final String name;
  final bool isDirectory;
  final int byteSize;
  final int fileCount;
  final String? localPath;

  const PeerClipboardFileItem({
    required this.name,
    this.isDirectory = false,
    this.byteSize = 0,
    this.fileCount = 1,
    this.localPath,
  });

  bool get existsLocally {
    final p = localPath;
    if (p == null || p.trim().isEmpty) return false;
    try {
      return isDirectory
          ? Directory(p).existsSync()
          : (File(p).existsSync() || Directory(p).existsSync());
    } catch (_) {
      return false;
    }
  }

  PeerClipboardFileItem copyWith({
    String? name,
    bool? isDirectory,
    int? byteSize,
    int? fileCount,
    String? localPath,
  }) {
    return PeerClipboardFileItem(
      name: name ?? this.name,
      isDirectory: isDirectory ?? this.isDirectory,
      byteSize: byteSize ?? this.byteSize,
      fileCount: fileCount ?? this.fileCount,
      localPath: localPath ?? this.localPath,
    );
  }

  Map<String, dynamic> toJson({bool includeLocalPath = true}) => {
    'name': name,
    'isDirectory': isDirectory,
    'byteSize': byteSize,
    'fileCount': fileCount,
    if (includeLocalPath && localPath != null && localPath!.isNotEmpty)
      'localPath': localPath,
  };

  factory PeerClipboardFileItem.fromJson(Map<String, dynamic> json) {
    final isDir = json['isDirectory'] == true;
    return PeerClipboardFileItem(
      name: (json['name'] ?? (isDir ? '文件夹' : '文件')).toString(),
      isDirectory: isDir,
      byteSize: int.tryParse((json['byteSize'] ?? 0).toString()) ?? 0,
      fileCount:
          int.tryParse((json['fileCount'] ?? (isDir ? 0 : 1)).toString()) ??
          (isDir ? 0 : 1),
      localPath: json['localPath']?.toString(),
    );
  }
}

class PeerClipboardEntry {
  final String id;
  final String contentHash;
  final String
  kind; // 'text', 'url', 'stream', 'image', 'file', 'folder', 'files'
  final String text;
  final Uint8List? imageBytes;
  final String? imageFilePath;
  final int imageWidth;
  final int imageHeight;
  final int byteSize;
  final List<PeerClipboardFileItem> fileItems;
  final String
  transferState; // 'ready', 'scanning', 'packing', 'transferring', 'extracting', 'failed', 'cancelled'
  final double transferProgress;
  final String transferPhaseLabel;
  final int transferredBytes;
  final int transferTotalBytes;
  final double transferSpeedBytesPerSec;
  final int processedFiles;
  final int totalFilesToProcess;
  final String? transferId;
  final String? transferError;
  final String sourceDeviceId;
  final String sourceDeviceName;
  final String sourcePlatform;
  final bool isFromRemote;
  final bool isPinned;
  final DateTime createdAt;
  final DateTime updatedAt;
  final List<String> syncedToPeerNames;

  const PeerClipboardEntry({
    required this.id,
    required this.contentHash,
    required this.kind,
    this.text = '',
    this.imageBytes,
    this.imageFilePath,
    this.imageWidth = 0,
    this.imageHeight = 0,
    this.byteSize = 0,
    this.fileItems = const [],
    this.transferState = 'ready',
    this.transferProgress = 1.0,
    this.transferPhaseLabel = '',
    this.transferredBytes = 0,
    this.transferTotalBytes = 0,
    this.transferSpeedBytesPerSec = 0.0,
    this.processedFiles = 0,
    this.totalFilesToProcess = 0,
    this.transferId,
    this.transferError,
    required this.sourceDeviceId,
    required this.sourceDeviceName,
    this.sourcePlatform = '',
    this.isFromRemote = false,
    this.isPinned = false,
    required this.createdAt,
    required this.updatedAt,
    this.syncedToPeerNames = const [],
  });

  bool get isImage => kind == 'image';
  bool get isLink => kind == 'url' || kind == 'stream';
  bool get isStreamLink => kind == 'stream';
  bool get isFile => kind == 'file';
  bool get isFolder => kind == 'folder';
  bool get isMultiFiles => kind == 'files';
  bool get isFileOrFolder =>
      kind == 'file' || kind == 'folder' || kind == 'files';
  bool get hasDirectory =>
      kind == 'folder' || fileItems.any((f) => f.isDirectory);
  bool get isTransferring =>
      transferState == 'scanning' ||
      transferState == 'packing' ||
      transferState == 'transferring' ||
      transferState == 'extracting';

  int get totalFileCount => fileItems.fold<int>(
    0,
    (sum, item) =>
        sum + (item.fileCount > 0 ? item.fileCount : (item.isDirectory ? 0 : 1)),
  );

  String get kindLabel => switch (kind) {
    'folder' => '文件夹',
    'files' => '多文件/目录',
    'file' => '文件',
    'image' => '图片',
    'stream' => '流媒体/磁力',
    'url' => '网页链接',
    _ => '文本',
  };

  int get charCount =>
      text.length <= 32768 ? text.runes.length : text.length;

  String get resolutionLabel =>
      (imageWidth > 0 && imageHeight > 0) ? '$imageWidth×$imageHeight' : '';

  String get formattedSize {
    final sz =
        byteSize > 0
            ? byteSize
            : (imageBytes?.length ??
                (text.length <= 32768 ? utf8.encode(text).length : text.length));
    if (sz < 1024) return '$sz B';
    if (sz < 1024 * 1024) return '${(sz / 1024).toStringAsFixed(1)} KB';
    if (sz < 1024 * 1024 * 1024) {
      return '${(sz / (1024 * 1024)).toStringAsFixed(2)} MB';
    }
    return '${(sz / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }

  List<String> existingLocalPathsSync() {
    if (isFileOrFolder) {
      final out = <String>[];
      for (final f in fileItems) {
        final p = f.localPath?.trim() ?? '';
        if (p.isEmpty) continue;
        try {
          if (File(p).existsSync() || Directory(p).existsSync()) {
            out.add(p);
          }
        } catch (_) {}
      }
      return out;
    }
    if (isImage) {
      final p = imageFilePath?.trim() ?? '';
      if (p.isNotEmpty) {
        try {
          if (File(p).existsSync()) return [p];
        } catch (_) {}
      }
    }
    return const [];
  }

  bool get hasLocalFilesAvailable => existingLocalPathsSync().isNotEmpty;

  Uint8List? resolvePreviewImageBytesSync() {
    if (isImage) return resolveImageBytesSync();
    if (kind == 'file' && fileItems.length == 1 && !fileItems.first.isDirectory) {
      final p = fileItems.first.localPath?.trim() ?? '';
      if (p.isEmpty) return null;
      final lower = p.toLowerCase();
      const imgExts = <String>[
        '.png',
        '.jpg',
        '.jpeg',
        '.gif',
        '.webp',
        '.bmp',
      ];
      if (!imgExts.any(lower.endsWith)) return null;
      try {
        final f = File(p);
        if (f.existsSync() && f.lengthSync() <= 10 * 1024 * 1024) {
          return f.readAsBytesSync();
        }
      } catch (_) {}
    }
    return null;
  }

  static String buildFileItemsSummaryText(List<PeerClipboardFileItem> items) {
    if (items.isEmpty) return '剪贴板文件';
    if (items.length == 1) {
      final single = items.first;
      if (single.isDirectory) {
        return '${single.name} (文件夹 · ${single.fileCount} 个文件)';
      }
      return single.name;
    }
    final dirCount = items.where((e) => e.isDirectory).length;
    final preview = items.take(3).map((e) => e.name).join('、');
    final suffix =
        items.length > 3 ? ' 等 ${items.length} 项' : ' (共 ${items.length} 项)';
    final dirTag = dirCount > 0 ? ' · 含 $dirCount 个文件夹' : '';
    return '$preview$suffix$dirTag';
  }

  static String classifyFileItemsKind(List<PeerClipboardFileItem> items) {
    if (items.length == 1) {
      return items.first.isDirectory ? 'folder' : 'file';
    }
    return 'files';
  }

  /// Path-independent signature of file/folder metadata used to prevent echo loops
  /// when extracted files on a receiving device have a different absolute path.
  static String computeFileItemsSignature(List<PeerClipboardFileItem> items) {
    final parts =
        items
            .map(
              (e) =>
                  '${e.name}|${e.isDirectory ? "D" : "F"}|${e.byteSize}|${e.fileCount}',
            )
            .toList()
          ..sort();
    return 'fsig_${sha256.convert(utf8.encode(parts.join(";;")))}';
  }

  static String computeFileItemsHash(List<PeerClipboardFileItem> items) {
    final parts = <String>[];
    for (final e in items) {
      int mtimeMs = 0;
      final p = e.localPath?.trim() ?? '';
      if (p.isNotEmpty) {
        try {
          final st = FileStat.statSync(p);
          if (st.type != FileSystemEntityType.notFound) {
            mtimeMs = st.modified.millisecondsSinceEpoch ~/ 1000;
          }
        } catch (_) {}
      }
      parts.add(
        '${e.name}|${e.isDirectory ? "D" : "F"}|${e.byteSize}|${e.fileCount}|$mtimeMs',
      );
    }
    parts.sort();
    return 'file_${sha256.convert(utf8.encode(parts.join(";;")))}';
  }

  static String classifyTextKind(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty || trimmed.contains('\n')) return 'text';
    final lower = trimmed.toLowerCase();
    final isUriLike =
        lower.startsWith('http://') ||
        lower.startsWith('https://') ||
        lower.startsWith('magnet:?') ||
        lower.startsWith('rtmp://') ||
        lower.startsWith('rtsp://') ||
        lower.startsWith('mms://') ||
        lower.startsWith('thunder://') ||
        lower.startsWith('ed2k://') ||
        lower.startsWith('lgpeer://');
    if (!isUriLike || trimmed.contains(RegExp(r'\s'))) {
      return 'text';
    }
    if (lower.startsWith('magnet:?') ||
        lower.startsWith('rtmp://') ||
        lower.startsWith('rtsp://') ||
        lower.startsWith('thunder://') ||
        lower.startsWith('ed2k://') ||
        RegExp(
          r'\.(m3u8|mp4|mkv|flv|ts|avi|mov|webm|mp3|flac)(\?|$)',
          caseSensitive: false,
        ).hasMatch(lower)) {
      return 'stream';
    }
    return 'url';
  }

  static String computeTextHash(String raw) {
    final normalized = raw.replaceAll('\r\n', '\n');
    return 'txt_${sha256.convert(utf8.encode(normalized))}';
  }

  static String computeBytesHash(Uint8List bytes) {
    return 'img_${sha256.convert(bytes)}';
  }

  static ({int width, int height})? tryParseImageHeaderDimensions(
    Uint8List bytes,
  ) {
    if (bytes.length < 16) return null;
    // PNG
    if (bytes.length >= 24 &&
        bytes[0] == 0x89 &&
        bytes[1] == 0x50 &&
        bytes[2] == 0x4E &&
        bytes[3] == 0x47) {
      final w =
          (bytes[16] << 24) | (bytes[17] << 16) | (bytes[18] << 8) | bytes[19];
      final h =
          (bytes[20] << 24) | (bytes[21] << 16) | (bytes[22] << 8) | bytes[23];
      if (w > 0 && h > 0) return (width: w, height: h);
    }
    // GIF
    if (bytes[0] == 0x47 && bytes[1] == 0x49 && bytes[2] == 0x46) {
      final w = bytes[6] | (bytes[7] << 8);
      final h = bytes[8] | (bytes[9] << 8);
      if (w > 0 && h > 0) return (width: w, height: h);
    }
    // JPEG SOF markers
    if (bytes[0] == 0xFF && bytes[1] == 0xD8) {
      int i = 2;
      while (i + 9 < bytes.length) {
        if (bytes[i] != 0xFF) {
          i++;
          continue;
        }
        final marker = bytes[i + 1];
        if (marker == 0xFF) {
          i++;
          continue;
        }
        if (marker == 0xD8 || marker == 0xD9 || marker == 0x01 ||
            (marker >= 0xD0 && marker <= 0xD7)) {
          i += 2;
          continue;
        }
        final segLen = (bytes[i + 2] << 8) | bytes[i + 3];
        if (segLen < 2) break;
        if ((marker >= 0xC0 && marker <= 0xC3) ||
            (marker >= 0xC5 && marker <= 0xC7) ||
            (marker >= 0xC9 && marker <= 0xCB) ||
            (marker >= 0xCD && marker <= 0xCF)) {
          final h = (bytes[i + 5] << 8) | bytes[i + 6];
          final w = (bytes[i + 7] << 8) | bytes[i + 8];
          if (w > 0 && h > 0) return (width: w, height: h);
          break;
        }
        i += 2 + segLen;
      }
    }
    return null;
  }

  Uint8List? resolveImageBytesSync() {
    if (imageBytes != null && imageBytes!.isNotEmpty) return imageBytes;
    final path = imageFilePath;
    if (path != null && path.isNotEmpty) {
      try {
        final f = File(path);
        if (f.existsSync()) {
          return f.readAsBytesSync();
        }
      } catch (_) {}
    }
    return null;
  }

  PeerClipboardEntry copyWith({
    String? id,
    String? contentHash,
    String? kind,
    String? text,
    Uint8List? imageBytes,
    String? imageFilePath,
    int? imageWidth,
    int? imageHeight,
    int? byteSize,
    List<PeerClipboardFileItem>? fileItems,
    String? transferState,
    double? transferProgress,
    String? transferPhaseLabel,
    int? transferredBytes,
    int? transferTotalBytes,
    double? transferSpeedBytesPerSec,
    int? processedFiles,
    int? totalFilesToProcess,
    String? transferId,
    String? transferError,
    bool clearTransferError = false,
    String? sourceDeviceId,
    String? sourceDeviceName,
    String? sourcePlatform,
    bool? isFromRemote,
    bool? isPinned,
    DateTime? createdAt,
    DateTime? updatedAt,
    List<String>? syncedToPeerNames,
  }) {
    return PeerClipboardEntry(
      id: id ?? this.id,
      contentHash: contentHash ?? this.contentHash,
      kind: kind ?? this.kind,
      text: text ?? this.text,
      imageBytes: imageBytes ?? this.imageBytes,
      imageFilePath: imageFilePath ?? this.imageFilePath,
      imageWidth: imageWidth ?? this.imageWidth,
      imageHeight: imageHeight ?? this.imageHeight,
      byteSize: byteSize ?? this.byteSize,
      fileItems: fileItems ?? this.fileItems,
      transferState: transferState ?? this.transferState,
      transferProgress: transferProgress ?? this.transferProgress,
      transferPhaseLabel: transferPhaseLabel ?? this.transferPhaseLabel,
      transferredBytes: transferredBytes ?? this.transferredBytes,
      transferTotalBytes: transferTotalBytes ?? this.transferTotalBytes,
      transferSpeedBytesPerSec:
          transferSpeedBytesPerSec ?? this.transferSpeedBytesPerSec,
      processedFiles: processedFiles ?? this.processedFiles,
      totalFilesToProcess: totalFilesToProcess ?? this.totalFilesToProcess,
      transferId: transferId ?? this.transferId,
      transferError:
          clearTransferError ? null : (transferError ?? this.transferError),
      sourceDeviceId: sourceDeviceId ?? this.sourceDeviceId,
      sourceDeviceName: sourceDeviceName ?? this.sourceDeviceName,
      sourcePlatform: sourcePlatform ?? this.sourcePlatform,
      isFromRemote: isFromRemote ?? this.isFromRemote,
      isPinned: isPinned ?? this.isPinned,
      createdAt: createdAt ?? this.createdAt,
      updatedAt: updatedAt ?? this.updatedAt,
      syncedToPeerNames: syncedToPeerNames ?? this.syncedToPeerNames,
    );
  }

  Map<String, dynamic> toJson({
    bool includeInlineImageBase64 = false,
    bool includeLocalFilePaths = true,
  }) {
    final map = <String, dynamic>{
      'id': id,
      'contentHash': contentHash,
      'kind': kind,
      'text': text,
      if (imageFilePath != null && imageFilePath!.isNotEmpty)
        'imageFilePath': imageFilePath,
      'imageWidth': imageWidth,
      'imageHeight': imageHeight,
      'byteSize': byteSize,
      if (fileItems.isNotEmpty)
        'fileItems':
            fileItems
                .map((f) => f.toJson(includeLocalPath: includeLocalFilePaths))
                .toList(),
      if (transferState != 'ready') 'transferState': transferState,
      if (transferState != 'ready') 'transferProgress': transferProgress,
      if (transferPhaseLabel.isNotEmpty)
        'transferPhaseLabel': transferPhaseLabel,
      if (transferTotalBytes > 0) 'transferTotalBytes': transferTotalBytes,
      if (totalFilesToProcess > 0) 'totalFilesToProcess': totalFilesToProcess,
      if (transferId != null && transferId!.isNotEmpty)
        'transferId': transferId,
      if (transferError != null && transferError!.isNotEmpty)
        'transferError': transferError,
      'sourceDeviceId': sourceDeviceId,
      'sourceDeviceName': sourceDeviceName,
      'sourcePlatform': sourcePlatform,
      'isFromRemote': isFromRemote,
      'isPinned': isPinned,
      'createdAtMs': createdAt.millisecondsSinceEpoch,
      'updatedAtMs': updatedAt.millisecondsSinceEpoch,
      if (syncedToPeerNames.isNotEmpty) 'syncedToPeerNames': syncedToPeerNames,
    };
    if (isImage) {
      final hasDiskPath = imageFilePath != null && imageFilePath!.isNotEmpty;
      final bytes = imageBytes;
      if (bytes != null &&
          bytes.isNotEmpty &&
          (includeInlineImageBase64 ||
              (!hasDiskPath && bytes.length <= 256 * 1024))) {
        map['imageBase64'] = base64Encode(bytes);
      }
    }
    return map;
  }

  factory PeerClipboardEntry.fromJson(Map<String, dynamic> json) {
    Uint8List? decodedBytes;
    final b64 = (json['imageBase64'] ?? '').toString().trim();
    if (b64.isNotEmpty) {
      try {
        decodedBytes = base64Decode(b64);
      } catch (_) {}
    }
    final rawItems = json['fileItems'];
    final parsedFileItems = <PeerClipboardFileItem>[
      if (rawItems is List)
        for (final raw in rawItems)
          if (raw is Map)
            PeerClipboardFileItem.fromJson(Map<String, dynamic>.from(raw)),
    ];
    final createdMs =
        int.tryParse((json['createdAtMs'] ?? 0).toString()) ??
        DateTime.now().millisecondsSinceEpoch;
    final updatedMs =
        int.tryParse((json['updatedAtMs'] ?? createdMs).toString()) ??
        createdMs;
    final rawSynced = json['syncedToPeerNames'];
    final synced = <String>[
      if (rawSynced is List)
        for (final e in rawSynced)
          if (e != null && e.toString().trim().isNotEmpty) e.toString().trim(),
    ];
    final rawText = (json['text'] ?? '').toString();
    final kind =
        (json['kind'] ??
                (parsedFileItems.isNotEmpty
                    ? classifyFileItemsKind(parsedFileItems)
                    : classifyTextKind(rawText)))
            .toString();
    final text =
        (rawText.isEmpty && parsedFileItems.isNotEmpty)
            ? buildFileItemsSummaryText(parsedFileItems)
            : rawText;
    final totalItemBytes = parsedFileItems.fold<int>(
      0,
      (sum, f) => sum + f.byteSize,
    );
    return PeerClipboardEntry(
      id: (json['id'] ?? 'clip_$createdMs').toString(),
      contentHash:
          (json['contentHash'] ??
                  (parsedFileItems.isNotEmpty
                      ? computeFileItemsHash(parsedFileItems)
                      : (decodedBytes != null
                          ? computeBytesHash(decodedBytes)
                          : computeTextHash(text))))
              .toString(),
      kind: kind,
      text: text,
      imageBytes: decodedBytes,
      imageFilePath: json['imageFilePath']?.toString(),
      imageWidth: int.tryParse((json['imageWidth'] ?? 0).toString()) ?? 0,
      imageHeight: int.tryParse((json['imageHeight'] ?? 0).toString()) ?? 0,
      byteSize:
          int.tryParse((json['byteSize'] ?? 0).toString()) ??
          (totalItemBytes > 0
              ? totalItemBytes
              : (decodedBytes?.length ?? utf8.encode(text).length)),
      fileItems: parsedFileItems,
      transferState: (json['transferState'] ?? 'ready').toString(),
      transferProgress:
          double.tryParse((json['transferProgress'] ?? 1.0).toString()) ?? 1.0,
      transferPhaseLabel: (json['transferPhaseLabel'] ?? '').toString(),
      transferTotalBytes:
          int.tryParse((json['transferTotalBytes'] ?? 0).toString()) ?? 0,
      totalFilesToProcess:
          int.tryParse((json['totalFilesToProcess'] ?? 0).toString()) ?? 0,
      transferId: json['transferId']?.toString(),
      transferError: json['transferError']?.toString(),
      sourceDeviceId: (json['sourceDeviceId'] ?? '').toString(),
      sourceDeviceName: (json['sourceDeviceName'] ?? '未知设备').toString(),
      sourcePlatform: (json['sourcePlatform'] ?? '').toString(),
      isFromRemote: json['isFromRemote'] == true,
      isPinned: json['isPinned'] == true,
      createdAt: DateTime.fromMillisecondsSinceEpoch(createdMs),
      updatedAt: DateTime.fromMillisecondsSinceEpoch(updatedMs),
      syncedToPeerNames: synced,
    );
  }
}

class PeerFileTransferTask {
  final String id;
  String activeWireId;
  String peerId;
  String peerName;
  final String fileName;
  int totalBytes;
  int transferredBytes;
  double speedBytesPerSec;
  final bool isUpload;
  String status; // 'transferring', 'completed', 'failed', 'cancelled'
  String savedPath;
  String? error;
  final DateTime createdAt;
  bool isCancelled;

  // Source retention for resending failed, cancelled, or completed transfers
  PeerDeviceNode? targetPeerSnapshot;
  String? sourceLocalFilePath;
  Uint8List? sourceRawBytes;
  String? sourceRemoteStreamUrl;
  Map<String, String>? sourceRemoteStreamHeaders;
  int? sourceExpectedBytes;
  PeerSharedFileItem? sourceRemoteSharedItem;
  String? customSaveDirPath;

  PeerFileTransferTask({
    required this.id,
    String? activeWireId,
    required this.peerId,
    required this.peerName,
    required this.fileName,
    required this.totalBytes,
    this.transferredBytes = 0,
    this.speedBytesPerSec = 0,
    required this.isUpload,
    this.status = 'transferring',
    this.savedPath = '',
    this.error,
    required this.createdAt,
    this.isCancelled = false,
    this.targetPeerSnapshot,
    this.sourceLocalFilePath,
    this.sourceRawBytes,
    this.sourceRemoteStreamUrl,
    this.sourceRemoteStreamHeaders,
    this.sourceExpectedBytes,
    this.sourceRemoteSharedItem,
    this.customSaveDirPath,
  }) : activeWireId = activeWireId ?? id;

  double get progress {
    if (status == 'completed') return 1.0;
    if (totalBytes <= 0) return 0.0;
    return (transferredBytes / totalBytes).clamp(0.0, 1.0);
  }

  bool get canResend {
    if (!isUpload) return false;
    if (status != 'failed' &&
        status != 'cancelled' &&
        status != 'completed') {
      return false;
    }
    final localPath = (sourceLocalFilePath ?? savedPath).trim();
    if (localPath.isNotEmpty) return true;
    if (sourceRawBytes != null && sourceRawBytes!.isNotEmpty) return true;
    if (sourceRemoteStreamUrl != null &&
        sourceRemoteStreamUrl!.trim().isNotEmpty) {
      return true;
    }
    return false;
  }
}

class PeerSharedFileItem {
  final String name;
  final String relativePath;
  final int size;
  final DateTime modifiedAt;

  const PeerSharedFileItem({
    required this.name,
    required this.relativePath,
    required this.size,
    required this.modifiedAt,
  });

  bool get isVideo {
    final lower = name.toLowerCase();
    return lower.endsWith('.mp4') ||
        lower.endsWith('.mkv') ||
        lower.endsWith('.mov') ||
        lower.endsWith('.avi') ||
        lower.endsWith('.flv') ||
        lower.endsWith('.ts') ||
        lower.endsWith('.webm') ||
        lower.endsWith('.m4v') ||
        lower.endsWith('.rmvb');
  }

  bool get isAudio {
    final lower = name.toLowerCase();
    return lower.endsWith('.mp3') ||
        lower.endsWith('.flac') ||
        lower.endsWith('.wav') ||
        lower.endsWith('.m4a') ||
        lower.endsWith('.aac') ||
        lower.endsWith('.ogg') ||
        lower.endsWith('.ape');
  }

  bool get isImage {
    final lower = name.toLowerCase();
    return lower.endsWith('.png') ||
        lower.endsWith('.jpg') ||
        lower.endsWith('.jpeg') ||
        lower.endsWith('.gif') ||
        lower.endsWith('.webp') ||
        lower.endsWith('.bmp') ||
        lower.endsWith('.heic');
  }

  factory PeerSharedFileItem.fromJson(Map<String, dynamic> json) {
    return PeerSharedFileItem(
      name: (json['name'] ?? '').toString(),
      relativePath: (json['relativePath'] ?? '').toString(),
      size: int.tryParse((json['size'] ?? 0).toString()) ?? 0,
      modifiedAt: DateTime.fromMillisecondsSinceEpoch(
        int.tryParse((json['modifiedAtMs'] ?? 0).toString()) ??
            DateTime.now().millisecondsSinceEpoch,
      ),
    );
  }

  Map<String, dynamic> toJson() => {
    'name': name,
    'relativePath': relativePath,
    'size': size,
    'modifiedAtMs': modifiedAt.millisecondsSinceEpoch,
  };
}

class _IncomingWanChunkedFile {
  final PeerFileTransferTask task;
  final File targetFile;
  final IOSink sink;
  final int startedAtMs;
  int lastNotifyMs = 0;
  int nextExpectedSeq = 0;
  final Map<int, Uint8List> outOfOrderChunks = {};
  bool pullingViaHttp = false;
  bool finalized = false;

  _IncomingWanChunkedFile({
    required this.task,
    required this.targetFile,
    required this.sink,
    required this.startedAtMs,
  });
}

class _OutgoingWanTransferSync {
  final String wireId;
  final PeerFileTransferTask task;
  bool readyReceived = false;
  bool remotePullingHttp = false;
  bool remotePullCompleted = false;
  bool remoteCompleteConfirmed = false;
  int remoteNextExpectedSeq = 0;
  Set<int> remoteMissingSeqs = <int>{};
  Completer<void>? signalCompleter;

  _OutgoingWanTransferSync({required this.wireId, required this.task});

  void notifySignal() {
    final c = signalCompleter;
    if (c != null && !c.isCompleted) {
      c.complete();
    }
  }
}

class _OutgoingDirectPullEntry {
  final String token;
  final String fileName;
  final int totalBytes;
  final File? fileObj;
  final Uint8List? rawBytes;
  final void Function(int deltaBytes) onChunkSent;

  const _OutgoingDirectPullEntry({
    required this.token,
    required this.fileName,
    required this.totalBytes,
    this.fileObj,
    this.rawBytes,
    required this.onChunkSent,
  });
}

class _FragmentAssemblyBuffer {
  final int total;
  final Map<int, String> parts = {};
  final int createdAtMs = DateTime.now().millisecondsSinceEpoch;

  _FragmentAssemblyBuffer(this.total);
}

class _BinaryFragmentAssemblyBuffer {
  final int innerKind;
  final int total;
  final List<Uint8List?> parts;
  int receivedCount = 0;
  int totalByteLength = 0;
  final int createdAtMs = DateTime.now().millisecondsSinceEpoch;

  _BinaryFragmentAssemblyBuffer({required this.innerKind, required this.total})
    : parts = List<Uint8List?>.filled(total, null);

  Uint8List? addPart(int idx, Uint8List slice) {
    if (idx < 0 || idx >= total || parts[idx] != null) return null;
    parts[idx] = slice;
    receivedCount++;
    totalByteLength += slice.length;
    if (receivedCount < total) return null;
    final assembled = Uint8List(totalByteLength);
    int offset = 0;
    for (int i = 0; i < total; i++) {
      final p = parts[i]!;
      assembled.setRange(offset, offset + p.length, p);
      offset += p.length;
    }
    return assembled;
  }
}

class _P2pUdpPeerSession {
  final String peerId;
  InternetAddress address;
  int port;
  int lastAliveAtMs;
  int rttMs = 35;
  int consecutiveUdpFrameDrops = 0;

  _P2pUdpPeerSession({
    required this.peerId,
    required this.address,
    required this.port,
    required this.lastAliveAtMs,
  });

  bool get isFresh =>
      DateTime.now().millisecondsSinceEpoch - lastAliveAtMs < 24000;
}

class _RemoteWanStreamSubscriber {
  final String viewerDeviceId;
  String mode;
  int maxWidth;
  int quality;
  int fps;
  int displayIndex;
  bool autoSharpen;
  int frameSeq = 0;
  var flow = DesktopStreamFlow();
  bool capturing = false;
  bool pendingImmediate = false;
  bool active = true;
  Timer? nextTimer;
  int lastUpdatedAtMs = DateTime.now().millisecondsSinceEpoch;

  _RemoteWanStreamSubscriber({
    required this.viewerDeviceId,
    required this.mode,
    required this.maxWidth,
    required this.quality,
    required this.fps,
    this.displayIndex = -1,
    this.autoSharpen = true,
  });

  void cancelTimers() {
    active = false;
    nextTimer?.cancel();
    nextTimer = null;
  }
}

class PeerCrossNetworkStreamHandle {
  final String peerId;
  final void Function({
    required String mode,
    required int maxWidth,
    required int quality,
    required int fps,
    required bool autoSharpen,
  })
  updateParams;
  final void Function(int displayIndex)? updateDisplayIndex;
  final void Function() close;

  const PeerCrossNetworkStreamHandle({
    required this.peerId,
    required this.updateParams,
    this.updateDisplayIndex,
    required this.close,
  });
}

/// Service enabling peer-to-peer / cross-client & cross-network (LAN + IPv6 Direct + STUN P2P UDP + WAN Cloud Tunnel):
/// 1. Automatic LAN discovery (UDP broadcast + HTTP probe), Dual-Stack Global IPv6 Direct, STUN NAT Hole-Punching, & Cross-Network Cloud Tunnel
/// 2. Live Desktop & App Screen high-FPS binary streaming (`显示桌面` / `应用画面`) with Motion-Adaptive HQ Still-Frame Sharpening across LAN and WAN
/// 3. Remote Mouse / Touch / Scroll / Keyboard / D-Pad / Media playback control (`远程控制`)
/// 4. High-speed file transfer & remote shared folder browsing/streaming (`传输文件`, via LAN/IPv6 direct or WAN zero-Base64 binary encrypted tunnel)
/// 5. Instant messaging & toast notifications across clients (`发送消息`)
class PeerMeshService extends ChangeNotifier {
  PeerMeshService._();
  static final PeerMeshService instance = PeerMeshService._();

  static const int defaultHttpPort = 18190;
  static const int discoveryUdpPort = 18191;

  static const _prefDeviceIdKey = 'm3u8_peer_device_id_v1';
  static const _prefDeviceNameKey = 'm3u8_peer_device_name_v1';
  static const _prefManualPeersKey = 'm3u8_peer_manual_hosts_v1';
  static const _prefChatHistoryKey = 'm3u8_peer_chat_history_v1';
  static const _prefAllowRemoteControlKey = 'm3u8_peer_allow_control_v1';
  static const _prefAllowDesktopCaptureKey = 'm3u8_peer_allow_desktop_v1';
  static const _prefWanEnabledKey = 'm3u8_peer_wan_enabled_v1';
  static const _prefPairingCodeKey = 'm3u8_peer_wan_pairing_code_v1';
  static const _prefCustomPairingCodeSetKey =
      'm3u8_peer_wan_custom_code_set_v1';
  static const _prefCustomWanBrokerKey = 'm3u8_peer_custom_wan_broker_v1';
  static const _prefCustomReceiveDirKey = 'm3u8_peer_custom_receive_dir_v1';
  static const _prefShareMediaLibraryKey = 'm3u8_peer_share_media_lib_v1';
  static const _prefClipboardAutoSyncKey = 'm3u8_peer_clip_autosync_v1';
  static const _prefClipboardAutoSyncMaxMbKey =
      'm3u8_peer_clip_autosync_max_mb_v1';
  static const _prefClipboardHistoryLimitKey = 'm3u8_peer_clip_limit_v1';
  static const _prefClipboardBlockedPeersKey =
      'm3u8_peer_clip_blocked_peers_v1';
  static const _prefClipboardHistoryJsonKey = 'm3u8_peer_clip_history_v1';
  static const _prefLocalSendEnabledKey = 'm3u8_peer_localsend_enabled_v1';
  static const _prefLocalSendAutoAcceptKey = 'm3u8_peer_localsend_auto_accept_v1';

  /// Inline RPC payload threshold for clipboard file/folder sync (3 MB).
  /// Payloads above this threshold stream automatically over Direct HTTP / WAN File Tunnel.
  static const int inlineClipboardFileThresholdBytes = 3 * 1024 * 1024;

  static const List<String> _wanBrokerUrls = <String>[
    'wss://broker.emqx.io:8084/mqtt',
    'wss://broker.hivemq.com:8884/mqtt',
    'wss://mqtt.eclipseprojects.io:443/mqtt',
    'wss://test.mosquitto.org:8081/mqtt',
    'ws://broker.emqx.io:8083/mqtt',
  ];

  static const List<({String host, int port})> _stunServers = [
    (host: 'stun.qq.com', port: 3478),
    (host: 'stun.miwifi.com', port: 3478),
    (host: 'stun.cloudflare.com', port: 3478),
    (host: 'stun.l.google.com', port: 19302),
  ];

  /// Global RepaintBoundary key attached to the root of the Flutter app in `main.dart`
  /// so any client (iOS, Android, macOS, Windows, Linux, TV) can stream its live app screen
  /// without requiring OS-level Screen Recording permissions.
  final GlobalKey rootRepaintBoundaryKey = GlobalKey(
    debugLabel: 'PeerMeshRootRepaintBoundary',
  );

  bool _initialized = false;
  String _deviceId = '';
  String _deviceName = '';
  String _localIp = '127.0.0.1';
  List<String> _allLocalIps = const ['127.0.0.1'];
  List<String> _globalIpv6Ips = const [];
  String _publicUdpEndpoint = '';
  int _lastStunProbeAtMs = 0;
  int _listenPort = defaultHttpPort;
  bool _allowRemoteControl = true;
  bool _allowDesktopCapture = true;
  bool _localSendEnabled = true;
  bool _localSendAutoAccept = false;
  LocalSendV2Service? _localSendService;
  final Map<String, LocalSendPeer> _localSendPeersById = {};
  final Map<String, PeerFileTransferTask> _incomingLocalSendTasks = {};
  LocalSendIncomingRequest? _pendingLocalSendRequest;
  bool _isPeerScreenActive = false;
  int _unreadMessageCount = 0;

  // Cross-Network (WAN + STUN P2P UDP) State
  bool _wanEnabled = true;
  String _pairingCode = 'LG8888';
  bool _hasCustomPairingCode = false;
  String _customWanBrokerUrl = '';
  WebSocket? _wanWs;
  bool _isWanConnected = false;
  bool _wanConnecting = false;
  int _wanBrokerIndex = 0;
  String _activeWanBroker = '';
  Timer? _wanPingTimer;
  Timer? _wanReconnectTimer;
  final BytesBuilder _mqttRxBuffer = BytesBuilder(copy: false);
  int _mqttPacketIdCounter = 1;
  int _binaryFragGroupCounter = 1;
  int _outgoingFastCtrlSeq = 0;
  final Map<String, int> _incomingFastCtrlSeqBySender = {};
  final Set<String> _recentDiscreteCtrlIds = <String>{};
  final Map<String, Completer<Map<String, dynamic>>> _pendingWanRpcs = {};
  final Map<String, _FragmentAssemblyBuffer> _wanFragBuffers = {};
  final Map<int, _BinaryFragmentAssemblyBuffer> _wanBinaryFragBuffers = {};
  final Map<String, _IncomingWanChunkedFile> _incomingWanFiles = {};
  final Map<String, String> _pendingWanSaveDirs = {};
  final Map<String, _P2pUdpPeerSession> _p2pUdpSessions = {};
  final Map<String, _RemoteWanStreamSubscriber> _wanStreamSubscribers = {};
  final Map<
    String,
    void Function(
      ({
        Uint8List bytes,
        String mode,
        int width,
        int height,
        int seq,
        String transport,
      }),
    )
  >
  _activeViewerWanFrameListeners = {};
  final Map<String, void Function(int rttMs, String transport)>
  _activeViewerWanRttListeners = {};
  final Map<String, void Function(int displayCount, int displayIndex)>
  _activeViewerWanDisplayMetaListeners = {};
  String _customReceiveDirPath = '';
  bool _shareLocalMediaLibrary =
      !kIsWeb && (Platform.isIOS || Platform.isAndroid);

  /// Creates an `HttpClient` dedicated to direct peer-to-peer LAN / IPv6 communication,
  /// explicitly bypassing global `HttpOverrides` / proxy routing so LAN requests
  /// are never hijacked by external proxy servers.
  static HttpClient createDirectPeerHttpClient({
    Duration connectionTimeout = const Duration(seconds: 5),
    Duration idleTimeout = const Duration(seconds: 20),
  }) {
    return HttpClient()
      ..connectionTimeout = connectionTimeout
      ..idleTimeout = idleTimeout
      ..findProxy = ((_) => 'DIRECT')
      ..badCertificateCallback = (_, __, ___) => true;
  }

  HttpServer? _httpServer;
  HttpServer? _httpServerV6;
  RawDatagramSocket? _udpSocket;
  Timer? _announceTimer;
  Timer? _healthCheckTimer;
  Timer? _clipboardWatchTimer;
  bool _clipboardAutoSyncEnabled = true;
  int _clipboardAutoSyncMaxFileMb = 0; // 0 = unlimited (supports large folders out of the box)
  int _clipboardHistoryLimit = 200;
  final Set<String> _clipboardBlockedPeerIds = <String>{};
  final List<PeerClipboardEntry> _clipboardHistory = <PeerClipboardEntry>[];
  final Map<String, int> _suppressedClipboardHashesUntilMs = <String, int>{};
  final Map<
    String,
    ({
      String entryId,
      String archiveKind,
      bool writeToOsClipboard,
      String senderName,
    })
  >
  _pendingIncomingClipboardTransfers = {};
  final Map<String, List<VoidCallback>> _activeClipboardEntryCancels = {};
  final Set<String> _cancelledClipboardEntryIds = {};
  Timer? _persistClipboardDebounceTimer;
  int? _lastClipboardToken;
  String _lastObservedLocalClipboardHash = '';
  bool _isPollingLocalClipboard = false;
  int _unreadRemoteClipboardCount = 0;
  PeerClipboardEntry? _latestRemoteClipboardToast;
  int _activeClipboardDropViewCount = 0;
  bool _isClipboardDragHovering = false;

  @visibleForTesting
  Future<({String? text, Uint8List? imageBytes, String? imageName})?> Function()?
  customClipboardReaderForTesting;

  @visibleForTesting
  Future<void> Function({String? text, Uint8List? imageBytes})?
  customClipboardWriterForTesting;

  @visibleForTesting
  Future<
    List<
      ({String name, String path, bool isDirectory, int size, int fileCount})
    >
  >
  Function()?
  customClipboardFilesReaderForTesting;

  @visibleForTesting
  Future<void> Function(List<String> paths)?
  customClipboardFilesWriterForTesting;
  final HttpClient _httpClient = createDirectPeerHttpClient(
    connectionTimeout: const Duration(seconds: 5),
    idleTimeout: const Duration(seconds: 15),
  );

  final Map<String, PeerDeviceNode> _peers = {};
  final List<String> _peerDiscoveryOrder = [];
  final Set<String> _manualHostPorts = {};
  final List<PeerChatMessage> _messages = [];
  final List<PeerFileTransferTask> _transfers = [];
  final List<PeerChatMessage> _pendingToastMessages = [];
  final Map<String, VoidCallback> _activeTransferAborters = {};
  final Set<String> _cancelledIncomingWireIds = {};
  final Map<String, _OutgoingWanTransferSync> _outgoingWanSyncs = {};
  final Map<String, _OutgoingDirectPullEntry> _outgoingDirectPullEntries = {};
  final List<Completer<bool>> _wanConnectWaiters = [];

  // Global app-wide drag-and-drop & send-file window jump state
  bool _isGlobalFileDragHovering = false;
  int? _pendingRequestedWorkspaceTab;
  final List<PeerDroppedFileItem> _pendingDroppedFiles = [];
  int _dropBatchGeneration = 0;
  bool _dropRequiresTargetPicker = false;

  // Callbacks wired from AppState / MainShell
  ApiClient? Function()? getServerApi;
  void Function(PeerChatMessage msg)? onIncomingToastNotification;
  void Function(String msgId)? onDismissToastNotification;
  int Function()? getActiveTabIndex;
  String Function()? getActiveTabName;
  String Function()? getNowPlayingTitle;
  bool Function()? getIsPlaying;
  bool Function()? getIsTvMode;
  void Function(int tabIndex)? onRemoteSelectTab;
  void Function(String action, Map<String, dynamic> payload)?
  onRemoteCommandReceived;

  // Virtual cursor state for in-app screen stream overlay
  Offset? _lastRemoteCursorNormalized;
  DateTime? _lastRemoteCursorAt;
  int _pointerIdCounter = 900;

  // Incoming mouse move/drag coalescing state (prevents event queue lag)
  bool _isInjectingMouse = false;
  Map<String, dynamic>? _pendingMouseMovePayload;

  // Persistent Windows Desktop Capture & Input Worker Process
  Process? _winDaemonProc;
  Future<Process?>? _winDaemonStarting;
  int _winDaemonReqSeq = 0;
  final Map<String, Completer<String>> _winDaemonPending = {};

  // Cached Linux display geometry (avoids spawning extra xdotool process per mouse move)
  int _cachedLinuxDisplayWidth = 1920;
  int _cachedLinuxDisplayHeight = 1080;
  int _cachedLinuxGeomAtMs = 0;

  /// Encodes a captured screen frame into a zero-Base64 binary WebSocket packet:
  /// 16-byte header: `[0..3] = 'LGF1'`, `[4] = flags (bit0: desktop, bit1: png)`,
  /// `[5] = low nibble: displayCount (1..15), high nibble: displayIndex+1 (0 => -1 all)`,
  /// `[6..7] = seq (u16 BE)`, `[8..9] = width (u16 BE)`, `[10..11] = height (u16 BE)`,
  /// `[12..13] = sentAtLowMs (u16 BE)`, `[14..15] = 0`, followed by raw image bytes.
  static Uint8List encodeBinaryScreenFrame({
    required Uint8List imageBytes,
    required String actualMode,
    required String mimeType,
    required int width,
    required int height,
    required int seq,
    int? sentAtMs,
    int displayCount = 1,
    int displayIndex = -1,
  }) {
    final out = Uint8List(16 + imageBytes.length);
    out[0] = 0x4C; // 'L'
    out[1] = 0x47; // 'G'
    out[2] = 0x46; // 'F'
    out[3] = 0x31; // '1'
    int flags = 0;
    if (actualMode == 'desktop') flags |= 0x01;
    if (mimeType.contains('png')) flags |= 0x02;
    out[4] = flags;
    final dispCntNibble = displayCount.clamp(1, 15) & 0x0F;
    final dispIdxNibble =
        displayIndex < 0 ? 0 : ((displayIndex + 1).clamp(1, 15) & 0x0F);
    out[5] = (dispIdxNibble << 4) | dispCntNibble;
    final s = seq & 0xFFFF;
    out[6] = (s >> 8) & 0xFF;
    out[7] = s & 0xFF;
    final w = width.clamp(1, 65535);
    out[8] = (w >> 8) & 0xFF;
    out[9] = w & 0xFF;
    final h = height.clamp(1, 65535);
    out[10] = (h >> 8) & 0xFF;
    out[11] = h & 0xFF;
    final ts = (sentAtMs ?? DateTime.now().millisecondsSinceEpoch) & 0xFFFF;
    out[12] = (ts >> 8) & 0xFF;
    out[13] = ts & 0xFF;
    out[14] = 0;
    out[15] = 0;
    out.setRange(16, 16 + imageBytes.length, imageBytes);
    return out;
  }

  /// Decodes a binary `'LGF1'` WebSocket screen frame in O(1) without copying the payload.
  static ({
    Uint8List bytes,
    String mode,
    String mimeType,
    int width,
    int height,
    int seq,
    int sentAtLowMs,
    int displayCount,
    int displayIndex,
  })?
  tryDecodeBinaryScreenFrame(Uint8List packet) {
    if (packet.length <= 16) return null;
    if (packet[0] != 0x4C ||
        packet[1] != 0x47 ||
        packet[2] != 0x46 ||
        packet[3] != 0x31) {
      return null;
    }
    final flags = packet[4];
    final mode = (flags & 0x01) != 0 ? 'desktop' : 'app';
    final mimeType = (flags & 0x02) != 0 ? 'image/png' : 'image/jpeg';
    final rawDispMeta = packet[5];
    final rawDispCnt = rawDispMeta & 0x0F;
    final rawDispIdx = (rawDispMeta >> 4) & 0x0F;
    final displayCount = rawDispCnt > 0 ? rawDispCnt : 1;
    final displayIndex = rawDispIdx > 0 ? (rawDispIdx - 1) : -1;
    final seq = (packet[6] << 8) | packet[7];
    final width = (packet[8] << 8) | packet[9];
    final height = (packet[10] << 8) | packet[11];
    final sentAtLowMs = (packet[12] << 8) | packet[13];
    return (
      bytes: Uint8List.sublistView(packet, 16),
      mode: mode,
      mimeType: mimeType,
      width: width > 0 ? width : 1280,
      height: height > 0 ? height : 720,
      seq: seq,
      sentAtLowMs: sentAtLowMs,
      displayCount: displayCount,
      displayIndex: displayIndex,
    );
  }

  /// Fast strided FNV-1a digest (~256 samples + length) to detect unchanged static frames in <0.03ms.
  static int computeFastFrameDigest(Uint8List bytes) {
    final len = bytes.length;
    int hash = 0x811c9dc5 ^ len;
    if (len == 0) return hash;
    final step = max(1, len ~/ 256);
    for (int i = 0; i < len; i += step) {
      hash ^= bytes[i];
      hash = (hash * 0x01000193) & 0x7FFFFFFF;
    }
    hash ^= bytes[len - 1];
    return (hash * 0x01000193) & 0x7FFFFFFF;
  }

  String get deviceId => _deviceId;
  String get deviceName => _deviceName;
  String get localIp => _localIp;
  List<String> get allLocalIps => _allLocalIps;
  List<String> get globalIpv6Ips => _globalIpv6Ips;
  String get publicUdpEndpoint => _publicUdpEndpoint;
  int get listenPort => _listenPort;
  String get localEndpoint => '$_localIp:$_listenPort';
  String get localHttpUrl => 'http://$_localIp:$_listenPort';
  bool get isRunning => _httpServer != null;
  bool get allowRemoteControl => _allowRemoteControl;
  bool get allowDesktopCapture => _allowDesktopCapture;
  bool get wanEnabled => _wanEnabled;
  String get pairingCode => _pairingCode;
  String get customWanBrokerUrl => _customWanBrokerUrl;
  bool get isWanConnected => _isWanConnected;
  String get activeWanBroker => _activeWanBroker;
  int get unreadMessageCount => _unreadMessageCount;
  String get customReceiveDirPath => _customReceiveDirPath;
  bool get shareLocalMediaLibrary => _shareLocalMediaLibrary;

  /// Formats an IPv4, IPv6, or domain host safely for HTTP/WS URLs.
  static String formatHostForUri(String rawHost) {
    final clean = rawHost.trim().replaceAll('[', '').replaceAll(']', '');
    return clean.contains(':') ? '[$clean]' : clean;
  }

  /// Generates a 1-click shareable Cross-Network Invite Token (`lgpeer://...`)
  /// containing the pairing room code, device metadata, Global IPv6 / LAN / STUN endpoints,
  /// and optional custom relay broker so another device on any network can connect immediately.
  String buildCrossNetworkInviteCode() {
    final endpoints = <String>[
      for (final v6 in _globalIpv6Ips) '[$v6]:$_listenPort',
      for (final ip in _allLocalIps)
        if (!ip.contains(':') && ip != '127.0.0.1') '$ip:$_listenPort',
    ];
    final payload = <String, dynamic>{
      'v': 1,
      'code': _pairingCode,
      'id': _deviceId,
      'name': _deviceName,
      'plat': currentPlatformName,
      'port': _listenPort,
      if (endpoints.isNotEmpty) 'eps': endpoints.take(6).toList(),
      if (_publicUdpEndpoint.isNotEmpty) 'udp': _publicUdpEndpoint,
      if (_customWanBrokerUrl.isNotEmpty) 'broker': _customWanBrokerUrl,
    };
    final b64 = base64UrlEncode(
      utf8.encode(jsonEncode(payload)),
    ).replaceAll('=', '');
    return 'lgpeer://$b64';
  }

  /// Parses a `lgpeer://...` Cross-Network Invite Token.
  static Map<String, dynamic>? parseCrossNetworkInviteCode(String rawInput) {
    var clean = rawInput.trim();
    if (!clean.toLowerCase().startsWith('lgpeer://')) return null;
    clean = clean.substring('lgpeer://'.length).trim();
    if (clean.isEmpty) return null;
    try {
      final padded =
          clean.length % 4 == 0
              ? clean
              : clean.padRight(clean.length + (4 - clean.length % 4), '=');
      final jsonStr = utf8.decode(base64Url.decode(padded));
      final decoded = jsonDecode(jsonStr);
      if (decoded is Map<String, dynamic>) {
        return decoded;
      }
      if (decoded is Map) {
        return Map<String, dynamic>.from(decoded);
      }
    } catch (_) {}
    return null;
  }

  Offset? get lastRemoteCursorNormalized {
    if (_lastRemoteCursorNormalized == null || _lastRemoteCursorAt == null) {
      return null;
    }
    if (DateTime.now().difference(_lastRemoteCursorAt!).inSeconds > 6) {
      return null;
    }
    return _lastRemoteCursorNormalized;
  }

  List<PeerDeviceNode> get peers {
    final list = _peers.values.toList();
    list.sort((a, b) {
      final idxA = _peerDiscoveryOrder.indexOf(a.deviceId);
      final idxB = _peerDiscoveryOrder.indexOf(b.deviceId);
      if (idxA >= 0 && idxB >= 0 && idxA != idxB) {
        return idxA.compareTo(idxB);
      }
      if (idxA >= 0 && idxB < 0) return -1;
      if (idxB >= 0 && idxA < 0) return 1;
      return a.deviceId.compareTo(b.deviceId);
    });
    return list;
  }

  @visibleForTesting
  void upsertPeerForTesting(PeerDeviceNode node) {
    _upsertPeerNode(node, forceNotify: true);
  }

  @visibleForTesting
  void removePeerForTesting(String deviceId) {
    _peers.remove(deviceId);
    _peerDiscoveryOrder.remove(deviceId);
    notifyListeners();
  }

  void _upsertPeerNode(PeerDeviceNode node, {bool forceNotify = false}) {
    if (node.deviceId.isEmpty || node.deviceId == _deviceId) return;
    final existing = _peers[node.deviceId];
    if (!_peerDiscoveryOrder.contains(node.deviceId)) {
      _peerDiscoveryOrder.add(node.deviceId);
    }
    _peers[node.deviceId] = node;
    final visibleChanged =
        existing == null ||
        forceNotify ||
        existing.isOnline != node.isOnline ||
        existing.deviceName != node.deviceName ||
        existing.platform != node.platform ||
        existing.host != node.host ||
        existing.port != node.port ||
        existing.scheme != node.scheme ||
        existing.directPathType != node.directPathType ||
        existing.isLanReachable != node.isLanReachable ||
        existing.isManual != node.isManual ||
        existing.isTv != node.isTv ||
        existing.activeTabName != node.activeTabName ||
        existing.nowPlayingTitle != node.nowPlayingTitle ||
        existing.isPlaying != node.isPlaying;
    if (visibleChanged) {
      notifyListeners();
    }
    final becameOnline = (existing == null || !existing.isOnline) && node.isOnline;
    if (becameOnline &&
        _initialized &&
        !_localSendPeersById.containsKey(node.deviceId) &&
        TerminalHostSyncService.instance.autoSyncEnabled) {
      _scheduleTerminalHostSyncDebounced();
    }
  }

  List<PeerChatMessage> get messages => List.unmodifiable(_messages);
  List<PeerFileTransferTask> get transfers => List.unmodifiable(_transfers);
  List<PeerChatMessage> get pendingToastMessages =>
      List.unmodifiable(_pendingToastMessages);
  bool get isGlobalFileDragHovering => _isGlobalFileDragHovering;
  List<PeerDroppedFileItem> get pendingDroppedFiles =>
      List.unmodifiable(_pendingDroppedFiles);
  int get dropBatchGeneration => _dropBatchGeneration;
  bool get dropRequiresTargetPicker => _dropRequiresTargetPicker;

  void setGlobalFileDragHovering(bool active) {
    if (_isGlobalFileDragHovering == active) return;
    _isGlobalFileDragHovering = active;
    notifyListeners();
  }

  /// Requests switching to `设备互联 -> 文件互传` (`workspaceTab == 2`) and stages
  /// any globally dropped files for immediate sending or peer selection.
  void requestOpenFileTransferWindow({
    List<PeerDroppedFileItem> droppedFiles = const [],
    bool requireTargetPicker = false,
  }) {
    _isGlobalFileDragHovering = false;
    _pendingRequestedWorkspaceTab = 2;
    _dropRequiresTargetPicker = requireTargetPicker;
    if (droppedFiles.isNotEmpty) {
      _pendingDroppedFiles.addAll(droppedFiles);
      _dropBatchGeneration++;
    }
    notifyListeners();
  }

  int? consumeRequestedWorkspaceTab() {
    final tab = _pendingRequestedWorkspaceTab;
    _pendingRequestedWorkspaceTab = null;
    return tab;
  }

  List<PeerDroppedFileItem> takePendingDroppedFiles() {
    if (_pendingDroppedFiles.isEmpty) return const [];
    final copy = List<PeerDroppedFileItem>.from(_pendingDroppedFiles);
    _pendingDroppedFiles.clear();
    _dropRequiresTargetPicker = false;
    notifyListeners();
    return copy;
  }

  void clearPendingDroppedFiles() {
    if (_pendingDroppedFiles.isEmpty && !_dropRequiresTargetPicker) return;
    _pendingDroppedFiles.clear();
    _dropRequiresTargetPicker = false;
    notifyListeners();
  }

  void removePendingDroppedFileAt(int index) {
    if (index < 0 || index >= _pendingDroppedFiles.length) return;
    _pendingDroppedFiles.removeAt(index);
    notifyListeners();
  }

  @visibleForTesting
  void debugUpsertPeerForTest(PeerDeviceNode node) {
    _upsertPeerNode(node, forceNotify: true);
  }

  @visibleForTesting
  void debugResetTransfersAndDropsForTest() {
    for (final aborter in _activeTransferAborters.values.toList()) {
      try {
        aborter();
      } catch (_) {}
    }
    _activeTransferAborters.clear();
    _transfers.clear();
    _peers.clear();
    _peerDiscoveryOrder.clear();
    _pendingDroppedFiles.clear();
    _pendingRequestedWorkspaceTab = null;
    _isGlobalFileDragHovering = false;
    _dropRequiresTargetPicker = false;
    notifyListeners();
  }

  String get currentPlatformName {
    if (kIsWeb) return 'web';
    if (Platform.isMacOS) return 'macos';
    if (Platform.isIOS) return 'ios';
    if (Platform.isAndroid) return 'android';
    if (Platform.isWindows) return 'windows';
    if (Platform.isLinux) return 'linux';
    return 'unknown';
  }

  bool get supportsNativeDesktopCapture {
    if (kIsWeb) return false;
    return Platform.isMacOS ||
        Platform.isWindows ||
        Platform.isLinux ||
        Platform.isAndroid;
  }

  /// Derives a deterministic 6-character pairing code from the user's connected
  /// server URL & password so all devices logged into the same account/server
  /// automatically share the same cross-network pairing room without manual setup.
  static String deriveDefaultPairingCode({
    required String serverBaseUrl,
    required String serverSecret,
  }) {
    final cleanUrl = serverBaseUrl.trim().toLowerCase().replaceFirst(
      RegExp(r'/+$'),
      '',
    );
    final seed = 'liuguang_wan_room_v1|$cleanUrl|${serverSecret.trim()}';
    final digest = sha256.convert(utf8.encode(seed)).toString().toUpperCase();
    return 'LG-${digest.substring(0, 6)}';
  }

  Future<void> syncDefaultPairingCodeFromServer({
    required String serverBaseUrl,
    required String serverSecret,
  }) async {
    if (_hasCustomPairingCode) return;
    final derived = deriveDefaultPairingCode(
      serverBaseUrl: serverBaseUrl,
      serverSecret: serverSecret,
    );
    if (derived != _pairingCode) {
      _pairingCode = derived;
      notifyListeners();
      if (_initialized &&
          _wanEnabled &&
          !(Platform.environment.containsKey('FLUTTER_TEST'))) {
        await _reconnectWanBus();
      }
    }
  }

  Future<void> setPairingCode(String newCode) async {
    final clean = newCode.trim().toUpperCase();
    if (clean.isEmpty) return;
    _pairingCode = clean;
    _hasCustomPairingCode = true;
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_prefPairingCodeKey, _pairingCode);
      await prefs.setBool(_prefCustomPairingCodeSetKey, true);
    } catch (_) {}
    if (_wanEnabled && !(Platform.environment.containsKey('FLUTTER_TEST'))) {
      await _reconnectWanBus();
    }
  }

  Future<void> resetPairingCodeToAccountDefault({
    required String serverBaseUrl,
    required String serverSecret,
  }) async {
    _hasCustomPairingCode = false;
    _pairingCode = deriveDefaultPairingCode(
      serverBaseUrl: serverBaseUrl,
      serverSecret: serverSecret,
    );
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_prefPairingCodeKey);
      await prefs.setBool(_prefCustomPairingCodeSetKey, false);
    } catch (_) {}
    if (_wanEnabled && !(Platform.environment.containsKey('FLUTTER_TEST'))) {
      await _reconnectWanBus();
    }
  }

  Future<void> setWanEnabled(bool enabled) async {
    if (_wanEnabled == enabled) return;
    _wanEnabled = enabled;
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_prefWanEnabledKey, enabled);
    } catch (_) {}
    if (enabled) {
      if (!(Platform.environment.containsKey('FLUTTER_TEST'))) {
        unawaited(_connectWanBus());
      }
    } else {
      await _disconnectWanBus();
    }
  }

  Future<void> setCustomWanBrokerUrl(String rawUrl) async {
    var clean = rawUrl.trim();
    if (clean.isNotEmpty &&
        !clean.startsWith('ws://') &&
        !clean.startsWith('wss://')) {
      clean = 'wss://$clean';
    }
    if (clean == _customWanBrokerUrl) return;
    _customWanBrokerUrl = clean;
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      if (clean.isEmpty) {
        await prefs.remove(_prefCustomWanBrokerKey);
      } else {
        await prefs.setString(_prefCustomWanBrokerKey, clean);
      }
    } catch (_) {}
    if (_wanEnabled && !(Platform.environment.containsKey('FLUTTER_TEST'))) {
      await _reconnectWanBus();
    }
  }

  Future<void> ensureInitialized() async {
    if (_initialized) return;
    _initialized = true;

    try {
      final prefs = await SharedPreferences.getInstance();
      _deviceId = (prefs.getString(_prefDeviceIdKey) ?? '').trim();
      if (_deviceId.isEmpty) {
        final rand = Random.secure();
        final hex =
            List.generate(12, (_) => rand.nextInt(16).toRadixString(16)).join();
        _deviceId = 'peer_${DateTime.now().millisecondsSinceEpoch}_$hex';
        await prefs.setString(_prefDeviceIdKey, _deviceId);
      }

      _deviceName = (prefs.getString(_prefDeviceNameKey) ?? '').trim();
      if (_deviceName.isEmpty) {
        _deviceName = _buildDefaultDeviceName();
        await prefs.setString(_prefDeviceNameKey, _deviceName);
      }

      _allowRemoteControl = prefs.getBool(_prefAllowRemoteControlKey) ?? true;
      _allowDesktopCapture = prefs.getBool(_prefAllowDesktopCaptureKey) ?? true;
      _localSendEnabled = prefs.getBool(_prefLocalSendEnabledKey) ?? true;
      _localSendAutoAccept =
          prefs.getBool(_prefLocalSendAutoAcceptKey) ?? false;
      _wanEnabled = prefs.getBool(_prefWanEnabledKey) ?? true;
      _hasCustomPairingCode =
          prefs.getBool(_prefCustomPairingCodeSetKey) ?? false;
      final savedCode = (prefs.getString(_prefPairingCodeKey) ?? '').trim();
      if (_hasCustomPairingCode && savedCode.isNotEmpty) {
        _pairingCode = savedCode;
      }
      _customWanBrokerUrl =
          (prefs.getString(_prefCustomWanBrokerKey) ?? '').trim();
      _customReceiveDirPath =
          (prefs.getString(_prefCustomReceiveDirKey) ?? '').trim();
      final defaultShareMediaLib =
          !kIsWeb && (Platform.isIOS || Platform.isAndroid);
      _shareLocalMediaLibrary =
          prefs.getBool(_prefShareMediaLibraryKey) ?? defaultShareMediaLib;

      final savedManual = prefs.getStringList(_prefManualPeersKey) ?? const [];
      _manualHostPorts.addAll(savedManual.where((e) => e.trim().isNotEmpty));

      final savedChats = prefs.getString(_prefChatHistoryKey) ?? '';
      if (savedChats.isNotEmpty) {
        try {
          final decoded = jsonDecode(savedChats);
          if (decoded is List) {
            for (final item in decoded) {
              if (item is Map<String, dynamic>) {
                _messages.add(PeerChatMessage.fromJson(item));
              } else if (item is Map) {
                _messages.add(
                  PeerChatMessage.fromJson(Map<String, dynamic>.from(item)),
                );
              }
            }
          }
        } catch (_) {}
      }

      _clipboardAutoSyncEnabled =
          prefs.getBool(_prefClipboardAutoSyncKey) ?? true;
      _clipboardAutoSyncMaxFileMb =
          prefs.getInt(_prefClipboardAutoSyncMaxMbKey) ?? 0;
      _clipboardHistoryLimit =
          (prefs.getInt(_prefClipboardHistoryLimitKey) ?? 200).clamp(20, 1000);
      final blockedList =
          prefs.getStringList(_prefClipboardBlockedPeersKey) ?? const [];
      _clipboardBlockedPeerIds
        ..clear()
        ..addAll(blockedList.where((e) => e.trim().isNotEmpty));
      final savedClipJson =
          prefs.getString(_prefClipboardHistoryJsonKey) ?? '';
      if (savedClipJson.isNotEmpty) {
        try {
          final decodedClips = jsonDecode(savedClipJson);
          if (decodedClips is List) {
            _clipboardHistory.clear();
            for (final raw in decodedClips) {
              PeerClipboardEntry? restored;
              if (raw is Map<String, dynamic>) {
                restored = PeerClipboardEntry.fromJson(raw);
              } else if (raw is Map) {
                restored = PeerClipboardEntry.fromJson(
                  Map<String, dynamic>.from(raw),
                );
              }
              if (restored != null) {
                if (restored.isTransferring) {
                  final hasReadyLocal = restored.existingLocalPathsSync().isNotEmpty;
                  restored = restored.copyWith(
                    transferState: hasReadyLocal ? 'ready' : 'failed',
                    transferProgress: hasReadyLocal ? 1.0 : 0.0,
                    transferPhaseLabel: '',
                    transferError: hasReadyLocal ? null : '上次传输在应用退出时中断',
                    clearTransferError: hasReadyLocal,
                  );
                }
                _clipboardHistory.add(restored);
              }
            }
          }
        } catch (_) {}
      }
    } catch (_) {
      if (_deviceId.isEmpty) {
        _deviceId = 'peer_${DateTime.now().millisecondsSinceEpoch}';
      }
      if (_deviceName.isEmpty) {
        _deviceName = _buildDefaultDeviceName();
      }
    }

    final isFlutterTest =
        !kIsWeb && Platform.environment.containsKey('FLUTTER_TEST');
    if (isFlutterTest) {
      notifyListeners();
      return;
    }

    final detected = await _detectAllLocalAddresses();
    _allLocalIps =
        detected.ipv4s.isEmpty ? const ['127.0.0.1'] : detected.ipv4s;
    _globalIpv6Ips = detected.globalIpv6s;
    _localIp = _allLocalIps.first;
    await _startHttpServer();
    await _startUdpDiscovery();
    unawaited(_discoverStunPublicEndpoint());
    if (_wanEnabled) {
      unawaited(_connectWanBus());
    }

    _announceTimer?.cancel();
    _announceTimer = Timer.periodic(
      const Duration(seconds: 4),
      (_) => unawaited(_broadcastPresence()),
    );
    _healthCheckTimer?.cancel();
    _healthCheckTimer = Timer.periodic(
      const Duration(seconds: 7),
      (_) => unawaited(_probeKnownPeers()),
    );
    _startClipboardMonitorTimer();

    unawaited(_broadcastPresence());
    unawaited(_probeKnownPeers());
    if (_localSendEnabled) {
      unawaited(_startLocalSendEngine());
    }
    notifyListeners();
  }

  // ===========================================================================
  // LocalSend v2.1 Bridge (Compatible with nekodrop & official LocalSend apps)
  // ===========================================================================

  bool get localSendEnabled => _localSendEnabled;
  bool get localSendAutoAccept => _localSendAutoAccept;
  bool get isLocalSendRunning => _localSendService?.isRunning ?? false;
  bool get isLocalSendHttps => _localSendService?.isHttps ?? false;
  int get localSendPort => _localSendService?.port ?? 0;
  String get localSendFingerprint => _localSendService?.shortFingerprint ?? '';
  String? get localSendLastError => _localSendService?.lastError;
  LocalSendIncomingRequest? get pendingLocalSendRequest =>
      _pendingLocalSendRequest;

  LocalSendV2Service _ensureLocalSendService() {
    final existing = _localSendService;
    if (existing != null) return existing;
    final svc = LocalSendV2Service(
      alias: _deviceName.isEmpty ? _buildDefaultDeviceName() : _deviceName,
      deviceModel: switch (currentPlatformName) {
        'macos' => 'macOS',
        'ios' => 'iPhone/iPad',
        'android' => (getIsTvMode?.call() == true) ? 'Android TV' : 'Android',
        'windows' => 'Windows',
        'linux' => 'Linux',
        _ => 'Computer',
      },
      deviceType: switch (currentPlatformName) {
        'ios' => 'mobile',
        'android' => (getIsTvMode?.call() == true) ? 'desktop' : 'mobile',
        _ => 'desktop',
      },
      resolveReceiveDir: getPeerDownloadsDirectory,
    );
    svc.updateProfile(
      discoverable: _localSendEnabled,
      autoAccept: _localSendAutoAccept,
    );
    svc.onPeerUpsert = (lsPeer) {
      _localSendPeersById[lsPeer.id] = lsPeer;
      _upsertPeerNode(
        PeerDeviceNode(
          deviceId: lsPeer.id,
          deviceName: lsPeer.alias,
          platform: lsPeer.platformHint,
          host: lsPeer.host,
          port: lsPeer.port,
          scheme: lsPeer.scheme,
          activeTabName: lsPeer.deviceModel,
          lastSeenAt: lsPeer.lastSeenAt,
          isLanReachable: true,
          directPathType: 'localsend',
          supportsDesktopCapture: false,
        ),
      );
    };
    svc.onPeerExpired = (peerId) {
      _localSendPeersById.remove(peerId);
      if (_peers.remove(peerId) != null) {
        _peerDiscoveryOrder.remove(peerId);
        notifyListeners();
      }
    };
    svc.onIncomingRequest = (req) {
      _pendingLocalSendRequest = req;
      notifyListeners();
    };
    svc.onIncomingRequestCleared = (reqId) {
      if (_pendingLocalSendRequest?.requestId == reqId) {
        _pendingLocalSendRequest = null;
        notifyListeners();
      }
    };
    svc.onIncomingFileStarted = (
      requestId,
      fileName,
      totalBytes,
      senderName,
      peerId,
    ) {
      final taskId = 'ls_in_${requestId}_$fileName';
      final task = PeerFileTransferTask(
        id: taskId,
        activeWireId: requestId,
        peerId: peerId ?? requestId,
        peerName: senderName,
        fileName: fileName,
        totalBytes: totalBytes,
        isUpload: false,
        status: 'transferring',
        createdAt: DateTime.now(),
      );
      _incomingLocalSendTasks[taskId] = task;
      _activeTransferAborters[taskId] = () {
        svc.respondIncomingRequest(requestId, accept: false);
      };
      _transfers.insert(0, task);
      notifyListeners();
    };
    svc.onIncomingFileProgress = (
      requestId,
      fileName,
      transferredBytes,
      totalBytes,
      speed,
    ) {
      final taskId = 'ls_in_${requestId}_$fileName';
      final task = _incomingLocalSendTasks[taskId];
      if (task == null) return;
      task.transferredBytes = transferredBytes;
      task.totalBytes = totalBytes;
      task.speedBytesPerSec = speed;
      notifyListeners();
    };
    svc.onIncomingFileCompleted = (
      requestId,
      fileName,
      savedPath,
      totalBytes,
      senderName,
      peerId,
    ) {
      final taskId = 'ls_in_${requestId}_$fileName';
      _activeTransferAborters.remove(taskId);
      var task = _incomingLocalSendTasks.remove(taskId);
      if (task == null) {
        task = PeerFileTransferTask(
          id: taskId,
          activeWireId: requestId,
          peerId: peerId ?? requestId,
          peerName: senderName,
          fileName: fileName,
          totalBytes: totalBytes,
          transferredBytes: totalBytes,
          isUpload: false,
          status: 'completed',
          savedPath: savedPath,
          createdAt: DateTime.now(),
        );
        _transfers.insert(0, task);
      } else {
        task.transferredBytes = totalBytes;
        task.savedPath = savedPath;
        task.speedBytesPerSec = 0;
        task.status = 'completed';
      }
      notifyListeners();
    };
    svc.onIncomingSessionFailed = (requestId, reason) {
      final matching =
          _incomingLocalSendTasks.entries
              .where((e) => e.value.activeWireId == requestId)
              .toList();
      for (final entry in matching) {
        _activeTransferAborters.remove(entry.key);
        final task = _incomingLocalSendTasks.remove(entry.key);
        if (task != null && task.status == 'transferring') {
          task.status =
              reason == 'cancelled' || reason == 'declined'
                  ? 'cancelled'
                  : 'failed';
          task.error =
              reason == 'cancelled' || reason == 'declined' ? null : reason;
          task.speedBytesPerSec = 0;
        }
      }
      if (matching.isNotEmpty) notifyListeners();
    };
    svc.onStatusChanged = notifyListeners;
    _localSendService = svc;
    return svc;
  }

  Future<void> _startLocalSendEngine() async {
    final isFlutterTest =
        !kIsWeb && Platform.environment.containsKey('FLUTTER_TEST');
    if (isFlutterTest) return;
    final svc = _ensureLocalSendService();
    await svc.start();
    notifyListeners();
  }

  Future<void> setLocalSendEnabled(bool enabled) async {
    if (_localSendEnabled == enabled &&
        (!enabled || isLocalSendRunning)) {
      return;
    }
    _localSendEnabled = enabled;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_prefLocalSendEnabledKey, enabled);
    } catch (_) {}
    if (enabled) {
      await _startLocalSendEngine();
    } else {
      await _localSendService?.stop();
    }
    notifyListeners();
  }

  Future<void> setLocalSendAutoAccept(bool autoAccept) async {
    _localSendAutoAccept = autoAccept;
    _localSendService?.updateProfile(autoAccept: autoAccept);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_prefLocalSendAutoAcceptKey, autoAccept);
    } catch (_) {}
    notifyListeners();
  }

  void respondLocalSendRequest(String requestId, {required bool accept}) {
    _localSendService?.respondIncomingRequest(requestId, accept: accept);
    if (_pendingLocalSendRequest?.requestId == requestId) {
      _pendingLocalSendRequest = null;
      notifyListeners();
    }
  }

  Future<void> refreshLocalSendDiscovery() async {
    if (!_localSendEnabled) return;
    final svc = _ensureLocalSendService();
    if (!svc.isRunning) {
      await _startLocalSendEngine();
    }
    await svc.broadcastAnnouncement(announce: true);
  }

  Future<PeerDeviceNode?> probeLocalSendPeer(
    String host, {
    int port = kLocalSendDefaultPort,
  }) async {
    if (!_localSendEnabled) {
      await setLocalSendEnabled(true);
    }
    final svc = _ensureLocalSendService();
    final lsPeer = await svc.probeAndRegisterPeer(host, port: port);
    if (lsPeer == null) return null;
    return _peers[lsPeer.id];
  }

  @visibleForTesting
  void attachLocalSendServiceForTesting(LocalSendV2Service service) {
    _localSendService = service;
    _localSendEnabled = true;
    service.onPeerUpsert = (lsPeer) {
      _localSendPeersById[lsPeer.id] = lsPeer;
      _upsertPeerNode(
        PeerDeviceNode(
          deviceId: lsPeer.id,
          deviceName: lsPeer.alias,
          platform: lsPeer.platformHint,
          host: lsPeer.host,
          port: lsPeer.port,
          scheme: lsPeer.scheme,
          activeTabName: lsPeer.deviceModel,
          lastSeenAt: lsPeer.lastSeenAt,
          isLanReachable: true,
          directPathType: 'localsend',
          supportsDesktopCapture: false,
        ),
      );
    };
    service.onPeerExpired = (peerId) {
      _localSendPeersById.remove(peerId);
      if (_peers.remove(peerId) != null) {
        _peerDiscoveryOrder.remove(peerId);
        notifyListeners();
      }
    };
    service.onIncomingRequest = (req) {
      _pendingLocalSendRequest = req;
      notifyListeners();
    };
    service.onIncomingRequestCleared = (reqId) {
      if (_pendingLocalSendRequest?.requestId == reqId) {
        _pendingLocalSendRequest = null;
        notifyListeners();
      }
    };
  }

  String _buildDefaultDeviceName() {
    String host = '';
    try {
      host = Platform.localHostname.trim();
      if (host.endsWith('.local')) {
        host = host.substring(0, host.length - 6);
      }
    } catch (_) {}
    final plat = switch (currentPlatformName) {
      'macos' => 'Mac',
      'ios' => 'iPhone/iPad',
      'android' => (getIsTvMode?.call() == true) ? 'Android TV' : 'Android',
      'windows' => 'Windows PC',
      'linux' => 'Linux PC',
      _ => '流光终端',
    };
    if (host.isNotEmpty && host.toLowerCase() != 'localhost') {
      return '$host ($plat)';
    }
    return '流光客户端 ($plat)';
  }

  void setPeerScreenActive(bool active) {
    _isPeerScreenActive = active;
    if (active && _unreadMessageCount > 0) {
      final ids = _pendingToastMessages.map((m) => m.id).toList();
      _unreadMessageCount = 0;
      _pendingToastMessages.clear();
      for (final id in ids) {
        onDismissToastNotification?.call(id);
      }
      notifyListeners();
    }
  }

  void dismissToastMessage(String messageId) {
    _pendingToastMessages.removeWhere((m) => m.id == messageId);
    onDismissToastNotification?.call(messageId);
    notifyListeners();
  }

  void dismissAllToastMessages() {
    if (_pendingToastMessages.isEmpty) return;
    final ids = _pendingToastMessages.map((m) => m.id).toList();
    _pendingToastMessages.clear();
    for (final id in ids) {
      onDismissToastNotification?.call(id);
    }
    notifyListeners();
  }

  Future<void> setDeviceName(String newName) async {
    final clean = newName.trim();
    if (clean.isEmpty || clean == _deviceName) return;
    _deviceName = clean;
    _localSendService?.updateProfile(alias: _deviceName);
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_prefDeviceNameKey, _deviceName);
    } catch (_) {}
    unawaited(_broadcastPresence());
  }

  Future<void> setAllowRemoteControl(bool allow) async {
    if (_allowRemoteControl == allow) return;
    _allowRemoteControl = allow;
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_prefAllowRemoteControlKey, allow);
    } catch (_) {}
  }

  Future<void> setAllowDesktopCapture(bool allow) async {
    if (_allowDesktopCapture == allow) return;
    _allowDesktopCapture = allow;
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_prefAllowDesktopCaptureKey, allow);
    } catch (_) {}
  }

  // ===========================================================================
  // Cross-Network (WAN) Encrypted MQTT-over-WebSocket Cloud Tunnel
  // ===========================================================================

  String get _wanRoomTopicHash {
    return sha256
        .convert(utf8.encode('liuguang_wan_topic_v1:$_pairingCode'))
        .toString()
        .substring(0, 20);
  }

  Uint8List get _wanEncryptionKeyBytes {
    return Uint8List.fromList(
      sha256
          .convert(utf8.encode('liuguang_wan_aes_key_v1:$_pairingCode'))
          .bytes,
    );
  }

  String get _wanBroadcastTopic => 'liuguang/mesh/$_wanRoomTopicHash/broadcast';
  String get _wanMyInboxTopic =>
      'liuguang/mesh/$_wanRoomTopicHash/peer/$_deviceId';
  String _wanPeerInboxTopic(String targetDeviceId) =>
      'liuguang/mesh/$_wanRoomTopicHash/peer/$targetDeviceId';

  /// Encrypts a UTF-8 JSON string using a SHA-256 CTR keystream + 4-byte HMAC tag.
  static Uint8List encryptWanPayload(String jsonText, Uint8List key32) {
    final plain = utf8.encode(jsonText);
    final rand = Random.secure();
    final nonce = Uint8List.fromList(
      List<int>.generate(8, (_) => rand.nextInt(256)),
    );
    final cipher = Uint8List(plain.length);
    int offset = 0;
    int blockIdx = 0;
    while (offset < plain.length) {
      final blockSeed =
          BytesBuilder(copy: false)
            ..add(key32)
            ..add(nonce)
            ..add([
              (blockIdx >> 24) & 0xFF,
              (blockIdx >> 16) & 0xFF,
              (blockIdx >> 8) & 0xFF,
              blockIdx & 0xFF,
            ]);
      final ks = sha256.convert(blockSeed.takeBytes()).bytes;
      final n = min(ks.length, plain.length - offset);
      for (int i = 0; i < n; i++) {
        cipher[offset + i] = plain[offset + i] ^ ks[i];
      }
      offset += n;
      blockIdx++;
    }
    final macInput =
        BytesBuilder(copy: false)
          ..add(key32)
          ..add(nonce)
          ..add(cipher);
    final tag = sha256.convert(macInput.takeBytes()).bytes.sublist(0, 4);
    final out =
        BytesBuilder(copy: false)
          ..add(nonce)
          ..add(tag)
          ..add(cipher);
    return out.takeBytes();
  }

  /// Decrypts and authenticates an encrypted WAN packet. Returns null if tampered or wrong key.
  static String? decryptWanPayload(Uint8List packet, Uint8List key32) {
    if (packet.length < 12) return null;
    final nonce = Uint8List.sublistView(packet, 0, 8);
    final tag = Uint8List.sublistView(packet, 8, 12);
    final cipher = Uint8List.sublistView(packet, 12);
    final macInput =
        BytesBuilder(copy: false)
          ..add(key32)
          ..add(nonce)
          ..add(cipher);
    final expectedTag = sha256.convert(macInput.takeBytes()).bytes;
    for (int i = 0; i < 4; i++) {
      if (tag[i] != expectedTag[i]) return null;
    }
    final plain = Uint8List(cipher.length);
    int offset = 0;
    int blockIdx = 0;
    while (offset < cipher.length) {
      final blockSeed =
          BytesBuilder(copy: false)
            ..add(key32)
            ..add(nonce)
            ..add([
              (blockIdx >> 24) & 0xFF,
              (blockIdx >> 16) & 0xFF,
              (blockIdx >> 8) & 0xFF,
              blockIdx & 0xFF,
            ]);
      final ks = sha256.convert(blockSeed.takeBytes()).bytes;
      final n = min(ks.length, cipher.length - offset);
      for (int i = 0; i < n; i++) {
        plain[offset + i] = cipher[offset + i] ^ ks[i];
      }
      offset += n;
      blockIdx++;
    }
    return utf8.decode(plain, allowMalformed: true);
  }

  static int _rotl32(int x, int n) =>
      ((x << n) & 0xFFFFFFFF) | ((x & 0xFFFFFFFF) >>> (32 - n));

  static void _chachaQuarterRound(Uint32List s, int a, int b, int c, int d) {
    s[a] = (s[a] + s[b]) & 0xFFFFFFFF;
    s[d] = _rotl32(s[d] ^ s[a], 16);
    s[c] = (s[c] + s[d]) & 0xFFFFFFFF;
    s[b] = _rotl32(s[b] ^ s[c], 12);
    s[a] = (s[a] + s[b]) & 0xFFFFFFFF;
    s[d] = _rotl32(s[d] ^ s[a], 8);
    s[c] = (s[c] + s[d]) & 0xFFFFFFFF;
    s[b] = _rotl32(s[b] ^ s[c], 7);
  }

  /// Zero-heap-allocation RFC 7539 ChaCha20 XOR stream cipher (~0.3ms for an 80KB HD frame).
  static Uint8List _chacha20CryptBytes(
    Uint8List input,
    Uint8List key32,
    Uint8List nonce12,
  ) {
    final out = Uint8List(input.length);
    if (input.isEmpty) return out;
    final baseState = Uint32List(16);
    final work = Uint32List(16);
    final blockBytes = Uint8List(64);
    final blockBd = ByteData.sublistView(blockBytes);

    baseState[0] = 0x61707865;
    baseState[1] = 0x3320646e;
    baseState[2] = 0x79622d32;
    baseState[3] = 0x6b206574;
    final keyBd = ByteData.sublistView(key32);
    for (int i = 0; i < 8; i++) {
      baseState[4 + i] = keyBd.getUint32(i * 4, Endian.little);
    }
    final nonceBd = ByteData.sublistView(nonce12);
    baseState[13] = nonceBd.getUint32(0, Endian.little);
    baseState[14] = nonceBd.getUint32(4, Endian.little);
    baseState[15] = nonceBd.getUint32(8, Endian.little);

    int counter = 1;
    final totalLen = input.length;
    for (int offset = 0; offset < totalLen; offset += 64) {
      baseState[12] = counter & 0xFFFFFFFF;
      counter++;
      for (int i = 0; i < 16; i++) {
        work[i] = baseState[i];
      }
      for (int r = 0; r < 10; r++) {
        _chachaQuarterRound(work, 0, 4, 8, 12);
        _chachaQuarterRound(work, 1, 5, 9, 13);
        _chachaQuarterRound(work, 2, 6, 10, 14);
        _chachaQuarterRound(work, 3, 7, 11, 15);
        _chachaQuarterRound(work, 0, 5, 10, 15);
        _chachaQuarterRound(work, 1, 6, 11, 12);
        _chachaQuarterRound(work, 2, 7, 8, 13);
        _chachaQuarterRound(work, 3, 4, 9, 14);
      }
      for (int i = 0; i < 16; i++) {
        blockBd.setUint32(
          i * 4,
          (work[i] + baseState[i]) & 0xFFFFFFFF,
          Endian.little,
        );
      }
      final rem = min(64, totalLen - offset);
      for (int i = 0; i < rem; i++) {
        out[offset + i] = input[offset + i] ^ blockBytes[i];
      }
    }
    return out;
  }

  /// High-speed zero-Base64 binary encrypted packet (`LGW2`):
  /// `[0..3] = 'LGW2'`, `[4] = payloadKind`, `[5..16] = nonce12`, `[17..24] = sha256Tag8`, `[25..] = chacha20Cipher`.
  /// Compatible across all Flutter platforms and Apple TV tvOS Swift.
  static Uint8List encryptWanBinary(
    Uint8List plainBytes,
    Uint8List key32, {
    int payloadKind = 0x01,
  }) {
    final rand = Random.secure();
    final nonce = Uint8List(12);
    for (int i = 0; i < 12; i++) {
      nonce[i] = rand.nextInt(256);
    }
    final cipher = _chacha20CryptBytes(plainBytes, key32, nonce);
    final macBuf = Uint8List(32 + 1 + 12 + cipher.length);
    macBuf.setRange(0, 32, key32);
    macBuf[32] = payloadKind & 0xFF;
    macBuf.setRange(33, 45, nonce);
    macBuf.setRange(45, 45 + cipher.length, cipher);
    final tagFull = sha256.convert(macBuf).bytes;

    final out = Uint8List(25 + cipher.length);
    out[0] = 0x4C; // 'L'
    out[1] = 0x47; // 'G'
    out[2] = 0x57; // 'W'
    out[3] = 0x32; // '2'
    out[4] = payloadKind & 0xFF;
    out.setRange(5, 17, nonce);
    out.setRange(17, 25, tagFull);
    out.setRange(25, 25 + cipher.length, cipher);
    return out;
  }

  /// Decrypts and authenticates an `LGW2` binary encrypted packet in <0.45ms.
  static ({int kind, Uint8List bytes})? decryptWanBinary(
    Uint8List packet,
    Uint8List key32,
  ) {
    if (packet.length < 25) return null;
    if (packet[0] != 0x4C ||
        packet[1] != 0x47 ||
        packet[2] != 0x57 ||
        packet[3] != 0x32) {
      return null;
    }
    final kind = packet[4];
    final nonce = Uint8List.sublistView(packet, 5, 17);
    final tag = Uint8List.sublistView(packet, 17, 25);
    final cipher = Uint8List.sublistView(packet, 25);

    final macBuf = Uint8List(32 + 1 + 12 + cipher.length);
    macBuf.setRange(0, 32, key32);
    macBuf[32] = kind;
    macBuf.setRange(33, 45, nonce);
    macBuf.setRange(45, 45 + cipher.length, cipher);
    final expectedTag = sha256.convert(macBuf).bytes;
    int diff = 0;
    for (int i = 0; i < 8; i++) {
      diff |= (tag[i] ^ expectedTag[i]);
    }
    if (diff != 0) return null;
    return (kind: kind, bytes: _chacha20CryptBytes(cipher, key32, nonce));
  }

  Future<void> _reconnectWanBus() async {
    await _disconnectWanBus();
    if (_wanEnabled) {
      await _connectWanBus();
    }
  }

  Future<void> _disconnectWanBus() async {
    _wanReconnectTimer?.cancel();
    _wanReconnectTimer = null;
    _wanPingTimer?.cancel();
    _wanPingTimer = null;
    for (final sub in _wanStreamSubscribers.values) {
      sub.cancelTimers();
    }
    _wanStreamSubscribers.clear();
    _isWanConnected = false;
    _activeWanBroker = '';
    final ws = _wanWs;
    _wanWs = null;
    _mqttRxBuffer.clear();
    if (ws != null) {
      try {
        await ws.close();
      } catch (_) {}
    }
    notifyListeners();
  }

  List<String> get _effectiveWanBrokerCandidates {
    if (_customWanBrokerUrl.trim().isNotEmpty) {
      return <String>[_customWanBrokerUrl.trim(), ..._wanBrokerUrls];
    }
    // Keep EMQX WSS (8084) & WS (8083) paired first so devices across different networks
    // deterministically join the same primary broker cluster before falling back
    return const <String>[
      'wss://broker.emqx.io:8084/mqtt',
      'ws://broker.emqx.io:8083/mqtt',
      'wss://broker.hivemq.com:8884/mqtt',
      'wss://mqtt.eclipseprojects.io:443/mqtt',
      'wss://test.mosquitto.org:8081/mqtt',
    ];
  }

  Future<void> _connectWanBus() async {
    final isFlutterTest =
        !kIsWeb && Platform.environment.containsKey('FLUTTER_TEST');
    if (kIsWeb ||
        isFlutterTest ||
        !_wanEnabled ||
        _wanConnecting ||
        _isWanConnected) {
      return;
    }
    _wanConnecting = true;
    try {
      final brokers = _effectiveWanBrokerCandidates;
      for (int attempt = 0; attempt < brokers.length; attempt++) {
        if (!_wanEnabled) break;
        final idx =
            _customWanBrokerUrl.isNotEmpty
                ? attempt
                : ((_wanBrokerIndex + attempt) % brokers.length);
        final url = brokers[idx];
        try {
          final ws = await WebSocket.connect(
            url,
            protocols: const ['mqtt'],
          ).timeout(const Duration(milliseconds: 3800));
          _wanBrokerIndex = idx;
          _wanWs = ws;
          _activeWanBroker = Uri.parse(url).host;
          _mqttRxBuffer.clear();

          ws.listen(
            _onWanWsData,
            onDone: _onWanWsDisconnected,
            onError: (_) => _onWanWsDisconnected(),
            cancelOnError: false,
          );

          final clientId =
              'lg_${_deviceId.replaceAll(RegExp(r'[^a-zA-Z0-9]'), '')}_${Random().nextInt(9999)}';
          ws.add(_buildMqttConnectPacket(clientId));
          return;
        } catch (_) {}
      }
      _scheduleWanReconnect();
    } finally {
      _wanConnecting = false;
    }
  }

  void _onWanWsDisconnected() {
    _wanPingTimer?.cancel();
    _wanPingTimer = null;
    final wasConnected = _isWanConnected;
    _isWanConnected = false;
    _wanWs = null;
    _mqttRxBuffer.clear();
    if (wasConnected) {
      notifyListeners();
    }
    if (_wanEnabled) {
      final candidates = _effectiveWanBrokerCandidates;
      _wanBrokerIndex = (_wanBrokerIndex + 1) % max(1, candidates.length);
      _scheduleWanReconnect();
    }
  }

  void _scheduleWanReconnect() {
    _wanReconnectTimer?.cancel();
    if (!_wanEnabled) return;
    _wanReconnectTimer = Timer(
      const Duration(seconds: 4),
      () => unawaited(_connectWanBus()),
    );
  }

  void _onWanWsData(dynamic data) {
    List<int>? chunk;
    if (data is Uint8List) {
      chunk = data;
    } else if (data is List<int>) {
      chunk = data;
    } else if (data is String) {
      chunk = utf8.encode(data);
    }
    if (chunk == null || chunk.isEmpty) return;
    _mqttRxBuffer.add(chunk);
    _processMqttRxBuffer();
  }

  void _processMqttRxBuffer() {
    var bytes = _mqttRxBuffer.takeBytes();
    int cursor = 0;
    while (cursor < bytes.length) {
      if (bytes.length - cursor < 2) break;
      final headerByte = bytes[cursor];
      final packetType = (headerByte >> 4) & 0x0F;

      // Decode MQTT variable-length Remaining Length
      int multiplier = 1;
      int remainingLength = 0;
      int lenCursor = cursor + 1;
      bool lenComplete = false;
      while (lenCursor < bytes.length) {
        final encodedByte = bytes[lenCursor++];
        remainingLength += (encodedByte & 127) * multiplier;
        if ((encodedByte & 128) == 0) {
          lenComplete = true;
          break;
        }
        multiplier *= 128;
        if (multiplier > 128 * 128 * 128) {
          // Malformed packet; reset buffer
          return;
        }
      }
      if (!lenComplete) break;
      final packetEnd = lenCursor + remainingLength;
      if (bytes.length < packetEnd) break;

      final body = Uint8List.sublistView(bytes, lenCursor, packetEnd);
      cursor = packetEnd;

      if (packetType == 2) {
        // CONNACK
        _isWanConnected = true;
        if (_wanConnectWaiters.isNotEmpty) {
          for (final w in _wanConnectWaiters) {
            if (!w.isCompleted) w.complete(true);
          }
          _wanConnectWaiters.clear();
        }
        notifyListeners();
        final ws = _wanWs;
        if (ws != null) {
          ws.add(
            _buildMqttSubscribePacket(++_mqttPacketIdCounter, [
              _wanBroadcastTopic,
              _wanMyInboxTopic,
            ]),
          );
        }
        _wanPingTimer?.cancel();
        _wanPingTimer = Timer.periodic(const Duration(seconds: 22), (_) {
          final active = _wanWs;
          if (active != null && active.readyState == WebSocket.open) {
            active.add(Uint8List.fromList(const [0xC0, 0x00]));
          }
        });
        unawaited(_broadcastPresence(requestReply: true));
      } else if (packetType == 3) {
        // PUBLISH
        if (body.length >= 2) {
          final topicLen = (body[0] << 8) | body[1];
          int payloadStart = 2 + topicLen;
          final qos = (headerByte >> 1) & 0x03;
          if (qos > 0) {
            payloadStart += 2;
          }
          if (payloadStart <= body.length) {
            final payloadBytes = Uint8List.sublistView(body, payloadStart);
            _handleIncomingWanEncryptedBytes(payloadBytes);
          }
        }
      }
    }
    if (cursor < bytes.length) {
      _mqttRxBuffer.add(Uint8List.sublistView(bytes, cursor));
    }
  }

  static Uint8List _encodeMqttRemainingLength(int length) {
    final out = <int>[];
    var x = length;
    do {
      var encodedByte = x % 128;
      x = x ~/ 128;
      if (x > 0) {
        encodedByte |= 128;
      }
      out.add(encodedByte);
    } while (x > 0);
    return Uint8List.fromList(out);
  }

  static Uint8List _encodeMqttUtf8String(String s) {
    final utf8Bytes = utf8.encode(s);
    final out = BytesBuilder(copy: false);
    out.add([(utf8Bytes.length >> 8) & 0xFF, utf8Bytes.length & 0xFF]);
    out.add(utf8Bytes);
    return out.takeBytes();
  }

  static Uint8List _buildMqttConnectPacket(
    String clientId, {
    int keepAliveSec = 45,
  }) {
    final body = BytesBuilder(copy: false);
    body.add(_encodeMqttUtf8String('MQTT'));
    body.add(const [0x04]); // Protocol Level 4 (MQTT 3.1.1)
    body.add(const [0x02]); // Clean Session
    body.add([(keepAliveSec >> 8) & 0xFF, keepAliveSec & 0xFF]);
    body.add(_encodeMqttUtf8String(clientId));
    final bodyBytes = body.takeBytes();
    final packet = BytesBuilder(copy: false);
    packet.add(const [0x10]);
    packet.add(_encodeMqttRemainingLength(bodyBytes.length));
    packet.add(bodyBytes);
    return packet.takeBytes();
  }

  static Uint8List _buildMqttSubscribePacket(
    int packetId,
    List<String> topics,
  ) {
    final body = BytesBuilder(copy: false);
    body.add([(packetId >> 8) & 0xFF, packetId & 0xFF]);
    for (final t in topics) {
      body.add(_encodeMqttUtf8String(t));
      body.add(const [0x00]); // QoS 0
    }
    final bodyBytes = body.takeBytes();
    final packet = BytesBuilder(copy: false);
    packet.add(const [0x82]);
    packet.add(_encodeMqttRemainingLength(bodyBytes.length));
    packet.add(bodyBytes);
    return packet.takeBytes();
  }

  static Uint8List _buildMqttPublishPacket(
    String topic,
    Uint8List payloadBytes,
  ) {
    final body = BytesBuilder(copy: false);
    body.add(_encodeMqttUtf8String(topic));
    body.add(payloadBytes);
    final bodyBytes = body.takeBytes();
    final packet = BytesBuilder(copy: false);
    packet.add(const [0x30]); // PUBLISH QoS 0
    packet.add(_encodeMqttRemainingLength(bodyBytes.length));
    packet.add(bodyBytes);
    return packet.takeBytes();
  }

  void _publishWanJson(String topic, Map<String, dynamic> map) {
    final ws = _wanWs;
    if (ws == null || !_isWanConnected || ws.readyState != WebSocket.open) {
      return;
    }
    final jsonBytes = Uint8List.fromList(utf8.encode(jsonEncode(map)));
    _publishWanBinary(topic, jsonBytes, payloadKind: 0x01);
  }

  /// Publishes a raw binary payload over the encrypted WAN MQTT bus using `LGW2` ChaCha20
  /// with zero-Base64 binary fragmentation (`maxChunkBytes = 22000`).
  void _publishWanBinary(
    String topic,
    Uint8List plainBytes, {
    required int payloadKind,
    int maxChunkBytes = 22000,
  }) {
    final ws = _wanWs;
    if (ws == null || !_isWanConnected || ws.readyState != WebSocket.open) {
      return;
    }
    final key = _wanEncryptionKeyBytes;
    if (plainBytes.length <= maxChunkBytes) {
      final encrypted = encryptWanBinary(
        plainBytes,
        key,
        payloadKind: payloadKind,
      );
      ws.add(_buildMqttPublishPacket(topic, encrypted));
      return;
    }
    final groupId = (++_binaryFragGroupCounter) & 0x7FFFFFFF;
    final total = (plainBytes.length + maxChunkBytes - 1) ~/ maxChunkBytes;
    for (int i = 0; i < total; i++) {
      final start = i * maxChunkBytes;
      final end = min(start + maxChunkBytes, plainBytes.length);
      final sliceLen = end - start;
      final fragPlain = Uint8List(10 + sliceLen);
      fragPlain[0] = payloadKind & 0xFF;
      fragPlain[1] = 0;
      fragPlain[2] = (groupId >> 24) & 0xFF;
      fragPlain[3] = (groupId >> 16) & 0xFF;
      fragPlain[4] = (groupId >> 8) & 0xFF;
      fragPlain[5] = groupId & 0xFF;
      fragPlain[6] = (i >> 8) & 0xFF;
      fragPlain[7] = i & 0xFF;
      fragPlain[8] = (total >> 8) & 0xFF;
      fragPlain[9] = total & 0xFF;
      fragPlain.setRange(10, 10 + sliceLen, plainBytes, start);
      final encrypted = encryptWanBinary(fragPlain, key, payloadKind: 0x03);
      ws.add(_buildMqttPublishPacket(topic, encrypted));
    }
  }

  void _handleIncomingWanEncryptedBytes(
    Uint8List encryptedBytes, {
    String transportSource = 'wan_relay',
  }) {
    try {
      final key = _wanEncryptionKeyBytes;
      // 1. Fast Path: `LGW2` ChaCha20 Binary Encrypted Packet (zero Base64!)
      if (encryptedBytes.length >= 25 &&
          encryptedBytes[0] == 0x4C &&
          encryptedBytes[1] == 0x47 &&
          encryptedBytes[2] == 0x57 &&
          encryptedBytes[3] == 0x32) {
        final dec = decryptWanBinary(encryptedBytes, key);
        if (dec == null) return;
        _processDecryptedBinaryPayload(
          dec.kind,
          dec.bytes,
          transportSource: transportSource,
        );
        return;
      }

      // 2. Legacy Backward-Compatible Path: SHA-256 CTR JSON String Packet
      final jsonStr = decryptWanPayload(encryptedBytes, key);
      if (jsonStr == null || !jsonStr.startsWith('{')) return;
      final decoded = jsonDecode(jsonStr);
      if (decoded is! Map<String, dynamic>) return;

      if (decoded.containsKey('_fragId')) {
        final fragId = (decoded['_fragId'] ?? '').toString();
        final idx = int.tryParse((decoded['_fragIdx'] ?? 0).toString()) ?? 0;
        final total =
            int.tryParse((decoded['_fragTotal'] ?? 1).toString()) ?? 1;
        final part = (decoded['_fragPart'] ?? '').toString();
        if (fragId.isEmpty || total <= 0 || total > 512) return;

        final nowMs = DateTime.now().millisecondsSinceEpoch;
        _wanFragBuffers.removeWhere((_, v) => nowMs - v.createdAtMs > 30000);
        final buf = _wanFragBuffers.putIfAbsent(
          fragId,
          () => _FragmentAssemblyBuffer(total),
        );
        buf.parts[idx] = part;
        if (buf.parts.length == total) {
          _wanFragBuffers.remove(fragId);
          final sb = StringBuffer();
          for (int i = 0; i < total; i++) {
            sb.write(buf.parts[i] ?? '');
          }
          final fullDecoded = jsonDecode(sb.toString());
          if (fullDecoded is Map<String, dynamic>) {
            unawaited(_handleIncomingWanEnvelope(fullDecoded));
          }
        }
        return;
      }

      unawaited(_handleIncomingWanEnvelope(decoded));
    } catch (_) {}
  }

  void _processDecryptedBinaryPayload(
    int kind,
    Uint8List plainBytes, {
    required String transportSource,
  }) {
    if (kind == 0x03) {
      // Binary fragment chunk
      if (plainBytes.length <= 10) return;
      final innerKind = plainBytes[0];
      final groupId =
          ((plainBytes[2] << 24) |
              (plainBytes[3] << 16) |
              (plainBytes[4] << 8) |
              plainBytes[5]) &
          0x7FFFFFFF;
      final idx = (plainBytes[6] << 8) | plainBytes[7];
      final total = (plainBytes[8] << 8) | plainBytes[9];
      if (total <= 0 || total > 2048 || idx >= total) return;

      final nowMs = DateTime.now().millisecondsSinceEpoch;
      if (_wanBinaryFragBuffers.length > 24) {
        _wanBinaryFragBuffers.removeWhere(
          (_, v) => nowMs - v.createdAtMs > 15000,
        );
      }
      final keyId =
          transportSource == 'p2p_udp' ? (groupId ^ 0x40000000) : groupId;
      final buf = _wanBinaryFragBuffers.putIfAbsent(
        keyId,
        () => _BinaryFragmentAssemblyBuffer(innerKind: innerKind, total: total),
      );
      final assembled = buf.addPart(idx, Uint8List.sublistView(plainBytes, 10));
      if (assembled != null) {
        _wanBinaryFragBuffers.remove(keyId);
        _processDecryptedBinaryPayload(
          buf.innerKind,
          assembled,
          transportSource: transportSource,
        );
      }
      return;
    }

    if (kind == 0x01) {
      // UTF-8 JSON envelope
      final jsonStr = utf8.decode(plainBytes, allowMalformed: true);
      if (!jsonStr.startsWith('{')) return;
      final decoded = jsonDecode(jsonStr);
      if (decoded is Map<String, dynamic>) {
        unawaited(_handleIncomingWanEnvelope(decoded));
      }
      return;
    }

    if (kind == 0x02) {
      // Zero-Base64 Binary Screen Frame (`[senderIdLen][senderId]['LGF1'...]`)
      if (plainBytes.length < 18) return;
      final idLen = plainBytes[0];
      if (idLen <= 0 || 1 + idLen + 16 >= plainBytes.length) return;
      final senderId = utf8.decode(
        Uint8List.sublistView(plainBytes, 1, 1 + idLen),
        allowMalformed: true,
      );
      if (senderId.isEmpty || senderId == _deviceId) return;
      final lgf1Packet = Uint8List.sublistView(plainBytes, 1 + idLen);
      final decodedFrame = tryDecodeBinaryScreenFrame(lgf1Packet);
      if (decodedFrame == null) return;

      // Send immediate credit ACK back on the fastest available cross-network channel
      _sendCrossNetworkStreamAck(
        targetPeerId: senderId,
        seq: decodedFrame.seq,
        viaP2pUdp: transportSource == 'p2p_udp',
      );
      if (transportSource == 'p2p_udp') {
        _p2pUdpSessions[senderId]?.consecutiveUdpFrameDrops = 0;
      }

      final metaListener = _activeViewerWanDisplayMetaListeners[senderId];
      if (metaListener != null) {
        metaListener(decodedFrame.displayCount, decodedFrame.displayIndex);
      }
      final listener = _activeViewerWanFrameListeners[senderId];
      if (listener != null) {
        listener((
          bytes: decodedFrame.bytes,
          mode: decodedFrame.mode,
          width: decodedFrame.width,
          height: decodedFrame.height,
          seq: decodedFrame.seq,
          transport: transportSource,
        ));
      }
      return;
    }

    if (kind == 0x04) {
      // Zero-Base64 Binary File Transfer Chunk (`[tfIdLen][tfId][rawFileSlice]`)
      if (plainBytes.length < 3) return;
      final tfIdLen = plainBytes[0];
      if (tfIdLen <= 0 || 1 + tfIdLen >= plainBytes.length) return;
      final tfId = utf8.decode(
        Uint8List.sublistView(plainBytes, 1, 1 + tfIdLen),
        allowMalformed: true,
      );
      final state = _incomingWanFiles[tfId];
      if (state == null ||
          state.finalized ||
          state.pullingViaHttp ||
          state.task.isCancelled) {
        return;
      }
      final chunk = Uint8List.sublistView(plainBytes, 1 + tfIdLen);
      state.sink.add(chunk);
      state.task.transferredBytes += chunk.length;
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      if (nowMs - state.lastNotifyMs >= 120) {
        state.lastNotifyMs = nowMs;
        final elapsedSec = ((nowMs - state.startedAtMs) / 1000.0).clamp(
          0.05,
          86400.0,
        );
        state.task.speedBytesPerSec = state.task.transferredBytes / elapsedSec;
        notifyListeners();
      }
      return;
    }

    if (kind == 0x05) {
      // Sequenced Zero-Base64 Binary File Chunk (`[tfIdLen][tfId][seqU32BE][rawFileSlice]`)
      if (plainBytes.length < 7) return;
      final tfIdLen = plainBytes[0];
      if (tfIdLen <= 0 || 1 + tfIdLen + 4 > plainBytes.length) return;
      final tfId = utf8.decode(
        Uint8List.sublistView(plainBytes, 1, 1 + tfIdLen),
        allowMalformed: true,
      );
      final state = _incomingWanFiles[tfId];
      if (state == null ||
          state.finalized ||
          state.pullingViaHttp ||
          state.task.isCancelled) {
        return;
      }
      final seqOffset = 1 + tfIdLen;
      final seq =
          ((plainBytes[seqOffset] << 24) |
              (plainBytes[seqOffset + 1] << 16) |
              (plainBytes[seqOffset + 2] << 8) |
              plainBytes[seqOffset + 3]) &
          0x7FFFFFFF;
      if (seq < state.nextExpectedSeq) {
        // Duplicate retransmitted chunk; ignore
        return;
      }
      final chunk = Uint8List.sublistView(plainBytes, seqOffset + 4);
      if (seq == state.nextExpectedSeq) {
        state.sink.add(chunk);
        state.task.transferredBytes += chunk.length;
        state.nextExpectedSeq++;
        while (state.outOfOrderChunks.containsKey(state.nextExpectedSeq)) {
          final buffered = state.outOfOrderChunks.remove(
            state.nextExpectedSeq,
          )!;
          state.sink.add(buffered);
          state.task.transferredBytes += buffered.length;
          state.nextExpectedSeq++;
        }
        final nowMs = DateTime.now().millisecondsSinceEpoch;
        if (nowMs - state.lastNotifyMs >= 120 ||
            (state.task.totalBytes > 0 &&
                state.task.transferredBytes >= state.task.totalBytes)) {
          state.lastNotifyMs = nowMs;
          final elapsedSec = ((nowMs - state.startedAtMs) / 1000.0).clamp(
            0.05,
            86400.0,
          );
          state.task.speedBytesPerSec =
              state.task.transferredBytes / elapsedSec;
          _updatePendingClipboardTransferProgress(
            tfId,
            state.task.totalBytes > 0
                ? (state.task.transferredBytes / state.task.totalBytes).clamp(
                    0.01,
                    0.99,
                  )
                : 0.5,
            transferredBytes: state.task.transferredBytes,
            totalBytes: state.task.totalBytes,
            speedBytesPerSec: state.task.speedBytesPerSec,
          );
          notifyListeners();
        }
      } else if (seq - state.nextExpectedSeq <= 128 &&
          !state.outOfOrderChunks.containsKey(seq)) {
        state.outOfOrderChunks[seq] = Uint8List.fromList(chunk);
      }
      return;
    }
  }

  void _sendCrossNetworkStreamAck({
    required String targetPeerId,
    required int seq,
    required bool viaP2pUdp,
  }) {
    final p2p = _p2pUdpSessions[targetPeerId];
    if (viaP2pUdp && p2p != null && p2p.isFresh) {
      _sendP2pUdpJson(p2p, {
        'p2pKind': 'frame_ack',
        'senderId': _deviceId,
        'seq': seq,
      });
      return;
    }
    if (_isWanConnected) {
      _publishWanJson(_wanPeerInboxTopic(targetPeerId), {
        'wanKind': 'wan_stream_ack',
        'senderId': _deviceId,
        'seq': seq,
      });
    }
  }

  Uint8List _wrapBinaryScreenFrameWithSender(Uint8List lgf1Packet) {
    final idBytes = utf8.encode(_deviceId);
    final idLen = min(255, idBytes.length);
    final out = Uint8List(1 + idLen + lgf1Packet.length);
    out[0] = idLen;
    out.setRange(1, 1 + idLen, idBytes);
    out.setRange(1 + idLen, out.length, lgf1Packet);
    return out;
  }

  Future<void> _driveWanStreamSubscriberLoop(
    _RemoteWanStreamSubscriber sub, {
    bool forceSendEvenIfUnchanged = false,
  }) async {
    if (!sub.active ||
        _wanStreamSubscribers[sub.viewerDeviceId] != sub ||
        (!_isWanConnected &&
            !(_p2pUdpSessions[sub.viewerDeviceId]?.isFresh ?? false))) {
      return;
    }
    // Auto-expire abandoned stream sessions after 35s without ACK/params heartbeat
    final nowCheckMs = DateTime.now().millisecondsSinceEpoch;
    if (nowCheckMs - sub.lastUpdatedAtMs > 35000) {
      sub.cancelTimers();
      _wanStreamSubscribers.remove(sub.viewerDeviceId);
      return;
    }
    if (sub.capturing) {
      sub.pendingImmediate = true;
      return;
    }

    final flow = sub.flow;
    if (flow.expire(nowCheckMs)) {
      _p2pUdpSessions[sub.viewerDeviceId]?.consecutiveUdpFrameDrops++;
    }
    if (flow.full) {
      sub.pendingImmediate = true;
      sub.nextTimer?.cancel();
      sub.nextTimer = Timer(
        const Duration(milliseconds: 45),
        () => unawaited(_driveWanStreamSubscriberLoop(sub)),
      );
      return;
    }

    sub.nextTimer?.cancel();
    sub.pendingImmediate = false;
    final sharpen = sub.autoSharpen &&
        !forceSendEvenIfUnchanged &&
        flow.shouldSharpen(nowCheckMs);
    sub.capturing = true;
    final sw = Stopwatch()..start();
    try {
      final p2p = _p2pUdpSessions[sub.viewerDeviceId];
      final useDirectP2pUdp =
          p2p != null && p2p.isFresh && p2p.consecutiveUdpFrameDrops < 4;

      final quality = sub.quality.clamp(45, useDirectP2pUdp ? 92 : 84);
      final captureQuality = sharpen ? max(quality, 92) : flow.quality(quality);
      final captureMaxWidth = sharpen ? max(sub.maxWidth, 1920) : sub.maxWidth;

      final frame = await captureLocalScreenFrame(
        mode: sub.mode,
        maxWidth: captureMaxWidth,
        quality: captureQuality,
        displayIndex: sub.displayIndex,
      );
      if (frame != null && sub.active && sub.flow == flow) {
        final nowMs = DateTime.now().millisecondsSinceEpoch;
        if (flow.shouldSend(
          digest: computeFastFrameDigest(frame.bytes),
          nowMs: nowMs,
          sharpen: sharpen,
          force: forceSendEvenIfUnchanged,
        )) {
          sub.frameSeq = (sub.frameSeq + 1) & 0xFFFF;
          flow.sent(sub.frameSeq, nowMs);
          final lgf1 = encodeBinaryScreenFrame(
            imageBytes: frame.bytes,
            actualMode: frame.actualMode,
            mimeType: frame.mimeType,
            width: frame.width,
            height: frame.height,
            seq: sub.frameSeq,
            sentAtMs: nowMs,
            displayCount: frame.displayCount,
            displayIndex: sub.displayIndex,
          );
          final wrapped = _wrapBinaryScreenFrameWithSender(lgf1);
          if (useDirectP2pUdp) {
            _sendP2pUdpBinary(p2p, wrapped, payloadKind: 0x02);
          } else {
            _publishWanBinary(
              _wanPeerInboxTopic(sub.viewerDeviceId),
              wrapped,
              payloadKind: 0x02,
            );
          }
        }
      }
    } catch (_) {
    } finally {
      sw.stop();
      sub.capturing = false;
    }

    if (!sub.active) return;
    final p2p = _p2pUdpSessions[sub.viewerDeviceId];
    final maxFps = (p2p != null && p2p.isFresh) ? 45 : 30;
    final interval = sub.flow.intervalMs(sub.fps.clamp(1, maxFps), nowCheckMs);
    final immediate = sub.pendingImmediate && !sub.flow.full;
    sub.nextTimer = Timer(
      Duration(milliseconds: immediate ? 6 : max(6, interval - sw.elapsedMilliseconds)),
      () => unawaited(
        _driveWanStreamSubscriberLoop(sub, forceSendEvenIfUnchanged: immediate),
      ),
    );
  }

  void _acknowledgeWanFrame(String senderId, Object? sequence, {bool udp = false}) {
    final sub = _wanStreamSubscribers[senderId];
    if (sub == null || !sub.active) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    sub.lastUpdatedAtMs = now;
    final seq = int.tryParse(sequence.toString()) ?? -1;
    if (!sub.flow.acknowledge(seq, now)) return;
    if (udp) _p2pUdpSessions[senderId]?.consecutiveUdpFrameDrops = 0;
    if (sub.pendingImmediate && !sub.capturing) {
      unawaited(_driveWanStreamSubscriberLoop(sub));
    }
  }

  Future<void> _handleIncomingWanEnvelope(Map<String, dynamic> map) async {
    final senderId = (map['senderId'] ?? map['deviceId'] ?? '').toString();
    if (senderId.isEmpty || senderId == _deviceId) return;

    final kind = (map['wanKind'] ?? '').toString();
    if (kind == 'presence') {
      final existing = _peers[senderId];
      final lanStillFresh =
          existing != null &&
          existing.isLanReachable &&
          DateTime.now().difference(existing.lastSeenAt).inSeconds < 40;
      final p2pActive = _p2pUdpSessions[senderId]?.isFresh ?? false;
      final node = PeerDeviceNode.fromJson(
        map,
        isManualOverride: existing?.isManual,
        isLanReachableOverride: lanStillFresh,
      ).copyWith(
        host: lanStillFresh ? existing.host : null,
        port: lanStillFresh ? existing.port : null,
        scheme: lanStillFresh ? existing.scheme : null,
        directPathType:
            lanStillFresh
                ? existing.directPathType
                : (p2pActive ? 'p2p_udp' : ''),
        isLanReachable: lanStillFresh,
        lastSeenAt: DateTime.now(),
      );
      _upsertPeerNode(node);

      // Race-probe the peer's advertised candidate IPs (Global IPv6, Tailscale 100.x, ZeroTier, LAN)
      // AND initiate STUN P2P UDP hole-punching in background!
      if (!lanStillFresh) {
        for (final ip in <String>{node.host, ...node.candidateIps}) {
          if (ip.isNotEmpty && ip != '127.0.0.1' && ip != '::1') {
            final formatted = formatHostForUri(ip);
            unawaited(_probeSingleEndpoint('$formatted:${node.port}'));
          }
        }
        if (node.publicUdpEndpoint.isNotEmpty && !p2pActive) {
          _sendUdpHolePunchProbesToEndpoint(node.publicUdpEndpoint, senderId);
        }
      }
      if (map['requestReply'] == true) {
        _publishWanJson(_wanPeerInboxTopic(senderId), {
          'wanKind': 'presence',
          'requestReply': false,
          ..._buildLocalNodeInfoMap(),
        });
      }
      return;
    }

    if (kind == 'p2p_punch') {
      final remoteUdp = (map['publicUdp'] ?? '').toString().trim();
      if (remoteUdp.isNotEmpty) {
        _sendUdpHolePunchProbesToEndpoint(remoteUdp, senderId);
      }
      if (map['needReply'] == true && _publicUdpEndpoint.isNotEmpty) {
        _publishWanJson(_wanPeerInboxTopic(senderId), {
          'wanKind': 'p2p_punch',
          'senderId': _deviceId,
          'publicUdp': _publicUdpEndpoint,
          'needReply': false,
        });
      }
      return;
    }

    if (kind == 'wan_ping') {
      _publishWanJson(_wanPeerInboxTopic(senderId), {
        'wanKind': 'wan_pong',
        'senderId': _deviceId,
        'ts': map['ts'],
      });
      return;
    }

    if (kind == 'wan_pong') {
      final sentTs = int.tryParse((map['ts'] ?? '').toString());
      if (sentTs != null) {
        final rtt = (DateTime.now().millisecondsSinceEpoch - sentTs).clamp(
          1,
          9999,
        );
        _activeViewerWanRttListeners[senderId]?.call(rtt, 'wan_relay');
      }
      return;
    }

    if (kind == 'wan_stream_start' || kind == 'wan_stream_params') {
      final mode = (map['mode'] ?? 'desktop').toString();
      final maxW = int.tryParse((map['maxWidth'] ?? 1920).toString()) ?? 1920;
      final qual = int.tryParse((map['quality'] ?? 78).toString()) ?? 78;
      final fps = int.tryParse((map['fps'] ?? 30).toString()) ?? 30;
      final displayIdx =
          int.tryParse((map['displayIndex'] ?? -1).toString()) ?? -1;
      final autoSharpen = map['autoSharpen'] != false;
      if (kind == 'wan_stream_start' &&
          map['minimizeApp'] == true &&
          (mode == 'desktop' || mode == 'auto')) {
        unawaited(minimizeLocalAppWindow());
      }
      final remoteUdp = (map['publicUdp'] ?? '').toString().trim();
      if (remoteUdp.isNotEmpty) {
        _sendUdpHolePunchProbesToEndpoint(remoteUdp, senderId);
      }

      final existingSub = _wanStreamSubscribers[senderId];
      if (existingSub != null && existingSub.active) {
        existingSub.mode = mode;
        existingSub.maxWidth = maxW;
        existingSub.quality = qual;
        existingSub.fps = fps;
        existingSub.displayIndex = displayIdx;
        existingSub.autoSharpen = autoSharpen;
        existingSub.flow = DesktopStreamFlow();
        existingSub.lastUpdatedAtMs = DateTime.now().millisecondsSinceEpoch;
        existingSub.nextTimer?.cancel();
        unawaited(
          _driveWanStreamSubscriberLoop(
            existingSub,
            forceSendEvenIfUnchanged: true,
          ),
        );
      } else {
        existingSub?.cancelTimers();
        final sub = _RemoteWanStreamSubscriber(
          viewerDeviceId: senderId,
          mode: mode,
          maxWidth: maxW,
          quality: qual,
          fps: fps,
          displayIndex: displayIdx,
          autoSharpen: autoSharpen,
        );
        _wanStreamSubscribers[senderId] = sub;
        unawaited(
          _driveWanStreamSubscriberLoop(sub, forceSendEvenIfUnchanged: true),
        );
      }
      return;
    }

    if (kind == 'wan_stream_ack') {
      _acknowledgeWanFrame(senderId, map['seq']);
      return;
    }

    if (kind == 'wan_stream_stop') {
      final sub = _wanStreamSubscribers.remove(senderId);
      sub?.cancelTimers();
      return;
    }

    if (kind == 'wan_fast_ctrl') {
      final payload =
          map['payload'] is Map<String, dynamic>
              ? map['payload'] as Map<String, dynamic>
              : (map['payload'] is Map
                  ? Map<String, dynamic>.from(map['payload'] as Map)
                  : <String, dynamic>{});
      await _handleIncomingFastControlEnvelope(
        senderId: senderId,
        payload: payload,
        ctrlSeq: int.tryParse((map['seq'] ?? '').toString()),
        ctrlId: (map['ctrlId'] ?? '').toString(),
      );
      return;
    }

    if (kind == 'rpc_resp') {
      final reqId = (map['reqId'] ?? '').toString();
      final completer = _pendingWanRpcs.remove(reqId);
      if (completer != null && !completer.isCompleted) {
        completer.complete(map);
      }
      return;
    }

    if (kind == 'rpc_req') {
      final reqId = (map['reqId'] ?? '').toString();
      final rpc = (map['rpc'] ?? '').toString();
      final replyTopic = _wanPeerInboxTopic(senderId);

      switch (rpc) {
        case 'get_screen':
          final mode = (map['mode'] ?? 'auto').toString();
          final maxWidth =
              int.tryParse((map['maxWidth'] ?? 1920).toString()) ?? 1920;
          final quality = int.tryParse((map['quality'] ?? 78).toString()) ?? 78;
          final displayIndex =
              int.tryParse((map['displayIndex'] ?? -1).toString()) ?? -1;
          final frame = await captureLocalScreenFrame(
            mode: mode,
            maxWidth: maxWidth,
            quality: quality,
            displayIndex: displayIndex,
          );
          if (frame != null) {
            _publishWanJson(replyTopic, {
              'wanKind': 'rpc_resp',
              'senderId': _deviceId,
              'reqId': reqId,
              'ok': true,
              'bytesB64': base64Encode(frame.bytes),
              'mode': frame.actualMode,
              'width': frame.width,
              'height': frame.height,
              'displayCount': frame.displayCount,
            });
          } else {
            _publishWanJson(replyTopic, {
              'wanKind': 'rpc_resp',
              'senderId': _deviceId,
              'reqId': reqId,
              'ok': false,
            });
          }
          break;

        case 'control':
          final payload =
              map['payload'] is Map<String, dynamic>
                  ? map['payload'] as Map<String, dynamic>
                  : (map['payload'] is Map
                      ? Map<String, dynamic>.from(map['payload'] as Map)
                      : <String, dynamic>{});
          final res = await _executeIncomingControlCommand(payload);
          _publishWanJson(replyTopic, {
            'wanKind': 'rpc_resp',
            'senderId': _deviceId,
            'reqId': reqId,
            ...res,
          });
          break;

        case 'list_files':
          final files = await _listLocalSharedFiles();
          _publishWanJson(replyTopic, {
            'wanKind': 'rpc_resp',
            'senderId': _deviceId,
            'reqId': reqId,
            'ok': true,
            'files': files.map((f) => f.toJson()).toList(),
          });
          break;

        case 'pull_file_request':
          final relPath = (map['relativePath'] ?? '').toString();
          unawaited(
            _streamLocalSharedFileOverWanToPeer(
              targetPeerId: senderId,
              targetPeerName: (map['senderName'] ?? '远程设备').toString(),
              relativePath: relPath,
              transferId: (map['transferId'] ?? reqId).toString(),
            ),
          );
          _publishWanJson(replyTopic, {
            'wanKind': 'rpc_resp',
            'senderId': _deviceId,
            'reqId': reqId,
            'ok': true,
          });
          break;
      }
      return;
    }

    if (kind == 'chat') {
      final rawMsg = map['message'];
      if (rawMsg is Map) {
        final msg = PeerChatMessage.fromJson(
          Map<String, dynamic>.from(rawMsg),
          isOutgoingOverride: false,
        );
        if (msg.targetId == 'all' || msg.targetId == _deviceId) {
          _appendChatMessage(msg, isIncoming: true);
        }
      }
      return;
    }

    if (kind == 'file_wan_start') {
      final tfId = (map['transferId'] ?? '').toString();
      final fileName = (map['fileName'] ?? '跨网接收文件.bin').toString();
      final totalBytes = int.tryParse((map['totalBytes'] ?? 0).toString()) ?? 0;
      final senderName = (map['senderName'] ?? '跨网设备').toString();
      if (tfId.isEmpty) return;

      if (_cancelledIncomingWireIds.contains(tfId)) {
        _publishWanJson(_wanPeerInboxTopic(senderId), {
          'wanKind': 'file_wan_cancel',
          'senderId': _deviceId,
          'transferId': tfId,
        });
        return;
      }

      if (_incomingWanFiles.containsKey(tfId)) {
        _publishWanJson(_wanPeerInboxTopic(senderId), {
          'wanKind': 'file_wan_ready',
          'senderId': _deviceId,
          'transferId': tfId,
        });
        return;
      }

      final customWanDir = _pendingWanSaveDirs.remove(tfId);
      Directory saveDir;
      if (customWanDir != null && customWanDir.trim().isNotEmpty) {
        saveDir = Directory(customWanDir.trim());
        if (!await saveDir.exists()) {
          await saveDir.create(recursive: true);
        }
      } else {
        saveDir = await getPeerDownloadsDirectory();
      }
      final targetFile = await _resolveUniqueSaveFile(saveDir, fileName);
      final existingTask =
          _transfers
              .where((t) => t.id == tfId || t.activeWireId == tfId)
              .firstOrNull;
      final task =
          existingTask ??
          PeerFileTransferTask(
            id: tfId,
            activeWireId: tfId,
            peerId: senderId,
            peerName: senderName,
            fileName: targetFile.uri.pathSegments.last,
            totalBytes: totalBytes,
            isUpload: false,
            savedPath: targetFile.path,
            createdAt: DateTime.now(),
          );
      if (existingTask == null) {
        _transfers.insert(0, task);
      } else {
        task.savedPath = targetFile.path;
        task.totalBytes = totalBytes > 0 ? totalBytes : task.totalBytes;
      }
      final sink = targetFile.openWrite();
      final incomingState = _IncomingWanChunkedFile(
        task: task,
        targetFile: targetFile,
        sink: sink,
        startedAtMs: DateTime.now().millisecondsSinceEpoch,
      );
      _incomingWanFiles[tfId] = incomingState;
      _activeTransferAborters[tfId] = () {
        _cancelledIncomingWireIds.add(tfId);
        final removed = _incomingWanFiles.remove(tfId);
        if (removed != null && !removed.finalized) {
          removed.finalized = true;
          unawaited(() async {
            try {
              await removed.sink.close();
            } catch (_) {}
            try {
              if (await removed.targetFile.exists()) {
                await removed.targetFile.delete();
              }
            } catch (_) {}
          }());
        }
        _publishWanJson(_wanPeerInboxTopic(senderId), {
          'wanKind': 'file_wan_cancel',
          'senderId': _deviceId,
          'transferId': tfId,
        });
      };
      notifyListeners();

      _publishWanJson(_wanPeerInboxTopic(senderId), {
        'wanKind': 'file_wan_ready',
        'senderId': _deviceId,
        'transferId': tfId,
      });

      final rawPullUrls = map['senderPullUrls'];
      if (rawPullUrls is List && rawPullUrls.isNotEmpty) {
        final pullUrls =
            rawPullUrls
                .map((e) => e.toString().trim())
                .where((e) => e.isNotEmpty)
                .toList();
        if (pullUrls.isNotEmpty) {
          unawaited(
            _tryDirectPullIncomingWanFile(
              tfId: tfId,
              senderId: senderId,
              pullUrls: pullUrls,
            ),
          );
        }
      }
      return;
    }

    if (kind == 'file_wan_ready') {
      final tfId = (map['transferId'] ?? '').toString();
      final sync = _outgoingWanSyncs[tfId];
      if (sync != null) {
        sync.readyReceived = true;
        sync.notifySignal();
      }
      return;
    }

    if (kind == 'file_wan_pulling') {
      final tfId = (map['transferId'] ?? '').toString();
      final sync = _outgoingWanSyncs[tfId];
      if (sync != null) {
        sync.readyReceived = true;
        sync.remotePullingHttp = true;
        sync.notifySignal();
      }
      return;
    }

    if (kind == 'file_wan_pull_done' || kind == 'file_wan_complete') {
      final tfId = (map['transferId'] ?? '').toString();
      final sync = _outgoingWanSyncs[tfId];
      if (sync != null) {
        sync.readyReceived = true;
        if (kind == 'file_wan_pull_done') {
          sync.remotePullCompleted = true;
        }
        sync.remoteCompleteConfirmed = true;
        sync.notifySignal();
      }
      return;
    }

    if (kind == 'file_wan_ack') {
      final tfId = (map['transferId'] ?? '').toString();
      final sync = _outgoingWanSyncs[tfId];
      if (sync != null) {
        sync.readyReceived = true;
        sync.remoteNextExpectedSeq =
            int.tryParse((map['nextSeq'] ?? 0).toString()) ??
            sync.remoteNextExpectedSeq;
        final rawMissing = map['missing'];
        sync.remoteMissingSeqs =
            rawMissing is List
                ? rawMissing
                    .map((e) => int.tryParse(e.toString()))
                    .whereType<int>()
                    .toSet()
                : <int>{};
        sync.notifySignal();
      }
      return;
    }

    if (kind == 'file_wan_win_check') {
      final tfId = (map['transferId'] ?? '').toString();
      final upToSeq = int.tryParse((map['upToSeq'] ?? 0).toString()) ?? 0;
      final state = _incomingWanFiles[tfId];
      if (state == null || state.finalized || state.pullingViaHttp) return;
      final missing = <int>[];
      for (
        int s = state.nextExpectedSeq;
        s < upToSeq && missing.length < 64;
        s++
      ) {
        if (!state.outOfOrderChunks.containsKey(s)) {
          missing.add(s);
        }
      }
      _publishWanJson(_wanPeerInboxTopic(senderId), {
        'wanKind': 'file_wan_ack',
        'senderId': _deviceId,
        'transferId': tfId,
        'nextSeq': state.nextExpectedSeq,
        'receivedBytes': state.task.transferredBytes,
        if (missing.isNotEmpty) 'missing': missing,
      });
      return;
    }

    if (kind == 'file_wan_cancel') {
      final tfId = (map['transferId'] ?? '').toString();
      if (tfId.isEmpty) return;
      _cancelledIncomingWireIds.add(tfId);
      _activeTransferAborters.remove(tfId);
      final incoming = _incomingWanFiles.remove(tfId);
      if (incoming != null && !incoming.finalized) {
        incoming.finalized = true;
        incoming.task.isCancelled = true;
        incoming.task.status = 'cancelled';
        incoming.task.speedBytesPerSec = 0;
        try {
          await incoming.sink.close();
        } catch (_) {}
        try {
          if (await incoming.targetFile.exists()) {
            await incoming.targetFile.delete();
          }
        } catch (_) {}
        _failOrCancelPendingClipboardTransfer(tfId, isCancelled: true);
        notifyListeners();
      } else {
        _failOrCancelPendingClipboardTransfer(tfId, isCancelled: true);
      }
      final outgoingSync = _outgoingWanSyncs[tfId];
      if (outgoingSync != null) {
        outgoingSync.task.isCancelled = true;
        outgoingSync.task.status = 'cancelled';
        outgoingSync.task.speedBytesPerSec = 0;
        outgoingSync.notifySignal();
        notifyListeners();
      }
      return;
    }

    if (kind == 'file_wan_chunk') {
      final tfId = (map['transferId'] ?? '').toString();
      final state = _incomingWanFiles[tfId];
      if (state == null || state.finalized || state.pullingViaHttp) return;
      final b64 = (map['dataB64'] ?? '').toString();
      if (b64.isNotEmpty) {
        final chunk = base64Decode(b64);
        state.sink.add(chunk);
        state.task.transferredBytes += chunk.length;
        final nowMs = DateTime.now().millisecondsSinceEpoch;
        if (nowMs - state.lastNotifyMs >= 120) {
          state.lastNotifyMs = nowMs;
          final elapsedSec = ((nowMs - state.startedAtMs) / 1000.0).clamp(
            0.05,
            86400.0,
          );
          state.task.speedBytesPerSec =
              state.task.transferredBytes / elapsedSec;
          _updatePendingClipboardTransferProgress(
            tfId,
            state.task.totalBytes > 0
                ? (state.task.transferredBytes / state.task.totalBytes).clamp(
                    0.01,
                    0.99,
                  )
                : 0.5,
            transferredBytes: state.task.transferredBytes,
            totalBytes: state.task.totalBytes,
            speedBytesPerSec: state.task.speedBytesPerSec,
          );
          notifyListeners();
        }
      }
      return;
    }

    if (kind == 'file_wan_end') {
      final tfId = (map['transferId'] ?? '').toString();
      final state = _incomingWanFiles[tfId];
      if (state == null || state.finalized || state.pullingViaHttp) return;
      final expectedTotalChunks =
          int.tryParse((map['totalChunks'] ?? 0).toString()) ?? 0;
      if (expectedTotalChunks > 0 &&
          state.nextExpectedSeq < expectedTotalChunks) {
        final missing = <int>[];
        for (
          int s = state.nextExpectedSeq;
          s < expectedTotalChunks && missing.length < 64;
          s++
        ) {
          if (!state.outOfOrderChunks.containsKey(s)) {
            missing.add(s);
          }
        }
        _publishWanJson(_wanPeerInboxTopic(senderId), {
          'wanKind': 'file_wan_ack',
          'senderId': _deviceId,
          'transferId': tfId,
          'nextSeq': state.nextExpectedSeq,
          'receivedBytes': state.task.transferredBytes,
          'missing': missing,
        });
        return;
      }
      _incomingWanFiles.remove(tfId);
      _activeTransferAborters.remove(tfId);
      state.finalized = true;
      try {
        await state.sink.flush();
        await state.sink.close();
      } catch (_) {}
      if (state.task.totalBytes > 0 &&
          state.task.transferredBytes < state.task.totalBytes) {
        state.task.status = 'failed';
        state.task.error =
            '接收字节不完整 (${state.task.transferredBytes}/${state.task.totalBytes})';
        try {
          if (await state.targetFile.exists()) {
            await state.targetFile.delete();
          }
        } catch (_) {}
        _failOrCancelPendingClipboardTransfer(
          tfId,
          isCancelled: false,
          error: state.task.error,
        );
        notifyListeners();
        return;
      }
      state.task.status = 'completed';
      final deferWanUnpack =
          state.task.transferredBytes > 16 * 1024 * 1024 &&
          (_pendingIncomingClipboardTransfers.containsKey(tfId) ||
              state.targetFile.path.toLowerCase().endsWith('.lgfolder.zip'));
      if (deferWanUnpack) {
        _publishWanJson(_wanPeerInboxTopic(senderId), {
          'wanKind': 'file_wan_complete',
          'senderId': _deviceId,
          'transferId': tfId,
          'receivedBytes': state.task.transferredBytes,
        });
        unawaited(() async {
          await _postProcessCompletedIncomingTransfer(
            transferId: tfId,
            task: state.task,
            targetFile: state.targetFile,
          );
          final savedName =
              state.task.savedPath
                  .split(RegExp(r'[/\\]'))
                  .where((s) => s.isNotEmpty)
                  .lastOrNull ??
              state.targetFile.uri.pathSegments.last;
          _appendChatMessage(
            PeerChatMessage(
              id: tfId,
              senderId: senderId,
              senderName: state.task.peerName,
              targetId: _deviceId,
              text: '收到跨网传输：$savedName',
              type: 'file',
              fileName: savedName,
              fileSize: state.task.transferredBytes,
              localFilePath: state.task.savedPath,
              timestamp: DateTime.now(),
              isOutgoing: false,
            ),
            isIncoming: true,
          );
          notifyListeners();
        }());
        return;
      }
      await _postProcessCompletedIncomingTransfer(
        transferId: tfId,
        task: state.task,
        targetFile: state.targetFile,
      );
      final savedName =
          state.task.savedPath
              .split(RegExp(r'[/\\]'))
              .where((s) => s.isNotEmpty)
              .lastOrNull ??
          state.targetFile.uri.pathSegments.last;
      _appendChatMessage(
        PeerChatMessage(
          id: tfId,
          senderId: senderId,
          senderName: state.task.peerName,
          targetId: _deviceId,
          text: '收到跨网传输：$savedName',
          type: 'file',
          fileName: savedName,
          fileSize: state.task.transferredBytes,
          localFilePath: state.task.savedPath,
          timestamp: DateTime.now(),
          isOutgoing: false,
        ),
        isIncoming: true,
      );
      _publishWanJson(_wanPeerInboxTopic(senderId), {
        'wanKind': 'file_wan_complete',
        'senderId': _deviceId,
        'transferId': tfId,
        'receivedBytes': state.task.transferredBytes,
      });
      notifyListeners();
      return;
    }
  }

  Future<void> _handleIncomingFastControlEnvelope({
    required String senderId,
    required Map<String, dynamic> payload,
    int? ctrlSeq,
    String ctrlId = '',
  }) async {
    final mType = (payload['type'] ?? '').toString();
    final isContinuousMove =
        payload['action'] == 'mouse' &&
        (mType == 'move' || mType == 'drag' || mType == 'scroll');

    if (isContinuousMove && ctrlSeq != null) {
      final prevSeq = _incomingFastCtrlSeqBySender[senderId] ?? -1;
      if (ctrlSeq <= prevSeq && (prevSeq - ctrlSeq) < 10000) {
        // Drop out-of-order stale pointer move packet
        return;
      }
      _incomingFastCtrlSeqBySender[senderId] = ctrlSeq;
    } else if (ctrlId.isNotEmpty) {
      if (!_recentDiscreteCtrlIds.add('$senderId:$ctrlId')) {
        // Deduplicate redundant discrete click/key packet sent over P2P UDP + WAN
        return;
      }
      if (_recentDiscreteCtrlIds.length > 256) {
        _recentDiscreteCtrlIds.remove(_recentDiscreteCtrlIds.first);
      }
    }

    await _executeIncomingControlCommand(payload);

    // Trigger immediate frame push + schedule HQ Still-Frame Sharpening after interaction!
    final sub = _wanStreamSubscribers[senderId];
    if (sub != null && sub.active) {
      sub.lastUpdatedAtMs = DateTime.now().millisecondsSinceEpoch;
      sub.flow.interaction(sub.lastUpdatedAtMs);
      if (mType != 'move') {
        unawaited(
          _driveWanStreamSubscriberLoop(
            sub,
            forceSendEvenIfUnchanged: true,
          ),
        );
      }
    }
  }

  Future<Map<String, dynamic>?> _sendWanRpcRequest(
    String targetDeviceId,
    Map<String, dynamic> requestMap, {
    Duration timeout = const Duration(seconds: 7),
  }) async {
    if (!_isWanConnected || _wanWs == null) return null;
    final reqId =
        'rpc_${DateTime.now().millisecondsSinceEpoch}_${Random().nextInt(99999)}';
    final completer = Completer<Map<String, dynamic>>();
    _pendingWanRpcs[reqId] = completer;
    _publishWanJson(_wanPeerInboxTopic(targetDeviceId), {
      'wanKind': 'rpc_req',
      'senderId': _deviceId,
      'senderName': _deviceName,
      'reqId': reqId,
      ...requestMap,
    });
    try {
      return await completer.future.timeout(timeout);
    } catch (_) {
      _pendingWanRpcs.remove(reqId);
      return null;
    }
  }

  // ===========================================================================
  // Local Dual-Stack IPv6/IPv4 HTTP & UDP + STUN NAT Hole-Punching (`LGP2`)
  // ===========================================================================

  Future<void> _startHttpServer() async {
    if (kIsWeb || _httpServer != null) return;
    HttpServer? v4Server;
    HttpServer? v6Server;
    for (final candidatePort in [
      defaultHttpPort,
      defaultHttpPort + 1,
      defaultHttpPort + 2,
      0,
    ]) {
      try {
        // Bind explicit IPv4 listener first so Windows / LAN IPv4 connections are 100% guaranteed,
        // then bind explicit IPv6 (`v6Only: true`) on the exact same port for cross-network Global IPv6!
        v4Server = await HttpServer.bind(
          InternetAddress.anyIPv4,
          candidatePort,
          shared: true,
        );
        try {
          v6Server = await HttpServer.bind(
            InternetAddress.anyIPv6,
            v4Server.port,
            v6Only: true,
            shared: true,
          );
        } catch (_) {}
        break;
      } catch (_) {
        try {
          v6Server = await HttpServer.bind(
            InternetAddress.anyIPv6,
            candidatePort,
            v6Only: false,
            shared: true,
          );
          break;
        } catch (_) {}
      }
    }
    final primaryServer = v4Server ?? v6Server;
    if (primaryServer == null) return;
    _httpServer = primaryServer;
    _httpServerV6 = (v4Server != null) ? v6Server : null;
    _listenPort = primaryServer.port;
    primaryServer.listen(
      _handleHttpRequest,
      onError: (_) {},
      cancelOnError: false,
    );
    _httpServerV6?.listen(
      _handleHttpRequest,
      onError: (_) {},
      cancelOnError: false,
    );
  }

  Future<void> _startUdpDiscovery() async {
    if (kIsWeb || _udpSocket != null) return;
    try {
      final socket = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        discoveryUdpPort,
        reuseAddress: true,
      );
      socket.broadcastEnabled = true;
      _udpSocket = socket;
      socket.listen((event) {
        if (event == RawSocketEvent.read) {
          Datagram? dg;
          while ((dg = socket.receive()) != null) {
            _handleIncomingRawUdpPacket(dg!);
          }
        }
      }, onError: (_) {});
    } catch (_) {
      try {
        final socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
        socket.broadcastEnabled = true;
        _udpSocket = socket;
        socket.listen((event) {
          if (event == RawSocketEvent.read) {
            Datagram? dg;
            while ((dg = socket.receive()) != null) {
              _handleIncomingRawUdpPacket(dg!);
            }
          }
        }, onError: (_) {});
      } catch (_) {}
    }
  }

  /// Parses an RFC 5389 STUN Binding Success Response (`0x0101`, magic `0x2112A442`)
  /// and extracts `XOR-MAPPED-ADDRESS` (`0x0020`) or `MAPPED-ADDRESS` (`0x0001`).
  static ({String ip, int port})? tryParseStunBindingResponse(Uint8List data) {
    if (data.length < 20) return null;
    if (data[0] != 0x01 || data[1] != 0x01) return null;
    if (data[4] != 0x21 ||
        data[5] != 0x12 ||
        data[6] != 0xA4 ||
        data[7] != 0x42) {
      return null;
    }
    final msgLen = (data[2] << 8) | data[3];
    final limit = min(data.length, 20 + msgLen);
    int offset = 20;
    while (offset + 4 <= limit) {
      final attrType = (data[offset] << 8) | data[offset + 1];
      final attrLen = (data[offset + 2] << 8) | data[offset + 3];
      final valStart = offset + 4;
      if (valStart + attrLen > limit) break;

      if ((attrType == 0x0020 || attrType == 0x0001) && attrLen >= 8) {
        final family = data[valStart + 1];
        if (family == 0x01) {
          // IPv4
          int port = (data[valStart + 2] << 8) | data[valStart + 3];
          int b0 = data[valStart + 4];
          int b1 = data[valStart + 5];
          int b2 = data[valStart + 6];
          int b3 = data[valStart + 7];
          if (attrType == 0x0020) {
            port ^= 0x2112;
            b0 ^= 0x21;
            b1 ^= 0x12;
            b2 ^= 0xA4;
            b3 ^= 0x42;
          }
          if (port > 0 && port < 65536) {
            return (ip: '$b0.$b1.$b2.$b3', port: port);
          }
        }
      }
      // Attributes are padded to 4-byte boundary
      offset = valStart + ((attrLen + 3) & ~3);
    }
    return null;
  }

  Future<void> _discoverStunPublicEndpoint() async {
    final sock = _udpSocket;
    if (kIsWeb || sock == null) return;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    if (nowMs - _lastStunProbeAtMs < 20000 && _publicUdpEndpoint.isNotEmpty) {
      return;
    }
    _lastStunProbeAtMs = nowMs;

    final rand = Random.secure();
    final req = Uint8List(20);
    req[0] = 0x00;
    req[1] = 0x01; // Binding Request
    req[2] = 0x00;
    req[3] = 0x00;
    req[4] = 0x21;
    req[5] = 0x12;
    req[6] = 0xA4;
    req[7] = 0x42;
    for (int i = 8; i < 20; i++) {
      req[i] = rand.nextInt(256);
    }

    for (final srv in _stunServers) {
      try {
        final addrs = await InternetAddress.lookup(
          srv.host,
          type: InternetAddressType.IPv4,
        ).timeout(const Duration(milliseconds: 1200));
        if (addrs.isNotEmpty) {
          sock.send(req, addrs.first, srv.port);
          if (_publicUdpEndpoint.isNotEmpty) break;
        }
      } catch (_) {}
    }
  }

  void _sendP2pUdpBinary(
    _P2pUdpPeerSession session,
    Uint8List plainBytes, {
    required int payloadKind,
    int maxChunkBytes = 1140,
  }) {
    final sock = _udpSocket;
    if (sock == null) return;
    final key = _wanEncryptionKeyBytes;

    void sendEncryptedPacket(Uint8List lgw2) {
      final udpPkt = Uint8List(4 + lgw2.length);
      udpPkt[0] = 0x4C; // 'L'
      udpPkt[1] = 0x47; // 'G'
      udpPkt[2] = 0x50; // 'P'
      udpPkt[3] = 0x32; // '2'
      udpPkt.setRange(4, 4 + lgw2.length, lgw2);
      try {
        sock.send(udpPkt, session.address, session.port);
      } catch (_) {}
    }

    if (plainBytes.length <= maxChunkBytes) {
      sendEncryptedPacket(
        encryptWanBinary(plainBytes, key, payloadKind: payloadKind),
      );
      return;
    }

    final groupId = (++_binaryFragGroupCounter) & 0x3FFFFFFF;
    final total = (plainBytes.length + maxChunkBytes - 1) ~/ maxChunkBytes;
    for (int i = 0; i < total; i++) {
      final start = i * maxChunkBytes;
      final end = min(start + maxChunkBytes, plainBytes.length);
      final sliceLen = end - start;
      final fragPlain = Uint8List(10 + sliceLen);
      fragPlain[0] = payloadKind & 0xFF;
      fragPlain[1] = 0;
      fragPlain[2] = (groupId >> 24) & 0xFF;
      fragPlain[3] = (groupId >> 16) & 0xFF;
      fragPlain[4] = (groupId >> 8) & 0xFF;
      fragPlain[5] = groupId & 0xFF;
      fragPlain[6] = (i >> 8) & 0xFF;
      fragPlain[7] = i & 0xFF;
      fragPlain[8] = (total >> 8) & 0xFF;
      fragPlain[9] = total & 0xFF;
      fragPlain.setRange(10, 10 + sliceLen, plainBytes, start);
      sendEncryptedPacket(encryptWanBinary(fragPlain, key, payloadKind: 0x03));
    }
  }

  void _sendP2pUdpJson(_P2pUdpPeerSession session, Map<String, dynamic> map) {
    final jsonBytes = Uint8List.fromList(utf8.encode(jsonEncode(map)));
    _sendP2pUdpBinary(session, jsonBytes, payloadKind: 0x01);
  }

  void _sendUdpHolePunchProbesToEndpoint(String endpoint, String targetPeerId) {
    final sock = _udpSocket;
    if (sock == null || endpoint.isEmpty) return;
    final colon = endpoint.lastIndexOf(':');
    if (colon <= 0) return;
    final ipStr = endpoint.substring(0, colon).trim();
    final port = int.tryParse(endpoint.substring(colon + 1).trim()) ?? 0;
    final addr = InternetAddress.tryParse(ipStr);
    if (addr == null || port <= 0 || port >= 65536) return;

    final tempSession = _P2pUdpPeerSession(
      peerId: targetPeerId,
      address: addr,
      port: port,
      lastAliveAtMs: 0,
    );
    // Burst 3 short hole-punch packets immediately to open NAT cone bindings
    for (int i = 0; i < 3; i++) {
      _sendP2pUdpJson(tempSession, {
        'p2pKind': 'ping',
        'senderId': _deviceId,
        'ts': DateTime.now().millisecondsSinceEpoch,
      });
    }
  }

  /// Coordinates bidirectional STUN P2P UDP NAT hole-punching with [peer].
  void initiateP2pUdpHolePunch(PeerDeviceNode peer) {
    if (peer.isLanReachable) return;
    unawaited(_discoverStunPublicEndpoint());
    if (peer.publicUdpEndpoint.isNotEmpty) {
      _sendUdpHolePunchProbesToEndpoint(peer.publicUdpEndpoint, peer.deviceId);
    }
    if (_isWanConnected && _publicUdpEndpoint.isNotEmpty) {
      _publishWanJson(_wanPeerInboxTopic(peer.deviceId), {
        'wanKind': 'p2p_punch',
        'senderId': _deviceId,
        'publicUdp': _publicUdpEndpoint,
        'needReply': true,
      });
    }
  }

  void _handleIncomingRawUdpPacket(Datagram dg) {
    final data = dg.data;
    if (data.isEmpty) return;

    // 1. STUN Binding Success Response (`0x01 0x01`)
    if (data.length >= 20 && data[0] == 0x01 && data[1] == 0x01) {
      final stunRes = tryParseStunBindingResponse(data);
      if (stunRes != null) {
        final nextEp = '${stunRes.ip}:${stunRes.port}';
        if (nextEp != _publicUdpEndpoint) {
          _publicUdpEndpoint = nextEp;
          notifyListeners();
        }
      }
      return;
    }

    // 2. `LGP2` Direct Encrypted P2P UDP Data Channel Packet
    if (data.length >= 29 &&
        data[0] == 0x4C &&
        data[1] == 0x47 &&
        data[2] == 0x50 &&
        data[3] == 0x32) {
      final lgw2 = Uint8List.sublistView(data, 4);
      final dec = decryptWanBinary(lgw2, _wanEncryptionKeyBytes);
      if (dec == null) return;
      if (dec.kind == 0x01) {
        try {
          final jsonStr = utf8.decode(dec.bytes, allowMalformed: true);
          final map = jsonDecode(jsonStr);
          if (map is Map<String, dynamic> && map.containsKey('p2pKind')) {
            _handleIncomingP2pUdpControlMap(map, dg.address, dg.port);
            return;
          }
        } catch (_) {}
      }
      _processDecryptedBinaryPayload(
        dec.kind,
        dec.bytes,
        transportSource: 'p2p_udp',
      );
      return;
    }

    // 3. LAN JSON UDP Broadcast Discovery
    _handleIncomingUdpDatagram(dg);
  }

  void _handleIncomingP2pUdpControlMap(
    Map<String, dynamic> map,
    InternetAddress remoteAddr,
    int remotePort,
  ) {
    final senderId = (map['senderId'] ?? '').toString();
    if (senderId.isEmpty || senderId == _deviceId) return;
    final nowMs = DateTime.now().millisecondsSinceEpoch;

    final session = _p2pUdpSessions.putIfAbsent(
      senderId,
      () => _P2pUdpPeerSession(
        peerId: senderId,
        address: remoteAddr,
        port: remotePort,
        lastAliveAtMs: nowMs,
      ),
    );
    session.address = remoteAddr;
    session.port = remotePort;
    session.lastAliveAtMs = nowMs;

    final existingPeer = _peers[senderId];
    if (existingPeer != null &&
        !existingPeer.isLanReachable &&
        existingPeer.directPathType != 'p2p_udp') {
      _upsertPeerNode(existingPeer.copyWith(directPathType: 'p2p_udp'));
    }

    final p2pKind = (map['p2pKind'] ?? '').toString();
    if (p2pKind == 'ping') {
      _sendP2pUdpJson(session, {
        'p2pKind': 'pong',
        'senderId': _deviceId,
        'ts': map['ts'],
      });
      return;
    }
    if (p2pKind == 'pong') {
      final sentTs = int.tryParse((map['ts'] ?? '').toString());
      if (sentTs != null) {
        final rtt = (nowMs - sentTs).clamp(1, 9999);
        session.rttMs = rtt;
        _activeViewerWanRttListeners[senderId]?.call(rtt, 'p2p_udp');
      }
      return;
    }
    if (p2pKind == 'frame_ack') {
      _acknowledgeWanFrame(senderId, map['seq'], udp: true);
      return;
    }
    if (p2pKind == 'ctrl') {
      final payload =
          map['payload'] is Map<String, dynamic>
              ? map['payload'] as Map<String, dynamic>
              : (map['payload'] is Map
                  ? Map<String, dynamic>.from(map['payload'] as Map)
                  : <String, dynamic>{});
      unawaited(
        _handleIncomingFastControlEnvelope(
          senderId: senderId,
          payload: payload,
          ctrlSeq: int.tryParse((map['seq'] ?? '').toString()),
          ctrlId: (map['ctrlId'] ?? '').toString(),
        ),
      );
      return;
    }
  }

  Map<String, dynamic> _buildLocalNodeInfoMap() {
    final allCandidates = <String>[..._globalIpv6Ips, ..._allLocalIps];
    return {
      'magic': 'LIUGUANG_PEER_V1',
      'deviceId': _deviceId,
      'deviceName': _deviceName,
      'platform': currentPlatformName,
      'host': _localIp,
      'candidateIps': allCandidates,
      if (_publicUdpEndpoint.isNotEmpty) 'publicUdp': _publicUdpEndpoint,
      'port': _listenPort,
      'isTv': getIsTvMode?.call() ?? false,
      'activeTabIndex': getActiveTabIndex?.call() ?? 0,
      'activeTabName': getActiveTabName?.call() ?? '影视片库',
      'nowPlayingTitle': getNowPlayingTitle?.call() ?? '',
      'isPlaying': getIsPlaying?.call() ?? false,
      'supportsDesktopCapture':
          supportsNativeDesktopCapture && _allowDesktopCapture,
      'allowRemoteControl': _allowRemoteControl,
      'lastSeenAtMs': DateTime.now().millisecondsSinceEpoch,
    };
  }

  Future<void> _broadcastPresence({bool requestReply = false}) async {
    final detected = await _detectAllLocalAddresses();
    if (detected.ipv4s.isNotEmpty) {
      _allLocalIps = detected.ipv4s;
      if (detected.ipv4s.first != _localIp) {
        _localIp = detected.ipv4s.first;
        notifyListeners();
      }
    }
    _globalIpv6Ips = detected.globalIpv6s;
    unawaited(_discoverStunPublicEndpoint());
    final infoMap = _buildLocalNodeInfoMap();

    // 1. LAN UDP Broadcast
    final sock = _udpSocket;
    if (sock != null) {
      final payloadBytes = utf8.encode(jsonEncode(infoMap));
      final targets = <String>{'255.255.255.255'};
      for (final ip in _allLocalIps) {
        final parts = ip.split('.');
        if (parts.length == 4 && parts[0] != '127') {
          targets.add('${parts[0]}.${parts[1]}.${parts[2]}.255');
        }
      }
      for (final targetIp in targets) {
        try {
          sock.send(payloadBytes, InternetAddress(targetIp), discoveryUdpPort);
        } catch (_) {}
      }
    }

    // 2. Cross-Network WAN Cloud Tunnel Presence Broadcast
    if (_wanEnabled && _isWanConnected) {
      _publishWanJson(_wanBroadcastTopic, {
        'wanKind': 'presence',
        'requestReply': requestReply,
        ...infoMap,
      });
    }
  }

  void _handleIncomingUdpDatagram(Datagram dg) {
    try {
      final text = utf8.decode(dg.data, allowMalformed: true).trim();
      if (!text.startsWith('{')) return;
      final rawMap = jsonDecode(text);
      if (rawMap is! Map<String, dynamic>) return;
      if (rawMap['magic'] != 'LIUGUANG_PEER_V1') return;
      final map =
          (rawMap['node'] is Map<String, dynamic>)
              ? rawMap['node'] as Map<String, dynamic>
              : rawMap;
      final peerId = (map['deviceId'] ?? '').toString().trim();
      if (peerId.isEmpty || peerId == _deviceId) return;

      final senderIp = dg.address.address;
      final existing = _peers[peerId];
      final keepExistingHost =
          existing != null &&
          existing.isLanReachable &&
          !existing.isIpv6Host &&
          existing.host.isNotEmpty &&
          existing.host != '127.0.0.1' &&
          DateTime.now().difference(existing.lastSeenAt).inSeconds < 18;
      final stableHost = keepExistingHost ? existing.host : senderIp;
      final node = PeerDeviceNode.fromJson(
        map,
        fallbackHost: stableHost,
        isManualOverride: existing?.isManual,
        isLanReachableOverride: true,
      ).copyWith(
        host: stableHost,
        scheme: 'http',
        directPathType: 'lan',
        isLanReachable: true,
        lastSeenAt: DateTime.now(),
      );
      _upsertPeerNode(node);
    } catch (_) {}
  }

  Future<void> refreshDiscoveryNow() async {
    if (_wanEnabled && !_isWanConnected) {
      unawaited(_connectWanBus());
    }
    _lastStunProbeAtMs = 0;
    await _broadcastPresence(requestReply: true);
    await _probeKnownPeers();
  }

  Future<void> _probeKnownPeers() async {
    final endpoints = <String, String?>{};
    for (final hp in _manualHostPorts) {
      endpoints[hp] = null;
    }
    for (final entry in _peers.entries) {
      final p = entry.value;
      if (p.isLocalSendPeer) continue;
      if (p.isLanReachable || p.isManual) {
        final prefix = p.scheme == 'https' ? 'https://' : '';
        endpoints['$prefix${p.formattedHost}:${p.port}'] = entry.key;
      } else {
        // Periodically re-probe advertised Global IPv6 / Virtual LAN IPs for automatic direct upgrade
        for (final cand in p.candidateIps) {
          if (cand.contains(':') || cand.startsWith('100.')) {
            endpoints['${formatHostForUri(cand)}:${p.port}'] = entry.key;
          }
        }
      }
    }
    for (final entry in endpoints.entries) {
      unawaited(_probeSingleEndpoint(entry.key, isManual: entry.value == null));
    }
  }

  /// Parses IPv4 (`192.168.1.8:18190`), IPv6 (`[240e:...]:18190` or `240e:...`),
  /// or domain/tunnel URLs (`https://my-pc.example.com`, `wss://...`).
  static ({String scheme, String host, int port})? parseEndpointSpec(
    String rawInput,
  ) {
    var s = rawInput.trim();
    if (s.isEmpty) return null;
    String scheme = 'http';
    final lower = s.toLowerCase();
    if (lower.startsWith('https://') || lower.startsWith('wss://')) {
      scheme = 'https';
      s = s.replaceFirst(RegExp(r'^(https|wss)://', caseSensitive: false), '');
    } else if (lower.startsWith('http://') || lower.startsWith('ws://')) {
      scheme = 'http';
      s = s.replaceFirst(RegExp(r'^(http|ws)://', caseSensitive: false), '');
    }
    s = s.split('/').first.trim();
    if (s.isEmpty) return null;

    String host = '';
    int port = scheme == 'https' ? 443 : defaultHttpPort;

    if (s.startsWith('[')) {
      final closeIdx = s.indexOf(']');
      if (closeIdx <= 1) return null;
      host = s.substring(1, closeIdx).trim();
      final rest = s.substring(closeIdx + 1).trim();
      if (rest.startsWith(':') && rest.length > 1) {
        port = int.tryParse(rest.substring(1)) ?? port;
      }
    } else {
      final firstColon = s.indexOf(':');
      final lastColon = s.lastIndexOf(':');
      if (firstColon > 0 && firstColon == lastColon) {
        // Single colon: `host:port`
        host = s.substring(0, firstColon).trim();
        port = int.tryParse(s.substring(firstColon + 1).trim()) ?? port;
      } else if (firstColon != lastColon) {
        // Bare unbracketed IPv6 literal like `240e:3a1:1234::1`
        host = s;
        port = defaultHttpPort;
      } else {
        host = s;
      }
    }
    if (host.isEmpty) return null;
    return (scheme: scheme, host: host, port: port);
  }

  static bool _isPrivateLanIpv4(String host) {
    if (host.startsWith('192.168.') || host.startsWith('10.')) return true;
    if (host.startsWith('172.')) {
      final second = int.tryParse(host.split('.').elementAtOrNull(1) ?? '');
      if (second != null && second >= 16 && second <= 31) return true;
    }
    return false;
  }

  Future<PeerDeviceNode?> _probeSingleEndpoint(
    String hostPort, {
    bool isManual = false,
  }) async {
    final spec = parseEndpointSpec(hostPort);
    if (spec == null) return null;
    final formattedHost = formatHostForUri(spec.host);

    try {
      final omitPort =
          (spec.scheme == 'https' && spec.port == 443) ||
          (spec.scheme == 'http' && spec.port == 80);
      final authority =
          omitPort ? formattedHost : '$formattedHost:${spec.port}';
      final uri = Uri.parse('${spec.scheme}://$authority/api/peer/info');
      final req = await _httpClient
          .getUrl(uri)
          .timeout(const Duration(milliseconds: 2800));
      final resp = await req.close().timeout(
        const Duration(milliseconds: 2800),
      );
      if (resp.statusCode != HttpStatus.ok) {
        await resp.drain<void>();
        return null;
      }
      final body = await utf8.decoder.bind(resp).join();
      final rawDecoded = jsonDecode(body);
      if (rawDecoded is! Map<String, dynamic>) return null;
      final decoded =
          (rawDecoded['node'] is Map<String, dynamic>)
              ? rawDecoded['node'] as Map<String, dynamic>
              : rawDecoded;
      final peerId = (decoded['deviceId'] ?? '').toString().trim();
      if (peerId.isEmpty || peerId == _deviceId) return null;
      final existing = _peers[peerId];
      // Prefer physical LAN IPv4 over IPv6 when both are reachable, otherwise upgrade to IPv6/domain!
      final keepExistingLanIpv4 =
          !isManual &&
          existing != null &&
          existing.isLanReachable &&
          !existing.isIpv6Host &&
          _isPrivateLanIpv4(existing.host) &&
          DateTime.now().difference(existing.lastSeenAt).inSeconds < 18;
      final stableHost = keepExistingLanIpv4 ? existing.host : spec.host;
      final stablePort = keepExistingLanIpv4 ? existing.port : spec.port;
      final stableScheme = keepExistingLanIpv4 ? existing.scheme : spec.scheme;
      final pathType =
          stableHost.contains(':')
              ? 'ipv6'
              : (stableScheme == 'https' || !_isPrivateLanIpv4(stableHost)
                  ? 'domain'
                  : 'lan');
      final node = PeerDeviceNode.fromJson(
        decoded,
        fallbackHost: stableHost,
        isManualOverride: isManual || (existing?.isManual ?? false),
        isLanReachableOverride: true,
      ).copyWith(
        host: stableHost,
        port: stablePort,
        scheme: stableScheme,
        directPathType: pathType,
        isLanReachable: true,
        lastSeenAt: DateTime.now(),
      );
      _upsertPeerNode(node, forceNotify: isManual);
      return node;
    } catch (_) {
      return null;
    }
  }

  /// Manually connects a peer client by IPv4, `[IPv6]:Port`, `https://domain` Tunnel,
  /// or `lgpeer://...` Cross-Network Invite Token!
  Future<PeerDeviceNode?> addManualPeer(String hostOrUrl) async {
    final trimmed = hostOrUrl.trim();
    if (trimmed.isEmpty) return null;

    // 1. Check if input is a `lgpeer://...` Cross-Network Invite Code
    final invite = parseCrossNetworkInviteCode(trimmed);
    if (invite != null) {
      final broker = (invite['broker'] ?? '').toString().trim();
      if (broker.isNotEmpty) {
        await setCustomWanBrokerUrl(broker);
      }
      final code = (invite['code'] ?? '').toString().trim();
      if (code.isNotEmpty) {
        if (!_wanEnabled) {
          await setWanEnabled(true);
        }
        await setPairingCode(code);
      }
      final peerId = (invite['id'] ?? '').toString().trim();
      final peerName = (invite['name'] ?? '跨网受邀设备').toString().trim();
      final peerPlat = (invite['plat'] ?? 'remote').toString().trim();
      final peerPort =
          int.tryParse((invite['port'] ?? defaultHttpPort).toString()) ??
          defaultHttpPort;
      final peerUdp = (invite['udp'] ?? '').toString().trim();
      final epsRaw = invite['eps'];
      final eps =
          epsRaw is List
              ? epsRaw
                  .map((e) => e.toString().trim())
                  .where((e) => e.isNotEmpty)
                  .toList()
              : const <String>[];

      // Try direct probing all advertised endpoints (IPv6 / Virtual LAN / Public IP) in parallel first
      if (eps.isNotEmpty) {
        final results = await Future.wait(
          eps.map((ep) => _probeSingleEndpoint(ep, isManual: true)),
        );
        for (final r in results) {
          if (r != null) {
            _saveManualEndpointString('${r.formattedHost}:${r.port}');
            return r;
          }
        }
      }

      // Register cross-network WAN/P2P peer node immediately & trigger discovery + UDP hole punch
      if (peerId.isNotEmpty && peerId != _deviceId) {
        final wanNode = PeerDeviceNode(
          deviceId: peerId,
          deviceName: peerName,
          platform: peerPlat,
          host: eps.isNotEmpty ? eps.first.split(':').first : '跨网云端',
          port: peerPort,
          lastSeenAt: DateTime.now(),
          isManual: true,
          isLanReachable: false,
          publicUdpEndpoint: peerUdp,
        );
        _upsertPeerNode(wanNode, forceNotify: true);
        initiateP2pUdpHolePunch(wanNode);
        unawaited(refreshDiscoveryNow());
        return wanNode;
      }
      await refreshDiscoveryNow();
      return _peers.values.firstOrNull;
    }

    // 2. Direct IPv4 / IPv6 / HTTPS Domain endpoint
    final spec = parseEndpointSpec(trimmed);
    if (spec == null) return null;
    final prefix = spec.scheme == 'https' ? 'https://' : '';
    final normalized = '$prefix${formatHostForUri(spec.host)}:${spec.port}';
    final node = await _probeSingleEndpoint(normalized, isManual: true);
    if (node != null) {
      final savedEntry =
          '${node.scheme == "https" ? "https://" : ""}${node.formattedHost}:${node.port}';
      _saveManualEndpointString(savedEntry);
    }
    return node;
  }

  void _saveManualEndpointString(String entry) {
    _manualHostPorts.add(entry);
    unawaited(() async {
      try {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setStringList(
          _prefManualPeersKey,
          _manualHostPorts.toList(),
        );
      } catch (_) {}
    }());
  }

  Future<void> removePeer(String peerId) async {
    _p2pUdpSessions.remove(peerId);
    final removed = _peers.remove(peerId);
    if (removed != null) {
      _manualHostPorts.remove('${removed.host}:${removed.port}');
      _manualHostPorts.remove('${removed.formattedHost}:${removed.port}');
      _manualHostPorts.remove(
        'https://${removed.formattedHost}:${removed.port}',
      );
      try {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setStringList(
          _prefManualPeersKey,
          _manualHostPorts.toList(),
        );
      } catch (_) {}
      notifyListeners();
    }
  }

  // ===========================================================================
  // Screen Capture (OS Full Desktop + In-App RepaintBoundary)
  // ===========================================================================

  Future<Map<String, bool>> checkMacDesktopPermissions({
    bool prompt = false,
  }) async {
    if (kIsWeb ||
        (!Platform.isMacOS && !Platform.isWindows && !Platform.isAndroid)) {
      return const {'screenCapture': true, 'accessibility': true};
    }
    try {
      final res = await NativeUtilsChannelHub.channel
          .invokeMapMethod<String, dynamic>(
            prompt ? 'requestDesktopPermissions' : 'checkDesktopPermissions',
          );
      return {
        'screenCapture': res?['screenCapture'] == true,
        'accessibility': res?['accessibility'] == true,
      };
    } catch (_) {
      if (!kIsWeb && Platform.isWindows) {
        return const {'screenCapture': true, 'accessibility': true};
      }
      return const {'screenCapture': false, 'accessibility': false};
    }
  }

  /// Minimizes the local app window so the remote controller immediately sees
  /// the underlying OS desktop and other applications instead of this app's window.
  Future<bool> minimizeLocalAppWindow() async {
    if (kIsWeb) return false;
    if (Platform.isMacOS || Platform.isWindows) {
      try {
        final ok = await NativeUtilsChannelHub.channel.invokeMethod<bool>(
          'minimizeAppWindow',
        );
        if (ok == true) return true;
      } catch (_) {}
    }
    if (Platform.isWindows) {
      return _injectWindowsDesktopKey(keyName: 'minimize_app');
    }
    if (Platform.isLinux) {
      return _injectLinuxDesktopKey(keyName: 'show_desktop');
    }
    return false;
  }

  /// Captures a screen frame in either `'desktop'` (full OS desktop / full device screen) or `'app'` (Flutter window) mode.
  Future<
    ({
      Uint8List bytes,
      String mimeType,
      String actualMode,
      int width,
      int height,
      int displayCount,
    })?
  >
  captureLocalScreenFrame({
    String mode = 'auto',
    int maxWidth = 1280,
    int quality = 72,
    int displayIndex = -1,
  }) async {
    final wantDesktop =
        (mode == 'desktop' || mode == 'auto') &&
        _allowDesktopCapture &&
        supportsNativeDesktopCapture;

    if (wantDesktop &&
        !kIsWeb &&
        (Platform.isMacOS || Platform.isWindows || Platform.isAndroid)) {
      try {
        final res = await NativeUtilsChannelHub.channel
            .invokeMapMethod<String, dynamic>('captureDesktopScreenJpeg', {
              'maxWidth': maxWidth,
              'quality': quality,
              'displayIndex': displayIndex,
            })
            .timeout(const Duration(milliseconds: 2200));
        final rawBytes = res?['bytes'];
        final Uint8List? bytes =
            rawBytes is Uint8List
                ? rawBytes
                : (rawBytes is List
                    ? Uint8List.fromList(rawBytes.cast<int>())
                    : null);
        if (bytes != null && bytes.isNotEmpty) {
          final w = int.tryParse((res?['width'] ?? 1280).toString()) ?? 1280;
          final h = int.tryParse((res?['height'] ?? 720).toString()) ?? 720;
          final dispCount =
              (int.tryParse((res?['displayCount'] ?? 1).toString()) ?? 1).clamp(
                1,
                15,
              );
          return (
            bytes: bytes,
            mimeType: 'image/jpeg',
            actualMode: 'desktop',
            width: w,
            height: h,
            displayCount: dispCount,
          );
        }
      } catch (_) {}
    }

    if (wantDesktop && !kIsWeb && Platform.isWindows) {
      final winFrame = await _captureWindowsDesktopScreen(
        maxWidth: maxWidth,
        quality: quality,
        displayIndex: displayIndex,
      );
      if (winFrame != null) return winFrame;
    }

    if (wantDesktop && !kIsWeb && Platform.isLinux) {
      final linuxFrame = await _captureLinuxDesktopScreen(
        maxWidth: maxWidth,
        quality: quality,
      );
      if (linuxFrame != null) return linuxFrame;
    }

    return _captureAppRepaintBoundaryFrame(maxWidth: maxWidth);
  }

  static String _encodePowerShellCommand(String script) {
    final codeUnits = script.codeUnits;
    final utf16Le = Uint8List(codeUnits.length * 2);
    for (int i = 0; i < codeUnits.length; i++) {
      final u = codeUnits[i];
      utf16Le[i * 2] = u & 0xFF;
      utf16Le[i * 2 + 1] = (u >> 8) & 0xFF;
    }
    return base64Encode(utf16Le);
  }

  Future<Process?> _ensureWindowsDesktopDaemon() async {
    if (kIsWeb || !Platform.isWindows) return null;
    if (_winDaemonProc != null) return _winDaemonProc;
    if (_winDaemonStarting != null) return _winDaemonStarting;

    final completer = Completer<Process?>();
    _winDaemonStarting = completer.future;

    try {
      const bootstrapScript = r'''
$ErrorActionPreference = 'SilentlyContinue'
Add-Type -AssemblyName System.Windows.Forms,System.Drawing
Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public class LgWin32Remote {
  [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
  [DllImport("user32.dll")] public static extern bool SetCursorPos(int X, int Y);
  [DllImport("user32.dll")] public static extern void mouse_event(int dwFlags, int dx, int dy, int cButtons, int dwExtraInfo);
  [DllImport("user32.dll")] public static extern void keybd_event(byte bVk, byte bScan, int dwFlags, int dwExtraInfo);
  [DllImport("user32.dll")] public static extern int GetSystemMetrics(int nIndex);
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
  [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
}
"@
[LgWin32Remote]::SetProcessDPIAware() | Out-Null
$jpegCodec = [System.Drawing.Imaging.ImageCodecInfo]::GetImageEncoders() | Where-Object { $_.MimeType -eq 'image/jpeg' } | Select-Object -First 1
$shellApp = $null
$activeBounds = [System.Windows.Forms.SystemInformation]::VirtualScreen

while (($line = [Console]::In.ReadLine()) -ne $null) {
  if ([string]::IsNullOrWhiteSpace($line)) { continue }
  $parts = $line.Split('|')
  $cmd = $parts[0]
  if ($cmd -eq 'CAP' -and $parts.Length -ge 4) {
    $id = $parts[1]
    $maxW = [int]$parts[2]
    $qual = [long]$parts[3]
    $dispIdx = if ($parts.Length -ge 5) { [int]$parts[4] } else { -1 }
    try {
      $screens = [System.Windows.Forms.Screen]::AllScreens
      $dispCnt = [Math]::Max(1, $screens.Length)
      if ($dispIdx -ge 0 -and $dispIdx -lt $screens.Length) {
        $b = $screens[$dispIdx].Bounds
      } else {
        $b = [System.Windows.Forms.SystemInformation]::VirtualScreen
        if ($b.Width -le 0 -or $b.Height -le 0) {
          $b = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
        }
      }
      $activeBounds = $b
      $sx = $b.X; $sy = $b.Y
      $sw = [Math]::Max(1, $b.Width); $sh = [Math]::Max(1, $b.Height)
      $scale = [Math]::Min(1.0, [double]$maxW / [double]$sw)
      $dw = [Math]::Max(1, [int]($sw * $scale))
      $dh = [Math]::Max(1, [int]($sh * $scale))
      $outBmp = New-Object System.Drawing.Bitmap($dw, $dh)
      $g = [System.Drawing.Graphics]::FromImage($outBmp)
      $g.CompositingQuality = [System.Drawing.Drawing2D.CompositingQuality]::HighSpeed
      if ($qual -ge 86) {
        $g.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
      } else {
        $g.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::Bilinear
      }
      $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::None
      if ($scale -ge 0.999) {
        $g.CopyFromScreen($sx, $sy, 0, 0, (New-Object System.Drawing.Size($sw, $sh)))
      } else {
        $bmp = New-Object System.Drawing.Bitmap($sw, $sh)
        $gFull = [System.Drawing.Graphics]::FromImage($bmp)
        $gFull.CopyFromScreen($sx, $sy, 0, 0, (New-Object System.Drawing.Size($sw, $sh)))
        $gFull.Dispose()
        $g.DrawImage($bmp, 0, 0, $dw, $dh)
        $bmp.Dispose()
      }
      $g.Dispose()
      $ms = New-Object System.IO.MemoryStream
      $ep = New-Object System.Drawing.Imaging.EncoderParameters(1)
      $ep.Param[0] = New-Object System.Drawing.Imaging.EncoderParameter([System.Drawing.Imaging.Encoder]::Quality, $qual)
      $outBmp.Save($ms, $jpegCodec, $ep)
      $outBmp.Dispose()
      $ep.Dispose()
      $b64 = [Convert]::ToBase64String($ms.ToArray())
      $ms.Dispose()
      [Console]::Out.WriteLine("FRAME|$id|$dw|$dh|$dispCnt|$b64")
      [Console]::Out.Flush()
    } catch {
      [Console]::Out.WriteLine("ERR|$id|cap")
      [Console]::Out.Flush()
    }
  } elseif ($cmd -eq 'MOUSE' -and $parts.Length -ge 7) {
    $id = $parts[1]
    $mtype = $parts[2]
    $nx = [double]$parts[3]
    $ny = [double]$parts[4]
    $dx = [int]$parts[5]
    $dy = [int]$parts[6]
    try {
      $b = $activeBounds
      $sw = [Math]::Max(1, $b.Width)
      $sh = [Math]::Max(1, $b.Height)
      $x = $b.X + [int]([Math]::Round($nx * ($sw - 1)))
      $y = $b.Y + [int]([Math]::Round($ny * ($sh - 1)))
      [LgWin32Remote]::SetCursorPos($x, $y) | Out-Null
      switch ($mtype) {
        'move' { [LgWin32Remote]::mouse_event(0x0001, 0, 0, 0, 0) }
        'drag' { [LgWin32Remote]::mouse_event(0x0001, 0, 0, 0, 0) }
        'tap' { [LgWin32Remote]::mouse_event(0x0002, 0, 0, 0, 0); [LgWin32Remote]::mouse_event(0x0004, 0, 0, 0, 0) }
        'double_tap' {
          [LgWin32Remote]::mouse_event(0x0002, 0, 0, 0, 0); [LgWin32Remote]::mouse_event(0x0004, 0, 0, 0, 0)
          [LgWin32Remote]::mouse_event(0x0002, 0, 0, 0, 0); [LgWin32Remote]::mouse_event(0x0004, 0, 0, 0, 0)
        }
        'right_click' { [LgWin32Remote]::mouse_event(0x0008, 0, 0, 0, 0); [LgWin32Remote]::mouse_event(0x0010, 0, 0, 0, 0) }
        'right_down' { [LgWin32Remote]::mouse_event(0x0008, 0, 0, 0, 0) }
        'right_up' { [LgWin32Remote]::mouse_event(0x0010, 0, 0, 0, 0) }
        'middle_click' { [LgWin32Remote]::mouse_event(0x0020, 0, 0, 0, 0); [LgWin32Remote]::mouse_event(0x0040, 0, 0, 0, 0) }
        'down' { [LgWin32Remote]::mouse_event(0x0002, 0, 0, 0, 0) }
        'up' { [LgWin32Remote]::mouse_event(0x0004, 0, 0, 0, 0) }
        'scroll' {
          if ($dy -ne 0) { [LgWin32Remote]::mouse_event(0x0800, 0, 0, ($dy * 3), 0) }
          if ($dx -ne 0) { [LgWin32Remote]::mouse_event(0x01000, 0, 0, ($dx * 3), 0) }
        }
      }
    } catch {}
    [Console]::Out.WriteLine("OK|$id|1")
    [Console]::Out.Flush()
  } elseif ($cmd -eq 'KEY' -and $parts.Length -ge 3) {
    $id = $parts[1]
    $k = $parts[2]
    try {
      if ($k -eq 'show_desktop' -or $k -eq 'win+d') {
        if ($null -eq $shellApp) { $shellApp = New-Object -ComObject Shell.Application }
        $shellApp.ToggleDesktop()
      } elseif ($k -eq 'minimize_app' -or $k -eq 'hide_app') {
        $fg = [LgWin32Remote]::GetForegroundWindow()
        if ($fg -ne [IntPtr]::Zero) { [LgWin32Remote]::ShowWindow($fg, 6) | Out-Null }
      } elseif ($k -eq 'mission_control' -or $k -eq 'win+tab') {
        [LgWin32Remote]::keybd_event(0x5B, 0, 0, 0)
        [LgWin32Remote]::keybd_event(0x09, 0, 0, 0)
        [LgWin32Remote]::keybd_event(0x09, 0, 2, 0)
        [LgWin32Remote]::keybd_event(0x5B, 0, 2, 0)
      } else {
        [System.Windows.Forms.SendKeys]::SendWait($k)
      }
    } catch {}
    [Console]::Out.WriteLine("OK|$id|1")
    [Console]::Out.Flush()
  } elseif ($cmd -eq 'TEXT' -and $parts.Length -ge 3) {
    $id = $parts[1]
    $b64 = $parts[2]
    try {
      $txt = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($b64))
      [System.Windows.Forms.SendKeys]::SendWait($txt)
    } catch {}
    [Console]::Out.WriteLine("OK|$id|1")
    [Console]::Out.Flush()
  }
}
''';
      final proc = await Process.start('powershell', [
        '-NoProfile',
        '-NoLogo',
        '-NonInteractive',
        '-EncodedCommand',
        _encodePowerShellCommand(bootstrapScript),
      ]);
      _winDaemonProc = proc;

      proc.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen(
            (line) {
              final trimmed = line.trim();
              if (trimmed.isEmpty) return;
              final sep1 = trimmed.indexOf('|');
              if (sep1 <= 0) return;
              final prefix = trimmed.substring(0, sep1);
              final rest = trimmed.substring(sep1 + 1);
              final sep2 = rest.indexOf('|');
              final reqId = sep2 >= 0 ? rest.substring(0, sep2) : rest;
              final payload = sep2 >= 0 ? rest.substring(sep2 + 1) : '';
              final pending = _winDaemonPending.remove(reqId);
              if (pending != null && !pending.isCompleted) {
                pending.complete('$prefix|$payload');
              }
            },
            onDone: () {
              _winDaemonProc = null;
              _winDaemonStarting = null;
              for (final c in _winDaemonPending.values) {
                if (!c.isCompleted) c.complete('');
              }
              _winDaemonPending.clear();
            },
            onError: (_) {
              _winDaemonProc = null;
              _winDaemonStarting = null;
            },
          );
      proc.stderr.drain<void>();

      completer.complete(proc);
      return proc;
    } catch (_) {
      _winDaemonProc = null;
      _winDaemonStarting = null;
      completer.complete(null);
      return null;
    }
  }

  Future<String?> _sendWinDaemonCommand(
    String cmdPrefix,
    List<String> args, {
    Duration timeout = const Duration(milliseconds: 1800),
  }) async {
    final proc = await _ensureWindowsDesktopDaemon();
    if (proc == null) return null;
    final reqId = 'r${++_winDaemonReqSeq}';
    final completer = Completer<String>();
    _winDaemonPending[reqId] = completer;
    try {
      proc.stdin.writeln('$cmdPrefix|$reqId|${args.join('|')}');
      return await completer.future.timeout(timeout);
    } catch (_) {
      _winDaemonPending.remove(reqId);
      return null;
    }
  }

  Future<
    ({
      Uint8List bytes,
      String mimeType,
      String actualMode,
      int width,
      int height,
      int displayCount,
    })?
  >
  _captureWindowsDesktopScreen({
    int maxWidth = 1280,
    int quality = 72,
    int displayIndex = -1,
  }) async {
    // 1. Fast Path: Persistent In-Memory PowerShell C# Worker Daemon (~15-25ms, zero disk I/O)
    try {
      final resp = await _sendWinDaemonCommand('CAP', [
        maxWidth.toString(),
        quality.toString(),
        displayIndex.toString(),
      ], timeout: const Duration(milliseconds: 1800));
      if (resp != null && resp.startsWith('FRAME|')) {
        final parts = resp.substring(6).split('|');
        if (parts.length >= 4) {
          final w = int.tryParse(parts[0]) ?? 1280;
          final h = int.tryParse(parts[1]) ?? 720;
          final dispCnt = (int.tryParse(parts[2]) ?? 1).clamp(1, 15);
          final b64 = parts[3].trim();
          if (b64.isNotEmpty) {
            final bytes = base64Decode(b64);
            if (bytes.isNotEmpty) {
              return (
                bytes: bytes,
                mimeType: 'image/jpeg',
                actualMode: 'desktop',
                width: w,
                height: h,
                displayCount: dispCnt,
              );
            }
          }
        }
      }
    } catch (_) {}

    // 2. Fallback: One-shot PowerShell with -EncodedCommand and VirtualScreen support
    try {
      final script = '''
Add-Type -AssemblyName System.Windows.Forms,System.Drawing
\$screens = [System.Windows.Forms.Screen]::AllScreens
\$dispCnt = [Math]::Max(1, \$screens.Length)
if ($displayIndex -ge 0 -and $displayIndex -lt \$screens.Length) {
  \$b = \$screens[$displayIndex].Bounds
} else {
  \$b = [System.Windows.Forms.SystemInformation]::VirtualScreen
  if (\$b.Width -le 0 -or \$b.Height -le 0) { \$b = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds }
}
\$bmp = New-Object System.Drawing.Bitmap(\$b.Width, \$b.Height)
\$g = [System.Drawing.Graphics]::FromImage(\$bmp)
\$g.CopyFromScreen(\$b.Location, [System.Drawing.Point]::Empty, \$b.Size)
\$g.Dispose()
\$scale = [Math]::Min(1.0, $maxWidth.0 / \$b.Width)
\$dw = [Math]::Max(1, [int](\$b.Width * \$scale))
\$dh = [Math]::Max(1, [int](\$b.Height * \$scale))
\$out = New-Object System.Drawing.Bitmap(\$bmp, \$dw, \$dh)
\$bmp.Dispose()
\$ms = New-Object System.IO.MemoryStream
\$codec = [System.Drawing.Imaging.ImageCodecInfo]::GetImageEncoders() | Where-Object { \$_.MimeType -eq 'image/jpeg' } | Select-Object -First 1
\$ep = New-Object System.Drawing.Imaging.EncoderParameters(1)
\$ep.Param[0] = New-Object System.Drawing.Imaging.EncoderParameter([System.Drawing.Imaging.Encoder]::Quality, [long]$quality)
\$out.Save(\$ms, \$codec, \$ep)
\$out.Dispose()
\$b64 = [Convert]::ToBase64String(\$ms.ToArray())
\$ms.Dispose()
[Console]::Out.WriteLine("\$dw,\$dh,\$dispCnt,\$b64")
''';
      final res = await Process.run('powershell', [
        '-NoProfile',
        '-NonInteractive',
        '-EncodedCommand',
        _encodePowerShellCommand(script),
      ]).timeout(const Duration(seconds: 3));
      if (res.exitCode == 0) {
        final outStr = res.stdout.toString().trim();
        final c1 = outStr.indexOf(',');
        final c2 = c1 > 0 ? outStr.indexOf(',', c1 + 1) : -1;
        final c3 = c2 > 0 ? outStr.indexOf(',', c2 + 1) : -1;
        if (c1 > 0 && c2 > c1 && c3 > c2) {
          final w = int.tryParse(outStr.substring(0, c1)) ?? 1280;
          final h = int.tryParse(outStr.substring(c1 + 1, c2)) ?? 720;
          final dispCnt = (int.tryParse(outStr.substring(c2 + 1, c3)) ?? 1)
              .clamp(1, 15);
          final b64 = outStr.substring(c3 + 1).trim();
          if (b64.isNotEmpty) {
            final bytes = base64Decode(b64);
            if (bytes.isNotEmpty) {
              return (
                bytes: bytes,
                mimeType: 'image/jpeg',
                actualMode: 'desktop',
                width: w,
                height: h,
                displayCount: dispCnt,
              );
            }
          }
        }
      }
    } catch (_) {}
    return null;
  }

  Future<
    ({
      Uint8List bytes,
      String mimeType,
      String actualMode,
      int width,
      int height,
      int displayCount,
    })?
  >
  _captureLinuxDesktopScreen({int maxWidth = 1280, int quality = 72}) async {
    final tmpPath = '${Directory.systemTemp.path}/lg_linux_desk_$pid.jpg';
    for (final cmd in <List<String>>[
      ['scrot', '-o', '-q', '$quality', tmpPath],
      ['grim', '-t', 'jpeg', '-q', '$quality', tmpPath],
      [
        'import',
        '-window',
        'root',
        '-resize',
        '${maxWidth}x',
        '-quality',
        '$quality',
        tmpPath,
      ],
    ]) {
      try {
        final res = await Process.run(
          cmd.first,
          cmd.sublist(1),
        ).timeout(const Duration(seconds: 2));
        final f = File(tmpPath);
        if (res.exitCode == 0 && await f.exists()) {
          final bytes = await f.readAsBytes();
          try {
            await f.delete();
          } catch (_) {}
          if (bytes.isNotEmpty) {
            return (
              bytes: bytes,
              mimeType: 'image/jpeg',
              actualMode: 'desktop',
              width: maxWidth,
              height: (maxWidth * 9) ~/ 16,
              displayCount: 1,
            );
          }
        }
      } catch (_) {}
    }
    return null;
  }

  Future<
    ({
      Uint8List bytes,
      String mimeType,
      String actualMode,
      int width,
      int height,
      int displayCount,
    })?
  >
  _captureAppRepaintBoundaryFrame({int maxWidth = 1280}) async {
    try {
      final ctx = rootRepaintBoundaryKey.currentContext;
      if (ctx == null) return null;
      final renderObj = ctx.findRenderObject();
      if (renderObj is! RenderRepaintBoundary) return null;
      final logicalSize = renderObj.size;
      if (logicalSize.width <= 0 || logicalSize.height <= 0) return null;

      final targetWidth = maxWidth.clamp(480, 1920).toDouble();
      final pixelRatio = (targetWidth / logicalSize.width).clamp(0.5, 1.5);
      // Strict 600ms timeout prevents minimized Direct3D/Metal windows from ever wedging the stream!
      final image = await renderObj
          .toImage(pixelRatio: pixelRatio)
          .timeout(const Duration(milliseconds: 600));
      final byteData = await image
          .toByteData(format: ui.ImageByteFormat.png)
          .timeout(const Duration(milliseconds: 600));
      final w = image.width;
      final h = image.height;
      image.dispose();
      if (byteData == null) return null;
      return (
        bytes: byteData.buffer.asUint8List(),
        mimeType: 'image/png',
        actualMode: 'app',
        width: w,
        height: h,
        displayCount: 1,
      );
    } catch (_) {
      return null;
    }
  }

  @visibleForTesting
  Future<({Uint8List bytes, String captureMode, int width, int height})?>
  Function(PeerDeviceNode peer)?
  customFetchScreenForTesting;

  @visibleForTesting
  Future<bool> Function(PeerDeviceNode peer, Map<String, dynamic> payload)?
  customControlInterceptorForTesting;

  @visibleForTesting
  Future<Map<String, dynamic>?> Function(
    PeerDeviceNode peer,
    Map<String, dynamic> payload,
  )?
  customControlRpcInterceptorForTesting;

  @visibleForTesting
  PeerCrossNetworkStreamHandle? Function({
    required PeerDeviceNode peer,
    required String mode,
    required int maxWidth,
    required int quality,
    required int fps,
    required bool autoSharpen,
    required bool minimizeApp,
    required void Function(
      ({
        Uint8List bytes,
        String mode,
        int width,
        int height,
        int seq,
        String transport,
      }),
    )
    onFrame,
    void Function(int rttMs, String transport)? onRttUpdate,
  })?
  customCrossNetworkStreamForTesting;

  /// Opens a high-speed, zero-Base64 binary push stream across different networks
  /// (automatically negotiating STUN P2P UDP Hole-Punching + ChaCha20 Binary WAN Push Stream).
  PeerCrossNetworkStreamHandle? startCrossNetworkDesktopStream({
    required PeerDeviceNode peer,
    required String mode,
    required int maxWidth,
    required int quality,
    required int fps,
    int displayIndex = -1,
    bool autoSharpen = true,
    bool minimizeApp = false,
    required void Function(
      ({
        Uint8List bytes,
        String mode,
        int width,
        int height,
        int seq,
        String transport,
      }),
    )
    onFrame,
    void Function(int rttMs, String transport)? onRttUpdate,
    void Function(int displayCount, int displayIndex)? onDisplayMetadata,
  }) {
    final testHook = customCrossNetworkStreamForTesting;
    if (testHook != null) {
      return testHook(
        peer: peer,
        mode: mode,
        maxWidth: maxWidth,
        quality: quality,
        fps: fps,
        autoSharpen: autoSharpen,
        minimizeApp: minimizeApp,
        onFrame: onFrame,
        onRttUpdate: onRttUpdate,
      );
    }

    final p2p = _p2pUdpSessions[peer.deviceId];
    if (!_isWanConnected && !(p2p != null && p2p.isFresh)) {
      if (_wanEnabled) {
        unawaited(_connectWanBus());
      }
      return null;
    }

    final peerId = peer.deviceId;
    _activeViewerWanFrameListeners[peerId] = onFrame;
    if (onRttUpdate != null) {
      _activeViewerWanRttListeners[peerId] = onRttUpdate;
    }
    if (onDisplayMetadata != null) {
      _activeViewerWanDisplayMetaListeners[peerId] = onDisplayMetadata;
    }

    // Trigger simultaneous STUN P2P UDP hole-punching & IPv6/candidate direct upgrade probe
    initiateP2pUdpHolePunch(peer);
    for (final ip in <String>{peer.host, ...peer.candidateIps}) {
      if (ip.isNotEmpty && ip != '127.0.0.1' && ip != '::1') {
        unawaited(_probeSingleEndpoint('${formatHostForUri(ip)}:${peer.port}'));
      }
    }

    if (_isWanConnected) {
      _publishWanJson(_wanPeerInboxTopic(peerId), {
        'wanKind': 'wan_stream_start',
        'senderId': _deviceId,
        'mode': mode,
        'maxWidth': maxWidth,
        'quality': quality,
        'fps': fps,
        'displayIndex': displayIndex,
        'autoSharpen': autoSharpen,
        'minimizeApp': minimizeApp,
        if (_publicUdpEndpoint.isNotEmpty) 'publicUdp': _publicUdpEndpoint,
      });
    }

    String currentMode = mode;
    int currentMaxW = maxWidth;
    int currentQual = quality;
    int currentFps = fps;
    int currentDisplayIdx = displayIndex;
    bool currentSharpen = autoSharpen;
    bool closed = false;

    final keepaliveTimer = Timer.periodic(const Duration(milliseconds: 2000), (
      _,
    ) {
      if (closed) return;
      final nowTs = DateTime.now().millisecondsSinceEpoch;
      final activeP2p = _p2pUdpSessions[peerId];
      if (activeP2p != null && activeP2p.isFresh) {
        _sendP2pUdpJson(activeP2p, {
          'p2pKind': 'ping',
          'senderId': _deviceId,
          'ts': nowTs,
        });
      } else if (_isWanConnected) {
        _publishWanJson(_wanPeerInboxTopic(peerId), {
          'wanKind': 'wan_ping',
          'senderId': _deviceId,
          'ts': nowTs,
        });
      }
      // Keep subscriber session lease alive on remote host even when screen is static
      if (_isWanConnected) {
        _publishWanJson(_wanPeerInboxTopic(peerId), {
          'wanKind': 'wan_stream_ack',
          'senderId': _deviceId,
          'seq': -1,
        });
      }
    });

    void pushWanParams() {
      if (closed || !_isWanConnected) return;
      _publishWanJson(_wanPeerInboxTopic(peerId), {
        'wanKind': 'wan_stream_params',
        'senderId': _deviceId,
        'mode': currentMode,
        'maxWidth': currentMaxW,
        'quality': currentQual,
        'fps': currentFps,
        'displayIndex': currentDisplayIdx,
        'autoSharpen': currentSharpen,
      });
    }

    return PeerCrossNetworkStreamHandle(
      peerId: peerId,
      updateParams: ({
        required String mode,
        required int maxWidth,
        required int quality,
        required int fps,
        required bool autoSharpen,
      }) {
        if (closed ||
            (currentMode == mode &&
                currentMaxW == maxWidth &&
                currentQual == quality &&
                currentFps == fps &&
                currentSharpen == autoSharpen)) {
          return;
        }
        currentMode = mode;
        currentMaxW = maxWidth;
        currentQual = quality;
        currentFps = fps;
        currentSharpen = autoSharpen;
        pushWanParams();
      },
      updateDisplayIndex: (int nextDispIdx) {
        if (closed || currentDisplayIdx == nextDispIdx) return;
        currentDisplayIdx = nextDispIdx;
        pushWanParams();
      },
      close: () {
        if (closed) return;
        closed = true;
        keepaliveTimer.cancel();
        _activeViewerWanFrameListeners.remove(peerId);
        _activeViewerWanRttListeners.remove(peerId);
        _activeViewerWanDisplayMetaListeners.remove(peerId);
        if (_isWanConnected) {
          _publishWanJson(_wanPeerInboxTopic(peerId), {
            'wanKind': 'wan_stream_stop',
            'senderId': _deviceId,
          });
        }
      },
    );
  }

  /// Dispatches a non-blocking, pipelined 1-way remote control command over
  /// P2P UDP (`LGP2`, 0.5x RTT) or Encrypted WAN (`wan_fast_ctrl`) with sequence ordering.
  Future<bool> sendFastRemoteControl(
    PeerDeviceNode peer,
    Map<String, dynamic> payload,
  ) async {
    final testControlHook = customControlInterceptorForTesting;
    if (testControlHook != null) {
      return testControlHook(peer, payload);
    }
    if (peer.isLanReachable) {
      return sendRemoteControlCommand(peer, payload);
    }

    final seq = ++_outgoingFastCtrlSeq;
    final mType = (payload['type'] ?? '').toString();
    final isContinuousMove =
        payload['action'] == 'mouse' &&
        (mType == 'move' || mType == 'drag' || mType == 'scroll');
    final ctrlId =
        isContinuousMove
            ? ''
            : 'c_${DateTime.now().millisecondsSinceEpoch}_$seq';
    final fullPayload = {
      ...payload,
      'senderId': _deviceId,
      'senderName': _deviceName,
    };

    bool sentAny = false;
    final p2p = _p2pUdpSessions[peer.deviceId];
    if (p2p != null && p2p.isFresh) {
      _sendP2pUdpJson(p2p, {
        'p2pKind': 'ctrl',
        'senderId': _deviceId,
        'seq': seq,
        if (ctrlId.isNotEmpty) 'ctrlId': ctrlId,
        'payload': fullPayload,
      });
      sentAny = true;
      // For continuous mouse moves/drags/scrolls, direct P2P UDP alone gives lowest jitter;
      // for discrete clicks/keys, also mirror via WAN with `ctrlId` deduplication for 100% reliability!
      if (isContinuousMove) {
        return true;
      }
    }

    if (_isWanConnected) {
      _publishWanJson(_wanPeerInboxTopic(peer.deviceId), {
        'wanKind': 'wan_fast_ctrl',
        'senderId': _deviceId,
        'seq': seq,
        if (ctrlId.isNotEmpty) 'ctrlId': ctrlId,
        'payload': fullPayload,
      });
      return true;
    }
    return sentAny;
  }

  /// Fetches a live screen frame from a remote [peer] via LAN/IPv6 direct or Cross-Network WAN Tunnel.
  Future<({Uint8List bytes, String captureMode, int width, int height})?>
  fetchRemoteScreenFrame(
    PeerDeviceNode peer, {
    String mode = 'auto',
    int maxWidth = 1920,
    int quality = 78,
    int displayIndex = -1,
  }) async {
    final testScreenHook = customFetchScreenForTesting;
    if (testScreenHook != null) {
      return testScreenHook(peer);
    }
    if (peer.isLanReachable) {
      try {
        final uri = Uri.parse(
          '${peer.baseUrl}/api/peer/screen?mode=$mode&maxWidth=$maxWidth&quality=$quality&displayIndex=$displayIndex&t=${DateTime.now().millisecondsSinceEpoch}',
        );
        final req = await _httpClient
            .getUrl(uri)
            .timeout(const Duration(seconds: 3));
        final resp = await req.close().timeout(const Duration(seconds: 3));
        if (resp.statusCode == HttpStatus.ok) {
          final builder = BytesBuilder(copy: false);
          await for (final chunk in resp.timeout(const Duration(seconds: 5))) {
            builder.add(chunk);
          }
          final bytes = builder.takeBytes();
          if (bytes.isNotEmpty) {
            final actualMode = resp.headers.value('x-capture-mode') ?? mode;
            final w =
                int.tryParse(resp.headers.value('x-screen-width') ?? '') ??
                1280;
            final h =
                int.tryParse(resp.headers.value('x-screen-height') ?? '') ??
                720;
            return (bytes: bytes, captureMode: actualMode, width: w, height: h);
          }
        } else {
          await resp.drain<void>();
        }
      } catch (_) {}
    }

    // Fallback Cross-Network WAN Cloud Tunnel (respects requested resolution & clarity!)
    if (_isWanConnected) {
      final wanResp = await _sendWanRpcRequest(peer.deviceId, {
        'rpc': 'get_screen',
        'mode': mode,
        'maxWidth': maxWidth.clamp(640, 3840),
        'quality': quality.clamp(45, 94),
        'displayIndex': displayIndex,
      }, timeout: const Duration(seconds: 8));
      if (wanResp != null && wanResp['ok'] == true) {
        final b64 = (wanResp['bytesB64'] ?? '').toString();
        if (b64.isNotEmpty) {
          final bytes = base64Decode(b64);
          final actualMode = (wanResp['mode'] ?? mode).toString();
          final w = int.tryParse((wanResp['width'] ?? 1280).toString()) ?? 1280;
          final h = int.tryParse((wanResp['height'] ?? 720).toString()) ?? 720;
          return (bytes: bytes, captureMode: actualMode, width: w, height: h);
        }
      }
    }
    return null;
  }

  // ===========================================================================
  // Remote Control Injection (Receiving & Sending Mouse/Touch/Key/Media/Tab)
  // ===========================================================================

  Future<bool> sendRemoteControlCommand(
    PeerDeviceNode peer,
    Map<String, dynamic> payload,
  ) async {
    final testControlHook = customControlInterceptorForTesting;
    if (testControlHook != null) {
      return testControlHook(peer, payload);
    }
    final fullPayload = {
      ...payload,
      'senderId': _deviceId,
      'senderName': _deviceName,
    };
    if (peer.isLanReachable) {
      try {
        final uri = Uri.parse('${peer.baseUrl}/api/peer/control');
        final req = await _httpClient
            .postUrl(uri)
            .timeout(const Duration(seconds: 3));
        req.headers.contentType = ContentType.json;
        final bodyBytes = utf8.encode(jsonEncode(fullPayload));
        req.contentLength = bodyBytes.length;
        req.add(bodyBytes);
        final resp = await req.close().timeout(const Duration(seconds: 3));
        await resp.drain<void>();
        if (resp.statusCode == HttpStatus.ok) return true;
      } catch (_) {}
    }
    if (_isWanConnected) {
      final wanResp = await _sendWanRpcRequest(peer.deviceId, {
        'rpc': 'control',
        'payload': fullPayload,
      }, timeout: const Duration(seconds: 5));
      return wanResp != null && wanResp['ok'] == true;
    }
    return false;
  }

  Future<String?> fetchRemoteClipboardText(PeerDeviceNode peer) async {
    if (peer.isLanReachable) {
      try {
        final uri = Uri.parse('${peer.baseUrl}/api/peer/control');
        final req = await _httpClient
            .postUrl(uri)
            .timeout(const Duration(seconds: 3));
        req.headers.contentType = ContentType.json;
        final bodyBytes = utf8.encode(
          jsonEncode({
            'action': 'get_clipboard',
            'senderId': _deviceId,
            'senderName': _deviceName,
          }),
        );
        req.contentLength = bodyBytes.length;
        req.add(bodyBytes);
        final resp = await req.close().timeout(const Duration(seconds: 3));
        if (resp.statusCode == HttpStatus.ok) {
          final text = await utf8.decoder.bind(resp).join();
          final decoded = jsonDecode(text);
          if (decoded is Map) {
            return (decoded['clipboard'] ?? '').toString();
          }
        } else {
          await resp.drain<void>();
        }
      } catch (_) {}
    }
    if (_isWanConnected) {
      final wanResp = await _sendWanRpcRequest(peer.deviceId, {
        'rpc': 'control',
        'payload': {
          'action': 'get_clipboard',
          'senderId': _deviceId,
          'senderName': _deviceName,
        },
      });
      if (wanResp != null && wanResp['ok'] == true) {
        return (wanResp['clipboard'] ?? '').toString();
      }
    }
    return null;
  }

  Future<Map<String, dynamic>> _executeIncomingControlCommand(
    Map<String, dynamic> payload,
  ) async {
    final action = (payload['action'] ?? '').toString().trim();
    if (action == 'sync_clipboard_entry') {
      return _handleIncomingClipboardSyncCommand(payload);
    }
    if (action == 'get_clipboard_entry') {
      return _handleIncomingGetClipboardEntryCommand(payload);
    }
    if (action == 'cancel_clipboard_entry') {
      return _handleIncomingCancelClipboardEntryCommand(payload);
    }
    if (action == 'get_terminal_hosts') {
      return _handleIncomingGetTerminalHostsCommand(payload);
    }
    if (action == 'sync_terminal_hosts') {
      return _handleIncomingSyncTerminalHostsCommand(payload);
    }
    if (!_allowRemoteControl) {
      return {'ok': false, 'error': '对方设备已关闭远程控制权限'};
    }
    switch (action) {
      case 'mouse':
        final mType = (payload['type'] ?? 'tap').toString();
        if (mType == 'move' || mType == 'drag') {
          if (_isInjectingMouse) {
            _pendingMouseMovePayload = payload;
            return {'ok': true};
          }
          _isInjectingMouse = true;
          try {
            await _injectLocalPointerOrDesktopMouse(payload);
            while (_pendingMouseMovePayload != null) {
              final nextPayload = _pendingMouseMovePayload!;
              _pendingMouseMovePayload = null;
              await _injectLocalPointerOrDesktopMouse(nextPayload);
            }
          } finally {
            _isInjectingMouse = false;
          }
          return {'ok': true};
        }
        _pendingMouseMovePayload = null;
        await _injectLocalPointerOrDesktopMouse(payload);
        return {'ok': true};

      case 'minimize_app':
      case 'hide_app':
        await minimizeLocalAppWindow();
        return {'ok': true};

      case 'key':
        final keyName = (payload['key'] ?? '').toString().trim().toLowerCase();
        if (keyName == 'minimize_app' || keyName == 'hide_app') {
          await minimizeLocalAppWindow();
          return {'ok': true};
        }
        if (keyName == 'show_desktop' || keyName == 'win+d') {
          unawaited(minimizeLocalAppWindow());
        }
        final targetMode = (payload['targetMode'] ?? 'desktop').toString();
        await _injectLocalKeyAction(keyName, targetMode: targetMode);
        return {'ok': true};

      case 'text':
        final text = (payload['text'] ?? '').toString();
        final submit = payload['submit'] == true;
        final targetMode = (payload['targetMode'] ?? 'desktop').toString();
        await _injectLocalTextInput(
          text,
          submit: submit,
          targetMode: targetMode,
        );
        return {'ok': true};

      case 'switch_tab':
        final tabIdx = int.tryParse((payload['tabIndex'] ?? 0).toString()) ?? 0;
        onRemoteSelectTab?.call(tabIdx);
        return {'ok': true};

      case 'cast_media':
      case 'media_command':
        onRemoteCommandReceived?.call(action, payload);
        return {'ok': true};

      case 'set_clipboard':
        final text = (payload['text'] ?? '').toString();
        if (text.isNotEmpty) {
          final senderId = (payload['senderId'] ?? '').toString();
          final senderName = (payload['senderName'] ?? '远端设备').toString();
          final hash = PeerClipboardEntry.computeTextHash(text);
          _suppressClipboardEcho(hash);
          await _writeRawToLocalSystemClipboard(text: text);
          await _upsertClipboardHistoryEntry(
            PeerClipboardEntry(
              id: 'clip_${DateTime.now().millisecondsSinceEpoch}_${text.hashCode.abs()}',
              contentHash: hash,
              kind: PeerClipboardEntry.classifyTextKind(text),
              text: text,
              byteSize: utf8.encode(text).length,
              sourceDeviceId: senderId,
              sourceDeviceName: senderName,
              isFromRemote: true,
              createdAt: DateTime.now(),
              updatedAt: DateTime.now(),
            ),
            isUnreadRemote: !_isPeerScreenActive,
          );
        }
        return {'ok': true};

      case 'get_clipboard':
        final curText = await _readLocalSystemClipboardTextOnly();
        return {'ok': true, 'clipboard': curText};

      default:
        onRemoteCommandReceived?.call(action, payload);
        return {'ok': true};
    }
  }

  Future<void> _injectLocalPointerOrDesktopMouse(
    Map<String, dynamic> payload,
  ) async {
    final type = (payload['type'] ?? 'tap').toString();
    final nx = (double.tryParse((payload['nx'] ?? 0.5).toString()) ?? 0.5)
        .clamp(0.0, 1.0);
    final ny = (double.tryParse((payload['ny'] ?? 0.5).toString()) ?? 0.5)
        .clamp(0.0, 1.0);
    final deltaX = double.tryParse((payload['deltaX'] ?? 0).toString()) ?? 0.0;
    final deltaY = double.tryParse((payload['deltaY'] ?? 0).toString()) ?? 0.0;
    final targetMode = (payload['targetMode'] ?? 'desktop').toString();

    _lastRemoteCursorNormalized = Offset(nx, ny);
    _lastRemoteCursorAt = DateTime.now();

    final useOsDesktopControl =
        (targetMode == 'desktop' || targetMode == 'auto') &&
        _allowDesktopCapture &&
        supportsNativeDesktopCapture;

    if (useOsDesktopControl &&
        !kIsWeb &&
        (Platform.isMacOS || Platform.isWindows || Platform.isAndroid)) {
      try {
        final ok = await NativeUtilsChannelHub.channel
            .invokeMethod<bool>('injectDesktopMouseEvent', {
              'type': type,
              'nx': nx,
              'ny': ny,
              'deltaX': deltaX.round(),
              'deltaY': deltaY.round(),
            });
        if (ok == true) return;
      } catch (_) {}
    }

    if (useOsDesktopControl && !kIsWeb && Platform.isWindows) {
      if (await _injectWindowsDesktopMouse(
        type: type,
        nx: nx,
        ny: ny,
        deltaX: deltaX.round(),
        deltaY: deltaY.round(),
      )) {
        return;
      }
    }

    if (useOsDesktopControl && !kIsWeb && Platform.isLinux) {
      if (await _injectLinuxDesktopMouse(
        type: type,
        nx: nx,
        ny: ny,
        deltaY: deltaY.round(),
      )) {
        return;
      }
    }

    final ctx = rootRepaintBoundaryKey.currentContext;
    if (ctx == null || !ctx.mounted) return;
    final renderObj = ctx.findRenderObject();
    if (renderObj is! RenderBox || !renderObj.hasSize) return;
    final size = renderObj.size;
    final pos = Offset(nx * size.width, ny * size.height);
    final now = Duration(milliseconds: DateTime.now().millisecondsSinceEpoch);
    final binding = WidgetsBinding.instance;

    switch (type) {
      case 'tap':
        final p = ++_pointerIdCounter;
        binding.handlePointerEvent(
          PointerAddedEvent(timeStamp: now, position: pos, pointer: p),
        );
        binding.handlePointerEvent(
          PointerDownEvent(timeStamp: now, position: pos, pointer: p),
        );
        await Future<void>.delayed(const Duration(milliseconds: 35));
        binding.handlePointerEvent(
          PointerUpEvent(
            timeStamp: now + const Duration(milliseconds: 35),
            position: pos,
            pointer: p,
          ),
        );
        break;

      case 'double_tap':
        for (int i = 0; i < 2; i++) {
          final p = ++_pointerIdCounter;
          final t = now + Duration(milliseconds: i * 90);
          binding.handlePointerEvent(
            PointerDownEvent(timeStamp: t, position: pos, pointer: p),
          );
          await Future<void>.delayed(const Duration(milliseconds: 25));
          binding.handlePointerEvent(
            PointerUpEvent(
              timeStamp: t + const Duration(milliseconds: 25),
              position: pos,
              pointer: p,
            ),
          );
          if (i == 0) {
            await Future<void>.delayed(const Duration(milliseconds: 50));
          }
        }
        break;

      case 'right_click':
        final p = ++_pointerIdCounter;
        binding.handlePointerEvent(
          PointerDownEvent(
            timeStamp: now,
            position: pos,
            pointer: p,
            kind: PointerDeviceKind.mouse,
            buttons: kSecondaryMouseButton,
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 35));
        binding.handlePointerEvent(
          PointerUpEvent(
            timeStamp: now + const Duration(milliseconds: 35),
            position: pos,
            pointer: p,
            kind: PointerDeviceKind.mouse,
          ),
        );
        break;

      case 'down':
        final p = ++_pointerIdCounter;
        binding.handlePointerEvent(
          PointerDownEvent(timeStamp: now, position: pos, pointer: p),
        );
        break;

      case 'drag':
        binding.handlePointerEvent(
          PointerMoveEvent(
            timeStamp: now,
            position: pos,
            pointer: _pointerIdCounter,
            delta: Offset(deltaX, deltaY),
          ),
        );
        break;

      case 'up':
        binding.handlePointerEvent(
          PointerUpEvent(
            timeStamp: now,
            position: pos,
            pointer: _pointerIdCounter,
          ),
        );
        break;

      case 'scroll':
        binding.handlePointerEvent(
          PointerScrollEvent(
            timeStamp: now,
            position: pos,
            scrollDelta: Offset(-deltaX, -deltaY),
            kind: PointerDeviceKind.mouse,
          ),
        );
        break;
    }
  }

  Future<bool> _injectWindowsDesktopMouse({
    required String type,
    required double nx,
    required double ny,
    int deltaX = 0,
    required int deltaY,
  }) async {
    // 1. Fast Path: Persistent In-Memory PowerShell C# Worker Daemon (<1ms latency)
    try {
      final resp = await _sendWinDaemonCommand('MOUSE', [
        type,
        nx.toStringAsFixed(4),
        ny.toStringAsFixed(4),
        deltaX.toString(),
        deltaY.toString(),
      ], timeout: const Duration(milliseconds: 800));
      if (resp != null && resp.startsWith('OK|')) {
        return true;
      }
    } catch (_) {}

    // 2. Fallback: One-shot PowerShell with -EncodedCommand
    try {
      final script = '''
Add-Type -AssemblyName System.Windows.Forms
Add-Type -MemberDefinition '[DllImport("user32.dll")] public static extern void mouse_event(int dwFlags, int dx, int dy, int cButtons, int dwExtraInfo);' -Name WinMouse -Namespace Win32
\$b = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
\$x = [int](\$b.Width * $nx)
\$y = [int](\$b.Height * $ny)
[System.Windows.Forms.Cursor]::Position = New-Object System.Drawing.Point(\$x, \$y)
switch ('$type') {
  'tap' { [Win32.WinMouse]::mouse_event(0x0002, 0, 0, 0, 0); [Win32.WinMouse]::mouse_event(0x0004, 0, 0, 0, 0) }
  'double_tap' { [Win32.WinMouse]::mouse_event(0x0002, 0, 0, 0, 0); [Win32.WinMouse]::mouse_event(0x0004, 0, 0, 0, 0); [Win32.WinMouse]::mouse_event(0x0002, 0, 0, 0, 0); [Win32.WinMouse]::mouse_event(0x0004, 0, 0, 0, 0) }
  'right_click' { [Win32.WinMouse]::mouse_event(0x0008, 0, 0, 0, 0); [Win32.WinMouse]::mouse_event(0x0010, 0, 0, 0, 0) }
  'down' { [Win32.WinMouse]::mouse_event(0x0002, 0, 0, 0, 0) }
  'up' { [Win32.WinMouse]::mouse_event(0x0004, 0, 0, 0, 0) }
  'scroll' { [Win32.WinMouse]::mouse_event(0x0800, 0, 0, ${deltaY * 3}, 0) }
}
''';
      final res = await Process.run('powershell', [
        '-NoProfile',
        '-NonInteractive',
        '-EncodedCommand',
        _encodePowerShellCommand(script),
      ]).timeout(const Duration(seconds: 2));
      return res.exitCode == 0;
    } catch (_) {
      return false;
    }
  }

  Future<bool> _injectLinuxDesktopMouse({
    required String type,
    required double nx,
    required double ny,
    required int deltaY,
  }) async {
    try {
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      if (nowMs - _cachedLinuxGeomAtMs > 10000) {
        final geom = await Process.run('xdotool', ['getdisplaygeometry']);
        final parts = geom.stdout.toString().trim().split(RegExp(r'\s+'));
        if (parts.length >= 2) {
          _cachedLinuxDisplayWidth = int.tryParse(parts[0]) ?? 1920;
          _cachedLinuxDisplayHeight = int.tryParse(parts[1]) ?? 1080;
          _cachedLinuxGeomAtMs = nowMs;
        }
      }
      final x = (nx * _cachedLinuxDisplayWidth).round();
      final y = (ny * _cachedLinuxDisplayHeight).round();
      final args = <String>['mousemove', '$x', '$y'];
      if (type == 'tap') {
        args.addAll(['click', '1']);
      } else if (type == 'double_tap') {
        args.addAll(['click', '--repeat', '2', '1']);
      } else if (type == 'right_click') {
        args.addAll(['click', '3']);
      } else if (type == 'right_down') {
        args.addAll(['mousedown', '3']);
      } else if (type == 'right_up') {
        args.addAll(['mouseup', '3']);
      } else if (type == 'middle_click') {
        args.addAll(['click', '2']);
      } else if (type == 'down') {
        args.addAll(['mousedown', '1']);
      } else if (type == 'up') {
        args.addAll(['mouseup', '1']);
      } else if (type == 'scroll') {
        args.addAll(['click', deltaY < 0 ? '5' : '4']);
      }
      final res = await Process.run('xdotool', args);
      return res.exitCode == 0;
    } catch (_) {
      return false;
    }
  }

  Future<void> _injectLocalKeyAction(
    String keyName, {
    String targetMode = 'desktop',
  }) async {
    final useOsDesktopControl =
        (targetMode == 'desktop' || targetMode == 'auto') &&
        _allowDesktopCapture &&
        supportsNativeDesktopCapture;

    if (useOsDesktopControl &&
        !kIsWeb &&
        (Platform.isMacOS || Platform.isWindows || Platform.isAndroid)) {
      try {
        final handled = await NativeUtilsChannelHub.channel.invokeMethod<bool>(
          'injectDesktopKeyEvent',
          {'key': keyName},
        );
        if (handled == true) return;
      } catch (_) {}
    }

    if (useOsDesktopControl && !kIsWeb && Platform.isWindows) {
      if (await _injectWindowsDesktopKey(keyName: keyName)) return;
    }

    if (useOsDesktopControl && !kIsWeb && Platform.isLinux) {
      if (await _injectLinuxDesktopKey(keyName: keyName)) return;
    }

    final primary = FocusManager.instance.primaryFocus;
    switch (keyName) {
      case 'up':
        primary?.focusInDirection(TraversalDirection.up);
        break;
      case 'down':
        primary?.focusInDirection(TraversalDirection.down);
        break;
      case 'left':
        primary?.focusInDirection(TraversalDirection.left);
        break;
      case 'right':
        primary?.focusInDirection(TraversalDirection.right);
        break;
      case 'ok':
      case 'enter':
        final ctx = primary?.context;
        if (ctx != null && ctx.mounted) {
          final activateAction = Actions.maybeFind<ActivateIntent>(ctx);
          if (activateAction != null &&
              activateAction.isEnabled(const ActivateIntent())) {
            Actions.invoke(ctx, const ActivateIntent());
            return;
          }
          final buttonAction = Actions.maybeFind<ButtonActivateIntent>(ctx);
          if (buttonAction != null &&
              buttonAction.isEnabled(const ButtonActivateIntent())) {
            Actions.invoke(ctx, const ButtonActivateIntent());
            return;
          }
        }
        onRemoteCommandReceived?.call('key_action', {'key': 'enter'});
        break;
      case 'back':
      case 'escape':
        onRemoteCommandReceived?.call('key_action', {'key': 'back'});
        break;
      case 'home':
        onRemoteSelectTab?.call(0);
        break;
      case 'backspace':
      case 'delete':
        final editable =
            primary?.context?.findAncestorStateOfType<EditableTextState>();
        if (editable != null && editable.mounted) {
          final text = editable.textEditingValue.text;
          if (text.isNotEmpty) {
            final next = text.substring(0, text.length - 1);
            editable.userUpdateTextEditingValue(
              TextEditingValue(
                text: next,
                selection: TextSelection.collapsed(offset: next.length),
              ),
              SelectionChangedCause.keyboard,
            );
          }
        }
        break;
      default:
        onRemoteCommandReceived?.call('key_action', {'key': keyName});
        break;
    }
  }

  Future<bool> _injectWindowsDesktopKey({
    String keyName = '',
    String text = '',
  }) async {
    if (text.isNotEmpty) {
      try {
        final b64 = base64Encode(utf8.encode(text));
        final resp = await _sendWinDaemonCommand('TEXT', [
          b64,
        ], timeout: const Duration(milliseconds: 1000));
        if (resp != null && resp.startsWith('OK|')) {
          return true;
        }
      } catch (_) {}
    }

    final lowerKey = keyName.toLowerCase().trim();
    if (lowerKey == 'show_desktop' ||
        lowerKey == 'win+d' ||
        lowerKey == 'minimize_app' ||
        lowerKey == 'hide_app' ||
        lowerKey == 'mission_control' ||
        lowerKey == 'win+tab') {
      try {
        final resp = await _sendWinDaemonCommand('KEY', [
          lowerKey,
        ], timeout: const Duration(milliseconds: 1000));
        if (resp != null && resp.startsWith('OK|')) {
          return true;
        }
      } catch (_) {}
    }

    try {
      String sendKeyStr = text;
      if (sendKeyStr.isEmpty) {
        sendKeyStr = switch (lowerKey) {
          'enter' || 'ok' => '{ENTER}',
          'back' || 'escape' || 'esc' => '{ESC}',
          'tab' => '{TAB}',
          'space' || 'play_pause' => ' ',
          'backspace' => '{BACKSPACE}',
          'delete' || 'del' => '{DELETE}',
          'up' => '{UP}',
          'down' => '{DOWN}',
          'left' => '{LEFT}',
          'right' => '{RIGHT}',
          'home' => '{HOME}',
          'end' => '{END}',
          'pageup' => '{PGUP}',
          'pagedown' => '{PGDN}',
          'ctrl+c' || 'cmd+c' => '^c',
          'ctrl+v' || 'cmd+v' => '^v',
          'ctrl+x' || 'cmd+x' => '^x',
          'ctrl+a' || 'cmd+a' => '^a',
          'ctrl+z' || 'cmd+z' => '^z',
          'alt+tab' || 'cmd+tab' => '%{TAB}',
          'alt+f4' || 'cmd+q' => '%{F4}',
          _ => keyName,
        };
      }
      if (text.isEmpty && sendKeyStr.isNotEmpty) {
        final resp = await _sendWinDaemonCommand('KEY', [
          sendKeyStr,
        ], timeout: const Duration(milliseconds: 1000));
        if (resp != null && resp.startsWith('OK|')) {
          return true;
        }
      }
      if (lowerKey == 'show_desktop' || lowerKey == 'win+d') {
        final res = await Process.run('powershell', [
          '-NoProfile',
          '-NonInteractive',
          '-EncodedCommand',
          _encodePowerShellCommand(
            '(New-Object -ComObject Shell.Application).ToggleDesktop()',
          ),
        ]).timeout(const Duration(seconds: 2));
        return res.exitCode == 0;
      }
      final escaped = sendKeyStr.replaceAll("'", "''");
      final res = await Process.run('powershell', [
        '-NoProfile',
        '-NonInteractive',
        '-EncodedCommand',
        _encodePowerShellCommand(
          "Add-Type -AssemblyName System.Windows.Forms; [System.Windows.Forms.SendKeys]::SendWait('$escaped')",
        ),
      ]).timeout(const Duration(seconds: 2));
      return res.exitCode == 0;
    } catch (_) {
      return false;
    }
  }

  Future<bool> _injectLinuxDesktopKey({
    String keyName = '',
    String text = '',
  }) async {
    try {
      if (text.isNotEmpty) {
        final res = await Process.run('xdotool', ['type', '--', text]);
        return res.exitCode == 0;
      }
      final xKey = switch (keyName.toLowerCase()) {
        'enter' || 'ok' => 'Return',
        'back' || 'escape' || 'esc' => 'Escape',
        'tab' => 'Tab',
        'space' || 'play_pause' => 'space',
        'backspace' => 'BackSpace',
        'delete' || 'del' => 'Delete',
        'up' => 'Up',
        'down' => 'Down',
        'left' => 'Left',
        'right' => 'Right',
        'ctrl+c' || 'cmd+c' => 'ctrl+c',
        'ctrl+v' || 'cmd+v' => 'ctrl+v',
        'ctrl+a' || 'cmd+a' => 'ctrl+a',
        'ctrl+z' || 'cmd+z' => 'ctrl+z',
        'alt+tab' || 'cmd+tab' => 'alt+Tab',
        'show_desktop' || 'win+d' => 'super+d',
        _ => keyName,
      };
      final res = await Process.run('xdotool', ['key', xKey]);
      return res.exitCode == 0;
    } catch (_) {
      return false;
    }
  }

  Future<void> _injectLocalTextInput(
    String text, {
    bool submit = false,
    String targetMode = 'app',
  }) async {
    if (text.isEmpty) return;
    final useOsDesktopControl =
        (targetMode == 'desktop' || targetMode == 'auto') &&
        _allowDesktopCapture &&
        supportsNativeDesktopCapture;

    if (useOsDesktopControl &&
        !kIsWeb &&
        (Platform.isMacOS || Platform.isWindows || Platform.isAndroid)) {
      try {
        final ok = await NativeUtilsChannelHub.channel.invokeMethod<bool>(
          'injectDesktopKeyEvent',
          {'text': text},
        );
        if (submit) {
          await NativeUtilsChannelHub.channel.invokeMethod<bool>(
            'injectDesktopKeyEvent',
            {'key': 'enter'},
          );
        }
        if (ok == true) return;
      } catch (_) {}
    }

    if (useOsDesktopControl && !kIsWeb && Platform.isWindows) {
      if (await _injectWindowsDesktopKey(text: text)) {
        if (submit) await _injectWindowsDesktopKey(keyName: 'enter');
        return;
      }
    }

    if (useOsDesktopControl && !kIsWeb && Platform.isLinux) {
      if (await _injectLinuxDesktopKey(text: text)) {
        if (submit) await _injectLinuxDesktopKey(keyName: 'enter');
        return;
      }
    }

    final primary = FocusManager.instance.primaryFocus;
    final editable =
        primary?.context?.findAncestorStateOfType<EditableTextState>();
    if (editable != null && editable.mounted) {
      editable.userUpdateTextEditingValue(
        TextEditingValue(
          text: text,
          selection: TextSelection.collapsed(offset: text.length),
        ),
        SelectionChangedCause.keyboard,
      );
      if (submit) {
        try {
          editable.widget.onSubmitted?.call(text);
        } catch (_) {}
      }
      return;
    }
    await Clipboard.setData(ClipboardData(text: text));
    onRemoteCommandReceived?.call('text_input', {
      'text': text,
      'submit': submit,
    });
  }

  // ===========================================================================
  // Instant Messaging Between Clients (`发送消息`, LAN + Cross-Network WAN)
  // ===========================================================================

  Future<bool> sendChatMessage({
    PeerDeviceNode? targetPeer,
    required String text,
    String type = 'text',
    String mediaUrl = '',
  }) async {
    final cleanText = text.trim();
    if (cleanText.isEmpty && mediaUrl.isEmpty) return false;

    final msg = PeerChatMessage(
      id:
          'msg_${DateTime.now().millisecondsSinceEpoch}_${Random().nextInt(9999)}',
      senderId: _deviceId,
      senderName: _deviceName,
      senderPlatform: currentPlatformName,
      targetId: targetPeer?.deviceId ?? 'all',
      text: cleanText,
      type: type,
      mediaUrl: mediaUrl,
      timestamp: DateTime.now(),
      isOutgoing: true,
    );

    _appendChatMessage(msg, isIncoming: false);

    final targets =
        targetPeer != null
            ? <PeerDeviceNode>[targetPeer]
            : peers.where((p) => p.isOnline).toList();

    bool anySuccess = false;
    for (final peer in targets) {
      if (peer.isLanReachable) {
        try {
          final uri = Uri.parse('${peer.baseUrl}/api/peer/message');
          final req = await _httpClient
              .postUrl(uri)
              .timeout(const Duration(seconds: 3));
          req.headers.contentType = ContentType.json;
          final bodyBytes = utf8.encode(jsonEncode(msg.toJson()));
          req.contentLength = bodyBytes.length;
          req.add(bodyBytes);
          final resp = await req.close().timeout(const Duration(seconds: 3));
          await resp.drain<void>();
          if (resp.statusCode == HttpStatus.ok) {
            anySuccess = true;
            continue;
          }
        } catch (_) {}
      }
      if (_isWanConnected) {
        _publishWanJson(_wanPeerInboxTopic(peer.deviceId), {
          'wanKind': 'chat',
          'senderId': _deviceId,
          'message': msg.toJson(),
        });
        anySuccess = true;
      }
    }

    if (targetPeer == null && _isWanConnected) {
      _publishWanJson(_wanBroadcastTopic, {
        'wanKind': 'chat',
        'senderId': _deviceId,
        'message': msg.toJson(),
      });
      anySuccess = true;
    }

    return anySuccess || targets.isEmpty;
  }

  void _appendChatMessage(PeerChatMessage msg, {required bool isIncoming}) {
    if (_messages.any((m) => m.id == msg.id)) return;
    _messages.add(msg);
    if (_messages.length > 300) {
      _messages.removeRange(0, _messages.length - 300);
    }
    if (isIncoming && !_isPeerScreenActive) {
      _unreadMessageCount++;
      _pendingToastMessages.insert(0, msg);
      if (_pendingToastMessages.length > 4) {
        _pendingToastMessages.removeRange(4, _pendingToastMessages.length);
      }
      onIncomingToastNotification?.call(msg);
    }
    notifyListeners();
    unawaited(_persistChatHistory());
  }

  Future<void> clearChatHistory() async {
    final ids = _pendingToastMessages.map((m) => m.id).toList();
    _messages.clear();
    _pendingToastMessages.clear();
    _unreadMessageCount = 0;
    for (final id in ids) {
      onDismissToastNotification?.call(id);
    }
    notifyListeners();
    await _persistChatHistory();
  }

  Future<void> _persistChatHistory() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final tail =
          _messages.length > 120
              ? _messages.sublist(_messages.length - 120)
              : _messages;
      await prefs.setString(
        _prefChatHistoryKey,
        jsonEncode(tail.map((e) => e.toJson()).toList()),
      );
    } catch (_) {}
  }

  // ===========================================================================
  // File Transfer & Shared Folder Browsing (`传输文件`, LAN + Cross-Network WAN)
  // ===========================================================================

  Future<Directory> getDefaultPeerDownloadsDirectory() async {
    if (!kIsWeb && Platform.environment.containsKey('FLUTTER_TEST')) {
      return Directory.systemTemp;
    }
    try {
      if (!kIsWeb &&
          (Platform.isMacOS || Platform.isWindows || Platform.isLinux)) {
        final dl = await getDownloadsDirectory();
        if (dl != null) {
          final dir = Directory('${dl.path}${Platform.pathSeparator}流光互联接收');
          if (!await dir.exists()) {
            await dir.create(recursive: true);
          }
          return dir;
        }
      }
      final doc = await getApplicationDocumentsDirectory();
      final dir = Directory('${doc.path}${Platform.pathSeparator}流光互联接收');
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }
      return dir;
    } catch (_) {
      final dir = Directory(
        '${Directory.systemTemp.path}${Platform.pathSeparator}liuguang_peer_files',
      );
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }
      return dir;
    }
  }

  Future<Directory> getPeerDownloadsDirectory() async {
    final custom = _customReceiveDirPath.trim();
    if (custom.isNotEmpty) {
      try {
        final customDir = Directory(custom);
        if (!customDir.existsSync()) {
          customDir.createSync(recursive: true);
        }
        return customDir;
      } catch (_) {}
    }
    return getDefaultPeerDownloadsDirectory();
  }

  /// Sets or clears (`null` / `''`) a custom receive directory (e.g. from Local Video Media Library).
  Future<Directory> setCustomReceiveDirectory(String? customDirPath) async {
    final clean = (customDirPath ?? '').trim();
    if (clean.isNotEmpty) {
      final dir = Directory(clean);
      if (!dir.existsSync()) {
        dir.createSync(recursive: true);
      }
      _customReceiveDirPath = dir.path;
    } else {
      _customReceiveDirPath = '';
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      if (_customReceiveDirPath.isEmpty) {
        await prefs.remove(_prefCustomReceiveDirKey);
      } else {
        await prefs.setString(_prefCustomReceiveDirKey, _customReceiveDirPath);
      }
    } catch (_) {}
    notifyListeners();
    return getPeerDownloadsDirectory();
  }

  Future<void> setShareLocalMediaLibrary(bool enabled) async {
    if (_shareLocalMediaLibrary == enabled) return;
    _shareLocalMediaLibrary = enabled;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_prefShareMediaLibraryKey, enabled);
    } catch (_) {}
    notifyListeners();
  }

  Future<bool> _ensureWanConnected({
    Duration timeout = const Duration(seconds: 5),
  }) async {
    if (_isWanConnected &&
        _wanWs != null &&
        _wanWs!.readyState == WebSocket.open) {
      return true;
    }
    if (!_wanEnabled || Platform.environment.containsKey('FLUTTER_TEST')) {
      return false;
    }
    final waiter = Completer<bool>();
    _wanConnectWaiters.add(waiter);
    unawaited(_connectWanBus());
    try {
      return await waiter.future.timeout(timeout, onTimeout: () => false);
    } finally {
      _wanConnectWaiters.remove(waiter);
    }
  }

  List<String> _buildLocalDirectHttpBaseUrls() {
    final urls = <String>[];
    final seen = <String>{};
    for (final ip in <String>[..._allLocalIps, ..._globalIpv6Ips]) {
      final clean = ip.trim();
      if (clean.isEmpty ||
          clean == '127.0.0.1' ||
          clean == '0.0.0.0' ||
          clean == '::1' ||
          clean.startsWith('198.18.') ||
          clean.startsWith('198.19.')) {
        continue;
      }
      final u = 'http://${formatHostForUri(clean)}:$_listenPort';
      if (seen.add(u)) {
        urls.add(u);
      }
    }
    return urls;
  }

  List<({String baseUrl, String host, int port, String scheme})>
  _buildCandidateDirectTargets(PeerDeviceNode peer) {
    final targets = <({String baseUrl, String host, int port, String scheme})>[];
    final seen = <String>{};

    bool isValidDirectHost(String h) {
      final clean = h.trim().replaceAll('[', '').replaceAll(']', '');
      if (clean.isEmpty ||
          clean == '0.0.0.0' ||
          clean == 'remote' ||
          clean == '跨网云端' ||
          clean.startsWith('198.18.') ||
          clean.startsWith('198.19.')) {
        return false;
      }
      // Allow 127.0.0.1 / localhost when testing or local port-forwarded peer
      if ((clean == '127.0.0.1' || clean == 'localhost' || clean == '::1') &&
          peer.port == _listenPort &&
          !Platform.environment.containsKey('FLUTTER_TEST')) {
        return false;
      }
      return true;
    }

    void addCandidate(String scheme, String rawHost, int port) {
      final cleanHost = rawHost.trim().replaceAll('[', '').replaceAll(']', '');
      if (!isValidDirectHost(cleanHost)) return;
      final formatted = formatHostForUri(cleanHost);
      final omitPort =
          (scheme == 'https' && port == 443) ||
          (scheme == 'http' && port == 80);
      final base =
          omitPort ? '$scheme://$formatted' : '$scheme://$formatted:$port';
      if (seen.add(base)) {
        targets.add((
          baseUrl: base,
          host: cleanHost,
          port: port,
          scheme: scheme,
        ));
      }
    }

    // 1. Same-subnet LAN IPv4s first if primary host isn't already one
    final localSubnets = <String>{};
    for (final lip in _allLocalIps) {
      final parts = lip.split('.');
      if (parts.length == 4 && parts[0] != '127') {
        localSubnets.add('${parts[0]}.${parts[1]}.${parts[2]}.');
      }
    }

    if (peer.isLanReachable) {
      addCandidate(peer.scheme, peer.host, peer.port);
    }

    for (final cand in peer.candidateIps) {
      final clean = cand.trim().replaceAll('[', '').replaceAll(']', '');
      if (!clean.contains(':') &&
          localSubnets.any((prefix) => clean.startsWith(prefix))) {
        addCandidate('http', clean, peer.port);
      }
    }

    if (!peer.isLanReachable) {
      addCandidate(peer.scheme, peer.host, peer.port);
    }

    // 2. Remaining private LAN IPv4s and Tailscale 100.x
    for (final cand in peer.candidateIps) {
      final clean = cand.trim().replaceAll('[', '').replaceAll(']', '');
      if (!clean.contains(':')) {
        addCandidate('http', clean, peer.port);
      }
    }

    // 3. Global IPv6 direct addresses
    for (final cand in peer.candidateIps) {
      final clean = cand.trim().replaceAll('[', '').replaceAll(']', '');
      if (clean.contains(':')) {
        addCandidate('http', clean, peer.port);
      }
    }

    return targets;
  }

  Future<void> _tryDirectPullIncomingWanFile({
    required String tfId,
    required String senderId,
    required List<String> pullUrls,
  }) async {
    final state = _incomingWanFiles[tfId];
    if (state == null || state.finalized || state.task.isCancelled) return;

    for (final rawUrl in pullUrls) {
      if (state.finalized ||
          state.task.isCancelled ||
          state.nextExpectedSeq > 2) {
        return;
      }
      final pullClient = createDirectPeerHttpClient(
        connectionTimeout: const Duration(milliseconds: 2200),
        idleTimeout: const Duration(minutes: 10),
      );
      try {
        final req = await pullClient
            .getUrl(Uri.parse(rawUrl))
            .timeout(const Duration(milliseconds: 2200));
        final resp = await req.close().timeout(
          const Duration(milliseconds: 2500),
        );
        if (resp.statusCode != HttpStatus.ok) {
          await resp.drain<void>();
          pullClient.close(force: true);
          continue;
        }
        if (state.finalized ||
            state.task.isCancelled ||
            state.nextExpectedSeq > 0) {
          pullClient.close(force: true);
          return;
        }
        state.pullingViaHttp = true;
        final prevAborter = _activeTransferAborters[tfId];
        _activeTransferAborters[tfId] = () {
          pullClient.close(force: true);
          prevAborter?.call();
        };
        _publishWanJson(_wanPeerInboxTopic(senderId), {
          'wanKind': 'file_wan_pulling',
          'senderId': _deviceId,
          'transferId': tfId,
        });

        await for (final chunk in resp) {
          if (state.task.isCancelled || state.finalized) {
            throw Exception('已取消文件传输');
          }
          state.sink.add(chunk);
          state.task.transferredBytes += chunk.length;
          final nowMs = DateTime.now().millisecondsSinceEpoch;
          if (nowMs - state.lastNotifyMs >= 120) {
            state.lastNotifyMs = nowMs;
            final elapsedSec = ((nowMs - state.startedAtMs) / 1000.0).clamp(
              0.05,
              86400.0,
            );
            state.task.speedBytesPerSec =
                state.task.transferredBytes / elapsedSec;
            _updatePendingClipboardTransferProgress(
              tfId,
              state.task.totalBytes > 0
                  ? (state.task.transferredBytes / state.task.totalBytes).clamp(
                      0.01,
                      0.99,
                    )
                  : 0.5,
              transferredBytes: state.task.transferredBytes,
              totalBytes: state.task.totalBytes,
              speedBytesPerSec: state.task.speedBytesPerSec,
            );
            notifyListeners();
          }
        }
        if (state.task.totalBytes > 0 &&
            state.task.transferredBytes != state.task.totalBytes) {
          throw Exception(
            '直连拉取字节不完整 (${state.task.transferredBytes}/${state.task.totalBytes})',
          );
        }

        _incomingWanFiles.remove(tfId);
        _activeTransferAborters.remove(tfId);
        state.finalized = true;
        await state.sink.flush();
        await state.sink.close();
        state.task.status = 'completed';
        final deferPullUnpack =
            state.task.transferredBytes > 16 * 1024 * 1024 &&
            (_pendingIncomingClipboardTransfers.containsKey(tfId) ||
                state.targetFile.path.toLowerCase().endsWith('.lgfolder.zip'));
        if (deferPullUnpack) {
          _publishWanJson(_wanPeerInboxTopic(senderId), {
            'wanKind': 'file_wan_pull_done',
            'senderId': _deviceId,
            'transferId': tfId,
            'receivedBytes': state.task.transferredBytes,
          });
          pullClient.close();
          unawaited(() async {
            await _postProcessCompletedIncomingTransfer(
              transferId: tfId,
              task: state.task,
              targetFile: state.targetFile,
            );
            final savedName =
                state.task.savedPath
                    .split(RegExp(r'[/\\]'))
                    .where((s) => s.isNotEmpty)
                    .lastOrNull ??
                state.targetFile.uri.pathSegments.last;
            _appendChatMessage(
              PeerChatMessage(
                id: tfId,
                senderId: senderId,
                senderName: state.task.peerName,
                targetId: _deviceId,
                text: '收到文件：$savedName',
                type: 'file',
                fileName: savedName,
                fileSize: state.task.transferredBytes,
                localFilePath: state.task.savedPath,
                timestamp: DateTime.now(),
                isOutgoing: false,
              ),
              isIncoming: true,
            );
            notifyListeners();
          }());
          return;
        }
        await _postProcessCompletedIncomingTransfer(
          transferId: tfId,
          task: state.task,
          targetFile: state.targetFile,
        );
        final savedName =
            state.task.savedPath
                .split(RegExp(r'[/\\]'))
                .where((s) => s.isNotEmpty)
                .lastOrNull ??
            state.targetFile.uri.pathSegments.last;
        _appendChatMessage(
          PeerChatMessage(
            id: tfId,
            senderId: senderId,
            senderName: state.task.peerName,
            targetId: _deviceId,
            text: '收到文件：$savedName',
            type: 'file',
            fileName: savedName,
            fileSize: state.task.transferredBytes,
            localFilePath: state.task.savedPath,
            timestamp: DateTime.now(),
            isOutgoing: false,
          ),
          isIncoming: true,
        );
        _publishWanJson(_wanPeerInboxTopic(senderId), {
          'wanKind': 'file_wan_pull_done',
          'senderId': _deviceId,
          'transferId': tfId,
          'receivedBytes': state.task.transferredBytes,
        });
        notifyListeners();
        pullClient.close();
        return;
      } catch (e) {
        pullClient.close(force: true);
        if (state.pullingViaHttp && !state.finalized) {
          _incomingWanFiles.remove(tfId);
          _activeTransferAborters.remove(tfId);
          state.finalized = true;
          try {
            await state.sink.close();
          } catch (_) {}
          try {
            if (await state.targetFile.exists()) {
              await state.targetFile.delete();
            }
          } catch (_) {}
          state.task.status = state.task.isCancelled ? 'cancelled' : 'failed';
          _failOrCancelPendingClipboardTransfer(
            tfId,
            isCancelled: state.task.isCancelled,
            error: e.toString().replaceFirst('Exception: ', ''),
          );
          notifyListeners();
          return;
        }
      }
    }
  }

  /// Immediately cancels an active outgoing or incoming file transfer, aborting
  /// underlying HTTP sockets / streams and notifying the remote peer to clean up.
  void cancelTransfer(String transferId) {
    final task =
        _transfers
            .where((t) => t.id == transferId || t.activeWireId == transferId)
            .firstOrNull;
    if (task != null) {
      task.isCancelled = true;
      if (task.status == 'transferring') {
        task.status = 'cancelled';
      }
      task.speedBytesPerSec = 0;
    }
    final aborterById = _activeTransferAborters.remove(transferId);
    aborterById?.call();
    if (task != null && task.activeWireId != transferId) {
      final aborterByWire = _activeTransferAborters.remove(task.activeWireId);
      aborterByWire?.call();
    }
    _failOrCancelPendingClipboardTransfer(transferId, isCancelled: true);
    if (task != null && task.activeWireId != transferId) {
      _failOrCancelPendingClipboardTransfer(
        task.activeWireId,
        isCancelled: true,
      );
    }
    notifyListeners();
  }

  void removeTransferTask(String transferId) {
    final task = _transfers.where((t) => t.id == transferId).firstOrNull;
    if (task != null && task.status == 'transferring') {
      cancelTransfer(transferId);
    }
    _transfers.removeWhere((t) => t.id == transferId);
    notifyListeners();
  }

  void clearFinishedTransfers() {
    _transfers.removeWhere((t) => t.status != 'transferring');
    notifyListeners();
  }

  /// Resends a `failed`, `cancelled`, or `completed` outgoing file transfer task.
  /// - For `failed` / `cancelled`: resets and re-runs the task at the top of the queue.
  /// - For `completed`: creates a fresh transfer task at the top of the queue while preserving the completed record.
  Future<PeerFileTransferTask?> resendTransfer(
    PeerFileTransferTask task, {
    PeerDeviceNode? fallbackPeer,
  }) async {
    if (!task.isUpload) return null;
    if (task.status == 'transferring') return task;

    final targetPeer =
        _peers[task.peerId] ?? fallbackPeer ?? task.targetPeerSnapshot;
    if (targetPeer == null) {
      task.status = 'failed';
      task.error = '未找到可用的目标客户端设备，请先连接或选择一台在线设备';
      notifyListeners();
      return task;
    }

    final localPath = (task.sourceLocalFilePath ?? task.savedPath).trim();
    final effectiveLocalPath = localPath.isEmpty ? null : localPath;

    if (task.status == 'completed') {
      return sendFileToPeer(
        peer: targetPeer,
        fileName: task.fileName,
        localFilePath: effectiveLocalPath,
        rawBytes: task.sourceRawBytes,
        remoteStreamUrl: task.sourceRemoteStreamUrl,
        remoteStreamHeaders: task.sourceRemoteStreamHeaders,
        expectedBytes:
            task.sourceExpectedBytes ??
            (task.totalBytes > 0 ? task.totalBytes : null),
      );
    }

    // Re-queue failed or cancelled task in-place at top of queue
    _transfers.remove(task);
    task.activeWireId =
        'tf_${DateTime.now().millisecondsSinceEpoch}_${Random().nextInt(9999)}';
    task.peerId = targetPeer.deviceId;
    task.peerName = targetPeer.deviceName;
    task.targetPeerSnapshot = targetPeer;
    task.transferredBytes = 0;
    task.speedBytesPerSec = 0;
    task.error = null;
    task.isCancelled = false;
    task.status = 'transferring';
    _transfers.insert(0, task);
    notifyListeners();

    return _executeOutgoingFileTransfer(task: task, initialPeer: targetPeer);
  }

  /// Sends a dropped item (regular file, in-memory bytes, OR recursive directory) to [peer].
  /// Directories are automatically streamed as `.lgfolder.zip` and unpacked intact on the receiving device.
  Future<PeerFileTransferTask> sendDroppedItemToPeer({
    required PeerDeviceNode peer,
    required PeerDroppedFileItem item,
  }) async {
    final path = item.localFilePath?.trim() ?? '';
    final isDir =
        item.isDirectory || (path.isNotEmpty && Directory(path).existsSync());
    if (isDir && path.isNotEmpty && Directory(path).existsSync()) {
      final safeBase =
          item.name.replaceAll(RegExp(r'[/\\:\x00-\x1f]'), '_').trim().isEmpty
              ? '文件夹'
              : item.name.replaceAll(RegExp(r'[/\\:\x00-\x1f]'), '_').trim();
      final tmpZip = File(
        '${Directory.systemTemp.path}${Platform.pathSeparator}lg_drop_${DateTime.now().microsecondsSinceEpoch}_$safeBase.lgfolder.zip',
      );
      try {
        await PeerClipboardZipArchive.packPathsToZipFileInIsolate(
          sourcePaths: [path],
          destZipFile: tmpZip,
        );
        final task = await sendFileToPeer(
          peer: peer,
          fileName: '$safeBase.lgfolder.zip',
          localFilePath: tmpZip.path,
        );
        return task;
      } finally {
        try {
          if (await tmpZip.exists()) {
            await tmpZip.delete();
          }
        } catch (_) {}
      }
    }
    return sendFileToPeer(
      peer: peer,
      fileName: item.name,
      localFilePath: item.localFilePath,
      rawBytes: item.rawBytes,
      expectedBytes: item.size > 0 ? item.size : null,
    );
  }

  Future<PeerFileTransferTask> _executeLocalSendOutgoingTransfer({
    required PeerFileTransferTask task,
    required PeerDeviceNode peer,
    required File? fileObj,
    required Uint8List? rawBytes,
    required int totalBytes,
    void Function(int transferredBytes, int totalBytes, double speedBytesPerSec)?
    onProgress,
  }) async {
    final lsPeer =
        _localSendPeersById[peer.deviceId] ??
        LocalSendPeer(
          id: peer.deviceId,
          fingerprint: peer.deviceId.replaceFirst(kLocalSendPeerPrefix, ''),
          alias: peer.deviceName,
          deviceModel: peer.activeTabName,
          deviceType: 'desktop',
          host: peer.host,
          port: peer.port,
          https: peer.scheme == 'https',
          lastSeenAt: peer.lastSeenAt,
        );
    final svc = _ensureLocalSendService();
    final res = await svc.sendFiles(
      peer: lsPeer,
      files: [
        LocalSendOutgoingFile(
          fileName: task.fileName,
          localFilePath: fileObj?.path,
          rawBytes: fileObj == null ? rawBytes : null,
          size: totalBytes,
        ),
      ],
      isCancelled: () => task.isCancelled,
      onRegisterAborter: (abort) {
        _activeTransferAborters[task.id] = abort;
      },
      onProgress: (done, total, speed) {
        task.transferredBytes = done;
        task.totalBytes = total;
        task.speedBytesPerSec = speed;
        onProgress?.call(done, total, speed);
        notifyListeners();
      },
    );
    _activeTransferAborters.remove(task.id);
    if (res.cancelled || task.isCancelled) {
      task.status = 'cancelled';
      task.error = null;
    } else if (res.ok) {
      task.transferredBytes = res.bytesTransferred;
      task.status = 'completed';
      task.error = null;
    } else {
      task.status = 'failed';
      task.error = res.error ?? (res.declined ? '对方已拒绝接收' : 'LocalSend 传输失败');
    }
    task.speedBytesPerSec = 0;
    notifyListeners();
    return task;
  }

  /// Sends a local file, byte buffer, or remote media library stream to [peer]
  /// via LAN/IPv6 Direct HTTP (with multi-IP failover & proxy bypass) or
  /// Cross-Network WAN Encrypted Tunnel (with reverse HTTP pull & windowed ACK).
  Future<PeerFileTransferTask> sendFileToPeer({
    required PeerDeviceNode peer,
    required String fileName,
    String? localFilePath,
    Uint8List? rawBytes,
    String? remoteStreamUrl,
    Map<String, String>? remoteStreamHeaders,
    int? expectedBytes,
    String? customTransferId,
    void Function(int transferredBytes, int totalBytes, double speedBytesPerSec)?
    onProgress,
  }) async {
    final cleanLocalPath =
        (localFilePath != null && localFilePath.trim().isNotEmpty)
            ? localFilePath.trim()
            : null;
    int totalBytes = expectedBytes ?? (rawBytes?.length ?? 0);
    if (cleanLocalPath != null) {
      final fileObj = File(cleanLocalPath);
      if (await fileObj.exists()) {
        totalBytes = await fileObj.length();
      }
    }
    final cleanName = fileName.trim().isEmpty ? '传输文件.bin' : fileName.trim();
    final tfId =
        (customTransferId != null && customTransferId.trim().isNotEmpty)
            ? customTransferId.trim()
            : 'tf_${DateTime.now().millisecondsSinceEpoch}_${Random().nextInt(9999)}';
    final task = PeerFileTransferTask(
      id: tfId,
      activeWireId: tfId,
      peerId: peer.deviceId,
      peerName: peer.deviceName,
      fileName: cleanName,
      totalBytes: totalBytes,
      isUpload: true,
      savedPath: cleanLocalPath ?? '',
      createdAt: DateTime.now(),
      targetPeerSnapshot: peer,
      sourceLocalFilePath: cleanLocalPath,
      sourceRawBytes: rawBytes,
      sourceRemoteStreamUrl: remoteStreamUrl,
      sourceRemoteStreamHeaders:
          remoteStreamHeaders != null
              ? Map<String, String>.from(remoteStreamHeaders)
              : null,
      sourceExpectedBytes: expectedBytes,
    );
    _transfers.insert(0, task);
    notifyListeners();

    return _executeOutgoingFileTransfer(
      task: task,
      initialPeer: peer,
      onProgress: onProgress,
    );
  }

  Future<PeerFileTransferTask> _executeOutgoingFileTransfer({
    required PeerFileTransferTask task,
    required PeerDeviceNode initialPeer,
    void Function(int transferredBytes, int totalBytes, double speedBytesPerSec)?
    onProgress,
  }) async {
    final peer = _peers[initialPeer.deviceId] ?? initialPeer;
    final wireId = task.activeWireId;
    final cleanName = task.fileName;
    final localPath = (task.sourceLocalFilePath ?? task.savedPath).trim();
    final rawBytes = task.sourceRawBytes;
    final remoteStreamUrl = task.sourceRemoteStreamUrl;
    final remoteStreamHeaders = task.sourceRemoteStreamHeaders;

    File? fileObj;
    int totalBytes =
        task.sourceExpectedBytes ??
        (rawBytes?.length ?? (task.totalBytes > 0 ? task.totalBytes : 0));
    if (localPath.isNotEmpty) {
      fileObj = File(localPath);
      if (await fileObj.exists()) {
        totalBytes = await fileObj.length();
        task.totalBytes = totalBytes;
      } else {
        task.status = 'failed';
        task.error = '待发送本地文件不存在：$localPath';
        notifyListeners();
        return task;
      }
    }

    final hasRemoteStream =
        remoteStreamUrl != null && remoteStreamUrl.trim().isNotEmpty;
    if (fileObj == null &&
        (rawBytes == null || rawBytes.isEmpty) &&
        !hasRemoteStream) {
      task.status = 'failed';
      task.error = '待发送文件为空或不存在';
      notifyListeners();
      return task;
    }

    if (task.isCancelled) {
      task.status = 'cancelled';
      notifyListeners();
      return task;
    }

    if (peer.isLocalSendPeer) {
      return _executeLocalSendOutgoingTransfer(
        task: task,
        peer: peer,
        fileObj: fileObj,
        rawBytes: rawBytes,
        totalBytes: totalBytes,
        onProgress: onProgress,
      );
    }

    final startedAtMs = DateTime.now().millisecondsSinceEpoch;
    HttpClient? activeUploadClient;
    HttpClient? activeRemoteFetchClient;
    String? connectedDirectBaseUrl;

    void sendRemoteHttpCancel(String? baseUrl) {
      if (baseUrl == null || baseUrl.isEmpty) return;
      unawaited(() async {
        final cancelClient = createDirectPeerHttpClient(
          connectionTimeout: const Duration(milliseconds: 1500),
          idleTimeout: const Duration(seconds: 3),
        );
        try {
          final req = await cancelClient
              .postUrl(Uri.parse('$baseUrl/api/peer/file-cancel'))
              .timeout(const Duration(milliseconds: 1500));
          req.headers.contentType = ContentType.json;
          req.write(jsonEncode({'transferId': wireId, 'senderId': _deviceId}));
          final resp = await req.close().timeout(
            const Duration(milliseconds: 1500),
          );
          await resp.drain<void>();
        } catch (_) {
        } finally {
          cancelClient.close(force: true);
        }
      }());
    }

    void registerAborter() {
      void abortNow() {
        task.isCancelled = true;
        task.status = 'cancelled';
        task.speedBytesPerSec = 0;
        activeUploadClient?.close(force: true);
        activeRemoteFetchClient?.close(force: true);
        sendRemoteHttpCancel(connectedDirectBaseUrl);
        final wanSync = _outgoingWanSyncs[wireId];
        if (wanSync != null) {
          wanSync.notifySignal();
        }
        if (_isWanConnected) {
          _publishWanJson(_wanPeerInboxTopic(peer.deviceId), {
            'wanKind': 'file_wan_cancel',
            'senderId': _deviceId,
            'transferId': wireId,
          });
        }
      }

      _activeTransferAborters[task.id] = abortNow;
      _activeTransferAborters[wireId] = abortNow;
    }

    registerAborter();

    Future<Stream<List<int>>> openFreshSourceStream() async {
      if (fileObj != null) {
        return fileObj.openRead();
      }
      if (rawBytes != null && rawBytes.isNotEmpty) {
        return Stream<List<int>>.fromIterable([rawBytes]);
      }
      activeRemoteFetchClient?.close(force: true);
      final fetchClient =
          HttpClient()
            ..connectionTimeout = const Duration(seconds: 15)
            ..badCertificateCallback = (_, __, ___) => true;
      activeRemoteFetchClient = fetchClient;
      final getReq = await fetchClient.getUrl(
        Uri.parse(remoteStreamUrl!.trim()),
      );
      remoteStreamHeaders?.forEach(getReq.headers.set);
      final getResp = await getReq.close();
      if (getResp.statusCode < 200 || getResp.statusCode >= 300) {
        await getResp.drain<void>();
        throw Exception('资料库读取 HTTP ${getResp.statusCode}');
      }
      if (getResp.contentLength > 0) {
        totalBytes = getResp.contentLength;
        task.totalBytes = totalBytes;
        notifyListeners();
      }
      return getResp;
    }

    try {
      // 1. Try Direct HTTP Upload across all candidate LAN / Tailscale / IPv6 endpoints
      //    (explicitly bypassing global HttpOverrides proxy so LAN transfers never route via proxy!)
      final directCandidates = _buildCandidateDirectTargets(peer);
      Object? lastDirectError;
      bool sentDirectly = false;
      String activeRouteLabel = peer.connectionModeLabel;

      for (final target in directCandidates) {
        if (task.isCancelled) {
          throw Exception('已取消文件传输');
        }
        final connectTimeout =
            peer.isLanReachable
                ? const Duration(milliseconds: 4500)
                : const Duration(milliseconds: 2200);
        final uploadClient = createDirectPeerHttpClient(
          connectionTimeout: connectTimeout,
          idleTimeout: const Duration(minutes: 10),
        );
        activeUploadClient = uploadClient;

        HttpClientRequest? req;
        try {
          final uri = Uri.parse('${target.baseUrl}/api/peer/file-upload');
          req = await uploadClient.postUrl(uri).timeout(connectTimeout);
        } catch (connectErr) {
          lastDirectError = connectErr;
          uploadClient.close(force: true);
          activeUploadClient = null;
          continue;
        }

        // TCP connection succeeded to this direct candidate!
        connectedDirectBaseUrl = target.baseUrl;
        try {
          final sourceStream = await openFreshSourceStream();
          req.bufferOutput = false;
          req.headers.set(
            HttpHeaders.contentTypeHeader,
            'application/octet-stream',
          );
          req.headers.set('X-File-Name', Uri.encodeComponent(cleanName));
          req.headers.set('X-File-Size', totalBytes.toString());
          req.headers.set('X-Sender-Id', _deviceId);
          req.headers.set('X-Sender-Name', Uri.encodeComponent(_deviceName));
          req.headers.set('X-Sender-Platform', currentPlatformName);
          req.headers.set('X-Transfer-Id', wireId);
          if (totalBytes > 0) {
            req.contentLength = totalBytes;
          }

          task.transferredBytes = 0;
          int lastNotifyMs = 0;
          int bytesSinceFlush = 0;

          await for (final chunk in sourceStream) {
            if (task.isCancelled) {
              throw Exception('已取消文件传输');
            }
            req.add(chunk);
            task.transferredBytes += chunk.length;
            bytesSinceFlush += chunk.length;
            if (task.totalBytes <= 0 ||
                task.transferredBytes > task.totalBytes) {
              task.totalBytes = task.transferredBytes;
            }
            if (bytesSinceFlush >= 262144) {
              bytesSinceFlush = 0;
              await req.flush();
              if (task.isCancelled) {
                throw Exception('已取消文件传输');
              }
            }
            final nowMs = DateTime.now().millisecondsSinceEpoch;
            if (nowMs - lastNotifyMs >= 100 ||
                (totalBytes > 0 && task.transferredBytes >= totalBytes)) {
              lastNotifyMs = nowMs;
              final elapsedSec = ((nowMs - startedAtMs) / 1000.0).clamp(
                0.05,
                86400.0,
              );
              task.speedBytesPerSec = task.transferredBytes / elapsedSec;
              onProgress?.call(
                task.transferredBytes,
                task.totalBytes,
                task.speedBytesPerSec,
              );
              notifyListeners();
            }
          }

          if (task.isCancelled) {
            throw Exception('已取消文件传输');
          }
          await req.flush();
          final resp = await req.close().timeout(const Duration(seconds: 180));
          final respBody = await utf8.decoder.bind(resp).join();
          if (resp.statusCode != HttpStatus.ok) {
            throw Exception('HTTP ${resp.statusCode}: $respBody');
          }

          // Upgrade peer node in-memory to this verified direct endpoint
          final existingNode = _peers[peer.deviceId];
          if (existingNode != null) {
            final directType =
                target.host.contains(':')
                    ? 'ipv6'
                    : (target.scheme == 'https' ||
                            !_isPrivateLanIpv4(target.host)
                        ? 'domain'
                        : 'lan');
            final upgraded = existingNode.copyWith(
              host: target.host,
              port: target.port,
              scheme: target.scheme,
              directPathType: directType,
              isLanReachable: true,
              lastSeenAt: DateTime.now(),
            );
            _upsertPeerNode(upgraded);
            activeRouteLabel = upgraded.connectionModeLabel;
          }
          sentDirectly = true;
          uploadClient.close();
          activeUploadClient = null;
          break;
        } catch (streamErr) {
          uploadClient.close(force: true);
          activeUploadClient = null;
          if (task.isCancelled) {
            rethrow;
          }
          lastDirectError = streamErr;
          // If connection dropped before sending anything, try remaining candidates / WAN fallback
          if (task.transferredBytes == 0) {
            connectedDirectBaseUrl = null;
            continue;
          }
          // Reset progress before attempting WAN fallback
          task.transferredBytes = 0;
          task.speedBytesPerSec = 0;
          connectedDirectBaseUrl = null;
        }
      }

      // 2. Fallback to Cross-Network Encrypted WAN / P2P Tunnel if Direct HTTP could not deliver
      if (!sentDirectly) {
        if (task.isCancelled) {
          throw Exception('已取消文件传输');
        }
        final wanReady = await _ensureWanConnected(
          timeout: const Duration(seconds: 5),
        );
        if (!wanReady) {
          final directDetail =
              lastDirectError != null
                  ? '（直连失败：${lastDirectError.toString().replaceFirst('Exception: ', '')}）'
                  : '';
          throw Exception('无法连接目标设备，且跨网云端通道未就绪$directDetail');
        }
        final wanStream =
            (fileObj == null && (rawBytes == null || rawBytes.isEmpty))
                ? await openFreshSourceStream()
                : null;
        await _sendFileOverWanTunnel(
          peer: peer,
          task: task,
          wireId: wireId,
          cleanName: cleanName,
          totalBytes: totalBytes,
          fileObj: fileObj,
          rawBytes: rawBytes,
          externalStream: wanStream,
          startedAtMs: startedAtMs,
          onProgress: onProgress,
        );
        activeRouteLabel = '跨网云端互通';
      }

      if (task.isCancelled) {
        throw Exception('已取消文件传输');
      }

      task.status = 'completed';
      task.error = null;
      if (task.totalBytes <= 0) {
        task.totalBytes = task.transferredBytes;
      } else {
        task.transferredBytes = task.totalBytes;
      }
      onProgress?.call(
        task.transferredBytes,
        task.totalBytes,
        task.speedBytesPerSec,
      );
      _appendChatMessage(
        PeerChatMessage(
          id: wireId,
          senderId: _deviceId,
          senderName: _deviceName,
          senderPlatform: currentPlatformName,
          targetId: peer.deviceId,
          text: '已发送文件：$cleanName ($activeRouteLabel)',
          type: 'file',
          fileName: cleanName,
          fileSize: task.totalBytes,
          localFilePath: localPath,
          timestamp: DateTime.now(),
          isOutgoing: true,
        ),
        isIncoming: false,
      );
      notifyListeners();
      return task;
    } catch (e) {
      if (task.isCancelled) {
        task.status = 'cancelled';
        task.error = null;
      } else {
        task.status = 'failed';
        task.error = e.toString().replaceFirst('Exception: ', '');
      }
      task.speedBytesPerSec = 0;
      notifyListeners();
      return task;
    } finally {
      _activeTransferAborters.remove(task.id);
      _activeTransferAborters.remove(wireId);
      activeUploadClient?.close(force: true);
      activeRemoteFetchClient?.close(force: true);
    }
  }

  Future<void> _sendFileOverWanTunnel({
    required PeerDeviceNode peer,
    required PeerFileTransferTask task,
    String? wireId,
    required String cleanName,
    required int totalBytes,
    required File? fileObj,
    required Uint8List? rawBytes,
    Stream<List<int>>? externalStream,
    required int startedAtMs,
    void Function(int transferredBytes, int totalBytes, double speedBytesPerSec)?
    onProgress,
  }) async {
    final effectiveWireId = wireId ?? task.activeWireId;
    final topic = _wanPeerInboxTopic(peer.deviceId);
    final sync = _OutgoingWanTransferSync(wireId: effectiveWireId, task: task);
    _outgoingWanSyncs[effectiveWireId] = sync;

    final pullToken =
        '${DateTime.now().millisecondsSinceEpoch}_${Random().nextInt(999999)}';
    final localBases = _buildLocalDirectHttpBaseUrls();
    final senderPullUrls = <String>[];
    if ((fileObj != null || (rawBytes != null && rawBytes.isNotEmpty)) &&
        localBases.isNotEmpty) {
      int lastPullNotifyMs = 0;
      _outgoingDirectPullEntries[effectiveWireId] = _OutgoingDirectPullEntry(
        token: pullToken,
        fileName: cleanName,
        totalBytes: totalBytes,
        fileObj: fileObj,
        rawBytes: rawBytes,
        onChunkSent: (delta) {
          task.transferredBytes = min(
            totalBytes > 0 ? totalBytes : (task.transferredBytes + delta),
            task.transferredBytes + delta,
          );
          final nowMs = DateTime.now().millisecondsSinceEpoch;
          if (nowMs - lastPullNotifyMs >= 100) {
            lastPullNotifyMs = nowMs;
            final elapsedSec = ((nowMs - startedAtMs) / 1000.0).clamp(
              0.05,
              86400.0,
            );
            task.speedBytesPerSec = task.transferredBytes / elapsedSec;
            onProgress?.call(
              task.transferredBytes,
              task.totalBytes,
              task.speedBytesPerSec,
            );
            notifyListeners();
          }
        },
      );
      for (final b in localBases) {
        senderPullUrls.add(
          '$b/api/peer/outgoing-file?id=${Uri.encodeQueryComponent(effectiveWireId)}&token=${Uri.encodeQueryComponent(pullToken)}',
        );
      }
    }

    Future<void> waitForSyncCondition(
      bool Function() predicate, {
      required Duration timeout,
    }) async {
      final deadline = DateTime.now().add(timeout);
      while (!predicate()) {
        if (task.isCancelled) {
          throw Exception('已取消文件传输');
        }
        final remaining = deadline.difference(DateTime.now());
        if (remaining <= Duration.zero) break;
        final c = Completer<void>();
        sync.signalCompleter = c;
        if (predicate() || task.isCancelled) break;
        await c.future.timeout(remaining, onTimeout: () {});
      }
      if (task.isCancelled) {
        throw Exception('已取消文件传输');
      }
    }

    try {
      // 1. Handshake: announce file_wan_start and wait up to 5s (with retry) for receiver ready ACK
      for (int hsAttempt = 0; hsAttempt < 3 && !sync.readyReceived; hsAttempt++) {
        if (task.isCancelled) throw Exception('已取消文件传输');
        if (!_isWanConnected) {
          await _ensureWanConnected(timeout: const Duration(seconds: 3));
        }
        _publishWanJson(topic, {
          'wanKind': 'file_wan_start',
          'senderId': _deviceId,
          'senderName': _deviceName,
          'transferId': effectiveWireId,
          'fileName': cleanName,
          'totalBytes': totalBytes,
          if (senderPullUrls.isNotEmpty) 'senderPullUrls': senderPullUrls,
        });
        await waitForSyncCondition(
          () => sync.readyReceived,
          timeout: const Duration(milliseconds: 1800),
        );
      }

      if (!sync.readyReceived) {
        throw Exception('目标设备「${peer.deviceName}」未响应文件接收请求，请确认对方应用在线');
      }

      // Give direct HTTP pull a brief 220ms head-start if senderPullUrls were offered
      if (senderPullUrls.isNotEmpty && !sync.remotePullingHttp) {
        await waitForSyncCondition(
          () => sync.remotePullingHttp || sync.remotePullCompleted,
          timeout: const Duration(milliseconds: 220),
        );
      }

      if (sync.remotePullingHttp || sync.remotePullCompleted) {
        // Receiver is pulling directly over HTTP at full LAN/IPv6 speed!
        while (!sync.remotePullCompleted) {
          await waitForSyncCondition(
            () => sync.remotePullCompleted,
            timeout: const Duration(seconds: 5),
          );
        }
        task.transferredBytes =
            totalBytes > 0 ? totalBytes : task.transferredBytes;
        return;
      }

      // 2. Reliable Windowed-ACK Encrypted Binary Chunk Transfer (16 KB chunks, 8-chunk window = 128 KB)
      const int chunkSize = 16384;
      const int windowChunks = 8;
      final tfIdBytes = utf8.encode(effectiveWireId);
      final tfIdLen = min(255, tfIdBytes.length);
      final windowCache = <int, Uint8List>{};
      int nextSeqToAssign = 0;
      int lastNotifyMs = 0;

      Future<void> publishSequencedSlice(int seq, Uint8List slice) async {
        if (task.isCancelled) throw Exception('已取消文件传输');
        if (!_isWanConnected) {
          final reconnected = await _ensureWanConnected(
            timeout: const Duration(seconds: 4),
          );
          if (!reconnected) {
            throw Exception('跨网云端通道连接中断，请点击「重新发送」');
          }
        }
        final binPayload = Uint8List(1 + tfIdLen + 4 + slice.length);
        binPayload[0] = tfIdLen;
        binPayload.setRange(1, 1 + tfIdLen, tfIdBytes);
        final seqOff = 1 + tfIdLen;
        binPayload[seqOff] = (seq >> 24) & 0x7F;
        binPayload[seqOff + 1] = (seq >> 16) & 0xFF;
        binPayload[seqOff + 2] = (seq >> 8) & 0xFF;
        binPayload[seqOff + 3] = seq & 0xFF;
        binPayload.setRange(seqOff + 4, binPayload.length, slice);

        final p2p = _p2pUdpSessions[peer.deviceId];
        if (p2p != null && p2p.isFresh && p2p.consecutiveUdpFrameDrops < 3) {
          _sendP2pUdpBinary(p2p, binPayload, payloadKind: 0x05);
        } else {
          _publishWanBinary(
            topic,
            binPayload,
            payloadKind: 0x05,
            maxChunkBytes: 18000,
          );
        }
      }

      Future<void> awaitWindowAckUpTo(int targetNextSeq) async {
        if (sync.remotePullingHttp || sync.remotePullCompleted) return;
        for (int attempt = 0; attempt < 6; attempt++) {
          if (task.isCancelled) throw Exception('已取消文件传输');
          if (sync.remoteNextExpectedSeq >= targetNextSeq ||
              sync.remoteCompleteConfirmed ||
              sync.remotePullCompleted) {
            windowCache.removeWhere((k, _) => k < sync.remoteNextExpectedSeq);
            return;
          }
          _publishWanJson(topic, {
            'wanKind': 'file_wan_win_check',
            'senderId': _deviceId,
            'transferId': effectiveWireId,
            'upToSeq': targetNextSeq,
          });
          final prevAck = sync.remoteNextExpectedSeq;
          sync.remoteMissingSeqs = <int>{};
          await waitForSyncCondition(
            () =>
                sync.remoteNextExpectedSeq >= targetNextSeq ||
                sync.remoteMissingSeqs.isNotEmpty ||
                sync.remoteNextExpectedSeq > prevAck ||
                sync.remotePullingHttp ||
                sync.remotePullCompleted ||
                sync.remoteCompleteConfirmed,
            timeout: const Duration(milliseconds: 1600),
          );
          if (sync.remotePullingHttp ||
              sync.remotePullCompleted ||
              sync.remoteCompleteConfirmed ||
              sync.remoteNextExpectedSeq >= targetNextSeq) {
            windowCache.removeWhere((k, _) => k < sync.remoteNextExpectedSeq);
            return;
          }
          // Retransmit missing or unacknowledged chunks in current window
          final toResend =
              sync.remoteMissingSeqs.isNotEmpty
                  ? sync.remoteMissingSeqs.toList()
                  : <int>[
                    for (
                      int s = sync.remoteNextExpectedSeq;
                      s < targetNextSeq;
                      s++
                    )
                      s,
                  ];
          toResend.sort();
          for (final s in toResend) {
            final cached = windowCache[s];
            if (cached != null) {
              await publishSequencedSlice(s, cached);
              await Future<void>.delayed(const Duration(milliseconds: 8));
            }
          }
        }
        if (sync.remoteNextExpectedSeq < targetNextSeq &&
            !sync.remotePullingHttp &&
            !sync.remotePullCompleted) {
          throw Exception('跨网传输超时，部分数据块未收到对方确认');
        }
      }

      Future<void> enqueueSlice(Uint8List rawSlice) async {
        if (sync.remotePullingHttp || sync.remotePullCompleted) return;
        final ownedSlice = Uint8List.fromList(rawSlice);
        final seq = nextSeqToAssign++;
        windowCache[seq] = ownedSlice;
        await publishSequencedSlice(seq, ownedSlice);

        task.transferredBytes += ownedSlice.length;
        if (task.totalBytes <= 0 || task.transferredBytes > task.totalBytes) {
          task.totalBytes = task.transferredBytes;
        }
        final nowMs = DateTime.now().millisecondsSinceEpoch;
        if (nowMs - lastNotifyMs >= 110 ||
            (totalBytes > 0 && task.transferredBytes >= totalBytes)) {
          lastNotifyMs = nowMs;
          final elapsedSec = ((nowMs - startedAtMs) / 1000.0).clamp(
            0.05,
            86400.0,
          );
          task.speedBytesPerSec = task.transferredBytes / elapsedSec;
          onProgress?.call(
            task.transferredBytes,
            task.totalBytes,
            task.speedBytesPerSec,
          );
          notifyListeners();
        }

        if (nextSeqToAssign % windowChunks == 0) {
          await awaitWindowAckUpTo(nextSeqToAssign);
        } else {
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
      }

      final buffer = BytesBuilder(copy: false);
      final chunkedSource = fileObj?.openRead() ?? externalStream;
      if (chunkedSource != null) {
        await for (final chunk in chunkedSource) {
          if (task.isCancelled) throw Exception('已取消文件传输');
          if (sync.remotePullingHttp || sync.remotePullCompleted) break;
          buffer.add(chunk);
          while (buffer.length >= chunkSize) {
            if (sync.remotePullingHttp || sync.remotePullCompleted) break;
            final current = buffer.takeBytes();
            await enqueueSlice(Uint8List.sublistView(current, 0, chunkSize));
            if (current.length > chunkSize) {
              buffer.add(Uint8List.sublistView(current, chunkSize));
            }
          }
        }
      } else if (rawBytes != null) {
        buffer.add(rawBytes);
      }

      if (!sync.remotePullingHttp && !sync.remotePullCompleted) {
        final remaining = buffer.takeBytes();
        int offset = 0;
        while (offset < remaining.length) {
          if (sync.remotePullingHttp || sync.remotePullCompleted) break;
          final end = min(offset + chunkSize, remaining.length);
          await enqueueSlice(Uint8List.sublistView(remaining, offset, end));
          offset = end;
        }
      }

      if (sync.remotePullingHttp || sync.remotePullCompleted) {
        while (!sync.remotePullCompleted) {
          await waitForSyncCondition(
            () => sync.remotePullCompleted,
            timeout: const Duration(seconds: 5),
          );
        }
        return;
      }

      if (nextSeqToAssign > 0) {
        await awaitWindowAckUpTo(nextSeqToAssign);
      }

      // 3. Finalize and wait for receiver disk flush confirmation
      for (int endTry = 0; endTry < 4 && !sync.remoteCompleteConfirmed; endTry++) {
        _publishWanJson(topic, {
          'wanKind': 'file_wan_end',
          'senderId': _deviceId,
          'transferId': effectiveWireId,
          'totalChunks': nextSeqToAssign,
          'totalBytes': task.transferredBytes,
        });
        await waitForSyncCondition(
          () => sync.remoteCompleteConfirmed,
          timeout: const Duration(milliseconds: 1800),
        );
        if (!sync.remoteCompleteConfirmed && sync.remoteMissingSeqs.isNotEmpty) {
          for (final s in sync.remoteMissingSeqs) {
            final cached = windowCache[s];
            if (cached != null) {
              await publishSequencedSlice(s, cached);
            }
          }
        }
      }
    } finally {
      _outgoingWanSyncs.remove(effectiveWireId);
      _outgoingDirectPullEntries.remove(effectiveWireId);
    }
  }

  Future<void> _streamLocalSharedFileOverWanToPeer({
    required String targetPeerId,
    required String targetPeerName,
    required String relativePath,
    required String transferId,
  }) async {
    final file = await _resolveSharedRelativePathToFile(relativePath);
    if (file == null || !await file.exists()) return;
    final cleanFileName = file.uri.pathSegments.last;
    final totalBytes = await file.length();
    final dummyPeer = PeerDeviceNode(
      deviceId: targetPeerId,
      deviceName: targetPeerName,
      platform: 'remote',
      host: '127.0.0.1',
      port: defaultHttpPort,
      lastSeenAt: DateTime.now(),
      isLanReachable: false,
    );
    final dummyTask = PeerFileTransferTask(
      id: transferId,
      activeWireId: transferId,
      peerId: targetPeerId,
      peerName: targetPeerName,
      fileName: cleanFileName,
      totalBytes: totalBytes,
      isUpload: true,
      savedPath: file.path,
      createdAt: DateTime.now(),
    );
    await _sendFileOverWanTunnel(
      peer: dummyPeer,
      task: dummyTask,
      wireId: transferId,
      cleanName: cleanFileName,
      totalBytes: totalBytes,
      fileObj: file,
      rawBytes: null,
      startedAtMs: DateTime.now().millisecondsSinceEpoch,
    );
  }

  /// Lists shared/received files on a remote [peer] via LAN Direct or Cross-Network WAN Tunnel.
  Future<List<PeerSharedFileItem>> fetchRemoteSharedFiles(
    PeerDeviceNode peer,
  ) async {
    for (final target in _buildCandidateDirectTargets(peer)) {
      try {
        final uri = Uri.parse('${target.baseUrl}/api/peer/files');
        final req = await _httpClient
            .getUrl(uri)
            .timeout(const Duration(milliseconds: 2800));
        final resp = await req.close().timeout(
          const Duration(milliseconds: 3000),
        );
        if (resp.statusCode == HttpStatus.ok) {
          final body = await utf8.decoder.bind(resp).join();
          final decoded = jsonDecode(body);
          if (decoded is Map && decoded['files'] is List) {
            return (decoded['files'] as List)
                .whereType<Map>()
                .map(
                  (e) =>
                      PeerSharedFileItem.fromJson(Map<String, dynamic>.from(e)),
                )
                .toList();
          }
        } else {
          await resp.drain<void>();
        }
      } catch (_) {}
    }
    if (_isWanConnected ||
        await _ensureWanConnected(timeout: const Duration(seconds: 3))) {
      final wanResp = await _sendWanRpcRequest(peer.deviceId, {
        'rpc': 'list_files',
      });
      if (wanResp != null && wanResp['files'] is List) {
        return (wanResp['files'] as List)
            .whereType<Map>()
            .map(
              (e) => PeerSharedFileItem.fromJson(Map<String, dynamic>.from(e)),
            )
            .toList();
      }
    }
    return const [];
  }

  String buildRemoteFileStreamUrl(
    PeerDeviceNode peer,
    PeerSharedFileItem item,
  ) {
    return '${peer.baseUrl}/api/peer/file-download?path=${Uri.encodeQueryComponent(item.relativePath)}';
  }

  /// Downloads a file from a remote [peer]'s shared folder to local receive directory or [customSaveDirPath] (supports LAN & Cross-Network WAN).
  Future<PeerFileTransferTask> downloadFileFromPeer({
    required PeerDeviceNode peer,
    required PeerSharedFileItem item,
    String? customSaveDirPath,
  }) async {
    final cleanFileName = item.name.replaceFirst(RegExp(r'^\[资料库\]\s*'), '');
    final dlId =
        'dl_${DateTime.now().millisecondsSinceEpoch}_${Random().nextInt(9999)}';
    final task = PeerFileTransferTask(
      id: dlId,
      activeWireId: dlId,
      peerId: peer.deviceId,
      peerName: peer.deviceName,
      fileName: cleanFileName.isEmpty ? item.name : cleanFileName,
      totalBytes: item.size,
      isUpload: false,
      createdAt: DateTime.now(),
      targetPeerSnapshot: peer,
      sourceRemoteSharedItem: item,
      customSaveDirPath: customSaveDirPath,
    );
    _transfers.insert(0, task);
    notifyListeners();

    final directTargets = _buildCandidateDirectTargets(peer);
    final startedAtMs = DateTime.now().millisecondsSinceEpoch;

    for (final target in directTargets) {
      if (task.isCancelled) break;
      final dlClient = createDirectPeerHttpClient(
        connectionTimeout:
            peer.isLanReachable
                ? const Duration(seconds: 5)
                : const Duration(milliseconds: 2200),
        idleTimeout: const Duration(minutes: 10),
      );
      IOSink? sink;
      File? targetFile;
      _activeTransferAborters[task.id] = () {
        task.isCancelled = true;
        task.status = 'cancelled';
        dlClient.close(force: true);
      };
      try {
        final uri = Uri.parse(
          '${target.baseUrl}/api/peer/file-download?path=${Uri.encodeQueryComponent(item.relativePath)}',
        );
        final req = await dlClient
            .getUrl(uri)
            .timeout(const Duration(seconds: 6));
        final resp = await req.close().timeout(const Duration(seconds: 8));
        if (resp.statusCode != HttpStatus.ok &&
            resp.statusCode != HttpStatus.partialContent) {
          await resp.drain<void>();
          dlClient.close(force: true);
          continue;
        }

        Directory saveDir;
        if (customSaveDirPath != null && customSaveDirPath.trim().isNotEmpty) {
          saveDir = Directory(customSaveDirPath.trim());
          if (!await saveDir.exists()) {
            await saveDir.create(recursive: true);
          }
        } else {
          saveDir = await getPeerDownloadsDirectory();
        }
        targetFile = await _resolveUniqueSaveFile(saveDir, task.fileName);
        sink = targetFile.openWrite();

        int lastNotifyMs = 0;
        await for (final chunk in resp) {
          if (task.isCancelled) {
            throw Exception('已取消下载');
          }
          sink.add(chunk);
          task.transferredBytes += chunk.length;
          final nowMs = DateTime.now().millisecondsSinceEpoch;
          if (nowMs - lastNotifyMs >= 120) {
            lastNotifyMs = nowMs;
            final elapsedSec = ((nowMs - startedAtMs) / 1000.0).clamp(
              0.05,
              86400.0,
            );
            task.speedBytesPerSec = task.transferredBytes / elapsedSec;
            notifyListeners();
          }
        }
        await sink.flush();
        await sink.close();
        sink = null;

        task.savedPath = targetFile.path;
        task.status = 'completed';
        _activeTransferAborters.remove(task.id);
        dlClient.close();
        notifyListeners();
        return task;
      } catch (e) {
        dlClient.close(force: true);
        try {
          await sink?.close();
        } catch (_) {}
        if (targetFile != null) {
          try {
            if (await targetFile.exists()) {
              await targetFile.delete();
            }
          } catch (_) {}
        }
        if (task.isCancelled) {
          task.status = 'cancelled';
          _activeTransferAborters.remove(task.id);
          notifyListeners();
          return task;
        }
        task.transferredBytes = 0;
      }
    }

    _activeTransferAborters.remove(task.id);
    if (task.isCancelled) {
      task.status = 'cancelled';
      notifyListeners();
      return task;
    }

    if (_isWanConnected ||
        await _ensureWanConnected(timeout: const Duration(seconds: 4))) {
      if (customSaveDirPath != null && customSaveDirPath.trim().isNotEmpty) {
        _pendingWanSaveDirs[task.id] = customSaveDirPath.trim();
      }
      final rpcRes = await _sendWanRpcRequest(peer.deviceId, {
        'rpc': 'pull_file_request',
        'relativePath': item.relativePath,
        'transferId': task.id,
      });
      if (rpcRes != null && rpcRes['ok'] == true) {
        return task;
      }
    }

    task.status = 'failed';
    task.error = '无法连接目标设备下载该文件';
    notifyListeners();
    return task;
  }

  File _resolveUniqueSaveFileSync(Directory dir, String rawName) {
    final safeName = rawName.replaceAll(RegExp(r'[/\\:\x00-\x1f]'), '_').trim();
    final baseName =
        safeName.isEmpty
            ? 'file_${DateTime.now().millisecondsSinceEpoch}'
            : safeName;
    var candidate = File('${dir.path}${Platform.pathSeparator}$baseName');
    if (!candidate.existsSync()) return candidate;
    final dot = baseName.lastIndexOf('.');
    final stem = dot > 0 ? baseName.substring(0, dot) : baseName;
    final ext = dot > 0 ? baseName.substring(dot) : '';
    for (int i = 1; i < 1000; i++) {
      candidate = File('${dir.path}${Platform.pathSeparator}${stem}_$i$ext');
      if (!candidate.existsSync()) return candidate;
    }
    return candidate;
  }

  Future<File> _resolveUniqueSaveFile(Directory dir, String rawName) async =>
      _resolveUniqueSaveFileSync(dir, rawName);

  // ===========================================================================
  // Local HTTP Server Request Handler
  // ===========================================================================

  Future<void> _handleHttpRequest(HttpRequest req) async {
    req.response.headers.set('Access-Control-Allow-Origin', '*');
    req.response.headers.set(
      'Access-Control-Allow-Methods',
      'GET, POST, OPTIONS',
    );
    req.response.headers.set(
      'Access-Control-Allow-Headers',
      'Content-Type, X-File-Name, X-File-Size, X-Sender-Id, X-Sender-Name, X-Sender-Platform, X-Transfer-Id, Range',
    );
    if (req.method == 'OPTIONS') {
      req.response.statusCode = HttpStatus.noContent;
      await req.response.close();
      return;
    }

    final path = req.uri.path;
    try {
      if (path == '/api/peer/ws' &&
          WebSocketTransformer.isUpgradeRequest(req)) {
        final ws = await WebSocketTransformer.upgrade(req);
        _handlePeerWebSocket(ws);
        return;
      }

      if (req.method == 'GET' && path == '/api/peer/info') {
        final info = _buildLocalNodeInfoMap();
        req.response
          ..statusCode = HttpStatus.ok
          ..headers.contentType = ContentType.json
          ..write(jsonEncode(info));
        await req.response.close();
        return;
      }

      if (req.method == 'GET' && path == '/api/peer/screen') {
        final mode = req.uri.queryParameters['mode'] ?? 'auto';
        final maxWidth =
            int.tryParse(req.uri.queryParameters['maxWidth'] ?? '') ?? 1280;
        final quality =
            int.tryParse(req.uri.queryParameters['quality'] ?? '') ?? 72;
        final displayIndex =
            int.tryParse(req.uri.queryParameters['displayIndex'] ?? '') ?? -1;
        final frame = await captureLocalScreenFrame(
          mode: mode,
          maxWidth: maxWidth,
          quality: quality,
          displayIndex: displayIndex,
        );
        if (frame == null) {
          req.response.statusCode = HttpStatus.serviceUnavailable;
          await req.response.close();
          return;
        }
        req.response.statusCode = HttpStatus.ok;
        req.response.headers.set(HttpHeaders.contentTypeHeader, frame.mimeType);
        req.response.headers.set('X-Capture-Mode', frame.actualMode);
        req.response.headers.set('X-Screen-Width', frame.width.toString());
        req.response.headers.set('X-Screen-Height', frame.height.toString());
        req.response.headers.set(
          'X-Display-Count',
          frame.displayCount.toString(),
        );
        req.response.headers.set('Cache-Control', 'no-store');
        req.response.contentLength = frame.bytes.length;
        req.response.add(frame.bytes);
        await req.response.close();
        return;
      }

      if (req.method == 'POST' && path == '/api/peer/control') {
        final rawBody = await utf8.decoder.bind(req).join();
        final payload = jsonDecode(rawBody) as Map<String, dynamic>;
        final result = await _executeIncomingControlCommand(payload);
        req.response
          ..statusCode = HttpStatus.ok
          ..headers.contentType = ContentType.json
          ..write(jsonEncode(result));
        await req.response.close();
        return;
      }

      if (req.method == 'POST' && path == '/api/peer/message') {
        final rawBody = await utf8.decoder.bind(req).join();
        final decoded = jsonDecode(rawBody) as Map<String, dynamic>;
        final senderIp = req.connectionInfo?.remoteAddress.address;
        final msg = PeerChatMessage.fromJson(
          decoded,
          isOutgoingOverride: false,
        );
        _appendChatMessage(msg, isIncoming: true);
        if (senderIp != null &&
            msg.senderId.isNotEmpty &&
            msg.senderId != _deviceId &&
            !_peers.containsKey(msg.senderId)) {
          unawaited(_probeSingleEndpoint('$senderIp:$defaultHttpPort'));
        }
        req.response
          ..statusCode = HttpStatus.ok
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({'ok': true}));
        await req.response.close();
        return;
      }

      if (req.method == 'POST' && path == '/api/peer/file-upload') {
        await _handleIncomingFileUploadRequest(req);
        return;
      }

      if (req.method == 'POST' && path == '/api/peer/file-cancel') {
        final rawBody = await utf8.decoder.bind(req).join();
        final decoded =
            rawBody.trim().isNotEmpty
                ? (jsonDecode(rawBody) as Map<String, dynamic>)
                : const <String, dynamic>{};
        final tfId = (decoded['transferId'] ?? '').toString().trim();
        if (tfId.isNotEmpty) {
          _cancelledIncomingWireIds.add(tfId);
          cancelTransfer(tfId);
        }
        req.response
          ..statusCode = HttpStatus.ok
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({'ok': true}));
        await req.response.close();
        return;
      }

      if (req.method == 'GET' && path == '/api/peer/outgoing-file') {
        final tfId = (req.uri.queryParameters['id'] ?? '').trim();
        final token = (req.uri.queryParameters['token'] ?? '').trim();
        final entry = _outgoingDirectPullEntries[tfId];
        if (entry == null || entry.token != token) {
          req.response.statusCode = HttpStatus.notFound;
          await req.response.close();
          return;
        }
        req.response.statusCode = HttpStatus.ok;
        req.response.bufferOutput = false;
        req.response.headers.set(
          HttpHeaders.contentTypeHeader,
          'application/octet-stream',
        );
        if (entry.totalBytes > 0) {
          req.response.contentLength = entry.totalBytes;
        }
        if (entry.fileObj != null) {
          await for (final chunk in entry.fileObj!.openRead()) {
            req.response.add(chunk);
            entry.onChunkSent(chunk.length);
          }
        } else if (entry.rawBytes != null) {
          req.response.add(entry.rawBytes!);
          entry.onChunkSent(entry.rawBytes!.length);
        }
        await req.response.flush();
        await req.response.close();
        return;
      }

      if (req.method == 'GET' && path == '/api/peer/files') {
        final files = await _listLocalSharedFiles();
        req.response
          ..statusCode = HttpStatus.ok
          ..headers.contentType = ContentType.json
          ..write(
            jsonEncode({
              'ok': true,
              'files': files.map((f) => f.toJson()).toList(),
            }),
          );
        await req.response.close();
        return;
      }

      if ((req.method == 'GET' || req.method == 'HEAD') &&
          path == '/api/peer/file-download') {
        await _handleSharedFileDownloadRequest(req);
        return;
      }

      final html = _buildWebConsoleHtml();
      req.response
        ..statusCode = HttpStatus.ok
        ..headers.contentType = ContentType.html
        ..write(html);
      await req.response.close();
    } catch (e) {
      try {
        req.response
          ..statusCode = HttpStatus.internalServerError
          ..write(e.toString());
        await req.response.close();
      } catch (_) {}
    }
  }

  void _handlePeerWebSocket(WebSocket ws) {
    Timer? nextFrameTimer;
    bool isStreaming = false;
    bool capturingFrame = false;
    bool pendingImmediateFrame = false;
    bool useBinaryFrames = false;
    bool clientSupportsAck = false;
    bool autoSharpen = true;
    String streamMode = 'desktop';
    int streamMaxWidth = 1920;
    int streamQuality = 78;
    int streamFps = 30;
    int streamDisplayIndex = -1;
    int frameSeq = 0;
    var flow = DesktopStreamFlow();

    Future<void> captureAndSendOnce({
      bool forceSendEvenIfUnchanged = false,
    }) async {
      if (!isStreaming || ws.readyState != WebSocket.open) return;
      if (capturingFrame) {
        pendingImmediateFrame = true;
        return;
      }

      final nowBeforeCap = DateTime.now().millisecondsSinceEpoch;
      final current = flow;
      current.expire(nowBeforeCap);
      if (current.full) {
        pendingImmediateFrame = true;
        nextFrameTimer?.cancel();
        nextFrameTimer = Timer(
          const Duration(milliseconds: 45),
          () => unawaited(captureAndSendOnce()),
        );
        return;
      }

      nextFrameTimer?.cancel();
      pendingImmediateFrame = false;
      capturingFrame = true;
      final sw = Stopwatch()..start();
      try {
        final sharpen = autoSharpen &&
            !forceSendEvenIfUnchanged &&
            current.shouldSharpen(nowBeforeCap);
        final effectiveQuality = sharpen
            ? max(streamQuality, 93).clamp(60, 96)
            : current.quality(streamQuality);
        final effectiveMaxWidth = sharpen ? max(streamMaxWidth, 1920) : streamMaxWidth;
        final frame = await captureLocalScreenFrame(
          mode: streamMode,
          maxWidth: effectiveMaxWidth,
          quality: effectiveQuality,
          displayIndex: streamDisplayIndex,
        );
        if (frame != null && isStreaming && current == flow &&
            ws.readyState == WebSocket.open) {
          final nowMs = DateTime.now().millisecondsSinceEpoch;
          if (current.shouldSend(
            digest: computeFastFrameDigest(frame.bytes),
            nowMs: nowMs,
            sharpen: sharpen,
            force: forceSendEvenIfUnchanged,
          )) {
            frameSeq = (frameSeq + 1) & 0xFFFF;
            if (clientSupportsAck) current.sent(frameSeq, nowMs);
            if (useBinaryFrames) {
              ws.add(
                encodeBinaryScreenFrame(
                  imageBytes: frame.bytes,
                  actualMode: frame.actualMode,
                  mimeType: frame.mimeType,
                  width: frame.width,
                  height: frame.height,
                  seq: frameSeq,
                  sentAtMs: nowMs,
                  displayCount: frame.displayCount,
                  displayIndex: streamDisplayIndex,
                ),
              );
            } else {
              ws.add(
                jsonEncode({
                  'event': 'screen_frame',
                  'seq': frameSeq,
                  'mode': frame.actualMode,
                  'mimeType': frame.mimeType,
                  'width': frame.width,
                  'height': frame.height,
                  'displayCount': frame.displayCount,
                  'displayIndex': streamDisplayIndex,
                  'data': base64Encode(frame.bytes),
                }),
              );
            }
          }
        }
      } catch (_) {
      } finally {
        sw.stop();
        capturingFrame = false;
      }
      if (!isStreaming || ws.readyState != WebSocket.open) return;
      final interval = flow.intervalMs(streamFps.clamp(1, 60), nowBeforeCap);
      final immediate = pendingImmediateFrame && !flow.full;
      nextFrameTimer = Timer(
        Duration(milliseconds: immediate ? 4 : max(4, interval - sw.elapsedMilliseconds)),
        () => unawaited(captureAndSendOnce(forceSendEvenIfUnchanged: immediate)),
      );
    }

    ws.listen(
      (data) async {
        try {
          if (data is! String) return;
          final map = jsonDecode(data);
          if (map is! Map<String, dynamic>) return;
          final cmd = (map['cmd'] ?? map['action'] ?? '').toString();
          if (cmd == 'frame_ack') {
            final seq = int.tryParse(map['seq'].toString()) ?? -1;
            if (!flow.acknowledge(seq, DateTime.now().millisecondsSinceEpoch)) {
              return;
            }
            if (pendingImmediateFrame && !capturingFrame && isStreaming) {
              pendingImmediateFrame = false;
              nextFrameTimer?.cancel();
              unawaited(captureAndSendOnce());
            }
            return;
          }
          if (cmd == 'ping') {
            if (ws.readyState == WebSocket.open) {
              ws.add(jsonEncode({'event': 'pong', 'ts': map['ts']}));
            }
            return;
          }
          if (cmd == 'start_stream') {
            streamMode = (map['mode'] ?? 'desktop').toString();
            streamMaxWidth =
                int.tryParse((map['maxWidth'] ?? 1920).toString()) ?? 1920;
            streamQuality =
                int.tryParse((map['quality'] ?? 78).toString()) ?? 78;
            streamFps = int.tryParse((map['fps'] ?? 30).toString()) ?? 30;
            streamDisplayIndex =
                int.tryParse((map['displayIndex'] ?? -1).toString()) ?? -1;
            useBinaryFrames = map['binaryFrames'] == true;
            clientSupportsAck = map['supportsAck'] == true;
            autoSharpen = map['autoSharpen'] != false;
            flow = DesktopStreamFlow();
            if (!isStreaming &&
                map['minimizeApp'] == true &&
                (streamMode == 'desktop' || streamMode == 'auto')) {
              unawaited(minimizeLocalAppWindow());
            }
            isStreaming = true;
            nextFrameTimer?.cancel();
            unawaited(captureAndSendOnce(forceSendEvenIfUnchanged: true));
          } else if (cmd == 'stop_stream') {
            isStreaming = false;
            flow = DesktopStreamFlow();
            nextFrameTimer?.cancel();
            nextFrameTimer = null;
          } else {
            final res = await _executeIncomingControlCommand(map);
            final mType = (map['type'] ?? '').toString();
            // Skip redundant JSON control_ack on high-frequency mouse moves/drags to save bandwidth
            if (ws.readyState == WebSocket.open &&
                mType != 'move' &&
                mType != 'drag') {
              ws.add(jsonEncode({'event': 'control_ack', ...res}));
            }
            // Push an immediate frame after interactions so visual feedback is instantaneous
            if (isStreaming) {
              flow.interaction(DateTime.now().millisecondsSinceEpoch);
              if (mType != 'move') {
                unawaited(
                  captureAndSendOnce(forceSendEvenIfUnchanged: true),
                );
              }
            }
          }
        } catch (_) {}
      },
      onDone: () {
        isStreaming = false;
        nextFrameTimer?.cancel();
      },
      onError: (_) {
        isStreaming = false;
        nextFrameTimer?.cancel();
      },
    );
  }

  Future<void> _handleIncomingFileUploadRequest(HttpRequest req) async {
    final rawNameHeader = req.headers.value('x-file-name') ?? '';
    final fileName = Uri.decodeComponent(
      rawNameHeader.isNotEmpty ? rawNameHeader : '接收文件.bin',
    );
    final totalBytes =
        int.tryParse(req.headers.value('x-file-size') ?? '') ??
        (req.contentLength > 0 ? req.contentLength : 0);
    final senderId = req.headers.value('x-sender-id') ?? 'remote';
    final senderName = Uri.decodeComponent(
      req.headers.value('x-sender-name') ?? '远程客户端',
    );
    final senderPlatform = req.headers.value('x-sender-platform') ?? 'unknown';
    final transferId =
        req.headers.value('x-transfer-id') ??
        'in_${DateTime.now().millisecondsSinceEpoch}';

    if (_cancelledIncomingWireIds.contains(transferId)) {
      req.response
        ..statusCode = 499
        ..write(jsonEncode({'ok': false, 'cancelled': true}));
      await req.response.close();
      return;
    }

    final saveDir = await getPeerDownloadsDirectory();
    final targetFile = await _resolveUniqueSaveFile(saveDir, fileName);

    final task = PeerFileTransferTask(
      id: transferId,
      activeWireId: transferId,
      peerId: senderId,
      peerName: senderName,
      fileName: targetFile.uri.pathSegments.last,
      totalBytes: totalBytes,
      isUpload: false,
      savedPath: targetFile.path,
      createdAt: DateTime.now(),
    );
    _transfers.insert(0, task);
    _activeTransferAborters[transferId] = () {
      task.isCancelled = true;
      task.status = 'cancelled';
      task.speedBytesPerSec = 0;
      _cancelledIncomingWireIds.add(transferId);
      try {
        req.response.detachSocket(writeHeaders: false).then((s) {
          s.destroy();
        }).catchError((_) {});
      } catch (_) {}
    };
    notifyListeners();

    final startedAtMs = DateTime.now().millisecondsSinceEpoch;
    final sink = targetFile.openWrite();
    int lastNotifyMs = 0;
    try {
      await for (final chunk in req) {
        if (task.isCancelled || _cancelledIncomingWireIds.contains(transferId)) {
          throw Exception('已取消文件传输');
        }
        sink.add(chunk);
        task.transferredBytes += chunk.length;
        final nowMs = DateTime.now().millisecondsSinceEpoch;
        if (nowMs - lastNotifyMs >= 120) {
          lastNotifyMs = nowMs;
          final elapsedSec = ((nowMs - startedAtMs) / 1000.0).clamp(
            0.05,
            86400.0,
          );
          task.speedBytesPerSec = task.transferredBytes / elapsedSec;
          _updatePendingClipboardTransferProgress(
            transferId,
            totalBytes > 0
                ? (task.transferredBytes / totalBytes).clamp(0.01, 0.99)
                : 0.5,
            transferredBytes: task.transferredBytes,
            totalBytes: totalBytes,
            speedBytesPerSec: task.speedBytesPerSec,
          );
          notifyListeners();
        }
      }
      await sink.flush();
      await sink.close();

      if (task.isCancelled || _cancelledIncomingWireIds.contains(transferId)) {
        throw Exception('已取消文件传输');
      }
      if (totalBytes > 0 && task.transferredBytes != totalBytes) {
        throw Exception(
          '文件接收中断或不完整 (${task.transferredBytes} / $totalBytes 字节)',
        );
      }

      task.status = 'completed';
      final deferHeavyUnpack =
          task.transferredBytes > 16 * 1024 * 1024 &&
          (_pendingIncomingClipboardTransfers.containsKey(transferId) ||
              targetFile.path.toLowerCase().endsWith('.lgfolder.zip'));
      if (deferHeavyUnpack) {
        req.response
          ..statusCode = HttpStatus.ok
          ..headers.contentType = ContentType.json
          ..write(
            jsonEncode({
              'ok': true,
              'savedPath': task.savedPath,
              'size': task.transferredBytes,
              'extractingInBackground': true,
            }),
          );
        await req.response.close();
        unawaited(() async {
          await _postProcessCompletedIncomingTransfer(
            transferId: transferId,
            task: task,
            targetFile: targetFile,
          );
          final savedName =
              task.savedPath
                  .split(RegExp(r'[/\\]'))
                  .where((s) => s.isNotEmpty)
                  .lastOrNull ??
              targetFile.uri.pathSegments.last;
          _appendChatMessage(
            PeerChatMessage(
              id: transferId,
              senderId: senderId,
              senderName: senderName,
              senderPlatform: senderPlatform,
              targetId: _deviceId,
              text: '收到文件：$savedName',
              type: 'file',
              fileName: savedName,
              fileSize: task.transferredBytes,
              localFilePath: task.savedPath,
              timestamp: DateTime.now(),
              isOutgoing: false,
            ),
            isIncoming: true,
          );
          notifyListeners();
        }());
        return;
      }

      await _postProcessCompletedIncomingTransfer(
        transferId: transferId,
        task: task,
        targetFile: targetFile,
      );
      final savedName =
          task.savedPath
              .split(RegExp(r'[/\\]'))
              .where((s) => s.isNotEmpty)
              .lastOrNull ??
          targetFile.uri.pathSegments.last;
      _appendChatMessage(
        PeerChatMessage(
          id: transferId,
          senderId: senderId,
          senderName: senderName,
          senderPlatform: senderPlatform,
          targetId: _deviceId,
          text: '收到文件：$savedName',
          type: 'file',
          fileName: savedName,
          fileSize: task.transferredBytes,
          localFilePath: task.savedPath,
          timestamp: DateTime.now(),
          isOutgoing: false,
        ),
        isIncoming: true,
      );
      notifyListeners();

      req.response
        ..statusCode = HttpStatus.ok
        ..headers.contentType = ContentType.json
        ..write(
          jsonEncode({
            'ok': true,
            'savedPath': task.savedPath,
            'size': task.transferredBytes,
          }),
        );
      await req.response.close();
    } catch (e) {
      try {
        await sink.close();
      } catch (_) {}
      try {
        if (await targetFile.exists()) {
          await targetFile.delete();
        }
      } catch (_) {}
      final cancelled =
          task.isCancelled || _cancelledIncomingWireIds.contains(transferId);
      task.status = cancelled ? 'cancelled' : 'failed';
      task.error = cancelled ? null : e.toString().replaceFirst('Exception: ', '');
      task.speedBytesPerSec = 0;
      _failOrCancelPendingClipboardTransfer(
        transferId,
        isCancelled: cancelled,
        error: task.error,
      );
      notifyListeners();
      try {
        req.response
          ..statusCode = cancelled ? 499 : HttpStatus.internalServerError
          ..write(jsonEncode({'ok': false, 'error': e.toString()}));
        await req.response.close();
      } catch (_) {}
    } finally {
      _activeTransferAborters.remove(transferId);
    }
  }

  static bool _isMediaOrShareableFileName(
    String name, {
    required bool allFiles,
  }) {
    if (name.isEmpty || name.startsWith('.')) return false;
    if (allFiles) return true;
    final lower = name.toLowerCase();
    const exts = <String>[
      '.mp4',
      '.mkv',
      '.mov',
      '.avi',
      '.webm',
      '.m4v',
      '.ts',
      '.flv',
      '.m3u8',
      '.mp3',
      '.flac',
      '.m4a',
      '.wav',
      '.aac',
      '.ogg',
      '.jpg',
      '.jpeg',
      '.png',
      '.gif',
      '.webp',
      '.srt',
      '.ass',
      '.vtt',
    ];
    return exts.any(lower.endsWith);
  }

  Future<File?> _resolveSharedRelativePathToFile(String rawRel) async {
    var rel = rawRel.trim().replaceAll('\\', '/');
    if (rel.isEmpty ||
        rel.contains('\x00') ||
        rel.startsWith('/') ||
        rel.split('/').any((seg) => seg == '..' || seg == '.' || seg.isEmpty)) {
      return null;
    }

    Directory baseDir;
    if (rel.startsWith('@lib/')) {
      if (!_shareLocalMediaLibrary) return null;
      rel = rel.substring(5);
      if (rel.isEmpty) return null;
      final libRoot =
          await RemoteStorageService.ensureLocalDownloadsRootInitialized();
      baseDir = Directory(libRoot);
    } else {
      baseDir = await getPeerDownloadsDirectory();
    }

    final nativeRel = rel.replaceAll('/', Platform.pathSeparator);
    final candidate = File(
      '${baseDir.path}${Platform.pathSeparator}$nativeRel',
    );
    if (!await candidate.exists()) return null;
    try {
      final resolvedBase = await baseDir.resolveSymbolicLinks();
      final resolvedFile = await candidate.resolveSymbolicLinks();
      final normalizedBase =
          resolvedBase.endsWith(Platform.pathSeparator)
              ? resolvedBase
              : '$resolvedBase${Platform.pathSeparator}';
      if (!resolvedFile.startsWith(normalizedBase)) {
        return null;
      }
    } catch (_) {}
    return candidate;
  }

  Future<List<PeerSharedFileItem>> _listLocalSharedFiles() async {
    final result = <PeerSharedFileItem>[];
    final seenRealPaths = <String>{};

    Future<void> collectFromRoot(
      Directory rootDir, {
      required String relPrefix,
      required String displayPrefix,
      required bool allFiles,
      int maxDepth = 2,
    }) async {
      if (!await rootDir.exists()) return;
      Future<void> walk(Directory cur, String subRel, int depth) async {
        try {
          await for (final entity in cur.list(followLinks: false)) {
            final segName =
                entity.uri.pathSegments.where((s) => s.isNotEmpty).lastOrNull ??
                '';
            if (segName.isEmpty || segName.startsWith('.')) continue;
            final nextSubRel = subRel.isEmpty ? segName : '$subRel/$segName';
            if (entity is File) {
              if (!_isMediaOrShareableFileName(segName, allFiles: allFiles)) {
                continue;
              }
              try {
                final absKey = entity.path;
                if (!seenRealPaths.add(absKey)) continue;
                final stat = await entity.stat();
                final fullRel =
                    relPrefix.isEmpty ? nextSubRel : '$relPrefix/$nextSubRel';
                final shownName =
                    displayPrefix.isEmpty
                        ? (subRel.isEmpty ? segName : '$subRel/$segName')
                        : '$displayPrefix${subRel.isEmpty ? segName : '$subRel/$segName'}';
                result.add(
                  PeerSharedFileItem(
                    name: shownName,
                    relativePath: fullRel,
                    size: stat.size,
                    modifiedAt: stat.modified,
                  ),
                );
              } catch (_) {}
            } else if (entity is Directory && depth < maxDepth) {
              await walk(entity, nextSubRel, depth + 1);
            }
          }
        } catch (_) {}
      }

      await walk(rootDir, '', 1);
    }

    final receiveDir = await getPeerDownloadsDirectory();
    await collectFromRoot(
      receiveDir,
      relPrefix: '',
      displayPrefix: '',
      allFiles: true,
    );

    if (_shareLocalMediaLibrary) {
      final libRootPath =
          await RemoteStorageService.ensureLocalDownloadsRootInitialized();
      if (libRootPath.isNotEmpty && libRootPath != receiveDir.path) {
        final isMobileSandbox =
            !kIsWeb && (Platform.isIOS || Platform.isAndroid);
        await collectFromRoot(
          Directory(libRootPath),
          relPrefix: '@lib',
          displayPrefix: '[资料库] ',
          allFiles: isMobileSandbox,
        );
      }
    }

    result.sort((a, b) => b.modifiedAt.compareTo(a.modifiedAt));
    return result;
  }

  Future<void> _handleSharedFileDownloadRequest(HttpRequest req) async {
    final rel = (req.uri.queryParameters['path'] ?? '').trim();
    final file = await _resolveSharedRelativePathToFile(rel);
    if (file == null) {
      req.response.statusCode = HttpStatus.notFound;
      await req.response.close();
      return;
    }
    final cleanFileName = file.uri.pathSegments.last;
    final totalSize = await file.length();
    final rangeHeader = req.headers.value(HttpHeaders.rangeHeader);
    int start = 0;
    int end = totalSize > 0 ? totalSize - 1 : 0;
    bool isPartial = false;

    if (rangeHeader != null && rangeHeader.startsWith('bytes=')) {
      final parts = rangeHeader.substring(6).split('-');
      final s = int.tryParse(parts[0].trim());
      final e = parts.length > 1 ? int.tryParse(parts[1].trim()) : null;
      if (s != null && s >= 0 && s < totalSize) {
        start = s;
        end = (e != null && e >= s && e < totalSize) ? e : totalSize - 1;
        isPartial = true;
      }
    }

    final contentLength = totalSize == 0 ? 0 : (end - start + 1);
    req.response.statusCode =
        isPartial ? HttpStatus.partialContent : HttpStatus.ok;
    req.response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
    req.response.headers.set(
      HttpHeaders.contentTypeHeader,
      _inferMimeType(cleanFileName),
    );
    req.response.headers.set(
      'Content-Disposition',
      'inline; filename="${Uri.encodeComponent(cleanFileName)}"',
    );
    if (isPartial) {
      req.response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes $start-$end/$totalSize',
      );
    }
    req.response.contentLength = contentLength;
    if (req.method == 'HEAD' || contentLength <= 0) {
      await req.response.close();
      return;
    }
    await req.response.addStream(file.openRead(start, end + 1));
    await req.response.close();
  }

  static String _inferMimeType(String fileName) {
    final lower = fileName.toLowerCase();
    if (lower.endsWith('.mp4') || lower.endsWith('.m4v')) return 'video/mp4';
    if (lower.endsWith('.mkv')) return 'video/x-matroska';
    if (lower.endsWith('.mov')) return 'video/quicktime';
    if (lower.endsWith('.webm')) return 'video/webm';
    if (lower.endsWith('.ts')) return 'video/mp2t';
    if (lower.endsWith('.mp3')) return 'audio/mpeg';
    if (lower.endsWith('.flac')) return 'audio/flac';
    if (lower.endsWith('.wav')) return 'audio/wav';
    if (lower.endsWith('.png')) return 'image/png';
    if (lower.endsWith('.jpg') || lower.endsWith('.jpeg')) return 'image/jpeg';
    return 'application/octet-stream';
  }

  /// Detects all local IPv4 addresses (LAN + Tailscale `100.x.x.x` + ZeroTier)
  /// AND Global Unicast IPv6 addresses (`2xxx:...` / `3xxx:...`) for zero-relay cross-network direct P2P!
  static Future<({List<String> ipv4s, List<String> globalIpv6s})>
  _detectAllLocalAddresses() async {
    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.any,
        includeLoopback: false,
      );
      final primaryV4 = <String>[];
      final secondaryV4 = <String>[];
      final virtualV4 = <String>[];
      final globalV6 = <String>[];

      for (final iface in interfaces) {
        final name = iface.name.toLowerCase();
        final isVirtual =
            name.contains('vethernet') ||
            name.contains('wsl') ||
            name.contains('hyper-v') ||
            name.contains('vmware') ||
            name.contains('vmnet') ||
            name.contains('virtualbox') ||
            name.contains('vbox') ||
            name.contains('docker') ||
            name.contains('npcap') ||
            name.contains('loopback') ||
            name.startsWith('utun') ||
            name.startsWith('tun') ||
            name.startsWith('tap') ||
            name.startsWith('ppp') ||
            name.startsWith('ipsec') ||
            name.startsWith('ccmni') ||
            name.startsWith('rmnet') ||
            name.startsWith('pdp_ip');
        final isPhysicalLan =
            !isVirtual &&
            (name.startsWith('en') ||
                name.startsWith('wlan') ||
                name.startsWith('eth') ||
                name.startsWith('wi-fi') ||
                name.contains('以太网') ||
                name.contains('本地连接') ||
                name.contains('无线网络'));
        for (final addr in iface.addresses) {
          if (addr.type == InternetAddressType.IPv4) {
            final ip = addr.address;
            if (!ip.startsWith('169.254.') &&
                !ip.startsWith('198.18.') &&
                !ip.startsWith('198.19.') &&
                ip != '127.0.0.1') {
              if (isPhysicalLan) {
                if (!primaryV4.contains(ip)) primaryV4.add(ip);
              } else if (isVirtual) {
                if (!virtualV4.contains(ip)) virtualV4.add(ip);
              } else {
                if (!secondaryV4.contains(ip)) secondaryV4.add(ip);
              }
            }
          } else if (addr.type == InternetAddressType.IPv6 && !isVirtual) {
            // Strip `%interface` zone index if present
            final rawV6 = addr.address.split('%').first.trim().toLowerCase();
            // Global Unicast IPv6 starts with `2` or `3` (`2000::/3`, excluding `2002:` 6to4 / `2001:db8:` doc)
            final isGlobalUnicast =
                (rawV6.startsWith('2') || rawV6.startsWith('3')) &&
                !rawV6.startsWith('2001:db8:') &&
                !rawV6.startsWith('fe80:') &&
                rawV6 != '::1';
            if (isGlobalUnicast && !globalV6.contains(rawV6)) {
              globalV6.add(rawV6);
            }
          }
        }
      }
      primaryV4.sort();
      secondaryV4.sort();
      virtualV4.sort();
      return (
        ipv4s: [...primaryV4, ...secondaryV4, ...virtualV4],
        globalIpv6s: globalV6.take(3).toList(),
      );
    } catch (_) {
      return const (ipv4s: <String>[], globalIpv6s: <String>[]);
    }
  }

  String _buildWebConsoleHtml() {
    final safeName = const HtmlEscape().convert(_deviceName);
    return '''
<!DOCTYPE html>
<html lang="zh-CN">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1">
  <title>$safeName · 流光设备互联远程控制台</title>
  <style>
    * { box-sizing: border-box; }
    body {
      margin: 0; padding: 14px;
      background: #0B0D13; color: #F1F5F9;
      font-family: -apple-system, BlinkMacSystemFont, "PingFang SC", sans-serif;
    }
    .wrap { max-width: 1080px; margin: 0 auto; }
    .header {
      display: flex; align-items: center; justify-content: space-between;
      background: #161923; border: 1px solid #2A3042;
      padding: 12px 16px; border-radius: 14px; margin-bottom: 12px;
    }
    .screen-box {
      background: #050608; border: 1px solid #2A3042;
      border-radius: 14px; overflow: hidden; text-align: center;
      position: relative; margin-bottom: 12px;
    }
    #screenImg { width: 100%; max-height: 72vh; object-fit: contain; cursor: crosshair; display: block; margin: 0 auto; }
    .toolbar {
      display: flex; flex-wrap: wrap; gap: 8px;
      background: #161923; border: 1px solid #2A3042;
      padding: 12px; border-radius: 14px; margin-bottom: 12px;
    }
    button, select, input[type="text"] {
      background: #232838; color: #F8FAFC;
      border: 1px solid #384159; border-radius: 10px;
      padding: 8px 12px; font-size: 13px; font-weight: 600;
    }
    button:hover { background: #0284C7; border-color: #38BDF8; cursor: pointer; }
    .flex-grow { flex: 1; min-width: 180px; }
  </style>
</head>
<body>
  <div class="wrap">
    <div class="header">
      <div>
        <strong style="font-size:16px;color:#38BDF8;">🖥️ $safeName · 远程桌面与互联中心</strong>
        <div style="font-size:12px;color:#94A3B8;margin-top:2px;">点击下方画面即可直接远程操控，支持发送文字、快捷键、消息与传输文件</div>
      </div>
      <div>
        <select id="modeSel" onchange="refreshScreen()">
          <option value="auto">自动画面 (桌面/应用)</option>
          <option value="desktop">系统全桌面</option>
          <option value="app">应用内画面</option>
        </select>
      </div>
    </div>
    <div class="screen-box">
      <img id="screenImg" src="/api/peer/screen?mode=auto" alt="远程画面加载中..." onclick="onScreenClick(event)" />
    </div>
    <div class="toolbar">
      <button onclick="sendKey('up')">⬆️ 上</button>
      <button onclick="sendKey('down')">⬇️ 下</button>
      <button onclick="sendKey('left')">⬅️ 左</button>
      <button onclick="sendKey('right')">➡️ 右</button>
      <button onclick="sendKey('enter')">⏎ 确定</button>
      <button onclick="sendKey('back')">🔙 返回</button>
      <button onclick="sendKey('space')">⏯️ 播放/暂停</button>
      <button onclick="sendKey('home')">🏠 首页</button>
    </div>
    <div class="toolbar">
      <input type="text" id="textInp" class="flex-grow" placeholder="输入远程文字或发送聊天消息..." />
      <button onclick="sendRemoteText()">⌨️ 填入远程输入框</button>
      <button onclick="sendChatMsg()">💬 发送聊天消息</button>
    </div>
  </div>
  <script>
    const img = document.getElementById('screenImg');
    const modeSel = document.getElementById('modeSel');
    function refreshScreen() {
      const m = modeSel.value;
      img.src = '/api/peer/screen?mode=' + m + '&t=' + Date.now();
    }
    setInterval(refreshScreen, 450);
    function onScreenClick(e) {
      const rect = img.getBoundingClientRect();
      const nx = Math.max(0, Math.min(1, (e.clientX - rect.left) / Math.max(1, rect.width)));
      const ny = Math.max(0, Math.min(1, (e.clientY - rect.top) / Math.max(1, rect.height)));
      fetch('/api/peer/control', {
        method: 'POST',
        headers: {'Content-Type': 'application/json'},
        body: JSON.stringify({action: 'mouse', type: 'tap', nx: nx, ny: ny, targetMode: modeSel.value === 'desktop' ? 'desktop' : 'app'})
      }).then(() => setTimeout(refreshScreen, 80));
    }
    function sendKey(k) {
      fetch('/api/peer/control', {
        method: 'POST',
        headers: {'Content-Type': 'application/json'},
        body: JSON.stringify({action: 'key', key: k, targetMode: modeSel.value === 'desktop' ? 'desktop' : 'app'})
      }).then(() => setTimeout(refreshScreen, 80));
    }
    function sendRemoteText() {
      const val = document.getElementById('textInp').value;
      if (!val) return;
      fetch('/api/peer/control', {
        method: 'POST',
        headers: {'Content-Type': 'application/json'},
        body: JSON.stringify({action: 'text', text: val, submit: true, targetMode: modeSel.value === 'desktop' ? 'desktop' : 'app'})
      });
    }
    function sendChatMsg() {
      const val = document.getElementById('textInp').value;
      if (!val) return;
      fetch('/api/peer/message', {
        method: 'POST',
        headers: {'Content-Type': 'application/json'},
        body: JSON.stringify({id: 'web_' + Date.now(), senderId: 'web_browser', senderName: '网页端控制台', text: val, type: 'text', timestampMs: Date.now()})
      }).then(() => { document.getElementById('textInp').value = ''; alert('消息已发送'); });
    }
  </script>
</body>
</html>
''';
  }

  // ===========================================================================
  // Cross-Device Real-Time Clipboard Sync & Persistent History Management
  // (Supports Text, Links, Stream URLs, Images, Files, Recursive Folders & Drag-Drop)
  // ===========================================================================

  bool get clipboardAutoSyncEnabled => _clipboardAutoSyncEnabled;
  int get clipboardAutoSyncMaxFileMb => _clipboardAutoSyncMaxFileMb;
  int get clipboardHistoryLimit => _clipboardHistoryLimit;
  Set<String> get clipboardBlockedPeerIds =>
      Set.unmodifiable(_clipboardBlockedPeerIds);
  List<PeerClipboardEntry> get clipboardHistory =>
      List.unmodifiable(_clipboardHistory);
  int get unreadRemoteClipboardCount => _unreadRemoteClipboardCount;
  PeerClipboardEntry? get latestRemoteClipboardToast =>
      _latestRemoteClipboardToast;

  /// True while any `PeerClipboardManagerView` (Tab 4 or Global Clipboard Drawer)
  /// is mounted on screen so native drag-and-drop routes dropped files/folders directly to Clipboard.
  bool get isClipboardDropTargetActive => _activeClipboardDropViewCount > 0;
  bool get isClipboardDragHovering => _isClipboardDragHovering;

  void registerClipboardDropTarget() {
    _activeClipboardDropViewCount++;
  }

  void unregisterClipboardDropTarget() {
    if (_activeClipboardDropViewCount > 0) {
      _activeClipboardDropViewCount--;
    }
    if (_activeClipboardDropViewCount == 0 && _isClipboardDragHovering) {
      _isClipboardDragHovering = false;
      notifyListeners();
    }
  }

  void setClipboardDragHovering(bool active) {
    if (_isClipboardDragHovering == active) return;
    _isClipboardDragHovering = active;
    notifyListeners();
  }

  bool isPeerAllowedForClipboardSync(String peerDeviceId) =>
      !_clipboardBlockedPeerIds.contains(peerDeviceId);

  /// Requests switching `PeerMeshScreen` directly to `剪贴板互通` (`workspaceTab == 4`).
  void requestOpenClipboardSyncWindow() {
    _pendingRequestedWorkspaceTab = 4;
    clearUnreadRemoteClipboardCount();
    notifyListeners();
  }

  void clearUnreadRemoteClipboardCount() {
    if (_unreadRemoteClipboardCount == 0 &&
        _latestRemoteClipboardToast == null) {
      return;
    }
    _unreadRemoteClipboardCount = 0;
    _latestRemoteClipboardToast = null;
    notifyListeners();
  }

  PeerClipboardEntry? consumeLatestRemoteClipboardToast() {
    final item = _latestRemoteClipboardToast;
    if (item == null) return null;
    _latestRemoteClipboardToast = null;
    notifyListeners();
    return item;
  }

  Future<void> setClipboardAutoSyncEnabled(bool enabled) async {
    if (_clipboardAutoSyncEnabled == enabled) return;
    _clipboardAutoSyncEnabled = enabled;
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_prefClipboardAutoSyncKey, enabled);
    } catch (_) {}
  }

  /// Sets the automatic real-time sync threshold (in MB) for OS-copied files/folders.
  /// `0` means unlimited; manual push and drag-and-drop into Clipboard always transfer regardless of size.
  Future<void> setClipboardAutoSyncMaxFileMb(int maxMb) async {
    final normalized = maxMb <= 0 ? 0 : maxMb.clamp(5, 10240);
    if (_clipboardAutoSyncMaxFileMb == normalized) return;
    _clipboardAutoSyncMaxFileMb = normalized;
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt(_prefClipboardAutoSyncMaxMbKey, normalized);
    } catch (_) {}
  }

  Future<void> setClipboardHistoryLimit(int limit) async {
    final clamped = limit.clamp(20, 1000);
    if (_clipboardHistoryLimit == clamped) return;
    _clipboardHistoryLimit = clamped;
    _trimClipboardHistoryToLimit();
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt(_prefClipboardHistoryLimitKey, clamped);
    } catch (_) {}
    await _persistClipboardHistory();
  }

  Future<void> setPeerClipboardSyncAllowed(
    String peerDeviceId,
    bool allowed,
  ) async {
    if (peerDeviceId.trim().isEmpty) return;
    final changed =
        allowed
            ? _clipboardBlockedPeerIds.remove(peerDeviceId)
            : _clipboardBlockedPeerIds.add(peerDeviceId);
    if (!changed) return;
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList(
        _prefClipboardBlockedPeersKey,
        _clipboardBlockedPeerIds.toList(),
      );
    } catch (_) {}
  }

  void _startClipboardMonitorTimer() {
    _clipboardWatchTimer?.cancel();
    if (!kIsWeb && Platform.environment.containsKey('FLUTTER_TEST')) {
      return;
    }
    // Desktop polls every 900ms using 0-overhead OS change token first;
    // mobile relies primarily on foreground resume + manual push/pull.
    final isDesktop =
        !kIsWeb &&
        (Platform.isMacOS || Platform.isWindows || Platform.isLinux);
    if (!isDesktop) return;
    _clipboardWatchTimer = Timer.periodic(
      const Duration(milliseconds: 900),
      (_) => unawaited(pollLocalClipboardOnce()),
    );
  }

  void stopClipboardMonitorTimer() {
    _clipboardWatchTimer?.cancel();
    _clipboardWatchTimer = null;
  }

  void _suppressClipboardEcho(
    String contentHash, {
    String? extraSignature,
    Duration ttl = const Duration(seconds: 25),
  }) {
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    _suppressedClipboardHashesUntilMs.removeWhere((_, exp) => exp < nowMs);
    if (contentHash.isNotEmpty) {
      _suppressedClipboardHashesUntilMs[contentHash] =
          nowMs + ttl.inMilliseconds;
      _lastObservedLocalClipboardHash = contentHash;
    }
    if (extraSignature != null && extraSignature.isNotEmpty) {
      _suppressedClipboardHashesUntilMs[extraSignature] =
          nowMs + ttl.inMilliseconds;
    }
  }

  bool _isClipboardEchoSuppressed(String contentHash, {String? extraSignature}) {
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    _suppressedClipboardHashesUntilMs.removeWhere((_, exp) => exp < nowMs);
    if (contentHash.isNotEmpty) {
      final exp = _suppressedClipboardHashesUntilMs[contentHash];
      if (exp != null && exp >= nowMs) return true;
    }
    if (extraSignature != null && extraSignature.isNotEmpty) {
      final expSig = _suppressedClipboardHashesUntilMs[extraSignature];
      if (expSig != null && expSig >= nowMs) return true;
    }
    return false;
  }

  Future<Directory> getClipboardReceivedFilesDirectory() async {
    final base = await getPeerDownloadsDirectory();
    if (!kIsWeb && Platform.environment.containsKey('FLUTTER_TEST')) {
      final testDir = Directory(
        '${base.path}${Platform.pathSeparator}lg_clip_recv_${_deviceId.isEmpty ? "test" : _deviceId.replaceAll(RegExp(r"[^A-Za-z0-9_-]"), "_")}',
      );
      if (!testDir.existsSync()) {
        testDir.createSync(recursive: true);
      }
      return testDir;
    }
    final dir = Directory('${base.path}${Platform.pathSeparator}剪贴板接收');
    if (!dir.existsSync()) {
      dir.createSync(recursive: true);
    }
    return dir;
  }

  Future<String> _readLocalSystemClipboardTextOnly() async {
    final reader = customClipboardReaderForTesting;
    if (reader != null) {
      final res = await reader();
      return res?.text ?? '';
    }
    try {
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      return data?.text ?? '';
    } catch (_) {
      return '';
    }
  }

  Future<
    List<
      ({String name, String path, bool isDirectory, int size, int fileCount})
    >
  >
  _readLocalSystemClipboardFiles() async {
    final customFilesReader = customClipboardFilesReaderForTesting;
    if (customFilesReader != null) {
      return await customFilesReader();
    }
    if (customClipboardReaderForTesting != null) {
      return const [];
    }
    return NativeUtilsChannelHub.readClipboardFiles();
  }

  Future<void> _writeRawToLocalSystemClipboard({
    String? text,
    Uint8List? imageBytes,
    List<String>? filePaths,
  }) async {
    if (filePaths != null && filePaths.isNotEmpty) {
      final customFilesWriter = customClipboardFilesWriterForTesting;
      if (customFilesWriter != null) {
        await customFilesWriter(filePaths);
        return;
      }
      if (customClipboardWriterForTesting != null) {
        return;
      }
      final wroteFiles = await NativeUtilsChannelHub.writeClipboardFiles(
        filePaths,
      );
      if (wroteFiles) {
        final tok = await NativeUtilsChannelHub.getClipboardChangeToken();
        if (tok != null) _lastClipboardToken = tok;
        return;
      }
    }

    final writer = customClipboardWriterForTesting;
    if (writer != null) {
      await writer(text: text, imageBytes: imageBytes);
      return;
    }
    if (imageBytes != null && imageBytes.isNotEmpty) {
      final wroteImg = await NativeUtilsChannelHub.writeClipboardImageBytes(
        imageBytes,
      );
      if (wroteImg) {
        final tok = await NativeUtilsChannelHub.getClipboardChangeToken();
        if (tok != null) _lastClipboardToken = tok;
        return;
      }
    }
    if (text != null) {
      try {
        await Clipboard.setData(ClipboardData(text: text));
        final tok = await NativeUtilsChannelHub.getClipboardChangeToken();
        if (tok != null) _lastClipboardToken = tok;
      } catch (_) {}
    }
  }

  /// Checks the local OS clipboard once; if new content (files/folders, screenshot image,
  /// stream link, URL, or text) is detected, records it into `clipboardHistory` and
  /// (when `clipboardAutoSyncEnabled` & `allowBroadcast`) pushes it in real time to allowed peers.
  Future<PeerClipboardEntry?> pollLocalClipboardOnce({
    bool forceRead = false,
    bool allowBroadcast = true,
  }) async {
    if (_isPollingLocalClipboard) return null;
    _isPollingLocalClipboard = true;
    try {
      final customReader = customClipboardReaderForTesting;
      final customFilesReader = customClipboardFilesReaderForTesting;
      int? currentToken;
      if (customReader == null && customFilesReader == null) {
        currentToken = await NativeUtilsChannelHub.getClipboardChangeToken();
        if (!forceRead &&
            currentToken != null &&
            currentToken == _lastClipboardToken) {
          return null;
        }
      }
      final prevToken = _lastClipboardToken;
      if (currentToken != null) {
        _lastClipboardToken = currentToken;
      }

      // 1. Check OS Clipboard Files / Folders FIRST (`CF_HDROP` / `NSURL` / `text/uri-list`)
      List<PeerClipboardFileItem> capturedFiles = const [];
      if (forceRead ||
          customFilesReader != null ||
          (currentToken != null && currentToken != prevToken)) {
        final rawFiles = await _readLocalSystemClipboardFiles();
        if (rawFiles.isNotEmpty) {
          capturedFiles = [
            for (final f in rawFiles)
              PeerClipboardFileItem(
                name: f.name,
                isDirectory: f.isDirectory,
                byteSize: f.size,
                fileCount: f.fileCount,
                localPath: f.path,
              ),
          ];
        }
      }

      String? capturedText;
      Uint8List? capturedImgBytes;
      int imgW = 0;
      int imgH = 0;

      if (capturedFiles.isEmpty) {
        if (customReader != null) {
          final mockClip = await customReader();
          if (mockClip != null) {
            if (mockClip.imageBytes != null &&
                mockClip.imageBytes!.isNotEmpty) {
              capturedImgBytes = mockClip.imageBytes;
            } else if (mockClip.text != null && mockClip.text!.isNotEmpty) {
              capturedText = mockClip.text;
            }
          }
        } else {
          // 2. Check OS Clipboard raw screenshot / bitmap image (up to 32 MB)
          if (forceRead || (currentToken != null && currentToken != prevToken)) {
            final img = await NativeUtilsChannelHub.readClipboardImageOnly();
            if (img != null &&
                img.bytes.isNotEmpty &&
                img.bytes.length <= 32 * 1024 * 1024) {
              capturedImgBytes = img.bytes;
              imgW = img.width;
              imgH = img.height;
            }
          }
          // 3. Fallback to plain text
          if (capturedImgBytes == null) {
            final data = await Clipboard.getData(Clipboard.kTextPlain);
            final txt = data?.text ?? '';
            if (txt.isNotEmpty) {
              capturedText = txt;
            }
          }
        }
      }

      if (capturedFiles.isEmpty &&
          capturedImgBytes == null &&
          (capturedText == null || capturedText.isEmpty)) {
        return null;
      }

      final String contentHash;
      PeerClipboardEntry candidate;
      final now = DateTime.now();

      if (capturedFiles.isNotEmpty) {
        contentHash = PeerClipboardEntry.computeFileItemsHash(capturedFiles);
        final fileSig = PeerClipboardEntry.computeFileItemsSignature(
          capturedFiles,
        );
        if (!forceRead && contentHash == _lastObservedLocalClipboardHash) {
          return null;
        }
        if (_isClipboardEchoSuppressed(contentHash, extraSignature: fileSig)) {
          _lastObservedLocalClipboardHash = contentHash;
          return null;
        }
        final totalBytes = capturedFiles.fold<int>(
          0,
          (sum, f) => sum + f.byteSize,
        );
        candidate = PeerClipboardEntry(
          id:
              'clip_file_${now.millisecondsSinceEpoch}_${Random().nextInt(9999)}',
          contentHash: contentHash,
          kind: PeerClipboardEntry.classifyFileItemsKind(capturedFiles),
          text: PeerClipboardEntry.buildFileItemsSummaryText(capturedFiles),
          byteSize: totalBytes,
          fileItems: capturedFiles,
          sourceDeviceId: _deviceId.isEmpty ? 'local' : _deviceId,
          sourceDeviceName: _deviceName.isEmpty ? '本机' : _deviceName,
          sourcePlatform: currentPlatformName,
          isFromRemote: false,
          createdAt: now,
          updatedAt: now,
        );
      } else if (capturedImgBytes != null) {
        contentHash = PeerClipboardEntry.computeBytesHash(capturedImgBytes);
        if (!forceRead && contentHash == _lastObservedLocalClipboardHash) {
          return null;
        }
        if (_isClipboardEchoSuppressed(contentHash)) {
          _lastObservedLocalClipboardHash = contentHash;
          return null;
        }
        if (imgW <= 0 || imgH <= 0) {
          final dims = PeerClipboardEntry.tryParseImageHeaderDimensions(
            capturedImgBytes,
          );
          if (dims != null) {
            imgW = dims.width;
            imgH = dims.height;
          }
        }
        final entryId =
            'clip_img_${now.millisecondsSinceEpoch}_${Random().nextInt(9999)}';
        final savedPath = await _saveClipboardImageToCache(
          entryId,
          capturedImgBytes,
        );
        final keepBytesInMemory =
            savedPath == null || capturedImgBytes.length <= 4 * 1024 * 1024;
        candidate = PeerClipboardEntry(
          id: entryId,
          contentHash: contentHash,
          kind: 'image',
          text:
              imgW > 0 && imgH > 0
                  ? '剪贴板图片 ($imgW×$imgH)'
                  : '剪贴板图片',
          imageBytes: keepBytesInMemory ? capturedImgBytes : null,
          imageFilePath: savedPath,
          imageWidth: imgW,
          imageHeight: imgH,
          byteSize: capturedImgBytes.length,
          sourceDeviceId: _deviceId.isEmpty ? 'local' : _deviceId,
          sourceDeviceName: _deviceName.isEmpty ? '本机' : _deviceName,
          sourcePlatform: currentPlatformName,
          isFromRemote: false,
          createdAt: now,
          updatedAt: now,
        );
      } else {
        final rawText = capturedText!;
        if (rawText.length > 8 * 1024 * 1024) {
          return null;
        }
        contentHash = PeerClipboardEntry.computeTextHash(rawText);
        if (!forceRead && contentHash == _lastObservedLocalClipboardHash) {
          return null;
        }
        if (_isClipboardEchoSuppressed(contentHash)) {
          _lastObservedLocalClipboardHash = contentHash;
          return null;
        }
        candidate = PeerClipboardEntry(
          id:
              'clip_txt_${now.millisecondsSinceEpoch}_${Random().nextInt(9999)}',
          contentHash: contentHash,
          kind: PeerClipboardEntry.classifyTextKind(rawText),
          text: rawText,
          byteSize: utf8.encode(rawText).length,
          sourceDeviceId: _deviceId.isEmpty ? 'local' : _deviceId,
          sourceDeviceName: _deviceName.isEmpty ? '本机' : _deviceName,
          sourcePlatform: currentPlatformName,
          isFromRemote: false,
          createdAt: now,
          updatedAt: now,
        );
      }

      _lastObservedLocalClipboardHash = contentHash;
      final stored = await _upsertClipboardHistoryEntry(candidate);

      if (allowBroadcast && _clipboardAutoSyncEnabled) {
        final withinAutoFileCap =
            !stored.isFileOrFolder ||
            _clipboardAutoSyncMaxFileMb <= 0 ||
            stored.byteSize <= _clipboardAutoSyncMaxFileMb * 1024 * 1024;
        if (withinAutoFileCap) {
          unawaited(pushClipboardEntryToPeers(stored));
        }
      }
      return stored;
    } finally {
      _isPollingLocalClipboard = false;
    }
  }

  /// Adds local files and/or folders from disk [paths] into Clipboard History,
  /// optionally placing them onto the OS clipboard and immediately pushing/transferring
  /// them to online peers (with no auto-sync size restriction and zero main-isolate blocking).
  Future<PeerClipboardEntry?> addClipboardFilesFromPaths(
    List<String> paths, {
    bool copyToSystem = true,
    bool broadcast = true,
  }) async {
    final items = <PeerClipboardFileItem>[];
    final validPaths = <String>[];
    final seen = <String>{};
    bool anyPartialStats = false;

    for (final raw in paths) {
      var clean = raw.trim();
      while (clean.length > 3 &&
          (clean.endsWith('/') || clean.endsWith('\\'))) {
        clean = clean.substring(0, clean.length - 1);
      }
      if (clean.isEmpty || !seen.add(clean)) continue;
      final st = NativeUtilsChannelHub.computeLocalPathStatsFastSync(
        clean,
        maxEntries: 400,
        maxElapsedMs: 20,
      );
      if (!st.exists) continue;
      if (st.partial) anyPartialStats = true;
      final name =
          clean
              .split(RegExp(r'[/\\]'))
              .where((s) => s.isNotEmpty)
              .lastOrNull ??
          (st.isDirectory ? '文件夹' : '文件');
      validPaths.add(clean);
      items.add(
        PeerClipboardFileItem(
          name: name,
          isDirectory: st.isDirectory,
          byteSize: st.size,
          fileCount: st.fileCount,
          localPath: clean,
        ),
      );
    }

    if (items.isEmpty) return null;

    final hash = PeerClipboardEntry.computeFileItemsHash(items);
    final sig = PeerClipboardEntry.computeFileItemsSignature(items);
    if (copyToSystem) {
      _suppressClipboardEcho(hash, extraSignature: sig);
      await _writeRawToLocalSystemClipboard(filePaths: validPaths);
    }

    final now = DateTime.now();
    final totalBytes = items.fold<int>(0, (s, e) => s + e.byteSize);
    final entry = await _upsertClipboardHistoryEntry(
      PeerClipboardEntry(
        id: 'clip_file_${now.millisecondsSinceEpoch}_${Random().nextInt(9999)}',
        contentHash: hash,
        kind: PeerClipboardEntry.classifyFileItemsKind(items),
        text: PeerClipboardEntry.buildFileItemsSummaryText(items),
        byteSize: totalBytes,
        fileItems: items,
        sourceDeviceId: _deviceId.isEmpty ? 'local' : _deviceId,
        sourceDeviceName: _deviceName.isEmpty ? '本机' : _deviceName,
        sourcePlatform: currentPlatformName,
        isFromRemote: false,
        createdAt: now,
        updatedAt: now,
      ),
    );

    if (broadcast) {
      final hasOnlineAllowedPeer = peers.any(
        (p) => p.isOnline && isPeerAllowedForClipboardSync(p.deviceId),
      );
      final isFastInlineEligible =
          !anyPartialStats &&
          totalBytes <= 1536 * 1024 &&
          entry.totalFileCount <= 40;
      if (isFastInlineEligible) {
        await pushClipboardEntryToPeers(entry);
      } else if (hasOnlineAllowedPeer) {
        unawaited(pushClipboardEntryToPeers(entry));
      }
    }
    final latestIdx = _clipboardHistory.indexWhere((e) => e.id == entry.id);
    return latestIdx >= 0 ? _clipboardHistory[latestIdx] : entry;
  }

  /// Ingests dragged-and-dropped items (files, recursive folders, or in-memory images/bytes)
  /// directly into Cross-Device Clipboard History & Real-Time Peer Sync.
  Future<PeerClipboardEntry?> ingestDroppedItemsToClipboard(
    List<PeerDroppedFileItem> droppedItems, {
    bool copyToSystem = true,
    bool broadcast = true,
  }) async {
    if (droppedItems.isEmpty) return null;
    final resolvedPaths = <String>[];
    Directory? stageDir;

    for (final item in droppedItems) {
      final path = item.localFilePath?.trim() ?? '';
      if (path.isNotEmpty &&
          (File(path).existsSync() || Directory(path).existsSync())) {
        resolvedPaths.add(path);
        continue;
      }
      if (item.rawBytes != null && item.rawBytes!.isNotEmpty) {
        stageDir ??= await getClipboardReceivedFilesDirectory();
        final outFile = _resolveUniqueSaveFileSync(stageDir, item.name);
        outFile.writeAsBytesSync(item.rawBytes!, flush: true);
        resolvedPaths.add(outFile.path);
      }
    }

    if (resolvedPaths.isEmpty) return null;
    return addClipboardFilesFromPaths(
      resolvedPaths,
      copyToSystem: copyToSystem,
      broadcast: broadcast,
    );
  }

  /// Resolves concrete disk paths for an entry (including materializing in-memory screenshot images)
  /// so the user can drag the card directly out to Finder / File Explorer / Desktop / external apps.
  Future<List<String>> preparePathsForNativeOutboundDrag(
    PeerClipboardEntry entry,
  ) async {
    if (entry.isFileOrFolder) {
      return entry.existingLocalPathsSync();
    }
    if (entry.isImage) {
      final existing = entry.existingLocalPathsSync();
      if (existing.isNotEmpty) return existing;
      final bytes = entry.resolveImageBytesSync();
      if (bytes == null || bytes.isEmpty) return const [];
      final recvDir = await getClipboardReceivedFilesDirectory();
      final outFile = File(
        '${recvDir.path}${Platform.pathSeparator}剪贴板图片_${entry.createdAt.millisecondsSinceEpoch}.png',
      );
      if (!outFile.existsSync()) {
        outFile.writeAsBytesSync(bytes, flush: true);
      }
      return [outFile.path];
    }
    return const [];
  }

  /// Called when the application returns to foreground (especially useful on iOS/Android).
  Future<void> onAppResumedClipboardCheck() async {
    await pollLocalClipboardOnce(forceRead: false, allowBroadcast: true);
  }

  Future<String?> _saveClipboardImageToCache(
    String entryId,
    Uint8List bytes,
  ) async {
    if (kIsWeb || Platform.environment.containsKey('FLUTTER_TEST')) {
      return null;
    }
    try {
      final supportDir = await getApplicationSupportDirectory();
      final dir = Directory(
        '${supportDir.path}${Platform.pathSeparator}peer_clipboard_cache',
      );
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }
      final safeId = entryId.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_');
      final file = File('${dir.path}${Platform.pathSeparator}$safeId.png');
      await file.writeAsBytes(bytes, flush: true);
      return file.path;
    } catch (_) {
      return null;
    }
  }

  Future<PeerClipboardEntry> _upsertClipboardHistoryEntry(
    PeerClipboardEntry incoming, {
    bool isUnreadRemote = false,
  }) async {
    final existingIdx = _clipboardHistory.indexWhere(
      (e) =>
          e.id == incoming.id ||
          (incoming.contentHash.isNotEmpty &&
              e.contentHash == incoming.contentHash),
    );
    PeerClipboardEntry finalEntry;
    if (existingIdx >= 0) {
      final prev = _clipboardHistory.removeAt(existingIdx);
      final mergedPeers = <String>{
        ...prev.syncedToPeerNames,
        ...incoming.syncedToPeerNames,
      }.toList();
      finalEntry = prev.copyWith(
        kind: incoming.kind.isNotEmpty ? incoming.kind : prev.kind,
        text: incoming.text.isNotEmpty ? incoming.text : prev.text,
        imageBytes: incoming.imageBytes ?? prev.imageBytes,
        imageFilePath: incoming.imageFilePath ?? prev.imageFilePath,
        imageWidth:
            incoming.imageWidth > 0 ? incoming.imageWidth : prev.imageWidth,
        imageHeight:
            incoming.imageHeight > 0 ? incoming.imageHeight : prev.imageHeight,
        byteSize: incoming.byteSize > 0 ? incoming.byteSize : prev.byteSize,
        fileItems:
            incoming.fileItems.isNotEmpty ? incoming.fileItems : prev.fileItems,
        transferState: incoming.transferState,
        transferProgress: incoming.transferProgress,
        transferPhaseLabel: incoming.transferPhaseLabel,
        transferredBytes: incoming.transferredBytes,
        transferTotalBytes:
            incoming.transferTotalBytes > 0
                ? incoming.transferTotalBytes
                : prev.transferTotalBytes,
        transferSpeedBytesPerSec: incoming.transferSpeedBytesPerSec,
        processedFiles: incoming.processedFiles,
        totalFilesToProcess:
            incoming.totalFilesToProcess > 0
                ? incoming.totalFilesToProcess
                : prev.totalFilesToProcess,
        transferId: incoming.transferId ?? prev.transferId,
        transferError: incoming.transferError,
        clearTransferError: incoming.transferError == null,
        sourceDeviceId: incoming.sourceDeviceId,
        sourceDeviceName: incoming.sourceDeviceName,
        sourcePlatform:
            incoming.sourcePlatform.isNotEmpty
                ? incoming.sourcePlatform
                : prev.sourcePlatform,
        isFromRemote: incoming.isFromRemote,
        updatedAt: DateTime.now(),
        syncedToPeerNames: mergedPeers,
      );
    } else {
      finalEntry = incoming;
    }

    _clipboardHistory.insert(0, finalEntry);
    _trimClipboardHistoryToLimit();
    if (isUnreadRemote) {
      _unreadRemoteClipboardCount++;
      _latestRemoteClipboardToast = finalEntry;
    }
    notifyListeners();
    await _scheduleOrFlushPersistClipboardHistory();
    return finalEntry;
  }

  void _trimClipboardHistoryToLimit() {
    if (_clipboardHistory.length <= _clipboardHistoryLimit) return;
    for (int i = _clipboardHistory.length - 1;
        i >= 0 && _clipboardHistory.length > _clipboardHistoryLimit;
        i--) {
      if (!_clipboardHistory[i].isPinned) {
        final removed = _clipboardHistory.removeAt(i);
        _deleteCachedImageIfUnused(removed.imageFilePath);
      }
    }
  }

  void _deleteCachedImageIfUnused(String? path) {
    if (path == null || path.isEmpty) return;
    final stillUsed = _clipboardHistory.any((e) => e.imageFilePath == path);
    if (stillUsed) return;
    try {
      final f = File(path);
      if (f.existsSync()) {
        f.deleteSync();
      }
    } catch (_) {}
  }

  void _schedulePersistClipboardHistory() {
    if (!kIsWeb && Platform.environment.containsKey('FLUTTER_TEST')) {
      unawaited(_persistClipboardHistory());
      return;
    }
    _persistClipboardDebounceTimer?.cancel();
    _persistClipboardDebounceTimer = Timer(
      const Duration(milliseconds: 350),
      () {
        _persistClipboardDebounceTimer = null;
        unawaited(_persistClipboardHistory());
      },
    );
  }

  Future<void> _scheduleOrFlushPersistClipboardHistory() async {
    if (!kIsWeb && Platform.environment.containsKey('FLUTTER_TEST')) {
      await _persistClipboardHistory();
      return;
    }
    _schedulePersistClipboardHistory();
  }

  Future<void> _persistClipboardHistory() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final serialized = jsonEncode(
        _clipboardHistory.map((e) => e.toJson()).toList(),
      );
      await prefs.setString(_prefClipboardHistoryJsonKey, serialized);
    } catch (_) {}
  }

  /// Manually adds a custom text snippet to clipboard history (and optionally copies/syncs it).
  Future<PeerClipboardEntry?> addManualClipboardText(
    String rawText, {
    bool copyToSystem = true,
    bool broadcast = false,
  }) async {
    final text = rawText;
    if (text.trim().isEmpty) return null;
    final hash = PeerClipboardEntry.computeTextHash(text);
    final now = DateTime.now();
    if (copyToSystem) {
      _suppressClipboardEcho(hash);
      await _writeRawToLocalSystemClipboard(text: text);
    }
    final entry = await _upsertClipboardHistoryEntry(
      PeerClipboardEntry(
        id: 'clip_man_${now.millisecondsSinceEpoch}_${Random().nextInt(9999)}',
        contentHash: hash,
        kind: PeerClipboardEntry.classifyTextKind(text),
        text: text,
        byteSize: utf8.encode(text).length,
        sourceDeviceId: _deviceId.isEmpty ? 'local' : _deviceId,
        sourceDeviceName: _deviceName.isEmpty ? '本机' : _deviceName,
        sourcePlatform: currentPlatformName,
        isFromRemote: false,
        createdAt: now,
        updatedAt: now,
      ),
    );
    if (broadcast) {
      await pushClipboardEntryToPeers(entry);
    }
    return entry;
  }

  /// Edits an existing text/URL clipboard history item in place.
  Future<bool> updateClipboardEntryText(String id, String newText) async {
    if (newText.trim().isEmpty) return false;
    final idx = _clipboardHistory.indexWhere((e) => e.id == id);
    if (idx < 0 ||
        _clipboardHistory[idx].isImage ||
        _clipboardHistory[idx].isFileOrFolder) {
      return false;
    }
    final old = _clipboardHistory[idx];
    final newHash = PeerClipboardEntry.computeTextHash(newText);
    _clipboardHistory[idx] = old.copyWith(
      text: newText,
      contentHash: newHash,
      kind: PeerClipboardEntry.classifyTextKind(newText),
      byteSize: utf8.encode(newText).length,
      updatedAt: DateTime.now(),
    );
    notifyListeners();
    await _persistClipboardHistory();
    return true;
  }

  Future<void> togglePinClipboardEntry(String id) async {
    final idx = _clipboardHistory.indexWhere((e) => e.id == id);
    if (idx < 0) return;
    _clipboardHistory[idx] = _clipboardHistory[idx].copyWith(
      isPinned: !_clipboardHistory[idx].isPinned,
    );
    notifyListeners();
    await _persistClipboardHistory();
  }

  Future<void> deleteClipboardEntry(String id) async {
    final idx = _clipboardHistory.indexWhere((e) => e.id == id);
    if (idx < 0) return;
    final removed = _clipboardHistory.removeAt(idx);
    _deleteCachedImageIfUnused(removed.imageFilePath);
    notifyListeners();
    await _persistClipboardHistory();
  }

  Future<int> clearUnpinnedClipboardHistory() async {
    final before = _clipboardHistory.length;
    final removedPaths = <String?>[];
    _clipboardHistory.removeWhere((e) {
      if (!e.isPinned) {
        removedPaths.add(e.imageFilePath);
        return true;
      }
      return false;
    });
    for (final p in removedPaths) {
      _deleteCachedImageIfUnused(p);
    }
    final removedCount = before - _clipboardHistory.length;
    if (removedCount > 0) {
      notifyListeners();
      await _persistClipboardHistory();
    }
    return removedCount;
  }

  /// Copies a history entry (files/folders, image, or text) back onto this device's OS clipboard
  /// while suppressing echo re-broadcast loops.
  Future<bool> copyEntryToLocalClipboard(PeerClipboardEntry entry) async {
    if (entry.isFileOrFolder) {
      final paths = entry.existingLocalPathsSync();
      if (paths.isEmpty) return false;
      final sig = PeerClipboardEntry.computeFileItemsSignature(entry.fileItems);
      _suppressClipboardEcho(entry.contentHash, extraSignature: sig);
      await _writeRawToLocalSystemClipboard(filePaths: paths);
      return true;
    }
    _suppressClipboardEcho(entry.contentHash);
    if (entry.isImage) {
      final bytes = entry.resolveImageBytesSync();
      if (bytes == null || bytes.isEmpty) return false;
      await _writeRawToLocalSystemClipboard(imageBytes: bytes);
      return true;
    }
    if (entry.text.isEmpty) return false;
    await _writeRawToLocalSystemClipboard(text: entry.text);
    return true;
  }

  void _recordClipboardEntrySyncedPeers(
    String contentHash,
    List<String> succeededNames,
  ) {
    if (succeededNames.isEmpty) return;
    final idx = _clipboardHistory.indexWhere(
      (e) => e.contentHash == contentHash,
    );
    if (idx < 0) return;
    final cur = _clipboardHistory[idx];
    final merged = <String>{
      ...cur.syncedToPeerNames,
      ...succeededNames,
    }.toList();
    _clipboardHistory[idx] = cur.copyWith(syncedToPeerNames: merged);
    notifyListeners();
    unawaited(_persistClipboardHistory());
  }

  /// Builds a wire JSON map for [entry] when its payload fits within the inline RPC threshold.
  /// Returns `null` if [entry] is a large file/folder/image/text that requires streaming transport.
  Future<Map<String, dynamic>?> _buildInlineWireClipboardEntryIfSmall(
    PeerClipboardEntry entry,
  ) async {
    if (entry.isFileOrFolder) {
      final paths = entry.existingLocalPathsSync();
      if (paths.isEmpty) return null;
      final isSingleRegularFile =
          paths.length == 1 && !Directory(paths.first).existsSync();
      if (isSingleRegularFile) {
        final f = File(paths.first);
        final len = await f.length();
        if (len > inlineClipboardFileThresholdBytes) return null;
        final fileBytes = await f.readAsBytes();
        final map = entry.toJson(
          includeInlineImageBase64: false,
          includeLocalFilePaths: false,
        );
        map['inlineArchiveKind'] = 'raw';
        map['inlineFileName'] =
            entry.fileItems.isNotEmpty
                ? entry.fileItems.first.name
                : f.uri.pathSegments.last;
        map['inlineFileBase64'] = base64Encode(fileBytes);
        return map;
      } else {
        // Never attempt synchronous main-isolate zip packing on large or partially-statted folders!
        if (entry.byteSize > 1536 * 1024 ||
            entry.totalFileCount > 40 ||
            entry.fileItems.any((f) => f.isDirectory && f.fileCount >= 300)) {
          return null;
        }
        final zipBytes = PeerClipboardZipArchive.packPathsToZipBytes(paths);
        if (zipBytes.isEmpty ||
            zipBytes.length > inlineClipboardFileThresholdBytes) {
          return null;
        }
        final map = entry.toJson(
          includeInlineImageBase64: false,
          includeLocalFilePaths: false,
        );
        map['inlineArchiveKind'] = 'zip';
        map['inlineFileBase64'] = base64Encode(zipBytes);
        return map;
      }
    }

    if (entry.isImage) {
      final maxInlineImage =
          (!kIsWeb && Platform.environment.containsKey('FLUTTER_TEST'))
              ? 6 * 1024 * 1024
              : 2560 * 1024;
      if (entry.byteSize > maxInlineImage) return null;
      Uint8List? imgBytes = entry.imageBytes;
      if ((imgBytes == null || imgBytes.isEmpty) &&
          entry.imageFilePath != null &&
          entry.imageFilePath!.isNotEmpty) {
        final f = File(entry.imageFilePath!);
        if (await f.exists()) {
          final len = await f.length();
          if (len > maxInlineImage) return null;
          imgBytes = await f.readAsBytes();
        }
      }
      if (imgBytes == null ||
          imgBytes.isEmpty ||
          imgBytes.length > maxInlineImage) {
        return null;
      }
      final map = entry.copyWith(imageBytes: imgBytes).toJson(
        includeInlineImageBase64: true,
        includeLocalFilePaths: false,
      );
      map.remove('imageFilePath');
      return map;
    }

    if (entry.text.length > 512 * 1024 || entry.byteSize > 512 * 1024) {
      return null;
    }

    final map = entry.toJson(
      includeInlineImageBase64: false,
      includeLocalFilePaths: false,
    );
    map.remove('imageFilePath');
    return map;
  }

  /// Immediately cancels an active outgoing or incoming clipboard transfer (killing any
  /// background ZIP64 pack/extract [Isolate], aborting HTTP/WAN sockets, and notifying peers).
  Future<void> cancelClipboardEntryTransfer(String entryId) async {
    if (entryId.trim().isEmpty) return;
    _cancelledClipboardEntryIds.add(entryId);
    final callbacks = _activeClipboardEntryCancels.remove(entryId);
    if (callbacks != null) {
      for (final cb in callbacks) {
        try {
          cb();
        } catch (_) {}
      }
    }

    final matchingTfIds = <String>[
      for (final kv in _pendingIncomingClipboardTransfers.entries)
        if (kv.value.entryId == entryId) kv.key,
    ];
    for (final tfId in matchingTfIds) {
      _pendingIncomingClipboardTransfers.remove(tfId);
      cancelTransfer(tfId);
    }

    String? wireTransferId;
    String? remoteSourceId;
    final idx = _clipboardHistory.indexWhere((e) => e.id == entryId);
    if (idx >= 0) {
      final cur = _clipboardHistory[idx];
      wireTransferId = cur.transferId;
      remoteSourceId = cur.isFromRemote ? cur.sourceDeviceId : null;
      if (wireTransferId != null && wireTransferId.isNotEmpty) {
        cancelTransfer(wireTransferId);
      }
      _clipboardHistory[idx] = cur.copyWith(
        transferState: 'cancelled',
        transferPhaseLabel: '',
        transferSpeedBytesPerSec: 0,
        transferError: '已取消传输',
      );
    }
    notifyListeners();
    _schedulePersistClipboardHistory();

    final notifyTargets =
        remoteSourceId != null && remoteSourceId.isNotEmpty
            ? peers.where((p) => p.deviceId == remoteSourceId && p.isOnline).toList()
            : peers.where((p) => p.isOnline).toList();
    for (final peer in notifyTargets) {
      unawaited(
        sendRemoteControlCommand(peer, {
          'action': 'cancel_clipboard_entry',
          'entryId': entryId,
          if (wireTransferId != null && wireTransferId.isNotEmpty)
            'transferId': wireTransferId,
        }),
      );
    }
  }

  // ===========================================================================
  // Cross-Platform Terminal Host Profile Sync (LAN HTTP + Encrypted WAN RPC)
  // ===========================================================================

  Timer? _terminalHostSyncDebounceTimer;
  bool _terminalHostSyncInFlight = false;

  /// Online native Liuguang peers eligible for terminal host profile sync
  /// (excludes third-party LocalSend peers).
  List<PeerDeviceNode> get terminalSyncEligiblePeers => _peers.values
      .where(
        (p) => p.isOnline && !_localSendPeersById.containsKey(p.deviceId),
      )
      .toList(growable: false);

  void _scheduleTerminalHostSyncDebounced() {
    _terminalHostSyncDebounceTimer?.cancel();
    _terminalHostSyncDebounceTimer = Timer(const Duration(seconds: 2), () {
      unawaited(syncTerminalHostsWithPeers(silent: true));
    });
  }

  Future<Map<String, dynamic>?> _sendPeerControlRpc(
    PeerDeviceNode peer,
    Map<String, dynamic> payload, {
    Duration timeout = const Duration(seconds: 6),
  }) async {
    final fullPayload = <String, dynamic>{
      ...payload,
      'senderId': _deviceId,
      'senderName': _deviceName,
      'senderPlatform': currentPlatformName,
    };
    final hook = customControlRpcInterceptorForTesting;
    if (hook != null) {
      return hook(peer, fullPayload);
    }
    if (peer.isLanReachable) {
      try {
        final uri = Uri.parse('${peer.baseUrl}/api/peer/control');
        final req = await _httpClient
            .postUrl(uri)
            .timeout(const Duration(seconds: 4));
        req.headers.contentType = ContentType.json;
        final bodyBytes = utf8.encode(jsonEncode(fullPayload));
        req.contentLength = bodyBytes.length;
        req.add(bodyBytes);
        final resp = await req.close().timeout(timeout);
        if (resp.statusCode == HttpStatus.ok) {
          final raw = await utf8.decoder.bind(resp).join();
          final decoded = jsonDecode(raw);
          if (decoded is Map) {
            return Map<String, dynamic>.from(decoded);
          }
        } else {
          await resp.drain<void>();
        }
      } catch (_) {}
    }
    if (_isWanConnected) {
      return _sendWanRpcRequest(
        peer.deviceId,
        {
          'rpc': 'control',
          'payload': fullPayload,
        },
        timeout: timeout,
      );
    }
    return null;
  }

  Future<Map<String, dynamic>> _handleIncomingGetTerminalHostsCommand(
    Map<String, dynamic> payload,
  ) async {
    final syncSvc = TerminalHostSyncService.instance;
    await syncSvc.ensureLoaded();
    if (!syncSvc.autoSyncEnabled) {
      return {
        'ok': false,
        'disabled': true,
        'error': '对方设备已关闭终端配置同步',
      };
    }
    final snapshot = await syncSvc.loadLocalSnapshot();
    return {
      'ok': true,
      ...snapshot.toPayload(),
    };
  }

  Future<Map<String, dynamic>> _handleIncomingSyncTerminalHostsCommand(
    Map<String, dynamic> payload,
  ) async {
    final syncSvc = TerminalHostSyncService.instance;
    await syncSvc.ensureLoaded();
    if (!syncSvc.autoSyncEnabled) {
      return {
        'ok': false,
        'disabled': true,
        'error': '对方设备已关闭终端配置同步',
      };
    }
    final senderName = (payload['senderName'] ?? '远端设备').toString();
    final result = await syncSvc.applyRemoteSnapshot(
      payload,
      sourceName: senderName,
    );
    return {
      'ok': true,
      'localChanged': result.localChanged,
      'added': result.addedCount,
      'updated': result.updatedCount,
      'deleted': result.deletedCount,
      ...result.merged.toPayload(),
    };
  }

  /// Pushes the current local terminal host snapshot to all online peers
  /// without triggering re-broadcast loops.
  Future<int> broadcastTerminalHostsToPeers({bool silent = true}) async {
    final syncSvc = TerminalHostSyncService.instance;
    await syncSvc.ensureLoaded();
    if (silent && !syncSvc.autoSyncEnabled) return 0;
    final targets = terminalSyncEligiblePeers;
    if (targets.isEmpty) return 0;
    final snapshot = await syncSvc.loadLocalSnapshot();
    final payload = <String, dynamic>{
      'action': 'sync_terminal_hosts',
      ...snapshot.toPayload(),
    };
    var pushed = 0;
    await Future.wait(
      targets.map((peer) async {
        final resp = await _sendPeerControlRpc(
          peer,
          payload,
          timeout: const Duration(seconds: 5),
        );
        if (resp != null && resp['ok'] == true) {
          pushed++;
          // If the peer had newer entries, fold them back locally cleanly.
          if (resp['hosts'] is List) {
            await syncSvc.applyRemoteSnapshot(
              resp,
              sourceName: peer.deviceName,
            );
          }
        }
      }),
    );
    if (pushed > 0) {
      await syncSvc.markSynced(summary: '已推送至 $pushed 台在线设备');
    }
    return pushed;
  }

  /// Bidirectional LWW + tombstone sync with all online native Liuguang peers:
  /// pulls each peer's snapshot, merges locally, and pushes merged updates back
  /// to any peer that was missing additions, edits, or deletions.
  Future<({int peersSynced, int added, int updated, int deleted, String message})>
      syncTerminalHostsWithPeers({bool silent = false}) async {
    final syncSvc = TerminalHostSyncService.instance;
    await syncSvc.ensureLoaded();
    if (silent && !syncSvc.autoSyncEnabled) {
      return (
        peersSynced: 0,
        added: 0,
        updated: 0,
        deleted: 0,
        message: '已关闭自动同步',
      );
    }
    if (_terminalHostSyncInFlight) {
      return (
        peersSynced: 0,
        added: 0,
        updated: 0,
        deleted: 0,
        message: '正在同步中…',
      );
    }
    final targets = terminalSyncEligiblePeers;
    if (targets.isEmpty) {
      const msg = '暂无其他在线设备，本地已保存，连线后自动同步';
      if (!silent) {
        await syncSvc.markSynced(summary: msg);
      }
      return (
        peersSynced: 0,
        added: 0,
        updated: 0,
        deleted: 0,
        message: msg,
      );
    }

    _terminalHostSyncInFlight = true;
    syncSvc.setSyncing(true);
    try {
      var peersSynced = 0;
      var totalAdded = 0;
      var totalUpdated = 0;
      var totalDeleted = 0;
      var disabledCount = 0;
      var pushedPeers = 0;

      // Pass 1: Pull and merge snapshots from every online peer.
      final peerSnapshots = <({PeerDeviceNode peer, TerminalHostSyncSnapshot snap})>[];
      for (final peer in targets) {
        final resp = await _sendPeerControlRpc(
          peer,
          const {'action': 'get_terminal_hosts'},
          timeout: const Duration(seconds: 6),
        );
        if (resp == null) continue;
        if (resp['disabled'] == true) {
          disabledCount++;
          continue;
        }
        if (resp['ok'] != true) continue;
        final remoteSnap = TerminalHostSyncSnapshot.fromPayload(resp);
        peerSnapshots.add((peer: peer, snap: remoteSnap));
        final mergeRes = await syncSvc.applyRemoteSnapshot(
          resp,
          sourceName: peer.deviceName,
        );
        totalAdded += mergeRes.addedCount;
        totalUpdated += mergeRes.updatedCount;
        totalDeleted += mergeRes.deletedCount;
        peersSynced++;
      }

      // Pass 2: Push the converged snapshot to every peer whose snapshot is behind.
      if (peerSnapshots.isNotEmpty) {
        final converged = await syncSvc.loadLocalSnapshot();
        for (final entry in peerSnapshots) {
          final check = TerminalHostSyncService.mergeSnapshots(
            local: converged,
            remote: entry.snap,
          );
          if (check.remoteNeedsUpdate) {
            final pushResp = await _sendPeerControlRpc(
              entry.peer,
              {
                'action': 'sync_terminal_hosts',
                ...converged.toPayload(),
              },
              timeout: const Duration(seconds: 6),
            );
            if (pushResp != null && pushResp['ok'] == true) {
              pushedPeers++;
            }
          }
        }
      }

      final parts = <String>[];
      if (totalAdded > 0) parts.add('新增 $totalAdded');
      if (totalUpdated > 0) parts.add('更新 $totalUpdated');
      if (totalDeleted > 0) parts.add('删除 $totalDeleted');
      if (pushedPeers > 0) parts.add('推送 $pushedPeers 台设备');

      final String message;
      if (peersSynced == 0) {
        message = disabledCount > 0
            ? '在线设备均已关闭终端配置同步'
            : '未能连接在线设备，请确认对方已更新并处于同一局域网或跨网房间';
      } else if (parts.isEmpty) {
        message = '已与 $peersSynced 台在线设备同步一致';
      } else {
        message = '已同步 $peersSynced 台设备（${parts.join('，')}）';
      }
      await syncSvc.markSynced(summary: message);
      return (
        peersSynced: peersSynced,
        added: totalAdded,
        updated: totalUpdated,
        deleted: totalDeleted,
        message: message,
      );
    } finally {
      _terminalHostSyncInFlight = false;
      syncSvc.setSyncing(false);
    }
  }

  Future<Map<String, dynamic>> _handleIncomingCancelClipboardEntryCommand(
    Map<String, dynamic> payload,
  ) async {
    final entryId = (payload['entryId'] ?? '').toString().trim();
    final tfId = (payload['transferId'] ?? '').toString().trim();
    if (entryId.isNotEmpty) {
      _cancelledClipboardEntryIds.add(entryId);
      final callbacks = _activeClipboardEntryCancels.remove(entryId);
      if (callbacks != null) {
        for (final cb in callbacks) {
          try {
            cb();
          } catch (_) {}
        }
      }
    }
    if (tfId.isNotEmpty) {
      cancelTransfer(tfId);
      _failOrCancelPendingClipboardTransfer(tfId, isCancelled: true);
    }
    if (entryId.isNotEmpty) {
      final extraTfIds = <String>[
        for (final kv in _pendingIncomingClipboardTransfers.entries)
          if (kv.value.entryId == entryId) kv.key,
      ];
      for (final id in extraTfIds) {
        _pendingIncomingClipboardTransfers.remove(id);
        cancelTransfer(id);
      }
      final idx = _clipboardHistory.indexWhere((e) => e.id == entryId);
      if (idx >= 0 && _clipboardHistory[idx].isTransferring) {
        _clipboardHistory[idx] = _clipboardHistory[idx].copyWith(
          transferState: 'cancelled',
          transferPhaseLabel: '',
          transferSpeedBytesPerSec: 0,
          transferError: '对方已取消传输',
        );
        notifyListeners();
        _schedulePersistClipboardHistory();
      }
    }
    return {'ok': true};
  }

  /// Pushes [entry] (text, URL, stream, screenshot image, single file, recursive folder,
  /// or multi-file/folder selection) to [targetPeers] (or all online & allowed peers).
  /// - Small payloads sync instantaneously in one RPC (`sync_clipboard_entry`).
  /// - Large folders (`> 1.5 MB` / `> 40` files / multi-GB ZIP64), large files, large images,
  ///   and multi-MB texts pack in a background [Isolate] and stream with real-time progress!
  Future<int> pushClipboardEntryToPeers(
    PeerClipboardEntry entry, {
    List<PeerDeviceNode>? targetPeers,
    bool respectWhitelist = true,
  }) async {
    final candidates =
        targetPeers ??
        peers
            .where(
              (p) =>
                  p.isOnline &&
                  (!respectWhitelist ||
                      isPeerAllowedForClipboardSync(p.deviceId)),
            )
            .toList();
    if (candidates.isEmpty) return 0;

    // Tier 1: Fast inline RPC delivery
    final inlineWireEntry = await _buildInlineWireClipboardEntryIfSmall(entry);
    if (inlineWireEntry != null) {
      final payload = <String, dynamic>{
        'action': 'sync_clipboard_entry',
        'entry': inlineWireEntry,
        'senderPlatform': currentPlatformName,
      };
      final succeededNames = <String>[];
      await Future.wait(
        candidates.map((peer) async {
          final ok = await sendRemoteControlCommand(peer, payload);
          if (ok) {
            succeededNames.add(peer.deviceName);
          }
        }),
      );
      if (succeededNames.isNotEmpty) {
        final idx = _clipboardHistory.indexWhere((e) => e.id == entry.id);
        if (idx >= 0 && _clipboardHistory[idx].transferState != 'ready') {
          _clipboardHistory[idx] = _clipboardHistory[idx].copyWith(
            transferState: 'ready',
            transferProgress: 1.0,
            transferPhaseLabel: '',
            clearTransferError: true,
          );
        }
        _recordClipboardEntrySyncedPeers(entry.contentHash, succeededNames);
      }
      return succeededNames.length;
    }

    // Tier 2: Non-blocking Background Isolate Packing + Streaming Transport (no size cap!)
    _cancelledClipboardEntryIds.remove(entry.id);
    final cancelCallbacks = <VoidCallback>[];
    _activeClipboardEntryCancels[entry.id] = cancelCallbacks;
    void registerCancel(VoidCallback cb) {
      if (_cancelledClipboardEntryIds.contains(entry.id)) {
        try {
          cb();
        } catch (_) {}
      } else {
        cancelCallbacks.add(cb);
      }
    }
    bool isCancelled() => _cancelledClipboardEntryIds.contains(entry.id);

    PeerClipboardEntry currentEntry = entry;
    void updateSenderState({
      String? transferState,
      double? transferProgress,
      String? transferPhaseLabel,
      int? transferredBytes,
      int? transferTotalBytes,
      double? transferSpeedBytesPerSec,
      int? processedFiles,
      int? totalFilesToProcess,
      List<PeerClipboardFileItem>? fileItems,
      int? byteSize,
      String? text,
      String? transferError,
      bool clearTransferError = false,
      List<String>? syncedToPeerNames,
    }) {
      final idx = _clipboardHistory.indexWhere((e) => e.id == entry.id);
      final base = idx >= 0 ? _clipboardHistory[idx] : currentEntry;
      currentEntry = base.copyWith(
        transferState: transferState,
        transferProgress: transferProgress,
        transferPhaseLabel: transferPhaseLabel,
        transferredBytes: transferredBytes,
        transferTotalBytes: transferTotalBytes,
        transferSpeedBytesPerSec: transferSpeedBytesPerSec,
        processedFiles: processedFiles,
        totalFilesToProcess: totalFilesToProcess,
        fileItems: fileItems,
        byteSize: byteSize,
        text: text,
        transferError: transferError,
        clearTransferError: clearTransferError,
        syncedToPeerNames: syncedToPeerNames,
      );
      if (idx >= 0) {
        _clipboardHistory[idx] = currentEntry;
      }
      notifyListeners();
    }

    String archiveKind;
    List<String> localPaths = const [];
    bool isSingleRegularFile = false;
    if (entry.isFileOrFolder) {
      localPaths = entry.existingLocalPathsSync();
      if (localPaths.isEmpty) {
        _activeClipboardEntryCancels.remove(entry.id);
        return 0;
      }
      isSingleRegularFile =
          localPaths.length == 1 && !Directory(localPaths.first).existsSync();
      archiveKind = isSingleRegularFile ? 'raw' : 'zip';
    } else if (entry.isImage) {
      archiveKind = 'image_raw';
    } else {
      archiveKind = 'text_utf8';
    }

    final peerWireIds = <String, String>{
      for (final peer in candidates)
        peer.deviceId:
            'cliptf_${DateTime.now().millisecondsSinceEpoch}_${Random().nextInt(999999)}',
    };
    final announcedPeers = <PeerDeviceNode>[];

    // Pre-announce immediately to all candidate peers BEFORE packing so Receiver sees incoming card right away!
    final preAnnounceFuture = Future.wait(
      candidates.map((peer) async {
        final wireId = peerWireIds[peer.deviceId]!;
        final prePhase =
            archiveKind == 'zip' ? '对方正在打包文件夹...' : '对方正在准备传输...';
        final announceEntry = currentEntry.copyWith(
          text:
              archiveKind == 'text_utf8'
                  ? (currentEntry.text.length > 512
                      ? '${currentEntry.text.substring(0, 512)}…'
                      : currentEntry.text)
                  : currentEntry.text,
          transferState: 'transferring',
          transferPhaseLabel: prePhase,
          transferProgress: 0.01,
          transferTotalBytes: currentEntry.byteSize,
          totalFilesToProcess: currentEntry.totalFileCount,
          transferId: wireId,
          clearTransferError: true,
        );
        final announceMap = announceEntry.toJson(
          includeInlineImageBase64: false,
          includeLocalFilePaths: false,
        );
        announceMap['pendingArchiveKind'] = archiveKind;
        final ok = await sendRemoteControlCommand(peer, {
          'action': 'sync_clipboard_entry',
          'entry': announceMap,
          'senderPlatform': currentPlatformName,
        });
        if (ok) {
          announcedPeers.add(peer);
        }
      }),
    );

    File? tempStageFile;
    String sourceStreamFilePath = '';
    String wireFileName = 'clipboard_payload.bin';
    bool rootStatsRefreshed = false;
    final succeededNames = <String>[];
    String? lastFailureReason;

    try {
      if (archiveKind == 'raw') {
        sourceStreamFilePath = localPaths.first;
        wireFileName =
            currentEntry.fileItems.isNotEmpty
                ? currentEntry.fileItems.first.name
                : File(localPaths.first).uri.pathSegments.last;
        updateSenderState(
          transferState: 'transferring',
          transferPhaseLabel: '正在准备发送文件...',
          transferProgress: 0.01,
          transferredBytes: 0,
          transferTotalBytes: currentEntry.byteSize,
          totalFilesToProcess: 1,
          clearTransferError: true,
        );
      } else if (archiveKind == 'zip') {
        final baseLabel =
            currentEntry.fileItems.length == 1
                ? currentEntry.fileItems.first.name
                : '剪贴板批量传输_${currentEntry.fileItems.length}项';
        final safeLabel = baseLabel.replaceAll(RegExp(r'[/\\:\x00-\x1f]'), '_');
        tempStageFile = File(
          '${Directory.systemTemp.path}${Platform.pathSeparator}lg_clip_pkg_${DateTime.now().microsecondsSinceEpoch}_$safeLabel.zip',
        );
        updateSenderState(
          transferState: 'scanning',
          transferPhaseLabel: '正在扫描文件夹结构...',
          transferProgress: 0.01,
          transferredBytes: 0,
          transferTotalBytes: currentEntry.byteSize,
          processedFiles: 0,
          totalFilesToProcess: currentEntry.totalFileCount,
          transferSpeedBytesPerSec: 0,
          clearTransferError: true,
        );
        await PeerClipboardZipArchive.packPathsToZipFileInIsolate(
          sourcePaths: localPaths,
          destZipFile: tempStageFile,
          onCancelHandle: registerCancel,
          onProgress: (p) {
            if (isCancelled()) return;
            List<PeerClipboardFileItem>? refreshedItems;
            int? refreshedBytes;
            String? refreshedSummary;
            if (p.rootStats != null && p.rootStats!.isNotEmpty) {
              rootStatsRefreshed = true;
              final updated = <PeerClipboardFileItem>[];
              for (int i = 0; i < currentEntry.fileItems.length; i++) {
                final curItem = currentEntry.fileItems[i];
                final match =
                    i < p.rootStats!.length
                        ? p.rootStats![i]
                        : p.rootStats!
                            .where((r) => r.path == curItem.localPath)
                            .firstOrNull;
                if (match != null) {
                  updated.add(
                    curItem.copyWith(
                      isDirectory: match.isDirectory,
                      byteSize: match.byteSize,
                      fileCount: match.fileCount,
                    ),
                  );
                } else {
                  updated.add(curItem);
                }
              }
              refreshedItems = updated;
              refreshedBytes = updated.fold<int>(0, (s, e) => s + e.byteSize);
              refreshedSummary = PeerClipboardEntry.buildFileItemsSummaryText(
                updated,
              );
            }
            if (p.phase == 'scanning') {
              updateSenderState(
                transferState: 'scanning',
                transferPhaseLabel:
                    p.totalFiles > 0
                        ? '正在扫描目录 (已发现 ${p.totalFiles} 个文件)...'
                        : '正在扫描文件夹结构...',
                transferProgress: 0.02,
                transferTotalBytes:
                    p.totalBytes > 0 ? p.totalBytes : currentEntry.byteSize,
                totalFilesToProcess: p.totalFiles,
                fileItems: refreshedItems,
                byteSize: refreshedBytes,
                text: refreshedSummary,
              );
            } else {
              updateSenderState(
                transferState: 'packing',
                transferPhaseLabel: '正在高速打包文件夹...',
                transferProgress: p.fraction.clamp(0.01, 0.99),
                transferredBytes: p.processedBytes,
                transferTotalBytes: p.totalBytes,
                processedFiles: p.processedFiles,
                totalFilesToProcess: p.totalFiles,
                transferSpeedBytesPerSec: p.speedBytesPerSec,
                fileItems: refreshedItems,
                byteSize: refreshedBytes,
                text: refreshedSummary,
              );
            }
          },
        );
        sourceStreamFilePath = tempStageFile.path;
        wireFileName = '$safeLabel.zip';
      } else if (archiveKind == 'image_raw') {
        final existingDisk = currentEntry.imageFilePath?.trim() ?? '';
        if (existingDisk.isNotEmpty && await File(existingDisk).exists()) {
          sourceStreamFilePath = existingDisk;
        } else {
          final bytes = currentEntry.resolveImageBytesSync();
          if (bytes == null || bytes.isEmpty) {
            throw StateError('待传输图片数据为空');
          }
          tempStageFile = File(
            '${Directory.systemTemp.path}${Platform.pathSeparator}lg_clip_img_${DateTime.now().microsecondsSinceEpoch}.png',
          );
          await tempStageFile.writeAsBytes(bytes, flush: true);
          sourceStreamFilePath = tempStageFile.path;
        }
        wireFileName = 'clipboard_image_${currentEntry.id}.png';
      } else {
        final utf8Bytes = utf8.encode(currentEntry.text);
        tempStageFile = File(
          '${Directory.systemTemp.path}${Platform.pathSeparator}lg_clip_txt_${DateTime.now().microsecondsSinceEpoch}.txt',
        );
        await tempStageFile.writeAsBytes(utf8Bytes, flush: true);
        sourceStreamFilePath = tempStageFile.path;
        wireFileName = 'clipboard_text_${currentEntry.id}.txt';
      }

      await preAnnounceFuture;
      if (isCancelled()) {
        throw StateError('已取消传输');
      }
      if (announcedPeers.isEmpty) {
        updateSenderState(
          transferState: 'failed',
          transferPhaseLabel: '',
          transferSpeedBytesPerSec: 0,
          transferError: '目标设备未响应剪贴板同步请求',
        );
        _schedulePersistClipboardHistory();
        return 0;
      }

      final payloadByteLength = await File(sourceStreamFilePath).length();

      // If full folder scan updated partial file counts / byteSize, push exact manifest metadata to Receiver
      if (rootStatsRefreshed) {
        await Future.wait(
          announcedPeers.map((peer) async {
            final wireId = peerWireIds[peer.deviceId]!;
            final refreshMap = currentEntry
                .copyWith(
                  transferState: 'transferring',
                  transferPhaseLabel: '正在接收文件夹数据...',
                  transferProgress: 0.02,
                  transferTotalBytes: payloadByteLength,
                  totalFilesToProcess: currentEntry.totalFileCount,
                  transferId: wireId,
                )
                .toJson(
                  includeInlineImageBase64: false,
                  includeLocalFilePaths: false,
                );
            refreshMap['pendingArchiveKind'] = archiveKind;
            await sendRemoteControlCommand(peer, {
              'action': 'sync_clipboard_entry',
              'entry': refreshMap,
              'senderPlatform': currentPlatformName,
            });
          }),
        );
      }

      final perPeerSent = <String, int>{
        for (final p in announcedPeers) p.deviceId: 0,
      };
      final perPeerSpeed = <String, double>{
        for (final p in announcedPeers) p.deviceId: 0.0,
      };
      final aggregateTotalBytes =
          max(1, payloadByteLength * announcedPeers.length);
      final targetLabel =
          announcedPeers.length == 1
              ? '正在发送至 ${announcedPeers.first.deviceName}...'
              : '正在发送至 ${announcedPeers.length} 台设备...';

      updateSenderState(
        transferState: 'transferring',
        transferPhaseLabel: targetLabel,
        transferProgress: 0.01,
        transferredBytes: 0,
        transferTotalBytes: aggregateTotalBytes,
        processedFiles: currentEntry.totalFileCount,
        totalFilesToProcess: currentEntry.totalFileCount,
        transferSpeedBytesPerSec: 0,
      );

      await Future.wait(
        announcedPeers.map((peer) async {
          final wireId = peerWireIds[peer.deviceId]!;
          registerCancel(() => cancelTransfer(wireId));
          final tfTask = await sendFileToPeer(
            peer: peer,
            fileName: wireFileName,
            localFilePath: sourceStreamFilePath,
            customTransferId: wireId,
            onProgress: (sentBytes, totalBytes, speedBps) {
              if (isCancelled()) return;
              perPeerSent[peer.deviceId] = sentBytes;
              perPeerSpeed[peer.deviceId] = speedBps;
              final sumSent = perPeerSent.values.fold<int>(0, (a, b) => a + b);
              final sumSpeed = perPeerSpeed.values.fold<double>(
                0.0,
                (a, b) => a + b,
              );
              updateSenderState(
                transferState: 'transferring',
                transferPhaseLabel: targetLabel,
                transferProgress:
                    (sumSent / aggregateTotalBytes).clamp(0.01, 0.99),
                transferredBytes: sumSent,
                transferTotalBytes: aggregateTotalBytes,
                transferSpeedBytesPerSec: sumSpeed,
              );
            },
          );
          if (tfTask.status == 'completed') {
            succeededNames.add(peer.deviceName);
          } else {
            lastFailureReason = tfTask.error ?? '文件流传输中断';
            unawaited(
              sendRemoteControlCommand(peer, {
                'action': 'cancel_clipboard_entry',
                'entryId': entry.id,
                'transferId': wireId,
              }),
            );
          }
        }),
      );

      if (isCancelled()) {
        throw StateError('已取消传输');
      }

      if (succeededNames.isNotEmpty) {
        final mergedPeers = <String>{
          ...currentEntry.syncedToPeerNames,
          ...succeededNames,
        }.toList();
        updateSenderState(
          transferState: 'ready',
          transferProgress: 1.0,
          transferPhaseLabel: '',
          transferredBytes: aggregateTotalBytes,
          transferTotalBytes: aggregateTotalBytes,
          transferSpeedBytesPerSec: 0,
          clearTransferError: true,
          syncedToPeerNames: mergedPeers,
        );
      } else {
        updateSenderState(
          transferState: 'failed',
          transferPhaseLabel: '',
          transferSpeedBytesPerSec: 0,
          transferError: lastFailureReason ?? '推送至目标设备失败',
        );
      }
      _schedulePersistClipboardHistory();
      return succeededNames.length;
    } catch (e) {
      final cancelled = isCancelled();
      updateSenderState(
        transferState: cancelled ? 'cancelled' : 'failed',
        transferPhaseLabel: '',
        transferSpeedBytesPerSec: 0,
        transferError:
            cancelled ? '已取消传输' : e.toString().replaceFirst('Exception: ', ''),
      );
      for (final peer in announcedPeers) {
        final wireId = peerWireIds[peer.deviceId];
        unawaited(
          sendRemoteControlCommand(peer, {
            'action': 'cancel_clipboard_entry',
            'entryId': entry.id,
            if (wireId != null) 'transferId': wireId,
          }),
        );
      }
      _schedulePersistClipboardHistory();
      return succeededNames.length;
    } finally {
      _activeClipboardEntryCancels.remove(entry.id);
      if (tempStageFile != null) {
        try {
          if (await tempStageFile.exists()) {
            await tempStageFile.delete();
          }
        } catch (_) {}
      }
    }
  }

  /// Pulls the latest clipboard item (text, URL, image, file, or folder) from [peer],
  /// stores/extracts it locally, and writes it onto this device's OS clipboard.
  Future<PeerClipboardEntry?> pullClipboardFromPeer(PeerDeviceNode peer) async {
    Map<String, dynamic>? respMap;
    final reqPayload = <String, dynamic>{
      'action': 'get_clipboard_entry',
      'senderId': _deviceId,
      'senderName': _deviceName,
    };

    if (peer.isLanReachable) {
      try {
        final uri = Uri.parse('${peer.baseUrl}/api/peer/control');
        final req = await _httpClient
            .postUrl(uri)
            .timeout(const Duration(seconds: 4));
        req.headers.contentType = ContentType.json;
        final bodyBytes = utf8.encode(jsonEncode(reqPayload));
        req.contentLength = bodyBytes.length;
        req.add(bodyBytes);
        final resp = await req.close().timeout(const Duration(seconds: 6));
        if (resp.statusCode == HttpStatus.ok) {
          final raw = await utf8.decoder.bind(resp).join();
          final decoded = jsonDecode(raw);
          if (decoded is Map) {
            respMap = Map<String, dynamic>.from(decoded);
          }
        } else {
          await resp.drain<void>();
        }
      } catch (_) {}
    }

    if (respMap == null && _isWanConnected) {
      respMap = await _sendWanRpcRequest(peer.deviceId, {
        'rpc': 'control',
        'payload': reqPayload,
      }, timeout: const Duration(seconds: 8));
    }

    if (respMap != null && respMap['entry'] is Map) {
      final entryMap = Map<String, dynamic>.from(respMap['entry'] as Map);
      return _ingestRemoteClipboardEntryMap(
        entryMap,
        fallbackSenderId: peer.deviceId,
        fallbackSenderName: peer.deviceName,
        fallbackPlatform: peer.platform,
        writeToLocalOsClipboard: true,
        markAsUnreadToast: false,
      );
    }

    // Fallback for older peers that only support `get_clipboard` plain text
    final legacyText = await fetchRemoteClipboardText(peer);
    if (legacyText != null && legacyText.isNotEmpty) {
      final hash = PeerClipboardEntry.computeTextHash(legacyText);
      _suppressClipboardEcho(hash);
      await _writeRawToLocalSystemClipboard(text: legacyText);
      final now = DateTime.now();
      return _upsertClipboardHistoryEntry(
        PeerClipboardEntry(
          id: 'clip_pull_${now.millisecondsSinceEpoch}',
          contentHash: hash,
          kind: PeerClipboardEntry.classifyTextKind(legacyText),
          text: legacyText,
          byteSize: utf8.encode(legacyText).length,
          sourceDeviceId: peer.deviceId,
          sourceDeviceName: peer.deviceName,
          sourcePlatform: peer.platform,
          isFromRemote: true,
          createdAt: now,
          updatedAt: now,
        ),
      );
    }
    return null;
  }

  Future<Map<String, dynamic>> _handleIncomingClipboardSyncCommand(
    Map<String, dynamic> payload,
  ) async {
    final senderId = (payload['senderId'] ?? '').toString().trim();
    if (senderId.isNotEmpty && _clipboardBlockedPeerIds.contains(senderId)) {
      return {'ok': false, 'error': '已被接收端排除在剪贴板同步名单之外'};
    }
    final senderName = (payload['senderName'] ?? '远端设备').toString();
    final senderPlatform = (payload['senderPlatform'] ?? '').toString();
    final rawEntry = payload['entry'];
    if (rawEntry is! Map) {
      return {'ok': false, 'error': '剪贴板数据格式无效'};
    }
    final saved = await _ingestRemoteClipboardEntryMap(
      Map<String, dynamic>.from(rawEntry),
      fallbackSenderId: senderId,
      fallbackSenderName: senderName,
      fallbackPlatform: senderPlatform,
      writeToLocalOsClipboard: _clipboardAutoSyncEnabled,
      markAsUnreadToast: true,
    );
    return {'ok': saved != null};
  }

  Future<Map<String, dynamic>> _handleIncomingGetClipboardEntryCommand(
    Map<String, dynamic> payload,
  ) async {
    final senderId = (payload['senderId'] ?? '').toString().trim();
    if (senderId.isNotEmpty && _clipboardBlockedPeerIds.contains(senderId)) {
      return {'ok': false, 'error': '该设备未授权读取本机剪贴板'};
    }
    await pollLocalClipboardOnce(forceRead: true, allowBroadcast: false);
    if (_clipboardHistory.isNotEmpty) {
      final top = _clipboardHistory.first;
      final inlineMap = await _buildInlineWireClipboardEntryIfSmall(top);
      if (inlineMap != null) {
        return {'ok': true, 'entry': inlineMap};
      }
      // Large file/folder/image/text (> inline threshold): trigger async background Isolate pack & streaming push to requester!
      if (senderId.isNotEmpty) {
        final requesterNode = _peers[senderId];
        if (requesterNode != null) {
          unawaited(
            pushClipboardEntryToPeers(
              top,
              targetPeers: [requesterNode],
              respectWhitelist: false,
            ),
          );
          final previewMap = top
              .copyWith(
                text:
                    (!top.isFileOrFolder && !top.isImage && top.text.length > 512)
                        ? '${top.text.substring(0, 512)}…'
                        : top.text,
                transferState: 'transferring',
                transferPhaseLabel:
                    top.hasDirectory ? '对方正在打包文件夹...' : '对方正在准备传输...',
                transferProgress: 0.01,
              )
              .toJson(
                includeInlineImageBase64: false,
                includeLocalFilePaths: false,
              );
          previewMap.remove('imageFilePath');
          return {'ok': true, 'entry': previewMap};
        }
      }
      final fallbackMap = top.toJson(
        includeInlineImageBase64: false,
        includeLocalFilePaths: false,
      );
      fallbackMap.remove('imageFilePath');
      return {'ok': true, 'entry': fallbackMap};
    }
    final txt = await _readLocalSystemClipboardTextOnly();
    if (txt.isNotEmpty) {
      final now = DateTime.now();
      final entry = PeerClipboardEntry(
        id: 'clip_cur_${now.millisecondsSinceEpoch}',
        contentHash: PeerClipboardEntry.computeTextHash(txt),
        kind: PeerClipboardEntry.classifyTextKind(txt),
        text: txt,
        byteSize: utf8.encode(txt).length,
        sourceDeviceId: _deviceId,
        sourceDeviceName: _deviceName,
        sourcePlatform: currentPlatformName,
        createdAt: now,
        updatedAt: now,
      );
      return {'ok': true, 'entry': entry.toJson(includeLocalFilePaths: false)};
    }
    return {'ok': true, 'clipboard': ''};
  }

  List<PeerClipboardFileItem> _attachLocalPathsToFileItems(
    List<PeerClipboardFileItem> manifestItems,
    List<String> localPaths,
  ) {
    if (localPaths.isEmpty) return manifestItems;
    if (manifestItems.isEmpty) {
      return [
        for (final p in localPaths)
          BuilderHelper.buildClipboardFileItemFromLocalPath(p),
      ];
    }
    final updated = <PeerClipboardFileItem>[];
    for (int i = 0; i < manifestItems.length; i++) {
      final item = manifestItems[i];
      String? matchedPath;
      if (i < localPaths.length) {
        matchedPath = localPaths[i];
      } else {
        matchedPath =
            localPaths.where((p) => p.endsWith(item.name)).firstOrNull;
      }
      if (matchedPath != null) {
        final st = NativeUtilsChannelHub.computeLocalPathStatsFastSync(
          matchedPath,
          maxEntries: 300,
          maxElapsedMs: 15,
        );
        updated.add(
          item.copyWith(
            localPath: matchedPath,
            isDirectory: st.exists ? st.isDirectory : item.isDirectory,
            byteSize:
                (!st.partial && st.exists && st.size > 0)
                    ? st.size
                    : (item.byteSize > 0 ? item.byteSize : st.size),
            fileCount:
                (!st.partial && st.exists && st.fileCount > 0)
                    ? st.fileCount
                    : (item.fileCount > 0 ? item.fileCount : st.fileCount),
          ),
        );
      } else {
        updated.add(item);
      }
    }
    return updated;
  }

  void _updatePendingClipboardTransferProgress(
    String transferId,
    double progress, {
    int transferredBytes = 0,
    int totalBytes = 0,
    double speedBytesPerSec = 0.0,
  }) {
    final tracked = _pendingIncomingClipboardTransfers[transferId];
    if (tracked == null) return;
    final idx = _clipboardHistory.indexWhere((e) => e.id == tracked.entryId);
    if (idx < 0) return;
    final cur = _clipboardHistory[idx];
    final phase =
        tracked.senderName.isNotEmpty
            ? '正在接收来自 ${tracked.senderName}...'
            : '正在接收剪贴板数据...';
    _clipboardHistory[idx] = cur.copyWith(
      transferState: 'transferring',
      transferPhaseLabel: phase,
      transferProgress: progress.clamp(0.01, 0.99),
      transferredBytes:
          transferredBytes > 0 ? transferredBytes : cur.transferredBytes,
      transferTotalBytes:
          totalBytes > 0
              ? totalBytes
              : (cur.transferTotalBytes > 0
                  ? cur.transferTotalBytes
                  : cur.byteSize),
      transferSpeedBytesPerSec: speedBytesPerSec,
    );
  }

  void _failOrCancelPendingClipboardTransfer(
    String transferId, {
    required bool isCancelled,
    String? error,
  }) {
    final tracked = _pendingIncomingClipboardTransfers.remove(transferId);
    if (tracked == null) return;
    _activeClipboardEntryCancels.remove(tracked.entryId);
    final idx = _clipboardHistory.indexWhere((e) => e.id == tracked.entryId);
    if (idx < 0) return;
    _clipboardHistory[idx] = _clipboardHistory[idx].copyWith(
      transferState: isCancelled ? 'cancelled' : 'failed',
      transferPhaseLabel: '',
      transferSpeedBytesPerSec: 0,
      transferError:
          isCancelled ? '已取消传输' : (error ?? '剪贴板数据传输中断'),
    );
    notifyListeners();
    _schedulePersistClipboardHistory();
  }

  Future<void> _postProcessCompletedIncomingTransfer({
    required String transferId,
    required PeerFileTransferTask task,
    required File targetFile,
  }) async {
    // 1. Check if this incoming transfer belongs to a streaming Large Clipboard entry (ZIP64 folder, file, large image, or huge text)
    final trackedClip = _pendingIncomingClipboardTransfers.remove(transferId);
    if (trackedClip != null) {
      final entryId = trackedClip.entryId;
      _cancelledClipboardEntryIds.remove(entryId);
      final recvDir = await getClipboardReceivedFilesDirectory();
      List<String> finalLocalPaths = const [];
      try {
        if (trackedClip.archiveKind == 'zip') {
          final startIdx = _clipboardHistory.indexWhere((e) => e.id == entryId);
          if (startIdx >= 0) {
            _clipboardHistory[startIdx] = _clipboardHistory[startIdx].copyWith(
              transferState: 'extracting',
              transferPhaseLabel: '正在高速解压文件夹...',
              transferProgress: 0.01,
              transferredBytes: 0,
              transferSpeedBytesPerSec: 0,
            );
            notifyListeners();
          }

          final cancelList = <VoidCallback>[];
          _activeClipboardEntryCancels[entryId] = cancelList;
          try {
            finalLocalPaths =
                await PeerClipboardZipArchive.extractZipFileToDirectoryInIsolate(
                  zipFile: targetFile,
                  destDir: recvDir,
                  onCancelHandle: (cancelNow) {
                    if (_cancelledClipboardEntryIds.contains(entryId)) {
                      cancelNow();
                    } else {
                      cancelList.add(cancelNow);
                    }
                  },
                  onProgress: (p) {
                    if (_cancelledClipboardEntryIds.contains(entryId)) return;
                    final idx = _clipboardHistory.indexWhere(
                      (e) => e.id == entryId,
                    );
                    if (idx >= 0) {
                      _clipboardHistory[idx] = _clipboardHistory[idx].copyWith(
                        transferState: 'extracting',
                        transferPhaseLabel: '正在高速解压文件夹...',
                        transferProgress: p.fraction.clamp(0.01, 0.99),
                        transferredBytes: p.processedBytes,
                        transferTotalBytes: p.totalBytes,
                        processedFiles: p.processedFiles,
                        totalFilesToProcess: p.totalFiles,
                        transferSpeedBytesPerSec: p.speedBytesPerSec,
                      );
                      notifyListeners();
                    }
                  },
                );
          } finally {
            _activeClipboardEntryCancels.remove(entryId);
          }

          try {
            if (await targetFile.exists()) {
              await targetFile.delete();
            }
          } catch (_) {}
          if (finalLocalPaths.isNotEmpty) {
            task.savedPath = finalLocalPaths.first;
          }
        } else if (trackedClip.archiveKind == 'image_raw') {
          final imgBytes = await targetFile.readAsBytes();
          try {
            if (await targetFile.exists()) {
              await targetFile.delete();
            }
          } catch (_) {}
          final cachedPath = await _saveClipboardImageToCache(
            entryId,
            imgBytes,
          );
          String? fallbackDiskPath = cachedPath;
          if (fallbackDiskPath == null) {
            final destImg = await _resolveUniqueSaveFile(
              recvDir,
              'clipboard_image_$entryId.png',
            );
            await destImg.writeAsBytes(imgBytes, flush: true);
            fallbackDiskPath = destImg.path;
          }
          task.savedPath = fallbackDiskPath;
          final dims = PeerClipboardEntry.tryParseImageHeaderDimensions(
            imgBytes,
          );
          final idx = _clipboardHistory.indexWhere((e) => e.id == entryId);
          if (idx >= 0) {
            final cur = _clipboardHistory[idx];
            final keepMem = imgBytes.length <= 4 * 1024 * 1024;
            final readyImg = cur.copyWith(
              imageBytes: keepMem ? imgBytes : null,
              imageFilePath: fallbackDiskPath,
              imageWidth: dims?.width ?? cur.imageWidth,
              imageHeight: dims?.height ?? cur.imageHeight,
              byteSize: imgBytes.length,
              transferState: 'ready',
              transferProgress: 1.0,
              transferPhaseLabel: '',
              transferSpeedBytesPerSec: 0,
              clearTransferError: true,
              updatedAt: DateTime.now(),
            );
            _clipboardHistory[idx] = readyImg;
            if (trackedClip.writeToOsClipboard) {
              _suppressClipboardEcho(readyImg.contentHash);
              await _writeRawToLocalSystemClipboard(imageBytes: imgBytes);
            }
            notifyListeners();
            await _scheduleOrFlushPersistClipboardHistory();
          }
          return;
        } else if (trackedClip.archiveKind == 'text_utf8') {
          final fullText = await targetFile.readAsString();
          final byteLen = await targetFile.length().catchError((_) => fullText.length);
          try {
            if (await targetFile.exists()) {
              await targetFile.delete();
            }
          } catch (_) {}
          final idx = _clipboardHistory.indexWhere((e) => e.id == entryId);
          if (idx >= 0) {
            final cur = _clipboardHistory[idx];
            final readyTxt = cur.copyWith(
              text: fullText,
              byteSize: byteLen,
              transferState: 'ready',
              transferProgress: 1.0,
              transferPhaseLabel: '',
              transferSpeedBytesPerSec: 0,
              clearTransferError: true,
              updatedAt: DateTime.now(),
            );
            _clipboardHistory[idx] = readyTxt;
            if (trackedClip.writeToOsClipboard) {
              _suppressClipboardEcho(readyTxt.contentHash);
              await _writeRawToLocalSystemClipboard(text: fullText);
            }
            notifyListeners();
            await _scheduleOrFlushPersistClipboardHistory();
          }
          return;
        } else {
          final destFile = await _resolveUniqueSaveFile(
            recvDir,
            targetFile.uri.pathSegments.last,
          );
          if (targetFile.path != destFile.path) {
            try {
              await targetFile.rename(destFile.path);
            } catch (_) {
              await targetFile.copy(destFile.path);
              try {
                await targetFile.delete();
              } catch (_) {}
            }
          }
          task.savedPath = destFile.path;
          finalLocalPaths = [destFile.path];
        }

        final idx = _clipboardHistory.indexWhere((e) => e.id == entryId);
        if (idx >= 0) {
          final cur = _clipboardHistory[idx];
          final nextItems = _attachLocalPathsToFileItems(
            cur.fileItems,
            finalLocalPaths,
          );
          final readyEntry = cur.copyWith(
            fileItems: nextItems,
            transferState: 'ready',
            transferProgress: 1.0,
            transferPhaseLabel: '',
            transferSpeedBytesPerSec: 0,
            clearTransferError: true,
            updatedAt: DateTime.now(),
          );
          _clipboardHistory[idx] = readyEntry;
          if (trackedClip.writeToOsClipboard && finalLocalPaths.isNotEmpty) {
            final sig = PeerClipboardEntry.computeFileItemsSignature(nextItems);
            _suppressClipboardEcho(
              readyEntry.contentHash,
              extraSignature: sig,
            );
            await _writeRawToLocalSystemClipboard(filePaths: finalLocalPaths);
          }
          notifyListeners();
          await _scheduleOrFlushPersistClipboardHistory();
        }
      } catch (e) {
        final cancelled = _cancelledClipboardEntryIds.contains(entryId);
        final idx = _clipboardHistory.indexWhere((e) => e.id == entryId);
        if (idx >= 0) {
          _clipboardHistory[idx] = _clipboardHistory[idx].copyWith(
            transferState: cancelled ? 'cancelled' : 'failed',
            transferPhaseLabel: '',
            transferSpeedBytesPerSec: 0,
            transferError: cancelled ? '已取消解压传输' : '解压剪贴板文件失败：$e',
          );
          notifyListeners();
          await _scheduleOrFlushPersistClipboardHistory();
        }
      }
      return;
    }

    // 2. Check if this incoming transfer is a dropped directory `.lgfolder.zip` sent via File Transfer
    final lowerPath = targetFile.path.toLowerCase();
    if (lowerPath.endsWith('.lgfolder.zip')) {
      try {
        final saveDir = targetFile.parent;
        final extracted =
            await PeerClipboardZipArchive.extractZipFileToDirectoryInIsolate(
              zipFile: targetFile,
              destDir: saveDir,
            );
        if (extracted.isNotEmpty) {
          task.savedPath = extracted.first;
          try {
            if (await targetFile.exists()) {
              await targetFile.delete();
            }
          } catch (_) {}
        }
      } catch (_) {}
    }
  }

  Future<PeerClipboardEntry?> _ingestRemoteClipboardEntryMap(
    Map<String, dynamic> rawMap, {
    required String fallbackSenderId,
    required String fallbackSenderName,
    required String fallbackPlatform,
    required bool writeToLocalOsClipboard,
    required bool markAsUnreadToast,
  }) async {
    final parsed = PeerClipboardEntry.fromJson(rawMap);
    final pendingArchiveKind =
        (rawMap['pendingArchiveKind'] ?? 'raw').toString();
    final effectiveSenderName =
        fallbackSenderName.isNotEmpty
            ? fallbackSenderName
            : parsed.sourceDeviceName;

    // Handle File / Folder / Multi-File Bundle clipboard entries
    if (parsed.isFileOrFolder) {
      final inlineB64 = (rawMap['inlineFileBase64'] ?? '').toString().trim();
      final inlineArchiveKind =
          (rawMap['inlineArchiveKind'] ?? 'raw').toString();
      final now = DateTime.now();

      List<PeerClipboardFileItem> resolvedItems = parsed.fileItems;
      List<String> extractedPaths = const [];
      String nextTransferState = parsed.transferState;
      double nextProgress = parsed.transferProgress;

      if (inlineB64.isNotEmpty) {
        final bytes = base64Decode(inlineB64);
        final recvDir = await getClipboardReceivedFilesDirectory();
        if (inlineArchiveKind == 'zip') {
          extractedPaths =
              await PeerClipboardZipArchive.extractZipBytesToDirectory(
                zipBytes: bytes,
                destDir: recvDir,
              );
        } else {
          final fallbackName =
              (rawMap['inlineFileName'] ?? '').toString().trim().isNotEmpty
                  ? rawMap['inlineFileName'].toString().trim()
                  : (parsed.fileItems.isNotEmpty
                      ? parsed.fileItems.first.name
                      : 'clipboard_file.bin');
          final savedFile = await _resolveUniqueSaveFile(recvDir, fallbackName);
          await savedFile.writeAsBytes(bytes, flush: true);
          extractedPaths = [savedFile.path];
        }
        resolvedItems = _attachLocalPathsToFileItems(
          parsed.fileItems,
          extractedPaths,
        );
        nextTransferState = 'ready';
        nextProgress = 1.0;
      } else if (parsed.isTransferring &&
          parsed.transferId != null &&
          parsed.transferId!.isNotEmpty) {
        _pendingIncomingClipboardTransfers[parsed.transferId!] = (
          entryId: parsed.id,
          archiveKind: pendingArchiveKind,
          writeToOsClipboard: writeToLocalOsClipboard,
          senderName: effectiveSenderName,
        );
      }

      final remoteFileEntry = parsed.copyWith(
        fileItems: resolvedItems,
        transferState: nextTransferState,
        transferProgress: nextProgress,
        transferPhaseLabel:
            nextTransferState == 'ready' ? '' : parsed.transferPhaseLabel,
        sourceDeviceId:
            fallbackSenderId.isNotEmpty
                ? fallbackSenderId
                : parsed.sourceDeviceId,
        sourceDeviceName: effectiveSenderName,
        sourcePlatform:
            fallbackPlatform.isNotEmpty
                ? fallbackPlatform
                : parsed.sourcePlatform,
        isFromRemote: true,
        isPinned: false,
        updatedAt: now,
      );

      if (writeToLocalOsClipboard && extractedPaths.isNotEmpty) {
        final sig = PeerClipboardEntry.computeFileItemsSignature(resolvedItems);
        _suppressClipboardEcho(
          remoteFileEntry.contentHash,
          extraSignature: sig,
        );
        await _writeRawToLocalSystemClipboard(filePaths: extractedPaths);
      }

      return _upsertClipboardHistoryEntry(
        remoteFileEntry,
        isUnreadRemote: markAsUnreadToast && !_isPeerScreenActive,
      );
    }

    // Handle streaming Tier-2 pre-announce for large Images (> 2.5 MB) or huge Texts (> 512 KB)
    if (parsed.isTransferring &&
        parsed.transferId != null &&
        parsed.transferId!.isNotEmpty) {
      _pendingIncomingClipboardTransfers[parsed.transferId!] = (
        entryId: parsed.id,
        archiveKind: pendingArchiveKind,
        writeToOsClipboard: writeToLocalOsClipboard,
        senderName: effectiveSenderName,
      );
      final streamingRemoteEntry = parsed.copyWith(
        sourceDeviceId:
            fallbackSenderId.isNotEmpty
                ? fallbackSenderId
                : parsed.sourceDeviceId,
        sourceDeviceName: effectiveSenderName,
        sourcePlatform:
            fallbackPlatform.isNotEmpty
                ? fallbackPlatform
                : parsed.sourcePlatform,
        isFromRemote: true,
        isPinned: false,
        updatedAt: DateTime.now(),
      );
      return _upsertClipboardHistoryEntry(
        streamingRemoteEntry,
        isUnreadRemote: markAsUnreadToast && !_isPeerScreenActive,
      );
    }

    if (!parsed.isImage && parsed.text.isEmpty) return null;
    if (parsed.isImage &&
        (parsed.imageBytes == null || parsed.imageBytes!.isEmpty)) {
      return null;
    }

    String? cachedPath;
    int w = parsed.imageWidth;
    int h = parsed.imageHeight;
    if (parsed.isImage && parsed.imageBytes != null) {
      if (w <= 0 || h <= 0) {
        final dims = PeerClipboardEntry.tryParseImageHeaderDimensions(
          parsed.imageBytes!,
        );
        if (dims != null) {
          w = dims.width;
          h = dims.height;
        }
      }
      cachedPath = await _saveClipboardImageToCache(
        parsed.id,
        parsed.imageBytes!,
      );
    }

    final now = DateTime.now();
    final remoteEntry = parsed.copyWith(
      imageFilePath: cachedPath,
      imageWidth: w,
      imageHeight: h,
      sourceDeviceId:
          fallbackSenderId.isNotEmpty
              ? fallbackSenderId
              : parsed.sourceDeviceId,
      sourceDeviceName: effectiveSenderName,
      sourcePlatform:
          fallbackPlatform.isNotEmpty
              ? fallbackPlatform
              : parsed.sourcePlatform,
      isFromRemote: true,
      isPinned: false,
      updatedAt: now,
    );

    if (writeToLocalOsClipboard) {
      _suppressClipboardEcho(remoteEntry.contentHash);
      if (remoteEntry.isImage && remoteEntry.imageBytes != null) {
        await _writeRawToLocalSystemClipboard(
          imageBytes: remoteEntry.imageBytes,
        );
      } else if (remoteEntry.text.isNotEmpty) {
        await _writeRawToLocalSystemClipboard(text: remoteEntry.text);
      }
    }

    return _upsertClipboardHistoryEntry(
      remoteEntry,
      isUnreadRemote: markAsUnreadToast && !_isPeerScreenActive,
    );
  }

  @visibleForTesting
  Future<Map<String, dynamic>> simulateIncomingControlCommandForTesting(
    Map<String, dynamic> payload,
  ) => _executeIncomingControlCommand(payload);

  @visibleForTesting
  Future<void> handleIncomingFileUploadRequestForTesting(HttpRequest req) =>
      _handleIncomingFileUploadRequest(req);

  @visibleForTesting
  void debugResetClipboardForTest() {
    stopClipboardMonitorTimer();
    _persistClipboardDebounceTimer?.cancel();
    _persistClipboardDebounceTimer = null;
    for (final list in _activeClipboardEntryCancels.values) {
      for (final cb in list) {
        try {
          cb();
        } catch (_) {}
      }
    }
    _activeClipboardEntryCancels.clear();
    _cancelledClipboardEntryIds.clear();
    _clipboardAutoSyncEnabled = true;
    _clipboardAutoSyncMaxFileMb = 0;
    _clipboardHistoryLimit = 200;
    _clipboardBlockedPeerIds.clear();
    _clipboardHistory.clear();
    _suppressedClipboardHashesUntilMs.clear();
    _pendingIncomingClipboardTransfers.clear();
    _lastClipboardToken = null;
    _lastObservedLocalClipboardHash = '';
    _unreadRemoteClipboardCount = 0;
    _latestRemoteClipboardToast = null;
    _activeClipboardDropViewCount = 0;
    _isClipboardDragHovering = false;
    customClipboardReaderForTesting = null;
    customClipboardWriterForTesting = null;
    customClipboardFilesReaderForTesting = null;
    customClipboardFilesWriterForTesting = null;
    notifyListeners();
  }
}

class BuilderHelper {
  BuilderHelper._();

  static PeerClipboardFileItem buildClipboardFileItemFromLocalPath(String path) {
    final st = NativeUtilsChannelHub.computeLocalPathStatsFastSync(
      path,
      maxEntries: 300,
      maxElapsedMs: 15,
    );
    final name =
        path.split(RegExp(r'[/\\]')).where((s) => s.isNotEmpty).lastOrNull ??
        (st.isDirectory ? '文件夹' : '文件');
    return PeerClipboardFileItem(
      name: name,
      isDirectory: st.isDirectory,
      byteSize: st.size,
      fileCount: st.exists ? st.fileCount : 1,
      localPath: path,
    );
  }
}
