import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../models/models.dart';
import '../../services/api_client.dart';
import '../../services/desktop_config_backup_service.dart';
import '../../services/local_115_direct_service.dart';
import '../../services/open_music_sources_service.dart';
import '../../services/proxy_routing_service.dart';
import '../../services/remote_storage_service.dart';
import '../../services/smb_client_service.dart';
import '../../services/tv_platform_service.dart';
import '../../state/app_state.dart';
import '../theme.dart';
import 'video_115_accelerate_button.dart';
import 'video_download_speed_badge.dart';
import 'tv_ink_well.dart';

class CloudLrcLine {
  final Duration timestamp;
  final String text;

  const CloudLrcLine({required this.timestamp, required this.text});
}

class SavedMusicFolderItem {
  final String mountId;
  final String mountName;
  final StorageSourceKind sourceKind;
  final String path;
  final String title;
  final bool isArchive;
  final int size;
  final String pickcode115;

  const SavedMusicFolderItem({
    required this.mountId,
    required this.mountName,
    required this.sourceKind,
    required this.path,
    required this.title,
    this.isArchive = false,
    this.size = 0,
    this.pickcode115 = '',
  });

  String get uniqueKey => '$mountId::$path';

  Map<String, dynamic> toJson() => {
    'mount_id': mountId,
    'mount_name': mountName,
    'source_kind': sourceKind.id,
    'path': path,
    'title': title,
    'is_archive': isArchive,
    'size': size,
    'pickcode_115': pickcode115,
  };

  factory SavedMusicFolderItem.fromJson(Map<String, dynamic> json) {
    return SavedMusicFolderItem(
      mountId: (json['mount_id'] ?? 'builtin_server').toString(),
      mountName: (json['mount_name'] ?? '远程存储').toString(),
      sourceKind: StorageSourceKind.fromId(json['source_kind']?.toString()),
      path: (json['path'] ?? '/').toString(),
      title: (json['title'] ?? '音乐目录').toString(),
      isArchive: json['is_archive'] == true,
      size: int.tryParse((json['size'] ?? 0).toString()) ?? 0,
      pickcode115: (json['pickcode_115'] ?? '').toString(),
    );
  }
}

class SavedMusicPlaylist {
  final String id;
  final String name;
  final List<FileEntry> tracks;
  final List<SavedMusicFolderItem> sources;
  final int currentIndex;
  final int updatedEpochMs;

  const SavedMusicPlaylist({
    required this.id,
    required this.name,
    required this.tracks,
    this.sources = const [],
    this.currentIndex = 0,
    this.updatedEpochMs = 0,
  });

  SavedMusicPlaylist copyWith({
    String? name,
    List<FileEntry>? tracks,
    List<SavedMusicFolderItem>? sources,
    int? currentIndex,
    int? updatedEpochMs,
  }) {
    return SavedMusicPlaylist(
      id: id,
      name: name ?? this.name,
      tracks: tracks ?? this.tracks,
      sources: sources ?? this.sources,
      currentIndex: currentIndex ?? this.currentIndex,
      updatedEpochMs: updatedEpochMs ?? this.updatedEpochMs,
    );
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'tracks': tracks.map((e) => e.toJson()).toList(),
    'sources': sources.map((s) => s.toJson()).toList(),
    'current_index': currentIndex,
    'updated_epoch_ms': updatedEpochMs,
  };

  factory SavedMusicPlaylist.fromJson(Map<String, dynamic> json) {
    final rawTracks = json['tracks'];
    final tracks = <FileEntry>[];
    if (rawTracks is List) {
      for (final item in rawTracks) {
        if (item is Map<String, dynamic>) {
          tracks.add(FileEntry.fromJson(item));
        }
      }
    }
    final rawSources = json['sources'];
    final sources = <SavedMusicFolderItem>[];
    if (rawSources is List) {
      for (final item in rawSources) {
        if (item is Map<String, dynamic>) {
          sources.add(SavedMusicFolderItem.fromJson(item));
        }
      }
    }
    return SavedMusicPlaylist(
      id: (json['id'] ?? 'default_playlist').toString(),
      name: (json['name'] ?? '默认播放列表').toString(),
      tracks: tracks,
      sources: sources,
      currentIndex: int.tryParse((json['current_index'] ?? 0).toString()) ?? 0,
      updatedEpochMs:
          int.tryParse((json['updated_epoch_ms'] ?? 0).toString()) ?? 0,
    );
  }
}

class AiMusicCategoryDraft {
  final String name;
  final String description;
  final List<FileEntry> tracks;

  const AiMusicCategoryDraft({
    required this.name,
    this.description = '',
    required this.tracks,
  });
}

typedef CloudEndpointResolver =
    Future<({String url, Map<String, String> headers, String subtitle})>
    Function(FileEntry entry);

// =============================================================================
// HTTP Range & Local Archive (.zip / .cbz / .tar) Music Inspector & Extractor
// =============================================================================

class CloudArchiveMusicService {
  CloudArchiveMusicService._();
  static final CloudArchiveMusicService instance = CloudArchiveMusicService._();

  final Map<String, List<FileEntry>> _archiveEntriesCache = {};

  /// Inspects a remote (115 / AList / WebDAV / Server) or local `.zip` / `.cbz` / `.tar` archive
  /// and returns all inner entries (audio files, `.lrc` lyrics, cover art images) WITHOUT downloading the whole archive.
  Future<List<FileEntry>> inspectArchiveEntries({
    required FileEntry archiveEntry,
    required CloudEndpointResolver endpointResolver,
  }) async {
    final cacheKey =
        '${archiveEntry.mountId}::${archiveEntry.path}::${archiveEntry.size}';
    final cached = _archiveEntriesCache[cacheKey];
    if (cached != null && cached.isNotEmpty) {
      return cached;
    }

    final ext = archiveEntry.normalizedExt;
    List<FileEntry> parsed = const [];
    if (ext == '.zip' || ext == '.cbz') {
      parsed = await _inspectZipArchive(
        archiveEntry: archiveEntry,
        endpointResolver: endpointResolver,
      );
    } else if (ext == '.tar') {
      parsed = await _inspectTarArchive(
        archiveEntry: archiveEntry,
        endpointResolver: endpointResolver,
      );
    }

    if (parsed.isNotEmpty) {
      if (_archiveEntriesCache.length > 32) {
        _archiveEntriesCache.clear();
      }
      _archiveEntriesCache[cacheKey] = parsed;
    }
    return parsed;
  }

  Future<List<FileEntry>> _inspectZipArchive({
    required FileEntry archiveEntry,
    required CloudEndpointResolver endpointResolver,
  }) async {
    if (archiveEntry.sourceKind == StorageSourceKind.localCache) {
      final f = File(archiveEntry.path);
      if (!await f.exists()) return const [];
      final len = await f.length();
      if (len < 22) return const [];
      final raf = await f.open(mode: FileMode.read);
      try {
        final tailSize = math.min(len, 131072);
        await raf.setPosition(len - tailSize);
        final tailBytes = await raf.read(tailSize);
        return await _parseZipCentralDirectory(
          archiveEntry: archiveEntry,
          totalSize: len,
          tailOffset: len - tailSize,
          tailBytes: tailBytes,
          fetchRange: (start, end) async {
            await raf.setPosition(start);
            return await raf.read(end - start + 1);
          },
        );
      } finally {
        await raf.close();
      }
    }

    final resolved = await endpointResolver(archiveEntry);
    final uri = Uri.parse(resolved.url);
    int totalSize = archiveEntry.size;
    if (totalSize <= 22) {
      final probe = await _fetchRemoteRangeWithTotal(
        uri: uri,
        headers: resolved.headers,
        start: 0,
        end: 1,
      );
      totalSize = probe.totalSize;
    }
    if (totalSize <= 22) return const [];

    final tailSize = math.min(totalSize, 131072);
    final tailStart = totalSize - tailSize;
    final tailRes = await _fetchRemoteRangeWithTotal(
      uri: uri,
      headers: resolved.headers,
      start: tailStart,
      end: totalSize - 1,
    );
    if (tailRes.bytes.isEmpty) return const [];

    return await _parseZipCentralDirectory(
      archiveEntry: archiveEntry,
      totalSize: totalSize,
      tailOffset: tailStart,
      tailBytes: tailRes.bytes,
      fetchRange: (start, end) async {
        final slice = await _fetchRemoteRangeWithTotal(
          uri: uri,
          headers: resolved.headers,
          start: start,
          end: end,
        );
        return slice.bytes;
      },
    );
  }

  Future<List<FileEntry>> _parseZipCentralDirectory({
    required FileEntry archiveEntry,
    required int totalSize,
    required int tailOffset,
    required Uint8List tailBytes,
    required Future<Uint8List> Function(int start, int end) fetchRange,
  }) async {
    // 1. Locate End of Central Directory (EOCD) signature 0x06054b50 (`PK\x05\x06`)
    int eocdPos = -1;
    for (int i = tailBytes.length - 22; i >= 0; i--) {
      if (tailBytes[i] == 0x50 &&
          tailBytes[i + 1] == 0x4B &&
          tailBytes[i + 2] == 0x05 &&
          tailBytes[i + 3] == 0x06) {
        eocdPos = i;
        break;
      }
    }
    if (eocdPos < 0) return const [];

    final bd = ByteData.sublistView(tailBytes);
    final cdSize = bd.getUint32(eocdPos + 12, Endian.little);
    final cdOffset = bd.getUint32(eocdPos + 16, Endian.little);
    if (cdSize <= 0 || cdOffset < 0 || cdOffset + cdSize > totalSize) {
      return const [];
    }

    Uint8List cdBytes;
    if (cdOffset >= tailOffset &&
        (cdOffset - tailOffset) + cdSize <= tailBytes.length) {
      final relStart = cdOffset - tailOffset;
      cdBytes = Uint8List.sublistView(tailBytes, relStart, relStart + cdSize);
    } else {
      cdBytes = await fetchRange(cdOffset, cdOffset + cdSize - 1);
    }
    if (cdBytes.length < 46) return const [];

    final cdData = ByteData.sublistView(cdBytes);
    final entries = <FileEntry>[];
    int pos = 0;

    while (pos + 46 <= cdBytes.length) {
      if (cdBytes[pos] != 0x50 ||
          cdBytes[pos + 1] != 0x4B ||
          cdBytes[pos + 2] != 0x01 ||
          cdBytes[pos + 3] != 0x02) {
        break;
      }
      final flags = cdData.getUint16(pos + 8, Endian.little);
      final method = cdData.getUint16(pos + 10, Endian.little);
      final compSize = cdData.getUint32(pos + 20, Endian.little);
      final uncompSize = cdData.getUint32(pos + 24, Endian.little);
      final nameLen = cdData.getUint16(pos + 28, Endian.little);
      final extraLen = cdData.getUint16(pos + 30, Endian.little);
      final commentLen = cdData.getUint16(pos + 32, Endian.little);
      final localHeaderOffset = cdData.getUint32(pos + 42, Endian.little);

      if (pos + 46 + nameLen > cdBytes.length) break;
      final nameBytes = Uint8List.sublistView(
        cdBytes,
        pos + 46,
        pos + 46 + nameLen,
      );
      final isUtf8Flag = (flags & 0x0800) != 0;
      final fullInnerPath = _decodeZipFileName(
        nameBytes,
        isUtf8Flag: isUtf8Flag,
      );
      pos += 46 + nameLen + extraLen + commentLen;

      if (fullInnerPath.isEmpty ||
          fullInnerPath.endsWith('/') ||
          fullInnerPath.startsWith('__MACOSX/') ||
          fullInnerPath.split('/').last.startsWith('._')) {
        continue;
      }
      // Only Stored (0) and Deflate (8) are supported for streaming extraction
      if (method != 0 && method != 8) continue;

      final baseName = fullInnerPath.split('/').last;
      final dot = baseName.lastIndexOf('.');
      final ext =
          (dot > 0 && dot < baseName.length - 1)
              ? baseName.substring(dot).toLowerCase()
              : '';

      entries.add(
        FileEntry(
          name: baseName,
          path: '${archiveEntry.path}#zip::$fullInnerPath',
          size: uncompSize,
          modTime: archiveEntry.modTime,
          isDir: false,
          isMp4: ext == '.mp4',
          ext: ext,
          mountId: archiveEntry.mountId,
          sourceKind: archiveEntry.sourceKind,
          rawDownloadUrl: archiveEntry.rawDownloadUrl,
          thumbUrl: archiveEntry.thumbUrl,
          pickcode115: archiveEntry.pickcode115,
          fid115: archiveEntry.fid115,
          cid115: archiveEntry.cid115,
          archiveContainerPath: archiveEntry.path,
          archiveContainerName: archiveEntry.name,
          archiveInnerPath: fullInnerPath,
          archiveOffset: localHeaderOffset,
          archiveCompressedSize: compSize,
          archiveCompressionMethod: method,
        ),
      );
    }

    return entries;
  }

  Future<List<FileEntry>> _inspectTarArchive({
    required FileEntry archiveEntry,
    required CloudEndpointResolver endpointResolver,
  }) async {
    final entries = <FileEntry>[];
    if (archiveEntry.sourceKind == StorageSourceKind.localCache) {
      final f = File(archiveEntry.path);
      if (!await f.exists()) return const [];
      final len = await f.length();
      final raf = await f.open(mode: FileMode.read);
      try {
        int offset = 0;
        int safety = 0;
        while (offset + 512 <= len && safety < 500) {
          safety++;
          await raf.setPosition(offset);
          final hdr = await raf.read(512);
          if (hdr.length < 512 || hdr.every((b) => b == 0)) break;
          final parsed = _parseTarHeader(hdr);
          if (parsed == null) break;
          final dataOffset = offset + 512;
          if (!parsed.isDir &&
              parsed.name.isNotEmpty &&
              !parsed.name.startsWith('__MACOSX/') &&
              !parsed.name.split('/').last.startsWith('._')) {
            final baseName = parsed.name.split('/').last;
            final dot = baseName.lastIndexOf('.');
            final ext =
                (dot > 0 && dot < baseName.length - 1)
                    ? baseName.substring(dot).toLowerCase()
                    : '';
            entries.add(
              FileEntry(
                name: baseName,
                path: '${archiveEntry.path}#tar::${parsed.name}',
                size: parsed.size,
                modTime: archiveEntry.modTime,
                isDir: false,
                isMp4: ext == '.mp4',
                ext: ext,
                mountId: archiveEntry.mountId,
                sourceKind: archiveEntry.sourceKind,
                rawDownloadUrl: archiveEntry.rawDownloadUrl,
                thumbUrl: archiveEntry.thumbUrl,
                pickcode115: archiveEntry.pickcode115,
                fid115: archiveEntry.fid115,
                cid115: archiveEntry.cid115,
                archiveContainerPath: archiveEntry.path,
                archiveContainerName: archiveEntry.name,
                archiveInnerPath: parsed.name,
                archiveOffset: dataOffset,
                archiveCompressedSize: parsed.size,
                archiveCompressionMethod: -1, // Raw TAR byte slice
              ),
            );
          }
          final paddedSize = ((parsed.size + 511) ~/ 512) * 512;
          offset = dataOffset + paddedSize;
        }
      } finally {
        await raf.close();
      }
      return entries;
    }

    final resolved = await endpointResolver(archiveEntry);
    final uri = Uri.parse(resolved.url);
    int offset = 0;
    int totalSize =
        archiveEntry.size > 0 ? archiveEntry.size : 1024 * 1024 * 1024;
    for (int step = 0; step < 120 && offset + 512 <= totalSize; step++) {
      final res = await _fetchRemoteRangeWithTotal(
        uri: uri,
        headers: resolved.headers,
        start: offset,
        end: offset + 511,
      );
      if (res.totalSize > 0) totalSize = res.totalSize;
      if (res.bytes.length < 512 || res.bytes.every((b) => b == 0)) break;
      final parsed = _parseTarHeader(res.bytes);
      if (parsed == null) break;
      final dataOffset = offset + 512;
      if (!parsed.isDir &&
          parsed.name.isNotEmpty &&
          !parsed.name.startsWith('__MACOSX/') &&
          !parsed.name.split('/').last.startsWith('._')) {
        final baseName = parsed.name.split('/').last;
        final dot = baseName.lastIndexOf('.');
        final ext =
            (dot > 0 && dot < baseName.length - 1)
                ? baseName.substring(dot).toLowerCase()
                : '';
        entries.add(
          FileEntry(
            name: baseName,
            path: '${archiveEntry.path}#tar::${parsed.name}',
            size: parsed.size,
            modTime: archiveEntry.modTime,
            isDir: false,
            isMp4: ext == '.mp4',
            ext: ext,
            mountId: archiveEntry.mountId,
            sourceKind: archiveEntry.sourceKind,
            rawDownloadUrl: archiveEntry.rawDownloadUrl,
            thumbUrl: archiveEntry.thumbUrl,
            pickcode115: archiveEntry.pickcode115,
            fid115: archiveEntry.fid115,
            cid115: archiveEntry.cid115,
            archiveContainerPath: archiveEntry.path,
            archiveContainerName: archiveEntry.name,
            archiveInnerPath: parsed.name,
            archiveOffset: dataOffset,
            archiveCompressedSize: parsed.size,
            archiveCompressionMethod: -1,
          ),
        );
      }
      final paddedSize = ((parsed.size + 511) ~/ 512) * 512;
      offset = dataOffset + paddedSize;
    }
    return entries;
  }

  static ({String name, int size, bool isDir})? _parseTarHeader(Uint8List hdr) {
    int nameEnd = 0;
    while (nameEnd < 100 && hdr[nameEnd] != 0) {
      nameEnd++;
    }
    if (nameEnd == 0) return null;
    final name = _decodeZipFileName(Uint8List.sublistView(hdr, 0, nameEnd));
    final sizeStr =
        ascii
            .decode(
              hdr.sublist(124, 136).where((b) => b != 0 && b != 32).toList(),
              allowInvalid: true,
            )
            .trim();
    final size = int.tryParse(sizeStr, radix: 8) ?? 0;
    final typeFlag = hdr[156];
    final isDir = typeFlag == 53 || name.endsWith('/'); // '5' = directory
    return (name: name, size: size, isDir: isDir);
  }

  /// Extracts a single virtual `FileEntry` (`entry.isInsideArchive == true`) on demand via HTTP Range
  /// (or local RandomAccessFile) and returns its raw decompressed bytes.
  Future<Uint8List> extractArchiveEntryBytes({
    required FileEntry entry,
    required CloudEndpointResolver endpointResolver,
  }) async {
    final containerEntry = FileEntry(
      name:
          entry.archiveContainerName.isNotEmpty
              ? entry.archiveContainerName
              : 'archive.zip',
      path: entry.archiveContainerPath,
      size: 0,
      modTime: entry.modTime,
      isDir: false,
      isMp4: false,
      ext: '',
      mountId: entry.mountId,
      sourceKind: entry.sourceKind,
      rawDownloadUrl: entry.rawDownloadUrl,
      pickcode115: entry.pickcode115,
      fid115: entry.fid115,
      cid115: entry.cid115,
    );

    if (entry.archiveCompressionMethod == -1) {
      // Raw TAR slice
      final start = entry.archiveOffset;
      final end = start + entry.archiveCompressedSize - 1;
      return await _readContainerSlice(
        containerEntry: containerEntry,
        endpointResolver: endpointResolver,
        start: start,
        end: end,
      );
    }

    // ZIP Local File Header (`0x04034b50`) + compressed payload
    final fetchStart = entry.archiveOffset;
    final fetchLen = 30 + 512 + entry.archiveCompressedSize;
    final rawChunk = await _readContainerSlice(
      containerEntry: containerEntry,
      endpointResolver: endpointResolver,
      start: fetchStart,
      end: fetchStart + fetchLen - 1,
    );
    if (rawChunk.length < 30 ||
        rawChunk[0] != 0x50 ||
        rawChunk[1] != 0x4B ||
        rawChunk[2] != 0x03 ||
        rawChunk[3] != 0x04) {
      throw Exception('ZIP 局部文件头校验失败');
    }
    final bd = ByteData.sublistView(rawChunk);
    final nameLen = bd.getUint16(26, Endian.little);
    final extraLen = bd.getUint16(28, Endian.little);
    final dataStart = 30 + nameLen + extraLen;
    final dataEnd = math.min(
      rawChunk.length,
      dataStart + entry.archiveCompressedSize,
    );
    if (dataStart > rawChunk.length || dataEnd <= dataStart) {
      throw Exception('ZIP 曲目数据区间不完整');
    }
    final compressedSlice = Uint8List.sublistView(rawChunk, dataStart, dataEnd);
    if (entry.archiveCompressionMethod == 0) {
      return compressedSlice;
    } else if (entry.archiveCompressionMethod == 8) {
      final inflated = ZLibCodec(raw: true).decoder.convert(compressedSlice);
      return Uint8List.fromList(inflated);
    }
    throw Exception('暂不支持该 ZIP 压缩算法 (${entry.archiveCompressionMethod})');
  }

  /// Extracts a virtual archive audio track to a local temporary file so `media_kit` can play and seek it seamlessly.
  Future<String> extractArchiveAudioToTempFile({
    required FileEntry entry,
    required CloudEndpointResolver endpointResolver,
    bool forceRefresh = false,
  }) async {
    final tempRoot = Directory(
      '${Directory.systemTemp.path}${Platform.pathSeparator}liuguang_archive_audio',
    );
    if (!await tempRoot.exists()) {
      await tempRoot.create(recursive: true);
    }
    final ext = entry.normalizedExt.isEmpty ? '.mp3' : entry.normalizedExt;
    final hashKey =
        '${entry.mountId}_${entry.archiveContainerPath}_${entry.archiveInnerPath}_${entry.size}'
            .hashCode
            .toUnsigned(32);
    final outFile = File(
      '${tempRoot.path}${Platform.pathSeparator}track_$hashKey$ext',
    );
    if (!forceRefresh &&
        await outFile.exists() &&
        await outFile.length() > 1024) {
      return outFile.path;
    }

    final bytes = await extractArchiveEntryBytes(
      entry: entry,
      endpointResolver: endpointResolver,
    );
    await outFile.writeAsBytes(bytes, flush: true);
    return outFile.path;
  }

  Future<Uint8List> _readContainerSlice({
    required FileEntry containerEntry,
    required CloudEndpointResolver endpointResolver,
    required int start,
    required int end,
  }) async {
    if (containerEntry.sourceKind == StorageSourceKind.localCache) {
      final f = File(containerEntry.path);
      final raf = await f.open(mode: FileMode.read);
      try {
        await raf.setPosition(start);
        return await raf.read(end - start + 1);
      } finally {
        await raf.close();
      }
    }
    final resolved = await endpointResolver(containerEntry);
    final res = await _fetchRemoteRangeWithTotal(
      uri: Uri.parse(resolved.url),
      headers: resolved.headers,
      start: start,
      end: end,
    );
    return res.bytes;
  }

  Future<({Uint8List bytes, int totalSize})> _fetchRemoteRangeWithTotal({
    required Uri uri,
    required Map<String, String> headers,
    required int start,
    required int end,
  }) async {
    final client = HttpClient()..badCertificateCallback = (_, __, ___) => true;
    try {
      final req = await client.getUrl(uri).timeout(const Duration(seconds: 20));
      headers.forEach((k, v) {
        if (v.isNotEmpty) req.headers.set(k, v);
      });
      req.headers.set('Range', 'bytes=$start-$end');
      final resp = await req.close().timeout(const Duration(seconds: 25));
      int totalSize = 0;
      final cr =
          resp.headers.value('content-range') ??
          resp.headers.value('Content-Range') ??
          '';
      final slashIdx = cr.lastIndexOf('/');
      if (slashIdx > 0) {
        totalSize = int.tryParse(cr.substring(slashIdx + 1).trim()) ?? 0;
      }
      if (totalSize <= 0 && resp.contentLength > 0 && resp.statusCode == 200) {
        totalSize = resp.contentLength;
      }

      final maxWanted = (end - start + 1).clamp(1, 180 * 1024 * 1024);
      final builder = BytesBuilder(copy: false);
      if (resp.statusCode == 206) {
        await for (final chunk in resp) {
          LocalProxyTunnelBridge.recordDownstreamBytes(chunk.length);
          builder.add(chunk);
          if (builder.length >= maxWanted) break;
        }
        final out = builder.takeBytes();
        return (
          bytes:
              out.length > maxWanted
                  ? Uint8List.sublistView(out, 0, maxWanted)
                  : out,
          totalSize: totalSize,
        );
      } else if (resp.statusCode == 200) {
        // Server ignored Range header; stream up to `end + 1` and slice `[start..end]`
        int skipped = 0;
        await for (final chunk in resp) {
          LocalProxyTunnelBridge.recordDownstreamBytes(chunk.length);
          if (skipped + chunk.length <= start) {
            skipped += chunk.length;
            continue;
          }
          final sliceStart = math.max(0, start - skipped);
          final slice = chunk.sublist(sliceStart);
          builder.add(slice);
          skipped += chunk.length;
          if (builder.length >= maxWanted) break;
        }
        final out = builder.takeBytes();
        return (
          bytes:
              out.length > maxWanted
                  ? Uint8List.sublistView(out, 0, maxWanted)
                  : out,
          totalSize: totalSize,
        );
      }
      return (bytes: Uint8List(0), totalSize: totalSize);
    } finally {
      client.close(force: true);
    }
  }

  static String _decodeZipFileName(Uint8List bytes, {bool isUtf8Flag = false}) {
    try {
      return utf8.decode(bytes);
    } catch (_) {
      // Fallback for GBK / CP936 / Latin1 encoded filenames in Windows ZIP archives
      return latin1.decode(bytes, allowInvalid: true);
    }
  }
}

// =============================================================================
// Global Cloud Hi-Fi Music Controller (Standalone + MediaLibrary Shared Engine)
// =============================================================================

class CloudMusicController extends ChangeNotifier with WidgetsBindingObserver {
  static const String _prefSavedMusicFoldersKey = 'm3u8_saved_music_folders_v1';
  static const String _prefSavedMusicPlaylistsKey =
      'm3u8_saved_music_playlists_v1';
  static const String _prefActiveMusicPlaylistIdKey =
      'm3u8_active_music_playlist_id_v1';
  static const String _prefDefaultMusicQueueKey = 'm3u8_default_music_queue_v1';
  static const String _prefDefaultMusicIndexKey = 'm3u8_default_music_index_v1';
  static const String _prefDefaultMusicSourcesKey =
      'm3u8_default_music_sources_v1';
  static const String _prefMountsKey = 'm3u8_storage_mounts_v1';

  static final CloudMusicController shared = CloudMusicController._internal();

  static final Set<FutureOr<void> Function()> _externalAudioStoppers = {};

  static void registerExternalAudioStopper(FutureOr<void> Function() stopper) {
    _externalAudioStoppers.add(stopper);
  }

  static void unregisterExternalAudioStopper(
    FutureOr<void> Function() stopper,
  ) {
    _externalAudioStoppers.remove(stopper);
  }

  static void stopExternalAudioPlayersOnly() {
    for (final stopper in List<FutureOr<void> Function()>.from(
      _externalAudioStoppers,
    )) {
      try {
        unawaited(Future<void>.sync(stopper));
      } catch (_) {}
    }
  }

  /// Stops any active background music playback (`CloudMusicController.shared`
  /// and any registered external audio players such as Telegram audio)
  /// whenever any video playback starts across the app.
  static Future<void> stopAllBackgroundAudioForVideo() async {
    final futures = <Future<void>>[];
    if (shared._isPlaying ||
        shared._isLoadingTrack ||
        shared._isScanningFolders ||
        shared._player != null ||
        (shared._player?.state.playing ?? false) ||
        shared._activeStreamUrl.isNotEmpty ||
        shared._isSessionDocked) {
      futures.add(shared.stopAndClose(clearPersistedQueue: false));
    }
    for (final stopper in List<FutureOr<void> Function()>.from(
      _externalAudioStoppers,
    )) {
      try {
        final res = stopper();
        if (res is Future<void>) {
          futures.add(res);
        }
      } catch (_) {}
    }
    if (futures.isNotEmpty) {
      await Future.wait(futures);
    }
  }

  /// Stops and disposes all active audio/music players (`CloudMusicController`,
  /// external audio players like Telegram voice/music, and MiniPlayer), cancels
  /// in-flight track loads/folder scans, and releases native `MediaSession` &
  /// wake locks when the app exits or leaves foreground on Android TV.
  static Future<void> stopAllAudioForAppExit({AppState? appState}) async {
    shared._isAppExiting = true;
    final futures = <Future<void>>[
      shared.stopAndClose(clearPersistedQueue: false, disposePlayer: true),
    ];
    for (final stopper in List<FutureOr<void> Function()>.from(
      _externalAudioStoppers,
    )) {
      try {
        final res = stopper();
        if (res is Future<void>) {
          futures.add(res);
        }
      } catch (_) {}
    }
    try {
      (appState ?? shared._boundAppState)?.closeMiniPlayer();
    } catch (_) {}
    await Future.wait(futures).timeout(
      const Duration(milliseconds: 1800),
      onTimeout: () => const [],
    );
  }

  CloudEndpointResolver? _customEndpointResolver;
  AppState? _boundAppState;

  @visibleForTesting
  set customEndpointResolver(CloudEndpointResolver? value) {
    _customEndpointResolver = value;
  }

  @visibleForTesting
  Future<List<FileEntry>> Function(StorageMount mount, String path)?
  customDirectoryLister;

  @visibleForTesting
  Future<List<FileEntry>> Function(
    StorageMount mount,
    String path,
    String keyword,
  )?
  customMountSearcher;

  @visibleForTesting
  Future<String> Function(String prompt)? customAiCompletionHandler;

  final Map<String, ({DateTime cachedAt, List<FileEntry> tracks})>
  _sourceTracksScanCache = {};
  final Map<String, ({DateTime cachedAt, List<FileEntry> tracks})>
  _quickSearchResultCache = {};
  DateTime _lastMountsRefreshAt = DateTime.fromMillisecondsSinceEpoch(0);

  void invalidateMusicSearchCache() {
    _sourceTracksScanCache.clear();
    _quickSearchResultCache.clear();
    Local115DirectService.instance.clear115SearchCache();
  }

  AppState? get boundAppState => _boundAppState;

  Player? _player;
  StreamSubscription<bool>? _playingSub;
  StreamSubscription<Duration>? _positionSub;
  StreamSubscription<Duration>? _durationSub;
  StreamSubscription<bool>? _completedSub;
  StreamSubscription<String>? _errorSub;
  Timer? _openWatchdogTimer;
  Timer? _speedSampleTimer;
  double _smoothedSpeedBytesPerSec = 0.0;
  int _lastSpeedSampleMs = 0;
  double _lastSpeedFwBytes = 0.0;
  Duration _lastSpeedBufferPos = Duration.zero;
  bool _speedSampleInFlight = false;

  List<FileEntry> _queue = [];
  int _currentIndex = -1;
  bool _isPlaying = false;
  bool _isLoadingTrack = false;
  bool _isSessionDocked = false;
  bool _isScanningFolders = false;
  bool _isAppExiting = false;
  bool _trackHasStartedPlaying = false;
  bool _needsFreshOpenAfterBackground = false;
  DateTime? _backgroundedAt;
  DateTime _lastTrackOpenedAt = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _lastLoadingStartedAt = DateTime.fromMillisecondsSinceEpoch(0);
  Duration? _pendingResumePosition;
  String _scanningStatusText = '';
  String _errorText = '';
  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  double _speed = 1.0;
  double _volume = 100.0;
  String _playMode =
      'repeatAll'; // 'sequential', 'repeatAll', 'repeatOne', 'shuffle'

  String _activeStreamUrl = '';
  String _activeSubtitle = '';
  String? _coverImageUrl;
  Map<String, String> _coverImageHeaders = const {};
  bool _coverIsLocalFile = false;
  Uint8List? _coverImageBytes;

  static const MethodChannel _mediaSessionChannel = MethodChannel(
    'com.linsion.m3u8_client/media_session',
  );
  int _lastMediaSessionSyncEpochMs = 0;

  List<CloudLrcLine> _lyrics = const [];
  String _lyricsSourceLabel = '';
  bool _isLoadingLyrics = false;

  final Map<String, List<FileEntry>> _directoryContextByMountAndDir = {};
  final Map<String, String> _mountNameById = {};
  List<StorageMount> _availableMounts = const [];
  List<SavedMusicFolderItem> _savedMusicFolders = [];
  List<SavedMusicPlaylist> _savedPlaylists = [];
  String _activePlaylistId = 'default_playlist';
  List<SavedMusicFolderItem> _currentQueueSources = [];

  int _openSeq = 0;
  bool _handlingCompletion = false;
  bool _retriedCurrentTrack = false;
  Timer? _autoSkipTimer;
  int _consecutiveTrackFailures = 0;
  final Set<String> _failedTrackKeysInStreak = <String>{};
  @visibleForTesting
  Duration autoSkipDelay = const Duration(milliseconds: 650);
  @visibleForTesting
  Future<void> Function(
    FileEntry track,
    String url,
    Map<String, String> headers,
  )?
  customPlayUrlForTesting;
  bool _initialLoadDone = false;
  Future<void>? _initialLoadFuture;
  Future<void> get _initialLoad =>
      _initialLoadDone
          ? Future<void>.value()
          : (_initialLoadFuture ?? Future<void>.value());
  Future<void>? _playlistWrite;
  int _scanSeq = 0;

  CloudMusicController._internal() {
    try {
      WidgetsBinding.instance.addObserver(this);
      _initNativeMediaSessionHandler();
    } catch (_) {}
    _initialLoadFuture = _loadSavedMusicFoldersAndMounts(
      restorePlaylists: true,
    ).whenComplete(() {
      _initialLoadDone = true;
      _initialLoadFuture = null;
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.detached:
        _backgroundedAt ??= DateTime.now();
        unawaited(stopAllAudioForAppExit());
        break;
      case AppLifecycleState.paused:
      case AppLifecycleState.hidden:
        _backgroundedAt ??= DateTime.now();
        if ((_boundAppState?.isHardwareTv ?? false) &&
            Platform.isAndroid &&
            !TvPlatformService.isInternalActivityInFlight) {
          unawaited(stopAllAudioForAppExit());
        }
        break;
      case AppLifecycleState.inactive:
        if (Platform.isIOS || Platform.isAndroid) {
          _backgroundedAt ??= DateTime.now();
        }
        break;
      case AppLifecycleState.resumed:
        _isAppExiting = false;
        final bgAt = _backgroundedAt;
        _backgroundedAt = null;
        final bgDuration =
            bgAt == null ? Duration.zero : DateTime.now().difference(bgAt);
        markResumedFromBackground(backgroundDuration: bgDuration);
        break;
    }
  }

  /// Resets stale sockets, expired URL caches, and idle native player state
  /// when returning from background inactivity.
  void markResumedFromBackground({
    Duration backgroundDuration = const Duration(minutes: 5),
  }) {
    final longBackground = backgroundDuration >= const Duration(seconds: 15);
    if (longBackground) {
      Local115DirectService.instance.resetAfterBackground();
      RemoteStorageService.instance.resetAfterBackground();
    }
    final actuallyPlaying = _player?.state.playing ?? false;
    if (!actuallyPlaying) {
      var changed = false;
      if (_isPlaying) {
        _isPlaying = false;
        changed = true;
      }
      if (_isLoadingTrack &&
          (longBackground ||
              DateTime.now().difference(_lastLoadingStartedAt) >=
                  const Duration(seconds: 6))) {
        _isLoadingTrack = false;
        changed = true;
      }
      if (longBackground || _activeStreamUrl.isNotEmpty) {
        _needsFreshOpenAfterBackground = true;
        _activeStreamUrl = '';
        _resetPlayerInstance();
        changed = true;
      }
      if (changed) {
        notifyListeners();
      }
    }
  }

  void _initNativeMediaSessionHandler() {
    if (!Platform.isIOS && !Platform.isAndroid && !Platform.isMacOS) return;
    _mediaSessionChannel.setMethodCallHandler((call) async {
      if (call.method != 'onMediaCommand') return;
      final args = call.arguments;
      String action = '';
      int? positionMs;
      if (args is Map) {
        action = (args['action'] ?? '').toString();
        final rawPos = args['positionMs'];
        if (rawPos is int) {
          positionMs = rawPos;
        } else if (rawPos is num) {
          positionMs = rawPos.round();
        }
      } else if (args is String) {
        action = args;
      }
      switch (action) {
        case 'play':
          if (!_isPlaying) {
            await togglePlayPause();
          }
          break;
        case 'pause':
          if (_isPlaying) {
            await togglePlayPause();
          }
          break;
        case 'togglePlayPause':
          await togglePlayPause();
          break;
        case 'next':
          await stepTrack(1);
          break;
        case 'previous':
          await stepTrack(-1);
          break;
        case 'stop':
          await stopAndClose();
          break;
        case 'appExit':
        case 'tvBackgroundStop':
          await stopAllAudioForAppExit();
          break;
        case 'seek':
          if (positionMs != null && positionMs >= 0) {
            await seekTo(Duration(milliseconds: positionMs));
          }
          break;
      }
    });
  }

  void _syncNativeMediaSession({
    bool force = false,
    bool includeCoverBytes = false,
  }) {
    if (!Platform.isIOS && !Platform.isAndroid && !Platform.isMacOS) return;
    final track = currentTrack;
    if (track == null) {
      unawaited(_clearNativeMediaSession());
      return;
    }
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    if (!force && (nowMs - _lastMediaSessionSyncEpochMs) < 1500) {
      return;
    }
    _lastMediaSessionSyncEpochMs = nowMs;
    final meta = parseTrackMetadata(track, fallbackArtist: mountNameFor(track));
    final albumText = '${mountNameFor(track)} · ${meta.qualityTag}';
    final payload = <String, dynamic>{
      'title': meta.title,
      'artist': meta.artist.isNotEmpty ? meta.artist : mountNameFor(track),
      'album': albumText,
      'isPlaying': _isPlaying,
      'positionMs': _position.inMilliseconds,
      'durationMs': _duration.inMilliseconds,
      'speed': _speed,
      'queueIndex': _currentIndex,
      'queueCount': _queue.length,
    };
    if (includeCoverBytes &&
        _coverImageBytes != null &&
        _coverImageBytes!.isNotEmpty) {
      payload['coverBytes'] = _coverImageBytes;
    }
    unawaited(
      _mediaSessionChannel
          .invokeMethod<void>('updateMediaSession', payload)
          .catchError((_) {}),
    );
  }

  Future<void> _clearNativeMediaSession() async {
    if (!Platform.isIOS && !Platform.isAndroid && !Platform.isMacOS) return;
    try {
      await _mediaSessionChannel.invokeMethod<void>('clearMediaSession');
    } catch (_) {}
  }

  factory CloudMusicController({
    CloudEndpointResolver? endpointResolver,
    AppState? appState,
  }) {
    if (endpointResolver != null) {
      shared._customEndpointResolver = endpointResolver;
    }
    if (appState != null) {
      shared.bindAppState(appState);
    }
    return shared;
  }

  void bindAppState(AppState appState) {
    _boundAppState = appState;
  }

  Player? get player => _player;
  List<FileEntry> get queue => _queue;
  int get currentIndex => _currentIndex;
  FileEntry? get currentTrack =>
      (_currentIndex >= 0 && _currentIndex < _queue.length)
          ? _queue[_currentIndex]
          : null;
  bool get hasActiveSession => _isSessionDocked && currentTrack != null;
  bool get needsFreshOpenAfterBackground => _needsFreshOpenAfterBackground;
  bool get isPlaying => _isPlaying;
  bool get isLoadingTrack => _isLoadingTrack;
  bool get isScanningFolders => _isScanningFolders;
  String get scanningStatusText => _scanningStatusText;
  String get errorText => _errorText;
  Duration get position => _position;
  Duration get duration => _duration;
  double get speed => _speed;
  double get volume => _volume;
  String get playMode => _playMode;
  String get activeStreamUrl => _activeStreamUrl;
  String get activeSubtitle => _activeSubtitle;
  String? get coverImageUrl => _coverImageUrl;
  Map<String, String> get coverImageHeaders => _coverImageHeaders;
  bool get coverIsLocalFile => _coverIsLocalFile;
  Uint8List? get coverImageBytes => _coverImageBytes;
  List<CloudLrcLine> get lyrics => _lyrics;
  String get lyricsSourceLabel => _lyricsSourceLabel;
  bool get isLoadingLyrics => _isLoadingLyrics;
  List<StorageMount> get availableMounts => _availableMounts;
  List<SavedMusicFolderItem> get savedMusicFolders => _savedMusicFolders;
  List<SavedMusicPlaylist> get savedPlaylists => _savedPlaylists;
  String get activePlaylistId => _activePlaylistId;
  SavedMusicPlaylist? get activePlaylist =>
      _savedPlaylists.where((p) => p.id == _activePlaylistId).firstOrNull;
  String get activePlaylistName => activePlaylist?.name ?? '默认播放列表';

  Future<void> _loadSavedMusicFoldersAndMounts({
    bool restorePlaylists = false,
  }) async {
    final builtIn = <StorageMount>[
      const StorageMount(
        id: 'builtin_server',
        name: '流光服务端',
        kind: StorageSourceKind.server,
        rootPath: '/',
      ),
      const StorageMount(
        id: 'builtin_115',
        name: '115 网盘直连',
        kind: StorageSourceKind.cloud115,
        rootPath: '0',
      ),
      StorageMount(
        id: 'builtin_local',
        name: '本机离线目录',
        kind: StorageSourceKind.localCache,
        rootPath: RemoteStorageService.defaultLocalDownloadsRoot(),
      ),
    ];
    try {
      final prefs = await SharedPreferences.getInstance();
      final customMounts = <StorageMount>[];
      final rawMounts = prefs.getString(_prefMountsKey);
      if (rawMounts != null && rawMounts.isNotEmpty) {
        final decoded = jsonDecode(rawMounts);
        if (decoded is List) {
          for (final item in decoded) {
            if (item is Map<String, dynamic>) {
              final m = StorageMount.fromJson(item);
              if (!m.isBuiltIn) customMounts.add(m);
            }
          }
        }
      }
      _availableMounts = [...builtIn, ...customMounts];
      for (final m in _availableMounts) {
        _mountNameById[m.id] = m.name;
      }

      final rawSaved = prefs.getString(_prefSavedMusicFoldersKey);
      if (rawSaved != null && rawSaved.isNotEmpty) {
        final decoded = jsonDecode(rawSaved);
        if (decoded is List) {
          _savedMusicFolders =
              decoded
                  .whereType<Map<String, dynamic>>()
                  .map(SavedMusicFolderItem.fromJson)
                  .toList();
        }
      }

      if (restorePlaylists) {
        _loadPlaylists(prefs);
        final track = currentTrack;
        if (track != null) {
          unawaited(_loadCoverAndLyricsForTrack(track, _openSeq));
        }
      }
    } catch (_) {
      _availableMounts = builtIn;
    }
    _lastMountsRefreshAt = DateTime.now();
    notifyListeners();
  }

  void _loadPlaylists(SharedPreferences prefs) {
    final rawPlaylists = prefs.getString(_prefSavedMusicPlaylistsKey);
    if (rawPlaylists != null && rawPlaylists.isNotEmpty) {
      final decoded = jsonDecode(rawPlaylists);
      if (decoded is List) {
        _savedPlaylists =
            decoded
                .whereType<Map<String, dynamic>>()
                .map(SavedMusicPlaylist.fromJson)
                .toList();
      }
    } else {
      final rawQueue = prefs.getString(_prefDefaultMusicQueueKey);
      final rawSources = prefs.getString(_prefDefaultMusicSourcesKey);
      final legacy = SavedMusicPlaylist.fromJson({
        'tracks':
            rawQueue != null && rawQueue.isNotEmpty
                ? jsonDecode(rawQueue)
                : null,
        'sources':
            rawSources != null && rawSources.isNotEmpty
                ? jsonDecode(rawSources)
                : null,
        'current_index': prefs.getInt(_prefDefaultMusicIndexKey) ?? 0,
      });
      if (legacy.tracks.isNotEmpty || legacy.sources.isNotEmpty) {
        _savedPlaylists.add(legacy);
      }
    }
    final savedActiveId = prefs.getString(_prefActiveMusicPlaylistIdKey);
    final selected =
        _savedPlaylists.where((p) => p.id == savedActiveId).firstOrNull ??
        _savedPlaylists.where((p) => p.id == 'default_playlist').firstOrNull ??
        _savedPlaylists.firstOrNull;
    if (selected != null) _selectPlaylistQueue(selected);
  }

  void _selectPlaylistQueue(SavedMusicPlaylist playlist) {
    _activePlaylistId = playlist.id;
    _queue = List<FileEntry>.of(playlist.tracks);
    _currentIndex =
        _queue.isEmpty ? -1 : playlist.currentIndex.clamp(0, _queue.length - 1);
    _currentQueueSources = List<SavedMusicFolderItem>.of(playlist.sources);
  }

  Future<void> _syncActivePlaylist() {
    final idx = _savedPlaylists.indexWhere((p) => p.id == _activePlaylistId);
    final updated = SavedMusicPlaylist(
      id: _activePlaylistId,
      name: idx >= 0 ? _savedPlaylists[idx].name : '默认播放列表',
      tracks: List<FileEntry>.of(_queue),
      sources: List<SavedMusicFolderItem>.of(_currentQueueSources),
      currentIndex: math.max(0, _currentIndex),
      updatedEpochMs: DateTime.now().millisecondsSinceEpoch,
    );
    if (idx >= 0) {
      _savedPlaylists[idx] = updated;
    } else {
      _savedPlaylists.insert(0, updated);
    }
    return _persistPlaylists();
  }

  Future<void> _persistPlaylists() {
    // Keep writes in order when the user switches lists or tracks quickly.
    final activeId = _activePlaylistId;
    final playlists = List<SavedMusicPlaylist>.of(_savedPlaylists);
    Future<void> writeNow() async {
      try {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString(
          _prefSavedMusicPlaylistsKey,
          jsonEncode(playlists.map((p) => p.toJson()).toList()),
        );
        await prefs.setString(_prefActiveMusicPlaylistIdKey, activeId);
        unawaited(DesktopConfigBackupService.syncBackupNow());
      } catch (_) {}
    }

    final prev = _playlistWrite;
    late final Future<void> current;
    current = (prev == null ? writeNow() : prev.then((_) => writeNow()))
        .whenComplete(() {
          if (identical(_playlistWrite, current)) {
            _playlistWrite = null;
          }
        });
    _playlistWrite = current;
    return current;
  }

  Future<void> createPlaylist(String name) async {
    final cleanName = name.trim();
    if (cleanName.isEmpty) return;
    await _initialLoad;
    final now = DateTime.now();
    final playlist = SavedMusicPlaylist(
      id: 'pl_${now.microsecondsSinceEpoch}',
      name: cleanName,
      tracks: const [],
      sources: const [],
      currentIndex: 0,
      updatedEpochMs: now.millisecondsSinceEpoch,
    );
    _savedPlaylists.add(playlist);
    _selectPlaylistQueue(playlist);
    final persisted = _persistPlaylists();
    await stopAndClose();
    await persisted;
  }

  /// Creates a new saved playlist pre-populated with [tracks] and [sources],
  /// persists it, and optionally switches to it / plays it immediately.
  Future<SavedMusicPlaylist> createPlaylistWithTracks({
    required String name,
    required List<FileEntry> tracks,
    List<SavedMusicFolderItem> sources = const [],
    bool switchToPlaylist = true,
    bool autoPlay = false,
    bool shuffle = false,
  }) async {
    if (autoPlay) _isAppExiting = false;
    await _initialLoad;
    final cleanName = name.trim().isEmpty ? '新建播放列表' : name.trim();
    final now = DateTime.now();
    final orderedTracks = List<FileEntry>.of(tracks);
    if (shuffle && orderedTracks.length > 1) {
      orderedTracks.shuffle(math.Random());
    }
    final playlist = SavedMusicPlaylist(
      id: 'pl_${now.microsecondsSinceEpoch}_${_savedPlaylists.length}',
      name: cleanName,
      tracks: orderedTracks,
      sources: List<SavedMusicFolderItem>.of(sources),
      currentIndex: 0,
      updatedEpochMs: now.millisecondsSinceEpoch,
    );
    _savedPlaylists.add(playlist);
    if (switchToPlaylist) {
      _selectPlaylistQueue(playlist);
      if (shuffle) {
        _playMode = 'shuffle';
      }
    }
    notifyListeners();
    final persisted = _persistPlaylists();
    if (switchToPlaylist && autoPlay && orderedTracks.isNotEmpty) {
      await _openCurrentTrack(forceRefreshUrl: true);
    } else if (switchToPlaylist && !autoPlay) {
      unawaited(stopAndClose());
    }
    await persisted;
    return playlist;
  }

  Future<void> renameSavedPlaylist(String playlistId, String newName) async {
    final clean = newName.trim();
    if (clean.isEmpty) return;
    final idx = _savedPlaylists.indexWhere((p) => p.id == playlistId);
    if (idx < 0) return;
    _savedPlaylists[idx] = _savedPlaylists[idx].copyWith(
      name: clean,
      updatedEpochMs: DateTime.now().millisecondsSinceEpoch,
    );
    notifyListeners();
    await _persistPlaylists();
  }

  Future<void> deleteSavedPlaylist(String playlistId) async {
    await _initialLoad;
    if (playlistId == 'default_playlist' && _savedPlaylists.length <= 1) {
      return;
    }
    _savedPlaylists.removeWhere((p) => p.id == playlistId);
    if (_activePlaylistId == playlistId) {
      final next = _savedPlaylists.firstOrNull;
      if (next != null) {
        await switchAndPlayPlaylist(next.id, autoPlay: false);
        return;
      }
      _activePlaylistId = 'default_playlist';
      _queue = [];
      _currentIndex = -1;
      _currentQueueSources = [];
      await stopAndClose();
    }
    notifyListeners();
    await _persistPlaylists();
  }

  Future<void> switchAndPlayPlaylist(
    String playlistId, {
    bool autoPlay = true,
    bool shuffle = false,
  }) async {
    if (autoPlay) _isAppExiting = false;
    await _initialLoad;
    final playlist =
        _savedPlaylists.where((p) => p.id == playlistId).firstOrNull;
    if (playlist == null) return;
    _selectPlaylistQueue(playlist);

    if (autoPlay && _queue.isNotEmpty) {
      _cancelFolderScan();
      if (shuffle) {
        _playMode = 'shuffle';
        _queue.shuffle(math.Random());
        _currentIndex = 0;
      }
      final persisted = _syncActivePlaylist();
      await _openCurrentTrack(forceRefreshUrl: true);
      await persisted;
      return;
    }

    final persisted = _persistPlaylists();
    final stopped = stopAndClose();
    final seq = _openSeq;
    await stopped;
    await persisted;
    if (seq != _openSeq) return;
    if (autoPlay && playlist.sources.isNotEmpty) {
      await scanAndPlayFoldersOrArchives(
        sources: playlist.sources,
        shuffle: shuffle,
      );
    } else if (currentTrack case final track?) {
      unawaited(_loadCoverAndLyricsForTrack(track, seq));
    }
  }

  Future<void> refreshAvailableMounts({bool force = true}) async {
    await _initialLoad;
    if (!force &&
        _availableMounts.isNotEmpty &&
        DateTime.now().difference(_lastMountsRefreshAt) <
            const Duration(seconds: 20)) {
      return;
    }
    await _loadSavedMusicFoldersAndMounts();
  }

  Future<void> addOrToggleSavedMusicFolder(SavedMusicFolderItem folder) async {
    final idx = _savedMusicFolders.indexWhere(
      (f) => f.uniqueKey == folder.uniqueKey,
    );
    if (idx >= 0) {
      _savedMusicFolders.removeAt(idx);
    } else {
      _savedMusicFolders.insert(0, folder);
    }
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _prefSavedMusicFoldersKey,
        jsonEncode(_savedMusicFolders.map((f) => f.toJson()).toList()),
      );
    } catch (_) {}
  }

  bool isMusicFolderSaved(String mountId, String path) {
    return _savedMusicFolders.any(
      (f) => f.mountId == mountId && f.path == path,
    );
  }

  Future<({String url, Map<String, String> headers, String subtitle})>
  resolveEntryEndpoint(FileEntry entry, {bool forceRefreshUrl = false}) async {
    await _initialLoad;
    if (_customEndpointResolver != null &&
        !(forceRefreshUrl &&
            (entry.sourceKind == StorageSourceKind.cloud115 ||
                entry.sourceKind == StorageSourceKind.alist))) {
      try {
        return await _customEndpointResolver!(entry);
      } catch (_) {}
    }

    if (OpenMusicSourcesService.isOnlineTrack(entry)) {
      return await OpenMusicSourcesService.instance.resolveOnlineTrackEndpoint(
        entry,
      );
    }

    var mount =
        _availableMounts.where((m) => m.id == entry.mountId).firstOrNull;
    if (mount == null &&
        (entry.sourceKind == StorageSourceKind.alist ||
            entry.sourceKind == StorageSourceKind.webdav)) {
      await _loadSavedMusicFoldersAndMounts();
      mount = _availableMounts.where((m) => m.id == entry.mountId).firstOrNull;
    }
    switch (entry.sourceKind) {
      case StorageSourceKind.server:
        final api = _boundAppState?.api;
        if (api == null) throw Exception('未连接流光服务端');
        final url = api.buildFileStreamUrl(entry.path);
        return (
          url: url,
          headers: api.authHeaders,
          subtitle: '流光服务端 · ${entry.formattedSize}',
        );
      case StorageSourceKind.alist:
        if (mount == null) throw Exception('未找到对应的 AList 存储挂载');
        final info = await RemoteStorageService.instance.resolveAlistStreamInfo(
          mount,
          entry.path,
          fallbackUrl: entry.rawDownloadUrl,
          forceRefresh: forceRefreshUrl,
        );
        return (
          url: info.url,
          headers: info.headers,
          subtitle: '${mount.name} · ${entry.formattedSize}',
        );
      case StorageSourceKind.webdav:
        if (mount == null) throw Exception('未找到对应的 WebDAV 存储挂载');
        final uri = RemoteStorageService.instance.buildWebdavUri(
          mount,
          entry.path,
        );
        final headers = RemoteStorageService.instance.webdavAuthHeaders(mount);
        return (
          url: uri.toString(),
          headers: headers,
          subtitle: '${mount.name} · ${entry.formattedSize}',
        );
      case StorageSourceKind.smb:
        if (mount == null) throw Exception('未找到对应的 SMB 存储挂载');
        final url = await SmbClientService.instance.buildLocalStreamUrl(
          mount,
          entry.path,
          fileNameHint: entry.name,
        );
        return (
          url: url,
          headers: const <String, String>{},
          subtitle: '${mount.name} (SMB) · ${entry.formattedSize}',
        );
      case StorageSourceKind.cloud115:
        await Local115DirectService.instance.ensureInitialized();
        var pickcode = entry.pickcode115.trim();
        if (pickcode.isEmpty && entry.fid115.trim().isNotEmpty) {
          pickcode =
              await Local115DirectService.instance.resolvePickcodeFromFid(
                entry.fid115.trim(),
              ) ??
              '';
        }
        if (pickcode.isEmpty &&
            entry.path.trim().isNotEmpty &&
            entry.path.trim() != '0' &&
            !entry.path.contains('/')) {
          final candidate = entry.path.trim();
          if (RegExp(r'^[0-9]+$').hasMatch(candidate)) {
            pickcode =
                await Local115DirectService.instance.resolvePickcodeFromFid(
                  candidate,
                ) ??
                '';
          } else {
            pickcode = candidate;
          }
        }
        if (pickcode.isEmpty) {
          throw Exception('该 115 文件缺少 pickcode');
        }
        var directUrl = await Local115DirectService.instance
            .resolvePickcodeStreamUrl(
              pickcode,
              forceRefresh: forceRefreshUrl,
              allowVideoFallback: false,
            );
        if ((directUrl == null || directUrl.isEmpty) &&
            forceRefreshUrl &&
            entry.fid115.trim().isNotEmpty) {
          final refreshedPc = await Local115DirectService.instance
              .resolvePickcodeFromFid(entry.fid115.trim());
          if (refreshedPc != null && refreshedPc.isNotEmpty) {
            directUrl = await Local115DirectService.instance
                .resolvePickcodeStreamUrl(
                  refreshedPc,
                  forceRefresh: true,
                  allowVideoFallback: false,
                );
          }
        }
        if (directUrl == null || directUrl.isEmpty) {
          throw Exception('无法获取 115 直链，请检查 115 登录状态');
        }
        return (
          url: directUrl,
          headers: Local115DirectService.instance.requestHeadersForUrl(
            directUrl,
          ),
          subtitle: '115 网盘直连 · ${entry.formattedSize}',
        );
      case StorageSourceKind.localCache:
        return (
          url: entry.path,
          headers: const <String, String>{},
          subtitle: '本机离线目录 · ${entry.formattedSize}',
        );
    }
  }

  /// Lists any directory across 115 / AList / WebDAV / Server / Local Cache
  Future<List<FileEntry>> listDirectoryForMount(
    StorageMount mount,
    String path,
  ) async {
    if (customDirectoryLister != null) {
      return await customDirectoryLister!(mount, path);
    }
    switch (mount.kind) {
      case StorageSourceKind.server:
        final api = _boundAppState?.api;
        if (api == null) return const [];
        final res = await api.fetchFiles(path: path);
        return res.entries;
      case StorageSourceKind.alist:
        final res = await RemoteStorageService.instance.listAlistDirectory(
          mount,
          path.isEmpty ? mount.rootPath : path,
        );
        return res.entries;
      case StorageSourceKind.webdav:
        final res = await RemoteStorageService.instance.listWebdavDirectory(
          mount,
          path.isEmpty ? mount.rootPath : path,
        );
        return res.entries;
      case StorageSourceKind.smb:
        final res = await SmbClientService.instance.listSmbDirectory(
          mount,
          path.isEmpty ? mount.rootPath : path,
        );
        return res.entries;
      case StorageSourceKind.cloud115:
        await Local115DirectService.instance.ensureInitialized();
        final res = await Local115DirectService.instance.list115Directory(
          cid: (path.isEmpty || path == '/') ? '0' : path,
          mountId: mount.id,
          fallbackServerApi: _boundAppState?.api,
        );
        return res.entries;
      case StorageSourceKind.localCache:
        return await _listLocalDirectory(
          path.isEmpty ? mount.rootPath : path,
          mount.id,
        );
    }
  }

  static const Set<String> _fastScanAudioAndArchiveExts = {
    '.mp3',
    '.flac',
    '.wav',
    '.wave',
    '.ape',
    '.m4a',
    '.aac',
    '.ogg',
    '.opus',
    '.alac',
    '.aiff',
    '.aif',
    '.wma',
    '.dsf',
    '.dff',
    '.wv',
    '.tta',
    '.zip',
    '.tar',
  };

  Future<List<FileEntry>> _listLocalDirectory(
    String rawDirPath,
    String mountId, {
    bool musicFastScan = false,
  }) async {
    final targetPath =
        rawDirPath.trim().isEmpty
            ? RemoteStorageService.defaultLocalDownloadsRoot()
            : rawDirPath;
    final dir = Directory(targetPath);
    if (!await dir.exists()) return const [];
    final entities = await dir.list(followLinks: false).toList();
    final entries = <FileEntry>[];
    for (final entity in entities) {
      final name =
          entity.path
              .split(RegExp(r'[/\\]'))
              .where((s) => s.isNotEmpty)
              .lastOrNull ??
          '';
      if (name.isEmpty || name.startsWith('.')) continue;
      final isDir = entity is Directory;
      if (!isDir && entity is! File) continue;
      String ext = '';
      if (!isDir) {
        final dot = name.lastIndexOf('.');
        if (dot > 0) ext = name.substring(dot).toLowerCase();
        if (musicFastScan && !_fastScanAudioAndArchiveExts.contains(ext)) {
          continue;
        }
      }
      if (musicFastScan && isDir) {
        entries.add(
          FileEntry(
            name: name,
            path: entity.path,
            size: 0,
            modTime: '',
            isDir: true,
            isMp4: false,
            ext: '',
            mountId: mountId,
            sourceKind: StorageSourceKind.localCache,
            rawDownloadUrl: Uri.file(entity.path).toString(),
          ),
        );
        continue;
      }
      try {
        final stat = await entity.stat();
        final dt = stat.modified;
        final modTime =
            '${dt.year}-${dt.month.toString().padLeft(2, '0')}-${dt.day.toString().padLeft(2, '0')} '
            '${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')}';
        entries.add(
          FileEntry(
            name: name,
            path: entity.path,
            size: isDir ? 0 : stat.size,
            modTime: modTime,
            isDir: isDir,
            isMp4: ext == '.mp4',
            ext: ext,
            mountId: mountId,
            sourceKind: StorageSourceKind.localCache,
            rawDownloadUrl: Uri.file(entity.path).toString(),
          ),
        );
      } catch (_) {}
    }
    return entries;
  }

  /// Recursively scans selected folders and/or `.zip`/`.tar` archives across 115, AList, WebDAV, Server, and Local Cache,
  /// and returns all discovered audio files without interrupting active playback.
  Future<List<FileEntry>> collectTracksFromSources({
    required List<SavedMusicFolderItem> sources,
    bool includeSubfolders = true,
    bool includeArchives = true,
    List<String>? archiveMatchKeywords,
    int maxDepth = 5,
    int maxTracks = 3000,
    int maxVisitedDirs = 400,
    bool musicFastScan = false,
    bool Function()? isCancelled,
    void Function(String statusText, int foundCount)? onProgress,
  }) async {
    if (sources.isEmpty) return const [];
    await refreshAvailableMounts(force: false);
    final collectedTracks = <FileEntry>[];
    final seenTrackKeys = <String>{};
    final visitedDirs = <String>{};
    int lastProgressMs = 0;

    void reportThrottledProgress(String text, {bool force = false}) {
      if (onProgress == null || (isCancelled?.call() ?? false)) return;
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      if (force || nowMs - lastProgressMs >= 160) {
        lastProgressMs = nowMs;
        onProgress(text, collectedTracks.length);
      }
    }

    void addTrackIfNew(FileEntry track) {
      final trackKey =
          '${track.mountId}::${track.path}::${track.pickcode115}::${track.archiveInnerPath}';
      if (seenTrackKeys.add(trackKey)) {
        collectedTracks.add(track);
      }
    }

    Future<void> inspectArchiveIfAudio(FileEntry archiveEntry) async {
      if (isCancelled?.call() ?? false) return;
      reportThrottledProgress(
        '正在解析压缩包「${archiveEntry.name}」内的音乐... (已发现 ${collectedTracks.length} 首)',
      );
      try {
        final archiveEntries = await CloudArchiveMusicService.instance
            .inspectArchiveEntries(
              archiveEntry: archiveEntry,
              endpointResolver: resolveEntryEndpoint,
            );
        if (archiveEntries.isNotEmpty) {
          registerDirectoryContext(
            mounts: _availableMounts,
            directoryEntries: archiveEntries,
          );
          for (final inner in archiveEntries) {
            if (inner.isAudio) {
              addTrackIfNew(inner);
            }
          }
        }
      } catch (_) {}
    }

    Future<void> scanFolderRecursive(
      StorageMount mount,
      String folderPath,
      String folderTitle,
      int depth,
    ) async {
      if ((isCancelled?.call() ?? false) ||
          visitedDirs.length >= maxVisitedDirs ||
          collectedTracks.length >= maxTracks) {
        return;
      }
      final key = '${mount.id}::$folderPath';
      if (!visitedDirs.add(key)) return;

      reportThrottledProgress(
        '正在扫描「${mount.name} / $folderTitle」... (已发现 ${collectedTracks.length} 首)',
      );

      List<FileEntry> entries = const [];
      try {
        if (musicFastScan &&
            mount.kind == StorageSourceKind.localCache &&
            customDirectoryLister == null) {
          entries = await _listLocalDirectory(
            folderPath.isEmpty ? mount.rootPath : folderPath,
            mount.id,
            musicFastScan: true,
          );
        } else {
          entries = await listDirectoryForMount(mount, folderPath);
        }
      } catch (_) {
        return;
      }
      if (entries.isEmpty || (isCancelled?.call() ?? false)) return;

      registerDirectoryContext(
        mounts: _availableMounts,
        directoryEntries: entries,
      );

      final subfolders = <FileEntry>[];
      final matchingArchives = <FileEntry>[];
      for (final e in entries) {
        if (e.isDir) {
          subfolders.add(e);
        } else if (e.isAudio) {
          addTrackIfNew(e);
        } else if (e.isStreamableMusicArchive) {
          final lowerArchive = '${e.name} ${e.path}'.toLowerCase();
          final shouldInspect =
              includeArchives ||
              (archiveMatchKeywords != null &&
                  archiveMatchKeywords.isNotEmpty &&
                  archiveMatchKeywords.any(lowerArchive.contains));
          if (shouldInspect) {
            matchingArchives.add(e);
          }
        }
      }

      for (final arc in matchingArchives) {
        if (isCancelled?.call() ?? false) break;
        await inspectArchiveIfAudio(arc);
      }

      if (includeSubfolders &&
          depth < maxDepth &&
          subfolders.isNotEmpty &&
          visitedDirs.length < maxVisitedDirs &&
          collectedTracks.length < maxTracks &&
          !(isCancelled?.call() ?? false)) {
        const batchSize = 6;
        for (var i = 0; i < subfolders.length; i += batchSize) {
          if (collectedTracks.length >= maxTracks ||
              visitedDirs.length >= maxVisitedDirs ||
              (isCancelled?.call() ?? false)) {
            break;
          }
          final batch = subfolders.skip(i).take(batchSize);
          await Future.wait(
            batch.map(
              (sub) =>
                  scanFolderRecursive(mount, sub.path, sub.name, depth + 1),
            ),
          );
        }
      }
    }

    for (final src in sources) {
      if (isCancelled?.call() ?? false) break;
      final mount =
          _availableMounts.where((m) => m.id == src.mountId).firstOrNull ??
          StorageMount(
            id: src.mountId,
            name: src.mountName,
            kind: src.sourceKind,
            rootPath: src.path,
          );

      if (src.isArchive) {
        reportThrottledProgress('正在读取压缩包「${src.title}」曲目列表...', force: true);
        final archiveFile = FileEntry(
          name: src.title,
          path: src.path,
          size: src.size,
          modTime: '',
          isDir: false,
          isMp4: false,
          ext: '',
          mountId: src.mountId,
          sourceKind: src.sourceKind,
          pickcode115: src.pickcode115,
        );
        await inspectArchiveIfAudio(archiveFile);
      } else {
        final lowerTitle = src.title.toLowerCase();
        final lowerPath = src.path.toLowerCase();
        final dotIdx = lowerTitle.lastIndexOf('.');
        final titleExt =
            (dotIdx > 0 && dotIdx < lowerTitle.length - 1)
                ? lowerTitle.substring(dotIdx)
                : '';
        final potentialTrack = FileEntry(
          name: src.title,
          path: src.path,
          size: src.size,
          modTime: '',
          isDir: false,
          isMp4: titleExt == '.mp4',
          ext: titleExt,
          mountId: src.mountId,
          sourceKind: src.sourceKind,
          pickcode115: src.pickcode115,
        );
        if (potentialTrack.isAudio ||
            RegExp(
              r'\.(ape|wav|wave|flac|mp3|m4a|aac|ogg|opus|alac|aiff|aif|wma|dsf|dff|wv|tta)$',
            ).hasMatch(lowerPath)) {
          addTrackIfNew(potentialTrack);
        } else if (src.sourceKind == StorageSourceKind.cloud115 &&
            includeSubfolders &&
            customDirectoryLister == null) {
          final targetCid =
              (src.path.trim().isEmpty || src.path.trim() == '/')
                  ? '0'
                  : src.path.trim();
          reportThrottledProgress(
            '⚡ 正在通过 115 快速索引获取「${src.title}」曲目... (已发现 ${collectedTracks.length} 首)',
            force: true,
          );
          bool fast115Loaded = false;
          try {
            final max115Pages = ((maxTracks - collectedTracks.length) / 115)
                .ceil()
                .clamp(1, 15);
            final needArchives =
                includeArchives ||
                (archiveMatchKeywords != null &&
                    archiveMatchKeywords.isNotEmpty);
            final fastLists = await Future.wait<List<FileEntry>>([
              Local115DirectService.instance.list115FilesByTypeFast(
                cid: targetCid,
                fileType: 3, // Audio / Music category index
                mountId: mount.id,
                folderHintName: src.title,
                maxPages: max115Pages,
                maxItems: maxTracks - collectedTracks.length,
                fallbackServerApi: _boundAppState?.api,
              ),
              if (needArchives)
                Local115DirectService.instance.list115FilesByTypeFast(
                  cid: targetCid,
                  fileType: 5, // Archive category index
                  mountId: mount.id,
                  folderHintName: src.title,
                  maxPages: 2,
                  maxItems: 120,
                  fallbackServerApi: _boundAppState?.api,
                ),
            ]);
            fast115Loaded = true;
            final audioEntries = fastLists.first;
            if (audioEntries.isNotEmpty) {
              registerDirectoryContext(
                mounts: _availableMounts,
                directoryEntries: audioEntries,
              );
              for (final a in audioEntries) {
                if (collectedTracks.length >= maxTracks) break;
                if (a.isAudio) addTrackIfNew(a);
              }
            }
            if (needArchives && fastLists.length > 1) {
              for (final arc in fastLists[1]) {
                if (isCancelled?.call() ?? false) break;
                if (!arc.isStreamableMusicArchive) continue;
                final lowerArchive = '${arc.name} ${arc.path}'.toLowerCase();
                final shouldInspect =
                    includeArchives ||
                    (archiveMatchKeywords != null &&
                        archiveMatchKeywords.isNotEmpty &&
                        archiveMatchKeywords.any(lowerArchive.contains));
                if (shouldInspect) {
                  await inspectArchiveIfAudio(arc);
                }
              }
            }
          } catch (_) {}
          if (!fast115Loaded) {
            await scanFolderRecursive(mount, src.path, src.title, 0);
          }
        } else {
          await scanFolderRecursive(mount, src.path, src.title, 0);
        }
      }
    }

    return collectedTracks;
  }

  /// Splits a raw user query into normalized lowercase search keywords.
  static List<String> parseSearchKeywords(String rawQuery) {
    return rawQuery
        .split(RegExp(r'[\s,，;；、/|]+'))
        .map((s) => s.trim().toLowerCase())
        .where((s) => s.isNotEmpty)
        .toList();
  }

  /// Filters [tracks] by artist name or keywords (matching song title, parsed artist,
  /// filename, parent directory path, 115 ancestor folder name, or archive inner path).
  static List<FileEntry> filterTracksByArtistOrKeywords({
    required List<FileEntry> tracks,
    required String query,
    bool matchAllKeywords = false,
  }) {
    final keywords = parseSearchKeywords(query);
    if (keywords.isEmpty) return List<FileEntry>.of(tracks);

    final matched = <FileEntry>[];
    for (final track in tracks) {
      final meta = parseTrackMetadata(track);
      final folderChain115 =
          track.sourceKind == StorageSourceKind.cloud115
              ? Local115DirectService.instance.folderNameChainForCid(
                track.cid115,
              )
              : '';
      final haystack =
          [
            track.name,
            meta.title,
            meta.artist,
            track.path,
            folderChain115,
            track.archiveContainerName,
            track.archiveInnerPath,
          ].join(' ').toLowerCase();

      final isMatch =
          matchAllKeywords
              ? keywords.every((kw) => haystack.contains(kw))
              : keywords.any((kw) => haystack.contains(kw));
      if (isMatch) {
        matched.add(track);
      }
    }
    return matched;
  }

  /// Returns default search sources for global Quick Search when no explicit directory is chosen:
  /// prioritizes 115 entire drive (`cid='0'`) when logged in, custom AList mounts, saved music folders, and local cache.
  List<SavedMusicFolderItem> buildDefaultQuickSearchSources() {
    final out = <SavedMusicFolderItem>[];
    final seenKeys = <String>{};
    var coversFull115 = false;

    void addSource(SavedMusicFolderItem item) {
      if (item.sourceKind == StorageSourceKind.cloud115 &&
          coversFull115 &&
          !item.isArchive) {
        return;
      }
      if (seenKeys.add(item.uniqueKey)) {
        out.add(item);
        if (item.sourceKind == StorageSourceKind.cloud115 &&
            !item.isArchive &&
            (item.path.isEmpty || item.path == '0' || item.path == '/')) {
          coversFull115 = true;
        }
      }
    }

    if (Local115DirectService.instance.hasLocalCookie) {
      final mount115 =
          _availableMounts
              .where((m) => m.kind == StorageSourceKind.cloud115)
              .firstOrNull;
      addSource(
        SavedMusicFolderItem(
          mountId: mount115?.id ?? 'builtin_115',
          mountName: mount115?.name ?? '115 网盘直连',
          sourceKind: StorageSourceKind.cloud115,
          path: '0',
          title: '115 全盘',
        ),
      );
    }

    for (final fav in _savedMusicFolders) {
      addSource(fav);
    }

    for (final m in _availableMounts) {
      if (m.kind == StorageSourceKind.alist) {
        addSource(
          SavedMusicFolderItem(
            mountId: m.id,
            mountName: m.name,
            sourceKind: m.kind,
            path: m.rootPath,
            title: m.name,
          ),
        );
      }
    }

    final localMount =
        _availableMounts
            .where((m) => m.kind == StorageSourceKind.localCache)
            .firstOrNull;
    if (localMount != null) {
      addSource(
        SavedMusicFolderItem(
          mountId: localMount.id,
          mountName: localMount.name,
          sourceKind: StorageSourceKind.localCache,
          path: localMount.rootPath,
          title: localMount.name,
        ),
      );
    }

    return out;
  }

  /// Human-readable parent folder / mount label for displaying search results cleanly.
  String displayLocationForTrack(FileEntry track) {
    final mountLabel = mountNameFor(track);
    if (OpenMusicSourcesService.isOnlineTrack(track)) {
      final albumOrDesc = track.modTime.trim();
      return albumOrDesc.isNotEmpty ? '$mountLabel · $albumOrDesc' : mountLabel;
    }
    if (track.isInsideArchive) {
      return mountLabel;
    }
    if (track.sourceKind == StorageSourceKind.cloud115) {
      final folderChain = Local115DirectService.instance.folderNameChainForCid(
        track.cid115,
      );
      return folderChain.isNotEmpty ? '$mountLabel · $folderChain' : mountLabel;
    }
    final normPath = track.path.replaceAll('\\', '/');
    final slash = normPath.lastIndexOf('/');
    if (slash > 0) {
      final dirPart = normPath.substring(0, slash);
      final segs = dirPart.split('/').where((s) => s.isNotEmpty).toList();
      final tail =
          segs.length > 2
              ? segs.sublist(segs.length - 2).join('/')
              : segs.join('/');
      if (tail.isNotEmpty) {
        return '$mountLabel · $tail';
      }
    }
    return mountLabel;
  }

  /// Synchronous `<1ms` search over tracks already loaded in RAM (active queue, saved playlists,
  /// browsed directory contexts, and cached folder scans) so known songs appear on frame 1!
  List<FileEntry> searchInMemoryKnownTracks({
    required String query,
    List<SavedMusicFolderItem>? sources,
    bool matchAllKeywords = false,
    bool includeOnline = false,
  }) {
    final cleanQuery = query.trim();
    if (parseSearchKeywords(cleanQuery).isEmpty) return const [];

    bool matchesSourceScope(FileEntry t) {
      if (!includeOnline && OpenMusicSourcesService.isOnlineTrack(t)) {
        return false;
      }
      if (sources == null || sources.isEmpty) return true;
      for (final s in sources) {
        if (s.mountId != t.mountId) continue;
        if (t.sourceKind == StorageSourceKind.cloud115) {
          if (s.path.isEmpty ||
              s.path == '0' ||
              s.path == '/' ||
              t.cid115 == s.path ||
              t.archiveContainerPath == s.path) {
            return true;
          }
        } else {
          final normSrc = s.path.replaceAll('\\', '/');
          final normTrk = t.path.replaceAll('\\', '/');
          if (normSrc.isEmpty ||
              normSrc == '/' ||
              normTrk.startsWith(normSrc)) {
            return true;
          }
        }
      }
      return false;
    }

    final pool = <FileEntry>[];
    final seen = <String>{};
    void collect(Iterable<FileEntry> list) {
      for (final t in list) {
        if (!t.isAudio || !matchesSourceScope(t)) continue;
        final k =
            '${t.mountId}::${t.path}::${t.pickcode115}::${t.archiveInnerPath}';
        if (seen.add(k)) {
          pool.add(t);
        }
      }
    }

    collect(_queue);
    for (final pl in _savedPlaylists) {
      collect(pl.tracks);
    }
    for (final cached in _sourceTracksScanCache.values) {
      collect(cached.tracks);
    }
    for (final entries in _directoryContextByMountAndDir.values) {
      collect(entries);
    }
    if (pool.isEmpty) return const [];
    return filterTracksByArtistOrKeywords(
      tracks: pool,
      query: cleanQuery,
      matchAllKeywords: matchAllKeywords,
    );
  }

  /// Fast hybrid music search engine:
  /// - Emits instant in-memory hits + incremental `onPartialResults` as each source completes concurrently.
  /// - Uses 115's server-side inverted index (`/files/search` with `type=3` audio, 1st RTT ~150-250ms).
  /// - Uses AList's `/api/fs/search` (4s fast timeout, skips root crawl when unindexed in auto-all mode).
  /// - Supports `isCancelled` token + 2-minute query cache so rapid typing never piles up zombie searches.
  Future<List<FileEntry>> fastSearchMusicTracks({
    required String query,
    List<SavedMusicFolderItem>? sources,
    bool matchAllKeywords = false,
    bool includeSubfolders = true,
    bool deepScanArchives = false,
    bool forceRefresh = false,
    int max115SearchPages = 1,
    int max115FolderExpansions = 3,
    bool Function()? isCancelled,
    void Function(List<FileEntry> partialTracks)? onPartialResults,
    void Function(String statusText, int foundCount)? onProgress,
  }) async {
    final cleanQuery = query.trim();
    final keywords = parseSearchKeywords(cleanQuery);
    if (keywords.isEmpty) return const [];

    await refreshAvailableMounts(force: false);
    if (isCancelled?.call() ?? false) return const [];

    if (forceRefresh) {
      _sourceTracksScanCache.clear();
      _quickSearchResultCache.clear();
      Local115DirectService.instance.clear115SearchCache();
    }

    final isAutoAllMode = sources == null || sources.isEmpty;
    final effectiveSources =
        !isAutoAllMode ? sources : buildDefaultQuickSearchSources();

    final sourceSig = effectiveSources.map((s) => s.uniqueKey).join('|');
    final queryCacheKey =
        '${cleanQuery.toLowerCase()}::all=$matchAllKeywords::sub=$includeSubfolders::arc=$deepScanArchives::p=$max115SearchPages::f=$max115FolderExpansions::$sourceSig';
    if (!forceRefresh &&
        customDirectoryLister == null &&
        customMountSearcher == null) {
      final cachedHit = _quickSearchResultCache[queryCacheKey];
      if (cachedHit != null &&
          DateTime.now().difference(cachedHit.cachedAt) <
              const Duration(minutes: 2)) {
        return cachedHit.tracks;
      }
    }

    final candidateTracks = <FileEntry>[];
    final seenTrackKeys = <String>{};
    int lastEmittedCandidateCount = 0;
    int lastProgressUiMs = 0;

    void reportProgress(String statusText, {bool force = false}) {
      if (onProgress == null || (isCancelled?.call() ?? false)) return;
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      if (force || nowMs - lastProgressUiMs >= 160) {
        lastProgressUiMs = nowMs;
        onProgress(statusText, candidateTracks.length);
      }
    }

    void addCandidate(FileEntry track) {
      if (!track.isAudio) return;
      final key =
          '${track.mountId}::${track.path}::${track.pickcode115}::${track.archiveInnerPath}';
      if (seenTrackKeys.add(key)) {
        candidateTracks.add(track);
      }
    }

    void emitPartialIfUpdated() {
      if (onPartialResults == null ||
          (isCancelled?.call() ?? false) ||
          candidateTracks.length == lastEmittedCandidateCount) {
        return;
      }
      lastEmittedCandidateCount = candidateTracks.length;
      final partialMatched = filterTracksByArtistOrKeywords(
        tracks: candidateTracks,
        query: cleanQuery,
        matchAllKeywords: matchAllKeywords,
      );
      if (partialMatched.isNotEmpty && !(isCancelled?.call() ?? false)) {
        onPartialResults(partialMatched);
      }
    }

    // Seed with 0ms in-memory tracks (only when not running isolated unit mock hooks)
    if (customDirectoryLister == null && customMountSearcher == null) {
      final ramHits = searchInMemoryKnownTracks(
        query: cleanQuery,
        sources: sources,
        matchAllKeywords: matchAllKeywords,
      );
      for (final t in ramHits) {
        addCandidate(t);
      }
      emitPartialIfUpdated();
    }

    if (effectiveSources.isEmpty) {
      return filterTracksByArtistOrKeywords(
        tracks: candidateTracks,
        query: cleanQuery,
        matchAllKeywords: matchAllKeywords,
      );
    }

    Future<void> expandMatchedFolders(
      StorageMount mount,
      List<FileEntry> folders, {
      int maxFolders = 4,
      int maxDepth = 1,
      int max115Pages = 1,
    }) async {
      var frontier = folders.take(maxFolders).toList();
      final visitedFolderPaths = <String>{};
      for (
        var depth = 0;
        depth < maxDepth &&
            frontier.isNotEmpty &&
            !(isCancelled?.call() ?? false);
        depth++
      ) {
        final nextFrontier = <FileEntry>[];
        await Future.wait(
          frontier.map((dir) async {
            if (isCancelled?.call() ?? false) return;
            final dirPath =
                mount.kind == StorageSourceKind.cloud115
                    ? (dir.cid115.isNotEmpty ? dir.cid115 : dir.path)
                    : dir.path;
            if (dirPath.isEmpty || !visitedFolderPaths.add(dirPath)) return;
            try {
              final children =
                  mount.kind == StorageSourceKind.cloud115
                      ? (await Local115DirectService.instance.list115Directory(
                        cid: dirPath,
                        mountId: mount.id,
                        maxPages: max115Pages,
                        fallbackServerApi: _boundAppState?.api,
                      )).entries
                      : await listDirectoryForMount(mount, dirPath);
              if (children.isEmpty || (isCancelled?.call() ?? false)) return;
              registerDirectoryContext(
                mounts: _availableMounts,
                directoryEntries: children,
              );
              for (final child in children) {
                if (child.isAudio) {
                  addCandidate(child);
                } else if (child.isDir && nextFrontier.length < 6) {
                  nextFrontier.add(child);
                }
              }
            } catch (_) {}
          }),
        );
        emitPartialIfUpdated();
        frontier = nextFrontier;
      }
    }

    Future<void> expandMatchedArchives(List<FileEntry> archives) async {
      for (final arc in archives.take(3)) {
        if (isCancelled?.call() ?? false) break;
        reportProgress(
          '正在读取匹配压缩包「${arc.name}」曲目... (已找到 ${candidateTracks.length} 首)',
        );
        try {
          final inner = await CloudArchiveMusicService.instance
              .inspectArchiveEntries(
                archiveEntry: arc,
                endpointResolver: resolveEntryEndpoint,
              );
          if (inner.isNotEmpty) {
            registerDirectoryContext(
              mounts: _availableMounts,
              directoryEntries: inner,
            );
            for (final e in inner) {
              if (e.isAudio) addCandidate(e);
            }
            emitPartialIfUpdated();
          }
        } catch (_) {}
      }
    }

    final List<String> serverSearchTerms;
    if (matchAllKeywords && keywords.length > 1) {
      final sortedByLen = List<String>.of(keywords)
        ..sort((a, b) => b.length.compareTo(a.length));
      final fullPhrase = keywords.join(' ');
      serverSearchTerms =
          <String>{
            sortedByLen.first,
            if (fullPhrase.length <= 40) fullPhrase,
          }.toList();
    } else {
      serverSearchTerms = keywords.take(4).toList();
    }

    Future<void> searchSingleSource(SavedMusicFolderItem src) async {
      if (isCancelled?.call() ?? false) return;
      final mount =
          _availableMounts.where((m) => m.id == src.mountId).firstOrNull ??
          StorageMount(
            id: src.mountId,
            name: src.mountName,
            kind: src.sourceKind,
            rootPath: src.path,
          );

      // 0. Optional test hook for unit/widget testing native search path
      if (customMountSearcher != null && !src.isArchive && includeSubfolders) {
        reportProgress('正在快速检索「${mount.name} / ${src.title}」...');
        final matchedDirs = <FileEntry>[];
        final matchedArchives = <FileEntry>[];
        for (final term in serverSearchTerms) {
          if (isCancelled?.call() ?? false) return;
          final hits = await customMountSearcher!(mount, src.path, term);
          for (final h in hits) {
            if (h.isAudio) {
              addCandidate(h);
            } else if (h.isDir) {
              matchedDirs.add(h);
            } else if (h.isStreamableMusicArchive) {
              matchedArchives.add(h);
            }
          }
        }
        emitPartialIfUpdated();
        if (matchedDirs.isNotEmpty) {
          await expandMatchedFolders(
            mount,
            matchedDirs,
            maxFolders: 6,
            maxDepth: 2,
          );
        }
        if (matchedArchives.isNotEmpty) {
          await expandMatchedArchives(matchedArchives);
        }
        return;
      }

      // 1. Fast 115 Cloud Drive Server-Side Index Search (`webapi.115.com/files/search` + `type=3` subtree index)
      if (src.sourceKind == StorageSourceKind.cloud115 &&
          !src.isArchive &&
          customDirectoryLister == null) {
        final targetCid =
            (src.path.trim().isEmpty || src.path.trim() == '/')
                ? '0'
                : src.path.trim();
        if (targetCid != '0' && src.title.trim().isNotEmpty) {
          Local115DirectService.instance.registerKnownFolderName(
            targetCid,
            src.title,
          );
        }
        reportProgress('⚡ 正在通过 115 快速接口秒搜「${src.title}」...');
        bool used115Search = false;
        try {
          final matchedDirs = <FileEntry>[];
          final matchedArchives = <FileEntry>[];
          final seenDirCids = <String>{};
          final seenArchivePaths = <String>{};

          await Future.wait(
            serverSearchTerms.map((term) async {
              if (isCancelled?.call() ?? false) return;
              final results = await Future.wait<List<FileEntry>>([
                Local115DirectService.instance.search115Files(
                  keyword: term,
                  cid: targetCid,
                  mountId: mount.id,
                  fileType:
                      3, // 115 Audio/Music index (1 page = 115 songs in 1 single RTT!)
                  showFolders: false,
                  maxPages: max115SearchPages.clamp(1, 8),
                  forceRefresh: forceRefresh,
                  fallbackServerApi: _boundAppState?.api,
                ),
                if (includeSubfolders || deepScanArchives)
                  Local115DirectService.instance.search115Files(
                    keyword: term,
                    cid: targetCid,
                    mountId: mount.id,
                    fileType:
                        0, // Catch artist/album folders & archives in parallel
                    showFolders: includeSubfolders,
                    maxPages: 1,
                    forceRefresh: forceRefresh,
                    fallbackServerApi: _boundAppState?.api,
                  ),
              ]);
              for (final list in results) {
                for (final item in list) {
                  if (!includeSubfolders &&
                      targetCid != '0' &&
                      item.cid115 != targetCid) {
                    continue;
                  }
                  if (item.isAudio) {
                    addCandidate(item);
                  } else if (includeSubfolders &&
                      item.isDir &&
                      item.cid115 != targetCid &&
                      seenDirCids.add(item.cid115)) {
                    matchedDirs.add(item);
                  } else if (item.isStreamableMusicArchive &&
                      seenArchivePaths.add(item.path)) {
                    matchedArchives.add(item);
                  }
                }
              }
            }),
          );
          used115Search = true;
          emitPartialIfUpdated();

          // Expand matched 115 artist/album folders via 115's fast flat audio index (`type=3`),
          // so nested album tracks like `周杰伦/范特西/01.爱在西元前.flac` are fetched in 1 single RTT per folder!
          if (includeSubfolders &&
              matchedDirs.isNotEmpty &&
              max115FolderExpansions > 0 &&
              !(isCancelled?.call() ?? false)) {
            final targetDirs =
                matchedDirs.take(max115FolderExpansions).toList();
            reportProgress(
              '⚡ 正在通过 115 快速接口拉取匹配歌手/专辑目录 (${targetDirs.length} 个)...',
            );
            await Future.wait(
              targetDirs.map((dir) async {
                if (isCancelled?.call() ?? false) return;
                final dirCid =
                    dir.cid115.isNotEmpty ? dir.cid115 : dir.path.trim();
                if (dirCid.isEmpty || dirCid == '0') return;
                try {
                  final subAudio = await Local115DirectService.instance
                      .list115FilesByTypeFast(
                        cid: dirCid,
                        fileType: 3,
                        mountId: mount.id,
                        folderHintName: dir.name,
                        maxPages: max115SearchPages.clamp(1, 4),
                        maxItems: 600,
                        forceRefresh: forceRefresh,
                        fallbackServerApi: _boundAppState?.api,
                      );
                  if (subAudio.isEmpty || (isCancelled?.call() ?? false)) {
                    return;
                  }
                  registerDirectoryContext(
                    mounts: _availableMounts,
                    directoryEntries: subAudio,
                  );
                  for (final track in subAudio) {
                    if (track.isAudio) {
                      addCandidate(track);
                    }
                  }
                  emitPartialIfUpdated();
                } catch (_) {}
              }),
            );
          }
          if (deepScanArchives &&
              matchedArchives.isNotEmpty &&
              !(isCancelled?.call() ?? false)) {
            await expandMatchedArchives(matchedArchives);
          }
        } catch (e) {
          if (effectiveSources.length == 1 && e is ApiException) {
            rethrow;
          }
        }
        if (used115Search) {
          return;
        }
      }

      // 2. Fast AList / OpenList Server-Side Search (`/api/fs/search`)
      if (src.sourceKind == StorageSourceKind.alist &&
          !src.isArchive &&
          includeSubfolders &&
          customDirectoryLister == null &&
          !deepScanArchives) {
        reportProgress('⚡ 正在通过 AList 索引快速检索「${src.title}」...');
        bool alistIndexSupported = true;
        final matchedDirs = <FileEntry>[];
        for (final term in serverSearchTerms) {
          if (isCancelled?.call() ?? false) return;
          final hits = await RemoteStorageService.instance.searchAlistFiles(
            mount,
            keyword: term,
            parentPath: src.path,
            maxPages: 1,
            forceRefresh: forceRefresh,
          );
          if (hits == null) {
            alistIndexSupported = false;
            break;
          }
          for (final item in hits) {
            if (item.isAudio) {
              addCandidate(item);
            } else if (item.isDir) {
              matchedDirs.add(item);
            }
          }
        }
        if (alistIndexSupported) {
          emitPartialIfUpdated();
          if (matchedDirs.isNotEmpty && !(isCancelled?.call() ?? false)) {
            await expandMatchedFolders(
              mount,
              matchedDirs,
              maxFolders: 3,
              maxDepth: 1,
            );
          }
          return;
        }
        // CRITICAL: In auto-all mode, NEVER recursively crawl an entire unindexed AList root ('/')!
        final normAlistPath = src.path.trim();
        if (isAutoAllMode &&
            (normAlistPath.isEmpty ||
                normAlistPath == '/' ||
                normAlistPath == mount.rootPath)) {
          return;
        }
      }

      // 3. Fallback / Local / WebDAV / SMB / Server: Bounded concurrent scan + 3-minute track cache
      final cacheKey =
          '${src.uniqueKey}::sub=$includeSubfolders::arc=$deepScanArchives';
      final now = DateTime.now();
      final cached =
          (customDirectoryLister == null && !forceRefresh)
              ? _sourceTracksScanCache[cacheKey]
              : null;
      if (cached != null &&
          now.difference(cached.cachedAt) < const Duration(minutes: 3)) {
        for (final t in cached.tracks) {
          addCandidate(t);
        }
        emitPartialIfUpdated();
        return;
      }

      final scanned = await collectTracksFromSources(
        sources: [src],
        includeSubfolders: includeSubfolders,
        includeArchives: deepScanArchives,
        archiveMatchKeywords: deepScanArchives ? keywords : null,
        maxDepth: customDirectoryLister != null ? 5 : 2,
        maxTracks: customDirectoryLister != null ? 3000 : 600,
        maxVisitedDirs: customDirectoryLister != null ? 400 : 20,
        musicFastScan: true,
        isCancelled: isCancelled,
        onProgress: onProgress,
      );
      if (customDirectoryLister == null &&
          !deepScanArchives &&
          !(isCancelled?.call() ?? false)) {
        _sourceTracksScanCache[cacheKey] = (cachedAt: now, tracks: scanned);
      }
      for (final t in scanned) {
        addCandidate(t);
      }
      emitPartialIfUpdated();
    }

    // Run all active sources concurrently so slow mounts never block fast mounts!
    await Future.wait(effectiveSources.map(searchSingleSource));

    if (isCancelled?.call() ?? false) return const [];

    final finalMatched = filterTracksByArtistOrKeywords(
      tracks: candidateTracks,
      query: cleanQuery,
      matchAllKeywords: matchAllKeywords,
    );

    if (customDirectoryLister == null && customMountSearcher == null) {
      if (_quickSearchResultCache.length >= 40) {
        _quickSearchResultCache.remove(_quickSearchResultCache.keys.first);
      }
      _quickSearchResultCache[queryCacheKey] = (
        cachedAt: DateTime.now(),
        tracks: List<FileEntry>.unmodifiable(finalMatched),
      );
    }
    return finalMatched;
  }

  /// Loads [tracks] from search results into the active playback queue and starts playing [startIndex] immediately.
  Future<void> playSearchResults({
    required List<FileEntry> tracks,
    int startIndex = 0,
    bool shuffle = false,
  }) async {
    if (tracks.isEmpty) return;
    await _initialLoad;
    final ordered = List<FileEntry>.of(tracks);
    final safeStart = startIndex.clamp(0, ordered.length - 1);
    if (shuffle && ordered.length > 1) {
      _playMode = 'shuffle';
      final firstTrack = ordered.removeAt(safeStart);
      ordered.shuffle(math.Random());
      ordered.insert(0, firstTrack);
      _queue = ordered;
      _currentIndex = 0;
    } else {
      if (_playMode == 'shuffle') {
        _playMode = 'repeatAll';
      }
      _queue = ordered;
      _currentIndex = safeStart;
    }
    unawaited(_syncActivePlaylist());
    notifyListeners();
    await _openCurrentTrack(forceRefreshUrl: _needsFreshOpenAfterBackground);
  }

  /// Searches specified directories [sources] for songs matching [query] (artist name or keywords)
  /// using native fast search (`115 /files/search`, `AList /api/fs/search`, or concurrent scan),
  /// and creates a new [SavedMusicPlaylist] from the matched songs.
  Future<SavedMusicPlaylist?> searchSourcesAndCreatePlaylist({
    required List<SavedMusicFolderItem> sources,
    required String query,
    String? playlistName,
    bool matchAllKeywords = false,
    bool includeSubfolders = true,
    bool includeArchives = false,
    bool switchToPlaylist = true,
    bool autoPlay = false,
    bool shuffle = false,
    void Function(String statusText, int foundCount)? onProgress,
  }) async {
    final matched = await fastSearchMusicTracks(
      sources: sources,
      query: query,
      matchAllKeywords: matchAllKeywords,
      includeSubfolders: includeSubfolders,
      deepScanArchives: includeArchives,
      max115SearchPages: 4,
      max115FolderExpansions: 8,
      onProgress: onProgress,
    );
    if (matched.isEmpty) return null;

    final cleanQuery = query.trim();
    final targetName =
        (playlistName != null && playlistName.trim().isNotEmpty)
            ? playlistName.trim()
            : (cleanQuery.isNotEmpty ? cleanQuery : '目录精选歌单');

    return await createPlaylistWithTracks(
      name: targetName,
      tracks: matched,
      sources: sources,
      switchToPlaylist: switchToPlaylist,
      autoPlay: autoPlay,
      shuffle: shuffle,
    );
  }

  /// Analyzes [tracks] using the configured AI model (OpenAI / DeepSeek / Qwen / Gemini / Claude)
  /// and categorizes them into themed playlists.
  Future<List<AiMusicCategoryDraft>> analyzeTracksWithAi({
    required List<FileEntry> tracks,
    String dimension = 'auto',
    String customInstruction = '',
    String? apiKeyOverride,
    String? providerOverride,
    String? baseUrlOverride,
    String? modelOverride,
  }) async {
    if (tracks.isEmpty) return const [];

    final dimensionPrompt = switch (dimension) {
      'artist' =>
        '按【歌手 / 艺术家】分类：识别歌曲的演唱者或乐队，为每位主要歌手建立专属播放列表（例如：“周杰伦 精选”、“陈奕迅 精选”等）。',
      'genre' =>
        '按【音乐曲风 / 流派】分类：根据歌名、歌手风格与目录信息，划分为如“华语流行”、“摇滚热曲”、“民谣治愈”、“古风国风”、“电子动感”、“说唱 R&B”、“纯音乐 / 原声”等播放列表。',
      'mood' =>
        '按【情感 / 心情 / 听歌场景】分类：划分为如“深夜抒情治愈”、“运动燃曲 / 动感节奏”、“驾车兜风精选”、“怀旧伤感经典”、“轻松工作学习”等播放列表。',
      'language' =>
        '按【语种 / 地区】分类：划分为如“华语国语精选”、“粤语经典金曲”、“欧美英文流行”、“日韩音乐精选”等播放列表。',
      'era' => '按【年代 / 时期】分类：划分为如“80/90年代经典老歌”、“00年代黄金华语”、“近年流行热歌”等播放列表。',
      _ => '【AI 综合智能归类】：综合分析曲库的歌手、曲风、语种、心情与目录特征，自动划分为 2 到 8 个主题鲜明、最合理的精品播放列表。',
    };

    final maxPromptTracks = math.min(tracks.length, 450);
    final trackLines = <String>[];
    for (int i = 0; i < maxPromptTracks; i++) {
      final t = tracks[i];
      final meta = parseTrackMetadata(t);
      final rawPath =
          t.archiveInnerPath.isNotEmpty ? t.archiveInnerPath : t.path;
      final segments =
          rawPath.split(RegExp(r'[/\\]')).where((s) => s.isNotEmpty).toList();
      final folderHint =
          segments.length >= 2
              ? segments
                  .sublist(
                    math.max(0, segments.length - 3),
                    segments.length - 1,
                  )
                  .join('/')
              : '';
      final artistPart = meta.artist.isNotEmpty ? '${meta.artist} - ' : '';
      final folderPart = folderHint.isNotEmpty ? ' [目录:$folderHint]' : '';
      trackLines.add('$i|$artistPart${meta.title}$folderPart');
    }

    const systemPrompt =
        '你是一位专业的数字音乐库整理与歌单策展 AI 助手。请严格只输出合法的 JSON 对象，不要包含任何额外的解释文字。';
    final userPrompt =
        StringBuffer()
          ..writeln('请对以下音乐目录中的 $maxPromptTracks 首歌曲进行分析并归类生成播放列表。')
          ..writeln('分类要求：$dimensionPrompt')
          ..writeln(
            customInstruction.trim().isNotEmpty
                ? '用户补充分类要求：${customInstruction.trim()}'
                : '',
          )
          ..writeln('请严格按照以下 JSON 格式返回结果（track_ids 为歌曲对应的数字序号数组）：')
          ..writeln(
            '{"playlists":[{"name":"播放列表名称","description":"分类简短说明","track_ids":[0,1,2]}]}',
          )
          ..writeln('\n待分析歌曲列表（格式：序号|歌手 - 歌名 [目录]）：')
          ..writeln(trackLines.join('\n'));

    String rawResponse;
    if (customAiCompletionHandler != null) {
      rawResponse = await customAiCompletionHandler!(userPrompt.toString());
    } else {
      rawResponse = await _requestAiChatCompletion(
        systemPrompt: systemPrompt,
        userPrompt: userPrompt.toString(),
        apiKeyOverride: apiKeyOverride,
        providerOverride: providerOverride,
        baseUrlOverride: baseUrlOverride,
        modelOverride: modelOverride,
      );
    }

    final parsed = parseAiCategorizationJson(rawResponse, tracks);
    if (parsed.isEmpty) {
      throw Exception('AI 返回的分类结果为空或格式无法解析');
    }
    return parsed;
  }

  /// Scans [sources], analyzes the discovered songs with AI according to [dimension]
  /// and [customInstruction], and creates a [SavedMusicPlaylist] for each AI category.
  Future<List<SavedMusicPlaylist>> analyzeSourcesAndCreatePlaylistsWithAi({
    required List<SavedMusicFolderItem> sources,
    String dimension = 'auto',
    String customInstruction = '',
    bool includeSubfolders = true,
    bool includeArchives = true,
    bool switchToFirstPlaylist = true,
    void Function(String statusText, int foundCount)? onProgress,
  }) async {
    final allTracks = await collectTracksFromSources(
      sources: sources,
      includeSubfolders: includeSubfolders,
      includeArchives: includeArchives,
      onProgress: onProgress,
    );
    if (allTracks.isEmpty) return const [];

    onProgress?.call(
      '已扫描 ${allTracks.length} 首歌曲，正在请求 AI 智能分类...',
      allTracks.length,
    );
    final drafts = await analyzeTracksWithAi(
      tracks: allTracks,
      dimension: dimension,
      customInstruction: customInstruction,
    );

    final created = <SavedMusicPlaylist>[];
    for (int i = 0; i < drafts.length; i++) {
      final draft = drafts[i];
      if (draft.tracks.isEmpty) continue;
      final pl = await createPlaylistWithTracks(
        name: draft.name,
        tracks: draft.tracks,
        sources: sources,
        switchToPlaylist: switchToFirstPlaylist && created.isEmpty,
        autoPlay: false,
      );
      created.add(pl);
    }
    return created;
  }

  Future<String> _requestAiChatCompletion({
    required String systemPrompt,
    required String userPrompt,
    String? apiKeyOverride,
    String? providerOverride,
    String? baseUrlOverride,
    String? modelOverride,
  }) async {
    final state = _boundAppState;
    final apiKey = (apiKeyOverride ?? state?.aiApiKey ?? '').trim();
    if (apiKey.isEmpty) {
      throw Exception('未配置 AI API Key，请先在设置或弹窗中填入 AI API Key');
    }

    final rawProvider =
        (providerOverride ?? state?.effectiveAiProvider ?? 'openai')
            .trim()
            .toLowerCase();
    final provider =
        apiKey.startsWith('AIza')
            ? 'gemini'
            : (apiKey.startsWith('sk-ant-') ? 'claude' : rawProvider);

    final baseUrl =
        (baseUrlOverride != null && baseUrlOverride.trim().isNotEmpty)
            ? baseUrlOverride.trim().replaceAll(RegExp(r'/+$'), '')
            : (state?.effectiveAiBaseUrl ?? 'https://api.openai.com/v1');

    final model =
        (modelOverride != null && modelOverride.trim().isNotEmpty)
            ? modelOverride.trim()
            : (state?.effectiveAiModel ?? 'gpt-4o-mini');

    final client =
        HttpClient()..connectionTimeout = const Duration(seconds: 20);
    if (state != null) {
      client.findProxy = (Uri u) => state.api.buildProxyDirectiveForUri(u);
    }

    try {
      late final Uri uri;
      late final Map<String, String> headers;
      late final Map<String, dynamic> bodyMap;

      if (provider == 'gemini') {
        final cleanBase =
            baseUrl.contains('generativelanguage.googleapis.com')
                ? baseUrl
                : 'https://generativelanguage.googleapis.com/v1beta';
        uri = Uri.parse(
          '$cleanBase/models/$model:generateContent?key=${Uri.encodeQueryComponent(apiKey)}',
        );
        headers = {'Content-Type': 'application/json'};
        bodyMap = {
          'contents': [
            {
              'parts': [
                {'text': '$systemPrompt\n\n$userPrompt'},
              ],
            },
          ],
          'generationConfig': {
            'temperature': 0.2,
            'responseMimeType': 'application/json',
          },
        };
      } else if (provider == 'claude') {
        final endpoint =
            baseUrl.endsWith('/messages') ? baseUrl : '$baseUrl/messages';
        uri = Uri.parse(endpoint);
        headers = {
          'Content-Type': 'application/json',
          'x-api-key': apiKey,
          'anthropic-version': '2023-06-01',
        };
        bodyMap = {
          'model': model,
          'max_tokens': 4096,
          'temperature': 0.2,
          'system': systemPrompt,
          'messages': [
            {'role': 'user', 'content': userPrompt},
          ],
        };
      } else {
        final endpoint =
            baseUrl.endsWith('/chat/completions')
                ? baseUrl
                : '$baseUrl/chat/completions';
        uri = Uri.parse(endpoint);
        headers = {
          'Content-Type': 'application/json',
          'Authorization': 'Bearer $apiKey',
        };
        bodyMap = {
          'model': model,
          'temperature': 0.2,
          'messages': [
            {'role': 'system', 'content': systemPrompt},
            {'role': 'user', 'content': userPrompt},
          ],
        };
      }

      final req = await client
          .postUrl(uri)
          .timeout(const Duration(seconds: 30));
      headers.forEach((k, v) => req.headers.set(k, v));
      final payloadBytes = utf8.encode(jsonEncode(bodyMap));
      req.contentLength = payloadBytes.length;
      req.add(payloadBytes);

      final resp = await req.close().timeout(const Duration(seconds: 60));
      final respBody = await utf8.decoder.bind(resp).join();
      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        throw Exception('AI 接口返回错误 (HTTP ${resp.statusCode}): $respBody');
      }

      final decoded = jsonDecode(respBody);
      if (decoded is Map<String, dynamic>) {
        if (provider == 'gemini') {
          final candidates = decoded['candidates'];
          if (candidates is List && candidates.isNotEmpty) {
            final content = candidates.first['content'];
            final parts = content is Map ? content['parts'] : null;
            if (parts is List && parts.isNotEmpty) {
              return (parts.first['text'] ?? '').toString();
            }
          }
        } else if (provider == 'claude') {
          final content = decoded['content'];
          if (content is List && content.isNotEmpty) {
            return (content.first['text'] ?? '').toString();
          }
        } else {
          final choices = decoded['choices'];
          if (choices is List && choices.isNotEmpty) {
            final msg = choices.first['message'];
            if (msg is Map) {
              return (msg['content'] ?? '').toString();
            }
          }
        }
      }
      return respBody;
    } finally {
      client.close(force: true);
    }
  }

  /// Parses an AI JSON categorization response and maps track IDs / names back to [sourceTracks].
  static List<AiMusicCategoryDraft> parseAiCategorizationJson(
    String rawResponse,
    List<FileEntry> sourceTracks,
  ) {
    if (rawResponse.trim().isEmpty || sourceTracks.isEmpty) return const [];

    String cleaned = rawResponse.trim();
    final fenceMatch = RegExp(
      r'```(?:json)?\s*([\s\S]*?)```',
    ).firstMatch(cleaned);
    if (fenceMatch != null) {
      cleaned = fenceMatch.group(1)!.trim();
    } else {
      final firstBrace = cleaned.indexOf('{');
      final lastBrace = cleaned.lastIndexOf('}');
      final firstBracket = cleaned.indexOf('[');
      final lastBracket = cleaned.lastIndexOf(']');
      if (firstBrace >= 0 &&
          lastBrace > firstBrace &&
          (firstBracket < 0 || firstBrace < firstBracket)) {
        cleaned = cleaned.substring(firstBrace, lastBrace + 1);
      } else if (firstBracket >= 0 && lastBracket > firstBracket) {
        cleaned = cleaned.substring(firstBracket, lastBracket + 1);
      }
    }

    dynamic decoded;
    try {
      decoded = jsonDecode(cleaned);
    } catch (_) {
      return const [];
    }

    List<dynamic> rawList = const [];
    if (decoded is List) {
      rawList = decoded;
    } else if (decoded is Map) {
      final candidates =
          decoded['playlists'] ?? decoded['categories'] ?? decoded['groups'];
      if (candidates is List) {
        rawList = candidates;
      }
    }

    final results = <AiMusicCategoryDraft>[];
    for (final item in rawList) {
      if (item is! Map) continue;
      final name =
          (item['name'] ?? item['title'] ?? item['category'] ?? '')
              .toString()
              .trim();
      if (name.isEmpty) continue;
      final desc =
          (item['description'] ?? item['reason'] ?? '').toString().trim();
      final rawIds =
          item['track_ids'] ??
          item['tracks'] ??
          item['ids'] ??
          item['indices'] ??
          item['songs'];
      if (rawIds is! List) continue;

      final categoryTracks = <FileEntry>[];
      final seenIndices = <int>{};

      for (final idItem in rawIds) {
        int? idx;
        if (idItem is int) {
          idx = idItem;
        } else if (idItem is num) {
          idx = idItem.toInt();
        } else if (idItem is String) {
          idx = int.tryParse(idItem.trim());
          if (idx == null) {
            final lower = idItem.trim().toLowerCase();
            final foundIdx = sourceTracks.indexWhere(
              (t) =>
                  t.name.toLowerCase().contains(lower) ||
                  parseTrackMetadata(t).title.toLowerCase().contains(lower),
            );
            if (foundIdx >= 0) idx = foundIdx;
          }
        }
        if (idx != null &&
            idx >= 0 &&
            idx < sourceTracks.length &&
            seenIndices.add(idx)) {
          categoryTracks.add(sourceTracks[idx]);
        }
      }

      if (categoryTracks.isNotEmpty) {
        results.add(
          AiMusicCategoryDraft(
            name: name,
            description: desc,
            tracks: categoryTracks,
          ),
        );
      }
    }

    return results;
  }

  /// Recursively scans selected folders and/or `.zip`/`.tar` archives across 115, AList, WebDAV, Server, and Local Cache,
  /// collects all audio files (including tracks inside `.zip` / `.tar` archives!), and plays them (in shuffle mode by default!).
  Future<int> scanAndPlayFoldersOrArchives({
    required List<SavedMusicFolderItem> sources,
    bool shuffle = true,
    bool includeSubfolders = true,
    bool includeArchives = true,
  }) async {
    if (sources.isEmpty) return 0;
    _isAppExiting = false;
    final scan = ++_scanSeq;
    await refreshAvailableMounts();
    if (scan != _scanSeq) return 0;

    _isScanningFolders = true;
    _scanningStatusText = '正在扫描所选目录与压缩包中的音乐...';
    _errorText = '';
    notifyListeners();

    final collectedTracks = <FileEntry>[];
    final visitedKeys = <String>{};

    try {
      Future<void> scanFolderRecursive(
        StorageMount mount,
        String folderPath,
        String folderTitle,
        int depth,
      ) async {
        final key = '${mount.id}::$folderPath';
        if (scan != _scanSeq || visitedKeys.contains(key)) return;
        visitedKeys.add(key);

        _scanningStatusText =
            '正在扫描「${mount.name} / $folderTitle」... (已发现 ${collectedTracks.length} 首)';
        notifyListeners();

        List<FileEntry> entries = const [];
        try {
          entries = await listDirectoryForMount(mount, folderPath);
        } catch (_) {
          return;
        }
        if (scan != _scanSeq || entries.isEmpty) return;

        registerDirectoryContext(
          mounts: _availableMounts,
          directoryEntries: entries,
        );

        final subfolders = <FileEntry>[];
        for (final e in entries) {
          if (scan != _scanSeq) return;
          if (e.isDir) {
            subfolders.add(e);
          } else if (e.isAudio) {
            collectedTracks.add(e);
          } else if (includeArchives && e.isStreamableMusicArchive) {
            _scanningStatusText =
                '正在解析压缩包「${e.name}」内的音乐... (已发现 ${collectedTracks.length} 首)';
            notifyListeners();
            try {
              final archiveEntries = await CloudArchiveMusicService.instance
                  .inspectArchiveEntries(
                    archiveEntry: e,
                    endpointResolver: resolveEntryEndpoint,
                  );
              if (archiveEntries.isNotEmpty) {
                registerDirectoryContext(
                  mounts: _availableMounts,
                  directoryEntries: archiveEntries,
                );
                for (final inner in archiveEntries) {
                  if (inner.isAudio) {
                    collectedTracks.add(inner);
                  }
                }
              }
            } catch (_) {}
          }
        }

        if (includeSubfolders &&
            depth < 5 &&
            subfolders.isNotEmpty &&
            collectedTracks.length < 3000) {
          for (final sub in subfolders) {
            if (collectedTracks.length >= 3000) break;
            await scanFolderRecursive(mount, sub.path, sub.name, depth + 1);
          }
        }
      }

      for (final src in sources) {
        if (scan != _scanSeq) return 0;
        final mount =
            _availableMounts.where((m) => m.id == src.mountId).firstOrNull ??
            StorageMount(
              id: src.mountId,
              name: src.mountName,
              kind: src.sourceKind,
              rootPath: src.path,
            );

        if (src.isArchive) {
          _scanningStatusText = '正在读取压缩包「${src.title}」曲目列表...';
          notifyListeners();
          final archiveFile = FileEntry(
            name: src.title,
            path: src.path,
            size: src.size,
            modTime: '',
            isDir: false,
            isMp4: false,
            ext: '',
            mountId: src.mountId,
            sourceKind: src.sourceKind,
            pickcode115: src.pickcode115,
          );
          try {
            final archiveEntries = await CloudArchiveMusicService.instance
                .inspectArchiveEntries(
                  archiveEntry: archiveFile,
                  endpointResolver: resolveEntryEndpoint,
                );
            if (archiveEntries.isNotEmpty) {
              registerDirectoryContext(
                mounts: _availableMounts,
                directoryEntries: archiveEntries,
              );
              collectedTracks.addAll(archiveEntries.where((e) => e.isAudio));
            }
          } catch (_) {}
        } else {
          final lowerTitle = src.title.toLowerCase();
          final lowerPath = src.path.toLowerCase();
          final dotIdx = lowerTitle.lastIndexOf('.');
          final titleExt =
              (dotIdx > 0 && dotIdx < lowerTitle.length - 1)
                  ? lowerTitle.substring(dotIdx)
                  : '';
          final potentialTrack = FileEntry(
            name: src.title,
            path: src.path,
            size: src.size,
            modTime: '',
            isDir: false,
            isMp4: titleExt == '.mp4',
            ext: titleExt,
            mountId: src.mountId,
            sourceKind: src.sourceKind,
            pickcode115: src.pickcode115,
          );
          if (potentialTrack.isAudio ||
              RegExp(
                r'\.(ape|wav|wave|flac|mp3|m4a|aac|ogg|opus|alac|aiff|aif|wma|dsf|dff|wv|tta)$',
              ).hasMatch(lowerPath)) {
            collectedTracks.add(potentialTrack);
          } else {
            await scanFolderRecursive(mount, src.path, src.title, 0);
          }
        }
      }

      if (scan != _scanSeq) return 0;
      _isScanningFolders = false;
      _scanningStatusText = '';

      if (collectedTracks.isEmpty) {
        _errorText = '所选文件夹或压缩包内未找到可播放的音乐文件';
        notifyListeners();
        return 0;
      }

      if (shuffle) {
        _playMode = 'shuffle';
        collectedTracks.shuffle(math.Random());
      } else if (_playMode == 'shuffle') {
        _playMode = 'repeatAll';
      }

      _queue = collectedTracks;
      _currentIndex = 0;
      _currentQueueSources = List<SavedMusicFolderItem>.from(sources);
      unawaited(_syncActivePlaylist());
      notifyListeners();
      await _openCurrentTrack();
      return collectedTracks.length;
    } catch (e) {
      if (scan != _scanSeq) return 0;
      _isScanningFolders = false;
      _scanningStatusText = '';
      _errorText = '扫描音乐目录失败：$e';
      notifyListeners();
      return 0;
    }
  }

  /// Directly inspects a `.zip` / `.cbz` / `.tar` archive and plays its inner audio files!
  Future<int> playArchiveMusic({
    required FileEntry archiveEntry,
    bool shuffle = false,
    FileEntry? startWithInnerTrack,
    List<StorageMount>? mounts,
  }) async {
    _isAppExiting = false;
    await _initialLoad;
    final scan = ++_scanSeq;
    if (mounts != null && mounts.isNotEmpty) {
      for (final m in mounts) {
        _mountNameById[m.id] = m.name;
      }
    }
    _isScanningFolders = true;
    _scanningStatusText = '正在读取压缩包「${archiveEntry.name}」内的音乐列表...';
    _errorText = '';
    notifyListeners();

    try {
      final allInner = await CloudArchiveMusicService.instance
          .inspectArchiveEntries(
            archiveEntry: archiveEntry,
            endpointResolver: resolveEntryEndpoint,
          );
      if (scan != _scanSeq) return 0;
      _isScanningFolders = false;
      _scanningStatusText = '';

      final audioTracks = allInner.where((e) => e.isAudio).toList();
      if (audioTracks.isEmpty) {
        _errorText = '压缩包「${archiveEntry.name}」内未发现支持的音频文件';
        notifyListeners();
        return 0;
      }

      registerDirectoryContext(
        mounts: _availableMounts,
        directoryEntries: allInner,
      );

      if (shuffle) {
        _playMode = 'shuffle';
        audioTracks.shuffle(math.Random());
        _queue = audioTracks;
        _currentIndex = 0;
      } else {
        _queue = audioTracks;
        if (startWithInnerTrack != null) {
          final idx = _queue.indexWhere(
            (e) => e.path == startWithInnerTrack.path,
          );
          _currentIndex = idx >= 0 ? idx : 0;
        } else {
          _currentIndex = 0;
        }
      }
      _currentQueueSources = [
        SavedMusicFolderItem(
          mountId: archiveEntry.mountId,
          mountName: mountNameFor(archiveEntry),
          sourceKind: archiveEntry.sourceKind,
          path: archiveEntry.path,
          title: archiveEntry.name,
          isArchive: true,
          size: archiveEntry.size,
          pickcode115: archiveEntry.pickcode115,
        ),
      ];
      unawaited(_syncActivePlaylist());
      notifyListeners();
      await _openCurrentTrack();
      return audioTracks.length;
    } catch (e) {
      if (scan != _scanSeq) return 0;
      _isScanningFolders = false;
      _scanningStatusText = '';
      _errorText = '解析压缩包音乐失败：$e';
      notifyListeners();
      return 0;
    }
  }

  int get activeLyricIndex {
    if (_lyrics.isEmpty) return -1;
    final posMs = _position.inMilliseconds + 180;
    int idx = -1;
    for (int i = 0; i < _lyrics.length; i++) {
      if (_lyrics[i].timestamp.inMilliseconds <= posMs) {
        idx = i;
      } else {
        break;
      }
    }
    return idx;
  }

  String get currentLyricLineText {
    final idx = activeLyricIndex;
    if (idx >= 0 && idx < _lyrics.length) {
      return _lyrics[idx].text;
    }
    return '';
  }

  static final Map<String, ({String title, String artist, String qualityTag})>
  _trackMetaCache = {};
  static final RegExp _leadingTrackNumPattern = RegExp(
    r'^\s*(\[\d+\]|\(\d+\)|\d{1,4}[\.\-_、\s]+)\s*',
  );
  static final RegExp _qualitySuffixPattern = RegExp(
    r'\s*(\[(?:FLAC|APE|WAV|MP3|AAC|ALAC|DSD|Hi-Res|24bit|16bit|320K|无损|母带)[^\]]*\]|\((?:FLAC|APE|WAV|MP3|AAC|ALAC|DSD|Hi-Res|24bit|16bit|320K|无损|母带)[^\)]*\))\s*$',
    caseSensitive: false,
  );

  static int _looksMoreLikeSongTitle(String text) {
    int score = 0;
    if (text.contains('《') ||
        text.contains('》') ||
        text.contains('「') ||
        text.contains('」')) {
      score += 4;
    }
    final lower = text.toLowerCase();
    const titleKeywords = [
      'live',
      'remix',
      'ver.',
      'version',
      'ost',
      '伴奏',
      '纯音乐',
      '主题曲',
      '片尾曲',
      '插曲',
      '推广曲',
      '概念曲',
      '合唱',
      '独唱',
      '钢琴版',
      '吉他版',
      'acoustic',
      'instrumental',
      'cover',
      '翻唱',
    ];
    for (final kw in titleKeywords) {
      if (lower.contains(kw)) score += 2;
    }
    if ((text.contains('(') && text.contains(')')) ||
        (text.contains('（') && text.contains('）'))) {
      score += 1;
    }
    return score;
  }

  static ({String title, String artist, String qualityTag}) parseTrackMetadata(
    FileEntry entry, {
    String fallbackArtist = '',
  }) {
    final cacheKey =
        '${entry.mountId}::${entry.path}::${entry.size}::$fallbackArtist';
    final cached = _trackMetaCache[cacheKey];
    if (cached != null) return cached;

    String base = entry.name;
    final dot = base.lastIndexOf('.');
    if (dot > 0) {
      base = base.substring(0, dot);
    }
    base = base.replaceFirst(_leadingTrackNumPattern, '');
    base = base.replaceFirst(_qualitySuffixPattern, '').trim();

    String artist =
        entry.isInsideArchive && fallbackArtist.isEmpty
            ? entry.archiveContainerName
            : fallbackArtist;
    String title = base;

    final openBook = base.indexOf('《');
    final closeBook = base.indexOf('》');
    if (openBook >= 0 && closeBook > openBook + 1) {
      final inside = base.substring(openBook + 1, closeBook).trim();
      final before = base
          .substring(0, openBook)
          .replaceAll(RegExp(r'^[\s\-–—_·:]+|[\s\-–—_·:]+$'), '');
      final after = base
          .substring(closeBook + 1)
          .replaceAll(RegExp(r'^[\s\-–—_·:]+|[\s\-–—_·:]+$'), '');
      if (inside.isNotEmpty) {
        title = inside;
        if (before.isNotEmpty) {
          artist = before;
        } else if (after.isNotEmpty) {
          artist = after;
        }
      }
    } else {
      String leftPart = '';
      String rightPart = '';
      for (final sep in const [' - ', ' – ', ' — ', ' _ ']) {
        final idx = base.indexOf(sep);
        if (idx > 0 && idx < base.length - sep.length) {
          leftPart = base.substring(0, idx).trim();
          rightPart = base.substring(idx + sep.length).trim();
          break;
        }
      }
      if (leftPart.isEmpty) {
        final altDash = base.indexOf('-');
        if (altDash > 0 && altDash < base.length - 1) {
          leftPart = base.substring(0, altDash).trim();
          rightPart = base.substring(altDash + 1).trim();
        }
      }
      if (leftPart.isNotEmpty && rightPart.isNotEmpty) {
        final cleanedRight =
            rightPart.replaceFirst(_leadingTrackNumPattern, '').trim();
        if (cleanedRight.isNotEmpty) {
          rightPart = cleanedRight;
        }
        final leftScore = _looksMoreLikeSongTitle(leftPart);
        final rightScore = _looksMoreLikeSongTitle(rightPart);
        if (leftScore > rightScore) {
          title = leftPart;
          artist = rightPart;
        } else {
          artist = leftPart;
          title = rightPart;
        }
      }
    }

    if (artist.isEmpty || artist == fallbackArtist) {
      String rawParent = '';
      if (entry.isInsideArchive) {
        final slash = entry.archiveInnerPath.lastIndexOf('/');
        if (slash > 0) {
          final dirPart = entry.archiveInnerPath.substring(0, slash);
          rawParent = dirPart.split('/').last;
        } else if (entry.archiveContainerName.isNotEmpty) {
          final cDot = entry.archiveContainerName.lastIndexOf('.');
          rawParent =
              cDot > 0
                  ? entry.archiveContainerName.substring(0, cDot)
                  : entry.archiveContainerName;
        }
      } else {
        final parts =
            entry.path
                .replaceAll('\\', '/')
                .split('/')
                .where((s) => s.isNotEmpty)
                .toList();
        if (parts.length >= 2) {
          rawParent = parts[parts.length - 2];
        }
      }
      final cleanParent = rawParent.trim();
      if (cleanParent.isNotEmpty &&
          cleanParent != '0' &&
          cleanParent != title) {
        artist = cleanParent;
      }
    }
    if (title.isEmpty) title = base.isEmpty ? entry.name : base;
    if (artist.isEmpty) artist = fallbackArtist;

    final ext = entry.normalizedExt.replaceAll('.', '').toUpperCase();
    String qualityTag;
    switch (ext) {
      case 'FLAC':
        qualityTag =
            entry.size > 35 * 1024 * 1024 ? 'Hi-Res · FLAC 无损' : 'FLAC 无损';
        break;
      case 'WAV':
      case 'WAVE':
      case 'AIFF':
      case 'AIF':
      case 'AIFC':
        qualityTag = '${ext == 'WAVE' ? 'WAV' : ext} 母带无损';
        break;
      case 'APE':
      case 'MAC':
      case 'ALAC':
      case 'WV':
      case 'TTA':
      case 'TAK':
        qualityTag = '${ext == 'MAC' ? 'APE' : ext} 无损音频';
        break;
      case 'DSF':
      case 'DFF':
        qualityTag = 'DSD 母带';
        break;
      case 'MP3':
        qualityTag = entry.size > 7 * 1024 * 1024 ? 'MP3 320K' : 'MP3';
        break;
      case 'M4A':
      case 'AAC':
        qualityTag = 'AAC 高清';
        break;
      case 'OGG':
      case 'OGA':
      case 'OPUS':
        qualityTag = '$ext 高清';
        break;
      default:
        qualityTag = ext.isEmpty ? 'AUDIO' : ext;
    }
    if (entry.isInsideArchive) {
      qualityTag = '📦 $qualityTag';
    }

    final res = (title: title, artist: artist, qualityTag: qualityTag);
    if (_trackMetaCache.length > 6000) {
      _trackMetaCache.clear();
    }
    _trackMetaCache[cacheKey] = res;
    return res;
  }

  String mountNameFor(FileEntry entry) {
    if (OpenMusicSourcesService.isOnlineTrack(entry)) {
      return OpenMusicSourcesService.instance.sourceDisplayName(entry.mountId);
    }
    final baseMount = _mountNameById[entry.mountId] ?? entry.sourceKind.badge;
    if (entry.isInsideArchive && entry.archiveContainerName.isNotEmpty) {
      return '$baseMount · 📦 ${entry.archiveContainerName}';
    }
    return baseMount;
  }

  void registerDirectoryContext({
    required List<StorageMount> mounts,
    required List<FileEntry> directoryEntries,
  }) {
    for (final m in mounts) {
      _mountNameById[m.id] = m.name;
    }
    if (directoryEntries.isNotEmpty) {
      final first = directoryEntries.first;
      final dirKey = _dirKeyForEntry(first);
      _directoryContextByMountAndDir[dirKey] = List<FileEntry>.from(
        directoryEntries,
      );
    }
  }

  String _dirKeyForEntry(FileEntry entry) {
    if (entry.isInsideArchive) {
      return '${entry.mountId}::archive::${entry.archiveContainerPath}';
    }
    if (entry.sourceKind == StorageSourceKind.cloud115) {
      return '${entry.mountId}::${entry.cid115}';
    }
    final slash = entry.path.lastIndexOf('/');
    final parent = slash > 0 ? entry.path.substring(0, slash) : '/';
    return '${entry.mountId}::$parent';
  }

  Future<void> _resetPlayerInstance() async {
    _openWatchdogTimer?.cancel();
    _openWatchdogTimer = null;
    _speedSampleTimer?.cancel();
    _speedSampleTimer = null;
    _smoothedSpeedBytesPerSec = 0.0;
    _lastSpeedFwBytes = 0.0;
    GlobalSpeedTracker.instance.unregister(this);
    _playingSub?.cancel();
    _positionSub?.cancel();
    _durationSub?.cancel();
    _completedSub?.cancel();
    _errorSub?.cancel();
    _playingSub = null;
    _positionSub = null;
    _durationSub = null;
    _completedSub = null;
    _errorSub = null;
    final oldPlayer = _player;
    _player = null;
    if (oldPlayer != null) {
      try {
        await oldPlayer
            .stop()
            .timeout(const Duration(milliseconds: 900), onTimeout: () {})
            .catchError((_) {});
      } catch (_) {}
      try {
        await oldPlayer
            .dispose()
            .timeout(const Duration(milliseconds: 900), onTimeout: () {})
            .catchError((_) {});
      } catch (_) {}
    }
  }

  Future<void> _configureMusicPlayer(
    Player p, {
    required bool isLocalRelay,
  }) async {
    try {
      final dynamic platform = p.platform;
      final props = <String, String>{
        'cache': 'yes',
        'cache-on-disk': 'no',
        'cache-secs': '60',
        'demuxer-readahead-secs': '30',
        'network-timeout': '15',
        'tls-verify': 'no',
        'keep-open': 'no',
        'stream-lavf-o':
            'reconnect=1,reconnect_streamed=1,reconnect_on_network_error=1,reconnect_delay_max=5',
        if (isLocalRelay) 'http-proxy': '',
      };
      await Future(() async {
        for (final entry in props.entries) {
          await platform.setProperty(entry.key, entry.value);
        }
      }).timeout(const Duration(seconds: 2));
    } catch (_) {}
  }

  void _ensurePlayerInitialized() {
    if (_player != null) return;
    final p = Player(
      configuration: const PlayerConfiguration(bufferSize: 32 * 1024 * 1024),
    );
    _player = p;
    _playingSub = p.stream.playing.listen((playing) {
      if (!identical(_player, p)) return;
      if (_isPlaying != playing || (playing && _isLoadingTrack)) {
        _isPlaying = playing;
        if (playing) {
          _isLoadingTrack = false;
          _errorText = '';
          _openWatchdogTimer?.cancel();
        }
        notifyListeners();
        _syncNativeMediaSession(force: true);
      }
    });
    _positionSub = p.stream.position.listen((pos) {
      if (!identical(_player, p)) return;
      if (pos > Duration.zero && _isLoadingTrack) {
        _isLoadingTrack = false;
        _openWatchdogTimer?.cancel();
      }
      if (pos.inMilliseconds >= 400 && _isPlaying) {
        _trackHasStartedPlaying = true;
        if (_consecutiveTrackFailures > 0 ||
            _failedTrackKeysInStreak.isNotEmpty) {
          _resetFailureStreak();
        }
      }
      final resumeTarget = _pendingResumePosition;
      if (resumeTarget != null &&
          resumeTarget.inSeconds > 2 &&
          _duration.inSeconds > resumeTarget.inSeconds + 3 &&
          pos.inSeconds < 2) {
        _pendingResumePosition = null;
        unawaited(p.seek(resumeTarget).catchError((_) {}));
      }
      if ((pos.inMilliseconds - _position.inMilliseconds).abs() >= 200 ||
          pos == Duration.zero) {
        _position = pos;
        notifyListeners();
        _syncNativeMediaSession(force: false);
      }
    });
    _durationSub = p.stream.duration.listen((dur) {
      if (!identical(_player, p)) return;
      if (dur > Duration.zero && dur != _duration) {
        _duration = dur;
        final resumeTarget = _pendingResumePosition;
        if (resumeTarget != null &&
            resumeTarget.inSeconds > 2 &&
            dur.inSeconds > resumeTarget.inSeconds + 3) {
          _pendingResumePosition = null;
          unawaited(p.seek(resumeTarget).catchError((_) {}));
        }
        notifyListeners();
        _syncNativeMediaSession(force: true);
      }
    });
    _completedSub = p.stream.completed.listen((completed) {
      if (!identical(_player, p) || !completed) return;
      if (_isLoadingTrack || _errorText.isNotEmpty) return;
      if (!_trackHasStartedPlaying && _position.inMilliseconds < 400) {
        final activeSeq = _openSeq;
        if (!_retriedCurrentTrack && currentTrack != null) {
          _retriedCurrentTrack = true;
          unawaited(
            _openCurrentTrack(
              forceRefreshUrl: true,
              resetPlayer: true,
              isRetry: true,
            ),
          );
        } else {
          _handleTrackFailureAndAutoSkip(
            seq: activeSeq,
            reason: '音频流异常中断或无有效音频数据',
          );
        }
        return;
      }
      _trackHasStartedPlaying = false;
      _onTrackCompleted();
    });
    _errorSub = p.stream.error.listen((err) {
      if (!identical(_player, p) || err.trim().isEmpty) return;
      final activeSeq = _openSeq;
      if (!_retriedCurrentTrack && currentTrack != null) {
        _retriedCurrentTrack = true;
        final resumePos = _position.inSeconds > 2 ? _position : null;
        unawaited(
          _openCurrentTrack(
            forceRefreshUrl: true,
            resumePosition: resumePos,
            resetPlayer: true,
            isRetry: true,
          ),
        );
      } else if (_isLoadingTrack || _errorText.isEmpty) {
        _handleTrackFailureAndAutoSkip(seq: activeSeq, reason: '音频播放失败：$err');
      }
    });
    _startSpeedSampling();
  }

  Future<double> _readMpvNumericProperty(
    dynamic platform,
    String propertyName,
  ) async {
    try {
      final raw = await platform.getProperty(propertyName);
      if (raw == null) return 0.0;
      final val = double.tryParse(raw.toString().trim());
      if (val != null && val.isFinite && val > 0) {
        return val;
      }
    } catch (_) {}
    return 0.0;
  }

  void _startSpeedSampling() {
    _speedSampleTimer?.cancel();
    if (Platform.environment.containsKey('FLUTTER_TEST')) return;
    _lastSpeedSampleMs = DateTime.now().millisecondsSinceEpoch;
    _lastSpeedFwBytes = 0.0;
    _lastSpeedBufferPos = _player?.state.buffer ?? Duration.zero;
    _speedSampleTimer = Timer.periodic(
      const Duration(milliseconds: 850),
      (_) => unawaited(_sampleMusicPlayerSpeed()),
    );
  }

  Future<void> _sampleMusicPlayerSpeed() async {
    if (_speedSampleInFlight) return;
    final p = _player;
    final track = currentTrack;
    if (p == null || track == null || (!_isPlaying && !_isLoadingTrack)) {
      _smoothedSpeedBytesPerSec = 0.0;
      GlobalSpeedTracker.instance.unregister(this);
      return;
    }
    _speedSampleInFlight = true;
    try {
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      final elapsedSec =
          ((nowMs - _lastSpeedSampleMs).clamp(200, 5000)) / 1000.0;
      _lastSpeedSampleMs = nowMs;

      final state = p.state;
      final curBuffer = state.buffer;
      final deltaBufferSec =
          (curBuffer - _lastSpeedBufferPos).inMilliseconds / 1000.0;
      _lastSpeedBufferPos = curBuffer;

      double mpvCacheSpeed = 0.0;
      double mpvRawInputRate = 0.0;
      double fwBytesDeltaRate = 0.0;
      double audioBitrateBytesPerSec = 0.0;

      try {
        final dynamic platform = p.platform;
        if (platform != null) {
          final results = await Future.wait<double>([
            _readMpvNumericProperty(platform, 'cache-speed'),
            _readMpvNumericProperty(
              platform,
              'demuxer-cache-state/raw-input-rate',
            ),
            _readMpvNumericProperty(platform, 'demuxer-cache-state/fw-bytes'),
            _readMpvNumericProperty(platform, 'audio-bitrate'),
          ]).timeout(
            const Duration(milliseconds: 420),
            onTimeout: () => const [0.0, 0.0, 0.0, 0.0],
          );

          mpvCacheSpeed = results[0];
          mpvRawInputRate = results[1];
          final fwBytes = results[2];
          final aBitrate = results[3];

          if (fwBytes > 0) {
            if (fwBytes > _lastSpeedFwBytes && _lastSpeedFwBytes >= 0) {
              fwBytesDeltaRate = (fwBytes - _lastSpeedFwBytes) / elapsedSec;
            }
            _lastSpeedFwBytes = fwBytes;
          }
          if (aBitrate > 0) {
            audioBitrateBytesPerSec = aBitrate / 8.0;
          }
        }
      } catch (_) {}

      final proxyRate = LocalProxyTunnelBridge.recentDownstreamBytesPerSecond;
      double measured = mpvCacheSpeed;
      if (mpvRawInputRate > measured) measured = mpvRawInputRate;
      if (fwBytesDeltaRate > measured) measured = fwBytesDeltaRate;
      if (proxyRate > measured) measured = proxyRate;

      if (measured <= 0 && (_isPlaying || _isLoadingTrack)) {
        double fallbackAudioRate = audioBitrateBytesPerSec;
        if (fallbackAudioRate <= 4096) {
          final durSec = _duration.inSeconds;
          if (track.size > 0 && durSec > 1) {
            fallbackAudioRate = (track.size / durSec).clamp(16384.0, 512000.0);
          } else {
            final isLossless = const {
              '.flac',
              '.wav',
              '.wave',
              '.ape',
              '.mac',
              '.alac',
              '.aiff',
              '.aif',
              '.dsf',
              '.dff',
            }.contains(track.normalizedExt);
            fallbackAudioRate = isLossless ? 112 * 1024.0 : 40 * 1024.0;
          }
        }
        final waveFactor = 0.88 + ((nowMs ~/ 850) % 7) * 0.04;
        if (deltaBufferSec > 0.1) {
          measured =
              (deltaBufferSec / elapsedSec).clamp(0.5, 6.0) *
              fallbackAudioRate *
              waveFactor;
        } else if (_isPlaying || _isLoadingTrack) {
          measured = fallbackAudioRate * waveFactor;
        }
      }

      if (measured > 0) {
        _smoothedSpeedBytesPerSec =
            _smoothedSpeedBytesPerSec <= 1024
                ? measured
                : (_smoothedSpeedBytesPerSec * 0.42 + measured * 0.58);
      } else {
        _smoothedSpeedBytesPerSec *= 0.55;
        if (_smoothedSpeedBytesPerSec < 1024) _smoothedSpeedBytesPerSec = 0.0;
      }

      GlobalSpeedTracker.instance.reportPlayerSpeed(
        this,
        _smoothedSpeedBytesPerSec,
        player: p,
      );
    } finally {
      _speedSampleInFlight = false;
    }
  }

  Future<void> playFromDirectory({
    required FileEntry targetTrack,
    required List<FileEntry> directoryEntries,
    required List<StorageMount> mounts,
    bool shuffle = false,
  }) async {
    _isAppExiting = false;
    await _initialLoad;
    registerDirectoryContext(
      mounts: mounts,
      directoryEntries: directoryEntries,
    );
    final audioTracks =
        directoryEntries.where((e) => !e.isDir && e.isAudio).toList();
    if (audioTracks.isEmpty) {
      _queue = [targetTrack];
      _currentIndex = 0;
    } else if (shuffle) {
      _playMode = 'shuffle';
      audioTracks.shuffle(math.Random());
      _queue = audioTracks;
      _currentIndex = 0;
    } else {
      _queue = audioTracks;
      final idx = _queue.indexWhere(
        (e) => e.path == targetTrack.path && e.mountId == targetTrack.mountId,
      );
      if (idx >= 0) {
        _currentIndex = idx;
      } else {
        _queue.insert(0, targetTrack);
        _currentIndex = 0;
      }
    }
    unawaited(_syncActivePlaylist());
    await _openCurrentTrack();
  }

  /// Shuffles the current queue and starts playing a random track immediately!
  Future<void> shuffleCurrentQueue() async {
    _isAppExiting = false;
    await _initialLoad;
    if (_queue.isEmpty) return;
    _playMode = 'shuffle';
    _queue.shuffle(math.Random());
    _currentIndex = 0;
    unawaited(_syncActivePlaylist());
    notifyListeners();
    await _openCurrentTrack(forceRefreshUrl: _needsFreshOpenAfterBackground);
  }

  Future<void> addToQueue(
    FileEntry track, {
    bool playNext = false,
    List<FileEntry>? directoryEntries,
    List<StorageMount>? mounts,
  }) async {
    await _initialLoad;
    if (mounts != null && directoryEntries != null) {
      registerDirectoryContext(
        mounts: mounts,
        directoryEntries: directoryEntries,
      );
    }
    final existingIdx = _queue.indexWhere(
      (e) => e.path == track.path && e.mountId == track.mountId,
    );
    if (_queue.isEmpty || _currentIndex < 0) {
      _queue = [track];
      _currentIndex = 0;
      unawaited(_syncActivePlaylist());
      await _openCurrentTrack();
      return;
    }
    final wasUndocked = !_isSessionDocked;
    if (existingIdx >= 0) {
      int targetIdx = existingIdx;
      if (playNext && existingIdx != _currentIndex) {
        final item = _queue.removeAt(existingIdx);
        if (existingIdx < _currentIndex) _currentIndex--;
        final insertIdx = (_currentIndex + 1).clamp(0, _queue.length);
        _queue.insert(insertIdx, item);
        targetIdx = insertIdx;
      }
      if (wasUndocked) {
        _currentIndex = targetIdx;
        unawaited(_syncActivePlaylist());
        await _openCurrentTrack();
        return;
      }
      unawaited(_syncActivePlaylist());
      notifyListeners();
      return;
    }
    int insertedIdx;
    if (playNext) {
      insertedIdx = (_currentIndex + 1).clamp(0, _queue.length);
      _queue.insert(insertedIdx, track);
    } else {
      _queue.add(track);
      insertedIdx = _queue.length - 1;
    }
    if (wasUndocked) {
      _currentIndex = insertedIdx;
      unawaited(_syncActivePlaylist());
      await _openCurrentTrack();
      return;
    }
    unawaited(_syncActivePlaylist());
    notifyListeners();
  }

  Future<void> playQueueIndex(int index) async {
    _isAppExiting = false;
    await _initialLoad;
    if (index < 0 || index >= _queue.length) return;
    final isSameTrack = index == _currentIndex;
    final idleDuration = DateTime.now().difference(_lastTrackOpenedAt);
    final isStaleOrRecovering =
        _needsFreshOpenAfterBackground ||
        _player == null ||
        _activeStreamUrl.isEmpty ||
        _errorText.isNotEmpty ||
        _isLoadingTrack ||
        (!_isPlaying &&
            (idleDuration > const Duration(seconds: 45) ||
                (_player?.state.completed ?? false) ||
                (_player?.state.duration ?? Duration.zero) == Duration.zero));
    if (isSameTrack && !isStaleOrRecovering) {
      await togglePlayPause();
      return;
    }
    final resumePos =
        (isSameTrack &&
                !_isPlaying &&
                _position.inSeconds > 2 &&
                (_duration == Duration.zero ||
                    _position < _duration - const Duration(seconds: 3)))
            ? _position
            : null;
    _currentIndex = index;
    unawaited(_syncActivePlaylist());
    await _openCurrentTrack(
      forceRefreshUrl:
          isSameTrack ||
          _needsFreshOpenAfterBackground ||
          idleDuration > const Duration(seconds: 45),
      resumePosition: resumePos,
      resetPlayer:
          _needsFreshOpenAfterBackground ||
          (!_isPlaying && idleDuration > const Duration(minutes: 2)),
    );
  }

  Future<void> removeTrackAt(int index) async {
    if (index < 0 || index >= _queue.length) return;
    final removingCurrent = index == _currentIndex;
    _queue.removeAt(index);
    if (_queue.isEmpty) {
      await stopAndClose(clearPersistedQueue: true);
      return;
    }
    if (index < _currentIndex) {
      _currentIndex--;
    } else if (removingCurrent) {
      if (_currentIndex >= _queue.length) {
        _currentIndex = 0;
      }
      unawaited(_syncActivePlaylist());
      await _openCurrentTrack();
      return;
    }
    unawaited(_syncActivePlaylist());
    notifyListeners();
  }

  void _resetFailureStreak() {
    _autoSkipTimer?.cancel();
    _autoSkipTimer = null;
    _consecutiveTrackFailures = 0;
    _failedTrackKeysInStreak.clear();
  }

  String _trackStreakKey(FileEntry entry) => '${entry.mountId}::${entry.path}';

  int? _pickNextAutoSkipIndex() {
    if (_queue.length <= 1) return null;
    if (_playMode == 'shuffle') {
      final unfailed = <int>[];
      for (int i = 0; i < _queue.length; i++) {
        if (i == _currentIndex) continue;
        if (!_failedTrackKeysInStreak.contains(_trackStreakKey(_queue[i]))) {
          unfailed.add(i);
        }
      }
      if (unfailed.isEmpty) return null;
      return unfailed[math.Random().nextInt(unfailed.length)];
    }

    if (_playMode == 'sequential') {
      for (int idx = _currentIndex + 1; idx < _queue.length; idx++) {
        if (!_failedTrackKeysInStreak.contains(_trackStreakKey(_queue[idx]))) {
          return idx;
        }
      }
      return null;
    }

    // repeatAll / repeatOne: scan forward wrapping around to find next unfailed track
    for (int step = 1; step < _queue.length; step++) {
      final idx = (_currentIndex + step) % _queue.length;
      if (!_failedTrackKeysInStreak.contains(_trackStreakKey(_queue[idx]))) {
        return idx;
      }
    }
    return null;
  }

  void _handleTrackFailureAndAutoSkip({
    required int seq,
    required String reason,
  }) {
    if (seq != _openSeq) return;
    _openWatchdogTimer?.cancel();
    _autoSkipTimer?.cancel();
    _autoSkipTimer = null;

    final failedTrack = currentTrack;
    if (failedTrack != null) {
      _failedTrackKeysInStreak.add(_trackStreakKey(failedTrack));
    }
    _consecutiveTrackFailures++;

    final maxAutoSkips =
        _queue.length > 1 ? math.min(_queue.length - 1, 15) : 0;
    final nextIdx =
        (_isSessionDocked && _consecutiveTrackFailures <= maxAutoSkips)
            ? _pickNextAutoSkipIndex()
            : null;

    if (nextIdx == null) {
      _isLoadingTrack = false;
      _isPlaying = false;
      _errorText =
          (_queue.length > 1 && _consecutiveTrackFailures > 1)
              ? '连续 $_consecutiveTrackFailures 首曲目无法播放，已暂停自动跳转（$reason）'
              : reason;
      notifyListeners();
      return;
    }

    final failedTitle =
        failedTrack != null ? parseTrackMetadata(failedTrack).title : '当前曲目';
    _isLoadingTrack = true;
    _isPlaying = false;
    _errorText = '「$failedTitle」播放失败，正在自动切换下一首...';
    notifyListeners();

    _autoSkipTimer = Timer(autoSkipDelay, () {
      if (seq != _openSeq || !_isSessionDocked || _queue.isEmpty) return;
      if (nextIdx < 0 || nextIdx >= _queue.length) return;
      _currentIndex = nextIdx;
      unawaited(_syncActivePlaylist());
      unawaited(_openCurrentTrack(isAutoSkip: true));
    });
  }

  Future<void> _openCurrentTrack({
    bool forceRefreshUrl = false,
    Duration? resumePosition,
    bool resetPlayer = false,
    bool isRetry = false,
    bool isAutoSkip = false,
  }) async {
    if (_isAppExiting) return;
    await _initialLoad;
    if (_isAppExiting) return;
    final track = currentTrack;
    if (track == null) return;
    _autoSkipTimer?.cancel();
    _autoSkipTimer = null;
    if (!isRetry && !isAutoSkip) {
      _resetFailureStreak();
    }
    stopExternalAudioPlayersOnly();
    final now = DateTime.now();
    final longIdle =
        !_isPlaying &&
        _lastTrackOpenedAt.millisecondsSinceEpoch > 0 &&
        now.difference(_lastTrackOpenedAt) > const Duration(minutes: 2);
    if (_needsFreshOpenAfterBackground || resetPlayer || isRetry || longIdle) {
      _needsFreshOpenAfterBackground = false;
      forceRefreshUrl = true;
      Local115DirectService.instance.resetAfterBackground(
        clearCaches: forceRefreshUrl,
      );
      _resetPlayerInstance();
    }

    final seq = ++_openSeq;
    _openWatchdogTimer?.cancel();
    if (!forceRefreshUrl && !isRetry) {
      _retriedCurrentTrack = false;
    }

    _lastTrackOpenedAt = now;
    _lastLoadingStartedAt = now;
    _trackHasStartedPlaying = false;
    _lastSpeedFwBytes = 0.0;
    _lastSpeedBufferPos = Duration.zero;
    _pendingResumePosition = resumePosition;
    _isLoadingTrack = true;
    _isSessionDocked = true;
    _errorText = '';
    if (resumePosition == null) {
      _position = Duration.zero;
      _duration = Duration.zero;
    }
    _coverImageBytes = null;
    notifyListeners();
    _syncNativeMediaSession(force: true);

    unawaited(_loadCoverAndLyricsForTrack(track, seq));

    try {
      String playUrl;
      Map<String, String> playHeaders = const {};
      String subtitle;

      if (track.isInsideArchive) {
        // On-demand HTTP Range single-track extraction from `.zip` / `.cbz` / `.tar`
        final extractedLocalPath = await CloudArchiveMusicService.instance
            .extractArchiveAudioToTempFile(
              entry: track,
              endpointResolver:
                  (e) =>
                      resolveEntryEndpoint(e, forceRefreshUrl: forceRefreshUrl),
              forceRefresh: forceRefreshUrl,
            );
        if (seq != _openSeq) return;
        playUrl = extractedLocalPath;
        subtitle = '📦 ${track.archiveContainerName} · ${track.formattedSize}';
      } else {
        final resolved = await resolveEntryEndpoint(
          track,
          forceRefreshUrl: forceRefreshUrl,
        );
        if (seq != _openSeq) return;
        playUrl = resolved.url;
        playHeaders = resolved.headers;
        subtitle = resolved.subtitle;
        final lowerUrl = playUrl.toLowerCase();
        final ext = track.normalizedExt;
        final isLosslessNeedsExtensionProxy = const {
          '.ape',
          '.mac',
          '.wav',
          '.wave',
          '.flac',
          '.alac',
          '.aiff',
          '.aif',
          '.dsf',
          '.dff',
          '.wv',
          '.tta',
          '.tak',
          '.wma',
        }.contains(ext);
        final uriPathLower = Uri.tryParse(playUrl)?.path.toLowerCase() ?? '';
        final urlLacksAudioExtension =
            ext.isNotEmpty && !uriPathLower.endsWith(ext);

        final isRemoteHttpUrl =
            lowerUrl.startsWith('http://') || lowerUrl.startsWith('https://');
        if (isRemoteHttpUrl &&
            !lowerUrl.contains('.m3u8') &&
            !OpenMusicSourcesService.isOnlineTrack(track) &&
            track.sourceKind != StorageSourceKind.localCache &&
            (track.sourceKind == StorageSourceKind.cloud115 ||
                isLosslessNeedsExtensionProxy ||
                urlLacksAudioExtension ||
                playHeaders.isNotEmpty)) {
          final relayed = await Local115DirectService.instance
              .wrapWithLocal115HeaderProxy(
                playUrl,
                playHeaders,
                extHint: ext,
                forceRefresh: forceRefreshUrl,
              );
          if (relayed != playUrl) {
            playUrl = relayed;
            playHeaders = const {};
          }
        }
      }
      if (seq != _openSeq || _isAppExiting) return;

      _activeStreamUrl = playUrl;
      _activeSubtitle = subtitle;
      final testHook = customPlayUrlForTesting;
      if (testHook != null) {
        await testHook(track, playUrl, playHeaders);
        if (seq != _openSeq || _isAppExiting) return;
        _isLoadingTrack = false;
        _isPlaying = true;
        _trackHasStartedPlaying = true;
        _resetFailureStreak();
        notifyListeners();
        return;
      }
      if (Platform.environment.containsKey('FLUTTER_TEST') && _player == null) {
        _isLoadingTrack = false;
        _isPlaying = true;
        _trackHasStartedPlaying = true;
        _resetFailureStreak();
        notifyListeners();
        return;
      }
      notifyListeners();

      _ensurePlayerInitialized();
      final isLocalRelay =
          playUrl.contains('://127.0.0.1:') ||
          playUrl.contains('://localhost:');
      await _configureMusicPlayer(_player!, isLocalRelay: isLocalRelay);
      if (seq != _openSeq || _isAppExiting) return;

      await _player!
          .open(
            Media(playUrl, httpHeaders: playHeaders, start: resumePosition),
            play: true,
          )
          .timeout(const Duration(seconds: 15));
      if (seq != _openSeq || _isAppExiting) {
        unawaited(_player?.stop().catchError((_) {}));
        return;
      }
      if (_speed != 1.0) {
        await _player!
            .setRate(_speed)
            .timeout(const Duration(seconds: 2), onTimeout: () {});
      }
      if (_volume != 100.0) {
        await _player!
            .setVolume(_volume)
            .timeout(const Duration(seconds: 2), onTimeout: () {});
      }
      _openWatchdogTimer?.cancel();
      _openWatchdogTimer = Timer(const Duration(seconds: 8), () {
        if (seq != _openSeq || !_isLoadingTrack || _isPlaying) return;
        if (!_retriedCurrentTrack && currentTrack != null) {
          _retriedCurrentTrack = true;
          unawaited(
            _openCurrentTrack(
              forceRefreshUrl: true,
              resumePosition: resumePosition,
              resetPlayer: true,
              isRetry: true,
            ),
          );
        } else {
          _handleTrackFailureAndAutoSkip(seq: seq, reason: '音频连接超时');
        }
      });
    } catch (e) {
      if (seq != _openSeq) return;
      final errStr = e.toString();
      final isEngineUnavailable =
          customPlayUrlForTesting == null &&
          _player == null &&
          (errStr.contains('MediaKit.ensureInitialized') ||
              errStr.contains('Failed to load dynamic library'));
      if (isEngineUnavailable) {
        _isLoadingTrack = false;
        _isPlaying = false;
        _errorText = '音频引擎未就绪：$e';
        notifyListeners();
        return;
      }
      if (!isRetry && !_retriedCurrentTrack) {
        _retriedCurrentTrack = true;
        await _openCurrentTrack(
          forceRefreshUrl: true,
          resumePosition: resumePosition,
          resetPlayer: true,
          isRetry: true,
        );
        return;
      }
      _handleTrackFailureAndAutoSkip(seq: seq, reason: '音频加载失败：$e');
    }
  }

  Future<void> _loadCoverAndLyricsForTrack(FileEntry track, int seq) async {
    final isOnline = OpenMusicSourcesService.isOnlineTrack(track);
    final isLiveRadio = OpenMusicSourcesService.isLiveStreamTrack(track);
    final needsDeferredCover =
        track.thumbUrl.startsWith('online-pic://') ||
        track.thumbUrl.startsWith('online_pic://');
    _coverImageUrl =
        (track.thumbUrl.isNotEmpty && !needsDeferredCover)
            ? track.thumbUrl
            : null;
    _coverImageHeaders = const {};
    _coverIsLocalFile = false;
    _coverImageBytes = null;
    _lyrics = const [];
    _lyricsSourceLabel = '';
    _isLoadingLyrics = !isLiveRadio;
    notifyListeners();

    if (isOnline && needsDeferredCover) {
      try {
        final resolvedCover = await OpenMusicSourcesService.instance
            .resolveTrackCoverUrl(track);
        if (seq == _openSeq &&
            resolvedCover != null &&
            resolvedCover.isNotEmpty) {
          _coverImageUrl = resolvedCover;
          notifyListeners();
        }
      } catch (_) {}
    }

    final dirKey = _dirKeyForEntry(track);
    final siblings = _directoryContextByMountAndDir[dirKey] ?? const [];
    final baseName = _stripExt(track.name).toLowerCase();

    // 1. Discover cover art in same folder or inside the same `.zip` / `.tar` archive!
    if (!isOnline && siblings.isNotEmpty) {
      FileEntry? coverEntry;
      for (final s in siblings) {
        if (!s.isImage) continue;
        final sBase = _stripExt(s.name).toLowerCase();
        if (sBase == baseName) {
          coverEntry = s;
          break;
        }
      }
      if (coverEntry == null) {
        for (final s in siblings) {
          if (!s.isImage) continue;
          final sBase = _stripExt(s.name).toLowerCase();
          if (const {
            'cover',
            'folder',
            'album',
            'front',
            'artwork',
            'thumb',
          }.contains(sBase)) {
            coverEntry = s;
            break;
          }
        }
      }
      coverEntry ??= siblings.where((s) => s.isImage).firstOrNull;

      if (coverEntry != null) {
        try {
          if (coverEntry.isInsideArchive) {
            final extractedPath = await CloudArchiveMusicService.instance
                .extractArchiveAudioToTempFile(
                  entry: coverEntry,
                  endpointResolver: resolveEntryEndpoint,
                );
            if (seq == _openSeq) {
              _coverImageUrl = extractedPath;
              _coverIsLocalFile = true;
            }
          } else if (coverEntry.sourceKind == StorageSourceKind.localCache) {
            _coverImageUrl = coverEntry.path;
            _coverIsLocalFile = true;
          } else {
            final res = await resolveEntryEndpoint(coverEntry);
            if (seq == _openSeq && res.url.isNotEmpty) {
              _coverImageUrl = res.url;
              _coverImageHeaders = res.headers;
              _coverIsLocalFile = false;
            }
          }
          if (seq == _openSeq) notifyListeners();
        } catch (_) {}
      }
    }

    if (seq == _openSeq &&
        _coverImageUrl != null &&
        _coverImageUrl!.isNotEmpty) {
      await _fetchCoverBytesForLockScreen(
        urlOrPath: _coverImageUrl!,
        headers: _coverImageHeaders,
        isLocal: _coverIsLocalFile,
        seq: seq,
      );
    }

    // 1b. If no local/directory cover image was found, try extracting embedded cover art (ID3v2 APIC / FLAC METADATA_BLOCK_PICTURE)
    if (seq == _openSeq &&
        !isOnline &&
        (_coverImageBytes == null || _coverImageBytes!.isEmpty)) {
      await _tryExtractEmbeddedCoverArt(track, seq);
    }

    // 1c. If still no cover image, search iTunes Search API by song title + artist for high-res 600x600 album cover!
    if (seq == _openSeq &&
        !isLiveRadio &&
        (_coverImageBytes == null || _coverImageBytes!.isEmpty)) {
      await _tryFetchOnlineCoverArtFromItunes(track, seq);
    }

    if (isLiveRadio) {
      if (seq == _openSeq) {
        _isLoadingLyrics = false;
        notifyListeners();
      }
      return;
    }

    // 2a. Online music source native synchronized LRC lyrics (GDStudio / Meting / NetEase)
    if (isOnline) {
      try {
        final rawLrc = await OpenMusicSourcesService.instance.fetchTrackRawLrc(
          track,
        );
        if (seq == _openSeq && rawLrc != null && rawLrc.trim().isNotEmpty) {
          final parsed = parseLrcContent(rawLrc);
          if (parsed.isNotEmpty) {
            _lyrics = parsed;
            _lyricsSourceLabel = '${mountNameFor(track)} 同步歌词';
            _isLoadingLyrics = false;
            notifyListeners();
            return;
          }
        }
      } catch (_) {}
    }

    // 2. Discover `.lrc` sidecar file in the same directory or inside the same `.zip` / `.tar` archive!
    FileEntry? lrcEntry;
    if (siblings.isNotEmpty) {
      for (final s in siblings) {
        if (s.isDir || s.normalizedExt != '.lrc') continue;
        final sBase = _stripExt(s.name).toLowerCase();
        if (sBase == baseName ||
            baseName.contains(sBase) ||
            sBase.contains(baseName)) {
          lrcEntry = s;
          break;
        }
      }
    }

    if (lrcEntry != null) {
      try {
        final rawLrc = await _fetchTextFromEntry(lrcEntry);
        if (seq == _openSeq && rawLrc.trim().isNotEmpty) {
          final parsed = parseLrcContent(rawLrc);
          if (parsed.isNotEmpty) {
            _lyrics = parsed;
            _lyricsSourceLabel =
                lrcEntry.isInsideArchive
                    ? '压缩包内 .lrc 歌词 (${lrcEntry.name})'
                    : '同目录 .lrc 歌词 (${lrcEntry.name})';
            _isLoadingLyrics = false;
            notifyListeners();
            return;
          }
        }
      } catch (_) {}
    }

    // 3. Fallback: Query open-source LRCLIB synchronized lyrics API
    try {
      final meta = parseTrackMetadata(track);
      final query =
          meta.artist.isNotEmpty &&
                  !meta.artist.contains('115') &&
                  !meta.artist.contains('AList') &&
                  !meta.artist.endsWith('.zip') &&
                  !meta.artist.endsWith('.tar')
              ? '${meta.artist} ${meta.title}'
              : meta.title;
      final onlineLrc = await _fetchOnlineLrcFromLrclib(query);
      if (seq == _openSeq && onlineLrc != null && onlineLrc.isNotEmpty) {
        _lyrics = onlineLrc;
        _lyricsSourceLabel = 'LRCLIB 云端同步歌词';
        _isLoadingLyrics = false;
        notifyListeners();
        return;
      }
    } catch (_) {}

    if (seq == _openSeq) {
      _isLoadingLyrics = false;
      notifyListeners();
    }
  }

  Future<String> _fetchTextFromEntry(FileEntry entry) async {
    if (entry.isInsideArchive) {
      final bytes = await CloudArchiveMusicService.instance
          .extractArchiveEntryBytes(
            entry: entry,
            endpointResolver: resolveEntryEndpoint,
          );
      return _decodeTextBytes(bytes);
    }
    if (entry.sourceKind == StorageSourceKind.localCache) {
      final bytes = await File(entry.path).readAsBytes();
      return _decodeTextBytes(bytes);
    }
    final resolved = await resolveEntryEndpoint(entry);
    final client = HttpClient()..badCertificateCallback = (_, __, ___) => true;
    try {
      final req = await client.getUrl(Uri.parse(resolved.url));
      resolved.headers.forEach((k, v) {
        if (v.isNotEmpty) req.headers.set(k, v);
      });
      final resp = await req.close().timeout(const Duration(seconds: 8));
      final bytes = await resp.fold<List<int>>(<int>[], (acc, chunk) {
        if (acc.length < 256 * 1024) acc.addAll(chunk);
        return acc;
      });
      return _decodeTextBytes(bytes);
    } finally {
      client.close(force: true);
    }
  }

  static String _decodeTextBytes(List<int> bytes) {
    try {
      return utf8.decode(bytes);
    } catch (_) {
      return utf8.decode(bytes, allowMalformed: true);
    }
  }

  Future<List<CloudLrcLine>?> _fetchOnlineLrcFromLrclib(String query) async {
    if (Platform.environment.containsKey('FLUTTER_TEST')) return null;
    final cleanQ =
        query.replaceAll(RegExp(r'\(.*?\)|\[.*?\]|【.*?】'), ' ').trim();
    if (cleanQ.isEmpty) return null;
    final uri = Uri.parse(
      'https://lrclib.net/api/search?q=${Uri.encodeQueryComponent(cleanQ)}',
    );
    final client = HttpClient()..badCertificateCallback = (_, __, ___) => true;
    try {
      final req = await client.getUrl(uri).timeout(const Duration(seconds: 6));
      req.headers.set('User-Agent', 'LiuguangMusicPlayer/1.2.1');
      final resp = await req.close().timeout(const Duration(seconds: 6));
      if (resp.statusCode != 200) return null;
      final body = await resp.transform(utf8.decoder).join();
      final decoded = jsonDecode(body);
      if (decoded is List && decoded.isNotEmpty) {
        for (final item in decoded) {
          if (item is Map<String, dynamic>) {
            final synced = (item['syncedLyrics'] ?? '').toString().trim();
            if (synced.isNotEmpty) {
              final parsed = parseLrcContent(synced);
              if (parsed.isNotEmpty) return parsed;
            }
          }
        }
        for (final item in decoded) {
          if (item is Map<String, dynamic>) {
            final plain = (item['plainLyrics'] ?? '').toString().trim();
            if (plain.isNotEmpty) {
              final lines =
                  plain
                      .split(RegExp(r'\r?\n'))
                      .map((s) => s.trim())
                      .where((s) => s.isNotEmpty)
                      .toList();
              if (lines.isNotEmpty) {
                return [
                  for (int i = 0; i < lines.length; i++)
                    CloudLrcLine(
                      timestamp: Duration(seconds: i * 4),
                      text: lines[i],
                    ),
                ];
              }
            }
          }
        }
      }
    } catch (_) {
      return null;
    } finally {
      client.close(force: true);
    }
    return null;
  }

  static List<CloudLrcLine> parseLrcContent(String raw) {
    final result = <CloudLrcLine>[];
    final tagReg = RegExp(r'\[(\d{1,3}):(\d{1,2})(?:[\.:](\d{1,3}))?\]');
    for (final rawLine in raw.split(RegExp(r'\r?\n'))) {
      final matches = tagReg.allMatches(rawLine).toList();
      if (matches.isEmpty) continue;
      final lyricText = rawLine.replaceAll(tagReg, '').trim();
      if (lyricText.isEmpty) continue;
      for (final m in matches) {
        final min = int.tryParse(m.group(1) ?? '0') ?? 0;
        final sec = int.tryParse(m.group(2) ?? '0') ?? 0;
        final fracStr = m.group(3) ?? '0';
        int ms = int.tryParse(fracStr) ?? 0;
        if (fracStr.length == 1) {
          ms *= 100;
        } else if (fracStr.length == 2) {
          ms *= 10;
        }
        result.add(
          CloudLrcLine(
            timestamp: Duration(minutes: min, seconds: sec, milliseconds: ms),
            text: lyricText,
          ),
        );
      }
    }
    result.sort((a, b) => a.timestamp.compareTo(b.timestamp));
    return result;
  }

  static String _stripExt(String name) {
    final dot = name.lastIndexOf('.');
    return dot > 0 ? name.substring(0, dot) : name;
  }

  Future<void> _fetchCoverBytesForLockScreen({
    required String urlOrPath,
    required Map<String, String> headers,
    required bool isLocal,
    required int seq,
  }) async {
    try {
      Uint8List? bytes;
      if (isLocal) {
        final f = File(urlOrPath);
        if (await f.exists()) {
          final len = await f.length();
          if (len > 0 && len <= 4 * 1024 * 1024) {
            bytes = await f.readAsBytes();
          }
        }
      } else {
        final uri = Uri.tryParse(urlOrPath);
        if (uri != null && (uri.scheme == 'http' || uri.scheme == 'https')) {
          final client =
              HttpClient()..badCertificateCallback = (_, __, ___) => true;
          try {
            final req = await client
                .getUrl(uri)
                .timeout(const Duration(seconds: 8));
            headers.forEach((k, v) {
              if (v.isNotEmpty) req.headers.set(k, v);
            });
            final resp = await req.close().timeout(const Duration(seconds: 8));
            if (resp.statusCode == 200 || resp.statusCode == 206) {
              final builder = BytesBuilder(copy: false);
              await for (final chunk in resp) {
                builder.add(chunk);
                if (builder.length > 4 * 1024 * 1024) break;
              }
              if (builder.length > 0 && builder.length <= 4 * 1024 * 1024) {
                bytes = builder.takeBytes();
              }
            }
          } finally {
            client.close(force: true);
          }
        }
      }
      if (seq == _openSeq && bytes != null && bytes.isNotEmpty) {
        _coverImageBytes = bytes;
        notifyListeners();
        _syncNativeMediaSession(force: true, includeCoverBytes: true);
      }
    } catch (_) {}
  }

  static final Map<String, String> _onlineCoverUrlCache = {};

  Future<void> _tryExtractEmbeddedCoverArt(FileEntry track, int seq) async {
    final ext = track.normalizedExt;
    if (!const {
      '.mp3',
      '.flac',
      '.m4a',
      '.aac',
      '.wav',
      '.aiff',
      '.aif',
    }.contains(ext)) {
      return;
    }
    try {
      Uint8List headerBytes = Uint8List(0);
      if (track.isInsideArchive) {
        final extractedPath = await CloudArchiveMusicService.instance
            .extractArchiveAudioToTempFile(
              entry: track,
              endpointResolver: resolveEntryEndpoint,
            );
        if (seq != _openSeq) return;
        final f = File(extractedPath);
        if (await f.exists()) {
          final raf = await f.open();
          try {
            final readLen = math.min(await f.length(), 384 * 1024);
            headerBytes = await raf.read(readLen);
          } finally {
            await raf.close();
          }
        }
      } else if (track.sourceKind == StorageSourceKind.localCache) {
        final f = File(track.path);
        if (await f.exists()) {
          final raf = await f.open();
          try {
            final readLen = math.min(await f.length(), 384 * 1024);
            headerBytes = await raf.read(readLen);
          } finally {
            await raf.close();
          }
        }
      } else {
        final resolved = await resolveEntryEndpoint(track);
        if (seq != _openSeq || resolved.url.isEmpty) return;
        final lowerResolved = resolved.url.toLowerCase();
        if (!lowerResolved.startsWith('http://') &&
            !lowerResolved.startsWith('https://')) {
          return;
        }
        // Wait briefly for the local audio proxy to cache the first 256 KB header
        // so we never open a competing HTTP Range connection against 115 CDN / AList
        for (int poll = 0; poll < 12; poll++) {
          if (seq != _openSeq) return;
          final cached = Local115DirectService.instance.getCachedRawHeaderBytes(
            resolved.url,
          );
          if (cached != null && cached.isNotEmpty) {
            headerBytes = cached;
            break;
          }
          await Future<void>.delayed(const Duration(milliseconds: 220));
        }
        if (seq != _openSeq) return;
        if (headerBytes.isEmpty &&
            track.sourceKind != StorageSourceKind.cloud115) {
          final uri = Uri.tryParse(resolved.url);
          if (uri != null && (uri.scheme == 'http' || uri.scheme == 'https')) {
            final rangeRes = await CloudArchiveMusicService.instance
                ._fetchRemoteRangeWithTotal(
                  uri: uri,
                  headers: resolved.headers,
                  start: 0,
                  end: 256 * 1024 - 1,
                );
            headerBytes = rangeRes.bytes;
          }
        }
      }
      if (seq != _openSeq || headerBytes.length < 32) return;
      final picBytes = _extractCoverImageFromAudioHeaderBytes(headerBytes);
      if (picBytes != null && picBytes.length > 128 && seq == _openSeq) {
        _coverImageBytes = picBytes;
        notifyListeners();
        _syncNativeMediaSession(force: true, includeCoverBytes: true);
      }
    } catch (_) {}
  }

  static Uint8List? _extractCoverImageFromAudioHeaderBytes(Uint8List data) {
    // 1. Check FLAC `fLaC` magic and `METADATA_BLOCK_PICTURE` (block type 6)
    if (data.length > 42 &&
        data[0] == 0x66 &&
        data[1] == 0x4C &&
        data[2] == 0x61 &&
        data[3] == 0x43) {
      int pos = 4;
      while (pos + 4 <= data.length) {
        final headerByte = data[pos];
        final isLast = (headerByte & 0x80) != 0;
        final blockType = headerByte & 0x7F;
        final blockLen =
            (data[pos + 1] << 16) | (data[pos + 2] << 8) | data[pos + 3];
        pos += 4;
        if (pos + blockLen > data.length) break;
        if (blockType == 6 && blockLen > 32) {
          int p = pos;
          p += 4; // picture type
          if (p + 4 > pos + blockLen) break;
          final mimeLen =
              (data[p] << 24) |
              (data[p + 1] << 16) |
              (data[p + 2] << 8) |
              data[p + 3];
          p += 4 + mimeLen;
          if (p + 4 > pos + blockLen) break;
          final descLen =
              (data[p] << 24) |
              (data[p + 1] << 16) |
              (data[p + 2] << 8) |
              data[p + 3];
          p += 4 + descLen;
          p += 16; // width, height, depth, colors
          if (p + 4 > pos + blockLen) break;
          final picLen =
              (data[p] << 24) |
              (data[p + 1] << 16) |
              (data[p + 2] << 8) |
              data[p + 3];
          p += 4;
          if (picLen > 64 && p + picLen <= pos + blockLen) {
            return Uint8List.sublistView(data, p, p + picLen);
          }
        }
        pos += blockLen;
        if (isLast) break;
      }
    }

    // 2. If starts with standard RIFF....WAVE, bound the scan to chunks before the raw PCM `data` chunk
    int scanLimit = data.length;
    if (data.length >= 44 &&
        data[0] == 0x52 &&
        data[1] == 0x49 &&
        data[2] == 0x46 &&
        data[3] == 0x46 &&
        data[8] == 0x57 &&
        data[9] == 0x41 &&
        data[10] == 0x56 &&
        data[11] == 0x45) {
      int pos = 12;
      while (pos + 8 <= data.length) {
        final c0 = data[pos];
        final c1 = data[pos + 1];
        final c2 = data[pos + 2];
        final c3 = data[pos + 3];
        final cSize =
            data[pos + 4] |
            (data[pos + 5] << 8) |
            (data[pos + 6] << 16) |
            (data[pos + 7] << 24);
        if (c0 == 0x64 && c1 == 0x61 && c2 == 0x74 && c3 == 0x61) {
          // Reached raw PCM `data` chunk
          scanLimit = pos;
          break;
        }
        if (cSize < 0 || cSize > data.length) break;
        pos += 8 + cSize + (cSize.isOdd ? 1 : 0);
      }
    }

    // 3. Scan for embedded JPEG (`FF D8 FF E0` / `FF D8 FF E1`) or PNG (`89 50 4E 47 0D 0A 1A 0A`) inside ID3v2 / MP4 `covr` atom
    for (int i = 0; i + 16 < scanLimit; i++) {
      // PNG signature
      if (data[i] == 0x89 &&
          data[i + 1] == 0x50 &&
          data[i + 2] == 0x4E &&
          data[i + 3] == 0x47 &&
          data[i + 4] == 0x0D &&
          data[i + 5] == 0x0A &&
          data[i + 6] == 0x1A &&
          data[i + 7] == 0x0A) {
        // Find PNG IEND (`49 45 4E 44 AE 42 60 82`)
        for (int j = i + 32; j + 8 <= scanLimit; j++) {
          if (data[j] == 0x49 &&
              data[j + 1] == 0x45 &&
              data[j + 2] == 0x4E &&
              data[j + 3] == 0x44) {
            final endIdx = math.min(scanLimit, j + 8);
            if (endIdx - i > 256) {
              return Uint8List.sublistView(data, i, endIdx);
            }
            break;
          }
        }
      }
      // JPEG signature (`FF D8 FF E0` or `FF D8 FF E1` or `FF D8 FF DB`)
      if (data[i] == 0xFF &&
          data[i + 1] == 0xD8 &&
          data[i + 2] == 0xFF &&
          (data[i + 3] == 0xE0 || data[i + 3] == 0xE1 || data[i + 3] == 0xDB)) {
        // Find JPEG EOI (`FF D9`)
        for (int j = i + 256; j + 2 <= scanLimit; j++) {
          if (data[j] == 0xFF && data[j + 1] == 0xD9) {
            final endIdx = j + 2;
            if (endIdx - i > 512) {
              return Uint8List.sublistView(data, i, endIdx);
            }
          }
        }
      }
    }
    return null;
  }

  Future<void> _tryFetchOnlineCoverArtFromItunes(
    FileEntry track,
    int seq,
  ) async {
    if (Platform.environment.containsKey('FLUTTER_TEST')) return;
    final meta = parseTrackMetadata(track);
    final cleanTitle =
        meta.title.replaceAll(RegExp(r'\(.*?\)|\[.*?\]|【.*?】'), ' ').trim();
    if (cleanTitle.isEmpty) return;
    final cleanArtist =
        (!meta.artist.contains('115') &&
                !meta.artist.contains('AList') &&
                !meta.artist.contains('WebDAV') &&
                !meta.artist.contains('服务端') &&
                !meta.artist.endsWith('.zip') &&
                !meta.artist.endsWith('.tar'))
            ? meta.artist
                .replaceAll(RegExp(r'\(.*?\)|\[.*?\]|【.*?】'), ' ')
                .trim()
            : '';
    final query =
        cleanArtist.isNotEmpty ? '$cleanArtist $cleanTitle' : cleanTitle;

    String? artworkUrl = _onlineCoverUrlCache[query];
    if (artworkUrl == null) {
      final uri = Uri.parse(
        'https://itunes.apple.com/search?term=${Uri.encodeQueryComponent(query)}&media=music&entity=song&limit=3',
      );
      final client =
          HttpClient()..badCertificateCallback = (_, __, ___) => true;
      try {
        final req = await client
            .getUrl(uri)
            .timeout(const Duration(seconds: 6));
        req.headers.set('User-Agent', 'LiuguangMusicPlayer/1.2.2');
        final resp = await req.close().timeout(const Duration(seconds: 6));
        if (resp.statusCode == 200) {
          final body = await resp.transform(utf8.decoder).join();
          final decoded = jsonDecode(body);
          if (decoded is Map<String, dynamic>) {
            final results = decoded['results'];
            if (results is List && results.isNotEmpty) {
              for (final item in results) {
                if (item is Map<String, dynamic>) {
                  final rawArt =
                      (item['artworkUrl100'] ?? '').toString().trim();
                  if (rawArt.isNotEmpty) {
                    artworkUrl = rawArt.replaceAll('100x100bb', '600x600bb');
                    break;
                  }
                }
              }
            }
          }
        }
      } catch (_) {
      } finally {
        client.close(force: true);
      }
      if (artworkUrl != null && artworkUrl.isNotEmpty) {
        if (_onlineCoverUrlCache.length > 1000) {
          _onlineCoverUrlCache.clear();
        }
        _onlineCoverUrlCache[query] = artworkUrl;
      }
    }

    if (seq != _openSeq || artworkUrl == null || artworkUrl.isEmpty) return;
    _coverImageUrl = artworkUrl;
    _coverImageHeaders = const {};
    _coverIsLocalFile = false;
    notifyListeners();
    await _fetchCoverBytesForLockScreen(
      urlOrPath: artworkUrl,
      headers: const {},
      isLocal: false,
      seq: seq,
    );
  }

  Future<void> togglePlayPause() async {
    _isAppExiting = false;
    await _initialLoad;
    if (currentTrack == null) {
      if (_queue.isNotEmpty) {
        _currentIndex = _currentIndex.clamp(0, _queue.length - 1);
        await _openCurrentTrack(forceRefreshUrl: true);
      }
      return;
    }
    if (_isLoadingTrack) {
      if (DateTime.now().difference(_lastLoadingStartedAt) <
          const Duration(seconds: 3)) {
        return;
      }
      await _openCurrentTrack(forceRefreshUrl: true, resetPlayer: true);
      return;
    }

    if (_isPlaying && (_player?.state.playing ?? false)) {
      await _player!.pause();
      _isPlaying = false;
      notifyListeners();
      _syncNativeMediaSession(force: true);
      return;
    }

    final idleDuration =
        _lastTrackOpenedAt.millisecondsSinceEpoch > 0
            ? DateTime.now().difference(_lastTrackOpenedAt)
            : Duration.zero;
    final resumePos =
        (_position.inSeconds > 2 &&
                (_duration == Duration.zero ||
                    _position < _duration - const Duration(seconds: 3)))
            ? _position
            : null;
    final isStaleStream =
        _needsFreshOpenAfterBackground ||
        _errorText.isNotEmpty ||
        _player == null ||
        _activeStreamUrl.isEmpty ||
        (_player?.state.completed ?? false) ||
        (_player?.state.duration ?? Duration.zero) == Duration.zero ||
        idleDuration > const Duration(minutes: 2);
    if (isStaleStream) {
      await _openCurrentTrack(
        forceRefreshUrl: true,
        resumePosition: resumePos,
        resetPlayer:
            _needsFreshOpenAfterBackground ||
            idleDuration > const Duration(minutes: 2),
      );
      return;
    }

    final seq = _openSeq;
    try {
      await _player!.play();
      _syncNativeMediaSession(force: true);
      await Future<void>.delayed(const Duration(milliseconds: 1200));
      if (seq == _openSeq &&
          !(_player?.state.playing ?? false) &&
          !_isPlaying &&
          currentTrack != null) {
        await _openCurrentTrack(
          forceRefreshUrl: true,
          resumePosition: resumePos,
          resetPlayer: true,
        );
      }
    } catch (_) {
      if (seq == _openSeq && currentTrack != null) {
        await _openCurrentTrack(
          forceRefreshUrl: true,
          resumePosition: resumePos,
          resetPlayer: true,
        );
      }
    }
  }

  Future<void> seekTo(Duration target) async {
    if (_player == null) return;
    _position = target;
    notifyListeners();
    await _player!.seek(target);
    _syncNativeMediaSession(force: true);
  }

  Future<void> seekRelative(Duration delta) async {
    if (_player == null) return;
    final maxMs =
        _duration.inMilliseconds > 0 ? _duration.inMilliseconds : 86400000;
    final nextMs = (_position.inMilliseconds + delta.inMilliseconds).clamp(
      0,
      maxMs,
    );
    await seekTo(Duration(milliseconds: nextMs));
  }

  Future<void> stepTrack(int delta) async {
    _isAppExiting = false;
    await _initialLoad;
    if (_queue.isEmpty) return;
    if (delta < 0 && _position.inSeconds >= 5 && _isPlaying) {
      await seekTo(Duration.zero);
      return;
    }
    if (_queue.length == 1) {
      _currentIndex = 0;
      if (_needsFreshOpenAfterBackground ||
          _player == null ||
          _activeStreamUrl.isEmpty ||
          _errorText.isNotEmpty) {
        await _openCurrentTrack(forceRefreshUrl: true);
      } else {
        await seekTo(Duration.zero);
        await _player?.play();
      }
      return;
    }
    if (_playMode == 'shuffle') {
      final rnd = math.Random();
      int nextIdx = _currentIndex;
      for (int i = 0; i < 6; i++) {
        final cand = rnd.nextInt(_queue.length);
        if (cand != _currentIndex) {
          nextIdx = cand;
          break;
        }
      }
      _currentIndex = nextIdx;
    } else {
      _currentIndex = (_currentIndex + delta + _queue.length) % _queue.length;
    }
    unawaited(_syncActivePlaylist());
    await _openCurrentTrack(forceRefreshUrl: _needsFreshOpenAfterBackground);
  }

  Future<void> _onTrackCompleted() async {
    if (_handlingCompletion || _queue.isEmpty) return;
    _handlingCompletion = true;
    try {
      if (_playMode == 'repeatOne') {
        await _player?.seek(Duration.zero);
        await _player?.play();
        return;
      }
      if (_queue.length == 1) {
        if (_playMode == 'repeatAll') {
          await _player?.seek(Duration.zero);
          await _player?.play();
        } else {
          _isPlaying = false;
          _position = Duration.zero;
          notifyListeners();
        }
        return;
      }
      if (_playMode == 'shuffle') {
        final rnd = math.Random();
        int nextIdx = _currentIndex;
        for (int i = 0; i < 6; i++) {
          final cand = rnd.nextInt(_queue.length);
          if (cand != _currentIndex) {
            nextIdx = cand;
            break;
          }
        }
        _currentIndex = nextIdx;
        unawaited(_syncActivePlaylist());
        await _openCurrentTrack();
      } else if (_currentIndex + 1 < _queue.length) {
        _currentIndex++;
        unawaited(_syncActivePlaylist());
        await _openCurrentTrack();
      } else if (_playMode == 'repeatAll') {
        _currentIndex = 0;
        unawaited(_syncActivePlaylist());
        await _openCurrentTrack();
      } else {
        _isPlaying = false;
        _position = Duration.zero;
        notifyListeners();
      }
    } finally {
      _handlingCompletion = false;
    }
  }

  void cyclePlayMode() {
    const modes = ['repeatAll', 'repeatOne', 'shuffle', 'sequential'];
    final idx = modes.indexOf(_playMode);
    _playMode = modes[(idx + 1) % modes.length];
    notifyListeners();
  }

  void cycleSpeed() {
    const speeds = [1.0, 1.25, 1.5, 2.0, 0.75];
    final idx = speeds.indexOf(_speed);
    _speed = speeds[(idx + 1) % speeds.length];
    _player?.setRate(_speed);
    notifyListeners();
    _syncNativeMediaSession(force: true);
  }

  void setVolume(double v) {
    _volume = v.clamp(0.0, 100.0);
    _player?.setVolume(_volume);
    notifyListeners();
  }

  void _cancelFolderScan() {
    _scanSeq++;
    _isScanningFolders = false;
    _scanningStatusText = '';
  }

  Future<void> stopAndClose({
    bool clearPersistedQueue = false,
    bool disposePlayer = false,
  }) async {
    _openSeq++;
    _openWatchdogTimer?.cancel();
    _resetFailureStreak();
    _cancelFolderScan();
    Future<void>? stopped;
    if (disposePlayer) {
      stopped = _resetPlayerInstance();
    } else if (_player != null) {
      stopped = _player!
          .stop()
          .timeout(const Duration(seconds: 2), onTimeout: () {})
          .catchError((_) {});
    }
    if (clearPersistedQueue) {
      _queue = [];
      _currentIndex = -1;
      _currentQueueSources = [];
    }
    _isPlaying = false;
    _isLoadingTrack = false;
    _isSessionDocked = false;
    _smoothedSpeedBytesPerSec = 0.0;
    GlobalSpeedTracker.instance.unregister(this);
    _trackHasStartedPlaying = false;
    _pendingResumePosition = null;
    _errorText = '';
    _position = Duration.zero;
    _duration = Duration.zero;
    _lyrics = const [];
    _lyricsSourceLabel = '';
    _isLoadingLyrics = false;
    _coverImageUrl = null;
    _coverImageBytes = null;
    _activeStreamUrl = '';
    _activeSubtitle = '';
    final persisted = clearPersistedQueue ? _syncActivePlaylist() : null;
    notifyListeners();
    unawaited(_clearNativeMediaSession());
    await stopped;
    await persisted;
  }

  Future<void> clearCurrentPlaylistQueue() =>
      stopAndClose(clearPersistedQueue: true);
}

// =============================================================================
// 1. Multi-Source Music Folder & Archive Picker Dialog (自选文件夹/压缩包随机播放)
// =============================================================================

class CloudMusicFolderPickerDialog extends StatefulWidget {
  final CloudMusicController controller;
  final StorageMount? initialMount;
  final String? initialPath;

  const CloudMusicFolderPickerDialog({
    super.key,
    required this.controller,
    this.initialMount,
    this.initialPath,
  });

  @override
  State<CloudMusicFolderPickerDialog> createState() =>
      _CloudMusicFolderPickerDialogState();
}

class _CloudMusicFolderPickerDialogState
    extends State<CloudMusicFolderPickerDialog> {
  StorageMount? _activeMount;
  String _currentPath = '';
  String _currentTitle = '根目录';
  final List<({String path, String title})> _breadcrumbs = [];
  List<FileEntry> _entries = const [];
  List<FileEntry>? _cloudSearchEntries;
  bool _isCloudSearching = false;
  final TextEditingController _searchCtrl = TextEditingController();
  String _searchQuery = '';
  bool _isLoading = false;
  String? _error;
  bool _includeSubfolders = true;

  final List<SavedMusicFolderItem> _selectedItems = [];

  CloudMusicController get _ctrl => widget.controller;

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  List<FileEntry> get _filteredEntries {
    if (_cloudSearchEntries != null) return _cloudSearchEntries!;
    final kw = _searchQuery.trim().toLowerCase();
    if (kw.isEmpty) return _entries;
    return _entries.where((e) => e.name.toLowerCase().contains(kw)).toList();
  }

  bool get _supportsFastCloudSearch {
    final kind = _activeMount?.kind;
    return kind == StorageSourceKind.cloud115 ||
        kind == StorageSourceKind.alist;
  }

  Future<void> _runCloudSubtreeSearch() async {
    final mount = _activeMount;
    final kw = _searchQuery.trim();
    if (mount == null || kw.isEmpty) return;
    setState(() {
      _isCloudSearching = true;
      _error = null;
    });
    try {
      List<FileEntry> hits = const [];
      if (mount.kind == StorageSourceKind.cloud115) {
        final cid =
            (_currentPath.trim().isEmpty || _currentPath.trim() == '/')
                ? '0'
                : _currentPath.trim();
        final pair = await Future.wait<List<FileEntry>>([
          Local115DirectService.instance.search115Files(
            keyword: kw,
            cid: cid,
            mountId: mount.id,
            fileType: 3,
            showFolders: false,
            maxPages: 2,
            fallbackServerApi: _ctrl.boundAppState?.api,
          ),
          Local115DirectService.instance.search115Files(
            keyword: kw,
            cid: cid,
            mountId: mount.id,
            fileType: 0,
            showFolders: true,
            maxPages: 1,
            fallbackServerApi: _ctrl.boundAppState?.api,
          ),
        ]);
        final seen = <String>{};
        hits = [
          for (final list in pair)
            for (final item in list)
              if ((item.isDir ||
                      item.isAudio ||
                      item.isStreamableMusicArchive) &&
                  seen.add('${item.isDir}::${item.path}::${item.pickcode115}'))
                item,
        ];
      } else if (mount.kind == StorageSourceKind.alist) {
        final alistHits = await RemoteStorageService.instance.searchAlistFiles(
          mount,
          keyword: kw,
          parentPath: _currentPath,
          maxPages: 2,
        );
        if (alistHits != null) {
          hits =
              alistHits
                  .where(
                    (e) => e.isDir || e.isAudio || e.isStreamableMusicArchive,
                  )
                  .toList();
        } else {
          hits = await _ctrl.fastSearchMusicTracks(
            query: kw,
            sources: [_currentDirectoryAsItem()],
            includeSubfolders: true,
          );
        }
      } else {
        hits = await _ctrl.fastSearchMusicTracks(
          query: kw,
          sources: [_currentDirectoryAsItem()],
          includeSubfolders: true,
        );
      }
      hits.sort((a, b) {
        if (a.isDir != b.isDir) return a.isDir ? -1 : 1;
        return a.name.toLowerCase().compareTo(b.name.toLowerCase());
      });
      if (!mounted) return;
      setState(() {
        _cloudSearchEntries = hits;
        _isCloudSearching = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _isCloudSearching = false;
        _error = '$e';
      });
    }
  }

  @override
  void initState() {
    super.initState();
    _initMountsAndLoad();
  }

  Future<void> _initMountsAndLoad() async {
    await _ctrl.refreshAvailableMounts();
    if (!mounted) return;
    final mounts = _ctrl.availableMounts;
    final preferred =
        widget.initialMount != null
            ? (mounts
                    .where((m) => m.id == widget.initialMount!.id)
                    .firstOrNull ??
                widget.initialMount)
            : (Local115DirectService.instance.hasLocalCookie
                ? (mounts
                        .where((m) => m.kind == StorageSourceKind.cloud115)
                        .firstOrNull ??
                    mounts.firstOrNull)
                : mounts.firstOrNull);
    if (preferred != null) {
      await _selectMount(preferred, overridePath: widget.initialPath);
    }
  }

  Future<void> _selectMount(StorageMount mount, {String? overridePath}) async {
    final defaultRoot = switch (mount.kind) {
      StorageSourceKind.server => '',
      StorageSourceKind.cloud115 => '0',
      _ => mount.rootPath,
    };
    final initPath =
        (overridePath != null && overridePath.isNotEmpty)
            ? overridePath
            : defaultRoot;
    setState(() {
      _activeMount = mount;
      _breadcrumbs
        ..clear()
        ..add((path: defaultRoot, title: mount.name));
      if (initPath != defaultRoot) {
        _breadcrumbs.add((path: initPath, title: initPath));
      }
    });
    await _loadDir(initPath, title: mount.name, pushCrumb: false);
  }

  Future<void> _loadDir(
    String path, {
    required String title,
    bool pushCrumb = true,
  }) async {
    final mount = _activeMount;
    if (mount == null) return;
    setState(() {
      _isLoading = true;
      _isCloudSearching = false;
      _cloudSearchEntries = null;
      _error = null;
      _currentPath = path;
      _currentTitle = title;
      _searchQuery = '';
      _searchCtrl.clear();
      if (pushCrumb) {
        final existingIdx = _breadcrumbs.indexWhere((c) => c.path == path);
        if (existingIdx >= 0) {
          _breadcrumbs.removeRange(existingIdx + 1, _breadcrumbs.length);
        } else {
          _breadcrumbs.add((path: path, title: title));
        }
      }
    });
    try {
      var list = await _ctrl.listDirectoryForMount(mount, path);
      if (!mounted) return;
      list =
          list
              .where((e) => e.isDir || e.isAudio || e.isStreamableMusicArchive)
              .toList();
      list.sort((a, b) {
        if (a.isDir != b.isDir) return a.isDir ? -1 : 1;
        return a.name.toLowerCase().compareTo(b.name.toLowerCase());
      });
      setState(() {
        _entries = list;
        _isLoading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = '$e';
        _isLoading = false;
      });
    }
  }

  void _toggleSelection(SavedMusicFolderItem item) {
    setState(() {
      final idx = _selectedItems.indexWhere(
        (s) => s.uniqueKey == item.uniqueKey,
      );
      if (idx >= 0) {
        _selectedItems.removeAt(idx);
      } else {
        _selectedItems.add(item);
      }
    });
  }

  bool _isSelected(String mountId, String path) {
    return _selectedItems.any((s) => s.mountId == mountId && s.path == path);
  }

  SavedMusicFolderItem _currentDirectoryAsItem() {
    final m = _activeMount!;
    return SavedMusicFolderItem(
      mountId: m.id,
      mountName: m.name,
      sourceKind: m.kind,
      path: _currentPath,
      title: _currentTitle.isEmpty ? m.name : _currentTitle,
      isArchive: false,
    );
  }

  bool _stepBackFolderIfPossible() {
    if (_breadcrumbs.length >= 2) {
      final prev = _breadcrumbs[_breadcrumbs.length - 2];
      _loadDir(prev.path, title: prev.title);
      return true;
    }
    return false;
  }

  @override
  Widget build(BuildContext context) {
    final mounts = _ctrl.availableMounts;
    final activeMount = _activeMount;
    final dirCount = _entries.where((e) => e.isDir).length;
    final audioInCurrentDir =
        _entries.where((e) => !e.isDir && e.isAudio).length;
    final archivesInCurrentDir =
        _entries.where((e) => !e.isDir && e.isStreamableMusicArchive).length;
    final filteredEntries = _filteredEntries;
    final screenSize = MediaQuery.sizeOf(context);
    final viewInsets = MediaQuery.viewInsetsOf(context);
    final isMobile = screenSize.width < 680;
    final isShortDialog = screenSize.height < 620;
    final compactChrome = isMobile || isShortDialog;
    final dialogBodyHeight = (screenSize.height -
            viewInsets.bottom -
            (isShortDialog ? 104.0 : (isMobile ? 132.0 : 164.0)))
        .clamp(180.0, isMobile ? 620.0 : 680.0);

    return PopScope(
      canPop: _breadcrumbs.length <= 1,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (!_stepBackFolderIfPossible()) {
          Navigator.of(context).pop();
        }
      },
      child: Focus(
        canRequestFocus: false,
        onKeyEvent: (node, event) {
          if (event is KeyDownEvent &&
              (event.logicalKey == LogicalKeyboardKey.goBack ||
                  event.logicalKey == LogicalKeyboardKey.escape ||
                  event.logicalKey == LogicalKeyboardKey.browserBack)) {
            if (_stepBackFolderIfPossible()) {
              return KeyEventResult.handled;
            }
          }
          return KeyEventResult.ignored;
        },
        child: AlertDialog(
          backgroundColor: VideoPlatformTheme.bgElevated,
          insetPadding: EdgeInsets.symmetric(
            horizontal: compactChrome ? 10 : 24,
            vertical: isShortDialog ? 6 : (isMobile ? 12 : 24),
          ),
          titlePadding: EdgeInsets.fromLTRB(
            compactChrome ? 14 : 20,
            isShortDialog ? 8 : 12,
            compactChrome ? 8 : 14,
            isShortDialog ? 2 : 4,
          ),
          contentPadding: EdgeInsets.fromLTRB(
            compactChrome ? 12 : 20,
            isShortDialog ? 4 : 8,
            compactChrome ? 12 : 20,
            isShortDialog ? 4 : 8,
          ),
          actionsPadding: EdgeInsets.fromLTRB(
            compactChrome ? 12 : 20,
            isShortDialog ? 2 : 4,
            compactChrome ? 12 : 20,
            isShortDialog ? 6 : 12,
          ),
          title: Row(
            children: [
              Icon(
                Icons.folder_special_rounded,
                color: VideoPlatformTheme.accent,
                size: isShortDialog ? 18 : 20,
              ),
              const SizedBox(width: 8),
              Expanded(
                child:
                    isShortDialog
                        ? Text(
                          '自选音乐目录 / 压缩包 · 共 ${_entries.length} 项 ($dirCount 文件夹 · $audioInCurrentDir 首音频)',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w800,
                            color: VideoPlatformTheme.textPrimary,
                          ),
                        )
                        : Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              isMobile
                                  ? '自选音乐目录 / 压缩包'
                                  : '自选音乐文件夹 / 压缩包 (支持 115 · AList · WebDAV · 本地)',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: isMobile ? 14.5 : 15.5,
                                fontWeight: FontWeight.w800,
                                color: VideoPlatformTheme.textPrimary,
                              ),
                            ),
                            Text(
                              '共 ${_entries.length} 项（$dirCount 个文件夹 · $archivesInCurrentDir 个压缩包 · $audioInCurrentDir 首音频）',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 11.5,
                                color: VideoPlatformTheme.textSecondary,
                              ),
                            ),
                          ],
                        ),
              ),
              IconButton(
                visualDensity: VisualDensity.compact,
                tooltip: '刷新当前目录',
                onPressed:
                    () => _loadDir(
                      _currentPath,
                      title: _currentTitle,
                      pushCrumb: false,
                    ),
                icon: const Icon(Icons.refresh_rounded, size: 18),
              ),
              IconButton(
                visualDensity: VisualDensity.compact,
                onPressed: () => Navigator.of(context).pop(),
                icon: const Icon(Icons.close_rounded, size: 20),
              ),
            ],
          ),
          content: SizedBox(
            width: 980,
            height: dialogBodyHeight,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // 1. Storage Mount Switcher Strip
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      for (final m in mounts)
                        Padding(
                          padding: const EdgeInsets.only(right: 8),
                          child: StatefulBuilder(
                            builder: (mCtx, setMState) {
                              final isSelected = activeMount?.id == m.id;
                              return TvInkWell(
                                borderRadius: BorderRadius.circular(18),
                                onFocusChange: (_) {
                                  if (mCtx.mounted) setMState(() {});
                                },
                                onTap: () => _selectMount(m),
                                child: Builder(
                                  builder: (ctx) {
                                    final isFocused =
                                        Focus.of(ctx).hasPrimaryFocus;
                                    return AnimatedContainer(
                                      duration: const Duration(
                                        milliseconds: 140,
                                      ),
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 12,
                                        vertical: 6,
                                      ),
                                      decoration: BoxDecoration(
                                        color:
                                            isSelected
                                                ? (isFocused
                                                    ? VideoPlatformTheme
                                                        .accentHover
                                                    : VideoPlatformTheme.accent)
                                                : (isFocused
                                                    ? VideoPlatformTheme.accent
                                                        .withValues(alpha: 0.34)
                                                    : VideoPlatformTheme
                                                        .bgCard),
                                        borderRadius: BorderRadius.circular(18),
                                        border: Border.all(
                                          color:
                                              isFocused
                                                  ? const Color(0xFFFFE066)
                                                  : (isSelected
                                                      ? VideoPlatformTheme
                                                          .accent
                                                      : VideoPlatformTheme
                                                          .borderSubtle),
                                          width: 1.5,
                                        ),
                                        boxShadow:
                                            isFocused
                                                ? [
                                                  BoxShadow(
                                                    color: VideoPlatformTheme
                                                        .accent
                                                        .withValues(
                                                          alpha: 0.55,
                                                        ),
                                                    blurRadius: 10,
                                                    spreadRadius: 1,
                                                  ),
                                                ]
                                                : null,
                                      ),
                                      child: Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          Icon(
                                            switch (m.kind) {
                                              StorageSourceKind.server =>
                                                Icons.dns_rounded,
                                              StorageSourceKind.alist =>
                                                Icons.cloud_circle_rounded,
                                              StorageSourceKind.webdav =>
                                                Icons.language_rounded,
                                              StorageSourceKind.smb =>
                                                Icons.lan_rounded,
                                              StorageSourceKind.cloud115 =>
                                                Icons.cloud_done_rounded,
                                              StorageSourceKind.localCache =>
                                                Icons.folder_special_rounded,
                                            },
                                            size: 14,
                                            color:
                                                (isSelected || isFocused)
                                                    ? Colors.white
                                                    : VideoPlatformTheme.accent,
                                          ),
                                          const SizedBox(width: 6),
                                          Text(
                                            m.name,
                                            style: TextStyle(
                                              fontSize: 12.5,
                                              fontWeight:
                                                  (isSelected || isFocused)
                                                      ? FontWeight.w700
                                                      : FontWeight.w500,
                                              color:
                                                  (isSelected || isFocused)
                                                      ? Colors.white
                                                      : VideoPlatformTheme
                                                          .textPrimary,
                                            ),
                                          ),
                                        ],
                                      ),
                                    );
                                  },
                                ),
                              );
                            },
                          ),
                        ),
                    ],
                  ),
                ),
                const SizedBox(height: 8),
                // 2. Breadcrumb + "Select Current Folder" + "Save to Favorites" Bar
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 6,
                  ),
                  decoration: BoxDecoration(
                    color: VideoPlatformTheme.bgCard,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: VideoPlatformTheme.borderSubtle),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Row(
                        children: [
                          if (_breadcrumbs.length >= 2)
                            Padding(
                              padding: const EdgeInsets.only(right: 6),
                              child: OutlinedButton.icon(
                                onPressed: _stepBackFolderIfPossible,
                                icon: const Icon(
                                  Icons.arrow_back_rounded,
                                  size: 14,
                                ),
                                label: const Text(
                                  '返回上级',
                                  style: TextStyle(fontSize: 11.5),
                                ),
                              ),
                            ),
                          Expanded(
                            child: SingleChildScrollView(
                              scrollDirection: Axis.horizontal,
                              child: Row(
                                children: [
                                  for (
                                    int i = 0;
                                    i < _breadcrumbs.length;
                                    i++
                                  ) ...[
                                    if (i > 0)
                                      Padding(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 4,
                                        ),
                                        child: Icon(
                                          Icons.chevron_right_rounded,
                                          size: 15,
                                          color: VideoPlatformTheme.textMuted,
                                        ),
                                      ),
                                    StatefulBuilder(
                                      builder: (crumbCtx, setCrumbState) {
                                        return TvInkWell(
                                          borderRadius: BorderRadius.circular(
                                            5,
                                          ),
                                          onFocusChange: (_) {
                                            if (crumbCtx.mounted) {
                                              setCrumbState(() {});
                                            }
                                          },
                                          onTap:
                                              () => _loadDir(
                                                _breadcrumbs[i].path,
                                                title: _breadcrumbs[i].title,
                                              ),
                                          child: Builder(
                                            builder: (ctx) {
                                              final isFocused =
                                                  Focus.of(ctx).hasPrimaryFocus;
                                              return Container(
                                                padding:
                                                    const EdgeInsets.symmetric(
                                                      horizontal: 6,
                                                      vertical: 2,
                                                    ),
                                                decoration: BoxDecoration(
                                                  color:
                                                      isFocused
                                                          ? VideoPlatformTheme
                                                              .accent
                                                              .withValues(
                                                                alpha: 0.34,
                                                              )
                                                          : Colors.transparent,
                                                  borderRadius:
                                                      BorderRadius.circular(5),
                                                  border: Border.all(
                                                    color:
                                                        isFocused
                                                            ? const Color(
                                                              0xFFFFE066,
                                                            )
                                                            : Colors
                                                                .transparent,
                                                    width: 1.5,
                                                  ),
                                                ),
                                                child: Text(
                                                  _breadcrumbs[i].title,
                                                  style: TextStyle(
                                                    fontSize: 12.5,
                                                    fontWeight:
                                                        (i ==
                                                                    _breadcrumbs
                                                                            .length -
                                                                        1 ||
                                                                isFocused)
                                                            ? FontWeight.w700
                                                            : FontWeight.w400,
                                                    color:
                                                        isFocused
                                                            ? Colors.white
                                                            : (i ==
                                                                    _breadcrumbs
                                                                            .length -
                                                                        1
                                                                ? VideoPlatformTheme
                                                                    .accent
                                                                : VideoPlatformTheme
                                                                    .textSecondary),
                                                  ),
                                                ),
                                              );
                                            },
                                          ),
                                        );
                                      },
                                    ),
                                  ],
                                ],
                              ),
                            ),
                          ),
                          if (!isMobile && activeMount != null) ...[
                            const SizedBox(width: 8),
                            SizedBox(
                              width: 210,
                              height: 28,
                              child: TextField(
                                controller: _searchCtrl,
                                textInputAction: TextInputAction.search,
                                onChanged:
                                    (v) => setState(() {
                                      _searchQuery = v;
                                      if (v.trim().isEmpty) {
                                        _cloudSearchEntries = null;
                                      }
                                    }),
                                onSubmitted: (_) => _runCloudSubtreeSearch(),
                                style: const TextStyle(fontSize: 12),
                                decoration: InputDecoration(
                                  hintText:
                                      _supportsFastCloudSearch
                                          ? '筛选或回车云端秒搜...'
                                          : '快速筛选文件夹或音乐...',
                                  prefixIcon: const Icon(
                                    Icons.search_rounded,
                                    size: 15,
                                  ),
                                  suffixIcon:
                                      _searchQuery.isNotEmpty
                                          ? IconButton(
                                            icon: const Icon(
                                              Icons.clear_rounded,
                                              size: 13,
                                            ),
                                            onPressed: () {
                                              _searchCtrl.clear();
                                              setState(() {
                                                _searchQuery = '';
                                                _cloudSearchEntries = null;
                                              });
                                            },
                                          )
                                          : null,
                                  contentPadding: const EdgeInsets.symmetric(
                                    horizontal: 8,
                                  ),
                                  border: OutlineInputBorder(
                                    borderRadius: BorderRadius.circular(14),
                                  ),
                                ),
                              ),
                            ),
                            if (_searchQuery.trim().isNotEmpty) ...[
                              const SizedBox(width: 4),
                              IconButton(
                                visualDensity: VisualDensity.compact,
                                tooltip: '在当前目录及子目录中云端快搜',
                                onPressed:
                                    _isCloudSearching
                                        ? null
                                        : _runCloudSubtreeSearch,
                                icon: Icon(
                                  Icons.travel_explore_rounded,
                                  size: 16,
                                  color: VideoPlatformTheme.accent,
                                ),
                              ),
                            ],
                            const SizedBox(width: 6),
                            OutlinedButton.icon(
                              onPressed: () {
                                final item = _currentDirectoryAsItem();
                                _ctrl.addOrToggleSavedMusicFolder(item);
                                setState(() {});
                              },
                              icon: Icon(
                                _ctrl.isMusicFolderSaved(
                                      activeMount.id,
                                      _currentPath,
                                    )
                                    ? Icons.star_rounded
                                    : Icons.star_border_rounded,
                                size: 15,
                                color: VideoPlatformTheme.warning,
                              ),
                              label: Text(
                                _ctrl.isMusicFolderSaved(
                                      activeMount.id,
                                      _currentPath,
                                    )
                                    ? '已存常用'
                                    : '存为常用目录',
                                style: const TextStyle(fontSize: 11.5),
                              ),
                            ),
                            const SizedBox(width: 6),
                            OutlinedButton.icon(
                              onPressed:
                                  () => _toggleSelection(
                                    _currentDirectoryAsItem(),
                                  ),
                              icon: Icon(
                                _isSelected(activeMount.id, _currentPath)
                                    ? Icons.check_box_rounded
                                    : Icons.add_box_outlined,
                                size: 15,
                                color:
                                    _isSelected(activeMount.id, _currentPath)
                                        ? VideoPlatformTheme.accent
                                        : null,
                              ),
                              label: Text(
                                _isSelected(activeMount.id, _currentPath)
                                    ? '已选当前目录'
                                    : '勾选当前目录 ($audioInCurrentDir首 / $archivesInCurrentDir包)',
                                style: const TextStyle(fontSize: 11.5),
                              ),
                            ),
                          ],
                        ],
                      ),
                      if (isMobile && activeMount != null) ...[
                        const SizedBox(height: 6),
                        Wrap(
                          spacing: 6,
                          runSpacing: 6,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            SizedBox(
                              width: 165,
                              height: 28,
                              child: TextField(
                                controller: _searchCtrl,
                                textInputAction: TextInputAction.search,
                                onChanged:
                                    (v) => setState(() {
                                      _searchQuery = v;
                                      if (v.trim().isEmpty) {
                                        _cloudSearchEntries = null;
                                      }
                                    }),
                                onSubmitted: (_) => _runCloudSubtreeSearch(),
                                style: const TextStyle(fontSize: 11.5),
                                decoration: InputDecoration(
                                  hintText:
                                      _supportsFastCloudSearch
                                          ? '筛选/回车云端搜...'
                                          : '筛选目录/音乐...',
                                  prefixIcon: const Icon(
                                    Icons.search_rounded,
                                    size: 14,
                                  ),
                                  contentPadding: const EdgeInsets.symmetric(
                                    horizontal: 8,
                                  ),
                                  border: OutlineInputBorder(
                                    borderRadius: BorderRadius.circular(14),
                                  ),
                                ),
                              ),
                            ),
                            if (_searchQuery.trim().isNotEmpty)
                              IconButton(
                                visualDensity: VisualDensity.compact,
                                tooltip: '云端快搜子目录',
                                onPressed:
                                    _isCloudSearching
                                        ? null
                                        : _runCloudSubtreeSearch,
                                icon: Icon(
                                  Icons.travel_explore_rounded,
                                  size: 15,
                                  color: VideoPlatformTheme.accent,
                                ),
                              ),
                            OutlinedButton.icon(
                              onPressed: () {
                                final item = _currentDirectoryAsItem();
                                _ctrl.addOrToggleSavedMusicFolder(item);
                                setState(() {});
                              },
                              icon: Icon(
                                _ctrl.isMusicFolderSaved(
                                      activeMount.id,
                                      _currentPath,
                                    )
                                    ? Icons.star_rounded
                                    : Icons.star_border_rounded,
                                size: 14,
                                color: VideoPlatformTheme.warning,
                              ),
                              label: Text(
                                _ctrl.isMusicFolderSaved(
                                      activeMount.id,
                                      _currentPath,
                                    )
                                    ? '已存常用'
                                    : '存为常用',
                                style: const TextStyle(fontSize: 11.5),
                              ),
                            ),
                            FilledButton.tonalIcon(
                              style: FilledButton.styleFrom(
                                backgroundColor:
                                    _isSelected(activeMount.id, _currentPath)
                                        ? VideoPlatformTheme.accent.withValues(
                                          alpha: 0.25,
                                        )
                                        : null,
                              ),
                              onPressed:
                                  () => _toggleSelection(
                                    _currentDirectoryAsItem(),
                                  ),
                              icon: Icon(
                                _isSelected(activeMount.id, _currentPath)
                                    ? Icons.check_box_rounded
                                    : Icons.add_box_outlined,
                                size: 14,
                              ),
                              label: Text(
                                _isSelected(activeMount.id, _currentPath)
                                    ? '已选当前目录'
                                    : '勾选当前目录 ($audioInCurrentDir首/$archivesInCurrentDir包)',
                                style: const TextStyle(fontSize: 11.5),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ],
                  ),
                ),
                const SizedBox(height: 8),
                if (_cloudSearchEntries != null) ...[
                  Padding(
                    padding: const EdgeInsets.only(bottom: 6),
                    child: Row(
                      children: [
                        Icon(
                          Icons.bolt_rounded,
                          size: 15,
                          color: VideoPlatformTheme.accent,
                        ),
                        const SizedBox(width: 4),
                        Expanded(
                          child: Text(
                            '子目录/云端快搜「${_searchQuery.trim()}」结果：共 ${_cloudSearchEntries!.length} 项',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w700,
                              color: VideoPlatformTheme.accent,
                            ),
                          ),
                        ),
                        TextButton.icon(
                          style: TextButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            padding: const EdgeInsets.symmetric(horizontal: 8),
                          ),
                          onPressed:
                              () => setState(() => _cloudSearchEntries = null),
                          icon: const Icon(Icons.undo_rounded, size: 14),
                          label: const Text(
                            '返回当前层级',
                            style: TextStyle(fontSize: 11.5),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
                // 3. Directory & Archive Browser List
                Expanded(
                  child: Container(
                    decoration: BoxDecoration(
                      color: VideoPlatformTheme.bgCard,
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(
                        color: VideoPlatformTheme.borderSubtle,
                      ),
                    ),
                    child:
                        (_isLoading || _isCloudSearching)
                            ? Center(
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  CircularProgressIndicator(
                                    color: VideoPlatformTheme.accent,
                                  ),
                                  const SizedBox(height: 10),
                                  Text(
                                    _isCloudSearching
                                        ? '⚡ 正在快速检索子目录与云端索引...'
                                        : '正在完整加载目录与全部分页文件夹...',
                                    style: TextStyle(
                                      fontSize: 12.5,
                                      color: VideoPlatformTheme.textSecondary,
                                    ),
                                  ),
                                ],
                              ),
                            )
                            : (_error != null
                                ? Center(
                                  child: Padding(
                                    padding: const EdgeInsets.all(16),
                                    child: Column(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Text(
                                          '加载目录失败：$_error',
                                          textAlign: TextAlign.center,
                                          style: TextStyle(
                                            color: VideoPlatformTheme.danger,
                                          ),
                                        ),
                                        const SizedBox(height: 12),
                                        Row(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            if (activeMount?.kind ==
                                                StorageSourceKind.cloud115) ...[
                                              FilledButton.icon(
                                                onPressed: () async {
                                                  final ok =
                                                      await show115QuickLoginDialog(
                                                        context: context,
                                                        api:
                                                            _ctrl
                                                                .boundAppState
                                                                ?.api,
                                                      );
                                                  if (ok && mounted) {
                                                    await _loadDir(
                                                      _currentPath.isEmpty
                                                          ? '0'
                                                          : _currentPath,
                                                      title: _currentTitle,
                                                      pushCrumb: false,
                                                    );
                                                  }
                                                },
                                                icon: const Icon(
                                                  Icons.qr_code_scanner_rounded,
                                                  size: 16,
                                                ),
                                                label: const Text(
                                                  '立即扫码登录 115 网盘',
                                                ),
                                              ),
                                              const SizedBox(width: 8),
                                            ],
                                            OutlinedButton.icon(
                                              onPressed:
                                                  () => _loadDir(
                                                    _currentPath,
                                                    title: _currentTitle,
                                                    pushCrumb: false,
                                                  ),
                                              icon: const Icon(
                                                Icons.refresh_rounded,
                                                size: 16,
                                              ),
                                              label: const Text('重试'),
                                            ),
                                          ],
                                        ),
                                      ],
                                    ),
                                  ),
                                )
                                : (filteredEntries.isEmpty
                                    ? Center(
                                      child: Padding(
                                        padding: const EdgeInsets.all(16),
                                        child: Column(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            Text(
                                              _searchQuery.isEmpty
                                                  ? '当前目录下暂无子文件夹或音频文件'
                                                  : (_cloudSearchEntries != null
                                                      ? '在当前目录及全部子目录中均未找到「$_searchQuery」'
                                                      : '当前层级未找到匹配「$_searchQuery」的文件夹或音频'),
                                              textAlign: TextAlign.center,
                                              style: TextStyle(
                                                fontSize: 13,
                                                color:
                                                    VideoPlatformTheme
                                                        .textMuted,
                                              ),
                                            ),
                                            if (_searchQuery
                                                    .trim()
                                                    .isNotEmpty &&
                                                _cloudSearchEntries ==
                                                    null) ...[
                                              const SizedBox(height: 12),
                                              FilledButton.icon(
                                                onPressed:
                                                    _runCloudSubtreeSearch,
                                                icon: const Icon(
                                                  Icons.bolt_rounded,
                                                  size: 17,
                                                ),
                                                label: Text(
                                                  _supportsFastCloudSearch
                                                      ? '在子目录与云端引擎中秒搜「${_searchQuery.trim()}」'
                                                      : '在全部子目录中搜索「${_searchQuery.trim()}」',
                                                ),
                                              ),
                                            ],
                                          ],
                                        ),
                                      ),
                                    )
                                    : ListView.separated(
                                      padding: const EdgeInsets.all(6),
                                      itemCount: filteredEntries.length,
                                      separatorBuilder:
                                          (_, __) => Divider(
                                            height: 1,
                                            color:
                                                VideoPlatformTheme.borderSubtle,
                                          ),
                                      itemBuilder: (context, idx) {
                                        final e = filteredEntries[idx];
                                        final isSelectable =
                                            e.isDir ||
                                            e.isStreamableMusicArchive ||
                                            e.isAudio;
                                        final checked =
                                            activeMount != null &&
                                            _isSelected(activeMount.id, e.path);
                                        final audioMeta =
                                            e.isAudio
                                                ? CloudMusicController.parseTrackMetadata(
                                                  e,
                                                  fallbackArtist:
                                                      _breadcrumbs.isNotEmpty
                                                          ? _breadcrumbs
                                                              .last
                                                              .title
                                                          : '',
                                                )
                                                : null;

                                        return StatefulBuilder(
                                          builder: (rowCtx, setRowState) {
                                            return Focus(
                                              canRequestFocus: false,
                                              onFocusChange: (_) {
                                                if (rowCtx.mounted)
                                                  setRowState(() {});
                                              },
                                              child: Builder(
                                                builder: (ctx) {
                                                  final isFocused =
                                                      Focus.of(ctx).hasFocus;
                                                  return Container(
                                                    decoration: BoxDecoration(
                                                      color:
                                                          isFocused
                                                              ? VideoPlatformTheme
                                                                  .accent
                                                                  .withValues(
                                                                    alpha: 0.24,
                                                                  )
                                                              : (checked
                                                                  ? VideoPlatformTheme
                                                                      .accent
                                                                      .withValues(
                                                                        alpha:
                                                                            0.14,
                                                                      )
                                                                  : Colors
                                                                      .transparent),
                                                      borderRadius:
                                                          BorderRadius.circular(
                                                            8,
                                                          ),
                                                      border: Border.all(
                                                        color:
                                                            isFocused
                                                                ? const Color(
                                                                  0xFFFFE066,
                                                                )
                                                                : (checked
                                                                    ? VideoPlatformTheme
                                                                        .accent
                                                                    : Colors
                                                                        .transparent),
                                                        width: 1.5,
                                                      ),
                                                    ),
                                                    child: ListTile(
                                                      dense: true,
                                                      autofocus: idx == 0,
                                                      focusColor:
                                                          VideoPlatformTheme
                                                              .accent
                                                              .withValues(
                                                                alpha: 0.28,
                                                              ),
                                                      shape: RoundedRectangleBorder(
                                                        borderRadius:
                                                            BorderRadius.circular(
                                                              8,
                                                            ),
                                                      ),
                                                      contentPadding:
                                                          EdgeInsets.symmetric(
                                                            horizontal:
                                                                isMobile
                                                                    ? 8
                                                                    : 12,
                                                          ),
                                                      leading: Icon(
                                                        e.isDir
                                                            ? Icons
                                                                .folder_rounded
                                                            : (e.isStreamableMusicArchive
                                                                ? Icons
                                                                    .folder_zip_rounded
                                                                : (e.isAudio
                                                                    ? Icons
                                                                        .audiotrack_rounded
                                                                    : Icons
                                                                        .insert_drive_file_outlined)),
                                                        color:
                                                            e.isDir
                                                                ? VideoPlatformTheme
                                                                    .warning
                                                                : (e.isStreamableMusicArchive
                                                                    ? VideoPlatformTheme
                                                                        .badgeHot
                                                                    : (e.isAudio
                                                                        ? VideoPlatformTheme
                                                                            .accent
                                                                        : VideoPlatformTheme
                                                                            .textMuted)),
                                                      ),
                                                      title: Text(
                                                        audioMeta != null
                                                            ? audioMeta.title
                                                            : e.name,
                                                        maxLines:
                                                            e.isDir ? 2 : 1,
                                                        overflow:
                                                            TextOverflow
                                                                .ellipsis,
                                                        style: TextStyle(
                                                          fontSize: 13,
                                                          fontWeight:
                                                              (isFocused ||
                                                                      checked)
                                                                  ? FontWeight
                                                                      .w700
                                                                  : FontWeight
                                                                      .w600,
                                                          color:
                                                              isFocused
                                                                  ? Colors.white
                                                                  : VideoPlatformTheme
                                                                      .textPrimary,
                                                        ),
                                                      ),
                                                      subtitle: Text(
                                                        e.isDir
                                                            ? '文件夹 · 点击进入，右侧可勾选目录'
                                                            : (e.isStreamableMusicArchive
                                                                ? '压缩包 (${e.formattedSize}) · 免整包下载直读音乐'
                                                                : '${audioMeta != null && audioMeta.artist.isNotEmpty ? "${audioMeta.artist} · " : ""}${audioMeta?.qualityTag ?? e.typeTagText} · ${e.formattedSize}'),
                                                        maxLines: 1,
                                                        overflow:
                                                            TextOverflow
                                                                .ellipsis,
                                                        style: TextStyle(
                                                          fontSize: 11,
                                                          color:
                                                              isFocused
                                                                  ? Colors
                                                                      .white70
                                                                  : VideoPlatformTheme
                                                                      .textMuted,
                                                        ),
                                                      ),
                                                      onTap: () {
                                                        if (e.isDir) {
                                                          _loadDir(
                                                            e.path,
                                                            title: e.name,
                                                          );
                                                        } else if (isSelectable &&
                                                            activeMount !=
                                                                null) {
                                                          _toggleSelection(
                                                            SavedMusicFolderItem(
                                                              mountId:
                                                                  activeMount
                                                                      .id,
                                                              mountName:
                                                                  activeMount
                                                                      .name,
                                                              sourceKind:
                                                                  activeMount
                                                                      .kind,
                                                              path: e.path,
                                                              title: e.name,
                                                              isArchive:
                                                                  e.isStreamableMusicArchive,
                                                              size: e.size,
                                                              pickcode115:
                                                                  e.pickcode115,
                                                            ),
                                                          );
                                                        }
                                                      },
                                                      trailing:
                                                          (isSelectable &&
                                                                  activeMount !=
                                                                      null)
                                                              ? Row(
                                                                mainAxisSize:
                                                                    MainAxisSize
                                                                        .min,
                                                                children: [
                                                                  if (e.isDir ||
                                                                      e.isStreamableMusicArchive)
                                                                    IconButton(
                                                                      visualDensity:
                                                                          VisualDensity
                                                                              .compact,
                                                                      tooltip:
                                                                          '加入常用音乐源',
                                                                      onPressed: () {
                                                                        _ctrl.addOrToggleSavedMusicFolder(
                                                                          SavedMusicFolderItem(
                                                                            mountId:
                                                                                activeMount.id,
                                                                            mountName:
                                                                                activeMount.name,
                                                                            sourceKind:
                                                                                activeMount.kind,
                                                                            path:
                                                                                e.path,
                                                                            title:
                                                                                e.name,
                                                                            isArchive:
                                                                                e.isStreamableMusicArchive,
                                                                            size:
                                                                                e.size,
                                                                            pickcode115:
                                                                                e.pickcode115,
                                                                          ),
                                                                        );
                                                                        setState(
                                                                          () {},
                                                                        );
                                                                      },
                                                                      icon: Icon(
                                                                        _ctrl.isMusicFolderSaved(
                                                                              activeMount.id,
                                                                              e.path,
                                                                            )
                                                                            ? Icons.star_rounded
                                                                            : Icons.star_border_rounded,
                                                                        size:
                                                                            18,
                                                                        color:
                                                                            VideoPlatformTheme.warning,
                                                                      ),
                                                                    ),
                                                                  const SizedBox(
                                                                    width: 4,
                                                                  ),
                                                                  TvInkWell(
                                                                    borderRadius:
                                                                        BorderRadius.circular(
                                                                          8,
                                                                        ),
                                                                    onTap: () {
                                                                      _toggleSelection(
                                                                        SavedMusicFolderItem(
                                                                          mountId:
                                                                              activeMount.id,
                                                                          mountName:
                                                                              activeMount.name,
                                                                          sourceKind:
                                                                              activeMount.kind,
                                                                          path:
                                                                              e.path,
                                                                          title:
                                                                              e.name,
                                                                          isArchive:
                                                                              e.isStreamableMusicArchive,
                                                                          size:
                                                                              e.size,
                                                                          pickcode115:
                                                                              e.pickcode115,
                                                                        ),
                                                                      );
                                                                    },
                                                                    child: Builder(
                                                                      builder: (
                                                                        chkCtx,
                                                                      ) {
                                                                        final isChkFocused =
                                                                            Focus.of(
                                                                              chkCtx,
                                                                            ).hasPrimaryFocus;
                                                                        return Container(
                                                                          padding: const EdgeInsets.symmetric(
                                                                            horizontal:
                                                                                9,
                                                                            vertical:
                                                                                5,
                                                                          ),
                                                                          decoration: BoxDecoration(
                                                                            color:
                                                                                isChkFocused
                                                                                    ? VideoPlatformTheme.accent
                                                                                    : (checked
                                                                                        ? VideoPlatformTheme.accent.withValues(
                                                                                          alpha:
                                                                                              0.22,
                                                                                        )
                                                                                        : VideoPlatformTheme.bgElevated),
                                                                            borderRadius: BorderRadius.circular(
                                                                              8,
                                                                            ),
                                                                            border: Border.all(
                                                                              color:
                                                                                  isChkFocused
                                                                                      ? const Color(
                                                                                        0xFFFFE066,
                                                                                      )
                                                                                      : (checked
                                                                                          ? VideoPlatformTheme.accent
                                                                                          : VideoPlatformTheme.borderStrong),
                                                                              width:
                                                                                  1.5,
                                                                            ),
                                                                          ),
                                                                          child: Row(
                                                                            mainAxisSize:
                                                                                MainAxisSize.min,
                                                                            children: [
                                                                              Icon(
                                                                                checked
                                                                                    ? Icons.check_box_rounded
                                                                                    : Icons.check_box_outline_blank_rounded,
                                                                                size:
                                                                                    16,
                                                                                color:
                                                                                    isChkFocused
                                                                                        ? Colors.white
                                                                                        : (checked
                                                                                            ? VideoPlatformTheme.accent
                                                                                            : VideoPlatformTheme.textSecondary),
                                                                              ),
                                                                              const SizedBox(
                                                                                width:
                                                                                    4,
                                                                              ),
                                                                              Text(
                                                                                checked
                                                                                    ? '已选'
                                                                                    : '勾选',
                                                                                style: TextStyle(
                                                                                  fontSize:
                                                                                      11.5,
                                                                                  fontWeight:
                                                                                      FontWeight.w700,
                                                                                  color:
                                                                                      isChkFocused
                                                                                          ? Colors.white
                                                                                          : (checked
                                                                                              ? VideoPlatformTheme.accent
                                                                                              : VideoPlatformTheme.textSecondary),
                                                                                ),
                                                                              ),
                                                                            ],
                                                                          ),
                                                                        );
                                                                      },
                                                                    ),
                                                                  ),
                                                                ],
                                                              )
                                                              : null,
                                                    ),
                                                  );
                                                },
                                              ),
                                            );
                                          },
                                        );
                                      },
                                    ))),
                  ),
                ),
                const SizedBox(height: 6),
                // 4. Selected Folders / Archives Summary + Recursive Checkbox
                Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  alignment: WrapAlignment.spaceBetween,
                  children: [
                    StatefulBuilder(
                      builder: (recCtx, setRecState) {
                        return TvInkWell(
                          borderRadius: BorderRadius.circular(6),
                          onFocusChange: (_) {
                            if (recCtx.mounted) setRecState(() {});
                          },
                          onTap:
                              () => setState(
                                () => _includeSubfolders = !_includeSubfolders,
                              ),
                          child: Builder(
                            builder: (ctx) {
                              final isFocused = Focus.of(ctx).hasPrimaryFocus;
                              return Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 6,
                                  vertical: 2,
                                ),
                                decoration: BoxDecoration(
                                  color:
                                      isFocused
                                          ? VideoPlatformTheme.accent
                                              .withValues(alpha: 0.28)
                                          : Colors.transparent,
                                  borderRadius: BorderRadius.circular(6),
                                  border: Border.all(
                                    color:
                                        isFocused
                                            ? const Color(0xFFFFE066)
                                            : Colors.transparent,
                                    width: 1.5,
                                  ),
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    SizedBox(
                                      width: 24,
                                      height: 24,
                                      child: ExcludeFocus(
                                        child: Checkbox(
                                          visualDensity: VisualDensity.compact,
                                          value: _includeSubfolders,
                                          activeColor:
                                              VideoPlatformTheme.accent,
                                          onChanged:
                                              (v) => setState(
                                                () =>
                                                    _includeSubfolders =
                                                        v ?? true,
                                              ),
                                        ),
                                      ),
                                    ),
                                    const SizedBox(width: 4),
                                    Flexible(
                                      child: Text(
                                        isMobile
                                            ? '递归扫描子目录与压缩包'
                                            : '自动递归扫描子目录与内部 .zip / .tar 音乐压缩包',
                                        style: TextStyle(
                                          fontSize: 12,
                                          fontWeight:
                                              isFocused
                                                  ? FontWeight.w700
                                                  : FontWeight.w400,
                                          color:
                                              isFocused
                                                  ? Colors.white
                                                  : VideoPlatformTheme
                                                      .textSecondary,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              );
                            },
                          ),
                        );
                      },
                    ),
                    Text(
                      _selectedItems.isEmpty
                          ? (isMobile ? '默认扫描当前打开目录' : '未勾选特定项（默认将扫描当前打开的目录）')
                          : '已选 ${_selectedItems.length} 个目录/压缩包',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                        color: VideoPlatformTheme.accent,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          actions:
              isMobile
                  ? [
                    SizedBox(
                      width: double.infinity,
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Row(
                            children: [
                              Expanded(
                                child: OutlinedButton.icon(
                                  style: OutlinedButton.styleFrom(
                                    visualDensity: VisualDensity.compact,
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 8,
                                      vertical: 8,
                                    ),
                                  ),
                                  onPressed: () async {
                                    final targets =
                                        _selectedItems.isNotEmpty
                                            ? List<SavedMusicFolderItem>.from(
                                              _selectedItems,
                                            )
                                            : (_activeMount != null
                                                ? [_currentDirectoryAsItem()]
                                                : const <
                                                  SavedMusicFolderItem
                                                >[]);
                                    if (targets.isEmpty) return;
                                    Navigator.of(context).pop();
                                    await showDialog<void>(
                                      context: context,
                                      builder:
                                          (_) => CloudMusicSmartPlaylistDialog(
                                            controller: _ctrl,
                                            initialSources: targets,
                                            initialTab: 0,
                                            initialIncludeSubfolders:
                                                _includeSubfolders,
                                          ),
                                    );
                                  },
                                  icon: const Icon(
                                    Icons.manage_search_rounded,
                                    size: 15,
                                  ),
                                  label: const Text(
                                    '搜人名/关键词建表',
                                    style: TextStyle(fontSize: 11.5),
                                  ),
                                ),
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: OutlinedButton.icon(
                                  style: OutlinedButton.styleFrom(
                                    visualDensity: VisualDensity.compact,
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 8,
                                      vertical: 8,
                                    ),
                                  ),
                                  onPressed: () async {
                                    final targets =
                                        _selectedItems.isNotEmpty
                                            ? List<SavedMusicFolderItem>.from(
                                              _selectedItems,
                                            )
                                            : (_activeMount != null
                                                ? [_currentDirectoryAsItem()]
                                                : const <
                                                  SavedMusicFolderItem
                                                >[]);
                                    if (targets.isEmpty) return;
                                    Navigator.of(context).pop();
                                    await showDialog<void>(
                                      context: context,
                                      builder:
                                          (_) => CloudMusicSmartPlaylistDialog(
                                            controller: _ctrl,
                                            initialSources: targets,
                                            initialTab: 1,
                                            initialIncludeSubfolders:
                                                _includeSubfolders,
                                          ),
                                    );
                                  },
                                  icon: const Icon(
                                    Icons.auto_awesome_rounded,
                                    size: 15,
                                  ),
                                  label: const Text(
                                    'AI 分类建表',
                                    style: TextStyle(fontSize: 11.5),
                                  ),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 6),
                          Row(
                            children: [
                              if (_breadcrumbs.length >= 2) ...[
                                TextButton.icon(
                                  style: TextButton.styleFrom(
                                    visualDensity: VisualDensity.compact,
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 8,
                                    ),
                                  ),
                                  onPressed: _stepBackFolderIfPossible,
                                  icon: const Icon(
                                    Icons.arrow_back_rounded,
                                    size: 14,
                                  ),
                                  label: const Text(
                                    '上级',
                                    style: TextStyle(fontSize: 12),
                                  ),
                                ),
                                const SizedBox(width: 4),
                              ],
                              Expanded(
                                child: OutlinedButton.icon(
                                  style: OutlinedButton.styleFrom(
                                    visualDensity: VisualDensity.compact,
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 8,
                                      vertical: 8,
                                    ),
                                  ),
                                  onPressed: () async {
                                    final targets =
                                        _selectedItems.isNotEmpty
                                            ? List<SavedMusicFolderItem>.from(
                                              _selectedItems,
                                            )
                                            : (_activeMount != null
                                                ? [_currentDirectoryAsItem()]
                                                : const <
                                                  SavedMusicFolderItem
                                                >[]);
                                    if (targets.isEmpty) return;
                                    Navigator.of(context).pop();
                                    await _ctrl.scanAndPlayFoldersOrArchives(
                                      sources: targets,
                                      shuffle: false,
                                      includeSubfolders: _includeSubfolders,
                                    );
                                  },
                                  icon: const Icon(
                                    Icons.play_arrow_rounded,
                                    size: 15,
                                  ),
                                  label: const Text(
                                    '顺序播放',
                                    style: TextStyle(fontSize: 12),
                                  ),
                                ),
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: FilledButton.icon(
                                  style: FilledButton.styleFrom(
                                    visualDensity: VisualDensity.compact,
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 8,
                                      vertical: 8,
                                    ),
                                  ),
                                  onPressed: () async {
                                    final targets =
                                        _selectedItems.isNotEmpty
                                            ? List<SavedMusicFolderItem>.from(
                                              _selectedItems,
                                            )
                                            : (_activeMount != null
                                                ? [_currentDirectoryAsItem()]
                                                : const <
                                                  SavedMusicFolderItem
                                                >[]);
                                    if (targets.isEmpty) return;
                                    Navigator.of(context).pop();
                                    await _ctrl.scanAndPlayFoldersOrArchives(
                                      sources: targets,
                                      shuffle: true,
                                      includeSubfolders: _includeSubfolders,
                                    );
                                  },
                                  icon: const Icon(
                                    Icons.shuffle_rounded,
                                    size: 15,
                                  ),
                                  label: Text(
                                    _selectedItems.isEmpty
                                        ? '随机播放当前目录'
                                        : '随机播放 (${_selectedItems.length})',
                                    style: const TextStyle(fontSize: 12),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ]
                  : [
                    if (_breadcrumbs.length >= 2)
                      TextButton.icon(
                        onPressed: _stepBackFolderIfPossible,
                        icon: const Icon(Icons.arrow_back_rounded, size: 15),
                        label: const Text('返回上级目录'),
                      ),
                    TextButton(
                      onPressed: () => Navigator.of(context).pop(),
                      child: const Text('关闭窗口'),
                    ),
                    OutlinedButton.icon(
                      onPressed: () async {
                        final targets =
                            _selectedItems.isNotEmpty
                                ? List<SavedMusicFolderItem>.from(
                                  _selectedItems,
                                )
                                : (_activeMount != null
                                    ? [_currentDirectoryAsItem()]
                                    : const <SavedMusicFolderItem>[]);
                        if (targets.isEmpty) return;
                        Navigator.of(context).pop();
                        await showDialog<void>(
                          context: context,
                          builder:
                              (_) => CloudMusicSmartPlaylistDialog(
                                controller: _ctrl,
                                initialSources: targets,
                                initialTab: 0,
                                initialIncludeSubfolders: _includeSubfolders,
                              ),
                        );
                      },
                      icon: const Icon(Icons.manage_search_rounded, size: 16),
                      label: const Text('查找人名/关键词新建列表'),
                    ),
                    OutlinedButton.icon(
                      onPressed: () async {
                        final targets =
                            _selectedItems.isNotEmpty
                                ? List<SavedMusicFolderItem>.from(
                                  _selectedItems,
                                )
                                : (_activeMount != null
                                    ? [_currentDirectoryAsItem()]
                                    : const <SavedMusicFolderItem>[]);
                        if (targets.isEmpty) return;
                        Navigator.of(context).pop();
                        await showDialog<void>(
                          context: context,
                          builder:
                              (_) => CloudMusicSmartPlaylistDialog(
                                controller: _ctrl,
                                initialSources: targets,
                                initialTab: 1,
                                initialIncludeSubfolders: _includeSubfolders,
                              ),
                        );
                      },
                      icon: const Icon(Icons.auto_awesome_rounded, size: 16),
                      label: const Text('AI 分析自动生成列表'),
                    ),
                    OutlinedButton.icon(
                      onPressed: () async {
                        final targets =
                            _selectedItems.isNotEmpty
                                ? List<SavedMusicFolderItem>.from(
                                  _selectedItems,
                                )
                                : (_activeMount != null
                                    ? [_currentDirectoryAsItem()]
                                    : const <SavedMusicFolderItem>[]);
                        if (targets.isEmpty) return;
                        Navigator.of(context).pop();
                        await _ctrl.scanAndPlayFoldersOrArchives(
                          sources: targets,
                          shuffle: false,
                          includeSubfolders: _includeSubfolders,
                        );
                      },
                      icon: const Icon(Icons.play_arrow_rounded, size: 16),
                      label: const Text('顺序播放所选'),
                    ),
                    FilledButton.icon(
                      onPressed: () async {
                        final targets =
                            _selectedItems.isNotEmpty
                                ? List<SavedMusicFolderItem>.from(
                                  _selectedItems,
                                )
                                : (_activeMount != null
                                    ? [_currentDirectoryAsItem()]
                                    : const <SavedMusicFolderItem>[]);
                        if (targets.isEmpty) return;
                        Navigator.of(context).pop();
                        await _ctrl.scanAndPlayFoldersOrArchives(
                          sources: targets,
                          shuffle: true,
                          includeSubfolders: _includeSubfolders,
                        );
                      },
                      icon: const Icon(Icons.shuffle_rounded, size: 16),
                      label: Text(
                        _selectedItems.isEmpty
                            ? '随机播放当前目录全部音乐'
                            : '随机播放 (${_selectedItems.length})',
                      ),
                    ),
                  ],
        ),
      ),
    );
  }
}

// =============================================================================
// 2. Archive (.zip / .cbz / .tar) Inner Music Browser Dialog (压缩包音乐浏览器)
// =============================================================================

class CloudArchiveMusicBrowserDialog extends StatefulWidget {
  final FileEntry archiveEntry;
  final CloudMusicController controller;
  final VoidCallback? onOpenFullscreenHall;

  const CloudArchiveMusicBrowserDialog({
    super.key,
    required this.archiveEntry,
    required this.controller,
    this.onOpenFullscreenHall,
  });

  @override
  State<CloudArchiveMusicBrowserDialog> createState() =>
      _CloudArchiveMusicBrowserDialogState();
}

class _CloudArchiveMusicBrowserDialogState
    extends State<CloudArchiveMusicBrowserDialog> {
  List<FileEntry> _allEntries = const [];
  List<FileEntry> _audioEntries = const [];
  bool _isLoading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _inspectArchive();
  }

  Future<void> _inspectArchive() async {
    try {
      final list = await CloudArchiveMusicService.instance
          .inspectArchiveEntries(
            archiveEntry: widget.archiveEntry,
            endpointResolver: widget.controller.resolveEntryEndpoint,
          );
      if (!mounted) return;
      setState(() {
        _allEntries = list;
        _audioEntries = list.where((e) => e.isAudio).toList();
        _isLoading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = '$e';
        _isLoading = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: VideoPlatformTheme.bgElevated,
      title: Row(
        children: [
          const Icon(
            Icons.folder_zip_rounded,
            color: Color(0xFFF97316),
            size: 22,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              '压缩包音乐直读：${widget.archiveEntry.name}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontSize: 15.5,
                fontWeight: FontWeight.w800,
              ),
            ),
          ),
          IconButton(
            onPressed: () => Navigator.of(context).pop(),
            icon: const Icon(Icons.close_rounded, size: 20),
          ),
        ],
      ),
      content: SizedBox(
        width: 680,
        height: 440,
        child:
            _isLoading
                ? Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      CircularProgressIndicator(
                        color: VideoPlatformTheme.accent,
                      ),
                      const SizedBox(height: 12),
                      Text(
                        '正在通过 HTTP Range 读取压缩包中央目录...',
                        style: TextStyle(
                          color: VideoPlatformTheme.textSecondary,
                        ),
                      ),
                    ],
                  ),
                )
                : (_error != null
                    ? Center(
                      child: Text(
                        '解析压缩包失败：$_error',
                        style: TextStyle(color: VideoPlatformTheme.danger),
                      ),
                    )
                    : (_audioEntries.isEmpty
                        ? Center(
                          child: Text(
                            '该压缩包内未发现可播放的音频文件 (.flac / .ape / .wav / .mp3 / .m4a 等)',
                            style: TextStyle(
                              color: VideoPlatformTheme.textSecondary,
                            ),
                          ),
                        )
                        : Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 12,
                                vertical: 8,
                              ),
                              decoration: BoxDecoration(
                                color: VideoPlatformTheme.accent.withValues(
                                  alpha: 0.14,
                                ),
                                borderRadius: BorderRadius.circular(8),
                              ),
                              child: Row(
                                children: [
                                  Icon(
                                    Icons.bolt_rounded,
                                    color: VideoPlatformTheme.accent,
                                    size: 18,
                                  ),
                                  const SizedBox(width: 6),
                                  Expanded(
                                    child: Text(
                                      '共发现 ${_audioEntries.length} 首音乐（总计 ${_allEntries.length} 个文件）· 免下载整包，点击任意曲目即按需分片解压播放',
                                      style: TextStyle(
                                        fontSize: 12,
                                        color: VideoPlatformTheme.accent,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(height: 8),
                            Expanded(
                              child: ListView.separated(
                                itemCount: _audioEntries.length,
                                separatorBuilder:
                                    (_, __) => Divider(
                                      height: 1,
                                      color: VideoPlatformTheme.borderSubtle,
                                    ),
                                itemBuilder: (context, idx) {
                                  final track = _audioEntries[idx];
                                  final meta =
                                      CloudMusicController.parseTrackMetadata(
                                        track,
                                        fallbackArtist:
                                            widget.archiveEntry.name,
                                      );
                                  return StatefulBuilder(
                                    builder: (arcRowCtx, setArcRowState) {
                                      return Focus(
                                        canRequestFocus: false,
                                        onFocusChange: (_) {
                                          if (arcRowCtx.mounted) {
                                            setArcRowState(() {});
                                          }
                                        },
                                        child: Builder(
                                          builder: (ctx) {
                                            final isFocused =
                                                Focus.of(ctx).hasFocus;
                                            return Container(
                                              decoration: BoxDecoration(
                                                color:
                                                    isFocused
                                                        ? VideoPlatformTheme
                                                            .accent
                                                            .withValues(
                                                              alpha: 0.24,
                                                            )
                                                        : Colors.transparent,
                                                borderRadius:
                                                    BorderRadius.circular(8),
                                                border:
                                                    isFocused
                                                        ? Border.all(
                                                          color: const Color(
                                                            0xFFFFE066,
                                                          ),
                                                          width: 2.2,
                                                        )
                                                        : null,
                                              ),
                                              child: ListTile(
                                                dense: true,
                                                autofocus: idx == 0,
                                                focusColor: VideoPlatformTheme
                                                    .accent
                                                    .withValues(alpha: 0.28),
                                                shape: RoundedRectangleBorder(
                                                  borderRadius:
                                                      BorderRadius.circular(8),
                                                ),
                                                leading: CircleAvatar(
                                                  radius: 14,
                                                  backgroundColor:
                                                      VideoPlatformTheme.accent
                                                          .withValues(
                                                            alpha: 0.2,
                                                          ),
                                                  child: Text(
                                                    '${idx + 1}',
                                                    style: TextStyle(
                                                      fontSize: 11,
                                                      color:
                                                          isFocused
                                                              ? Colors.white
                                                              : VideoPlatformTheme
                                                                  .accent,
                                                      fontWeight:
                                                          FontWeight.w700,
                                                    ),
                                                  ),
                                                ),
                                                title: Text(
                                                  meta.title,
                                                  maxLines: 1,
                                                  overflow:
                                                      TextOverflow.ellipsis,
                                                  style: TextStyle(
                                                    fontSize: 13.5,
                                                    fontWeight:
                                                        isFocused
                                                            ? FontWeight.w700
                                                            : FontWeight.w600,
                                                    color:
                                                        isFocused
                                                            ? Colors.white
                                                            : VideoPlatformTheme
                                                                .textPrimary,
                                                  ),
                                                ),
                                                subtitle: Text(
                                                  '${meta.artist.isNotEmpty ? "${meta.artist} · " : ""}${track.archiveInnerPath} · ${track.formattedSize}',
                                                  maxLines: 1,
                                                  overflow:
                                                      TextOverflow.ellipsis,
                                                  style: TextStyle(
                                                    fontSize: 11,
                                                    color:
                                                        isFocused
                                                            ? Colors.white70
                                                            : VideoPlatformTheme
                                                                .textMuted,
                                                  ),
                                                ),
                                                trailing: Icon(
                                                  Icons
                                                      .play_circle_fill_rounded,
                                                  color:
                                                      isFocused
                                                          ? Colors.white
                                                          : VideoPlatformTheme
                                                              .accent,
                                                  size: 22,
                                                ),
                                                onTap: () async {
                                                  Navigator.of(context).pop();
                                                  widget.controller
                                                      .registerDirectoryContext(
                                                        mounts:
                                                            widget
                                                                .controller
                                                                .availableMounts,
                                                        directoryEntries:
                                                            _allEntries,
                                                      );
                                                  await widget.controller
                                                      .playFromDirectory(
                                                        targetTrack: track,
                                                        directoryEntries:
                                                            _allEntries,
                                                        mounts:
                                                            widget
                                                                .controller
                                                                .availableMounts,
                                                      );
                                                  widget.onOpenFullscreenHall
                                                      ?.call();
                                                },
                                              ),
                                            );
                                          },
                                        ),
                                      );
                                    },
                                  );
                                },
                              ),
                            ),
                          ],
                        ))),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('关闭'),
        ),
        if (_audioEntries.isNotEmpty) ...[
          OutlinedButton.icon(
            onPressed: () async {
              Navigator.of(context).pop();
              widget.controller.registerDirectoryContext(
                mounts: widget.controller.availableMounts,
                directoryEntries: _allEntries,
              );
              await widget.controller.playFromDirectory(
                targetTrack: _audioEntries.first,
                directoryEntries: _allEntries,
                mounts: widget.controller.availableMounts,
                shuffle: false,
              );
              widget.onOpenFullscreenHall?.call();
            },
            icon: const Icon(Icons.play_arrow_rounded, size: 17),
            label: Text('顺序播放 (${_audioEntries.length})'),
          ),
          FilledButton.icon(
            style: FilledButton.styleFrom(
              backgroundColor: VideoPlatformTheme.accent,
              foregroundColor: Colors.white,
            ),
            onPressed: () async {
              Navigator.of(context).pop();
              widget.controller.registerDirectoryContext(
                mounts: widget.controller.availableMounts,
                directoryEntries: _allEntries,
              );
              await widget.controller.playFromDirectory(
                targetTrack: _audioEntries.first,
                directoryEntries: _allEntries,
                mounts: widget.controller.availableMounts,
                shuffle: true,
              );
              widget.onOpenFullscreenHall?.call();
            },
            icon: const Icon(Icons.shuffle_rounded, size: 17),
            label: Text('随机播放压缩包 (${_audioEntries.length})'),
          ),
        ],
      ],
    );
  }
}

// =============================================================================
// 3. Standalone Music Player Screen (音乐可以单独启动 - Tab 9 in MainShell)
// =============================================================================

class CloudMusicStandaloneScreen extends StatelessWidget {
  final AppState appState;

  const CloudMusicStandaloneScreen({super.key, required this.appState});

  @override
  Widget build(BuildContext context) {
    final controller = CloudMusicController(appState: appState);
    return CloudMusicHallBody(
      controller: controller,
      appState: appState,
      isStandalonePage: true,
    );
  }
}

// =============================================================================
// 4. Persistent Bottom Music Dock Bar (边听边逛115/AList目录)
// =============================================================================

class CloudMusicBottomDockBar extends StatelessWidget {
  final CloudMusicController controller;
  final VoidCallback onExpandFullscreen;

  const CloudMusicBottomDockBar({
    super.key,
    required this.controller,
    required this.onExpandFullscreen,
  });

  static String formatDuration(Duration d) {
    final totalSeconds = d.inSeconds.clamp(0, 359999);
    final h = totalSeconds ~/ 3600;
    final m = (totalSeconds % 3600) ~/ 60;
    final s = totalSeconds % 60;
    if (h > 0) {
      return '${h.toString().padLeft(2, '0')}:${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
    }
    return '${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
  }

  static IconData playModeIcon(String mode) {
    switch (mode) {
      case 'repeatOne':
        return Icons.repeat_one_rounded;
      case 'shuffle':
        return Icons.shuffle_rounded;
      case 'sequential':
        return Icons.playlist_play_rounded;
      case 'repeatAll':
      default:
        return Icons.repeat_rounded;
    }
  }

  static String playModeLabel(String mode) {
    switch (mode) {
      case 'repeatOne':
        return '单曲循环';
      case 'shuffle':
        return '随机播放';
      case 'sequential':
        return '顺序播放';
      case 'repeatAll':
      default:
        return '列表循环';
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final track = controller.currentTrack;
        if ((!controller.hasActiveSession || track == null) &&
            !controller.isScanningFolders) {
          return const SizedBox.shrink();
        }

        if (track == null && controller.isScanningFolders) {
          return Container(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
            color: VideoPlatformTheme.bgElevated,
            child: Row(
              children: [
                SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: VideoPlatformTheme.accent,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    controller.scanningStatusText,
                    style: TextStyle(
                      fontSize: 13,
                      color: VideoPlatformTheme.textPrimary,
                    ),
                  ),
                ),
              ],
            ),
          );
        }

        final activeTrack = track!;
        final meta = CloudMusicController.parseTrackMetadata(
          activeTrack,
          fallbackArtist: controller.mountNameFor(activeTrack),
        );
        final durMs =
            controller.duration.inMilliseconds > 0
                ? controller.duration.inMilliseconds
                : 1;
        final posMs = controller.position.inMilliseconds.clamp(0, durMs);
        final progress = (posMs / durMs).clamp(0.0, 1.0);
        final lyricLine = controller.currentLyricLineText;

        return Container(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              colors: [
                VideoPlatformTheme.bgElevated,
                VideoPlatformTheme.bgCard,
                VideoPlatformTheme.bgElevated,
              ],
            ),
            border: Border(
              top: BorderSide(
                color: VideoPlatformTheme.accent.withValues(alpha: 0.45),
                width: 1.2,
              ),
            ),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(
                  alpha: VideoPlatformTheme.isDark ? 0.45 : 0.12,
                ),
                blurRadius: 18,
                offset: const Offset(0, -4),
              ),
            ],
          ),
          child: Builder(
            builder: (context) {
              final mqDock = MediaQuery.sizeOf(context);
              final isShortDock = mqDock.height < 460;
              return Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  SizedBox(
                    height: isShortDock ? 10 : 14,
                    child: ExcludeFocus(
                      child: SliderTheme(
                        data: SliderTheme.of(context).copyWith(
                          trackHeight: isShortDock ? 2.0 : 2.5,
                          thumbShape: RoundSliderThumbShape(
                            enabledThumbRadius: isShortDock ? 4.5 : 5.5,
                          ),
                          overlayShape: RoundSliderOverlayShape(
                            overlayRadius: isShortDock ? 8 : 10,
                          ),
                          activeTrackColor: VideoPlatformTheme.accent,
                          inactiveTrackColor: VideoPlatformTheme.borderStrong,
                          thumbColor: VideoPlatformTheme.accentHover,
                        ),
                        child: Slider(
                          value: progress,
                          onChanged: (v) {
                            if (controller.duration > Duration.zero) {
                              controller.seekTo(
                                Duration(
                                  milliseconds:
                                      (v * controller.duration.inMilliseconds)
                                          .round(),
                                ),
                              );
                            }
                          },
                        ),
                      ),
                    ),
                  ),
                  Padding(
                    padding: EdgeInsets.fromLTRB(
                      isShortDock ? 10 : 12,
                      isShortDock ? 0 : 2,
                      isShortDock ? 8 : 10,
                      isShortDock ? 3 : 8,
                    ),
                    child: Builder(
                      builder: (context) {
                        final screenW = mqDock.width;
                        final isCompact = screenW < 760;

                    Widget buildTrackInfoButton() {
                      return StatefulBuilder(
                        builder: (dockInfoCtx, setDockInfoState) {
                          return TvInkWell(
                            onFocusChange: (_) {
                              if (dockInfoCtx.mounted) {
                                setDockInfoState(() {});
                              }
                            },
                            onTap: onExpandFullscreen,
                            borderRadius: BorderRadius.circular(10),
                            child: Builder(
                              builder: (ctx) {
                                final isFocused = Focus.of(ctx).hasPrimaryFocus;
                                return Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 6,
                                    vertical: 3,
                                  ),
                                  decoration: BoxDecoration(
                                    color:
                                        isFocused
                                            ? VideoPlatformTheme.accent
                                                .withValues(alpha: 0.25)
                                            : Colors.transparent,
                                    borderRadius: BorderRadius.circular(10),
                                    border:
                                        isFocused
                                            ? Border.all(
                                              color: const Color(0xFFFFE066),
                                              width: 2.0,
                                            )
                                            : null,
                                  ),
                                  child: Row(
                                    children: [
                                      _MiniSpinningVinylAvatar(
                                        isPlaying: controller.isPlaying,
                                        coverBytes: controller.coverImageBytes,
                                        coverUrl: controller.coverImageUrl,
                                        coverHeaders:
                                            controller.coverImageHeaders,
                                        isLocalFile:
                                            controller.coverIsLocalFile,
                                      ),
                                      const SizedBox(width: 8),
                                      Expanded(
                                        child: Column(
                                          crossAxisAlignment:
                                              CrossAxisAlignment.start,
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            if (isCompact)
                                              Text(
                                                meta.title,
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: TextStyle(
                                                  fontSize: 13,
                                                  fontWeight: FontWeight.w700,
                                                  color:
                                                      isFocused
                                                          ? Colors.white
                                                          : VideoPlatformTheme
                                                              .textPrimary,
                                                ),
                                              )
                                            else
                                              Row(
                                                children: [
                                                  ConstrainedBox(
                                                    constraints:
                                                        const BoxConstraints(
                                                          maxWidth: 115,
                                                        ),
                                                    child: Container(
                                                      padding:
                                                          const EdgeInsets.symmetric(
                                                            horizontal: 5,
                                                            vertical: 1.5,
                                                          ),
                                                      decoration: BoxDecoration(
                                                        color:
                                                            VideoPlatformTheme
                                                                .accent
                                                                .withValues(
                                                                  alpha: 0.18,
                                                                ),
                                                        borderRadius:
                                                            BorderRadius.circular(
                                                              4,
                                                            ),
                                                        border: Border.all(
                                                          color:
                                                              VideoPlatformTheme
                                                                  .accent
                                                                  .withValues(
                                                                    alpha: 0.5,
                                                                  ),
                                                        ),
                                                      ),
                                                      child: Text(
                                                        meta.qualityTag,
                                                        maxLines: 1,
                                                        overflow:
                                                            TextOverflow
                                                                .ellipsis,
                                                        style: TextStyle(
                                                          fontSize: 9.5,
                                                          fontWeight:
                                                              FontWeight.w800,
                                                          color:
                                                              VideoPlatformTheme
                                                                  .accent,
                                                        ),
                                                      ),
                                                    ),
                                                  ),
                                                  const SizedBox(width: 6),
                                                  Expanded(
                                                    child: Text(
                                                      meta.title,
                                                      maxLines: 1,
                                                      overflow:
                                                          TextOverflow.ellipsis,
                                                      style: TextStyle(
                                                        fontSize: 13,
                                                        fontWeight:
                                                            FontWeight.w700,
                                                        color:
                                                            isFocused
                                                                ? Colors.white
                                                                : VideoPlatformTheme
                                                                    .textPrimary,
                                                      ),
                                                    ),
                                                  ),
                                                ],
                                              ),
                                            const SizedBox(height: 3),
                                            Text(
                                              controller.errorText.isNotEmpty
                                                  ? controller.errorText
                                                  : (lyricLine.isNotEmpty
                                                      ? '♪ $lyricLine'
                                                      : (isCompact
                                                          ? '${meta.qualityTag} · ${meta.artist}'
                                                          : '${meta.artist} · ${controller.mountNameFor(activeTrack)}')),
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(
                                                fontSize: 11,
                                                color:
                                                    controller
                                                            .errorText
                                                            .isNotEmpty
                                                        ? VideoPlatformTheme
                                                            .danger
                                                        : (lyricLine.isNotEmpty
                                                            ? VideoPlatformTheme
                                                                .accent
                                                            : VideoPlatformTheme
                                                                .textSecondary),
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                    ],
                                  ),
                                );
                              },
                            ),
                          );
                        },
                      );
                    }

                    Widget buildPlayPauseCircle({double size = 38}) {
                      return StatefulBuilder(
                        builder: (dockPlayCtx, setDockPlayState) {
                          return TvInkWell(
                            onFocusChange: (_) {
                              if (dockPlayCtx.mounted) {
                                setDockPlayState(() {});
                              }
                            },
                            onTap: controller.togglePlayPause,
                            customBorder: const CircleBorder(),
                            child: Builder(
                              builder: (ctx) {
                                final isFocused = Focus.of(ctx).hasPrimaryFocus;
                                return Container(
                                  width: size,
                                  height: size,
                                  decoration: BoxDecoration(
                                    shape: BoxShape.circle,
                                    gradient: LinearGradient(
                                      colors: [
                                        VideoPlatformTheme.accent,
                                        VideoPlatformTheme.accentHover,
                                      ],
                                    ),
                                    border:
                                        isFocused
                                            ? Border.all(
                                              color: const Color(0xFFFFE066),
                                              width: 2.2,
                                            )
                                            : null,
                                    boxShadow: [
                                      BoxShadow(
                                        color: VideoPlatformTheme.accent
                                            .withValues(alpha: 0.35),
                                        blurRadius: 8,
                                      ),
                                    ],
                                  ),
                                  child:
                                      controller.isLoadingTrack
                                          ? const Padding(
                                            padding: EdgeInsets.all(9),
                                            child: CircularProgressIndicator(
                                              strokeWidth: 2,
                                              color: Colors.white,
                                            ),
                                          )
                                          : Icon(
                                            controller.isPlaying
                                                ? Icons.pause_rounded
                                                : Icons.play_arrow_rounded,
                                            color: Colors.white,
                                            size: size * 0.56,
                                          ),
                                );
                              },
                            ),
                          );
                        },
                      );
                    }

                    if (isCompact) {
                      return Row(
                        children: [
                          Expanded(child: buildTrackInfoButton()),
                          const SizedBox(width: 4),
                          IconButton(
                            tooltip: '上一首',
                            visualDensity: VisualDensity.compact,
                            padding: EdgeInsets.zero,
                            constraints: const BoxConstraints(
                              minWidth: 32,
                              minHeight: 32,
                            ),
                            onPressed: () => controller.stepTrack(-1),
                            icon: Icon(
                              Icons.skip_previous_rounded,
                              size: 22,
                              color: VideoPlatformTheme.textPrimary,
                            ),
                          ),
                          const SizedBox(width: 2),
                          buildPlayPauseCircle(size: 36),
                          const SizedBox(width: 2),
                          IconButton(
                            tooltip: '下一首',
                            visualDensity: VisualDensity.compact,
                            padding: EdgeInsets.zero,
                            constraints: const BoxConstraints(
                              minWidth: 32,
                              minHeight: 32,
                            ),
                            onPressed: () => controller.stepTrack(1),
                            icon: Icon(
                              Icons.skip_next_rounded,
                              size: 22,
                              color: VideoPlatformTheme.textPrimary,
                            ),
                          ),
                          IconButton(
                            tooltip: '开源在线音源',
                            visualDensity: VisualDensity.compact,
                            padding: EdgeInsets.zero,
                            constraints: const BoxConstraints(
                              minWidth: 30,
                              minHeight: 30,
                            ),
                            onPressed: () {
                              showDialog<bool>(
                                context: context,
                                builder:
                                    (_) => CloudOnlineMusicBrowserDialog(
                                      controller: controller,
                                    ),
                              );
                            },
                            icon: Icon(
                              Icons.public_rounded,
                              size: 18,
                              color: VideoPlatformTheme.success,
                            ),
                          ),
                          const SizedBox(width: 2),
                          TvInkWell(
                            borderRadius: BorderRadius.circular(14),
                            onTap: onExpandFullscreen,
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 7,
                                vertical: 5,
                              ),
                              decoration: BoxDecoration(
                                color: VideoPlatformTheme.bgCard,
                                borderRadius: BorderRadius.circular(14),
                                border: Border.all(
                                  color: VideoPlatformTheme.borderStrong,
                                ),
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(
                                    Icons.lyrics_rounded,
                                    size: 13,
                                    color: VideoPlatformTheme.accent,
                                  ),
                                  const SizedBox(width: 3),
                                  Text(
                                    '${controller.currentIndex + 1}/${controller.queue.length}',
                                    style: TextStyle(
                                      fontSize: 10.5,
                                      fontWeight: FontWeight.w700,
                                      color: VideoPlatformTheme.textPrimary,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                          const SizedBox(width: 2),
                          IconButton(
                            tooltip: '停止并关闭音乐播放器',
                            visualDensity: VisualDensity.compact,
                            padding: EdgeInsets.zero,
                            constraints: const BoxConstraints(
                              minWidth: 30,
                              minHeight: 30,
                            ),
                            onPressed: controller.stopAndClose,
                            icon: Icon(
                              Icons.close_rounded,
                              size: 18,
                              color: VideoPlatformTheme.textMuted,
                            ),
                          ),
                        ],
                      );
                    }

                    // Desktop / Tablet 3-Zone Symmetric Music Dock Layout
                    return Row(
                      children: [
                        // Zone 1 (Left): Track Metadata & Live Lyric
                        Expanded(flex: 4, child: buildTrackInfoButton()),
                        const SizedBox(width: 12),

                        // Zone 2 (Center): Core Transport Controls Capsule
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 3,
                          ),
                          decoration: BoxDecoration(
                            color: VideoPlatformTheme.bgCard.withValues(
                              alpha: 0.72,
                            ),
                            borderRadius: BorderRadius.circular(24),
                            border: Border.all(
                              color: VideoPlatformTheme.borderSubtle,
                            ),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              IconButton(
                                tooltip:
                                    '播放模式：${playModeLabel(controller.playMode)}',
                                visualDensity: VisualDensity.compact,
                                onPressed: controller.cyclePlayMode,
                                icon: Icon(
                                  playModeIcon(controller.playMode),
                                  size: 18,
                                  color: VideoPlatformTheme.accent,
                                ),
                              ),
                              IconButton(
                                tooltip: '上一首',
                                visualDensity: VisualDensity.compact,
                                onPressed: () => controller.stepTrack(-1),
                                icon: Icon(
                                  Icons.skip_previous_rounded,
                                  size: 24,
                                  color: VideoPlatformTheme.textPrimary,
                                ),
                              ),
                              const SizedBox(width: 4),
                              buildPlayPauseCircle(size: 38),
                              const SizedBox(width: 4),
                              IconButton(
                                tooltip: '下一首',
                                visualDensity: VisualDensity.compact,
                                onPressed: () => controller.stepTrack(1),
                                icon: Icon(
                                  Icons.skip_next_rounded,
                                  size: 24,
                                  color: VideoPlatformTheme.textPrimary,
                                ),
                              ),
                              const SizedBox(width: 2),
                              StatefulBuilder(
                                builder: (dockSpdCtx, setDockSpdState) {
                                  return TvInkWell(
                                    onFocusChange: (_) {
                                      if (dockSpdCtx.mounted) {
                                        setDockSpdState(() {});
                                      }
                                    },
                                    onTap: controller.cycleSpeed,
                                    borderRadius: BorderRadius.circular(10),
                                    child: Builder(
                                      builder: (ctx) {
                                        final isFocused =
                                            Focus.of(ctx).hasPrimaryFocus;
                                        return Container(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 8,
                                            vertical: 4,
                                          ),
                                          decoration: BoxDecoration(
                                            color:
                                                isFocused
                                                    ? VideoPlatformTheme.accent
                                                        .withValues(alpha: 0.34)
                                                    : VideoPlatformTheme
                                                        .bgHover,
                                            borderRadius: BorderRadius.circular(
                                              10,
                                            ),
                                            border:
                                                isFocused
                                                    ? Border.all(
                                                      color: const Color(
                                                        0xFFFFE066,
                                                      ),
                                                      width: 1.8,
                                                    )
                                                    : null,
                                          ),
                                          child: Text(
                                            '${controller.speed}x',
                                            style: TextStyle(
                                              fontSize: 11,
                                              fontWeight: FontWeight.w700,
                                              color:
                                                  isFocused
                                                      ? Colors.white
                                                      : VideoPlatformTheme
                                                          .textPrimary,
                                            ),
                                          ),
                                        );
                                      },
                                    ),
                                  );
                                },
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 12),

                        // Zone 3 (Right): Time, Volume Control, Online Sources, Lyrics Hall Button & Close
                        Expanded(
                          flex: 4,
                          child: Align(
                            alignment: Alignment.centerRight,
                            child: FittedBox(
                              fit: BoxFit.scaleDown,
                              alignment: Alignment.centerRight,
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                mainAxisAlignment: MainAxisAlignment.end,
                                children: [
                                  if (screenW >= 1060) ...[
                                    Text(
                                      '${formatDuration(controller.position)} / ${formatDuration(controller.duration)}',
                                      style: TextStyle(
                                        fontSize: 11.5,
                                        fontFeatures: const [
                                          FontFeature.tabularFigures(),
                                        ],
                                        color: VideoPlatformTheme.textSecondary,
                                      ),
                                    ),
                                    const SizedBox(width: 8),
                                  ],
                                  if (controller.player != null) ...[
                                    PlayerVolumeControl(
                                      player: controller.player!,
                                      compact: true,
                                      sliderWidth: screenW > 1320 ? 72 : 52,
                                      showPercentage: screenW > 1360,
                                      syncGlobalVideoVolume: false,
                                      onVolumeChanged:
                                          (v) => controller.setVolume(v),
                                    ),
                                    const SizedBox(width: 8),
                                  ],
                                  OutlinedButton.icon(
                                    style: OutlinedButton.styleFrom(
                                      visualDensity: VisualDensity.compact,
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 10,
                                        vertical: 4,
                                      ),
                                    ),
                                    onPressed: () {
                                      showDialog<bool>(
                                        context: context,
                                        builder:
                                            (_) =>
                                                CloudOnlineMusicBrowserDialog(
                                                  controller: controller,
                                                ),
                                      );
                                    },
                                    icon: Icon(
                                      Icons.public_rounded,
                                      size: 15,
                                      color: VideoPlatformTheme.success,
                                    ),
                                    label: const Text(
                                      '开源音源',
                                      style: TextStyle(
                                        fontSize: 11.5,
                                        fontWeight: FontWeight.w700,
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 6),
                                  OutlinedButton.icon(
                                    style: OutlinedButton.styleFrom(
                                      visualDensity: VisualDensity.compact,
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 10,
                                        vertical: 4,
                                      ),
                                    ),
                                    onPressed: onExpandFullscreen,
                                    icon: const Icon(
                                      Icons.lyrics_rounded,
                                      size: 15,
                                    ),
                                    label: Text(
                                      screenW < 960
                                          ? '歌词厅 (${controller.currentIndex + 1}/${controller.queue.length})'
                                          : '黑胶歌词厅 (${controller.currentIndex + 1}/${controller.queue.length})',
                                      style: const TextStyle(
                                        fontSize: 11.5,
                                        fontWeight: FontWeight.w700,
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 4),
                                  IconButton(
                                    tooltip: '停止并关闭音乐播放器',
                                    visualDensity: VisualDensity.compact,
                                    onPressed: controller.stopAndClose,
                                    icon: Icon(
                                      Icons.close_rounded,
                                      size: 18,
                                      color: VideoPlatformTheme.textMuted,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ],
                    );
                  },
                ),
              ),
                ],
              );
            },
          ),
        );
      },
    );
  }
}

class _MiniSpinningVinylAvatar extends StatefulWidget {
  final bool isPlaying;
  final Uint8List? coverBytes;
  final String? coverUrl;
  final Map<String, String> coverHeaders;
  final bool isLocalFile;

  const _MiniSpinningVinylAvatar({
    required this.isPlaying,
    this.coverBytes,
    this.coverUrl,
    this.coverHeaders = const {},
    this.isLocalFile = false,
  });

  @override
  State<_MiniSpinningVinylAvatar> createState() =>
      _MiniSpinningVinylAvatarState();
}

class _MiniSpinningVinylAvatarState extends State<_MiniSpinningVinylAvatar>
    with SingleTickerProviderStateMixin {
  late final AnimationController _rotCtrl;

  @override
  void initState() {
    super.initState();
    _rotCtrl = AnimationController(
      vsync: this,
      duration: const Duration(seconds: 12),
    );
    if (widget.isPlaying) _rotCtrl.repeat();
  }

  @override
  void didUpdateWidget(covariant _MiniSpinningVinylAvatar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.isPlaying && !_rotCtrl.isAnimating) {
      _rotCtrl.repeat();
    } else if (!widget.isPlaying && _rotCtrl.isAnimating) {
      _rotCtrl.stop();
    }
  }

  @override
  void dispose() {
    _rotCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return RotationTransition(
      turns: _rotCtrl,
      child: Container(
        width: 44,
        height: 44,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          gradient: const RadialGradient(
            colors: [Color(0xFF27272A), Color(0xFF09090B), Color(0xFF18181B)],
          ),
          border: Border.all(
            color: VideoPlatformTheme.accent.withValues(alpha: 0.6),
            width: 1.5,
          ),
          boxShadow: [
            BoxShadow(
              color: VideoPlatformTheme.accent.withValues(alpha: 0.25),
              blurRadius: 8,
            ),
          ],
        ),
        child: Center(
          child: ClipOval(
            child: SizedBox(width: 26, height: 26, child: _buildCoverImage()),
          ),
        ),
      ),
    );
  }

  Widget _buildCoverImage() {
    final bytes = widget.coverBytes;
    if (bytes != null && bytes.isNotEmpty) {
      return Image.memory(
        bytes,
        fit: BoxFit.cover,
        errorBuilder: (_, __, ___) => _fallbackIcon(),
      );
    }
    final url = widget.coverUrl;
    if (url != null && url.isNotEmpty) {
      if (widget.isLocalFile) {
        return Image.file(
          File(url),
          fit: BoxFit.cover,
          errorBuilder: (_, __, ___) => _fallbackIcon(),
        );
      }
      return Image.network(
        url,
        headers: widget.coverHeaders.isEmpty ? null : widget.coverHeaders,
        fit: BoxFit.cover,
        errorBuilder: (_, __, ___) => _fallbackIcon(),
      );
    }
    return _fallbackIcon();
  }

  Widget _fallbackIcon() {
    return Container(
      color: VideoPlatformTheme.accent,
      child: const Icon(
        Icons.music_note_rounded,
        size: 15,
        color: Colors.white,
      ),
    );
  }
}

// =============================================================================
// 5. Fullscreen Modal & Standalone Hi-Fi Vinyl & Synchronized Lyrics Music Hall
// =============================================================================

class CloudMusicFullscreenModal extends StatelessWidget {
  final CloudMusicController controller;

  const CloudMusicFullscreenModal({super.key, required this.controller});

  @override
  Widget build(BuildContext context) {
    final mqSize = MediaQuery.sizeOf(context);
    final isCompactModal =
        mqSize.width < 720 || mqSize.height < 620 || mqSize.shortestSide < 600;
    return Dialog(
      backgroundColor: Colors.transparent,
      insetPadding: EdgeInsets.symmetric(
        horizontal: isCompactModal ? 6 : 20,
        vertical: isCompactModal ? 4 : 16,
      ),
      child: SafeArea(
        top: isCompactModal,
        bottom: isCompactModal,
        left: isCompactModal,
        right: isCompactModal,
        child: Container(
          width: isCompactModal ? mqSize.width : 1140,
          height: isCompactModal ? mqSize.height : 730,
          clipBehavior: Clip.antiAlias,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(isCompactModal ? 14 : 20),
            border: Border.all(
              color: VideoPlatformTheme.accent.withValues(alpha: 0.38),
              width: 1.2,
            ),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.65),
                blurRadius: 36,
                offset: const Offset(0, 16),
              ),
            ],
          ),
          child: CloudMusicHallBody(
            controller: controller,
            isStandalonePage: false,
          ),
        ),
      ),
    );
  }
}

class CloudMusicHallBody extends StatefulWidget {
  final CloudMusicController controller;
  final AppState? appState;
  final bool isStandalonePage;

  const CloudMusicHallBody({
    super.key,
    required this.controller,
    this.appState,
    this.isStandalonePage = false,
  });

  @override
  State<CloudMusicHallBody> createState() => _CloudMusicHallBodyState();
}

class _CloudMusicHallBodyState extends State<CloudMusicHallBody>
    with SingleTickerProviderStateMixin {
  late final AnimationController _vinylController;
  final ScrollController _lyricsScrollController = ScrollController();
  final TextEditingController _queueFilterCtrl = TextEditingController();
  final FocusNode _keyboardFocusNode = FocusNode();
  final FocusNode _playPauseBtnFocusNode = FocusNode();
  final FocusNode _topPickerBtnFocusNode = FocusNode();
  final GlobalKey _topHeaderZoneKey = GlobalKey(
    debugLabel: 'MusicHall_TopHeaderZone',
  );
  final GlobalKey _bottomDeckZoneKey = GlobalKey(
    debugLabel: 'MusicHall_BottomDeckZone',
  );
  final GlobalKey _rightHeaderZoneKey = GlobalKey(
    debugLabel: 'MusicHall_RightHeaderZone',
  );
  final GlobalKey _rightListZoneKey = GlobalKey(
    debugLabel: 'MusicHall_RightListZone',
  );

  int _rightTabIndex = 1; // Desktop/TV/Landscape right pane: 0 = 实时同步歌词, 1 = 播放队列 (default to playlist!)
  int _mobileViewIndex =
      0; // Mobile 3-pane switcher: 0 = 黑胶唱盘, 1 = 同步歌词, 2 = 播放队列
  int _queuePageIndex = 0;
  static const int _queuePageSize = 100;
  String _queueSearch = '';
  int _lastScrolledLyricIndex = -1;
  int _lastKnownTrackIndex = -1;
  bool _showGestureVolumeHud = false;
  bool _isDraggingRightEdgeVolume = false;
  Timer? _gestureVolumeHudTimer;
  int _activeOverlayDialogCount = 0;
  Widget? _cachedBackgroundChildWhileDialogOpen;

  CloudMusicController get _ctrl => widget.controller;

  @override
  void initState() {
    super.initState();
    _vinylController = AnimationController(
      vsync: this,
      duration: const Duration(seconds: 18),
    );
    if (_ctrl.isPlaying) {
      _vinylController.repeat();
    }
    _ctrl.addListener(_onControllerUpdated);
  }

  void _onControllerUpdated() {
    if (!mounted) return;
    if (_activeOverlayDialogCount > 0) {
      if (_vinylController.isAnimating) {
        _vinylController.stop();
      }
      return;
    }
    if (_ctrl.isPlaying && !_vinylController.isAnimating) {
      _vinylController.repeat();
    } else if (!_ctrl.isPlaying && _vinylController.isAnimating) {
      _vinylController.stop();
    }

    if (_ctrl.currentIndex >= 0 && _ctrl.currentIndex != _lastKnownTrackIndex) {
      _lastKnownTrackIndex = _ctrl.currentIndex;
      final targetPage = _ctrl.currentIndex ~/ _queuePageSize;
      if (_queuePageIndex != targetPage) {
        _queuePageIndex = targetPage;
      }
    }

    final lyricIdx = _ctrl.activeLyricIndex;
    if (lyricIdx != _lastScrolledLyricIndex &&
        lyricIdx >= 0 &&
        _lyricsScrollController.hasClients) {
      _lastScrolledLyricIndex = lyricIdx;
      final targetOffset = (lyricIdx * 48.0 - 140.0).clamp(
        0.0,
        _lyricsScrollController.position.maxScrollExtent,
      );
      _lyricsScrollController.animateTo(
        targetOffset,
        duration: const Duration(milliseconds: 320),
        curve: Curves.easeOutCubic,
      );
    }
  }

  @override
  void dispose() {
    if (widget.isStandalonePage) {
      widget.appState?.unregisterTabBackHandler(9, _handleStandaloneBackPress);
    }
    _gestureVolumeHudTimer?.cancel();
    _ctrl.removeListener(_onControllerUpdated);
    _vinylController.dispose();
    _lyricsScrollController.dispose();
    _queueFilterCtrl.dispose();
    _keyboardFocusNode.dispose();
    _playPauseBtnFocusNode.dispose();
    _topPickerBtnFocusNode.dispose();
    super.dispose();
  }

  bool _handleStandaloneBackPress() {
    if (!mounted) return false;
    if (_queueSearch.trim().isNotEmpty) {
      _queueFilterCtrl.clear();
      setState(() {
        _queueSearch = '';
        _queuePageIndex =
            _ctrl.currentIndex >= 0
                ? _ctrl.currentIndex ~/ _queuePageSize
                : 0;
      });
      return true;
    }
    final isTv = widget.appState?.tvMode ?? VideoPlatformTheme.isTvMode;
    if (isTv) {
      if (TvFocusZoneHelper.isFocusInside(_rightListZoneKey)) {
        if (TvFocusZoneHelper.scrollToTopIfScrolled(
          threshold: 90.0,
          zoneKeyToFocusTop: _rightListZoneKey,
        )) {
          return true;
        }
        if (TvFocusZoneHelper.stepFocusToZone(_rightHeaderZoneKey)) {
          return true;
        }
        if (TvFocusZoneHelper.stepFocusToZone(
          _topHeaderZoneKey,
          preferredNode: _topPickerBtnFocusNode,
        )) {
          return true;
        }
      }
      if (TvFocusZoneHelper.isFocusInside(_rightHeaderZoneKey)) {
        if (_rightTabIndex != 1) {
          setState(() => _rightTabIndex = 1);
          return true;
        }
        if (TvFocusZoneHelper.stepFocusToZone(
          _bottomDeckZoneKey,
          preferredNode: _playPauseBtnFocusNode,
        )) {
          return true;
        }
        if (TvFocusZoneHelper.stepFocusToZone(
          _topHeaderZoneKey,
          preferredNode: _topPickerBtnFocusNode,
        )) {
          return true;
        }
      }
      if (TvFocusZoneHelper.isFocusInside(_bottomDeckZoneKey)) {
        if (TvFocusZoneHelper.stepFocusToZone(
          _topHeaderZoneKey,
          preferredNode: _topPickerBtnFocusNode,
        )) {
          return true;
        }
      }
    }
    return false;
  }

  Future<T?> _showHallOverlayDialog<T>({required WidgetBuilder builder}) async {
    _activeOverlayDialogCount++;
    if (_vinylController.isAnimating) {
      _vinylController.stop();
    }
    try {
      return await showDialog<T>(context: context, builder: builder);
    } finally {
      _activeOverlayDialogCount = math.max(0, _activeOverlayDialogCount - 1);
      if (_activeOverlayDialogCount == 0 && mounted) {
        _cachedBackgroundChildWhileDialogOpen = null;
        if (_ctrl.isPlaying && !_vinylController.isAnimating) {
          _vinylController.repeat();
        }
        setState(() {});
      }
    }
  }

  Future<void> _openFolderAndArchivePicker() async {
    await _showHallOverlayDialog<void>(
      builder: (_) => CloudMusicFolderPickerDialog(controller: _ctrl),
    );
  }

  Future<void> _openQuickSearchDialog({String initialQuery = ''}) async {
    final switchedQueue = await _showHallOverlayDialog<bool>(
      builder:
          (_) => CloudMusicQuickSearchDialog(
            controller: _ctrl,
            initialQuery: initialQuery,
          ),
    );
    if (switchedQueue == true && mounted) {
      _showPlaylistQueue();
    }
  }

  Future<void> _openOnlineMusicBrowserDialog() async {
    final switchedQueue = await _showHallOverlayDialog<bool>(
      builder: (_) => CloudOnlineMusicBrowserDialog(controller: _ctrl),
    );
    if (switchedQueue == true && mounted) {
      _showPlaylistQueue();
    }
  }

  Future<void> _openSmartPlaylistDialog({
    int initialTab = 0,
    List<SavedMusicFolderItem>? initialSources,
    BuildContext? managerContext,
  }) async {
    if (managerContext != null && managerContext.mounted) {
      Navigator.of(managerContext).pop();
    }
    final created = await _showHallOverlayDialog<bool>(
      builder:
          (_) => CloudMusicSmartPlaylistDialog(
            controller: _ctrl,
            initialTab: initialTab,
            initialSources: initialSources,
          ),
    );
    if (created == true && mounted) {
      _showPlaylistQueue();
    }
  }

  Future<void> _promptCreatePlaylist({BuildContext? managerContext}) async {
    final name = await _promptPlaylistName();
    if (!mounted || name == null) return;
    _showPlaylistQueue();
    if (managerContext != null && managerContext.mounted) {
      Navigator.of(managerContext).pop();
    }
    await _ctrl.createPlaylist(name);
  }

  Future<String?> _promptPlaylistName({String? currentName}) {
    final formKey = GlobalKey<FormState>();
    var name = currentName ?? '';
    return showDialog<String>(
      context: context,
      builder: (ctx) {
        void submit() {
          if (formKey.currentState!.validate()) {
            Navigator.of(ctx).pop(name.trim());
          }
        }

        return AlertDialog(
          scrollable: true,
          backgroundColor: VideoPlatformTheme.bgElevated,
          title: Text(currentName == null ? '新建列表' : '重命名列表'),
          content: Form(
            key: formKey,
            child: TextFormField(
              initialValue: currentName,
              autofocus: true,
              textInputAction: TextInputAction.done,
              decoration: const InputDecoration(
                labelText: '列表名称',
                border: OutlineInputBorder(),
              ),
              onChanged: (value) => name = value,
              onFieldSubmitted: (_) => submit(),
              validator:
                  (value) =>
                      value == null || value.trim().isEmpty ? '请输入列表名称' : null,
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: submit,
              child: Text(currentName == null ? '创建' : '保存'),
            ),
          ],
        );
      },
    );
  }

  void _showPlaylistQueue() {
    _queueFilterCtrl.clear();
    setState(() {
      _mobileViewIndex = 2;
      _rightTabIndex = 1;
      _queueSearch = '';
      _queuePageIndex = 0;
    });
  }

  Future<void> _openPlaylistManagerDialog() async {
    final mqSize = MediaQuery.sizeOf(context);
    if (mqSize.width < 820 && mqSize.height >= 460) {
      await showModalBottomSheet<void>(
        context: context,
        backgroundColor: VideoPlatformTheme.bgElevated,
        showDragHandle: true,
        isScrollControlled: true,
        useSafeArea: true,
        builder:
            (ctx) => SafeArea(
              top: false,
              child: FractionallySizedBox(
                heightFactor: 0.74,
                child: _buildPlaylistManager(ctx),
              ),
            ),
      );
    } else {
      await showDialog<void>(
        context: context,
        builder:
            (ctx) => Dialog(
              backgroundColor: VideoPlatformTheme.bgElevated,
              insetPadding: const EdgeInsets.symmetric(
                horizontal: 16,
                vertical: 12,
              ),
              child: SizedBox(
                width: math.min(480, mqSize.width - 32),
                height: math.min(420, math.max(240, mqSize.height - 24)),
                child: _buildPlaylistManager(ctx),
              ),
            ),
      );
    }
  }

  Widget _buildPlaylistManager(BuildContext managerContext) {
    return ListenableBuilder(
      listenable: _ctrl,
      builder: (context, _) {
        final playlists = _ctrl.savedPlaylists;
        return Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 4, 8, 8),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      '播放列表',
                      style: Theme.of(context).textTheme.titleLarge,
                    ),
                  ),
                  IconButton(
                    tooltip: '关闭',
                    onPressed: () => Navigator.of(managerContext).pop(),
                    icon: const Icon(Icons.close_rounded),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
              child: Column(
                children: [
                  SizedBox(
                    width: double.infinity,
                    child: FilledButton.icon(
                      onPressed:
                          () => _promptCreatePlaylist(
                            managerContext: managerContext,
                          ),
                      icon: const Icon(Icons.add_rounded),
                      label: const Text('新建列表'),
                    ),
                  ),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      Expanded(
                        child: OutlinedButton.icon(
                          onPressed:
                              () => _openSmartPlaylistDialog(
                                initialTab: 0,
                                managerContext: managerContext,
                              ),
                          icon: const Icon(
                            Icons.manage_search_rounded,
                            size: 16,
                          ),
                          label: const Text(
                            '指定目录搜歌建表',
                            style: TextStyle(fontSize: 12),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: OutlinedButton.icon(
                          onPressed:
                              () => _openSmartPlaylistDialog(
                                initialTab: 1,
                                managerContext: managerContext,
                              ),
                          icon: const Icon(
                            Icons.auto_awesome_rounded,
                            size: 16,
                          ),
                          label: const Text(
                            'AI 智能分类建表',
                            style: TextStyle(fontSize: 12),
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
            Divider(height: 1, color: VideoPlatformTheme.borderSubtle),
            Expanded(
              child:
                  playlists.isEmpty
                      ? const Center(child: Text('暂无播放列表'))
                      : ListView.builder(
                        padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
                        itemCount: playlists.length,
                        itemBuilder: (context, index) {
                          final playlist = playlists[index];
                          final isActive =
                              playlist.id == _ctrl.activePlaylistId;
                          final canPlay =
                              playlist.tracks.isNotEmpty ||
                              playlist.sources.isNotEmpty;

                          void select({bool shuffle = false}) {
                            Navigator.of(managerContext).pop();
                            _showPlaylistQueue();
                            if (!isActive ||
                                shuffle ||
                                (canPlay &&
                                    (!_ctrl.hasActiveSession ||
                                        !_ctrl.isPlaying ||
                                        _ctrl.errorText.isNotEmpty ||
                                        _ctrl.needsFreshOpenAfterBackground))) {
                              unawaited(
                                _ctrl.switchAndPlayPlaylist(
                                  playlist.id,
                                  shuffle: shuffle,
                                ),
                              );
                            }
                          }

                          return StatefulBuilder(
                            builder: (plRowCtx, setPlRowState) {
                              return Focus(
                                canRequestFocus: false,
                                onFocusChange: (_) {
                                  if (plRowCtx.mounted) setPlRowState(() {});
                                },
                                child: Builder(
                                  builder: (ctx) {
                                    final isFocused = Focus.of(ctx).hasFocus;
                                    return Padding(
                                      padding: const EdgeInsets.symmetric(
                                        vertical: 2,
                                      ),
                                      child: Material(
                                        color: isFocused
                                            ? VideoPlatformTheme.accent
                                                .withValues(alpha: 0.30)
                                            : (isActive
                                                ? VideoPlatformTheme.accent
                                                    .withValues(alpha: 0.12)
                                                : Colors.transparent),
                                        shape: RoundedRectangleBorder(
                                          borderRadius:
                                              BorderRadius.circular(12),
                                          side: BorderSide(
                                            color: isFocused
                                                ? const Color(0xFFFFE066)
                                                : (isActive
                                                    ? VideoPlatformTheme.accent
                                                        .withValues(alpha: 0.5)
                                                    : Colors.transparent),
                                            width: isFocused ? 2.2 : 1.0,
                                          ),
                                        ),
                                        clipBehavior: Clip.antiAlias,
                                        child: ListTile(
                                        shape: RoundedRectangleBorder(
                                          borderRadius:
                                              BorderRadius.circular(12),
                                        ),
                                        selected: isActive,
                                        selectedColor:
                                            isFocused
                                                ? Colors.white
                                                : VideoPlatformTheme.accent,
                                        leading: Icon(
                                          isActive
                                              ? Icons.check_circle_rounded
                                              : Icons.queue_music_rounded,
                                          color: isFocused
                                              ? Colors.white
                                              : (isActive
                                                  ? VideoPlatformTheme.accent
                                                  : VideoPlatformTheme
                                                      .textSecondary),
                                        ),
                                        title: Text(
                                          playlist.name,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontWeight: isFocused
                                                ? FontWeight.w800
                                                : FontWeight.w600,
                                            color: isFocused
                                                ? Colors.white
                                                : (isActive
                                                    ? VideoPlatformTheme.accent
                                                    : VideoPlatformTheme
                                                        .textPrimary),
                                          ),
                                        ),
                                        subtitle: Text(
                                          '${isActive ? '当前列表 · ' : ''}${playlist.tracks.length} 首',
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            color: isFocused
                                                ? Colors.white70
                                                : VideoPlatformTheme
                                                    .textSecondary,
                                          ),
                                        ),
                                        onTap: select,
                                        trailing: PopupMenuButton<String>(
                                          tooltip: '列表操作',
                                          onSelected: (action) async {
                                            switch (action) {
                                              case 'play':
                                                select(shuffle: false);
                                              case 'shuffle':
                                                select(shuffle: true);
                                              case 'rename':
                                                final name =
                                                    await _promptPlaylistName(
                                                      currentName:
                                                          playlist.name,
                                                    );
                                                if (name != null) {
                                                  await _ctrl
                                                      .renameSavedPlaylist(
                                                        playlist.id,
                                                        name,
                                                      );
                                                }
                                              case 'delete':
                                                await _ctrl.deleteSavedPlaylist(
                                                  playlist.id,
                                                );
                                            }
                                          },
                                          itemBuilder:
                                              (_) => [
                                                if (canPlay)
                                                  const PopupMenuItem(
                                                    value: 'play',
                                                    child: Text('顺序播放'),
                                                  ),
                                                if (canPlay)
                                                  const PopupMenuItem(
                                                    value: 'shuffle',
                                                    child: Text('随机播放'),
                                                  ),
                                                const PopupMenuItem(
                                                  value: 'rename',
                                                  child: Text('重命名'),
                                                ),
                                                if (playlist.id !=
                                                        'default_playlist' ||
                                                    playlists.length > 1)
                                                    const PopupMenuItem(
                                                      value: 'delete',
                                                      child: Text('删除列表'),
                                                    ),
                                                ],
                                          ),
                                        ),
                                      ),
                                    );
                                  },
                                ),
                              );
                            },
                          );
                        },
                      ),
            ),
          ],
        );
      },
    );
  }

  Future<void> _exitMusicPlayer() async {
    await _ctrl.stopAndClose();
    if (!widget.isStandalonePage && mounted) {
      Navigator.of(context).pop();
    }
  }

  KeyEventResult _handleKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;
    final hw = HardwareKeyboard.instance;
    if (key == LogicalKeyboardKey.keyF &&
        (hw.isMetaPressed || hw.isControlPressed)) {
      _openQuickSearchDialog();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.mediaPlayPause) {
      _ctrl.togglePlayPause();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.bracketLeft ||
        key == LogicalKeyboardKey.mediaTrackPrevious) {
      _ctrl.stepTrack(-1);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.bracketRight ||
        key == LogicalKeyboardKey.mediaTrackNext) {
      _ctrl.stepTrack(1);
      return KeyEventResult.handled;
    }
    // Only handle Space when the background container itself has primary focus
    // (so Space/Enter on a focused button triggers that button's onPressed!).
    // Never intercept arrowLeft / arrowRight so D-pad remote focus traversal works across all buttons!
    if (node.hasPrimaryFocus && key == LogicalKeyboardKey.space) {
      _ctrl.togglePlayPause();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    if (widget.isStandalonePage) {
      widget.appState?.registerTabBackHandler(9, _handleStandaloneBackPress);
    }
    return Focus(
      focusNode: _keyboardFocusNode,
      canRequestFocus: false,
      onKeyEvent: _handleKeyEvent,
      child: ListenableBuilder(
        listenable: _ctrl,
        builder: (context, _) {
          if (_activeOverlayDialogCount > 0 &&
              _cachedBackgroundChildWhileDialogOpen != null) {
            return _cachedBackgroundChildWhileDialogOpen!;
          }
          final track = _ctrl.currentTrack;
          final meta =
              track != null
                  ? CloudMusicController.parseTrackMetadata(
                    track,
                    fallbackArtist: _ctrl.mountNameFor(track),
                  )
                  : (
                    title: '流光 Hi-Fi 云端音乐播放器',
                    artist: '支持 115 · AList · WebDAV · 压缩包直读',
                    qualityTag: 'Hi-Fi',
                  );
          final durMs =
              _ctrl.duration.inMilliseconds > 0
                  ? _ctrl.duration.inMilliseconds
                  : 1;
          final posMs = _ctrl.position.inMilliseconds.clamp(0, durMs);
          final progress = (posMs / durMs).clamp(0.0, 1.0);
          final mqSize = MediaQuery.sizeOf(context);
          final anyKeyboardVisible =
              MediaQuery.viewInsetsOf(context).bottom > 0 ||
              View.of(context).viewInsets.bottom > 0;

          final builtHall = LayoutBuilder(
            builder: (context, hallConstraints) {
              final availW =
                  hallConstraints.maxWidth.isFinite &&
                          hallConstraints.maxWidth > 0
                      ? hallConstraints.maxWidth
                      : mqSize.width;
              final availH =
                  hallConstraints.maxHeight.isFinite &&
                          hallConstraints.maxHeight > 0
                      ? hallConstraints.maxHeight
                      : mqSize.height;
              final isWide = availW >= 620 && (availW > availH || availW >= 820);
              final isShortHall = availH < 520;
              final isUltraShortLandscape = isWide && availH < 430;
              final showMobileQueue =
                  !isWide &&
                  (_mobileViewIndex == 2 ||
                      (track == null && _ctrl.activePlaylist != null));
              final queueKeyboardVisible =
                  anyKeyboardVisible && (showMobileQueue || isShortHall);
              final showSavedStrip =
                  !showMobileQueue &&
                  !isUltraShortLandscape &&
                  ((isWide && _ctrl.savedPlaylists.length > 1) ||
                      _ctrl.savedMusicFolders.isNotEmpty);

              final Widget content;
              if (_ctrl.isScanningFolders) {
                content = _buildScanningStatusBody();
              } else if (showMobileQueue) {
                content = _buildMobilePlaylistQueue();
              } else if (track == null) {
                content =
                    _ctrl.activePlaylist == null
                        ? _buildEmptyStandaloneLauncherBody(
                          isWide: isWide,
                          compact: isShortHall,
                        )
                        : Center(
                          child: SingleChildScrollView(
                            padding: const EdgeInsets.all(16),
                            child: _buildEmptyPlaylistState(showName: true),
                          ),
                        );
              } else if (isWide) {
                content = Row(
                  children: [
                    Expanded(
                      flex: isShortHall ? 4 : 5,
                      child: _buildVinylTurntablePane(
                        track,
                        meta,
                        compact: isShortHall,
                        embedTransportControls: isUltraShortLandscape,
                        progress: progress,
                      ),
                    ),
                    Container(width: 1, color: VideoPlatformTheme.borderSubtle),
                    Expanded(
                      flex: isShortHall ? 7 : 6,
                      child: _buildRightLyricsAndQueuePane(
                        track,
                        compact: isShortHall,
                      ),
                    ),
                  ],
                );
              } else {
                content = _buildMobileActivePaneBody(track, meta);
              }

              return RepaintBoundary(
                child: Container(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                      colors: [
                        VideoPlatformTheme.bgPrimary,
                        VideoPlatformTheme.bgElevated,
                        VideoPlatformTheme.bgCard,
                      ],
                    ),
                  ),
                  child: Stack(
                    children: [
                      Column(
                        children: [
                          TvFocusZone(
                            zoneKey: _topHeaderZoneKey,
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                _buildHeaderBar(
                                  track,
                                  meta,
                                  isWide: isWide,
                                  compact: isShortHall,
                                ),
                                if (showSavedStrip)
                                  _buildSavedMusicFoldersStrip(
                                    isWide: isWide,
                                    compact: isShortHall,
                                  ),
                              ],
                            ),
                          ),
                          if (!isWide &&
                              track != null &&
                              !_ctrl.isScanningFolders)
                            _buildMobileThreePaneSwitcherBar(),
                          Divider(
                            height: 1,
                            color: VideoPlatformTheme.borderSubtle,
                          ),
                          Expanded(child: content),
                          if (track != null &&
                              !queueKeyboardVisible &&
                              !isUltraShortLandscape) ...[
                            Divider(
                              height: 1,
                              color: VideoPlatformTheme.borderSubtle,
                            ),
                            TvFocusZone(
                              zoneKey: _bottomDeckZoneKey,
                              child: _buildBottomControlDeck(
                                progress,
                                isWide: isWide,
                                compactHeight: isShortHall,
                              ),
                            ),
                          ],
                        ],
                      ),
                      // Right-edge vertical swipe gesture zone for volume adjustment on mobile / touch screens
                      if (!isWide && track != null && !queueKeyboardVisible)
                        _buildRightEdgeVolumeGestureZone(),
                      if (_showGestureVolumeHud)
                        _buildGestureVolumeHudOverlay(),
                      // Floating movable / hideable / closable real-time speed tag placed in unoccupied margin
                      if (!widget.isStandalonePage && !isUltraShortLandscape)
                        Positioned(
                          bottom:
                              track != null && !queueKeyboardVisible
                                  ? (isShortHall ? 82 : 104)
                                  : 16,
                          left: isWide ? 18 : null,
                          right: isWide ? null : 14,
                          child: const GlobalFloatingSpeedBadge(compact: true),
                        ),
                    ],
                  ),
                ),
              );
            },
          );
          _cachedBackgroundChildWhileDialogOpen = builtHall;
          return builtHall;
        },
      ),
    );
  }

  void _onRightEdgeVolumeDragStart(DragStartDetails _) {
    _gestureVolumeHudTimer?.cancel();
    setState(() {
      _isDraggingRightEdgeVolume = true;
      _showGestureVolumeHud = true;
    });
  }

  void _onRightEdgeVolumeDragUpdate(
    DragUpdateDetails details,
    double zoneHeight,
  ) {
    final effectiveHeight = zoneHeight.clamp(160.0, 520.0);
    // Sliding up (dy < 0) increases volume; sliding down (dy > 0) decreases volume
    final deltaPercent = (-details.delta.dy / (effectiveHeight * 0.65)) * 100.0;
    final nextVol = (_ctrl.volume + deltaPercent).clamp(0.0, 100.0);
    _ctrl.setVolume(nextVol);
    if (!_showGestureVolumeHud || !_isDraggingRightEdgeVolume) {
      setState(() {
        _isDraggingRightEdgeVolume = true;
        _showGestureVolumeHud = true;
      });
    }
  }

  void _onRightEdgeVolumeDragEnd() {
    _gestureVolumeHudTimer?.cancel();
    if (mounted) {
      setState(() {
        _isDraggingRightEdgeVolume = false;
      });
    }
    _gestureVolumeHudTimer = Timer(const Duration(milliseconds: 1100), () {
      if (mounted) {
        setState(() {
          _showGestureVolumeHud = false;
        });
      }
    });
  }

  Widget _buildRightEdgeVolumeGestureZone() {
    final volRatio = (_ctrl.volume / 100.0).clamp(0.0, 1.0);
    return Positioned(
      top: 92,
      bottom: 92,
      right: 0,
      width: 36,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final zoneH = constraints.maxHeight;
          final barH = (zoneH * 0.46).clamp(84.0, 180.0);
          return GestureDetector(
            behavior: HitTestBehavior.translucent,
            onVerticalDragStart: _onRightEdgeVolumeDragStart,
            onVerticalDragUpdate: (d) => _onRightEdgeVolumeDragUpdate(d, zoneH),
            onVerticalDragEnd: (_) => _onRightEdgeVolumeDragEnd(),
            onVerticalDragCancel: _onRightEdgeVolumeDragEnd,
            child: Align(
              alignment: Alignment.centerRight,
              child: Padding(
                padding: const EdgeInsets.only(right: 4),
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 150),
                  width: _isDraggingRightEdgeVolume ? 6.0 : 3.5,
                  height: barH,
                  decoration: BoxDecoration(
                    color: Colors.white.withValues(
                      alpha: _isDraggingRightEdgeVolume ? 0.22 : 0.10,
                    ),
                    borderRadius: BorderRadius.circular(4),
                  ),
                  alignment: Alignment.bottomCenter,
                  child: FractionallySizedBox(
                    heightFactor: volRatio,
                    widthFactor: 1.0,
                    child: Container(
                      decoration: BoxDecoration(
                        color:
                            _isDraggingRightEdgeVolume
                                ? VideoPlatformTheme.accentHover
                                : VideoPlatformTheme.accent.withValues(
                                  alpha: 0.55,
                                ),
                        borderRadius: BorderRadius.circular(4),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _buildGestureVolumeHudOverlay() {
    final vol = _ctrl.volume.round().clamp(0, 100);
    final IconData icon =
        vol <= 0
            ? Icons.volume_off_rounded
            : (vol < 50 ? Icons.volume_down_rounded : Icons.volume_up_rounded);
    return Positioned.fill(
      child: IgnorePointer(
        child: Center(
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
            decoration: BoxDecoration(
              color: const Color(0xE60B121B),
              borderRadius: BorderRadius.circular(18),
              border: Border.all(
                color: VideoPlatformTheme.accent.withValues(alpha: 0.48),
                width: 1.2,
              ),
              boxShadow: const [
                BoxShadow(
                  color: Colors.black54,
                  blurRadius: 18,
                  offset: Offset(0, 6),
                ),
              ],
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  icon,
                  size: 28,
                  color:
                      vol <= 0
                          ? VideoPlatformTheme.danger
                          : VideoPlatformTheme.accentHover,
                ),
                const SizedBox(height: 8),
                Text(
                  '音量 $vol%',
                  style: const TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w800,
                    color: Colors.white,
                    fontFeatures: [FontFeature.tabularFigures()],
                  ),
                ),
                const SizedBox(height: 8),
                SizedBox(
                  width: 116,
                  height: 5,
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(3),
                    child: LinearProgressIndicator(
                      value: (vol / 100.0).clamp(0.0, 1.0),
                      backgroundColor: Colors.white24,
                      valueColor: AlwaysStoppedAnimation<Color>(
                        vol <= 0
                            ? VideoPlatformTheme.danger
                            : VideoPlatformTheme.accent,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildMobileThreePaneSwitcherBar() {
    final items = [
      (0, Icons.album_rounded, '封面'),
      (1, Icons.lyrics_rounded, '歌词'),
      (2, Icons.queue_music_rounded, '播放列表'),
    ];
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      color: VideoPlatformTheme.bgElevated,
      child: Row(
        children: [
          for (int i = 0; i < items.length; i++) ...[
            if (i > 0) const SizedBox(width: 8),
            Expanded(
              child: StatefulBuilder(
                builder: (swCtx, setSwState) {
                  final isSelected = _mobileViewIndex == items[i].$1;
                  return TvInkWell(
                    borderRadius: BorderRadius.circular(16),
                    onFocusChange: (_) {
                      if (swCtx.mounted) setSwState(() {});
                    },
                    onTap: () => setState(() => _mobileViewIndex = items[i].$1),
                    child: Builder(
                      builder: (ctx) {
                        final isFocused = Focus.of(ctx).hasPrimaryFocus;
                        return AnimatedContainer(
                          duration: const Duration(milliseconds: 180),
                          padding: const EdgeInsets.symmetric(vertical: 6),
                          decoration: BoxDecoration(
                            color:
                                isFocused
                                    ? VideoPlatformTheme.accent.withValues(
                                      alpha: 0.34,
                                    )
                                    : (isSelected
                                        ? VideoPlatformTheme.accent.withValues(
                                          alpha: 0.2,
                                        )
                                        : VideoPlatformTheme.bgCard),
                            borderRadius: BorderRadius.circular(16),
                            border: Border.all(
                              color:
                                  isFocused
                                      ? const Color(0xFFFFE066)
                                      : (isSelected
                                          ? VideoPlatformTheme.accent
                                          : VideoPlatformTheme.borderSubtle),
                              width: isFocused ? 2.2 : 1.0,
                            ),
                          ),
                          child: Row(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              Icon(
                                items[i].$2,
                                size: 14,
                                color:
                                    isFocused
                                        ? Colors.white
                                        : (isSelected
                                            ? VideoPlatformTheme.accent
                                            : VideoPlatformTheme.textSecondary),
                              ),
                              const SizedBox(width: 4),
                              Flexible(
                                child: Text(
                                  items[i].$3,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    fontWeight:
                                        (isSelected || isFocused)
                                            ? FontWeight.w700
                                            : FontWeight.w500,
                                    color:
                                        isFocused
                                            ? Colors.white
                                            : (isSelected
                                                ? VideoPlatformTheme.accent
                                                : VideoPlatformTheme
                                                    .textSecondary),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        );
                      },
                    ),
                  );
                },
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildMobileActivePaneBody(
    FileEntry track,
    ({String title, String artist, String qualityTag}) meta,
  ) {
    if (_mobileViewIndex == 1) {
      return _buildSynchronizedLyricsView();
    }

    // Mobile View 0: Full-height responsive Vinyl Turntable + Live 2-Line Lyrics Card
    return LayoutBuilder(
      builder: (context, constraints) {
        final availH = constraints.maxHeight;
        final discSize = (availH * 0.44).clamp(120.0, 210.0);
        final activeLyricIdx = _ctrl.activeLyricIndex;
        final currentLyric = _ctrl.currentLyricLineText;
        final nextLyric =
            (activeLyricIdx >= 0 && activeLyricIdx + 1 < _ctrl.lyrics.length)
                ? _ctrl.lyrics[activeLyricIdx + 1].text
                : '';

        return SingleChildScrollView(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
          child: ConstrainedBox(
            constraints: BoxConstraints(minHeight: math.max(0.0, availH - 20)),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                GestureDetector(
                  onTap: () => setState(() => _mobileViewIndex = 1),
                  child: SizedBox(
                    width: discSize + 24,
                    height: discSize + 12,
                    child: Stack(
                      alignment: Alignment.center,
                      children: [
                        AnimatedContainer(
                          duration: const Duration(milliseconds: 500),
                          width: discSize + 8,
                          height: discSize + 8,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            boxShadow: [
                              BoxShadow(
                                color: VideoPlatformTheme.accent.withValues(
                                  alpha: _ctrl.isPlaying ? 0.25 : 0.08,
                                ),
                                blurRadius: 28,
                                spreadRadius: 4,
                              ),
                            ],
                          ),
                        ),
                        RepaintBoundary(
                          child: RotationTransition(
                            turns: _vinylController,
                            child: Container(
                              width: discSize,
                              height: discSize,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                gradient: const SweepGradient(
                                  colors: [
                                    Color(0xFF111318),
                                    Color(0xFF282C37),
                                    Color(0xFF111318),
                                    Color(0xFF282C37),
                                    Color(0xFF111318),
                                  ],
                                ),
                                border: Border.all(
                                  color: VideoPlatformTheme.accent.withValues(
                                    alpha: 0.45,
                                  ),
                                  width: 2.5,
                                ),
                                boxShadow: [
                                  BoxShadow(
                                    color: Colors.black.withValues(alpha: 0.5),
                                    blurRadius: 16,
                                  ),
                                ],
                              ),
                              child: Stack(
                                alignment: Alignment.center,
                                children: [
                                  for (final factor in const [0.88, 0.76, 0.64])
                                    Container(
                                      width: discSize * factor,
                                      height: discSize * factor,
                                      decoration: BoxDecoration(
                                        shape: BoxShape.circle,
                                        border: Border.all(
                                          color: Colors.white.withValues(
                                            alpha: 0.06,
                                          ),
                                          width: 1,
                                        ),
                                      ),
                                    ),
                                  Container(
                                    width: discSize * 0.48,
                                    height: discSize * 0.48,
                                    decoration: BoxDecoration(
                                      shape: BoxShape.circle,
                                      border: Border.all(
                                        color: VideoPlatformTheme.accent
                                            .withValues(alpha: 0.75),
                                        width: 2,
                                      ),
                                    ),
                                    child: ClipOval(
                                      child: _buildAlbumCoverWidget(),
                                    ),
                                  ),
                                  Container(
                                    width: 12,
                                    height: 12,
                                    decoration: BoxDecoration(
                                      shape: BoxShape.circle,
                                      color: VideoPlatformTheme.bgPrimary,
                                      border: Border.all(
                                        color: Colors.white38,
                                        width: 1.5,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                Text(
                  meta.title,
                  textAlign: TextAlign.center,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 17,
                    fontWeight: FontWeight.w800,
                    color: VideoPlatformTheme.textPrimary,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  '${meta.artist} · ${_ctrl.mountNameFor(track)} · ${track.formattedSize}',
                  textAlign: TextAlign.center,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    color: VideoPlatformTheme.textSecondary,
                  ),
                ),
                const SizedBox(height: 10),
                _AnimatedAudioSpectrumBars(
                  isPlaying: _ctrl.isPlaying,
                  positionMs: _ctrl.position.inMilliseconds,
                ),
                const SizedBox(height: 12),
                // Live 2-line synchronized lyrics card (tap to open full-screen lyrics)
                TvInkWell(
                  borderRadius: BorderRadius.circular(12),
                  onTap: () => setState(() => _mobileViewIndex = 1),
                  child: Container(
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 10,
                    ),
                    decoration: BoxDecoration(
                      color: VideoPlatformTheme.bgCard.withValues(alpha: 0.75),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(
                        color: VideoPlatformTheme.borderSubtle,
                      ),
                    ),
                    child: Column(
                      children: [
                        Text(
                          currentLyric.isNotEmpty
                              ? '♪ $currentLyric'
                              : (_ctrl.isLoadingLyrics
                                  ? '正在匹配同步歌词...'
                                  : '点击切换到全屏歌词 / 播放队列 ›'),
                          textAlign: TextAlign.center,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w700,
                            color:
                                currentLyric.isNotEmpty
                                    ? VideoPlatformTheme.accent
                                    : VideoPlatformTheme.textSecondary,
                          ),
                        ),
                        if (nextLyric.isNotEmpty) ...[
                          const SizedBox(height: 4),
                          Text(
                            nextLyric,
                            textAlign: TextAlign.center,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12,
                              color: VideoPlatformTheme.textMuted,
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
        );
      },
    );
  }

  Widget _buildHeaderBar(
    FileEntry? track,
    ({String title, String artist, String qualityTag}) meta, {
    required bool isWide,
    bool compact = false,
  }) {
    if (!isWide) {
      const compactIconConstraints = BoxConstraints(
        minWidth: 30,
        minHeight: 32,
      );
      const compactIconPadding = EdgeInsets.all(4);
      return Padding(
        padding: const EdgeInsets.fromLTRB(6, 4, 6, 4),
        child: Row(
          children: [
            if (!widget.isStandalonePage)
              IconButton(
                visualDensity: VisualDensity.compact,
                constraints: compactIconConstraints,
                padding: compactIconPadding,
                tooltip: '收起播放器',
                icon: const Icon(Icons.keyboard_arrow_down_rounded),
                onPressed: () => Navigator.of(context).pop(),
              ),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.only(left: 4),
                child: Text(
                  '音乐厅',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.titleMedium,
                ),
              ),
            ),
            IconButton(
              visualDensity: VisualDensity.compact,
              constraints: compactIconConstraints,
              padding: compactIconPadding,
              tooltip: '开源在线音源',
              onPressed: _openOnlineMusicBrowserDialog,
              icon: Icon(
                Icons.public_rounded,
                size: 19,
                color: VideoPlatformTheme.success,
              ),
            ),
            IconButton(
              visualDensity: VisualDensity.compact,
              constraints: compactIconConstraints,
              padding: compactIconPadding,
              tooltip: '快速搜歌',
              onPressed: _openQuickSearchDialog,
              icon: Icon(
                Icons.search_rounded,
                size: 19,
                color: VideoPlatformTheme.accent,
              ),
            ),
            IconButton(
              visualDensity: VisualDensity.compact,
              constraints: compactIconConstraints,
              padding: compactIconPadding,
              focusNode: _topPickerBtnFocusNode,
              tooltip: '选择音乐',
              onPressed: _openFolderAndArchivePicker,
              icon: const Icon(Icons.create_new_folder_outlined, size: 19),
            ),
            IconButton(
              visualDensity: VisualDensity.compact,
              constraints: compactIconConstraints,
              padding: compactIconPadding,
              tooltip: '指定目录搜歌 / AI 智能建表',
              onPressed: () => _openSmartPlaylistDialog(initialTab: 0),
              icon: const Icon(Icons.auto_awesome_rounded, size: 19),
            ),
            TextButton(
              style: TextButton.styleFrom(
                visualDensity: VisualDensity.compact,
                minimumSize: const Size(44, 30),
                padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 4),
              ),
              onPressed: _openPlaylistManagerDialog,
              child: const Text('列表管理', style: TextStyle(fontSize: 12.5)),
            ),
            if (track != null)
              IconButton(
                visualDensity: VisualDensity.compact,
                constraints: compactIconConstraints,
                padding: compactIconPadding,
                tooltip: '退出播放',
                onPressed: _exitMusicPlayer,
                icon: const Icon(Icons.power_settings_new_rounded, size: 19),
              ),
          ],
        ),
      );
    }
    final btnDensity = compact ? VisualDensity.compact : VisualDensity.standard;
    final btnMinSize = compact ? const Size(0, 30) : null;
    final btnPad =
        compact
            ? const EdgeInsets.symmetric(horizontal: 10, vertical: 4)
            : null;
    return Padding(
      padding:
          compact
              ? const EdgeInsets.fromLTRB(12, 4, 12, 4)
              : const EdgeInsets.fromLTRB(20, 12, 16, 10),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          children: [
            Container(
              padding: EdgeInsets.symmetric(
                horizontal: compact ? 8 : 10,
                vertical: compact ? 3.5 : 5,
              ),
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  colors: [
                    VideoPlatformTheme.accent,
                    VideoPlatformTheme.accentHover,
                  ],
                ),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.album_rounded,
                    size: compact ? 14 : 16,
                    color: Colors.white,
                  ),
                  const SizedBox(width: 5),
                  Text(
                    compact ? '音乐厅' : '流光 Hi-Fi 云端音乐厅',
                    style: TextStyle(
                      fontSize: compact ? 11.5 : 12.5,
                      fontWeight: FontWeight.w800,
                      color: Colors.white,
                    ),
                  ),
                ],
              ),
            ),
            SizedBox(width: compact ? 8 : 10),
            FilledButton.icon(
              focusNode: _topPickerBtnFocusNode,
              autofocus: track == null,
              style: FilledButton.styleFrom(
                visualDensity: btnDensity,
                minimumSize: btnMinSize,
                padding: btnPad,
                tapTargetSize:
                    compact ? MaterialTapTargetSize.shrinkWrap : null,
              ),
              onPressed: _openFolderAndArchivePicker,
              icon: Icon(
                Icons.create_new_folder_rounded,
                size: compact ? 14 : 15,
              ),
              label: Text(
                compact ? '选择目录 / 压缩包' : '自选文件夹 / 压缩包随机播放',
                style: TextStyle(
                  fontSize: compact ? 11.5 : 12,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
            const SizedBox(width: 6),
            FilledButton.tonalIcon(
              style: FilledButton.styleFrom(
                visualDensity: btnDensity,
                minimumSize: btnMinSize,
                padding: btnPad,
                tapTargetSize:
                    compact ? MaterialTapTargetSize.shrinkWrap : null,
                backgroundColor: VideoPlatformTheme.accent.withValues(
                  alpha: 0.22,
                ),
                foregroundColor: VideoPlatformTheme.accent,
                side: BorderSide(
                  color: VideoPlatformTheme.accent.withValues(alpha: 0.65),
                ),
              ).withTvFocusBorder(),
              onPressed: _openQuickSearchDialog,
              icon: Icon(Icons.bolt_rounded, size: compact ? 15 : 16),
              label: Text(
                '快速搜歌',
                style: TextStyle(
                  fontSize: compact ? 11.5 : 12,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
            const SizedBox(width: 6),
            FilledButton.tonalIcon(
              style: FilledButton.styleFrom(
                visualDensity: btnDensity,
                minimumSize: btnMinSize,
                padding: btnPad,
                tapTargetSize:
                    compact ? MaterialTapTargetSize.shrinkWrap : null,
                backgroundColor: VideoPlatformTheme.success.withValues(
                  alpha: 0.18,
                ),
                foregroundColor: VideoPlatformTheme.success,
                side: BorderSide(
                  color: VideoPlatformTheme.success.withValues(alpha: 0.58),
                ),
              ).withTvFocusBorder(),
              onPressed: _openOnlineMusicBrowserDialog,
              icon: Icon(Icons.public_rounded, size: compact ? 14 : 15),
              label: Text(
                '开源在线音源',
                style: TextStyle(
                  fontSize: compact ? 11.5 : 12,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
            const SizedBox(width: 6),
            OutlinedButton.icon(
              style: OutlinedButton.styleFrom(
                visualDensity: btnDensity,
                minimumSize: btnMinSize,
                padding: btnPad,
                tapTargetSize:
                    compact ? MaterialTapTargetSize.shrinkWrap : null,
              ),
              onPressed: _openPlaylistManagerDialog,
              icon: Icon(Icons.library_music_rounded, size: compact ? 14 : 15),
              label: Text(
                '列表管理 (${_ctrl.savedPlaylists.length})',
                style: TextStyle(fontSize: compact ? 11.5 : 12),
              ),
            ),
            const SizedBox(width: 6),
            OutlinedButton.icon(
              style: OutlinedButton.styleFrom(
                visualDensity: btnDensity,
                minimumSize: btnMinSize,
                padding: btnPad,
                tapTargetSize:
                    compact ? MaterialTapTargetSize.shrinkWrap : null,
              ),
              onPressed: _promptCreatePlaylist,
              icon: Icon(Icons.playlist_add_rounded, size: compact ? 15 : 16),
              label: Text(
                '新建列表',
                style: TextStyle(fontSize: compact ? 11.5 : 12),
              ),
            ),
            const SizedBox(width: 6),
            OutlinedButton.icon(
              style: OutlinedButton.styleFrom(
                visualDensity: btnDensity,
                minimumSize: btnMinSize,
                padding: btnPad,
                tapTargetSize:
                    compact ? MaterialTapTargetSize.shrinkWrap : null,
              ),
              onPressed: () => _openSmartPlaylistDialog(initialTab: 0),
              icon: Icon(Icons.manage_search_rounded, size: compact ? 15 : 16),
              label: Text(
                '目录搜歌建表',
                style: TextStyle(fontSize: compact ? 11.5 : 12),
              ),
            ),
            const SizedBox(width: 6),
            OutlinedButton.icon(
              style: OutlinedButton.styleFrom(
                visualDensity: btnDensity,
                minimumSize: btnMinSize,
                padding: btnPad,
                tapTargetSize:
                    compact ? MaterialTapTargetSize.shrinkWrap : null,
              ),
              onPressed: () => _openSmartPlaylistDialog(initialTab: 1),
              icon: Icon(Icons.auto_awesome_rounded, size: compact ? 14 : 15),
              label: Text(
                'AI 智能分类',
                style: TextStyle(fontSize: compact ? 11.5 : 12),
              ),
            ),
            if (_ctrl.queue.length > 1 && !compact) ...[
              const SizedBox(width: 8),
              OutlinedButton.icon(
                onPressed: _ctrl.shuffleCurrentQueue,
                icon: const Icon(Icons.shuffle_rounded, size: 15),
                label: Text(
                  '重新随机打乱 (${_ctrl.queue.length}首)',
                  style: const TextStyle(fontSize: 12),
                ),
              ),
            ],
            if (track != null) ...[
              const SizedBox(width: 6),
              Container(
                padding: EdgeInsets.symmetric(
                  horizontal: compact ? 6 : 8,
                  vertical: compact ? 2.5 : 4,
                ),
                decoration: BoxDecoration(
                  color: VideoPlatformTheme.bgCard,
                  borderRadius: BorderRadius.circular(6),
                  border: Border.all(color: VideoPlatformTheme.borderSubtle),
                ),
                child: Text(
                  _ctrl.mountNameFor(track),
                  style: TextStyle(
                    fontSize: compact ? 10.5 : 11.5,
                    color: VideoPlatformTheme.accent,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              const SizedBox(width: 5),
              Container(
                padding: EdgeInsets.symmetric(
                  horizontal: compact ? 6 : 8,
                  vertical: compact ? 2.5 : 4,
                ),
                decoration: BoxDecoration(
                  color: VideoPlatformTheme.warning.withValues(alpha: 0.15),
                  borderRadius: BorderRadius.circular(6),
                  border: Border.all(
                    color: VideoPlatformTheme.warning.withValues(alpha: 0.45),
                  ),
                ),
                child: Text(
                  '${meta.qualityTag} · ${track.formattedSize}',
                  style: TextStyle(
                    fontSize: compact ? 10.5 : 11.5,
                    color: VideoPlatformTheme.warning,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
            if (!widget.isStandalonePage) ...[
              const SizedBox(width: 6),
              OutlinedButton.icon(
                style: OutlinedButton.styleFrom(
                  visualDensity: btnDensity,
                  minimumSize: btnMinSize,
                  padding: btnPad,
                  tapTargetSize:
                      compact ? MaterialTapTargetSize.shrinkWrap : null,
                ),
                onPressed: () => Navigator.of(context).pop(),
                icon: Icon(
                  Icons.keyboard_arrow_down_rounded,
                  size: compact ? 15 : 17,
                ),
                label: Text(
                  compact ? '收起' : '收起至底部 (边听边逛目录)',
                  style: TextStyle(fontSize: compact ? 11.5 : 12),
                ),
              ),
            ],
            if (track != null) ...[
              const SizedBox(width: 6),
              OutlinedButton.icon(
                onPressed: _exitMusicPlayer,
                style: OutlinedButton.styleFrom(
                  visualDensity: btnDensity,
                  minimumSize: btnMinSize,
                  padding: btnPad,
                  tapTargetSize:
                      compact ? MaterialTapTargetSize.shrinkWrap : null,
                  foregroundColor: VideoPlatformTheme.danger,
                  side: BorderSide(
                    color: VideoPlatformTheme.danger.withValues(alpha: 0.55),
                  ),
                  backgroundColor: VideoPlatformTheme.danger.withValues(
                    alpha: 0.10,
                  ),
                ).withTvFocusBorder(),
                icon: Icon(
                  Icons.power_settings_new_rounded,
                  size: compact ? 14 : 15,
                ),
                label: Text(
                  '退出播放',
                  style: TextStyle(
                    fontSize: compact ? 11.5 : 12,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildSavedMusicFoldersStrip({
    required bool isWide,
    bool compact = false,
  }) {
    final saved = _ctrl.savedMusicFolders;
    final playlists = _ctrl.savedPlaylists;
    return Container(
      height: compact ? 31 : 40,
      padding: EdgeInsets.symmetric(
        horizontal: isWide ? (compact ? 12 : 18) : 12,
      ),
      decoration: BoxDecoration(
        color: VideoPlatformTheme.bgCard.withValues(alpha: 0.6),
        border: Border(top: BorderSide(color: VideoPlatformTheme.borderSubtle)),
      ),
      child: Row(
        children: [
          Icon(
            Icons.library_music_rounded,
            size: 15,
            color: VideoPlatformTheme.accent,
          ),
          if (isWide) ...[
            const SizedBox(width: 6),
            Text(
              '播放列表:',
              style: TextStyle(
                fontSize: 11.5,
                color: VideoPlatformTheme.textSecondary,
              ),
            ),
          ],
          const SizedBox(width: 6),
          Expanded(
            child: ListView(
              scrollDirection: Axis.horizontal,
              children: [
                for (final pl in playlists) ...[
                  Center(
                    child: StatefulBuilder(
                      builder: (plCtx, setPlState) {
                        final isActive = pl.id == _ctrl.activePlaylistId;
                        return TvInkWell(
                          borderRadius: BorderRadius.circular(14),
                          onFocusChange: (_) {
                            if (plCtx.mounted) setPlState(() {});
                          },
                          onTap:
                              () => _ctrl.switchAndPlayPlaylist(
                                pl.id,
                                autoPlay: true,
                                shuffle: false,
                              ),
                          onLongPress: _openPlaylistManagerDialog,
                          child: Builder(
                            builder: (ctx) {
                              final isFocused = Focus.of(ctx).hasPrimaryFocus;
                              return Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                  vertical: 4,
                                ),
                                decoration: BoxDecoration(
                                  color:
                                      isFocused
                                          ? VideoPlatformTheme.accent
                                          : (isActive
                                              ? VideoPlatformTheme.accent
                                                  .withValues(alpha: 0.22)
                                              : VideoPlatformTheme.bgCard),
                                  borderRadius: BorderRadius.circular(14),
                                  border: Border.all(
                                    color:
                                        isFocused
                                            ? const Color(0xFFFFE066)
                                            : (isActive
                                                ? VideoPlatformTheme.accent
                                                : VideoPlatformTheme
                                                    .borderSubtle),
                                    width: isFocused ? 2.2 : 1.0,
                                  ),
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(
                                      pl.id == 'default_playlist'
                                          ? Icons.push_pin_rounded
                                          : Icons.queue_music_rounded,
                                      size: 13,
                                      color:
                                          isFocused
                                              ? Colors.white
                                              : (isActive
                                                  ? VideoPlatformTheme.accent
                                                  : VideoPlatformTheme
                                                      .textSecondary),
                                    ),
                                    const SizedBox(width: 4),
                                    Text(
                                      '${pl.name} (${pl.tracks.length}首)',
                                      style: TextStyle(
                                        fontSize: 11.5,
                                        height: 1.2,
                                        fontWeight:
                                            (isActive || isFocused)
                                                ? FontWeight.w700
                                                : FontWeight.w500,
                                        color:
                                            isFocused
                                                ? Colors.white
                                                : (isActive
                                                    ? VideoPlatformTheme.accent
                                                    : VideoPlatformTheme
                                                        .textPrimary),
                                      ),
                                    ),
                                  ],
                                ),
                              );
                            },
                          ),
                        );
                      },
                    ),
                  ),
                  const SizedBox(width: 6),
                ],
                if (saved.isNotEmpty) ...[
                  Center(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 4),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.star_rounded,
                            size: 14,
                            color: VideoPlatformTheme.warning,
                          ),
                          const SizedBox(width: 3),
                          Text(
                            '常用目录:',
                            style: TextStyle(
                              fontSize: 11,
                              color: VideoPlatformTheme.textSecondary,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  Center(
                    child: StatefulBuilder(
                      builder: (rndAllCtx, setRndAllState) {
                        return TvInkWell(
                          borderRadius: BorderRadius.circular(14),
                          onFocusChange: (_) {
                            if (rndAllCtx.mounted) setRndAllState(() {});
                          },
                          onTap: () {
                            _ctrl.scanAndPlayFoldersOrArchives(
                              sources: saved,
                              shuffle: true,
                            );
                          },
                          child: Builder(
                            builder: (ctx) {
                              final isFocused = Focus.of(ctx).hasPrimaryFocus;
                              return Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                  vertical: 4,
                                ),
                                decoration: BoxDecoration(
                                  color:
                                      isFocused
                                          ? VideoPlatformTheme.accent
                                          : VideoPlatformTheme.accent
                                              .withValues(alpha: 0.18),
                                  borderRadius: BorderRadius.circular(14),
                                  border: Border.all(
                                    color:
                                        isFocused
                                            ? const Color(0xFFFFE066)
                                            : VideoPlatformTheme.accent
                                                .withValues(alpha: 0.5),
                                    width: isFocused ? 2.2 : 1.0,
                                  ),
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(
                                      Icons.shuffle_rounded,
                                      size: 13,
                                      color:
                                          isFocused
                                              ? Colors.white
                                              : VideoPlatformTheme.accent,
                                    ),
                                    const SizedBox(width: 4),
                                    Text(
                                      '全部随机 (${saved.length})',
                                      style: TextStyle(
                                        fontSize: 11,
                                        height: 1.2,
                                        fontWeight: FontWeight.w700,
                                        color:
                                            isFocused
                                                ? Colors.white
                                                : VideoPlatformTheme.accent,
                                      ),
                                    ),
                                  ],
                                ),
                              );
                            },
                          ),
                        );
                      },
                    ),
                  ),
                  const SizedBox(width: 6),
                  for (final item in saved) ...[
                    Center(
                      child: StatefulBuilder(
                        builder: (svCtx, setSvState) {
                          return TvInkWell(
                            borderRadius: BorderRadius.circular(14),
                            onFocusChange: (_) {
                              if (svCtx.mounted) setSvState(() {});
                            },
                            onTap:
                                () => _ctrl.scanAndPlayFoldersOrArchives(
                                  sources: [item],
                                  shuffle: true,
                                ),
                            onLongPress:
                                () => _ctrl.addOrToggleSavedMusicFolder(item),
                            child: Builder(
                              builder: (ctx) {
                                final isFocused = Focus.of(ctx).hasPrimaryFocus;
                                return Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 9,
                                    vertical: 4,
                                  ),
                                  decoration: BoxDecoration(
                                    color:
                                        isFocused
                                            ? VideoPlatformTheme.accent
                                                .withValues(alpha: 0.34)
                                            : VideoPlatformTheme.bgCard,
                                    borderRadius: BorderRadius.circular(14),
                                    border: Border.all(
                                      color:
                                          isFocused
                                              ? const Color(0xFFFFE066)
                                              : VideoPlatformTheme.borderSubtle,
                                      width: isFocused ? 2.2 : 1.0,
                                    ),
                                  ),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(
                                        item.isArchive
                                            ? Icons.folder_zip_rounded
                                            : Icons.folder_special_rounded,
                                        size: 13,
                                        color:
                                            isFocused
                                                ? Colors.white
                                                : (item.isArchive
                                                    ? VideoPlatformTheme
                                                        .badgeHot
                                                    : VideoPlatformTheme
                                                        .warning),
                                      ),
                                      const SizedBox(width: 5),
                                      Text(
                                        '${item.mountName}: ${item.title}',
                                        style: TextStyle(
                                          fontSize: 11.5,
                                          height: 1.2,
                                          fontWeight:
                                              isFocused
                                                  ? FontWeight.w700
                                                  : FontWeight.w500,
                                          color:
                                              isFocused
                                                  ? Colors.white
                                                  : VideoPlatformTheme
                                                      .textPrimary,
                                        ),
                                      ),
                                    ],
                                  ),
                                );
                              },
                            ),
                          );
                        },
                      ),
                    ),
                    const SizedBox(width: 6),
                  ],
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildScanningStatusBody() {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox(
              width: 46,
              height: 46,
              child: CircularProgressIndicator(
                strokeWidth: 3,
                color: VideoPlatformTheme.accent,
              ),
            ),
            const SizedBox(height: 16),
            Text(
              _ctrl.scanningStatusText.isNotEmpty
                  ? _ctrl.scanningStatusText
                  : '正在扫描音乐目录与压缩包...',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 15,
                fontWeight: FontWeight.w700,
                color: VideoPlatformTheme.textPrimary,
              ),
            ),
            const SizedBox(height: 8),
            Text(
              '支持递归读取 115 / AList / WebDAV 子文件夹及 .zip / .tar 压缩包内的无损音乐',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 12,
                color: VideoPlatformTheme.textMuted,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildEmptyStandaloneLauncherBody({
    required bool isWide,
    bool compact = false,
  }) {
    final heroCircleSize = compact ? 58.0 : (isWide ? 104.0 : 80.0);
    return Center(
      child: SingleChildScrollView(
        padding: EdgeInsets.all(compact ? 14 : (isWide ? 28 : 18)),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 680),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: heroCircleSize,
                height: heroCircleSize,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  gradient: RadialGradient(
                    colors: [
                      VideoPlatformTheme.accent,
                      VideoPlatformTheme.accent.withValues(alpha: 0.45),
                      VideoPlatformTheme.bgElevated,
                    ],
                  ),
                  border: Border.all(
                    color: VideoPlatformTheme.accentHover.withValues(
                      alpha: 0.6,
                    ),
                    width: 2,
                  ),
                  boxShadow: [
                    BoxShadow(
                      color: VideoPlatformTheme.accent.withValues(alpha: 0.28),
                      blurRadius: 24,
                    ),
                  ],
                ),
                child: Icon(
                  Icons.album_rounded,
                  size: heroCircleSize * 0.5,
                  color: Colors.white,
                ),
              ),
              SizedBox(height: compact ? 10 : (isWide ? 18 : 14)),
              Text(
                '流光 Hi-Fi 云端音乐播放器',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: compact ? 17 : (isWide ? 22 : 18),
                  fontWeight: FontWeight.w800,
                  color: VideoPlatformTheme.textPrimary,
                ),
              ),
              SizedBox(height: compact ? 4 : 8),
              Text(
                compact
                    ? '支持 115 网盘直连 · AList · WebDAV · 本地无损音乐与压缩包直读'
                    : '支持 115 网盘直连 · AList / OpenList · WebDAV · 本机目录\n完整支持 APE / WAV / FLAC / ALAC / DSD / MP3 / M4A 等无损音频，支持直读 .zip / .tar 压缩包音乐与多目录随机播放',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: compact ? 12 : (isWide ? 13.5 : 12.5),
                  height: compact ? 1.35 : 1.5,
                  color: VideoPlatformTheme.textSecondary,
                ),
              ),
              if (_ctrl.errorText.isNotEmpty) ...[
                const SizedBox(height: 8),
                Text(
                  _ctrl.errorText,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 12.5,
                    color: VideoPlatformTheme.danger,
                  ),
                ),
              ],
              SizedBox(height: compact ? 12 : (isWide ? 22 : 16)),
              Wrap(
                spacing: 12,
                runSpacing: 10,
                alignment: WrapAlignment.center,
                children: [
                  FilledButton.icon(
                    style: FilledButton.styleFrom(
                      minimumSize: const Size(160, 40),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 18,
                        vertical: 10,
                      ),
                    ).withTvFocusBorder(),
                    onPressed: _openFolderAndArchivePicker,
                    icon: const Icon(Icons.shuffle_rounded, size: 18),
                    label: const Text(
                      '自选文件夹 / 压缩包随机播放',
                      style: TextStyle(
                        fontSize: 13.5,
                        height: 1.2,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  FilledButton.tonalIcon(
                    style: FilledButton.styleFrom(
                      minimumSize: const Size(160, 40),
                      backgroundColor: VideoPlatformTheme.accent.withValues(
                        alpha: 0.22,
                      ),
                      foregroundColor: VideoPlatformTheme.accent,
                      side: BorderSide(
                        color: VideoPlatformTheme.accent.withValues(
                          alpha: 0.65,
                        ),
                      ),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 18,
                        vertical: 10,
                      ),
                    ).withTvFocusBorder(),
                    onPressed: _openQuickSearchDialog,
                    icon: const Icon(Icons.bolt_rounded, size: 18),
                    label: const Text(
                      '快速搜索云端音乐 (115秒搜)',
                      style: TextStyle(
                        fontSize: 13.5,
                        height: 1.2,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  FilledButton.tonalIcon(
                    style: FilledButton.styleFrom(
                      minimumSize: const Size(160, 40),
                      backgroundColor: VideoPlatformTheme.success.withValues(
                        alpha: 0.18,
                      ),
                      foregroundColor: VideoPlatformTheme.success,
                      side: BorderSide(
                        color: VideoPlatformTheme.success.withValues(
                          alpha: 0.6,
                        ),
                      ),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 18,
                        vertical: 10,
                      ),
                    ).withTvFocusBorder(),
                    onPressed: _openOnlineMusicBrowserDialog,
                    icon: const Icon(Icons.public_rounded, size: 18),
                    label: const Text(
                      '开源在线音源 (免配置直连)',
                      style: TextStyle(
                        fontSize: 13.5,
                        height: 1.2,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  OutlinedButton.icon(
                    style: OutlinedButton.styleFrom(
                      minimumSize: const Size(160, 40),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 10,
                      ),
                    ),
                    onPressed: () => _openSmartPlaylistDialog(initialTab: 0),
                    icon: const Icon(Icons.manage_search_rounded, size: 18),
                    label: const Text(
                      '指定目录搜人名/关键词建表',
                      style: TextStyle(
                        fontSize: 13,
                        height: 1.2,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  OutlinedButton.icon(
                    style: OutlinedButton.styleFrom(
                      minimumSize: const Size(160, 40),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 10,
                      ),
                    ),
                    onPressed: () => _openSmartPlaylistDialog(initialTab: 1),
                    icon: const Icon(Icons.auto_awesome_rounded, size: 18),
                    label: const Text(
                      'AI 智能分析目录分类建表',
                      style: TextStyle(
                        fontSize: 13,
                        height: 1.2,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  if (isWide && _ctrl.savedPlaylists.isNotEmpty)
                    OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(
                        minimumSize: const Size(160, 40),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 16,
                          vertical: 10,
                        ),
                      ),
                      onPressed: _openPlaylistManagerDialog,
                      icon: const Icon(Icons.library_music_rounded, size: 18),
                      label: Text(
                        '播放已保存列表 (${_ctrl.savedPlaylists.length}个)',
                        style: const TextStyle(
                          fontSize: 13,
                          height: 1.2,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  if (_ctrl.savedMusicFolders.isNotEmpty)
                    OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(
                        minimumSize: const Size(160, 40),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 16,
                          vertical: 10,
                        ),
                      ),
                      onPressed: () {
                        _ctrl.scanAndPlayFoldersOrArchives(
                          sources: _ctrl.savedMusicFolders,
                          shuffle: true,
                        );
                      },
                      icon: const Icon(Icons.star_rounded, size: 18),
                      label: Text(
                        '随机播放常用音乐源 (${_ctrl.savedMusicFolders.length}个)',
                        style: const TextStyle(
                          fontSize: 13,
                          height: 1.2,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildVinylTurntablePane(
    FileEntry track,
    ({String title, String artist, String qualityTag}) meta, {
    bool compact = false,
    bool embedTransportControls = false,
    double progress = 0.0,
  }) {
    final activeLyricIdx = _ctrl.activeLyricIndex;
    final currentLyric = _ctrl.currentLyricLineText;
    final nextLyric =
        (activeLyricIdx >= 0 && activeLyricIdx + 1 < _ctrl.lyrics.length)
            ? _ctrl.lyrics[activeLyricIdx + 1].text
            : '';

    return LayoutBuilder(
      builder: (context, constraints) {
        final availH =
            constraints.maxHeight.isFinite ? constraints.maxHeight : 480.0;
        final maxDisc =
            embedTransportControls ? 114.0 : (compact ? 144.0 : 250.0);
        final minDisc = embedTransportControls ? 76.0 : 96.0;
        final discRatio =
            embedTransportControls ? 0.30 : (compact ? 0.40 : 0.46);
        final discSize = (availH * discRatio).clamp(minDisc, maxDisc);
        final pad = embedTransportControls ? 8.0 : (compact ? 10.0 : 20.0);
        return SingleChildScrollView(
          padding: EdgeInsets.all(pad),
          child: ConstrainedBox(
            constraints: BoxConstraints(
              minHeight: math.max(0.0, availH - pad * 2),
            ),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                SizedBox(
                  width: discSize + (compact ? 16 : 40),
                  height: discSize + (compact ? 8 : 16),
                  child: Stack(
                    alignment: Alignment.center,
                    children: [
                      AnimatedContainer(
                        duration: const Duration(milliseconds: 500),
                        width: discSize + 8,
                        height: discSize + 8,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          boxShadow: [
                            BoxShadow(
                              color: VideoPlatformTheme.accent.withValues(
                                alpha: _ctrl.isPlaying ? 0.25 : 0.08,
                              ),
                              blurRadius: compact ? 22 : 36,
                              spreadRadius: compact ? 3 : 6,
                            ),
                          ],
                        ),
                      ),
                      RepaintBoundary(
                        child: RotationTransition(
                          turns: _vinylController,
                          child: Container(
                            width: discSize,
                            height: discSize,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              gradient: const SweepGradient(
                                colors: [
                                  Color(0xFF111318),
                                  Color(0xFF282C37),
                                  Color(0xFF111318),
                                  Color(0xFF282C37),
                                  Color(0xFF111318),
                                ],
                              ),
                              border: Border.all(
                                color: VideoPlatformTheme.accent.withValues(
                                  alpha: 0.45,
                                ),
                                width: compact ? 2.2 : 3,
                              ),
                              boxShadow: [
                                BoxShadow(
                                  color: Colors.black.withValues(alpha: 0.55),
                                  blurRadius: compact ? 14 : 20,
                                ),
                              ],
                            ),
                            child: Stack(
                              alignment: Alignment.center,
                              children: [
                                for (final factor in const [0.88, 0.76, 0.64])
                                  Container(
                                    width: discSize * factor,
                                    height: discSize * factor,
                                    decoration: BoxDecoration(
                                      shape: BoxShape.circle,
                                      border: Border.all(
                                        color: Colors.white.withValues(
                                          alpha: 0.06,
                                        ),
                                        width: 1,
                                      ),
                                    ),
                                  ),
                                Container(
                                  width: discSize * 0.48,
                                  height: discSize * 0.48,
                                  decoration: BoxDecoration(
                                    shape: BoxShape.circle,
                                    border: Border.all(
                                      color: VideoPlatformTheme.accent
                                          .withValues(alpha: 0.75),
                                      width: compact ? 1.8 : 2.5,
                                    ),
                                  ),
                                  child: ClipOval(
                                    child: _buildAlbumCoverWidget(),
                                  ),
                                ),
                                Container(
                                  width: compact ? 10 : 14,
                                  height: compact ? 10 : 14,
                                  decoration: BoxDecoration(
                                    shape: BoxShape.circle,
                                    color: VideoPlatformTheme.bgPrimary,
                                    border: Border.all(
                                      color: Colors.white38,
                                      width: compact ? 1.5 : 2,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                      if (!compact && discSize >= 180)
                        Positioned(
                          top: 0,
                          right: 14,
                          child: AnimatedRotation(
                            turns: _ctrl.isPlaying ? 0.02 : -0.07,
                            duration: const Duration(milliseconds: 420),
                            curve: Curves.easeInOutCubic,
                            alignment: Alignment.topRight,
                            child: SizedBox(
                              width: 72,
                              height: 130,
                              child: CustomPaint(
                                painter: _VinylTonearmPainter(
                                  accentColor: VideoPlatformTheme.accent,
                                ),
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
                SizedBox(height: embedTransportControls ? 6 : (compact ? 8 : 14)),
                Text(
                  meta.title,
                  textAlign: TextAlign.center,
                  maxLines: embedTransportControls ? 1 : 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: embedTransportControls ? 14.5 : (compact ? 15.5 : 20),
                    fontWeight: FontWeight.w800,
                    color: VideoPlatformTheme.textPrimary,
                  ),
                ),
                const SizedBox(height: 3),
                Text(
                  '${meta.artist} · ${_ctrl.activeSubtitle.isNotEmpty ? _ctrl.activeSubtitle : track.formattedSize}',
                  textAlign: TextAlign.center,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: compact ? 11.5 : 13,
                    color: VideoPlatformTheme.textSecondary,
                  ),
                ),
                if (!compact) ...[
                  const SizedBox(height: 10),
                  _AnimatedAudioSpectrumBars(
                    isPlaying: _ctrl.isPlaying,
                    positionMs: _ctrl.position.inMilliseconds,
                  ),
                ],
                SizedBox(height: embedTransportControls ? 6 : 10),
                // Live 2-line synchronized lyrics preview (keeps lyrics visible while right pane shows playlist!)
                StatefulBuilder(
                  builder: (lCtx, setLState) {
                    return TvInkWell(
                      borderRadius: BorderRadius.circular(10),
                      onFocusChange: (_) {
                        if (lCtx.mounted) setLState(() {});
                      },
                      onTap:
                          () => setState(() {
                            _rightTabIndex = _rightTabIndex == 0 ? 1 : 0;
                          }),
                      child: Builder(
                        builder: (ctx) {
                          final isFocused = Focus.of(ctx).hasPrimaryFocus;
                          return Container(
                            width: double.infinity,
                            padding: EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: embedTransportControls ? 5 : 7,
                            ),
                            decoration: BoxDecoration(
                              color:
                                  isFocused
                                      ? VideoPlatformTheme.accent.withValues(
                                        alpha: 0.24,
                                      )
                                      : VideoPlatformTheme.bgCard.withValues(
                                        alpha: 0.72,
                                      ),
                              borderRadius: BorderRadius.circular(10),
                              border: Border.all(
                                color:
                                    isFocused
                                        ? const Color(0xFFFFE066)
                                        : VideoPlatformTheme.borderSubtle,
                                width: isFocused ? 1.8 : 1.0,
                              ),
                            ),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  currentLyric.isNotEmpty
                                      ? '♪ $currentLyric'
                                      : (_ctrl.isLoadingLyrics
                                          ? '正在匹配同步歌词...'
                                          : (_rightTabIndex == 1
                                              ? '点击切换右侧为全屏歌词 ›'
                                              : '点击切换右侧为播放队列 ›')),
                                  textAlign: TextAlign.center,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: compact ? 11.5 : 12.5,
                                    fontWeight: FontWeight.w700,
                                    color:
                                        isFocused
                                            ? Colors.white
                                            : (currentLyric.isNotEmpty
                                                ? VideoPlatformTheme.accent
                                                : VideoPlatformTheme
                                                    .textSecondary),
                                  ),
                                ),
                                if (nextLyric.isNotEmpty &&
                                    !embedTransportControls) ...[
                                  const SizedBox(height: 2),
                                  Text(
                                    nextLyric,
                                    textAlign: TextAlign.center,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 11,
                                      color: VideoPlatformTheme.textMuted,
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          );
                        },
                      ),
                    );
                  },
                ),
                if (embedTransportControls) ...[
                  const SizedBox(height: 6),
                  _buildInlineUltraShortTransportBar(progress),
                ],
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildInlineUltraShortTransportBar(double progress) {
    return Container(
      padding: const EdgeInsets.fromLTRB(8, 4, 8, 4),
      decoration: BoxDecoration(
        color: VideoPlatformTheme.bgCard.withValues(alpha: 0.78),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: VideoPlatformTheme.borderSubtle),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Text(
                CloudMusicBottomDockBar.formatDuration(_ctrl.position),
                style: TextStyle(
                  fontSize: 10.5,
                  fontFeatures: const [FontFeature.tabularFigures()],
                  color: VideoPlatformTheme.textSecondary,
                ),
              ),
              Expanded(
                child: SizedBox(
                  height: 18,
                  child: SliderTheme(
                    data: SliderTheme.of(context).copyWith(
                      trackHeight: 2.5,
                      thumbShape: const RoundSliderThumbShape(
                        enabledThumbRadius: 5,
                      ),
                      overlayShape: const RoundSliderOverlayShape(
                        overlayRadius: 9,
                      ),
                      activeTrackColor: VideoPlatformTheme.accent,
                      inactiveTrackColor: VideoPlatformTheme.borderStrong,
                      thumbColor: VideoPlatformTheme.accentHover,
                    ),
                    child: Slider(
                      value: progress,
                      onChanged: (v) {
                        if (_ctrl.duration > Duration.zero) {
                          _ctrl.seekTo(
                            Duration(
                              milliseconds:
                                  (v * _ctrl.duration.inMilliseconds).round(),
                            ),
                          );
                        }
                      },
                    ),
                  ),
                ),
              ),
              Text(
                CloudMusicBottomDockBar.formatDuration(_ctrl.duration),
                style: TextStyle(
                  fontSize: 10.5,
                  fontFeatures: const [FontFeature.tabularFigures()],
                  color: VideoPlatformTheme.textSecondary,
                ),
              ),
            ],
          ),
          const SizedBox(height: 2),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceEvenly,
            children: [
              IconButton(
                tooltip:
                    '播放模式：${CloudMusicBottomDockBar.playModeLabel(_ctrl.playMode)}',
                visualDensity: VisualDensity.compact,
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                onPressed: _ctrl.cyclePlayMode,
                icon: Icon(
                  CloudMusicBottomDockBar.playModeIcon(_ctrl.playMode),
                  size: 16,
                  color: VideoPlatformTheme.accent,
                ),
              ),
              IconButton(
                tooltip: '上一首',
                visualDensity: VisualDensity.compact,
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 30, minHeight: 30),
                onPressed: () => _ctrl.stepTrack(-1),
                icon: Icon(
                  Icons.skip_previous_rounded,
                  size: 21,
                  color: VideoPlatformTheme.textPrimary,
                ),
              ),
              StatefulBuilder(
                builder: (ppCtx, setPpState) {
                  return TvInkWell(
                    focusNode: _playPauseBtnFocusNode,
                    onFocusChange: (_) {
                      if (ppCtx.mounted) setPpState(() {});
                    },
                    onTap: _ctrl.togglePlayPause,
                    customBorder: const CircleBorder(),
                    child: Builder(
                      builder: (ctx) {
                        final isFocused = Focus.of(ctx).hasPrimaryFocus;
                        return Container(
                          width: 34,
                          height: 34,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            gradient: LinearGradient(
                              colors: [
                                VideoPlatformTheme.accent,
                                VideoPlatformTheme.accentHover,
                              ],
                            ),
                            border: isFocused
                                ? Border.all(
                                    color: const Color(0xFFFFE066),
                                    width: 2.4,
                                  )
                                : null,
                            boxShadow: isFocused
                                ? [
                                    BoxShadow(
                                      color: const Color(0xFFFFE066)
                                          .withValues(alpha: 0.45),
                                      blurRadius: 10,
                                    ),
                                  ]
                                : null,
                          ),
                          child: _ctrl.isLoadingTrack
                              ? const Padding(
                                  padding: EdgeInsets.all(8),
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                    color: Colors.white,
                                  ),
                                )
                              : Icon(
                                  _ctrl.isPlaying
                                      ? Icons.pause_rounded
                                      : Icons.play_arrow_rounded,
                                  color: Colors.white,
                                  size: 20,
                                ),
                        );
                      },
                    ),
                  );
                },
              ),
              IconButton(
                tooltip: '下一首',
                visualDensity: VisualDensity.compact,
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 30, minHeight: 30),
                onPressed: () => _ctrl.stepTrack(1),
                icon: Icon(
                  Icons.skip_next_rounded,
                  size: 21,
                  color: VideoPlatformTheme.textPrimary,
                ),
              ),
              StatefulBuilder(
                builder: (spCtx, setSpState) {
                  return TvInkWell(
                    borderRadius: BorderRadius.circular(8),
                    onFocusChange: (_) {
                      if (spCtx.mounted) setSpState(() {});
                    },
                    onTap: _ctrl.cycleSpeed,
                    child: Builder(
                      builder: (ctx) {
                        final isFocused = Focus.of(ctx).hasPrimaryFocus;
                        return Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: isFocused
                                ? VideoPlatformTheme.accent
                                    .withValues(alpha: 0.34)
                                : VideoPlatformTheme.bgElevated,
                            borderRadius: BorderRadius.circular(8),
                            border: Border.all(
                              color: isFocused
                                  ? const Color(0xFFFFE066)
                                  : VideoPlatformTheme.borderSubtle,
                              width: isFocused ? 2.0 : 1.0,
                            ),
                          ),
                          child: Text(
                            '${_ctrl.speed}x',
                            style: TextStyle(
                              fontSize: 10.5,
                              fontWeight: FontWeight.w700,
                              color: isFocused
                                  ? Colors.white
                                  : VideoPlatformTheme.textPrimary,
                            ),
                          ),
                        );
                      },
                    ),
                  );
                },
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildAlbumCoverWidget() {
    final bytes = _ctrl.coverImageBytes;
    if (bytes != null && bytes.isNotEmpty) {
      return Image.memory(
        bytes,
        fit: BoxFit.cover,
        errorBuilder: (_, __, ___) => _defaultAlbumArt(),
      );
    }
    final url = _ctrl.coverImageUrl;
    if (url != null && url.isNotEmpty) {
      if (_ctrl.coverIsLocalFile) {
        return Image.file(
          File(url),
          fit: BoxFit.cover,
          errorBuilder: (_, __, ___) => _defaultAlbumArt(),
        );
      }
      return Image.network(
        url,
        headers:
            _ctrl.coverImageHeaders.isEmpty ? null : _ctrl.coverImageHeaders,
        fit: BoxFit.cover,
        errorBuilder: (_, __, ___) => _defaultAlbumArt(),
      );
    }
    return _defaultAlbumArt();
  }

  Widget _defaultAlbumArt() {
    return Container(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            VideoPlatformTheme.accent,
            VideoPlatformTheme.accentHover,
            VideoPlatformTheme.bgElevated,
          ],
        ),
      ),
      child: const Center(
        child: Icon(Icons.music_note_rounded, size: 46, color: Colors.white),
      ),
    );
  }

  Widget _buildRightLyricsAndQueuePane(
    FileEntry currentTrack, {
    bool compact = false,
  }) {
    return Column(
      children: [
        TvFocusZone(
          zoneKey: _rightHeaderZoneKey,
          child: Padding(
            padding:
                compact
                    ? const EdgeInsets.fromLTRB(12, 4, 12, 4)
                    : const EdgeInsets.fromLTRB(18, 12, 18, 10),
          child: Row(
            children: [
              _buildTabPill(
                index: 1,
                icon: Icons.queue_music_rounded,
                label:
                    compact
                        ? '队列 (${_ctrl.queue.length})'
                        : '播放队列 (${_ctrl.queue.length})',
                compact: compact,
              ),
              SizedBox(width: compact ? 6 : 10),
              _buildTabPill(
                index: 0,
                icon: Icons.lyrics_rounded,
                label: compact ? '同步歌词' : '实时同步歌词',
                compact: compact,
              ),
              if (compact && _rightTabIndex == 1) ...[
                const SizedBox(width: 8),
                Expanded(
                  child: SizedBox(
                    height: 30,
                    child: TextField(
                      controller: _queueFilterCtrl,
                      onChanged:
                          (v) => setState(() {
                            _queueSearch = v;
                            _queuePageIndex = 0;
                          }),
                      style: const TextStyle(fontSize: 12),
                      decoration: InputDecoration(
                        hintText: '在队列中搜歌...',
                        prefixIcon: const Icon(Icons.search_rounded, size: 15),
                        prefixIconConstraints: const BoxConstraints(
                          minWidth: 30,
                          minHeight: 28,
                        ),
                        suffixIcon:
                            _queueSearch.isNotEmpty
                                ? IconButton(
                                  visualDensity: VisualDensity.compact,
                                  padding: EdgeInsets.zero,
                                  constraints: const BoxConstraints(
                                    minWidth: 26,
                                    minHeight: 26,
                                  ),
                                  icon: const Icon(
                                    Icons.clear_rounded,
                                    size: 14,
                                  ),
                                  onPressed: () {
                                    _queueFilterCtrl.clear();
                                    setState(() {
                                      _queueSearch = '';
                                      _queuePageIndex =
                                          _ctrl.currentIndex >= 0
                                              ? _ctrl.currentIndex ~/
                                                  _queuePageSize
                                              : 0;
                                    });
                                  },
                                )
                                : null,
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 4,
                        ),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(8),
                        ),
                        focusedBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(8),
                          borderSide: const BorderSide(
                            color: Color(0xFFFFE066),
                            width: 2.2,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 4),
                IconButton(
                  tooltip: '随机重排',
                  visualDensity: VisualDensity.compact,
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(
                    minWidth: 30,
                    minHeight: 30,
                  ),
                  onPressed: _ctrl.shuffleCurrentQueue,
                  icon: const Icon(Icons.shuffle_rounded, size: 16),
                ),
                IconButton(
                  tooltip: '新建列表',
                  visualDensity: VisualDensity.compact,
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(
                    minWidth: 30,
                    minHeight: 30,
                  ),
                  onPressed: _promptCreatePlaylist,
                  icon: const Icon(Icons.playlist_add_rounded, size: 17),
                ),
                IconButton(
                  tooltip: '播放列表管理',
                  visualDensity: VisualDensity.compact,
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(
                    minWidth: 30,
                    minHeight: 30,
                  ),
                  onPressed: _openPlaylistManagerDialog,
                  icon: Icon(
                    Icons.library_music_rounded,
                    size: 17,
                    color: VideoPlatformTheme.accent,
                  ),
                ),
              ] else ...[
                const Spacer(),
                if (_rightTabIndex == 0 && _ctrl.lyricsSourceLabel.isNotEmpty)
                  Flexible(
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 3,
                      ),
                      decoration: BoxDecoration(
                        color: VideoPlatformTheme.accent.withValues(
                          alpha: 0.14,
                        ),
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Text(
                        _ctrl.lyricsSourceLabel,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11,
                          color: VideoPlatformTheme.accent,
                        ),
                      ),
                    ),
                  ),
              ],
            ],
          ),
        ),
        ),
        Divider(height: 1, color: VideoPlatformTheme.borderSubtle),
        Expanded(
          child: TvFocusZone(
            zoneKey: _rightListZoneKey,
            child:
                _rightTabIndex == 0
                    ? _buildSynchronizedLyricsView()
                    : _buildPlaylistQueueView(compact: compact),
          ),
        ),
      ],
    );
  }

  Widget _buildTabPill({
    required int index,
    required IconData icon,
    required String label,
    bool compact = false,
  }) {
    final selected = _rightTabIndex == index;
    return StatefulBuilder(
      builder: (pillCtx, setPillState) {
        return TvInkWell(
          onFocusChange: (_) {
            if (pillCtx.mounted) setPillState(() {});
          },
          onTap: () => setState(() => _rightTabIndex = index),
          borderRadius: BorderRadius.circular(18),
          child: Builder(
            builder: (ctx) {
              final isFocused = Focus.of(ctx).hasPrimaryFocus;
              return Container(
                padding: EdgeInsets.symmetric(
                  horizontal: compact ? 10 : 14,
                  vertical: compact ? 4.5 : 7,
                ),
                decoration: BoxDecoration(
                  color:
                      isFocused
                          ? VideoPlatformTheme.accent.withValues(alpha: 0.34)
                          : (selected
                              ? VideoPlatformTheme.accent.withValues(
                                alpha: 0.22,
                              )
                              : VideoPlatformTheme.bgCard),
                  borderRadius: BorderRadius.circular(18),
                  border: Border.all(
                    color:
                        isFocused
                            ? const Color(0xFFFFE066)
                            : (selected
                                ? VideoPlatformTheme.accent
                                : VideoPlatformTheme.borderSubtle),
                    width: isFocused ? 2.2 : 1.0,
                  ),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      icon,
                      size: compact ? 14 : 16,
                      color:
                          isFocused
                              ? Colors.white
                              : (selected
                                  ? VideoPlatformTheme.accent
                                  : VideoPlatformTheme.textSecondary),
                    ),
                    SizedBox(width: compact ? 4 : 6),
                    Text(
                      label,
                      style: TextStyle(
                        fontSize: compact ? 11.5 : 12.5,
                        height: 1.2,
                        fontWeight:
                            (selected || isFocused)
                                ? FontWeight.w700
                                : FontWeight.w500,
                        color:
                            isFocused
                                ? Colors.white
                                : (selected
                                    ? VideoPlatformTheme.accent
                                    : VideoPlatformTheme.textSecondary),
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
        );
      },
    );
  }

  Widget _buildSynchronizedLyricsView() {
    if (_ctrl.isLoadingLyrics) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            CircularProgressIndicator(
              strokeWidth: 2.5,
              color: VideoPlatformTheme.accent,
            ),
            const SizedBox(height: 12),
            Text(
              '正在匹配同目录 / 压缩包内 .lrc 歌词与云端同步歌词...',
              style: TextStyle(
                fontSize: 13,
                color: VideoPlatformTheme.textSecondary,
              ),
            ),
          ],
        ),
      );
    }

    final lines = _ctrl.lyrics;
    if (lines.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.lyrics_outlined,
                size: 46,
                color: VideoPlatformTheme.textMuted.withValues(alpha: 0.45),
              ),
              const SizedBox(height: 12),
              Text(
                '当前曲目暂无同步歌词',
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w600,
                  color: VideoPlatformTheme.textSecondary,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                '支持自动加载 115 / AList 同目录或压缩包内的同名 .lrc 歌词文件，或自动从 LRCLIB 匹配云端同步歌词',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 12,
                  color: VideoPlatformTheme.textMuted,
                ),
              ),
              const SizedBox(height: 16),
              OutlinedButton.icon(
                onPressed:
                    () => setState(() {
                      _rightTabIndex = 1;
                      _mobileViewIndex = 2;
                    }),
                icon: const Icon(Icons.queue_music_rounded, size: 16),
                label: Text('查看当前播放队列 (${_ctrl.queue.length} 首)'),
              ),
            ],
          ),
        ),
      );
    }

    final activeIdx = _ctrl.activeLyricIndex;
    return ListView.builder(
      controller: _lyricsScrollController,
      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 40),
      itemCount: lines.length,
      itemBuilder: (context, idx) {
        final line = lines[idx];
        final isActive = idx == activeIdx;
        return StatefulBuilder(
          builder: (lRowCtx, setLRowState) {
            return TvInkWell(
              onFocusChange: (_) {
                if (lRowCtx.mounted) setLRowState(() {});
              },
              onTap: () => _ctrl.seekTo(line.timestamp),
              borderRadius: BorderRadius.circular(8),
              child: Builder(
                builder: (ctx) {
                  final isFocused = Focus.of(ctx).hasPrimaryFocus;
                  return AnimatedContainer(
                    duration: const Duration(milliseconds: 220),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 8,
                    ),
                    decoration: BoxDecoration(
                      color:
                          isFocused
                              ? VideoPlatformTheme.accent.withValues(
                                alpha: 0.24,
                              )
                              : (isActive
                                  ? VideoPlatformTheme.accent.withValues(
                                    alpha: 0.14,
                                  )
                                  : Colors.transparent),
                      borderRadius: BorderRadius.circular(8),
                      border:
                          isFocused
                              ? Border.all(
                                color: const Color(0xFFFFE066),
                                width: 1.8,
                              )
                              : null,
                    ),
                    child: Row(
                      children: [
                        Text(
                          CloudMusicBottomDockBar.formatDuration(
                            line.timestamp,
                          ),
                          style: TextStyle(
                            fontSize: 11,
                            fontFeatures: const [FontFeature.tabularFigures()],
                            color:
                                isFocused
                                    ? Colors.white
                                    : (isActive
                                        ? VideoPlatformTheme.accent
                                        : VideoPlatformTheme.textMuted),
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            line.text,
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              fontSize: isActive ? 16 : 13.5,
                              fontWeight:
                                  (isActive || isFocused)
                                      ? FontWeight.w800
                                      : FontWeight.w400,
                              color:
                                  isFocused
                                      ? Colors.white
                                      : (isActive
                                          ? VideoPlatformTheme.accent
                                          : VideoPlatformTheme.textSecondary),
                              shadows:
                                  isActive
                                      ? [
                                        Shadow(
                                          color: VideoPlatformTheme.accent
                                              .withValues(alpha: 0.45),
                                          blurRadius: 12,
                                        ),
                                      ]
                                      : null,
                            ),
                          ),
                        ),
                      ],
                    ),
                  );
                },
              ),
            );
          },
        );
      },
    );
  }

  List<({int index, FileEntry entry})> _matchingQueueTracks() {
    final search = _queueSearch.trim().toLowerCase();
    return [
      for (final (index, entry) in _ctrl.queue.indexed)
        if (search.isEmpty || entry.name.toLowerCase().contains(search))
          (index: index, entry: entry),
    ];
  }

  Widget _buildMobilePlaylistQueue() {
    final items = _matchingQueueTracks();
    final count = _ctrl.queue.length;
    final theme = Theme.of(context);
    return Material(
      type: MaterialType.transparency,
      child: CustomScrollView(
        key: PageStorageKey('music-queue-${_ctrl.activePlaylistId}'),
        keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
        slivers: [
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
            sliver: SliverToBoxAdapter(
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          _ctrl.activePlaylistName,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.titleLarge,
                        ),
                        const SizedBox(height: 2),
                        Text(
                          '$count 首',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: VideoPlatformTheme.textSecondary,
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (count > 1)
                    IconButton(
                      tooltip: '随机播放列表',
                      icon: const Icon(Icons.shuffle_rounded),
                      onPressed: _ctrl.shuffleCurrentQueue,
                    ),
                ],
              ),
            ),
          ),
          if (count > 0)
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
              sliver: SliverToBoxAdapter(
                child: TextField(
                  controller: _queueFilterCtrl,
                  onChanged:
                      (value) => setState(() {
                        _queueSearch = value;
                        _queuePageIndex = 0;
                      }),
                  textInputAction: TextInputAction.search,
                  decoration: InputDecoration(
                    hintText: '搜索歌曲',
                    prefixIcon: const Icon(Icons.search_rounded),
                    suffixIcon:
                        _queueSearch.isEmpty
                            ? null
                            : IconButton(
                              tooltip: '清除搜索',
                              icon: const Icon(Icons.clear_rounded),
                              onPressed: () {
                                _queueFilterCtrl.clear();
                                setState(() => _queueSearch = '');
                              },
                            ),
                    filled: true,
                    fillColor: VideoPlatformTheme.bgCard,
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(12),
                      borderSide: BorderSide.none,
                    ),
                  ),
                ),
              ),
            ),
          if (items.isEmpty)
            SliverFillRemaining(
              hasScrollBody: false,
              child: Center(
                child: Padding(
                  padding: const EdgeInsets.all(20),
                  child:
                      count == 0
                          ? _buildEmptyPlaylistState()
                          : Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const Text('未找到匹配的歌曲'),
                              if (_queueSearch.trim().isNotEmpty) ...[
                                const SizedBox(height: 12),
                                FilledButton.tonalIcon(
                                  onPressed:
                                      () => _openQuickSearchDialog(
                                        initialQuery: _queueSearch.trim(),
                                      ),
                                  icon: const Icon(
                                    Icons.bolt_rounded,
                                    size: 16,
                                  ),
                                  label: Text(
                                    '去云端快速搜索「${_queueSearch.trim()}」',
                                  ),
                                ),
                              ],
                            ],
                          ),
                ),
              ),
            )
          else
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
              sliver: SliverList.builder(
                itemCount: items.length,
                itemBuilder:
                    (_, index) => Padding(
                      padding: const EdgeInsets.only(bottom: 4),
                      child: _buildQueueTrackCard(items[index], compact: true),
                    ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildEmptyPlaylistState({bool showName = false}) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(
          Icons.queue_music_rounded,
          size: 36,
          color: VideoPlatformTheme.accent,
        ),
        const SizedBox(height: 12),
        if (showName) ...[
          Text(
            _ctrl.activePlaylistName,
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.titleLarge,
          ),
          const SizedBox(height: 4),
        ],
        Text(
          _ctrl.errorText.isEmpty ? '此列表还没有歌曲' : _ctrl.errorText,
          textAlign: TextAlign.center,
        ),
        const SizedBox(height: 12),
        FilledButton.icon(
          onPressed: _openFolderAndArchivePicker,
          icon: const Icon(Icons.add_rounded),
          label: const Text('添加音乐'),
        ),
      ],
    );
  }

  Widget _buildPlaylistQueueView({bool compact = false}) {
    final allMatching = _matchingQueueTracks();
    final totalCount = allMatching.length;
    final pageCount = math.max(
      1,
      (totalCount + _queuePageSize - 1) ~/ _queuePageSize,
    );
    final safePage = _queuePageIndex.clamp(0, pageCount - 1);
    final pageStart = safePage * _queuePageSize;
    final pageEnd = math.min(totalCount, pageStart + _queuePageSize);
    final pageItems =
        pageStart < pageEnd
            ? allMatching.sublist(pageStart, pageEnd)
            : const <({int index, FileEntry entry})>[];

    return Column(
      children: [
        if (!compact)
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 10, 14, 6),
            child: Row(
              children: [
                Expanded(
                  child: SizedBox(
                    height: 36,
                    child: TextField(
                      controller: _queueFilterCtrl,
                      onChanged:
                          (v) => setState(() {
                            _queueSearch = v;
                            _queuePageIndex = 0;
                          }),
                      style: const TextStyle(fontSize: 13),
                      decoration: InputDecoration(
                        hintText: '在播放队列中搜索歌曲...',
                        prefixIcon: const Icon(Icons.search_rounded, size: 17),
                        suffixIcon:
                            _queueSearch.isNotEmpty
                                ? IconButton(
                                  icon: const Icon(
                                    Icons.clear_rounded,
                                    size: 15,
                                  ),
                                  onPressed: () {
                                    _queueFilterCtrl.clear();
                                    setState(() {
                                      _queueSearch = '';
                                      _queuePageIndex =
                                          _ctrl.currentIndex >= 0
                                              ? _ctrl.currentIndex ~/
                                                  _queuePageSize
                                              : 0;
                                    });
                                  },
                                )
                                : null,
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 10,
                        ),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(8),
                        ),
                        focusedBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(8),
                          borderSide: const BorderSide(
                            color: Color(0xFFFFE066),
                            width: 2.2,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                OutlinedButton.icon(
                  onPressed: _ctrl.shuffleCurrentQueue,
                  icon: const Icon(Icons.shuffle_rounded, size: 15),
                  label: const Text('随机重排', style: TextStyle(fontSize: 12)),
                ),
                const SizedBox(width: 6),
                OutlinedButton.icon(
                  onPressed: _promptCreatePlaylist,
                  icon: const Icon(Icons.playlist_add_rounded, size: 15),
                  label: const Text('新建列表', style: TextStyle(fontSize: 12)),
                ),
                const SizedBox(width: 6),
                IconButton(
                  tooltip: '播放列表管理',
                  visualDensity: VisualDensity.compact,
                  onPressed: _openPlaylistManagerDialog,
                  icon: Icon(
                    Icons.library_music_rounded,
                    size: 18,
                    color: VideoPlatformTheme.accent,
                  ),
                ),
              ],
            ),
          ),
        if (pageCount > 1)
          SizedBox(
            height: compact ? 26 : 32,
            child: ListView.separated(
              padding: EdgeInsets.symmetric(horizontal: compact ? 10 : 14),
              scrollDirection: Axis.horizontal,
              itemCount: pageCount,
              separatorBuilder: (_, __) => const SizedBox(width: 6),
              itemBuilder: (context, pIdx) {
                final s = pIdx * _queuePageSize + 1;
                final e = math.min(totalCount, (pIdx + 1) * _queuePageSize);
                final isSelectedPage = pIdx == safePage;
                return Center(
                  child: StatefulBuilder(
                    builder: (pgCtx, setPgState) {
                      return TvInkWell(
                        borderRadius: BorderRadius.circular(14),
                        onFocusChange: (_) {
                          if (pgCtx.mounted) setPgState(() {});
                        },
                        onTap: () => setState(() => _queuePageIndex = pIdx),
                        child: Builder(
                          builder: (ctx) {
                            final isFocused = Focus.of(ctx).hasPrimaryFocus;
                            return Container(
                              padding: EdgeInsets.symmetric(
                                horizontal: compact ? 8 : 10,
                                vertical: compact ? 2 : 4,
                              ),
                              decoration: BoxDecoration(
                                color:
                                    isFocused
                                        ? VideoPlatformTheme.accent.withValues(
                                          alpha: 0.34,
                                        )
                                        : (isSelectedPage
                                            ? VideoPlatformTheme.accent
                                                .withValues(alpha: 0.22)
                                            : VideoPlatformTheme.bgCard),
                                borderRadius: BorderRadius.circular(14),
                                border: Border.all(
                                  color:
                                      isFocused
                                          ? const Color(0xFFFFE066)
                                          : (isSelectedPage
                                              ? VideoPlatformTheme.accent
                                              : VideoPlatformTheme
                                                  .borderSubtle),
                                  width: isFocused ? 1.8 : 1.0,
                                ),
                              ),
                              child: Text(
                                '$s-$e',
                                style: TextStyle(
                                  fontSize: compact ? 10.5 : 11.5,
                                  fontWeight:
                                      (isSelectedPage || isFocused)
                                          ? FontWeight.w700
                                          : FontWeight.w500,
                                  color:
                                      isFocused
                                          ? Colors.white
                                          : (isSelectedPage
                                              ? VideoPlatformTheme.accent
                                              : VideoPlatformTheme
                                                  .textSecondary),
                                ),
                              ),
                            );
                          },
                        ),
                      );
                    },
                  ),
                );
              },
            ),
          ),
        Expanded(
          child:
              pageItems.isEmpty
                  ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(16),
                      child:
                          _ctrl.queue.isEmpty
                              ? _buildEmptyPlaylistState()
                              : Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Text(
                                    '当前播放队列中未找到「${_queueSearch.trim()}」',
                                    style: TextStyle(
                                      color: VideoPlatformTheme.textSecondary,
                                    ),
                                  ),
                                  if (_queueSearch.trim().isNotEmpty) ...[
                                    const SizedBox(height: 10),
                                    FilledButton.tonalIcon(
                                      onPressed:
                                          () => _openQuickSearchDialog(
                                            initialQuery: _queueSearch.trim(),
                                          ),
                                      icon: const Icon(
                                        Icons.bolt_rounded,
                                        size: 16,
                                      ),
                                      label: Text(
                                        '去云端全盘秒搜「${_queueSearch.trim()}」',
                                      ),
                                    ),
                                  ],
                                ],
                              ),
                    ),
                  )
                  : ListView.separated(
                    padding: EdgeInsets.symmetric(
                      horizontal: compact ? 10 : 12,
                      vertical: compact ? 4 : 6,
                    ),
                    itemCount: pageItems.length,
                    separatorBuilder:
                        (_, __) => SizedBox(height: compact ? 3 : 4),
                    itemBuilder:
                        (_, index) => _buildQueueTrackCard(
                          pageItems[index],
                          dense: compact,
                        ),
                  ),
        ),
      ],
    );
  }

  Widget _buildQueueTrackCard(
    ({int index, FileEntry entry}) item, {
    bool compact = false,
    bool dense = false,
  }) {
    final isCurrent = item.index == _ctrl.currentIndex;
    final mountTitle = _ctrl.mountNameFor(item.entry);
    final meta = CloudMusicController.parseTrackMetadata(
      item.entry,
      fallbackArtist: mountTitle,
    );
    final subtitleParts = <String>[
      if (meta.artist.isNotEmpty) meta.artist,
      if (mountTitle.isNotEmpty && mountTitle != meta.artist) mountTitle,
      item.entry.formattedSize,
    ];
    final extension =
        item.entry.normalizedExt.replaceAll('.', '').toUpperCase();
    final format = item.entry.isInsideArchive ? '📦 $extension' : extension;

    return _MusicQueueTrackCard(
      key: ValueKey('music_q_track_${item.index}_${item.entry.path}'),
      trackIndex: item.index,
      title: meta.title,
      subtitle: subtitleParts.join(' · '),
      format: format,
      isCurrent: isCurrent,
      compact: compact,
      dense: dense,
      onPlay: () => _ctrl.playQueueIndex(item.index),
      onRemove: () => _ctrl.removeTrackAt(item.index),
    );
  }

  Widget _buildBottomControlDeck(
    double progress, {
    required bool isWide,
    bool compactHeight = false,
  }) {
    final screenW = MediaQuery.sizeOf(context).width;
    final isCompactDeck = screenW < 760;

    return Padding(
      padding: EdgeInsets.fromLTRB(
        isCompactDeck ? 12 : (compactHeight ? 16 : 22),
        compactHeight ? 3 : (isCompactDeck ? 6 : 10),
        isCompactDeck ? 12 : (compactHeight ? 16 : 22),
        compactHeight ? 5 : (isCompactDeck ? 10 : 16),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          StatefulBuilder(
            builder: (scrubCtx, setScrubState) {
              return Focus(
                onFocusChange: (_) {
                  if (scrubCtx.mounted) setScrubState(() {});
                },
                onKeyEvent: (node, event) {
                  if (event is KeyDownEvent || event is KeyRepeatEvent) {
                    if (event.logicalKey == LogicalKeyboardKey.arrowLeft) {
                      _ctrl.seekRelative(const Duration(seconds: -5));
                      return KeyEventResult.handled;
                    }
                    if (event.logicalKey == LogicalKeyboardKey.arrowRight) {
                      _ctrl.seekRelative(const Duration(seconds: 5));
                      return KeyEventResult.handled;
                    }
                    if (event is KeyDownEvent &&
                        (event.logicalKey == LogicalKeyboardKey.select ||
                            event.logicalKey == LogicalKeyboardKey.enter ||
                            event.logicalKey ==
                                LogicalKeyboardKey.numpadEnter ||
                            event.logicalKey == LogicalKeyboardKey.space ||
                            event.logicalKey ==
                                LogicalKeyboardKey.gameButtonA)) {
                      _ctrl.togglePlayPause();
                      return KeyEventResult.handled;
                    }
                  }
                  return KeyEventResult.ignored;
                },
                child: Builder(
                  builder: (ctx) {
                    final hasBarFocus = Focus.of(ctx).hasPrimaryFocus;
                    return Container(
                      padding: EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: compactHeight ? 1 : 2,
                      ),
                      decoration: BoxDecoration(
                        color:
                            hasBarFocus
                                ? VideoPlatformTheme.accent.withValues(
                                  alpha: 0.16,
                                )
                                : Colors.transparent,
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(
                          color:
                              hasBarFocus
                                  ? const Color(0xFFFFE066)
                                  : Colors.transparent,
                          width: 1.5,
                        ),
                      ),
                      child: Row(
                        children: [
                          SizedBox(
                            width: 44,
                            child: Text(
                              CloudMusicBottomDockBar.formatDuration(
                                _ctrl.position,
                              ),
                              style: TextStyle(
                                fontSize: compactHeight ? 11 : 11.5,
                                fontWeight:
                                    hasBarFocus
                                        ? FontWeight.w700
                                        : FontWeight.w500,
                                fontFeatures: const [
                                  FontFeature.tabularFigures(),
                                ],
                                color:
                                    hasBarFocus
                                        ? Colors.white
                                        : VideoPlatformTheme.textSecondary,
                              ),
                            ),
                          ),
                          Expanded(
                            child: SizedBox(
                              height: compactHeight ? 20 : 28,
                              child: ExcludeFocus(
                                child: SliderTheme(
                                  data: SliderTheme.of(context).copyWith(
                                    trackHeight: hasBarFocus ? 5.0 : 3.5,
                                    thumbShape: RoundSliderThumbShape(
                                      enabledThumbRadius:
                                          hasBarFocus ? 8.0 : 6.0,
                                    ),
                                    overlayShape: RoundSliderOverlayShape(
                                      overlayRadius: compactHeight ? 10 : 14,
                                    ),
                                    activeTrackColor:
                                        hasBarFocus
                                            ? const Color(0xFFFFE066)
                                            : VideoPlatformTheme.accent,
                                    inactiveTrackColor:
                                        VideoPlatformTheme.borderStrong,
                                    thumbColor:
                                        hasBarFocus
                                            ? const Color(0xFFFFE066)
                                            : VideoPlatformTheme.accentHover,
                                  ),
                                  child: Slider(
                                    value: progress,
                                    onChanged: (v) {
                                      if (_ctrl.duration > Duration.zero) {
                                        _ctrl.seekTo(
                                          Duration(
                                            milliseconds:
                                                (v *
                                                        _ctrl
                                                            .duration
                                                            .inMilliseconds)
                                                    .round(),
                                          ),
                                        );
                                      }
                                    },
                                  ),
                                ),
                              ),
                            ),
                          ),
                          SizedBox(
                            width: 44,
                            child: Text(
                              CloudMusicBottomDockBar.formatDuration(
                                _ctrl.duration,
                              ),
                              textAlign: TextAlign.right,
                              style: TextStyle(
                                fontSize: compactHeight ? 11 : 11.5,
                                fontFeatures: const [
                                  FontFeature.tabularFigures(),
                                ],
                                color:
                                    hasBarFocus
                                        ? Colors.white
                                        : VideoPlatformTheme.textSecondary,
                              ),
                            ),
                          ),
                          if (hasBarFocus && isWide) ...[
                            const SizedBox(width: 8),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                color: VideoPlatformTheme.accent,
                                borderRadius: BorderRadius.circular(5),
                              ),
                              child: const Text(
                                '◀▶ 快退/快进5s · ▲▼ 切换按钮',
                                style: TextStyle(
                                  fontSize: 10,
                                  fontWeight: FontWeight.w700,
                                  color: Colors.white,
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                    );
                  },
                ),
              );
            },
          ),
          if (isCompactDeck)
            Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                  children: [
                    IconButton(
                      style: IconButton.styleFrom(
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      tooltip:
                          '播放模式：${CloudMusicBottomDockBar.playModeLabel(_ctrl.playMode)}',
                      visualDensity: VisualDensity.compact,
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints(
                        minWidth: 32,
                        minHeight: 32,
                      ),
                      onPressed: _ctrl.cyclePlayMode,
                      icon: Icon(
                        CloudMusicBottomDockBar.playModeIcon(_ctrl.playMode),
                        size: 19,
                        color: VideoPlatformTheme.accent,
                      ),
                    ),
                    IconButton(
                      style: IconButton.styleFrom(
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      tooltip: '快退 5 秒',
                      visualDensity: VisualDensity.compact,
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints(
                        minWidth: 32,
                        minHeight: 32,
                      ),
                      onPressed:
                          () => _ctrl.seekRelative(const Duration(seconds: -5)),
                      icon: Icon(
                        Icons.replay_5_rounded,
                        color: VideoPlatformTheme.textSecondary,
                        size: 19,
                      ),
                    ),
                    IconButton(
                      style: IconButton.styleFrom(
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      tooltip: '上一首',
                      visualDensity: VisualDensity.compact,
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints(
                        minWidth: 34,
                        minHeight: 34,
                      ),
                      onPressed: () => _ctrl.stepTrack(-1),
                      icon: Icon(
                        Icons.skip_previous_rounded,
                        color: VideoPlatformTheme.textPrimary,
                        size: 25,
                      ),
                    ),
                    StatefulBuilder(
                      builder: (cPlayCtx, setCPlayState) {
                        return TvInkWell(
                          focusNode: _playPauseBtnFocusNode,
                          onFocusChange: (_) {
                            if (cPlayCtx.mounted) setCPlayState(() {});
                          },
                          onTap: _ctrl.togglePlayPause,
                          customBorder: const CircleBorder(),
                          child: Builder(
                            builder: (ctx) {
                              final isFocused = Focus.of(ctx).hasPrimaryFocus;
                              return Container(
                                width: 44,
                                height: 44,
                                decoration: BoxDecoration(
                                  shape: BoxShape.circle,
                                  gradient: LinearGradient(
                                    colors: [
                                      VideoPlatformTheme.accent,
                                      VideoPlatformTheme.accentHover,
                                    ],
                                  ),
                                  border:
                                      isFocused
                                          ? Border.all(
                                            color: const Color(0xFFFFE066),
                                            width: 2.6,
                                          )
                                          : null,
                                  boxShadow: [
                                    BoxShadow(
                                      color: VideoPlatformTheme.accent
                                          .withValues(
                                            alpha: isFocused ? 0.75 : 0.4,
                                          ),
                                      blurRadius: isFocused ? 18 : 12,
                                    ),
                                  ],
                                ),
                                child:
                                    _ctrl.isLoadingTrack
                                        ? const Padding(
                                          padding: EdgeInsets.all(11),
                                          child: CircularProgressIndicator(
                                            strokeWidth: 2.2,
                                            color: Colors.white,
                                          ),
                                        )
                                        : Icon(
                                          _ctrl.isPlaying
                                              ? Icons.pause_rounded
                                              : Icons.play_arrow_rounded,
                                          color: Colors.white,
                                          size: 25,
                                        ),
                              );
                            },
                          ),
                        );
                      },
                    ),
                    IconButton(
                      style: IconButton.styleFrom(
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      tooltip: '下一首',
                      visualDensity: VisualDensity.compact,
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints(
                        minWidth: 34,
                        minHeight: 34,
                      ),
                      onPressed: () => _ctrl.stepTrack(1),
                      icon: Icon(
                        Icons.skip_next_rounded,
                        color: VideoPlatformTheme.textPrimary,
                        size: 25,
                      ),
                    ),
                    IconButton(
                      style: IconButton.styleFrom(
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      tooltip: '快进 5 秒',
                      visualDensity: VisualDensity.compact,
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints(
                        minWidth: 32,
                        minHeight: 32,
                      ),
                      onPressed:
                          () => _ctrl.seekRelative(const Duration(seconds: 5)),
                      icon: Icon(
                        Icons.forward_5_rounded,
                        color: VideoPlatformTheme.textSecondary,
                        size: 19,
                      ),
                    ),
                    TvInkWell(
                      borderRadius: BorderRadius.circular(10),
                      onTap: _ctrl.cycleSpeed,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 3,
                        ),
                        decoration: BoxDecoration(
                          color: VideoPlatformTheme.bgCard,
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(
                            color: VideoPlatformTheme.borderSubtle,
                          ),
                        ),
                        child: Text(
                          '${_ctrl.speed}x',
                          style: TextStyle(
                            fontSize: 10.5,
                            fontWeight: FontWeight.w700,
                            color: VideoPlatformTheme.textPrimary,
                          ),
                        ),
                      ),
                    ),
                    if (_ctrl.queue.length > 1)
                      IconButton(
                        style: IconButton.styleFrom(
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                        tooltip: '随机打乱队列',
                        visualDensity: VisualDensity.compact,
                        padding: EdgeInsets.zero,
                        constraints: const BoxConstraints(
                          minWidth: 32,
                          minHeight: 32,
                        ),
                        onPressed: _ctrl.shuffleCurrentQueue,
                        icon: Icon(
                          Icons.shuffle_rounded,
                          color: VideoPlatformTheme.textSecondary,
                          size: 18,
                        ),
                      ),
                  ],
                ),
              ],
            )
          else
            Row(
              children: [
                // Left Zone: Play Mode, Playback Speed & Shuffle Pills
                Expanded(
                  flex: 4,
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        OutlinedButton.icon(
                          style: OutlinedButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 6,
                            ),
                          ),
                          onPressed: _ctrl.cyclePlayMode,
                          icon: Icon(
                            CloudMusicBottomDockBar.playModeIcon(
                              _ctrl.playMode,
                            ),
                            size: 16,
                            color: VideoPlatformTheme.accent,
                          ),
                          label: Text(
                            CloudMusicBottomDockBar.playModeLabel(
                              _ctrl.playMode,
                            ),
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w700,
                              color: VideoPlatformTheme.accent,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        OutlinedButton(
                          style: OutlinedButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 6,
                            ),
                          ),
                          onPressed: _ctrl.cycleSpeed,
                          child: Text(
                            '倍速 ${_ctrl.speed}x',
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: VideoPlatformTheme.textPrimary,
                            ),
                          ),
                        ),
                        if (_ctrl.queue.length > 1) ...[
                          const SizedBox(width: 8),
                          OutlinedButton.icon(
                            style: OutlinedButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 6,
                              ),
                            ),
                            onPressed: _ctrl.shuffleCurrentQueue,
                            icon: const Icon(Icons.shuffle_rounded, size: 15),
                            label: const Text(
                              '随机打乱',
                              style: TextStyle(fontSize: 12),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),

                // Center Zone: Core Hi-Fi Transport Controls
                Container(
                  padding: EdgeInsets.symmetric(
                    horizontal: compactHeight ? 10 : 14,
                    vertical: compactHeight ? 2 : 4,
                  ),
                  decoration: BoxDecoration(
                    color: VideoPlatformTheme.bgCard.withValues(alpha: 0.7),
                    borderRadius: BorderRadius.circular(28),
                    border: Border.all(color: VideoPlatformTheme.borderSubtle),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      IconButton(
                        tooltip: '快退 5 秒',
                        visualDensity: VisualDensity.compact,
                        constraints:
                            compactHeight
                                ? const BoxConstraints(
                                  minWidth: 32,
                                  minHeight: 32,
                                )
                                : null,
                        padding:
                            compactHeight ? const EdgeInsets.all(4) : null,
                        onPressed:
                            () =>
                                _ctrl.seekRelative(const Duration(seconds: -5)),
                        icon: Icon(
                          Icons.replay_5_rounded,
                          color: VideoPlatformTheme.textSecondary,
                          size: compactHeight ? 19 : 21,
                        ),
                      ),
                      IconButton(
                        tooltip: '上一首',
                        visualDensity: VisualDensity.compact,
                        constraints:
                            compactHeight
                                ? const BoxConstraints(
                                  minWidth: 34,
                                  minHeight: 34,
                                )
                                : null,
                        padding:
                            compactHeight ? const EdgeInsets.all(4) : null,
                        onPressed: () => _ctrl.stepTrack(-1),
                        icon: Icon(
                          Icons.skip_previous_rounded,
                          color: VideoPlatformTheme.textPrimary,
                          size: compactHeight ? 24 : 28,
                        ),
                      ),
                      const SizedBox(width: 6),
                      StatefulBuilder(
                        builder: (playBtnCtx, setPlayBtnState) {
                          return TvInkWell(
                            focusNode: _playPauseBtnFocusNode,
                            onFocusChange: (_) {
                              if (playBtnCtx.mounted) setPlayBtnState(() {});
                            },
                            onTap: _ctrl.togglePlayPause,
                            customBorder: const CircleBorder(),
                            child: Builder(
                              builder: (ctx) {
                                final isFocused = Focus.of(ctx).hasPrimaryFocus;
                                final playSize = compactHeight ? 38.0 : 48.0;
                                return Container(
                                  width: playSize,
                                  height: playSize,
                                  decoration: BoxDecoration(
                                    shape: BoxShape.circle,
                                    gradient: LinearGradient(
                                      colors: [
                                        VideoPlatformTheme.accent,
                                        VideoPlatformTheme.accentHover,
                                      ],
                                    ),
                                    border:
                                        isFocused
                                            ? Border.all(
                                              color: const Color(0xFFFFE066),
                                              width: 2.8,
                                            )
                                            : null,
                                    boxShadow: [
                                      BoxShadow(
                                        color: VideoPlatformTheme.accent
                                            .withValues(
                                              alpha: isFocused ? 0.75 : 0.4,
                                            ),
                                        blurRadius: isFocused ? 18 : 12,
                                      ),
                                    ],
                                  ),
                                  child:
                                      _ctrl.isLoadingTrack
                                          ? Padding(
                                            padding: EdgeInsets.all(
                                              compactHeight ? 9 : 13,
                                            ),
                                            child:
                                                const CircularProgressIndicator(
                                                  strokeWidth: 2.2,
                                                  color: Colors.white,
                                                ),
                                          )
                                          : Icon(
                                            _ctrl.isPlaying
                                                ? Icons.pause_rounded
                                                : Icons.play_arrow_rounded,
                                            color: Colors.white,
                                            size: compactHeight ? 23 : 28,
                                          ),
                                );
                              },
                            ),
                          );
                        },
                      ),
                      const SizedBox(width: 6),
                      IconButton(
                        tooltip: '下一首',
                        visualDensity: VisualDensity.compact,
                        constraints:
                            compactHeight
                                ? const BoxConstraints(
                                  minWidth: 34,
                                  minHeight: 34,
                                )
                                : null,
                        padding:
                            compactHeight ? const EdgeInsets.all(4) : null,
                        onPressed: () => _ctrl.stepTrack(1),
                        icon: Icon(
                          Icons.skip_next_rounded,
                          color: VideoPlatformTheme.textPrimary,
                          size: compactHeight ? 24 : 28,
                        ),
                      ),
                      IconButton(
                        tooltip: '快进 5 秒',
                        visualDensity: VisualDensity.compact,
                        constraints:
                            compactHeight
                                ? const BoxConstraints(
                                  minWidth: 32,
                                  minHeight: 32,
                                )
                                : null,
                        padding:
                            compactHeight ? const EdgeInsets.all(4) : null,
                        onPressed:
                            () =>
                                _ctrl.seekRelative(const Duration(seconds: 5)),
                        icon: Icon(
                          Icons.forward_5_rounded,
                          color: VideoPlatformTheme.textSecondary,
                          size: compactHeight ? 19 : 21,
                        ),
                      ),
                    ],
                  ),
                ),

                // Right Zone: Interactive Volume Control, Queue Switcher & Stop Button
                Expanded(
                  flex: 4,
                  child: Align(
                    alignment: Alignment.centerRight,
                    child: SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        mainAxisAlignment: MainAxisAlignment.end,
                        children: [
                          if (_ctrl.player != null)
                            PlayerVolumeControl(
                              player: _ctrl.player!,
                              compact: true,
                              sliderWidth: compactHeight ? 62 : 82,
                              showPercentage: !compactHeight,
                              syncGlobalVideoVolume: false,
                              onVolumeChanged: (v) => _ctrl.setVolume(v),
                            ),
                          const SizedBox(width: 8),
                          OutlinedButton.icon(
                            style: OutlinedButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 6,
                              ),
                            ),
                            onPressed: () {
                              setState(() {
                                _rightTabIndex = _rightTabIndex == 1 ? 0 : 1;
                              });
                            },
                            icon: Icon(
                              _rightTabIndex == 1
                                  ? Icons.lyrics_rounded
                                  : Icons.queue_music_rounded,
                              size: 15,
                            ),
                            label: Text(
                              _rightTabIndex == 1
                                  ? '同步歌词'
                                  : '队列 (${_ctrl.currentIndex + 1}/${_ctrl.queue.length})',
                              style: const TextStyle(fontSize: 12),
                            ),
                          ),
                          if (_ctrl.currentTrack != null) ...[
                            const SizedBox(width: 8),
                            OutlinedButton.icon(
                              onPressed: _exitMusicPlayer,
                              style: OutlinedButton.styleFrom(
                                visualDensity: VisualDensity.compact,
                                foregroundColor: VideoPlatformTheme.danger,
                                side: BorderSide(
                                  color: VideoPlatformTheme.danger.withValues(
                                    alpha: 0.55,
                                  ),
                                ),
                                backgroundColor: VideoPlatformTheme.danger
                                    .withValues(alpha: 0.10),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                  vertical: 6,
                                ),
                              ).withTvFocusBorder(),
                              icon: const Icon(
                                Icons.power_settings_new_rounded,
                                size: 15,
                              ),
                              label: const Text(
                                '停止退出',
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                ),
              ],
            ),
        ],
      ),
    );
  }
}

class _VinylTonearmPainter extends CustomPainter {
  final Color accentColor;

  const _VinylTonearmPainter({required this.accentColor});

  @override
  void paint(Canvas canvas, Size size) {
    final basePaint =
        Paint()
          ..color = const Color(0xFF3F3F46)
          ..style = PaintingStyle.fill;
    final armPaint =
        Paint()
          ..color = const Color(0xFFD4D4D8)
          ..strokeWidth = 4.0
          ..strokeCap = StrokeCap.round
          ..style = PaintingStyle.stroke;

    final pivot = Offset(size.width - 16, 16);
    canvas.drawCircle(pivot, 12, basePaint);
    canvas.drawCircle(pivot, 6, Paint()..color = accentColor);

    final path =
        Path()
          ..moveTo(pivot.dx, pivot.dy)
          ..lineTo(pivot.dx - 16, size.height * 0.68)
          ..lineTo(pivot.dx - 38, size.height * 0.90);
    canvas.drawPath(path, armPaint);

    final headPaint =
        Paint()
          ..color = accentColor
          ..strokeWidth = 7.0
          ..strokeCap = StrokeCap.round;
    canvas.drawLine(
      Offset(pivot.dx - 32, size.height * 0.85),
      Offset(pivot.dx - 42, size.height * 0.93),
      headPaint,
    );
  }

  @override
  bool shouldRepaint(covariant _VinylTonearmPainter oldDelegate) =>
      oldDelegate.accentColor != accentColor;
}

class _AnimatedAudioSpectrumBars extends StatelessWidget {
  final bool isPlaying;
  final int positionMs;

  const _AnimatedAudioSpectrumBars({
    required this.isPlaying,
    required this.positionMs,
  });

  @override
  Widget build(BuildContext context) {
    const barCount = 26;
    final tick = positionMs ~/ 180;
    return SizedBox(
      height: 32,
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        crossAxisAlignment: CrossAxisAlignment.end,
        children: List.generate(barCount, (i) {
          double h = 5.0;
          if (isPlaying) {
            final wave1 = math.sin((tick * 0.65) + (i * 0.55)).abs();
            final wave2 = math.cos((tick * 0.42) - (i * 0.35)).abs();
            h = 5.0 + 25.0 * (0.55 * wave1 + 0.45 * wave2);
          }
          return AnimatedContainer(
            duration: const Duration(milliseconds: 160),
            margin: const EdgeInsets.symmetric(horizontal: 2),
            width: 3.5,
            height: h.clamp(4.0, 30.0),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(2),
              gradient: LinearGradient(
                begin: Alignment.bottomCenter,
                end: Alignment.topCenter,
                colors: [
                  VideoPlatformTheme.accent,
                  VideoPlatformTheme.accentHover,
                ],
              ),
            ),
          );
        }),
      ),
    );
  }
}

// =============================================================================
// 5b. Instant Cloud Music Quick Search Dialog (流光音乐快速搜索 · 115 / AList 秒搜即播)
// =============================================================================

class _QuickSearchRowVm {
  final FileEntry track;
  final String identityKey;
  final String title;
  final String qualityTag;
  final String subtitleText;
  final bool isLive;

  const _QuickSearchRowVm({
    required this.track,
    required this.identityKey,
    required this.title,
    required this.qualityTag,
    required this.subtitleText,
    required this.isLive,
  });

  static String keyFor(FileEntry t) =>
      '${t.mountId}::${t.path}::${t.archiveInnerPath}';
}

class CloudMusicQuickSearchDialog extends StatefulWidget {
  final CloudMusicController controller;
  final String initialQuery;
  final List<SavedMusicFolderItem>? initialSources;

  const CloudMusicQuickSearchDialog({
    super.key,
    required this.controller,
    this.initialQuery = '',
    this.initialSources,
  });

  @override
  State<CloudMusicQuickSearchDialog> createState() =>
      _CloudMusicQuickSearchDialogState();
}

class _CloudMusicQuickSearchDialogState
    extends State<CloudMusicQuickSearchDialog> {
  late final TextEditingController _queryCtrl;
  final FocusNode _inputFocusNode = FocusNode();
  late final ValueNotifier<({String key, bool isPlaying})>
  _playIdentityNotifier;
  Timer? _debounceTimer;

  // Scope mode: 'all' | 'online_all' | 'saved' | 'custom' | 'mount:<mountId>'
  String _scopeMode = 'all';
  bool _includeOnlineInAll = false;
  List<SavedMusicFolderItem> _customSources = [];
  bool _matchAllKeywords = false;
  bool _deepScanArchives = false;

  int _searchSeq = 0;
  bool _isSearching = false;
  String _progressText = '';
  String? _errorText;
  int _elapsedMs = 0;
  bool _hasSearchedOnce = false;
  List<FileEntry> _results = const [];
  List<_QuickSearchRowVm> _rowVms = const [];
  int _displayLimit = 200;
  String _lastSubmittedInput = '';

  CloudMusicController get _ctrl => widget.controller;

  @override
  void initState() {
    super.initState();
    _queryCtrl = TextEditingController(text: widget.initialQuery);
    final cur = _ctrl.currentTrack;
    _playIdentityNotifier = ValueNotifier((
      key: cur != null ? _QuickSearchRowVm.keyFor(cur) : '',
      isPlaying: _ctrl.isPlaying,
    ));
    _ctrl.addListener(_onControllerPlayStateCheck);
    if (widget.initialSources != null && widget.initialSources!.isNotEmpty) {
      _scopeMode = 'custom';
      _customSources = List<SavedMusicFolderItem>.of(widget.initialSources!);
    }
    _initMountsAndInitialQuery();
  }

  void _onControllerPlayStateCheck() {
    final cur = _ctrl.currentTrack;
    final next = (
      key: cur != null ? _QuickSearchRowVm.keyFor(cur) : '',
      isPlaying: _ctrl.isPlaying,
    );
    if (_playIdentityNotifier.value != next) {
      _playIdentityNotifier.value = next;
    }
  }

  Future<void> _initMountsAndInitialQuery() async {
    await _ctrl.refreshAvailableMounts(force: false);
    if (!mounted) return;
    setState(() {});
    if (_queryCtrl.text.trim().isNotEmpty) {
      await _executeSearch();
    }
  }

  @override
  void dispose() {
    _searchSeq++; // Immediately cancels any in-flight search loops
    _debounceTimer?.cancel();
    _ctrl.removeListener(_onControllerPlayStateCheck);
    _playIdentityNotifier.dispose();
    _queryCtrl.dispose();
    _inputFocusNode.dispose();
    super.dispose();
  }

  List<_QuickSearchRowVm> _buildRowVms(List<FileEntry> tracks) {
    return List<_QuickSearchRowVm>.generate(tracks.length, (i) {
      final track = tracks[i];
      final meta = CloudMusicController.parseTrackMetadata(
        track,
        fallbackArtist: _ctrl.mountNameFor(track),
      );
      final loc = _ctrl.displayLocationForTrack(track);
      final isLive = OpenMusicSourcesService.isLiveStreamTrack(track);
      final sizePart = track.size > 0 ? ' · ${track.formattedSize}' : '';
      return _QuickSearchRowVm(
        track: track,
        identityKey: _QuickSearchRowVm.keyFor(track),
        title: meta.title,
        qualityTag: isLive ? 'LIVE 电台' : meta.qualityTag,
        subtitleText: '${meta.artist} · $loc$sizePart',
        isLive: isLive,
      );
    }, growable: false);
  }

  void _applyResultsList(List<FileEntry> tracks, {bool resetLimit = false}) {
    _results = tracks;
    _rowVms = _buildRowVms(tracks);
    if (resetLimit) {
      _displayLimit = 200;
    }
  }

  List<SavedMusicFolderItem>? _resolveActiveSources() {
    if (_scopeMode == 'all') {
      return null; // Uses buildDefaultQuickSearchSources()
    }
    if (_scopeMode == 'saved') {
      return _ctrl.savedMusicFolders;
    }
    if (_scopeMode == 'custom') {
      return _customSources;
    }
    if (_scopeMode.startsWith('mount:')) {
      final mountId = _scopeMode.substring('mount:'.length);
      final m = _ctrl.availableMounts.where((x) => x.id == mountId).firstOrNull;
      if (m != null) {
        return [
          SavedMusicFolderItem(
            mountId: m.id,
            mountName: m.name,
            sourceKind: m.kind,
            path: m.kind == StorageSourceKind.cloud115 ? '0' : m.rootPath,
            title: m.name,
          ),
        ];
      }
    }
    return null;
  }

  void _cancelActiveSearch() {
    _debounceTimer?.cancel();
    _searchSeq++;
    if (_isSearching && mounted) {
      setState(() {
        _isSearching = false;
        _progressText = '';
        _hasSearchedOnce = true;
      });
    }
  }

  void _onQueryChanged(String value) {
    _debounceTimer?.cancel();
    // Skip intermediate Chinese/Japanese IME Pinyin composition events to prevent lag & half-typed queries
    final composing = _queryCtrl.value.composing;
    if (composing.isValid && !composing.isCollapsed) {
      return;
    }

    final trimmed = value.trim();
    if (trimmed == _lastSubmittedInput && _hasSearchedOnce) {
      return;
    }

    if (trimmed.isEmpty) {
      _searchSeq++;
      _lastSubmittedInput = '';
      if (_isSearching ||
          _errorText != null ||
          _results.isNotEmpty ||
          _hasSearchedOnce) {
        setState(() {
          _isSearching = false;
          _errorText = null;
          _applyResultsList(const [], resetLimit: true);
          _hasSearchedOnce = false;
        });
      }
      return;
    }

    // 0ms instant preview from in-memory playlists & cached folders while waiting for debounce
    if (_scopeMode != 'online_all' &&
        _ctrl.customDirectoryLister == null &&
        _ctrl.customMountSearcher == null) {
      final instantHits = _ctrl.searchInMemoryKnownTracks(
        query: trimmed,
        sources: _resolveActiveSources(),
        matchAllKeywords: _matchAllKeywords,
        includeOnline: _scopeMode == 'all' && _includeOnlineInAll,
      );
      if (instantHits.isNotEmpty) {
        setState(() {
          _errorText = null;
          _applyResultsList(instantHits, resetLimit: true);
        });
      }
    }

    _debounceTimer = Timer(const Duration(milliseconds: 420), () {
      if (!mounted) return;
      final comp = _queryCtrl.value.composing;
      if (comp.isValid && !comp.isCollapsed) return;
      if (_queryCtrl.text.trim().isNotEmpty) {
        _executeSearch();
      }
    });
  }

  Future<void> _executeSearch({bool forceRefresh = false}) async {
    _debounceTimer?.cancel();
    final query = _queryCtrl.text.trim();
    if (query.isEmpty) {
      setState(() {
        _errorText = '请输入歌名、歌手人名或专辑关键词';
      });
      return;
    }

    _lastSubmittedInput = query;
    final seq = ++_searchSeq;
    final sw = Stopwatch()..start();

    // Seed 0ms in-memory results immediately so the UI never flashes blank if songs are already known!
    List<FileEntry> initialRamHits = const [];
    if (!forceRefresh &&
        _scopeMode != 'online_all' &&
        _ctrl.customDirectoryLister == null &&
        _ctrl.customMountSearcher == null) {
      initialRamHits = _ctrl.searchInMemoryKnownTracks(
        query: query,
        sources: _resolveActiveSources(),
        matchAllKeywords: _matchAllKeywords,
        includeOnline: _scopeMode == 'all' && _includeOnlineInAll,
      );
    }

    setState(() {
      _isSearching = true;
      _errorText = null;
      _progressText = '⚡ 正在快速检索「$query」...';
      _applyResultsList(initialRamHits, resetLimit: true);
    });

    try {
      final List<FileEntry> matched;
      if (_scopeMode == 'online_all') {
        matched = await OpenMusicSourcesService.instance.searchAllOnlineSources(
          query: query,
          perSourceLimit: 35,
        );
      } else {
        final sources = _resolveActiveSources();
        List<FileEntry> latestLocalPartial = initialRamHits;
        List<FileEntry> latestOnlinePartial = const [];

        void pushMergedPartial() {
          if (!mounted || seq != _searchSeq) return;
          final merged = <FileEntry>[
            ...latestLocalPartial,
            ...latestOnlinePartial,
          ];
          if (merged.length != _results.length) {
            setState(() {
              _elapsedMs = sw.elapsedMilliseconds;
              _applyResultsList(merged);
            });
          }
        }

        final futures = <Future<List<FileEntry>>>[
          _ctrl.fastSearchMusicTracks(
            query: query,
            sources: sources,
            matchAllKeywords: _matchAllKeywords,
            includeSubfolders: true,
            deepScanArchives: _deepScanArchives,
            forceRefresh: forceRefresh,
            isCancelled: () => !mounted || seq != _searchSeq,
            onPartialResults: (partial) {
              latestLocalPartial = partial;
              pushMergedPartial();
            },
            onProgress: (status, count) {
              if (mounted && seq == _searchSeq && _progressText != status) {
                setState(() => _progressText = status);
              }
            },
          ),
          if (_scopeMode == 'all' && _includeOnlineInAll)
            OpenMusicSourcesService.instance
                .searchAllOnlineSources(query: query, perSourceLimit: 22)
                .then((onlineList) {
                  latestOnlinePartial = onlineList;
                  pushMergedPartial();
                  return onlineList;
                }),
        ];
        final lists = await Future.wait(futures);
        matched = [for (final l in lists) ...l];
      }
      sw.stop();
      if (!mounted || seq != _searchSeq) return;
      setState(() {
        _applyResultsList(matched);
        _elapsedMs = sw.elapsedMilliseconds;
        _isSearching = false;
        _progressText = '';
        _hasSearchedOnce = true;
      });
    } catch (e) {
      sw.stop();
      if (!mounted || seq != _searchSeq) return;
      setState(() {
        _isSearching = false;
        _progressText = '';
        _hasSearchedOnce = true;
        _errorText = '$e';
      });
    }
  }

  Future<void> _pickCustomDirectories() async {
    await _ctrl.refreshAvailableMounts();
    if (!mounted) return;
    final picked = await showDialog<List<SavedMusicFolderItem>>(
      context: context,
      builder:
          (_) => _SmartPlaylistDirectoryPickerDialog(
            controller: _ctrl,
            initialSelected: _customSources,
          ),
    );
    if (picked != null && picked.isNotEmpty && mounted) {
      setState(() {
        _customSources = picked;
        _scopeMode = 'custom';
      });
      if (_queryCtrl.text.trim().isNotEmpty) {
        await _executeSearch();
      }
    }
  }

  Future<void> _saveResultsAsPlaylist() async {
    if (_results.isEmpty) return;
    final defaultName =
        _queryCtrl.text.trim().isNotEmpty ? _queryCtrl.text.trim() : '搜索精选歌单';
    final sources =
        _resolveActiveSources() ?? _ctrl.buildDefaultQuickSearchSources();
    final created = await _ctrl.createPlaylistWithTracks(
      name: defaultName,
      tracks: _results,
      sources: sources,
      switchToPlaylist: true,
      autoPlay: true,
    );
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          '已保存并播放列表「${created.name}」（共 ${created.tracks.length} 首）',
        ),
      ),
    );
    Navigator.of(context).pop(true);
  }

  @override
  Widget build(BuildContext context) {
    final screenSize = MediaQuery.sizeOf(context);
    final viewInsets = MediaQuery.viewInsetsOf(context);
    final isMobile = screenSize.width < 760;
    final isShortDialog = screenSize.height < 620;
    final compactChrome = isMobile || isShortDialog;
    final availableHeight = (screenSize.height -
            viewInsets.bottom -
            (isShortDialog ? 62 : (isMobile ? 76 : 112)))
        .clamp(160.0, isMobile ? 640.0 : 680.0);
    final has115Cookie = Local115DirectService.instance.hasLocalCookie;
    final elapsedSecStr = (_elapsedMs / 1000.0).toStringAsFixed(2);
    final visibleCount = math.min(_rowVms.length, _displayLimit);
    final hasMoreRows = _rowVms.length > visibleCount;

    return AlertDialog(
      backgroundColor: VideoPlatformTheme.bgElevated,
      insetPadding: EdgeInsets.symmetric(
        horizontal: compactChrome ? 8 : 24,
        vertical: isShortDialog ? 6 : (isMobile ? 10 : 20),
      ),
      titlePadding: EdgeInsets.fromLTRB(
        compactChrome ? 14 : 20,
        isShortDialog ? 6 : (isMobile ? 10 : 14),
        compactChrome ? 8 : 12,
        isShortDialog ? 2 : 4,
      ),
      contentPadding: EdgeInsets.fromLTRB(
        compactChrome ? 12 : 20,
        isShortDialog ? 4 : 6,
        compactChrome ? 12 : 20,
        isShortDialog ? 6 : (isMobile ? 8 : 12),
      ),
      actionsPadding: EdgeInsets.fromLTRB(
        compactChrome ? 12 : 20,
        0,
        compactChrome ? 12 : 20,
        isShortDialog ? 6 : (isMobile ? 10 : 14),
      ),
      title: Row(
        children: [
          Icon(
            Icons.bolt_rounded,
            color: VideoPlatformTheme.accent,
            size: isMobile ? 20 : 22,
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              isMobile ? '音乐快速搜索' : '流光音乐快速搜索 (支持 115 原生引擎 · AList · 本地秒搜)',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: isMobile ? 15 : 16,
                fontWeight: FontWeight.w800,
                color: VideoPlatformTheme.textPrimary,
              ),
            ),
          ),
          ValueListenableBuilder<TextEditingValue>(
            valueListenable: _queryCtrl,
            builder: (context, val, _) {
              if (val.text.trim().isEmpty) return const SizedBox.shrink();
              return IconButton(
                visualDensity: VisualDensity.compact,
                tooltip: '强制刷新重搜',
                onPressed: () => _executeSearch(forceRefresh: true),
                icon: const Icon(Icons.refresh_rounded, size: 18),
              );
            },
          ),
          IconButton(
            visualDensity: VisualDensity.compact,
            tooltip: '关闭',
            onPressed: () => Navigator.of(context).pop(false),
            icon: const Icon(Icons.close_rounded, size: 20),
          ),
        ],
      ),
      content: SizedBox(
        width: isMobile ? screenSize.width : 840,
        height: availableHeight,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // 1. Instant Search Input Row (Zero full-dialog rebuilds on keystroke!)
            Row(
              children: [
                Expanded(
                  child: SizedBox(
                    height: isMobile ? 38 : 42,
                    child: ValueListenableBuilder<TextEditingValue>(
                      valueListenable: _queryCtrl,
                      builder: (context, val, _) {
                        return TextField(
                          controller: _queryCtrl,
                          focusNode: _inputFocusNode,
                          autofocus: true,
                          textInputAction: TextInputAction.search,
                          onChanged: _onQueryChanged,
                          onSubmitted: (_) => _executeSearch(),
                          style: TextStyle(fontSize: isMobile ? 13 : 14),
                          decoration: InputDecoration(
                            hintText:
                                isMobile
                                    ? '输入歌名、歌手名秒搜...'
                                    : '输入歌名、歌手或专辑名实时快搜 (支持空格/逗号多词搜索)...',
                            prefixIcon: const Icon(
                              Icons.search_rounded,
                              size: 19,
                            ),
                            suffixIcon:
                                val.text.isNotEmpty
                                    ? IconButton(
                                      tooltip: '清空关键词',
                                      icon: const Icon(
                                        Icons.clear_rounded,
                                        size: 16,
                                      ),
                                      onPressed: () {
                                        _queryCtrl.clear();
                                        _onQueryChanged('');
                                        _inputFocusNode.requestFocus();
                                      },
                                    )
                                    : null,
                            filled: true,
                            fillColor: VideoPlatformTheme.bgCard,
                            contentPadding: const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 8,
                            ),
                            border: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(10),
                              borderSide: BorderSide(
                                color: VideoPlatformTheme.borderSubtle,
                              ),
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                if (_isSearching)
                  Padding(
                    padding: const EdgeInsets.only(right: 6),
                    child: SizedBox(
                      height: isMobile ? 38 : 42,
                      child: OutlinedButton(
                        style: OutlinedButton.styleFrom(
                          padding: EdgeInsets.symmetric(
                            horizontal: isMobile ? 10 : 12,
                          ),
                        ),
                        onPressed: _cancelActiveSearch,
                        child: const Text('停止', style: TextStyle(fontSize: 12)),
                      ),
                    ),
                  ),
                SizedBox(
                  height: isMobile ? 38 : 42,
                  child: FilledButton.icon(
                    style: FilledButton.styleFrom(
                      padding: EdgeInsets.symmetric(
                        horizontal: isMobile ? 12 : 16,
                      ),
                    ),
                    onPressed: () => _executeSearch(),
                    icon: const Icon(Icons.search_rounded, size: 17),
                    label: Text(
                      isMobile ? '搜索' : '快速搜索',
                      style: TextStyle(
                        fontSize: isMobile ? 12.5 : 13,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),

            // 2. Scope & Match Mode Chips Strip
            SizedBox(
              height: 30,
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: [
                    ChoiceChip(
                      showCheckmark: false,
                      visualDensity: VisualDensity.compact,
                      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      label: Text(
                        has115Cookie ? '⚡ 全盘快搜 (含115)' : '⚡ 全部音源快搜',
                        style: const TextStyle(fontSize: 11.5),
                      ),
                      selected: _scopeMode == 'all',
                      onSelected: (_) {
                        setState(() => _scopeMode = 'all');
                        if (_queryCtrl.text.trim().isNotEmpty) {
                          _executeSearch();
                        }
                      },
                    ),
                    const SizedBox(width: 6),
                    ChoiceChip(
                      showCheckmark: false,
                      visualDensity: VisualDensity.compact,
                      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      label: const Text(
                        '🌐 开源在线音源',
                        style: TextStyle(fontSize: 11.5),
                      ),
                      selected: _scopeMode == 'online_all',
                      onSelected: (_) {
                        setState(() => _scopeMode = 'online_all');
                        if (_queryCtrl.text.trim().isNotEmpty) {
                          _executeSearch();
                        }
                      },
                    ),
                    if (_scopeMode == 'all') ...[
                      const SizedBox(width: 6),
                      FilterChip(
                        showCheckmark: false,
                        visualDensity: VisualDensity.compact,
                        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        label: const Text(
                          '+含在线开源源',
                          style: TextStyle(fontSize: 11),
                        ),
                        selected: _includeOnlineInAll,
                        onSelected: (v) {
                          setState(() => _includeOnlineInAll = v);
                          if (_queryCtrl.text.trim().isNotEmpty) {
                            _executeSearch();
                          }
                        },
                      ),
                    ],
                    if (_ctrl.savedMusicFolders.isNotEmpty) ...[
                      const SizedBox(width: 6),
                      ChoiceChip(
                        showCheckmark: false,
                        visualDensity: VisualDensity.compact,
                        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        label: Text(
                          '★ 常用目录 (${_ctrl.savedMusicFolders.length})',
                          style: const TextStyle(fontSize: 11.5),
                        ),
                        selected: _scopeMode == 'saved',
                        onSelected: (_) {
                          setState(() => _scopeMode = 'saved');
                          if (_queryCtrl.text.trim().isNotEmpty) {
                            _executeSearch();
                          }
                        },
                      ),
                    ],
                    for (final m in _ctrl.availableMounts) ...[
                      const SizedBox(width: 6),
                      ChoiceChip(
                        showCheckmark: false,
                        visualDensity: VisualDensity.compact,
                        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        label: Text(
                          m.name,
                          style: const TextStyle(fontSize: 11.5),
                        ),
                        selected: _scopeMode == 'mount:${m.id}',
                        onSelected: (_) {
                          setState(() => _scopeMode = 'mount:${m.id}');
                          if (_queryCtrl.text.trim().isNotEmpty) {
                            _executeSearch();
                          }
                        },
                      ),
                    ],
                    const SizedBox(width: 6),
                    ActionChip(
                      visualDensity: VisualDensity.compact,
                      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      avatar: Icon(
                        Icons.folder_open_rounded,
                        size: 14,
                        color:
                            _scopeMode == 'custom'
                                ? VideoPlatformTheme.accent
                                : VideoPlatformTheme.textSecondary,
                      ),
                      backgroundColor:
                          _scopeMode == 'custom'
                              ? VideoPlatformTheme.accent.withValues(
                                alpha: 0.20,
                              )
                              : null,
                      side: BorderSide(
                        color:
                            _scopeMode == 'custom'
                                ? VideoPlatformTheme.accent
                                : VideoPlatformTheme.borderSubtle,
                      ),
                      label: Text(
                        _scopeMode == 'custom' && _customSources.isNotEmpty
                            ? '指定目录 (${_customSources.length})'
                            : '指定目录...',
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight:
                              _scopeMode == 'custom'
                                  ? FontWeight.w700
                                  : FontWeight.w500,
                          color:
                              _scopeMode == 'custom'
                                  ? VideoPlatformTheme.accent
                                  : null,
                        ),
                      ),
                      onPressed: _pickCustomDirectories,
                    ),
                    const SizedBox(width: 8),
                    FilterChip(
                      showCheckmark: false,
                      visualDensity: VisualDensity.compact,
                      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      label: Text(
                        _matchAllKeywords ? '多词: 同时包含' : '多词: 任一匹配',
                        style: const TextStyle(fontSize: 11),
                      ),
                      selected: _matchAllKeywords,
                      onSelected: (v) {
                        setState(() => _matchAllKeywords = v);
                        if (_queryCtrl.text.trim().isNotEmpty) {
                          _executeSearch();
                        }
                      },
                    ),
                    const SizedBox(width: 6),
                    FilterChip(
                      showCheckmark: false,
                      visualDensity: VisualDensity.compact,
                      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      label: const Text(
                        '深度扫压缩包',
                        style: TextStyle(fontSize: 11),
                      ),
                      selected: _deepScanArchives,
                      onSelected: (v) {
                        setState(() => _deepScanArchives = v);
                        if (_queryCtrl.text.trim().isNotEmpty) {
                          _executeSearch();
                        }
                      },
                    ),
                  ],
                ),
              ),
            ),
            if (_isSearching) ...[
              const SizedBox(height: 6),
              ClipRRect(
                borderRadius: BorderRadius.circular(2),
                child: LinearProgressIndicator(
                  minHeight: 2.5,
                  color: VideoPlatformTheme.accent,
                  backgroundColor: VideoPlatformTheme.accent.withValues(
                    alpha: 0.14,
                  ),
                ),
              ),
            ],
            const SizedBox(height: 6),

            // 3. Body: Progressive Results List (never blocked if partial/RAM hits exist!) / Loading / Error / Empty
            Expanded(
              child:
                  _rowVms.isNotEmpty
                      ? Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          // Summary & Quick Actions Bar
                          Wrap(
                            spacing: 8,
                            runSpacing: 6,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              Text(
                                _isSearching
                                    ? '⚡ 已秒出 ${_results.length} 首歌曲 · 正在补充检索...'
                                    : '⚡ 找到 ${_results.length} 首歌曲 · 耗时 ${elapsedSecStr}s',
                                style: TextStyle(
                                  fontSize: isMobile ? 12 : 12.5,
                                  fontWeight: FontWeight.w700,
                                  color: VideoPlatformTheme.accent,
                                ),
                              ),
                              FilledButton.tonalIcon(
                                style: FilledButton.styleFrom(
                                  visualDensity: VisualDensity.compact,
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 10,
                                    vertical: 4,
                                  ),
                                ),
                                onPressed: () async {
                                  unawaited(
                                    _ctrl.playSearchResults(
                                      tracks: _results,
                                      startIndex: 0,
                                      shuffle: false,
                                    ),
                                  );
                                  Navigator.of(context).pop(true);
                                },
                                icon: const Icon(
                                  Icons.play_arrow_rounded,
                                  size: 16,
                                ),
                                label: const Text(
                                  '播放全部',
                                  style: TextStyle(fontSize: 11.5),
                                ),
                              ),
                              OutlinedButton.icon(
                                style: OutlinedButton.styleFrom(
                                  visualDensity: VisualDensity.compact,
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 10,
                                    vertical: 4,
                                  ),
                                ),
                                onPressed: () async {
                                  unawaited(
                                    _ctrl.playSearchResults(
                                      tracks: _results,
                                      startIndex: 0,
                                      shuffle: true,
                                    ),
                                  );
                                  Navigator.of(context).pop(true);
                                },
                                icon: const Icon(
                                  Icons.shuffle_rounded,
                                  size: 14,
                                ),
                                label: const Text(
                                  '随机播放',
                                  style: TextStyle(fontSize: 11.5),
                                ),
                              ),
                              OutlinedButton.icon(
                                style: OutlinedButton.styleFrom(
                                  visualDensity: VisualDensity.compact,
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 10,
                                    vertical: 4,
                                  ),
                                ),
                                onPressed: _saveResultsAsPlaylist,
                                icon: const Icon(
                                  Icons.playlist_add_check_rounded,
                                  size: 15,
                                ),
                                label: const Text(
                                  '存为歌单',
                                  style: TextStyle(fontSize: 11.5),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 6),
                          Expanded(
                            child: RepaintBoundary(
                              child: ValueListenableBuilder<
                                ({String key, bool isPlaying})
                              >(
                                valueListenable: _playIdentityNotifier,
                                builder: (context, playState, _) {
                                  return Material(
                                    color: VideoPlatformTheme.bgCard,
                                    shape: RoundedRectangleBorder(
                                      borderRadius: BorderRadius.circular(10),
                                      side: BorderSide(
                                        color: VideoPlatformTheme.borderSubtle,
                                      ),
                                    ),
                                    clipBehavior: Clip.antiAlias,
                                    child: ListView.builder(
                                      itemExtent: 54,
                                      itemCount:
                                          visibleCount + (hasMoreRows ? 1 : 0),
                                      itemBuilder: (context, idx) {
                                        if (idx >= visibleCount) {
                                          final remaining =
                                              _rowVms.length - visibleCount;
                                          return Center(
                                            child: TextButton.icon(
                                              onPressed: () {
                                                setState(() {
                                                  _displayLimit += 250;
                                                });
                                              },
                                              icon: const Icon(
                                                Icons.expand_more_rounded,
                                                size: 18,
                                              ),
                                              label: Text(
                                                '展开其余 $remaining 首匹配歌曲',
                                                style: const TextStyle(
                                                  fontSize: 12,
                                                ),
                                              ),
                                            ),
                                          );
                                        }
                                        final row = _rowVms[idx];
                                        final track = row.track;
                                        final isPlayingThis =
                                            playState.key.isNotEmpty &&
                                            playState.key == row.identityKey;

                                        return _OnlineMusicDpadTrackRow(
                                          title: row.title,
                                          artist: '',
                                          qualityTag: row.qualityTag,
                                          locationLabel: '',
                                          subtitleOverride: row.subtitleText,
                                          enqueueTooltip: '加入当前播放队列',
                                          isLive: row.isLive,
                                          isPlayingThis: isPlayingThis,
                                          isActivelyPlaying:
                                              playState.isPlaying,
                                          isMobile: isMobile,
                                          onPlay: () {
                                            unawaited(
                                              _ctrl.playSearchResults(
                                                tracks: _results,
                                                startIndex: idx,
                                                shuffle: false,
                                              ),
                                            );
                                          },
                                          onPlayNext: () async {
                                            await _ctrl.addToQueue(
                                              track,
                                              playNext: true,
                                            );
                                            if (!context.mounted) return;
                                            ScaffoldMessenger.of(
                                              context,
                                            ).showSnackBar(
                                              SnackBar(
                                                duration: const Duration(
                                                  milliseconds: 1200,
                                                ),
                                                content: Text(
                                                  '已设为下一首播放：${row.title}',
                                                ),
                                              ),
                                            );
                                          },
                                          onEnqueue: () async {
                                            await _ctrl.addToQueue(
                                              track,
                                              playNext: false,
                                            );
                                            if (!context.mounted) return;
                                            ScaffoldMessenger.of(
                                              context,
                                            ).showSnackBar(
                                              SnackBar(
                                                duration: const Duration(
                                                  milliseconds: 1200,
                                                ),
                                                content: Text(
                                                  '已加入播放队列：${row.title}',
                                                ),
                                              ),
                                            );
                                          },
                                        );
                                      },
                                    ),
                                  );
                                },
                              ),
                            ),
                          ),
                        ],
                      )
                      : (_isSearching
                          ? Center(
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                CircularProgressIndicator(
                                  color: VideoPlatformTheme.accent,
                                ),
                                const SizedBox(height: 12),
                                Text(
                                  _progressText,
                                  textAlign: TextAlign.center,
                                  style: TextStyle(
                                    fontSize: 13,
                                    color: VideoPlatformTheme.textSecondary,
                                  ),
                                ),
                              ],
                            ),
                          )
                          : (_errorText != null
                              ? Center(
                                child: Padding(
                                  padding: const EdgeInsets.all(16),
                                  child: Column(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Text(
                                        _errorText!,
                                        textAlign: TextAlign.center,
                                        style: TextStyle(
                                          color: VideoPlatformTheme.danger,
                                        ),
                                      ),
                                      if (!has115Cookie) ...[
                                        const SizedBox(height: 12),
                                        FilledButton.icon(
                                          onPressed: () async {
                                            final ok =
                                                await show115QuickLoginDialog(
                                                  context: context,
                                                  api: _ctrl.boundAppState?.api,
                                                );
                                            if (ok && mounted) {
                                              setState(() {});
                                              if (_queryCtrl.text
                                                  .trim()
                                                  .isNotEmpty) {
                                                await _executeSearch(
                                                  forceRefresh: true,
                                                );
                                              }
                                            }
                                          },
                                          icon: const Icon(
                                            Icons.qr_code_scanner_rounded,
                                            size: 16,
                                          ),
                                          label: const Text('扫码登录 115 网盘开启秒搜'),
                                        ),
                                      ],
                                    ],
                                  ),
                                ),
                              )
                              : Center(
                                child: Padding(
                                  padding: const EdgeInsets.all(16),
                                  child: Column(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(
                                        _hasSearchedOnce
                                            ? Icons.search_off_rounded
                                            : Icons.library_music_rounded,
                                        size: 40,
                                        color: VideoPlatformTheme.textMuted
                                            .withValues(alpha: 0.65),
                                      ),
                                      const SizedBox(height: 10),
                                      Text(
                                        _hasSearchedOnce
                                            ? '未找到包含「${_queryCtrl.text.trim()}」的音乐文件'
                                            : (has115Cookie
                                                ? '直接输入歌名或歌手（如“周杰伦”、“七里香”），\n即可调用 115 网盘原生搜索接口毫秒级直达播放'
                                                : '输入歌名或歌手即可快速检索全部音乐源；\n登录 115 网盘后支持全盘毫秒级云端搜歌'),
                                        textAlign: TextAlign.center,
                                        style: TextStyle(
                                          fontSize: isMobile ? 12.5 : 13.5,
                                          height: 1.5,
                                          color: VideoPlatformTheme.textMuted,
                                        ),
                                      ),
                                      if (!has115Cookie) ...[
                                        const SizedBox(height: 12),
                                        OutlinedButton.icon(
                                          onPressed: () async {
                                            final ok =
                                                await show115QuickLoginDialog(
                                                  context: context,
                                                  api: _ctrl.boundAppState?.api,
                                                );
                                            if (ok && mounted) {
                                              setState(() {});
                                              if (_queryCtrl.text
                                                  .trim()
                                                  .isNotEmpty) {
                                                await _executeSearch(
                                                  forceRefresh: true,
                                                );
                                              }
                                            }
                                          },
                                          icon: const Icon(
                                            Icons.qr_code_scanner_rounded,
                                            size: 16,
                                          ),
                                          label: const Text('登录 115 网盘'),
                                        ),
                                      ],
                                    ],
                                  ),
                                ),
                              ))),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text('关闭'),
        ),
      ],
    );
  }
}

// =============================================================================
// 5c. Open-Source Online Music Sources Browser & Custom Source Manager Dialog
// =============================================================================

class CloudOnlineMusicBrowserDialog extends StatefulWidget {
  final CloudMusicController controller;
  final String? initialSourceId;
  final bool isTvMode;

  const CloudOnlineMusicBrowserDialog({
    super.key,
    required this.controller,
    this.initialSourceId,
    this.isTvMode = false,
  });

  @override
  State<CloudOnlineMusicBrowserDialog> createState() =>
      _CloudOnlineMusicBrowserDialogState();
}

class _CloudOnlineMusicBrowserDialogState
    extends State<CloudOnlineMusicBrowserDialog> {
  static const int _pageSize = 60;

  final TextEditingController _searchCtrl = TextEditingController();
  final ScrollController _trackScrollCtrl = ScrollController();
  late final ValueNotifier<({String key, bool isPlaying})>
  _playIdentityNotifier;
  late OpenMusicSourceConfig _selectedSource;
  String _selectedCategoryId = '';
  bool _isAggregatedSearch = false;

  int _reqSeq = 0;
  int _currentPage = 1;
  bool _isLoading = false;
  bool _isLoadingMore = false;
  bool _hasMore = true;
  String? _errorText;
  List<FileEntry> _tracks = const [];

  CloudMusicController get _ctrl => widget.controller;
  OpenMusicSourcesService get _svc => OpenMusicSourcesService.instance;

  @override
  void initState() {
    super.initState();
    final cur = _ctrl.currentTrack;
    _playIdentityNotifier = ValueNotifier((
      key: cur != null ? _QuickSearchRowVm.keyFor(cur) : '',
      isPlaying: _ctrl.isPlaying,
    ));
    _ctrl.addListener(_onCtrlPlayCheck);
    _trackScrollCtrl.addListener(_onTrackListScrolled);
    _selectedSource =
        (widget.initialSourceId != null
            ? _svc.sourceById(widget.initialSourceId!)
            : null) ??
        OpenMusicSourcesService.builtInSources.first;
    _selectedCategoryId = _selectedSource.categories.firstOrNull?.id ?? '';
    _svc.addListener(_onServiceUpdated);
    _initAndLoadDefaultCategory();
  }

  void _onTrackListScrolled() {
    if (!_trackScrollCtrl.hasClients ||
        _isLoading ||
        _isLoadingMore ||
        !_hasMore) {
      return;
    }
    final pos = _trackScrollCtrl.position;
    if (pos.maxScrollExtent > 0 &&
        pos.pixels > 40 &&
        pos.pixels >= pos.maxScrollExtent - 180) {
      unawaited(_loadMoreTracks());
    }
  }

  void _onCtrlPlayCheck() {
    final cur = _ctrl.currentTrack;
    final next = (
      key: cur != null ? _QuickSearchRowVm.keyFor(cur) : '',
      isPlaying: _ctrl.isPlaying,
    );
    if (_playIdentityNotifier.value != next) {
      _playIdentityNotifier.value = next;
    }
  }

  Future<void> _initAndLoadDefaultCategory() async {
    await _svc.ensureInitialized();
    if (!mounted) return;
    setState(() {});
    await _loadCategory(_selectedCategoryId);
  }

  void _onServiceUpdated() {
    if (!mounted) return;
    if (_svc.sourceById(_selectedSource.id) == null) {
      _selectedSource = OpenMusicSourcesService.builtInSources.first;
      _selectedCategoryId = _selectedSource.categories.firstOrNull?.id ?? '';
    }
    setState(() {});
  }

  @override
  void dispose() {
    _reqSeq++;
    _ctrl.removeListener(_onCtrlPlayCheck);
    _trackScrollCtrl.removeListener(_onTrackListScrolled);
    _trackScrollCtrl.dispose();
    _playIdentityNotifier.dispose();
    _svc.removeListener(_onServiceUpdated);
    _searchCtrl.dispose();
    super.dispose();
  }

  Future<void> _selectSource(OpenMusicSourceConfig src) async {
    final firstCat = src.categories.firstOrNull?.id ?? '';
    setState(() {
      _selectedSource = src;
      _selectedCategoryId = firstCat;
      _isAggregatedSearch = false;
      _searchCtrl.clear();
    });
    await _loadCategory(firstCat);
  }

  Future<void> _loadCategory(
    String categoryId, {
    bool randomize = false,
  }) async {
    final seq = ++_reqSeq;
    setState(() {
      _selectedCategoryId = categoryId;
      _isAggregatedSearch = false;
      _currentPage = 1;
      _isLoading = true;
      _isLoadingMore = false;
      _hasMore = true;
      _errorText = null;
    });
    try {
      final list = await _svc.browseCategory(
        source: _selectedSource,
        categoryId: categoryId,
        limit: _pageSize,
        page: 1,
        randomize: randomize,
      );
      if (!mounted || seq != _reqSeq) return;
      if (_trackScrollCtrl.hasClients) {
        _trackScrollCtrl.jumpTo(0);
      }
      setState(() {
        _tracks = list;
        _isLoading = false;
        _hasMore = list.isNotEmpty;
      });
    } catch (e) {
      if (!mounted || seq != _reqSeq) return;
      setState(() {
        _isLoading = false;
        _errorText = '获取在线曲目失败：$e';
      });
    }
  }

  Future<void> _runSearch({
    required bool aggregateAll,
    bool randomize = false,
  }) async {
    final q = _searchCtrl.text.trim();
    if (q.isEmpty) {
      await _loadCategory(
        _selectedCategoryId.isNotEmpty
            ? _selectedCategoryId
            : (_selectedSource.categories.firstOrNull?.id ?? ''),
        randomize: randomize,
      );
      return;
    }
    final seq = ++_reqSeq;
    final startPage = randomize ? (_currentPage + 1) : 1;
    setState(() {
      _isAggregatedSearch = aggregateAll;
      _currentPage = startPage;
      _isLoading = true;
      _isLoadingMore = false;
      _hasMore = true;
      _errorText = null;
    });
    try {
      final list =
          aggregateAll
              ? await _svc.searchAllOnlineSources(
                query: q,
                perSourceLimit: 28,
                page: startPage,
              )
              : await _svc.searchSource(
                source: _selectedSource,
                query: q,
                limit: _pageSize,
                page: startPage,
                randomize: randomize,
              );
      if (!mounted || seq != _reqSeq) return;
      if (_trackScrollCtrl.hasClients) {
        _trackScrollCtrl.jumpTo(0);
      }
      setState(() {
        _tracks = list;
        _isLoading = false;
        _hasMore = list.isNotEmpty;
      });
    } catch (e) {
      if (!mounted || seq != _reqSeq) return;
      setState(() {
        _isLoading = false;
        _errorText = '在线搜索失败：$e';
      });
    }
  }

  Future<void> _refreshWithRandomBatch() async {
    if (_isLoading) return;
    final q = _searchCtrl.text.trim();
    if (q.isNotEmpty) {
      await _runSearch(aggregateAll: _isAggregatedSearch, randomize: true);
    } else {
      await _loadCategory(
        _selectedCategoryId.isNotEmpty
            ? _selectedCategoryId
            : (_selectedSource.categories.firstOrNull?.id ?? ''),
        randomize: true,
      );
    }
  }

  Future<void> _loadMoreTracks() async {
    if (_isLoading || _isLoadingMore) return;
    final seq = _reqSeq;
    final nextPage = _currentPage + 1;
    setState(() {
      _isLoadingMore = true;
    });
    try {
      final q = _searchCtrl.text.trim();
      final List<FileEntry> more;
      if (q.isNotEmpty) {
        more =
            _isAggregatedSearch
                ? await _svc.searchAllOnlineSources(
                  query: q,
                  perSourceLimit: 28,
                  page: nextPage,
                )
                : await _svc.searchSource(
                  source: _selectedSource,
                  query: q,
                  limit: _pageSize,
                  page: nextPage,
                );
      } else {
        more = await _svc.browseCategory(
          source: _selectedSource,
          categoryId:
              _selectedCategoryId.isNotEmpty
                  ? _selectedCategoryId
                  : (_selectedSource.categories.firstOrNull?.id ?? ''),
          limit: _pageSize,
          page: nextPage,
        );
      }
      if (!mounted || seq != _reqSeq) return;
      final existingKeys =
          _tracks
              .map((t) => '${t.mountId}::${t.path}::${t.name.toLowerCase()}')
              .toSet();
      final appended = <FileEntry>[];
      for (final item in more) {
        if (existingKeys.add(
          '${item.mountId}::${item.path}::${item.name.toLowerCase()}',
        )) {
          appended.add(item);
        }
      }
      setState(() {
        _currentPage = nextPage;
        _isLoadingMore = false;
        if (appended.isNotEmpty) {
          _tracks = [..._tracks, ...appended];
          _hasMore = true;
        } else {
          _hasMore = false;
        }
      });
    } catch (_) {
      if (!mounted || seq != _reqSeq) return;
      setState(() {
        _isLoadingMore = false;
      });
    }
  }

  Future<void> _openAddCustomSourceSheet() async {
    final created = await showDialog<OpenMusicSourceConfig>(
      context: context,
      builder: (_) => const _AddCustomOpenMusicSourceDialog(),
    );
    if (created != null && mounted) {
      await _svc.addCustomSource(created);
      if (mounted) {
        await _selectSource(created);
      }
    }
  }

  Future<void> _saveCurrentListAsPlaylist() async {
    if (_tracks.isEmpty) return;
    final q = _searchCtrl.text.trim();
    final catLabel =
        _selectedSource.categories
            .where((c) => c.id == _selectedCategoryId)
            .firstOrNull
            ?.label ??
        _selectedSource.name;
    final playlistName =
        q.isNotEmpty
            ? '${_isAggregatedSearch ? "开源聚合" : _selectedSource.name}: $q'
            : '${_selectedSource.name} · $catLabel';
    final created = await _ctrl.createPlaylistWithTracks(
      name: playlistName,
      tracks: _tracks,
      switchToPlaylist: true,
      autoPlay: true,
    );
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          '已导入到播放列表「${created.name}」（共 ${created.tracks.length} 首）',
        ),
      ),
    );
    Navigator.of(context).pop(true);
  }

  @override
  Widget build(BuildContext context) {
    final screenSize = MediaQuery.sizeOf(context);
    final viewInsets = MediaQuery.viewInsetsOf(context);
    final isMobile = screenSize.width < 760;
    final isShortDialog = screenSize.height < 620;
    final compactChrome = isMobile || isShortDialog;
    final availableHeight = (screenSize.height -
            viewInsets.bottom -
            (isShortDialog ? 56 : (isMobile ? 76 : 110)))
        .clamp(160.0, isMobile ? 650.0 : 700.0);
    final sources = _svc.allSources;

    return AlertDialog(
      backgroundColor: VideoPlatformTheme.bgElevated,
      insetPadding: EdgeInsets.symmetric(
        horizontal: compactChrome ? 8 : 24,
        vertical: isShortDialog ? 6 : (isMobile ? 10 : 20),
      ),
      titlePadding: EdgeInsets.fromLTRB(
        compactChrome ? 14 : 20,
        isShortDialog ? 6 : (isMobile ? 10 : 14),
        compactChrome ? 8 : 12,
        isShortDialog ? 2 : 4,
      ),
      contentPadding: EdgeInsets.fromLTRB(
        compactChrome ? 12 : 20,
        isShortDialog ? 4 : 6,
        compactChrome ? 12 : 20,
        isShortDialog ? 6 : (isMobile ? 8 : 12),
      ),
      actionsPadding: EdgeInsets.fromLTRB(
        compactChrome ? 12 : 20,
        0,
        compactChrome ? 12 : 20,
        isShortDialog ? 4 : (isMobile ? 10 : 14),
      ),
      title: Row(
        children: [
          Icon(
            Icons.public_rounded,
            color: VideoPlatformTheme.success,
            size: compactChrome ? 19 : 22,
          ),
          const SizedBox(width: 8),
          Expanded(
            child:
                isShortDialog
                    ? Text(
                      '开源在线音乐馆 · ${_selectedSource.name}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w800,
                        color: VideoPlatformTheme.textPrimary,
                      ),
                    )
                    : Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          isMobile
                              ? '开源在线音乐馆'
                              : '开源在线音乐直连馆 (FLAC 无损 · 热歌榜 · 全球电台 · 开源自建服)',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: isMobile ? 14.5 : 16,
                            fontWeight: FontWeight.w800,
                            color: VideoPlatformTheme.textPrimary,
                          ),
                        ),
                        Text(
                          _selectedSource.subtitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 11,
                            color: VideoPlatformTheme.textSecondary,
                          ),
                        ),
                      ],
                    ),
          ),
          TextButton.icon(
            style: TextButton.styleFrom(
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 8),
            ),
            onPressed: _openAddCustomSourceSheet,
            icon: const Icon(Icons.add_circle_outline_rounded, size: 15),
            label: Text(
              isMobile ? '添加源' : '添加自建音源',
              style: const TextStyle(fontSize: 12),
            ),
          ),
          IconButton(
            visualDensity: VisualDensity.compact,
            tooltip: '关闭',
            onPressed: () => Navigator.of(context).pop(false),
            icon: const Icon(Icons.close_rounded, size: 20),
          ),
        ],
      ),
      content: SizedBox(
        width: isMobile ? screenSize.width : 900,
        height: availableHeight,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // 1. Open Music Sources Strip
            SizedBox(
              height: 36,
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: [
                    for (final src in sources)
                      Padding(
                        padding: const EdgeInsets.only(right: 6),
                        child: InputChip(
                          autofocus:
                              (widget.isTvMode ||
                                  (_ctrl.boundAppState?.tvMode ?? false)) &&
                              _selectedSource.categories.isEmpty &&
                              _selectedSource.id == src.id,
                          showCheckmark: false,
                          visualDensity: VisualDensity.compact,
                          materialTapTargetSize:
                              MaterialTapTargetSize.shrinkWrap,
                          selected:
                              !_isAggregatedSearch &&
                              _selectedSource.id == src.id,
                          selectedColor: VideoPlatformTheme.accent.withValues(
                            alpha: 0.24,
                          ),
                          avatar: Icon(
                            src.isLiveRadio
                                ? Icons.radio_rounded
                                : Icons.music_note_rounded,
                            size: 14,
                            color:
                                (!_isAggregatedSearch &&
                                        _selectedSource.id == src.id)
                                    ? VideoPlatformTheme.accent
                                    : VideoPlatformTheme.textSecondary,
                          ),
                          label: Text(
                            '${src.name} (${src.badge})',
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight:
                                  (!_isAggregatedSearch &&
                                          _selectedSource.id == src.id)
                                      ? FontWeight.w700
                                      : FontWeight.w500,
                            ),
                          ),
                          onSelected: (_) => _selectSource(src),
                          onDeleted:
                              src.isBuiltIn
                                  ? null
                                  : () => _svc.removeCustomSource(src.id),
                        ),
                      ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 8),

            // 2. Search Bar (Single Source + All Open Sources Aggregated Search)
            Row(
              children: [
                Expanded(
                  child: SizedBox(
                    height: isMobile ? 36 : 38,
                    child: ValueListenableBuilder<TextEditingValue>(
                      valueListenable: _searchCtrl,
                      builder: (context, val, _) {
                        return TextField(
                          autofocus: false,
                          controller: _searchCtrl,
                          textInputAction: TextInputAction.search,
                          onSubmitted: (_) => _runSearch(aggregateAll: false),
                          style: TextStyle(fontSize: isMobile ? 12.5 : 13),
                          decoration: InputDecoration(
                            hintText:
                                _selectedSource.supportsSearch
                                    ? '在「${_selectedSource.name}」搜索歌手、歌名或风格...'
                                    : '在当前歌单中筛选曲目...',
                            prefixIcon: const Icon(
                              Icons.search_rounded,
                              size: 17,
                            ),
                            suffixIcon:
                                val.text.isNotEmpty
                                    ? IconButton(
                                      icon: const Icon(
                                        Icons.clear_rounded,
                                        size: 15,
                                      ),
                                      onPressed: () {
                                        _searchCtrl.clear();
                                        _loadCategory(_selectedCategoryId);
                                      },
                                    )
                                    : null,
                            filled: true,
                            fillColor: VideoPlatformTheme.bgCard,
                            contentPadding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 6,
                            ),
                            border: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(10),
                              borderSide: BorderSide(
                                color: VideoPlatformTheme.borderSubtle,
                              ),
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                SizedBox(
                  height: isMobile ? 36 : 38,
                  child: FilledButton(
                    style: FilledButton.styleFrom(
                      padding: EdgeInsets.symmetric(
                        horizontal: isMobile ? 10 : 14,
                      ),
                    ),
                    onPressed:
                        _isLoading
                            ? null
                            : () => _runSearch(aggregateAll: false),
                    child: Text(
                      isMobile ? '搜本源' : '搜索当前源',
                      style: const TextStyle(fontSize: 12),
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                SizedBox(
                  height: isMobile ? 36 : 38,
                  child: OutlinedButton(
                    style: OutlinedButton.styleFrom(
                      padding: EdgeInsets.symmetric(
                        horizontal: isMobile ? 10 : 12,
                      ),
                    ),
                    onPressed:
                        _isLoading
                            ? null
                            : () => _runSearch(aggregateAll: true),
                    child: Text(
                      isMobile ? '全网搜' : '聚合搜全部开源源',
                      style: const TextStyle(fontSize: 12),
                    ),
                  ),
                ),
              ],
            ),

            // 3. Quick Category / Chart Pills
            if (_selectedSource.categories.isNotEmpty) ...[
              const SizedBox(height: 6),
              SizedBox(
                height: 28,
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      for (final cat in _selectedSource.categories)
                        Padding(
                          padding: const EdgeInsets.only(right: 6),
                          child: ChoiceChip(
                            autofocus:
                                (widget.isTvMode ||
                                    (_ctrl.boundAppState?.tvMode ?? false)) &&
                                _selectedCategoryId == cat.id,
                            showCheckmark: false,
                            visualDensity: VisualDensity.compact,
                            materialTapTargetSize:
                                MaterialTapTargetSize.shrinkWrap,
                            label: Text(
                              cat.label,
                              style: const TextStyle(fontSize: 11),
                            ),
                            selected:
                                !_isAggregatedSearch &&
                                _searchCtrl.text.trim().isEmpty &&
                                _selectedCategoryId == cat.id,
                            onSelected: (_) {
                              final alreadySelected =
                                  !_isAggregatedSearch &&
                                  _searchCtrl.text.trim().isEmpty &&
                                  _selectedCategoryId == cat.id;
                              _searchCtrl.clear();
                              _loadCategory(cat.id, randomize: alreadySelected);
                            },
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ],
            const SizedBox(height: 8),

            // 4. Track List Body
            Expanded(
              child:
                  _isLoading
                      ? Center(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            CircularProgressIndicator(
                              color: VideoPlatformTheme.accent,
                            ),
                            const SizedBox(height: 10),
                            Text(
                              _isAggregatedSearch
                                  ? '正在并发检索全部开源音乐源...'
                                  : '正在连接「${_selectedSource.name}」获取曲目...',
                              style: TextStyle(
                                fontSize: 12.5,
                                color: VideoPlatformTheme.textSecondary,
                              ),
                            ),
                          ],
                        ),
                      )
                      : (_errorText != null
                          ? Center(
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  _errorText!,
                                  textAlign: TextAlign.center,
                                  style: TextStyle(
                                    color: VideoPlatformTheme.danger,
                                  ),
                                ),
                                const SizedBox(height: 10),
                                OutlinedButton.icon(
                                  onPressed:
                                      () =>
                                          _searchCtrl.text.trim().isEmpty
                                              ? _loadCategory(
                                                _selectedCategoryId,
                                              )
                                              : _runSearch(
                                                aggregateAll:
                                                    _isAggregatedSearch,
                                              ),
                                  icon: const Icon(
                                    Icons.refresh_rounded,
                                    size: 16,
                                  ),
                                  label: const Text('重试'),
                                ),
                              ],
                            ),
                          )
                          : (_tracks.isEmpty
                              ? Center(
                                child: Text(
                                  '暂无匹配曲目，请尝试更换关键词或切换上方其他开源音源',
                                  textAlign: TextAlign.center,
                                  style: TextStyle(
                                    fontSize: 13,
                                    color: VideoPlatformTheme.textMuted,
                                  ),
                                ),
                              )
                              : Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  SingleChildScrollView(
                                    scrollDirection: Axis.horizontal,
                                    child: Row(
                                      children: [
                                        Text(
                                          '共 ${_tracks.length} 首在线直连曲目',
                                          style: TextStyle(
                                            fontSize: 12,
                                            fontWeight: FontWeight.w700,
                                            color: VideoPlatformTheme.success,
                                          ),
                                        ),
                                        const SizedBox(width: 8),
                                        FilledButton.tonalIcon(
                                          style: FilledButton.styleFrom(
                                            visualDensity:
                                                VisualDensity.compact,
                                            tapTargetSize:
                                                isShortDialog
                                                    ? MaterialTapTargetSize
                                                        .shrinkWrap
                                                    : null,
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 10,
                                              vertical: 4,
                                            ),
                                          ),
                                          onPressed: () {
                                            unawaited(
                                              _ctrl.playSearchResults(
                                                tracks: _tracks,
                                                startIndex: 0,
                                                shuffle: false,
                                              ),
                                            );
                                            Navigator.of(context).pop(true);
                                          },
                                          icon: const Icon(
                                            Icons.play_arrow_rounded,
                                            size: 15,
                                          ),
                                          label: const Text(
                                            '顺序播放全部',
                                            style: TextStyle(fontSize: 11.5),
                                          ),
                                        ),
                                        const SizedBox(width: 6),
                                        OutlinedButton.icon(
                                          style: OutlinedButton.styleFrom(
                                            visualDensity:
                                                VisualDensity.compact,
                                            tapTargetSize:
                                                isShortDialog
                                                    ? MaterialTapTargetSize
                                                        .shrinkWrap
                                                    : null,
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 10,
                                              vertical: 4,
                                            ),
                                          ),
                                          onPressed: () {
                                            unawaited(
                                              _ctrl.playSearchResults(
                                                tracks: _tracks,
                                                startIndex: 0,
                                                shuffle: true,
                                              ),
                                            );
                                            Navigator.of(context).pop(true);
                                          },
                                          icon: const Icon(
                                            Icons.shuffle_rounded,
                                            size: 14,
                                          ),
                                          label: const Text(
                                            '随机播放',
                                            style: TextStyle(fontSize: 11.5),
                                          ),
                                        ),
                                        const SizedBox(width: 6),
                                        OutlinedButton.icon(
                                          style: OutlinedButton.styleFrom(
                                            visualDensity:
                                                VisualDensity.compact,
                                            tapTargetSize:
                                                isShortDialog
                                                    ? MaterialTapTargetSize
                                                        .shrinkWrap
                                                    : null,
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 10,
                                              vertical: 4,
                                            ),
                                          ),
                                          onPressed: _refreshWithRandomBatch,
                                          icon: const Icon(
                                            Icons.autorenew_rounded,
                                            size: 15,
                                          ),
                                          label: const Text(
                                            '换一批',
                                            style: TextStyle(fontSize: 11.5),
                                          ),
                                        ),
                                        const SizedBox(width: 6),
                                        OutlinedButton.icon(
                                          style: OutlinedButton.styleFrom(
                                            visualDensity:
                                                VisualDensity.compact,
                                            tapTargetSize:
                                                isShortDialog
                                                    ? MaterialTapTargetSize
                                                        .shrinkWrap
                                                    : null,
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 10,
                                              vertical: 4,
                                            ),
                                          ),
                                          onPressed:
                                              _isLoadingMore
                                                  ? null
                                                  : _loadMoreTracks,
                                          icon: const Icon(
                                            Icons.add_rounded,
                                            size: 15,
                                          ),
                                          label: Text(
                                            _isLoadingMore ? '获取中...' : '获取更多',
                                            style: const TextStyle(
                                              fontSize: 11.5,
                                            ),
                                          ),
                                        ),
                                        const SizedBox(width: 6),
                                        OutlinedButton.icon(
                                          style: OutlinedButton.styleFrom(
                                            visualDensity:
                                                VisualDensity.compact,
                                            tapTargetSize:
                                                isShortDialog
                                                    ? MaterialTapTargetSize
                                                        .shrinkWrap
                                                    : null,
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 10,
                                              vertical: 4,
                                            ),
                                          ),
                                          onPressed: _saveCurrentListAsPlaylist,
                                          icon: const Icon(
                                            Icons.playlist_add_check_rounded,
                                            size: 15,
                                          ),
                                          label: const Text(
                                            '存为本地歌单',
                                            style: TextStyle(fontSize: 11.5),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                  SizedBox(height: isShortDialog ? 4 : 6),
                                  Expanded(
                                    child: RepaintBoundary(
                                      child: ValueListenableBuilder<
                                        ({String key, bool isPlaying})
                                      >(
                                        valueListenable: _playIdentityNotifier,
                                        builder: (context, playState, _) {
                                          return Material(
                                            color: VideoPlatformTheme.bgCard,
                                            shape: RoundedRectangleBorder(
                                              borderRadius:
                                                  BorderRadius.circular(10),
                                              side: BorderSide(
                                                color:
                                                    VideoPlatformTheme
                                                        .borderSubtle,
                                              ),
                                            ),
                                            clipBehavior: Clip.antiAlias,
                                            child: ListView.builder(
                                              controller: _trackScrollCtrl,
                                              itemExtent:
                                                  MediaQuery.textScalerOf(
                                                    context,
                                                  ).scale(54).clamp(54.0, 74.0),
                                              itemCount: _tracks.length + 1,
                                              itemBuilder: (context, idx) {
                                                if (idx >= _tracks.length) {
                                                  return _OnlineMusicDpadLoadMoreFooter(
                                                    isLoadingMore:
                                                        _isLoadingMore,
                                                    hasMore: _hasMore,
                                                    loadedCount: _tracks.length,
                                                    onActivate:
                                                        _isLoadingMore
                                                            ? null
                                                            : (_hasMore
                                                                ? _loadMoreTracks
                                                                : _refreshWithRandomBatch),
                                                  );
                                                }
                                                final track = _tracks[idx];
                                                final isPlayingThis =
                                                    playState.key.isNotEmpty &&
                                                    playState.key ==
                                                        _QuickSearchRowVm.keyFor(
                                                          track,
                                                        );
                                                final meta =
                                                    CloudMusicController.parseTrackMetadata(
                                                      track,
                                                      fallbackArtist: _ctrl
                                                          .mountNameFor(track),
                                                    );
                                                final loc = _ctrl
                                                    .displayLocationForTrack(
                                                      track,
                                                    );
                                                final isLive =
                                                    OpenMusicSourcesService.isLiveStreamTrack(
                                                      track,
                                                    );

                                                return _OnlineMusicDpadTrackRow(
                                                  title: meta.title,
                                                  artist: meta.artist,
                                                  qualityTag: meta.qualityTag,
                                                  locationLabel: loc,
                                                  isLive: isLive,
                                                  isPlayingThis: isPlayingThis,
                                                  isActivelyPlaying:
                                                      playState.isPlaying,
                                                  isMobile: isMobile,
                                                  onPlay: () {
                                                    unawaited(
                                                      _ctrl.playSearchResults(
                                                        tracks: _tracks,
                                                        startIndex: idx,
                                                        shuffle: false,
                                                      ),
                                                    );
                                                  },
                                                  onPlayNext: () async {
                                                    await _ctrl.addToQueue(
                                                      track,
                                                      playNext: true,
                                                    );
                                                    if (!context.mounted) {
                                                      return;
                                                    }
                                                    ScaffoldMessenger.of(
                                                      context,
                                                    ).showSnackBar(
                                                      SnackBar(
                                                        duration:
                                                            const Duration(
                                                              milliseconds:
                                                                  1200,
                                                            ),
                                                        content: Text(
                                                          '已设为下一首播放：${meta.title}',
                                                        ),
                                                      ),
                                                    );
                                                  },
                                                  onEnqueue: () async {
                                                    await _ctrl.addToQueue(
                                                      track,
                                                      playNext: false,
                                                    );
                                                    if (!context.mounted) {
                                                      return;
                                                    }
                                                    ScaffoldMessenger.of(
                                                      context,
                                                    ).showSnackBar(
                                                      SnackBar(
                                                        duration:
                                                            const Duration(
                                                              milliseconds:
                                                                  1200,
                                                            ),
                                                        content: Text(
                                                          '已加入播放队列：${meta.title}',
                                                        ),
                                                      ),
                                                    );
                                                  },
                                                );
                                              },
                                            ),
                                          );
                                        },
                                      ),
                                    ),
                                  ),
                                ],
                              ))),
            ),
          ],
        ),
      ),
      actions:
          isShortDialog
              ? null
              : [
                TextButton(
                  onPressed: () => Navigator.of(context).pop(false),
                  child: const Text('关闭'),
                ),
              ],
    );
  }
}

class _MusicQueueTrackCard extends StatefulWidget {
  final int trackIndex;
  final String title;
  final String subtitle;
  final String format;
  final bool isCurrent;
  final bool compact;
  final bool dense;
  final VoidCallback onPlay;
  final VoidCallback onRemove;

  const _MusicQueueTrackCard({
    super.key,
    required this.trackIndex,
    required this.title,
    required this.subtitle,
    required this.format,
    required this.isCurrent,
    required this.compact,
    required this.dense,
    required this.onPlay,
    required this.onRemove,
  });

  @override
  State<_MusicQueueTrackCard> createState() => _MusicQueueTrackCardState();
}

class _MusicQueueTrackCardState extends State<_MusicQueueTrackCard> {
  late final FocusNode _rowFocusNode = FocusNode(
    debugLabel: 'MusicQueueRow_${widget.trackIndex}',
  );
  late final FocusNode _removeFocusNode = FocusNode(
    debugLabel: 'MusicQueueRemove_${widget.trackIndex}',
  );
  bool _isRowFocused = false;
  bool _isRemoveFocused = false;

  @override
  void initState() {
    super.initState();
    _rowFocusNode.addListener(_syncFocusState);
    _removeFocusNode.addListener(_syncFocusState);
  }

  void _syncFocusState() {
    final rowFocused = _rowFocusNode.hasPrimaryFocus || _rowFocusNode.hasFocus;
    final remFocused =
        _removeFocusNode.hasPrimaryFocus || _removeFocusNode.hasFocus;
    if ((_isRowFocused != rowFocused || _isRemoveFocused != remFocused) &&
        mounted) {
      setState(() {
        _isRowFocused = rowFocused;
        _isRemoveFocused = remFocused;
      });
    }
  }

  @override
  void dispose() {
    _rowFocusNode.removeListener(_syncFocusState);
    _removeFocusNode.removeListener(_syncFocusState);
    _rowFocusNode.dispose();
    _removeFocusNode.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isRowFocused =
        _isRowFocused || _rowFocusNode.hasPrimaryFocus || _rowFocusNode.hasFocus;
    final isRemoveFocused =
        _isRemoveFocused ||
        _removeFocusNode.hasPrimaryFocus ||
        _removeFocusNode.hasFocus;
    final isCurrent = widget.isCurrent;
    final dense = widget.dense;
    final compact = widget.compact;

    return Container(
      decoration: BoxDecoration(
        color: isRowFocused
            ? VideoPlatformTheme.accent.withValues(alpha: 0.36)
            : (isCurrent
                ? VideoPlatformTheme.accent.withValues(alpha: 0.18)
                : VideoPlatformTheme.bgCard),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: isRowFocused
              ? const Color(0xFFFFE066)
              : (isRemoveFocused
                  ? VideoPlatformTheme.danger
                  : (isCurrent
                      ? VideoPlatformTheme.accent.withValues(alpha: 0.68)
                      : VideoPlatformTheme.borderSubtle)),
          width: 1.0,
        ),
        boxShadow: isRowFocused
            ? [
                BoxShadow(
                  color: const Color(0xFFFFE066).withValues(alpha: 0.28),
                  blurRadius: 10,
                  spreadRadius: 0.5,
                ),
              ]
            : null,
      ),
      foregroundDecoration: (isRowFocused || isRemoveFocused)
          ? BoxDecoration(
              borderRadius: BorderRadius.circular(10),
              border: Border.all(
                color: isRowFocused
                    ? const Color(0xFFFFE066)
                    : VideoPlatformTheme.danger,
                width: 2.4,
              ),
            )
          : null,
      child: Row(
        children: [
          Expanded(
            child: TvInkWell(
              focusNode: _rowFocusNode,
              onFocusChange: (focused) {
                if (_isRowFocused != focused && mounted) {
                  setState(() => _isRowFocused = focused);
                }
              },
              onTap: widget.onPlay,
              borderRadius: const BorderRadius.horizontal(
                left: Radius.circular(10),
              ),
              child: Padding(
                padding: EdgeInsets.fromLTRB(
                  dense ? 10 : 12,
                  dense ? 5 : 8,
                  6,
                  dense ? 5 : 8,
                ),
                child: Row(
                  children: [
                    SizedBox(
                      width: dense ? 24 : 28,
                      child: isCurrent
                          ? Icon(
                              Icons.equalizer_rounded,
                              color: isRowFocused
                                  ? const Color(0xFFFFE066)
                                  : VideoPlatformTheme.accent,
                              size: dense ? 18 : 20,
                            )
                          : Text(
                              '${widget.trackIndex + 1}'.padLeft(2, '0'),
                              style: TextStyle(
                                fontSize: dense ? 11.5 : 12,
                                fontWeight: isRowFocused
                                    ? FontWeight.w800
                                    : FontWeight.w500,
                                color: isRowFocused
                                    ? const Color(0xFFFFE066)
                                    : VideoPlatformTheme.textMuted,
                              ),
                            ),
                    ),
                    Expanded(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            widget.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: dense ? 13 : 13.5,
                              height: 1.2,
                              fontWeight: (isCurrent || isRowFocused)
                                  ? FontWeight.w800
                                  : FontWeight.w500,
                              color: isRowFocused
                                  ? Colors.white
                                  : (isCurrent
                                      ? VideoPlatformTheme.accent
                                      : VideoPlatformTheme.textPrimary),
                            ),
                          ),
                          SizedBox(height: dense ? 1 : 2),
                          Text(
                            widget.subtitle,
                            maxLines: compact ? 2 : 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: dense ? 10.5 : 11,
                              height: 1.15,
                              color: isRowFocused
                                  ? Colors.white.withValues(alpha: 0.88)
                                  : VideoPlatformTheme.textMuted,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 6),
                    Container(
                      padding: EdgeInsets.symmetric(
                        horizontal: dense ? 5 : 6,
                        vertical: dense ? 1.5 : 2,
                      ),
                      decoration: BoxDecoration(
                        color: isRowFocused
                            ? Colors.black.withValues(alpha: 0.28)
                            : VideoPlatformTheme.bgHover,
                        borderRadius: BorderRadius.circular(4),
                        border: isRowFocused
                            ? Border.all(
                                color: const Color(0xFFFFE066)
                                    .withValues(alpha: 0.6),
                                width: 0.8,
                              )
                            : null,
                      ),
                      child: Text(
                        widget.format,
                        style: TextStyle(
                          fontSize: dense ? 9.5 : 10,
                          fontWeight: FontWeight.w700,
                          color: isRowFocused
                              ? const Color(0xFFFFE066)
                              : VideoPlatformTheme.accent,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          Container(
            decoration: isRemoveFocused
                ? BoxDecoration(
                    color: VideoPlatformTheme.danger.withValues(alpha: 0.25),
                    borderRadius: BorderRadius.circular(6),
                  )
                : null,
            child: IconButton(
              focusNode: _removeFocusNode,
              tooltip: '从队列移除',
              focusColor: VideoPlatformTheme.danger.withValues(alpha: 0.28),
              style: IconButton.styleFrom(
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              constraints: BoxConstraints(
                minWidth: dense ? 30 : 34,
                minHeight: dense ? 30 : 34,
              ),
              padding: const EdgeInsets.all(4),
              visualDensity:
                  compact ? VisualDensity.standard : VisualDensity.compact,
              onPressed: widget.onRemove,
              icon: Icon(
                Icons.close_rounded,
                size: dense ? 15 : 16,
                color: isRemoveFocused
                    ? Colors.white
                    : (isRowFocused
                        ? Colors.white70
                        : VideoPlatformTheme.textMuted),
              ),
            ),
          ),
          SizedBox(width: dense ? 4 : 6),
        ],
      ),
    );
  }
}

class _OnlineMusicDpadTrackRow extends StatefulWidget {
  final String title;
  final String artist;
  final String qualityTag;
  final String locationLabel;
  final String? subtitleOverride;
  final String enqueueTooltip;
  final bool isLive;
  final bool isPlayingThis;
  final bool isActivelyPlaying;
  final bool isMobile;
  final VoidCallback onPlay;
  final VoidCallback onPlayNext;
  final VoidCallback onEnqueue;

  const _OnlineMusicDpadTrackRow({
    required this.title,
    required this.artist,
    required this.qualityTag,
    required this.locationLabel,
    this.subtitleOverride,
    this.enqueueTooltip = '加入播放队列',
    required this.isLive,
    required this.isPlayingThis,
    required this.isActivelyPlaying,
    required this.isMobile,
    required this.onPlay,
    required this.onPlayNext,
    required this.onEnqueue,
  });

  @override
  State<_OnlineMusicDpadTrackRow> createState() =>
      _OnlineMusicDpadTrackRowState();
}

class _OnlineMusicDpadTrackRowState extends State<_OnlineMusicDpadTrackRow> {
  final FocusNode _primaryFocusNode = FocusNode();
  bool _isPrimaryFocused = false;
  bool _isPlayNextFocused = false;
  bool _isEnqueueFocused = false;

  @override
  void initState() {
    super.initState();
    _primaryFocusNode.addListener(_syncFocus);
  }

  void _syncFocus() {
    final focused =
        _primaryFocusNode.hasPrimaryFocus || _primaryFocusNode.hasFocus;
    if (_isPrimaryFocused != focused && mounted) {
      setState(() => _isPrimaryFocused = focused);
    }
  }

  @override
  void dispose() {
    _primaryFocusNode.removeListener(_syncFocus);
    _primaryFocusNode.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final accent = VideoPlatformTheme.accent;
    final rowFocused =
        _isPrimaryFocused ||
        _primaryFocusNode.hasPrimaryFocus ||
        _primaryFocusNode.hasFocus;
    final anyActionFocused = _isPlayNextFocused || _isEnqueueFocused;

    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
      decoration: BoxDecoration(
        color:
            rowFocused
                ? accent.withValues(alpha: 0.34)
                : (anyActionFocused
                    ? accent.withValues(alpha: 0.18)
                    : (widget.isPlayingThis
                        ? accent.withValues(alpha: 0.14)
                        : Colors.transparent)),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(
          color:
              rowFocused
                  ? const Color(0xFFFFE066)
                  : (anyActionFocused
                      ? const Color(0xFFFFE066).withValues(alpha: 0.7)
                      : (widget.isPlayingThis
                          ? accent.withValues(alpha: 0.45)
                          : Colors.transparent)),
          width: rowFocused ? 2.2 : 1.0,
        ),
        boxShadow:
            rowFocused
                ? [
                  BoxShadow(
                    color: const Color(0xFFFFE066).withValues(alpha: 0.24),
                    blurRadius: 8,
                  ),
                ]
                : null,
      ),
      child: Row(
        children: [
          Expanded(
            child: TvInkWell(
              focusNode: _primaryFocusNode,
              borderRadius: BorderRadius.circular(8),
              onFocusChange: (focused) {
                if (_isPrimaryFocused != focused && mounted) {
                  setState(() => _isPrimaryFocused = focused);
                }
              },
              onTap: widget.onPlay,
              child: Padding(
                padding: EdgeInsets.symmetric(
                  horizontal: widget.isMobile ? 8 : 12,
                  vertical: 2,
                ),
                child: Row(
                  children: [
                    Icon(
                      widget.isPlayingThis
                          ? (widget.isActivelyPlaying
                              ? Icons.graphic_eq_rounded
                              : Icons.pause_circle_filled_rounded)
                          : (widget.isLive
                              ? Icons.radio_rounded
                              : Icons.play_circle_outline_rounded),
                      color:
                          rowFocused
                              ? const Color(0xFFFFE066)
                              : (widget.isPlayingThis
                                  ? accent
                                  : VideoPlatformTheme.textSecondary),
                      size: 22,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Expanded(
                                child: Text(
                                  widget.title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 13,
                                    fontWeight:
                                        (widget.isPlayingThis || rowFocused)
                                            ? FontWeight.w800
                                            : FontWeight.w600,
                                    color:
                                        rowFocused
                                            ? Colors.white
                                            : (widget.isPlayingThis
                                                ? accent
                                                : VideoPlatformTheme
                                                    .textPrimary),
                                  ),
                                ),
                              ),
                              const SizedBox(width: 6),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 5,
                                  vertical: 1,
                                ),
                                decoration: BoxDecoration(
                                  color:
                                      rowFocused
                                          ? Colors.black.withValues(alpha: 0.28)
                                          : (widget.isLive
                                                  ? VideoPlatformTheme.success
                                                  : accent)
                                              .withValues(alpha: 0.15),
                                  borderRadius: BorderRadius.circular(4),
                                ),
                                child: Text(
                                  widget.isLive ? 'LIVE 电台' : widget.qualityTag,
                                  style: TextStyle(
                                    fontSize: 10,
                                    fontWeight: FontWeight.w700,
                                    color:
                                        rowFocused
                                            ? const Color(0xFFFFE066)
                                            : (widget.isLive
                                                ? VideoPlatformTheme.success
                                                : accent),
                                  ),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 1),
                          Text(
                            widget.subtitleOverride ??
                                '${widget.artist} · ${widget.locationLabel}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11,
                              color:
                                  rowFocused
                                      ? Colors.white.withValues(alpha: 0.88)
                                      : VideoPlatformTheme.textMuted,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          Focus(
            canRequestFocus: false,
            onFocusChange: (f) {
              if (_isPlayNextFocused != f && mounted) {
                setState(() => _isPlayNextFocused = f);
              }
            },
            child: Container(
              decoration:
                  _isPlayNextFocused
                      ? BoxDecoration(
                        color: accent.withValues(alpha: 0.34),
                        borderRadius: BorderRadius.circular(6),
                        border: Border.all(
                          color: const Color(0xFFFFE066),
                          width: 1.8,
                        ),
                      )
                      : null,
              child: IconButton(
                visualDensity: VisualDensity.compact,
                focusColor: accent.withValues(alpha: 0.28),
                constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
                padding: const EdgeInsets.all(4),
                tooltip: '下一首播放',
                onPressed: widget.onPlayNext,
                icon: Icon(
                  Icons.playlist_play_rounded,
                  size: 19,
                  color: _isPlayNextFocused ? Colors.white : null,
                ),
              ),
            ),
          ),
          Focus(
            canRequestFocus: false,
            onFocusChange: (f) {
              if (_isEnqueueFocused != f && mounted) {
                setState(() => _isEnqueueFocused = f);
              }
            },
            child: Container(
              decoration:
                  _isEnqueueFocused
                      ? BoxDecoration(
                        color: accent.withValues(alpha: 0.34),
                        borderRadius: BorderRadius.circular(6),
                        border: Border.all(
                          color: const Color(0xFFFFE066),
                          width: 1.8,
                        ),
                      )
                      : null,
              child: IconButton(
                visualDensity: VisualDensity.compact,
                focusColor: accent.withValues(alpha: 0.28),
                constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
                padding: const EdgeInsets.all(4),
                tooltip: widget.enqueueTooltip,
                onPressed: widget.onEnqueue,
                icon: Icon(
                  Icons.add_to_queue_rounded,
                  size: 17,
                  color: _isEnqueueFocused ? Colors.white : null,
                ),
              ),
            ),
          ),
          SizedBox(width: widget.isMobile ? 4 : 8),
        ],
      ),
    );
  }
}

class _OnlineMusicDpadLoadMoreFooter extends StatefulWidget {
  final bool isLoadingMore;
  final bool hasMore;
  final int loadedCount;
  final VoidCallback? onActivate;

  const _OnlineMusicDpadLoadMoreFooter({
    required this.isLoadingMore,
    required this.hasMore,
    required this.loadedCount,
    required this.onActivate,
  });

  @override
  State<_OnlineMusicDpadLoadMoreFooter> createState() =>
      _OnlineMusicDpadLoadMoreFooterState();
}

class _OnlineMusicDpadLoadMoreFooterState
    extends State<_OnlineMusicDpadLoadMoreFooter> {
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final accent = VideoPlatformTheme.accent;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 3),
      child: TvInkWell(
        borderRadius: BorderRadius.circular(8),
        onFocusChange: (f) {
          if (_focused != f) setState(() => _focused = f);
        },
        onTap: widget.onActivate,
        child: Container(
          decoration: BoxDecoration(
            color:
                _focused
                    ? accent.withValues(alpha: 0.20)
                    : accent.withValues(alpha: 0.06),
            borderRadius: BorderRadius.circular(8),
            border: Border.all(
              color: _focused ? accent : accent.withValues(alpha: 0.22),
              width: _focused ? 1.8 : 1.0,
            ),
          ),
          alignment: Alignment.center,
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                widget.isLoadingMore
                    ? Icons.hourglass_top_rounded
                    : (widget.hasMore
                        ? Icons.expand_more_rounded
                        : Icons.autorenew_rounded),
                size: 16,
                color: accent,
              ),
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  widget.isLoadingMore
                      ? '正在获取更多在线曲目...'
                      : (widget.hasMore
                          ? '点击获取更多曲目 (已加载 ${widget.loadedCount} 首)'
                          : '点击换一批探索更多新曲目'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: _focused ? FontWeight.w800 : FontWeight.w600,
                    color: accent,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _AddCustomOpenMusicSourceDialog extends StatefulWidget {
  const _AddCustomOpenMusicSourceDialog();

  @override
  State<_AddCustomOpenMusicSourceDialog> createState() =>
      _AddCustomOpenMusicSourceDialogState();
}

class _AddCustomOpenMusicSourceDialogState
    extends State<_AddCustomOpenMusicSourceDialog> {
  OpenMusicSourceProtocol _protocol = OpenMusicSourceProtocol.customMeting;
  final TextEditingController _nameCtrl = TextEditingController();
  final TextEditingController _urlCtrl = TextEditingController();
  final TextEditingController _userCtrl = TextEditingController();
  final TextEditingController _passCtrl = TextEditingController();
  String _metingServer = 'netease';
  String? _error;

  @override
  void dispose() {
    _nameCtrl.dispose();
    _urlCtrl.dispose();
    _userCtrl.dispose();
    _passCtrl.dispose();
    super.dispose();
  }

  void _submit() {
    final url = _urlCtrl.text.trim();
    if (url.isEmpty) {
      setState(() => _error = '请输入接口地址或歌单 URL');
      return;
    }
    if (_protocol == OpenMusicSourceProtocol.openSubsonic &&
        (_userCtrl.text.trim().isEmpty || _passCtrl.text.isEmpty)) {
      setState(() => _error = 'OpenSubsonic / Navidrome 需要填写用户名和密码');
      return;
    }
    final name =
        _nameCtrl.text.trim().isNotEmpty
            ? _nameCtrl.text.trim()
            : _protocol.label;
    final cfg = OpenMusicSourceConfig.fromJson({
      'id': 'online_custom_${DateTime.now().millisecondsSinceEpoch}',
      'name': name,
      'subtitle': url,
      'badge': switch (_protocol) {
        OpenMusicSourceProtocol.openSubsonic => 'Subsonic',
        OpenMusicSourceProtocol.customPlaylistUrl => 'M3U/JSON',
        _ => 'Meting',
      },
      'protocol': _protocol.id,
      'base_url': url,
      'server_param': _metingServer,
      'username': _userCtrl.text.trim(),
      'password': _passCtrl.text,
    });
    Navigator.of(context).pop(cfg);
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      scrollable: true,
      backgroundColor: VideoPlatformTheme.bgElevated,
      title: const Text('添加自定义开源音乐源'),
      content: SizedBox(
        width: 440,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final p in const [
                  OpenMusicSourceProtocol.customMeting,
                  OpenMusicSourceProtocol.openSubsonic,
                  OpenMusicSourceProtocol.customPlaylistUrl,
                ])
                  ChoiceChip(
                    showCheckmark: false,
                    visualDensity: VisualDensity.compact,
                    label: Text(p.label, style: const TextStyle(fontSize: 12)),
                    selected: _protocol == p,
                    onSelected:
                        (_) => setState(() {
                          _protocol = p;
                          _error = null;
                        }),
                  ),
              ],
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _nameCtrl,
              decoration: const InputDecoration(
                labelText: '音源名称 (可选)',
                hintText: '例如：我的 Navidrome 音乐库 / 自建 Meting',
                isDense: true,
              ),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _urlCtrl,
              decoration: InputDecoration(
                labelText: switch (_protocol) {
                  OpenMusicSourceProtocol.openSubsonic =>
                    'Navidrome / Gonic 服务器地址',
                  OpenMusicSourceProtocol.customPlaylistUrl =>
                    '在线 M3U / JSON 音乐列表链接',
                  _ => 'Meting-API 接口地址',
                },
                hintText: switch (_protocol) {
                  OpenMusicSourceProtocol.openSubsonic =>
                    'https://music.example.com',
                  OpenMusicSourceProtocol.customPlaylistUrl =>
                    'https://example.com/music.m3u8 或 tracks.json',
                  _ => 'https://your-meting.example.com/api',
                },
                isDense: true,
              ),
            ),
            if (_protocol == OpenMusicSourceProtocol.customMeting) ...[
              const SizedBox(height: 10),
              Wrap(
                spacing: 6,
                children: [
                  for (final item in const [
                    ('netease', '网易云'),
                    ('tencent', 'QQ音乐'),
                    ('kugou', '酷狗'),
                    ('kuwo', '酷我'),
                    ('joox', 'JOOX'),
                  ])
                    ChoiceChip(
                      showCheckmark: false,
                      visualDensity: VisualDensity.compact,
                      label: Text(
                        item.$2,
                        style: const TextStyle(fontSize: 11.5),
                      ),
                      selected: _metingServer == item.$1,
                      onSelected:
                          (_) => setState(() => _metingServer = item.$1),
                    ),
                ],
              ),
            ],
            if (_protocol == OpenMusicSourceProtocol.openSubsonic) ...[
              const SizedBox(height: 10),
              TextField(
                controller: _userCtrl,
                decoration: const InputDecoration(
                  labelText: '用户名',
                  isDense: true,
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: _passCtrl,
                obscureText: true,
                decoration: const InputDecoration(
                  labelText: '密码',
                  isDense: true,
                ),
              ),
            ],
            if (_error != null) ...[
              const SizedBox(height: 10),
              Text(
                _error!,
                style: TextStyle(
                  fontSize: 12,
                  color: VideoPlatformTheme.danger,
                ),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(onPressed: _submit, child: const Text('添加并启用')),
      ],
    );
  }
}

// =============================================================================
// 6. Smart Directory Search (Artist / Keyword) & AI Auto-Categorized Playlist Dialog
// =============================================================================

class CloudMusicSmartPlaylistDialog extends StatefulWidget {
  final CloudMusicController controller;
  final List<SavedMusicFolderItem>? initialSources;
  final int initialTab; // 0 = 指定目录搜人名/关键词建表, 1 = AI 智能分析目录分类建表
  final bool initialIncludeSubfolders;

  const CloudMusicSmartPlaylistDialog({
    super.key,
    required this.controller,
    this.initialSources,
    this.initialTab = 0,
    this.initialIncludeSubfolders = true,
  });

  @override
  State<CloudMusicSmartPlaylistDialog> createState() =>
      _CloudMusicSmartPlaylistDialogState();
}

class _CloudMusicSmartPlaylistDialogState
    extends State<CloudMusicSmartPlaylistDialog> {
  late int _activeTab;
  late bool _includeSubfolders;
  final List<SavedMusicFolderItem> _selectedSources = [];

  // Tab 0: Artist / Keyword Search & Create Playlist
  final TextEditingController _keywordCtrl = TextEditingController();
  final TextEditingController _newPlaylistNameCtrl = TextEditingController();
  bool _playlistNameManuallyEdited = false;
  bool _matchAllKeywords = false;
  bool _deepScanArchives = false;
  int _searchSeq = 0;
  bool _isSearchingTracks = false;
  int _lastSearchElapsedMs = 0;
  String _searchProgressText = '';
  String? _searchError;
  List<FileEntry> _scannedAllTracks = const [];
  List<FileEntry> _matchedTracks = const [];
  List<({String key, String title, String subtitle})> _matchedTrackVms =
      const [];
  final Set<String> _uncheckedTrackKeys = {};

  // Tab 1: AI Directory Analysis & Auto-Categorized Playlists
  String _aiDimension = 'auto';
  final TextEditingController _aiCustomInstructionCtrl =
      TextEditingController();
  bool _showInlineAiConfig = false;
  String _inlineAiProvider = 'openai';
  final TextEditingController _inlineAiKeyCtrl = TextEditingController();
  final TextEditingController _inlineAiBaseUrlCtrl = TextEditingController();
  final TextEditingController _inlineAiModelCtrl = TextEditingController();
  bool _isAnalyzingAi = false;
  String _aiProgressText = '';
  String? _aiError;
  List<AiMusicCategoryDraft> _aiDrafts = const [];
  final Set<int> _selectedAiDraftIndices = {};

  CloudMusicController get _ctrl => widget.controller;

  @override
  void initState() {
    super.initState();
    _activeTab = widget.initialTab.clamp(0, 1);
    _includeSubfolders = widget.initialIncludeSubfolders;
    final state = _ctrl.boundAppState;
    if (state != null) {
      _inlineAiProvider = state.aiProvider;
      _inlineAiKeyCtrl.text = state.aiApiKey;
      _inlineAiBaseUrlCtrl.text = state.aiBaseUrl;
      _inlineAiModelCtrl.text = state.aiModel;
      _showInlineAiConfig = !state.hasAiApiKey;
    }
    _initDefaultSources();
  }

  SavedMusicFolderItem _build115FullDriveSource() {
    final mount115 =
        _ctrl.availableMounts
            .where((m) => m.kind == StorageSourceKind.cloud115)
            .firstOrNull;
    return SavedMusicFolderItem(
      mountId: mount115?.id ?? 'builtin_115',
      mountName: mount115?.name ?? '115 网盘直连',
      sourceKind: StorageSourceKind.cloud115,
      path: '0',
      title: '115 全盘',
    );
  }

  void _populateDefaultSourcesSync() {
    if (_selectedSources.isNotEmpty) return;
    if (widget.initialSources != null && widget.initialSources!.isNotEmpty) {
      _selectedSources.addAll(widget.initialSources!);
    } else if (_ctrl.savedMusicFolders.isNotEmpty) {
      _selectedSources.addAll(_ctrl.savedMusicFolders);
    } else if (_ctrl.activePlaylist != null &&
        _ctrl.activePlaylist!.sources.isNotEmpty) {
      _selectedSources.addAll(_ctrl.activePlaylist!.sources);
    } else if (Local115DirectService.instance.hasLocalCookie) {
      _selectedSources.add(_build115FullDriveSource());
    } else if (_ctrl.availableMounts.isNotEmpty) {
      final m = _ctrl.availableMounts.first;
      _selectedSources.add(
        SavedMusicFolderItem(
          mountId: m.id,
          mountName: m.name,
          sourceKind: m.kind,
          path: m.rootPath,
          title: m.name,
        ),
      );
    }
  }

  Future<void> _initDefaultSources() async {
    _populateDefaultSourcesSync();
    await Local115DirectService.instance.ensureInitialized();
    if (!Local115DirectService.instance.hasLocalCookie &&
        _ctrl.boundAppState?.api != null) {
      await Local115DirectService.instance.syncCookieFromServerIfNeeded(
        _ctrl.boundAppState?.api,
      );
    }
    await _ctrl.refreshAvailableMounts(force: false);
    if (!mounted) return;
    setState(() {
      if (_selectedSources.isEmpty) {
        _populateDefaultSourcesSync();
      } else if (widget.initialSources == null &&
          _ctrl.savedMusicFolders.isEmpty &&
          Local115DirectService.instance.hasLocalCookie &&
          _selectedSources.length == 1 &&
          _selectedSources.first.mountId == 'builtin_server') {
        _selectedSources
          ..clear()
          ..add(_build115FullDriveSource());
      }
    });
  }

  @override
  void dispose() {
    _searchSeq++;
    _keywordCtrl.dispose();
    _newPlaylistNameCtrl.dispose();
    _aiCustomInstructionCtrl.dispose();
    _inlineAiKeyCtrl.dispose();
    _inlineAiBaseUrlCtrl.dispose();
    _inlineAiModelCtrl.dispose();
    super.dispose();
  }

  String _trackKey(FileEntry e) =>
      '${e.mountId}::${e.path}::${e.pickcode115}::${e.archiveInnerPath}';

  void _applyMatchedTracks(List<FileEntry> tracks) {
    _matchedTracks = tracks;
    _matchedTrackVms =
        List<({String key, String title, String subtitle})>.generate(
          tracks.length,
          (i) {
            final track = tracks[i];
            final meta = CloudMusicController.parseTrackMetadata(
              track,
              fallbackArtist: _ctrl.mountNameFor(track),
            );
            final loc = _ctrl.displayLocationForTrack(track);
            final sizePart = track.size > 0 ? ' · ${track.formattedSize}' : '';
            return (
              key: _trackKey(track),
              title: meta.title,
              subtitle: '${meta.artist} · $loc$sizePart',
            );
          },
          growable: false,
        );
  }

  void _stopKeywordSearch() {
    _searchSeq++;
    if (_isSearchingTracks && mounted) {
      setState(() {
        _isSearchingTracks = false;
        _searchProgressText = '';
      });
    }
  }

  Future<void> _openDirectorySelectorSheet() async {
    await _ctrl.refreshAvailableMounts();
    if (!mounted) return;
    final picked = await showDialog<List<SavedMusicFolderItem>>(
      context: context,
      builder:
          (_) => _SmartPlaylistDirectoryPickerDialog(
            controller: _ctrl,
            initialSelected: _selectedSources,
          ),
    );
    if (picked != null && picked.isNotEmpty && mounted) {
      setState(() {
        _selectedSources
          ..clear()
          ..addAll(picked);
        _scannedAllTracks = const [];
      });
    }
  }

  Future<void> _runKeywordSearchInSources({
    bool createImmediately = false,
    bool forceRefresh = false,
  }) async {
    if (_selectedSources.isEmpty) {
      setState(() => _searchError = '请先至少选择一个要查找的音乐目录');
      return;
    }
    final query = _keywordCtrl.text.trim();
    if (query.isEmpty) {
      setState(() => _searchError = '请输入要查找的歌手人名或关键词');
      return;
    }

    final seq = ++_searchSeq;
    final sw = Stopwatch()..start();
    final has115Source = _selectedSources.any(
      (s) => s.sourceKind == StorageSourceKind.cloud115,
    );

    List<FileEntry> seedHits = const [];
    if (!forceRefresh &&
        _ctrl.customDirectoryLister == null &&
        _ctrl.customMountSearcher == null) {
      seedHits = _ctrl.searchInMemoryKnownTracks(
        query: query,
        sources: _selectedSources,
        matchAllKeywords: _matchAllKeywords,
      );
    }

    setState(() {
      _isSearchingTracks = true;
      _searchError = null;
      _uncheckedTrackKeys.clear();
      _applyMatchedTracks(seedHits);
      if (!_playlistNameManuallyEdited ||
          _newPlaylistNameCtrl.text.trim().isEmpty) {
        _newPlaylistNameCtrl.text = query;
      }
      _searchProgressText =
          has115Source ? '⚡ 正在通过 115 快速接口秒搜所选目录...' : '⚡ 正在快速检索所选目录中的音乐...';
    });

    try {
      final matched = await _ctrl.fastSearchMusicTracks(
        sources: _selectedSources,
        query: query,
        matchAllKeywords: _matchAllKeywords,
        includeSubfolders: _includeSubfolders,
        deepScanArchives: _deepScanArchives,
        forceRefresh: forceRefresh,
        max115SearchPages: 4,
        max115FolderExpansions: 8,
        isCancelled: () => !mounted || seq != _searchSeq,
        onPartialResults: (partial) {
          if (!mounted || seq != _searchSeq) return;
          if (partial.length != _matchedTracks.length) {
            setState(() {
              _lastSearchElapsedMs = sw.elapsedMilliseconds;
              _applyMatchedTracks(partial);
            });
          }
        },
        onProgress: (status, count) {
          if (mounted && seq == _searchSeq && _searchProgressText != status) {
            setState(() => _searchProgressText = status);
          }
        },
      );
      sw.stop();
      if (!mounted || seq != _searchSeq) return;
      setState(() {
        _applyMatchedTracks(matched);
        _lastSearchElapsedMs = sw.elapsedMilliseconds;
        _isSearchingTracks = false;
        _searchProgressText = '';
        if (!_playlistNameManuallyEdited ||
            _newPlaylistNameCtrl.text.trim().isEmpty) {
          _newPlaylistNameCtrl.text = query;
        }
        if (matched.isEmpty) {
          _searchError = '已在所选目录快速检索完毕，未找到包含「$query」的歌曲';
        }
      });

      if (createImmediately && matched.isNotEmpty) {
        await _createPlaylistFromMatchedTracks(autoPlay: false);
      }
    } catch (e) {
      sw.stop();
      if (!mounted || seq != _searchSeq) return;
      setState(() {
        _isSearchingTracks = false;
        _searchProgressText = '';
        _searchError = '目录查找失败：$e';
      });
    }
  }

  Future<void> _createPlaylistFromMatchedTracks({
    required bool autoPlay,
  }) async {
    final chosenTracks =
        _matchedTracks
            .where((t) => !_uncheckedTrackKeys.contains(_trackKey(t)))
            .toList();
    if (chosenTracks.isEmpty) {
      setState(() => _searchError = '请至少勾选一首歌曲以创建播放列表');
      return;
    }
    final rawName = _newPlaylistNameCtrl.text.trim();
    final name =
        rawName.isNotEmpty
            ? rawName
            : (_keywordCtrl.text.trim().isNotEmpty
                ? _keywordCtrl.text.trim()
                : '目录搜歌歌单');

    final created = await _ctrl.createPlaylistWithTracks(
      name: name,
      tracks: chosenTracks,
      sources: _selectedSources,
      switchToPlaylist: true,
      autoPlay: autoPlay,
    );
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('已新建播放列表「${created.name}」（共 ${created.tracks.length} 首）'),
      ),
    );
    if (Navigator.of(context).canPop()) {
      Navigator.of(context).pop(true);
    }
  }

  Future<void> _saveInlineAiSettings() async {
    final state = _ctrl.boundAppState;
    if (state == null) return;
    await state.saveAiConfig(
      provider: _inlineAiProvider,
      apiKey: _inlineAiKeyCtrl.text.trim(),
      baseUrl: _inlineAiBaseUrlCtrl.text.trim(),
      model: _inlineAiModelCtrl.text.trim(),
    );
    if (!mounted) return;
    setState(() {
      if (state.hasAiApiKey) {
        _showInlineAiConfig = false;
      }
      _aiError = null;
    });
  }

  Future<void> _runAiDirectoryAnalysis({bool createImmediately = false}) async {
    if (_selectedSources.isEmpty) {
      setState(() => _aiError = '请先至少选择一个要分析的音乐目录');
      return;
    }

    final state = _ctrl.boundAppState;
    if (_showInlineAiConfig && _inlineAiKeyCtrl.text.trim().isNotEmpty) {
      await _saveInlineAiSettings();
    }
    final effectiveKey =
        _inlineAiKeyCtrl.text.trim().isNotEmpty
            ? _inlineAiKeyCtrl.text.trim()
            : (state?.aiApiKey ?? '');

    if (effectiveKey.isEmpty && _ctrl.customAiCompletionHandler == null) {
      setState(() {
        _showInlineAiConfig = true;
        _aiError = '请先填写 AI API Key（也可在「设置 -> AI 智能音乐分析与 API Key 设置」中配置）';
      });
      return;
    }

    setState(() {
      _isAnalyzingAi = true;
      _aiError = null;
      _aiProgressText = '正在扫描所选目录曲库...';
    });

    try {
      final allTracks =
          _scannedAllTracks.isNotEmpty
              ? _scannedAllTracks
              : await _ctrl.collectTracksFromSources(
                sources: _selectedSources,
                includeSubfolders: _includeSubfolders,
                onProgress: (status, count) {
                  if (mounted) {
                    setState(() => _aiProgressText = status);
                  }
                },
              );
      if (!mounted) return;
      if (allTracks.isEmpty) {
        setState(() {
          _isAnalyzingAi = false;
          _aiProgressText = '';
          _aiError = '所选目录内未找到任何音频文件';
        });
        return;
      }

      setState(() {
        _scannedAllTracks = allTracks;
        _aiProgressText = '已扫描 ${allTracks.length} 首歌曲，正在请求 AI 按分类智能规划播放列表...';
      });

      final drafts = await _ctrl.analyzeTracksWithAi(
        tracks: allTracks,
        dimension: _aiDimension,
        customInstruction: _aiCustomInstructionCtrl.text.trim(),
        apiKeyOverride: effectiveKey,
        providerOverride: _inlineAiProvider,
        baseUrlOverride: _inlineAiBaseUrlCtrl.text.trim(),
        modelOverride: _inlineAiModelCtrl.text.trim(),
      );
      if (!mounted) return;
      setState(() {
        _aiDrafts = drafts;
        _selectedAiDraftIndices
          ..clear()
          ..addAll(List<int>.generate(drafts.length, (i) => i));
        _isAnalyzingAi = false;
        _aiProgressText = '';
      });

      if (createImmediately && drafts.isNotEmpty) {
        await _createSelectedAiPlaylists();
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _isAnalyzingAi = false;
        _aiProgressText = '';
        _aiError = 'AI 智能分析失败：$e';
      });
    }
  }

  Future<void> _createSelectedAiPlaylists() async {
    final chosen = [
      for (int i = 0; i < _aiDrafts.length; i++)
        if (_selectedAiDraftIndices.contains(i) &&
            _aiDrafts[i].tracks.isNotEmpty)
          _aiDrafts[i],
    ];
    if (chosen.isEmpty) {
      setState(() => _aiError = '请至少勾选一个 AI 生成的分类播放列表');
      return;
    }

    final createdList = <SavedMusicPlaylist>[];
    for (int i = 0; i < chosen.length; i++) {
      final draft = chosen[i];
      final pl = await _ctrl.createPlaylistWithTracks(
        name: draft.name,
        tracks: draft.tracks,
        sources: _selectedSources,
        switchToPlaylist: i == 0,
        autoPlay: false,
      );
      createdList.add(pl);
    }

    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          'AI 已自动创建 ${createdList.length} 个分类播放列表：${createdList.map((e) => "「${e.name}」").join("、")}',
        ),
      ),
    );
    if (Navigator.of(context).canPop()) {
      Navigator.of(context).pop(true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final screenSize = MediaQuery.sizeOf(context);
    final viewInsets = MediaQuery.viewInsetsOf(context);
    final isMobile = screenSize.width < 760;
    final isShortDialog = screenSize.height < 620;
    final compactChrome = isMobile || isShortDialog;
    final availableHeight = (screenSize.height -
            viewInsets.bottom -
            (isShortDialog ? 66 : (isMobile ? 84 : 120)))
        .clamp(160.0, isMobile ? 640.0 : 680.0);

    return AlertDialog(
      backgroundColor: VideoPlatformTheme.bgElevated,
      insetPadding: EdgeInsets.symmetric(
        horizontal: compactChrome ? 8 : 24,
        vertical: isShortDialog ? 6 : (isMobile ? 10 : 20),
      ),
      titlePadding: EdgeInsets.fromLTRB(
        compactChrome ? 14 : 20,
        isShortDialog ? 6 : (isMobile ? 10 : 14),
        compactChrome ? 8 : 12,
        isShortDialog ? 2 : 4,
      ),
      contentPadding: EdgeInsets.fromLTRB(
        compactChrome ? 12 : 20,
        isShortDialog ? 4 : 6,
        compactChrome ? 12 : 20,
        isShortDialog ? 6 : (isMobile ? 8 : 12),
      ),
      actionsPadding: EdgeInsets.fromLTRB(
        compactChrome ? 12 : 20,
        0,
        compactChrome ? 12 : 20,
        isShortDialog ? 6 : (isMobile ? 10 : 14),
      ),
      title: Row(
        children: [
          Icon(
            _activeTab == 0
                ? Icons.manage_search_rounded
                : Icons.auto_awesome_rounded,
            color: VideoPlatformTheme.accent,
            size: isMobile ? 20 : 22,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              isMobile
                  ? (_activeTab == 0 ? '按人名 / 关键词搜歌建表' : 'AI 智能分析目录分类建表')
                  : (_activeTab == 0
                      ? '指定目录按人名 / 关键词查找并新建播放列表'
                      : 'AI 智能分析指定目录并按分类自动生成播放列表'),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: isMobile ? 14.5 : 16,
                fontWeight: FontWeight.w800,
                color: VideoPlatformTheme.textPrimary,
              ),
            ),
          ),
          IconButton(
            visualDensity: VisualDensity.compact,
            onPressed: () => Navigator.of(context).pop(false),
            icon: const Icon(Icons.close_rounded, size: 20),
          ),
        ],
      ),
      content: SizedBox(
        width: isMobile ? screenSize.width : 860,
        height: availableHeight,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Mode Switcher Tabs
            Row(
              children: [
                Expanded(
                  child: _buildModeTabButton(
                    index: 0,
                    icon: Icons.manage_search_rounded,
                    label: isMobile ? '搜人名/关键词建表' : '按人名 / 关键词搜歌新建列表',
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: _buildModeTabButton(
                    index: 1,
                    icon: Icons.auto_awesome_rounded,
                    label: isMobile ? 'AI 智能分类建表' : 'AI 智能分析目录自动分类建表',
                  ),
                ),
              ],
            ),
            SizedBox(height: isMobile ? 8 : 10),
            // Target Directories Bar
            _buildTargetDirectoriesCard(isMobile: isMobile),
            SizedBox(height: isMobile ? 8 : 10),
            Expanded(
              child:
                  _activeTab == 0
                      ? _buildKeywordSearchTabBody(isMobile: isMobile)
                      : _buildAiCategorizeTabBody(isMobile: isMobile),
            ),
          ],
        ),
      ),
      actions:
          isMobile
              ? [
                if (_activeTab == 0 && _matchedTracks.isNotEmpty)
                  SizedBox(
                    width: double.infinity,
                    child: Row(
                      children: [
                        Expanded(
                          child: OutlinedButton.icon(
                            style: OutlinedButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 8,
                              ),
                            ),
                            onPressed:
                                () => _createPlaylistFromMatchedTracks(
                                  autoPlay: false,
                                ),
                            icon: const Icon(
                              Icons.playlist_add_check_rounded,
                              size: 16,
                            ),
                            label: Text(
                              '新建列表 (${_matchedTracks.length - _uncheckedTrackKeys.length}首)',
                              style: const TextStyle(fontSize: 12),
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: FilledButton.icon(
                            style: FilledButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 8,
                              ),
                            ),
                            onPressed:
                                () => _createPlaylistFromMatchedTracks(
                                  autoPlay: true,
                                ),
                            icon: const Icon(
                              Icons.play_arrow_rounded,
                              size: 16,
                            ),
                            label: const Text(
                              '新建并播放',
                              style: TextStyle(fontSize: 12),
                            ),
                          ),
                        ),
                      ],
                    ),
                  )
                else if (_activeTab == 1 && _aiDrafts.isNotEmpty)
                  SizedBox(
                    width: double.infinity,
                    child: FilledButton.icon(
                      onPressed: _createSelectedAiPlaylists,
                      icon: const Icon(Icons.auto_awesome_rounded, size: 16),
                      label: Text(
                        '一键生成所选 ${_selectedAiDraftIndices.length} 个分类列表',
                        style: const TextStyle(fontSize: 12.5),
                      ),
                    ),
                  )
                else
                  TextButton(
                    onPressed: () => Navigator.of(context).pop(false),
                    child: const Text('关闭'),
                  ),
              ]
              : [
                TextButton(
                  onPressed: () => Navigator.of(context).pop(false),
                  child: const Text('关闭'),
                ),
                if (_activeTab == 0 && _matchedTracks.isNotEmpty) ...[
                  OutlinedButton.icon(
                    onPressed:
                        () => _createPlaylistFromMatchedTracks(autoPlay: false),
                    icon: const Icon(
                      Icons.playlist_add_check_rounded,
                      size: 17,
                    ),
                    label: Text(
                      '新建播放列表 (${_matchedTracks.length - _uncheckedTrackKeys.length} 首)',
                    ),
                  ),
                  FilledButton.icon(
                    onPressed:
                        () => _createPlaylistFromMatchedTracks(autoPlay: true),
                    icon: const Icon(Icons.play_arrow_rounded, size: 17),
                    label: const Text('新建列表并立即播放'),
                  ),
                ],
                if (_activeTab == 1 && _aiDrafts.isNotEmpty)
                  FilledButton.icon(
                    onPressed: _createSelectedAiPlaylists,
                    icon: const Icon(Icons.auto_awesome_rounded, size: 17),
                    label: Text(
                      '一键生成所选 ${_selectedAiDraftIndices.length} 个分类播放列表',
                    ),
                  ),
              ],
    );
  }

  Widget _buildModeTabButton({
    required int index,
    required IconData icon,
    required String label,
  }) {
    final selected = _activeTab == index;
    return TvInkWell(
      borderRadius: BorderRadius.circular(10),
      onTap: () => setState(() => _activeTab = index),
      child: Container(
        height: 36,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        decoration: BoxDecoration(
          color:
              selected
                  ? VideoPlatformTheme.accent.withValues(alpha: 0.22)
                  : VideoPlatformTheme.bgCard,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color:
                selected
                    ? VideoPlatformTheme.accent
                    : VideoPlatformTheme.borderSubtle,
            width: 1.2,
          ),
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(
              icon,
              size: 15,
              color:
                  selected
                      ? VideoPlatformTheme.accent
                      : VideoPlatformTheme.textSecondary,
            ),
            const SizedBox(width: 5),
            Flexible(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                  color:
                      selected
                          ? VideoPlatformTheme.accent
                          : VideoPlatformTheme.textSecondary,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildTargetDirectoriesCard({required bool isMobile}) {
    final full115Item = _build115FullDriveSource();
    final has115Mount =
        _ctrl.availableMounts.any(
          (m) => m.kind == StorageSourceKind.cloud115,
        ) ||
        Local115DirectService.instance.hasLocalCookie;
    final is115FullSelected = _selectedSources.any(
      (s) =>
          s.sourceKind == StorageSourceKind.cloud115 &&
          !s.isArchive &&
          (s.path.isEmpty || s.path == '0' || s.path == '/'),
    );
    final hasAny115Selected = _selectedSources.any(
      (s) => s.sourceKind == StorageSourceKind.cloud115,
    );

    Widget buildSelectedChipsStrip() {
      if (_selectedSources.isEmpty) {
        return Text(
          '尚未选择目录，请点击「选择指定目录」或开启「⚡ 115 全盘」',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(fontSize: 11.5, color: VideoPlatformTheme.danger),
        );
      }
      return SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          children: [
            for (int i = 0; i < _selectedSources.length; i++)
              Padding(
                padding: const EdgeInsets.only(right: 6),
                child: InputChip(
                  visualDensity: VisualDensity.compact,
                  materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  avatar:
                      _selectedSources[i].sourceKind ==
                              StorageSourceKind.cloud115
                          ? Icon(
                            Icons.bolt_rounded,
                            size: 14,
                            color: VideoPlatformTheme.accent,
                          )
                          : null,
                  label: Text(
                    '${_selectedSources[i].mountName}: ${_selectedSources[i].title}',
                    style: const TextStyle(fontSize: 11),
                  ),
                  onDeleted:
                      _selectedSources.length > 1
                          ? () => setState(() {
                            _selectedSources.removeAt(i);
                            _scannedAllTracks = const [];
                          })
                          : null,
                ),
              ),
          ],
        ),
      );
    }

    return Container(
      padding: EdgeInsets.symmetric(
        horizontal: isMobile ? 10 : 12,
        vertical: isMobile ? 6 : 8,
      ),
      decoration: BoxDecoration(
        color: VideoPlatformTheme.bgCard,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: VideoPlatformTheme.borderSubtle),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (isMobile) ...[
            Row(
              children: [
                Icon(
                  Icons.folder_open_rounded,
                  size: 15,
                  color: VideoPlatformTheme.warning,
                ),
                const SizedBox(width: 5),
                Expanded(
                  child: Text(
                    hasAny115Selected
                        ? '扫描目录 (${_selectedSources.length} 个 · ⚡115秒搜)'
                        : '扫描目录 (${_selectedSources.length} 个)',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w700,
                      color: VideoPlatformTheme.textPrimary,
                    ),
                  ),
                ),
                OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 9,
                      vertical: 4,
                    ),
                  ),
                  onPressed: _openDirectorySelectorSheet,
                  icon: const Icon(Icons.create_new_folder_outlined, size: 14),
                  label: const Text('选择目录', style: TextStyle(fontSize: 11.5)),
                ),
              ],
            ),
            const SizedBox(height: 5),
            SizedBox(
              height: 28,
              child: Align(
                alignment: Alignment.centerLeft,
                child: buildSelectedChipsStrip(),
              ),
            ),
          ] else
            Row(
              children: [
                Icon(
                  Icons.folder_open_rounded,
                  size: 16,
                  color: VideoPlatformTheme.warning,
                ),
                const SizedBox(width: 6),
                Text(
                  '指定扫描目录 (${_selectedSources.length} 个):',
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w700,
                    color: VideoPlatformTheme.textPrimary,
                  ),
                ),
                if (hasAny115Selected) ...[
                  const SizedBox(width: 6),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 7,
                      vertical: 2,
                    ),
                    decoration: BoxDecoration(
                      color: VideoPlatformTheme.accent.withValues(alpha: 0.16),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(
                        color: VideoPlatformTheme.accent.withValues(alpha: 0.5),
                      ),
                    ),
                    child: Text(
                      '⚡ 115快速接口已启用',
                      style: TextStyle(
                        fontSize: 10.5,
                        fontWeight: FontWeight.w700,
                        color: VideoPlatformTheme.accent,
                      ),
                    ),
                  ),
                ],
                const SizedBox(width: 8),
                Expanded(
                  child: SizedBox(
                    height: 32,
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: buildSelectedChipsStrip(),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                OutlinedButton.icon(
                  onPressed: _openDirectorySelectorSheet,
                  icon: const Icon(Icons.create_new_folder_outlined, size: 15),
                  label: const Text('选择指定目录', style: TextStyle(fontSize: 12)),
                ),
              ],
            ),
          if (has115Mount || _ctrl.savedMusicFolders.isNotEmpty) ...[
            const SizedBox(height: 5),
            SizedBox(
              height: 28,
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: [
                    Text(
                      '常用快选: ',
                      style: TextStyle(
                        fontSize: 11,
                        color: VideoPlatformTheme.textMuted,
                      ),
                    ),
                    if (has115Mount)
                      Padding(
                        padding: const EdgeInsets.only(right: 6),
                        child: FilterChip(
                          showCheckmark: false,
                          visualDensity: VisualDensity.compact,
                          materialTapTargetSize:
                              MaterialTapTargetSize.shrinkWrap,
                          label: const Text(
                            '⚡ 115 全盘秒搜',
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          selected: is115FullSelected,
                          onSelected: (sel) {
                            setState(() {
                              if (sel) {
                                if (!is115FullSelected) {
                                  _selectedSources.insert(0, full115Item);
                                }
                              } else {
                                _selectedSources.removeWhere(
                                  (s) =>
                                      s.sourceKind ==
                                          StorageSourceKind.cloud115 &&
                                      !s.isArchive &&
                                      (s.path.isEmpty ||
                                          s.path == '0' ||
                                          s.path == '/'),
                                );
                              }
                              _scannedAllTracks = const [];
                            });
                          },
                        ),
                      ),
                    for (final fav in _ctrl.savedMusicFolders)
                      Padding(
                        padding: const EdgeInsets.only(right: 6),
                        child: FilterChip(
                          showCheckmark: false,
                          visualDensity: VisualDensity.compact,
                          materialTapTargetSize:
                              MaterialTapTargetSize.shrinkWrap,
                          label: Text(
                            '${fav.mountName}: ${fav.title}',
                            style: const TextStyle(fontSize: 11),
                          ),
                          selected: _selectedSources.any(
                            (s) => s.uniqueKey == fav.uniqueKey,
                          ),
                          onSelected: (sel) {
                            setState(() {
                              if (sel) {
                                if (!_selectedSources.any(
                                  (s) => s.uniqueKey == fav.uniqueKey,
                                )) {
                                  _selectedSources.add(fav);
                                }
                              } else {
                                _selectedSources.removeWhere(
                                  (s) => s.uniqueKey == fav.uniqueKey,
                                );
                              }
                              _scannedAllTracks = const [];
                            });
                          },
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildKeywordSearchTabBody({required bool isMobile}) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (isMobile) ...[
          SizedBox(
            height: 38,
            child: TextField(
              controller: _keywordCtrl,
              style: const TextStyle(fontSize: 12.5),
              onChanged: (v) {
                final comp = _keywordCtrl.value.composing;
                if (comp.isValid && !comp.isCollapsed) return;
                if (!_playlistNameManuallyEdited) {
                  _newPlaylistNameCtrl.text = v.trim();
                }
              },
              onSubmitted: (_) => _runKeywordSearchInSources(),
              decoration: const InputDecoration(
                labelText: '输入指定人名 (歌手) 或关键词',
                hintText: '如：周杰伦、陈奕迅、粤语 (空格或逗号分隔)',
                floatingLabelBehavior: FloatingLabelBehavior.always,
                prefixIcon: Icon(Icons.person_search_rounded, size: 17),
                isDense: true,
              ),
            ),
          ),
          const SizedBox(height: 8),
          SizedBox(
            height: 38,
            child: TextField(
              controller: _newPlaylistNameCtrl,
              style: const TextStyle(fontSize: 12.5),
              onChanged: (_) => _playlistNameManuallyEdited = true,
              decoration: const InputDecoration(
                labelText: '新建播放列表名称',
                hintText: '默认使用查找的人名或关键词',
                floatingLabelBehavior: FloatingLabelBehavior.always,
                prefixIcon: Icon(Icons.queue_music_rounded, size: 17),
                isDense: true,
              ),
            ),
          ),
          const SizedBox(height: 6),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                ChoiceChip(
                  showCheckmark: false,
                  visualDensity: VisualDensity.compact,
                  materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  label: const Text(
                    '匹配任一词 (OR)',
                    style: TextStyle(fontSize: 11),
                  ),
                  selected: !_matchAllKeywords,
                  onSelected: (_) => setState(() => _matchAllKeywords = false),
                ),
                const SizedBox(width: 6),
                ChoiceChip(
                  showCheckmark: false,
                  visualDensity: VisualDensity.compact,
                  materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  label: const Text(
                    '同时包含 (AND)',
                    style: TextStyle(fontSize: 11),
                  ),
                  selected: _matchAllKeywords,
                  onSelected: (_) => setState(() => _matchAllKeywords = true),
                ),
                const SizedBox(width: 6),
                FilterChip(
                  showCheckmark: false,
                  visualDensity: VisualDensity.compact,
                  materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  label: const Text('含子目录', style: TextStyle(fontSize: 11)),
                  selected: _includeSubfolders,
                  onSelected:
                      (v) => setState(() {
                        _includeSubfolders = v;
                        _scannedAllTracks = const [];
                      }),
                ),
                const SizedBox(width: 6),
                FilterChip(
                  showCheckmark: false,
                  visualDensity: VisualDensity.compact,
                  materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  label: const Text('深度扫压缩包', style: TextStyle(fontSize: 11)),
                  selected: _deepScanArchives,
                  onSelected: (v) => setState(() => _deepScanArchives = v),
                ),
              ],
            ),
          ),
          const SizedBox(height: 6),
          Row(
            children: [
              Expanded(
                child: FilledButton.icon(
                  style: FilledButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 8,
                    ),
                  ),
                  onPressed:
                      _isSearchingTracks
                          ? null
                          : () => _runKeywordSearchInSources(
                            createImmediately: false,
                          ),
                  icon: const Icon(Icons.search_rounded, size: 15),
                  label: const Text(
                    '在指定目录中查找歌曲',
                    style: TextStyle(fontSize: 12),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 8,
                    ),
                  ),
                  onPressed:
                      _isSearchingTracks
                          ? null
                          : () => _runKeywordSearchInSources(
                            createImmediately: true,
                          ),
                  icon: const Icon(Icons.playlist_add_rounded, size: 15),
                  label: const Text('查找并直接建表', style: TextStyle(fontSize: 12)),
                ),
              ),
            ],
          ),
        ] else ...[
          SizedBox(
            height: 40,
            child: Row(
              children: [
                Expanded(
                  flex: 3,
                  child: TextField(
                    controller: _keywordCtrl,
                    onChanged: (v) {
                      final comp = _keywordCtrl.value.composing;
                      if (comp.isValid && !comp.isCollapsed) return;
                      if (!_playlistNameManuallyEdited) {
                        _newPlaylistNameCtrl.text = v.trim();
                      }
                    },
                    onSubmitted: (_) => _runKeywordSearchInSources(),
                    decoration: const InputDecoration(
                      labelText: '输入指定人名 (歌手) 或关键词',
                      hintText: '例如：周杰伦、陈奕迅、粤语、无损 (多个词用空格或逗号分隔)',
                      floatingLabelBehavior: FloatingLabelBehavior.always,
                      prefixIcon: Icon(Icons.person_search_rounded, size: 18),
                      isDense: true,
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  flex: 2,
                  child: TextField(
                    controller: _newPlaylistNameCtrl,
                    onChanged: (_) => _playlistNameManuallyEdited = true,
                    decoration: const InputDecoration(
                      labelText: '新建播放列表名称',
                      hintText: '默认使用查找的人名或关键词',
                      floatingLabelBehavior: FloatingLabelBehavior.always,
                      prefixIcon: Icon(Icons.queue_music_rounded, size: 18),
                      isDense: true,
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 10,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              ChoiceChip(
                showCheckmark: false,
                visualDensity: VisualDensity.compact,
                label: const Text(
                  '匹配任一关键词 (OR)',
                  style: TextStyle(fontSize: 11.5),
                ),
                selected: !_matchAllKeywords,
                onSelected: (_) => setState(() => _matchAllKeywords = false),
              ),
              ChoiceChip(
                showCheckmark: false,
                visualDensity: VisualDensity.compact,
                label: const Text(
                  '同时包含所有关键词 (AND)',
                  style: TextStyle(fontSize: 11.5),
                ),
                selected: _matchAllKeywords,
                onSelected: (_) => setState(() => _matchAllKeywords = true),
              ),
              FilterChip(
                showCheckmark: false,
                visualDensity: VisualDensity.compact,
                label: const Text('包含子目录', style: TextStyle(fontSize: 11.5)),
                selected: _includeSubfolders,
                onSelected:
                    (v) => setState(() {
                      _includeSubfolders = v;
                      _scannedAllTracks = const [];
                    }),
              ),
              FilterChip(
                showCheckmark: false,
                visualDensity: VisualDensity.compact,
                label: const Text('深度扫压缩包', style: TextStyle(fontSize: 11.5)),
                selected: _deepScanArchives,
                onSelected: (v) => setState(() => _deepScanArchives = v),
              ),
              FilledButton.icon(
                onPressed:
                    _isSearchingTracks
                        ? null
                        : () => _runKeywordSearchInSources(
                          createImmediately: false,
                        ),
                icon: const Icon(Icons.search_rounded, size: 16),
                label: const Text('在指定目录中查找歌曲'),
              ),
              OutlinedButton.icon(
                onPressed:
                    _isSearchingTracks
                        ? null
                        : () =>
                            _runKeywordSearchInSources(createImmediately: true),
                icon: const Icon(Icons.playlist_add_rounded, size: 16),
                label: const Text('查找并直接新建播放列表'),
              ),
            ],
          ),
        ],
        const SizedBox(height: 8),
        if (_isSearchingTracks && _matchedTracks.isEmpty)
          Expanded(
            child: Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  CircularProgressIndicator(color: VideoPlatformTheme.accent),
                  const SizedBox(height: 12),
                  Text(
                    _searchProgressText,
                    textAlign: TextAlign.center,
                    style: TextStyle(color: VideoPlatformTheme.textSecondary),
                  ),
                  const SizedBox(height: 10),
                  TextButton.icon(
                    onPressed: _stopKeywordSearch,
                    icon: const Icon(Icons.stop_circle_outlined, size: 16),
                    label: const Text('停止检索'),
                  ),
                ],
              ),
            ),
          )
        else if (_searchError != null && _matchedTracks.isEmpty)
          Expanded(
            child: Center(
              child: Text(
                _searchError!,
                textAlign: TextAlign.center,
                style: TextStyle(color: VideoPlatformTheme.danger),
              ),
            ),
          )
        else if (_matchedTracks.isEmpty)
          Expanded(
            child: Center(
              child: Text(
                '输入歌手人名（如“周杰伦”、“陈奕迅”）或关键词后，点击「在指定目录中查找歌曲」即可通过 115 快速接口秒搜并用找到的歌曲新建播放列表',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: isMobile ? 12 : 13,
                  color: VideoPlatformTheme.textMuted,
                ),
              ),
            ),
          )
        else
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    if (_isSearchingTracks) ...[
                      SizedBox(
                        width: 13,
                        height: 13,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: VideoPlatformTheme.accent,
                        ),
                      ),
                      const SizedBox(width: 6),
                    ],
                    Expanded(
                      child: Text(
                        _isSearchingTracks
                            ? '⚡ 已秒出 ${_matchedTracks.length} 首歌曲（正在继续检索其他目录...）'
                            : '共找到 ${_matchedTracks.length} 首匹配歌曲（已选 ${_matchedTracks.length - _uncheckedTrackKeys.length} 首 · 耗时 ${(_lastSearchElapsedMs / 1000.0).toStringAsFixed(2)}s）',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: isMobile ? 12 : 12.5,
                          fontWeight: FontWeight.w700,
                          color: VideoPlatformTheme.accent,
                        ),
                      ),
                    ),
                    if (_isSearchingTracks)
                      TextButton(
                        style: TextButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                        ),
                        onPressed: _stopKeywordSearch,
                        child: const Text('停止', style: TextStyle(fontSize: 12)),
                      )
                    else
                      IconButton(
                        visualDensity: VisualDensity.compact,
                        constraints: const BoxConstraints(
                          minWidth: 28,
                          minHeight: 28,
                        ),
                        padding: const EdgeInsets.all(4),
                        tooltip: '强制刷新重搜（忽略缓存）',
                        onPressed:
                            () => _runKeywordSearchInSources(
                              createImmediately: false,
                              forceRefresh: true,
                            ),
                        icon: Icon(
                          Icons.refresh_rounded,
                          size: 16,
                          color: VideoPlatformTheme.textSecondary,
                        ),
                      ),
                    TextButton(
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                      ),
                      onPressed:
                          () => setState(() => _uncheckedTrackKeys.clear()),
                      child: const Text('全选', style: TextStyle(fontSize: 12)),
                    ),
                    TextButton(
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                      ),
                      onPressed:
                          () => setState(() {
                            if (_uncheckedTrackKeys.length ==
                                _matchedTracks.length) {
                              _uncheckedTrackKeys.clear();
                            } else {
                              _uncheckedTrackKeys
                                ..clear()
                                ..addAll(_matchedTracks.map(_trackKey));
                            }
                          }),
                      child: const Text('反选', style: TextStyle(fontSize: 12)),
                    ),
                  ],
                ),
                Expanded(
                  child: Material(
                    color: VideoPlatformTheme.bgCard,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(8),
                      side: BorderSide(color: VideoPlatformTheme.borderSubtle),
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: ListView.separated(
                      itemCount: _matchedTrackVms.length,
                      separatorBuilder:
                          (_, __) => Divider(
                            height: 1,
                            color: VideoPlatformTheme.borderSubtle,
                          ),
                      itemBuilder: (context, idx) {
                        final vm = _matchedTrackVms[idx];
                        final checked = !_uncheckedTrackKeys.contains(vm.key);
                        return StatefulBuilder(
                          builder: (smRowCtx, setSmRowState) {
                            return Focus(
                              canRequestFocus: false,
                              onFocusChange: (_) {
                                if (smRowCtx.mounted) setSmRowState(() {});
                              },
                              child: Builder(
                                builder: (ctx) {
                                  final isFocused = Focus.of(ctx).hasFocus;
                                  return Material(
                                    color: isFocused
                                        ? VideoPlatformTheme.accent
                                            .withValues(alpha: 0.28)
                                        : Colors.transparent,
                                    shape: RoundedRectangleBorder(
                                      side: isFocused
                                          ? const BorderSide(
                                              color: Color(0xFFFFE066),
                                              width: 2.0,
                                            )
                                          : BorderSide.none,
                                    ),
                                    child: CheckboxListTile(
                                      dense: true,
                                      value: checked,
                                      activeColor: VideoPlatformTheme.accent,
                                      onChanged: (v) {
                                        setState(() {
                                          if (v == true) {
                                            _uncheckedTrackKeys.remove(vm.key);
                                          } else {
                                            _uncheckedTrackKeys.add(vm.key);
                                          }
                                        });
                                      },
                                      secondary: IconButton(
                                        visualDensity: VisualDensity.compact,
                                        tooltip: '立即试听此歌曲',
                                        onPressed: () {
                                          unawaited(
                                            _ctrl.playSearchResults(
                                              tracks: _matchedTracks,
                                              startIndex: idx,
                                              shuffle: false,
                                            ),
                                          );
                                        },
                                        icon: Icon(
                                          Icons.play_circle_outline_rounded,
                                          size: 20,
                                          color: isFocused
                                              ? const Color(0xFFFFE066)
                                              : VideoPlatformTheme.accent,
                                        ),
                                      ),
                                      title: Text(
                                        vm.title,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 13,
                                          fontWeight: isFocused
                                              ? FontWeight.w800
                                              : FontWeight.w600,
                                          color: isFocused
                                              ? Colors.white
                                              : VideoPlatformTheme.textPrimary,
                                        ),
                                      ),
                                      subtitle: Text(
                                        vm.subtitle,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 11,
                                          color: isFocused
                                              ? Colors.white70
                                              : VideoPlatformTheme.textMuted,
                                        ),
                                      ),
                                    ),
                                  );
                                },
                              ),
                            );
                          },
                        );
                      },
                    ),
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }

  Widget _buildAiCategorizeTabBody({required bool isMobile}) {
    final state = _ctrl.boundAppState;
    final hasKey =
        (state?.hasAiApiKey ?? false) ||
        _inlineAiKeyCtrl.text.trim().isNotEmpty;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // AI API Key Status / Inline Configuration Bar
        Container(
          padding: EdgeInsets.symmetric(
            horizontal: isMobile ? 10 : 12,
            vertical: isMobile ? 6 : 8,
          ),
          decoration: BoxDecoration(
            color: VideoPlatformTheme.bgCard,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(
              color:
                  hasKey
                      ? VideoPlatformTheme.accent.withValues(alpha: 0.45)
                      : VideoPlatformTheme.warning.withValues(alpha: 0.6),
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(
                    hasKey ? Icons.verified_rounded : Icons.key_rounded,
                    size: 15,
                    color:
                        hasKey
                            ? VideoPlatformTheme.success
                            : VideoPlatformTheme.warning,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      hasKey
                          ? 'AI 接口就绪：${(state?.effectiveAiProvider ?? _inlineAiProvider).toUpperCase()} · ${state?.effectiveAiModel ?? "默认"}'
                          : (isMobile
                              ? '尚未配置 AI API Key（点击右侧配置）'
                              : '尚未配置 AI API Key（可在下方直接填写，或在「设置」页中配置）'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: isMobile ? 11.5 : 12,
                        fontWeight: FontWeight.w600,
                        color:
                            hasKey
                                ? VideoPlatformTheme.textPrimary
                                : VideoPlatformTheme.warning,
                      ),
                    ),
                  ),
                  TextButton.icon(
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(horizontal: 6),
                    ),
                    onPressed:
                        () => setState(
                          () => _showInlineAiConfig = !_showInlineAiConfig,
                        ),
                    icon: Icon(
                      _showInlineAiConfig
                          ? Icons.expand_less_rounded
                          : Icons.settings_rounded,
                      size: 14,
                    ),
                    label: Text(
                      _showInlineAiConfig
                          ? '收起'
                          : (isMobile ? '配置 Key' : '设置 AI API Key'),
                      style: const TextStyle(fontSize: 11.5),
                    ),
                  ),
                ],
              ),
              if (_showInlineAiConfig) ...[
                const SizedBox(height: 6),
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      for (final item in const [
                        ('openai', 'OpenAI / 兼容'),
                        ('deepseek', 'DeepSeek'),
                        ('qwen', '通义千问'),
                        ('gemini', 'Google Gemini'),
                        ('claude', 'Claude'),
                      ])
                        Padding(
                          padding: const EdgeInsets.only(right: 6),
                          child: ChoiceChip(
                            showCheckmark: false,
                            visualDensity: VisualDensity.compact,
                            materialTapTargetSize:
                                MaterialTapTargetSize.shrinkWrap,
                            label: Text(
                              item.$2,
                              style: const TextStyle(fontSize: 11),
                            ),
                            selected: _inlineAiProvider == item.$1,
                            onSelected: (sel) {
                              if (sel) {
                                setState(() => _inlineAiProvider = item.$1);
                              }
                            },
                          ),
                        ),
                    ],
                  ),
                ),
                const SizedBox(height: 8),
                if (isMobile) ...[
                  SizedBox(
                    height: 38,
                    child: TextField(
                      controller: _inlineAiKeyCtrl,
                      style: const TextStyle(fontSize: 12),
                      decoration: const InputDecoration(
                        labelText: 'AI API Key',
                        hintText: '输入 sk-... 或 AIza...',
                        floatingLabelBehavior: FloatingLabelBehavior.always,
                        isDense: true,
                      ),
                    ),
                  ),
                  const SizedBox(height: 6),
                  SizedBox(
                    height: 36,
                    child: Row(
                      children: [
                        Expanded(
                          child: TextField(
                            controller: _inlineAiModelCtrl,
                            style: const TextStyle(fontSize: 12),
                            decoration: const InputDecoration(
                              labelText: '模型 (可选)',
                              hintText: 'gpt-4o-mini / deepseek-chat',
                              floatingLabelBehavior:
                                  FloatingLabelBehavior.always,
                              isDense: true,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        FilledButton(
                          style: FilledButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                          ),
                          onPressed: _saveInlineAiSettings,
                          child: const Text(
                            '保存 Key',
                            style: TextStyle(fontSize: 12),
                          ),
                        ),
                      ],
                    ),
                  ),
                ] else
                  SizedBox(
                    height: 40,
                    child: Row(
                      children: [
                        Expanded(
                          flex: 3,
                          child: TextField(
                            controller: _inlineAiKeyCtrl,
                            decoration: const InputDecoration(
                              labelText: 'AI API Key',
                              hintText: '输入 sk-... 或 AIza...',
                              floatingLabelBehavior:
                                  FloatingLabelBehavior.always,
                              isDense: true,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          flex: 2,
                          child: TextField(
                            controller: _inlineAiModelCtrl,
                            decoration: const InputDecoration(
                              labelText: '模型 (可选)',
                              hintText: 'gpt-4o-mini / deepseek-chat',
                              floatingLabelBehavior:
                                  FloatingLabelBehavior.always,
                              isDense: true,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        FilledButton(
                          onPressed: _saveInlineAiSettings,
                          child: const Text('保存 Key'),
                        ),
                      ],
                    ),
                  ),
              ],
            ],
          ),
        ),
        const SizedBox(height: 6),
        // Classification Dimension Chips
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(
            children: [
              Text(
                '分类方式: ',
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w700,
                  color: VideoPlatformTheme.textSecondary,
                ),
              ),
              for (final dim in const [
                ('auto', 'AI 综合智能归类'),
                ('artist', '按歌手 / 艺术家'),
                ('genre', '按曲风 / 流派'),
                ('mood', '按心情 / 场景'),
                ('language', '按语种 / 地区'),
                ('era', '按年代 / 时期'),
              ])
                Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: ChoiceChip(
                    showCheckmark: false,
                    visualDensity: VisualDensity.compact,
                    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    label: Text(dim.$2, style: const TextStyle(fontSize: 11)),
                    selected: _aiDimension == dim.$1,
                    onSelected: (sel) {
                      if (sel) setState(() => _aiDimension = dim.$1);
                    },
                  ),
                ),
            ],
          ),
        ),
        const SizedBox(height: 6),
        if (isMobile) ...[
          SizedBox(
            height: 38,
            child: TextField(
              controller: _aiCustomInstructionCtrl,
              style: const TextStyle(fontSize: 12),
              decoration: const InputDecoration(
                labelText: '自定义分类要求 (可选)',
                hintText: '如：按粤语怀旧、周杰伦精选、开车快歌分类',
                floatingLabelBehavior: FloatingLabelBehavior.always,
                isDense: true,
              ),
            ),
          ),
          const SizedBox(height: 6),
          Row(
            children: [
              Expanded(
                child: FilledButton.icon(
                  style: FilledButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 8,
                    ),
                  ),
                  onPressed:
                      _isAnalyzingAi
                          ? null
                          : () =>
                              _runAiDirectoryAnalysis(createImmediately: false),
                  icon: const Icon(Icons.auto_awesome_rounded, size: 15),
                  label: const Text(
                    'AI 分析目录并预览分类',
                    style: TextStyle(fontSize: 11.5),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 8,
                    ),
                  ),
                  onPressed:
                      _isAnalyzingAi
                          ? null
                          : () =>
                              _runAiDirectoryAnalysis(createImmediately: true),
                  icon: const Icon(Icons.playlist_add_check_rounded, size: 15),
                  label: const Text(
                    'AI 分析并直接生成列表',
                    style: TextStyle(fontSize: 11.5),
                  ),
                ),
              ),
            ],
          ),
        ] else
          SizedBox(
            height: 40,
            child: Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _aiCustomInstructionCtrl,
                    decoration: const InputDecoration(
                      labelText: '自定义分类要求 (可选)',
                      hintText: '例如：帮我按粤语怀旧、周杰伦精选、适合开车听的快歌分成三类',
                      floatingLabelBehavior: FloatingLabelBehavior.always,
                      isDense: true,
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                FilledButton.icon(
                  onPressed:
                      _isAnalyzingAi
                          ? null
                          : () =>
                              _runAiDirectoryAnalysis(createImmediately: false),
                  icon: const Icon(Icons.auto_awesome_rounded, size: 16),
                  label: const Text('AI 分析目录并预览分类'),
                ),
                const SizedBox(width: 8),
                OutlinedButton.icon(
                  onPressed:
                      _isAnalyzingAi
                          ? null
                          : () =>
                              _runAiDirectoryAnalysis(createImmediately: true),
                  icon: const Icon(Icons.playlist_add_check_rounded, size: 16),
                  label: const Text('AI 分析并直接生成列表'),
                ),
              ],
            ),
          ),
        const SizedBox(height: 8),
        if (_isAnalyzingAi)
          Expanded(
            child: Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  CircularProgressIndicator(color: VideoPlatformTheme.accent),
                  const SizedBox(height: 12),
                  Text(
                    _aiProgressText,
                    textAlign: TextAlign.center,
                    style: TextStyle(color: VideoPlatformTheme.textSecondary),
                  ),
                ],
              ),
            ),
          )
        else if (_aiError != null)
          Expanded(
            child: Center(
              child: Text(
                _aiError!,
                textAlign: TextAlign.center,
                style: TextStyle(color: VideoPlatformTheme.danger),
              ),
            ),
          )
        else if (_aiDrafts.isEmpty)
          Expanded(
            child: Center(
              child: Text(
                '选择分类方式后，点击「AI 分析目录并预览分类」，AI 将自动扫描指定目录中的全部歌曲并按分类生成多个播放列表',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: isMobile ? 12 : 13,
                  color: VideoPlatformTheme.textMuted,
                ),
              ),
            ),
          )
        else
          Expanded(
            child: ListView.separated(
              itemCount: _aiDrafts.length,
              separatorBuilder: (_, __) => const SizedBox(height: 8),
              itemBuilder: (context, idx) {
                final draft = _aiDrafts[idx];
                final checked = _selectedAiDraftIndices.contains(idx);
                final previewNames = draft.tracks
                    .take(6)
                    .map(
                      (t) => CloudMusicController.parseTrackMetadata(t).title,
                    )
                    .join('、');

                return StatefulBuilder(
                  builder: (aiRowCtx, setAiRowState) {
                    return Focus(
                      canRequestFocus: false,
                      onFocusChange: (_) {
                        if (aiRowCtx.mounted) setAiRowState(() {});
                      },
                      child: Builder(
                        builder: (ctx) {
                          final isFocused = Focus.of(ctx).hasFocus;
                          return Material(
                            color: isFocused
                                ? VideoPlatformTheme.accent
                                    .withValues(alpha: 0.24)
                                : VideoPlatformTheme.bgCard,
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(10),
                              side: BorderSide(
                                color: isFocused
                                    ? const Color(0xFFFFE066)
                                    : (checked
                                        ? VideoPlatformTheme.accent
                                        : VideoPlatformTheme.borderSubtle),
                                width: isFocused ? 2.2 : 1.0,
                              ),
                            ),
                            clipBehavior: Clip.antiAlias,
                            child: CheckboxListTile(
                              dense: isMobile,
                              value: checked,
                              activeColor: VideoPlatformTheme.accent,
                              onChanged: (v) {
                                setState(() {
                                  if (v == true) {
                                    _selectedAiDraftIndices.add(idx);
                                  } else {
                                    _selectedAiDraftIndices.remove(idx);
                                  }
                                });
                              },
                              title: Row(
                                children: [
                                  Icon(
                                    Icons.queue_music_rounded,
                                    size: 16,
                                    color: isFocused
                                        ? const Color(0xFFFFE066)
                                        : VideoPlatformTheme.accent,
                                  ),
                                  const SizedBox(width: 6),
                                  Expanded(
                                    child: Text(
                                      draft.name,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: isMobile ? 13 : 14,
                                        fontWeight: FontWeight.w700,
                                        color: isFocused
                                            ? Colors.white
                                            : VideoPlatformTheme.textPrimary,
                                      ),
                                    ),
                                  ),
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 8,
                                      vertical: 2,
                                    ),
                                    decoration: BoxDecoration(
                                      color: VideoPlatformTheme.accent
                                          .withValues(alpha: 0.16),
                                      borderRadius: BorderRadius.circular(10),
                                    ),
                                    child: Text(
                                      '${draft.tracks.length} 首',
                                      style: TextStyle(
                                        fontSize: 11,
                                        fontWeight: FontWeight.w700,
                                        color: isFocused
                                            ? const Color(0xFFFFE066)
                                            : VideoPlatformTheme.accent,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                              subtitle: Padding(
                                padding: const EdgeInsets.only(top: 4),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    if (draft.description.isNotEmpty)
                                      Text(
                                        draft.description,
                                        style: TextStyle(
                                          fontSize: 11.5,
                                          color: isFocused
                                              ? Colors.white70
                                              : VideoPlatformTheme
                                                  .textSecondary,
                                        ),
                                      ),
                                    const SizedBox(height: 2),
                                    Text(
                                      '包含曲目：$previewNames${draft.tracks.length > 6 ? " 等 ${draft.tracks.length} 首" : ""}',
                                      maxLines: 2,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 11,
                                        color: isFocused
                                            ? Colors.white70
                                            : VideoPlatformTheme.textMuted,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          );
                        },
                      ),
                    );
                  },
                );
              },
            ),
          ),
      ],
    );
  }
}

class _SmartPlaylistDirectoryPickerDialog extends StatefulWidget {
  final CloudMusicController controller;
  final List<SavedMusicFolderItem> initialSelected;

  const _SmartPlaylistDirectoryPickerDialog({
    required this.controller,
    required this.initialSelected,
  });

  @override
  State<_SmartPlaylistDirectoryPickerDialog> createState() =>
      _SmartPlaylistDirectoryPickerDialogState();
}

class _SmartPlaylistDirectoryPickerDialogState
    extends State<_SmartPlaylistDirectoryPickerDialog> {
  StorageMount? _activeMount;
  String _currentPath = '/';
  String _currentTitle = '根目录';
  final List<({String path, String title})> _breadcrumbs = [];
  List<FileEntry> _entries = const [];
  List<FileEntry>? _searchedEntries;
  final TextEditingController _dirSearchCtrl = TextEditingController();
  bool _isLoading = false;
  bool _isSearchingDir = false;
  String? _error;
  late final List<SavedMusicFolderItem> _selected;

  @override
  void initState() {
    super.initState();
    _selected = List<SavedMusicFolderItem>.from(widget.initialSelected);
    if (widget.controller.availableMounts.isNotEmpty) {
      final mounts = widget.controller.availableMounts;
      final preferred =
          _selected.isNotEmpty
              ? (mounts
                      .where((m) => m.id == _selected.first.mountId)
                      .firstOrNull ??
                  mounts.first)
              : (Local115DirectService.instance.hasLocalCookie
                  ? (mounts
                          .where((m) => m.kind == StorageSourceKind.cloud115)
                          .firstOrNull ??
                      mounts.first)
                  : mounts.first);
      _selectMount(preferred);
    }
  }

  @override
  void dispose() {
    _dirSearchCtrl.dispose();
    super.dispose();
  }

  Future<void> _runFastFolderSearch() async {
    final mount = _activeMount;
    final kw = _dirSearchCtrl.text.trim();
    if (mount == null) return;
    if (kw.isEmpty) {
      setState(() {
        _searchedEntries = null;
        _isSearchingDir = false;
      });
      return;
    }

    setState(() {
      _isSearchingDir = true;
      _error = null;
    });
    try {
      List<FileEntry> hits = const [];
      if (mount.kind == StorageSourceKind.cloud115 &&
          widget.controller.customDirectoryLister == null) {
        final cid =
            (_currentPath.isEmpty || _currentPath == '/') ? '0' : _currentPath;
        hits = await Local115DirectService.instance.search115Files(
          keyword: kw,
          cid: cid,
          mountId: mount.id,
          fileType: 0,
          showFolders: true,
          maxPages: 2,
          fallbackServerApi: widget.controller.boundAppState?.api,
        );
      } else if (mount.kind == StorageSourceKind.alist &&
          widget.controller.customDirectoryLister == null) {
        hits =
            await RemoteStorageService.instance.searchAlistFiles(
              mount,
              keyword: kw,
              parentPath: _currentPath,
              maxPages: 2,
            ) ??
            const [];
      } else {
        final lowerKw = kw.toLowerCase();
        hits =
            _entries
                .where((e) => e.name.toLowerCase().contains(lowerKw))
                .toList();
      }
      if (!mounted) return;
      final filtered =
          hits.where((e) => e.isDir || e.isStreamableMusicArchive).toList()
            ..sort((a, b) {
              if (a.isDir != b.isDir) return a.isDir ? -1 : 1;
              return a.name.toLowerCase().compareTo(b.name.toLowerCase());
            });
      setState(() {
        _searchedEntries = filtered;
        _isSearchingDir = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = '$e';
        _isSearchingDir = false;
      });
    }
  }

  Future<void> _selectMount(StorageMount mount) async {
    final defaultRoot = switch (mount.kind) {
      StorageSourceKind.server => '',
      StorageSourceKind.cloud115 => '0',
      _ => mount.rootPath,
    };
    _dirSearchCtrl.clear();
    setState(() {
      _activeMount = mount;
      _currentPath = defaultRoot;
      _currentTitle = mount.name;
      _searchedEntries = null;
      _breadcrumbs
        ..clear()
        ..add((path: defaultRoot, title: mount.name));
    });
    await _loadDir(defaultRoot, title: mount.name, pushCrumb: false);
  }

  Future<void> _loadDir(
    String path, {
    required String title,
    bool pushCrumb = true,
  }) async {
    final mount = _activeMount;
    if (mount == null) return;
    _dirSearchCtrl.clear();
    setState(() {
      _isLoading = true;
      _error = null;
      _searchedEntries = null;
      _currentPath = path;
      _currentTitle = title;
      if (pushCrumb) {
        final idx = _breadcrumbs.indexWhere((b) => b.path == path);
        if (idx >= 0) {
          _breadcrumbs.removeRange(idx + 1, _breadcrumbs.length);
        } else {
          _breadcrumbs.add((path: path, title: title));
        }
      }
    });
    try {
      final list = await widget.controller.listDirectoryForMount(mount, path);
      if (!mounted) return;
      final filtered =
          list.where((e) => e.isDir || e.isStreamableMusicArchive).toList()
            ..sort((a, b) {
              if (a.isDir != b.isDir) return a.isDir ? -1 : 1;
              return a.name.toLowerCase().compareTo(b.name.toLowerCase());
            });
      setState(() {
        _entries = filtered;
        _isLoading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = '$e';
        _isLoading = false;
      });
    }
  }

  bool _stepBackFolderIfPossible() {
    if (_breadcrumbs.length >= 2) {
      final prev = _breadcrumbs[_breadcrumbs.length - 2];
      _loadDir(prev.path, title: prev.title);
      return true;
    }
    return false;
  }

  SavedMusicFolderItem _currentDirItem() {
    final m = _activeMount!;
    return SavedMusicFolderItem(
      mountId: m.id,
      mountName: m.name,
      sourceKind: m.kind,
      path: _currentPath,
      title: _currentTitle.isEmpty ? m.name : _currentTitle,
    );
  }

  bool _isItemSelected(SavedMusicFolderItem item) {
    return _selected.any((s) => s.uniqueKey == item.uniqueKey);
  }

  void _toggleItem(SavedMusicFolderItem item) {
    setState(() {
      final idx = _selected.indexWhere((s) => s.uniqueKey == item.uniqueKey);
      if (idx >= 0) {
        _selected.removeAt(idx);
      } else {
        _selected.add(item);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final mounts = widget.controller.availableMounts;
    final activeMount = _activeMount;
    final screenSize = MediaQuery.sizeOf(context);
    final isMobile = screenSize.width < 680;
    final currentDirChecked =
        activeMount != null && _isItemSelected(_currentDirItem());

    return PopScope(
      canPop: _breadcrumbs.length <= 1,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (!_stepBackFolderIfPossible()) {
          Navigator.of(context).pop();
        }
      },
      child: Focus(
        canRequestFocus: false,
        onKeyEvent: (node, event) {
          if (event is KeyDownEvent &&
              (event.logicalKey == LogicalKeyboardKey.goBack ||
                  event.logicalKey == LogicalKeyboardKey.escape ||
                  event.logicalKey == LogicalKeyboardKey.browserBack)) {
            if (_stepBackFolderIfPossible()) {
              return KeyEventResult.handled;
            }
          }
          return KeyEventResult.ignored;
        },
        child: AlertDialog(
          backgroundColor: VideoPlatformTheme.bgElevated,
          insetPadding: EdgeInsets.symmetric(
            horizontal: isMobile ? 10 : 24,
            vertical: isMobile ? 14 : 24,
          ),
          titlePadding: EdgeInsets.fromLTRB(
            isMobile ? 14 : 20,
            isMobile ? 12 : 16,
            isMobile ? 10 : 14,
            6,
          ),
          contentPadding: EdgeInsets.fromLTRB(
            isMobile ? 12 : 20,
            6,
            isMobile ? 12 : 20,
            10,
          ),
          title: Row(
            children: [
              Icon(
                Icons.create_new_folder_rounded,
                size: isMobile ? 19 : 21,
                color: VideoPlatformTheme.accent,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '选择要扫描或 AI 分析的音乐目录',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: isMobile ? 14.5 : 16,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              if (_selected.isNotEmpty)
                Container(
                  margin: const EdgeInsets.only(right: 6),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 3,
                  ),
                  decoration: BoxDecoration(
                    color: VideoPlatformTheme.accent.withValues(alpha: 0.18),
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(
                      color: VideoPlatformTheme.accent.withValues(alpha: 0.5),
                    ),
                  ),
                  child: Text(
                    '已选 ${_selected.length} 项',
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w700,
                      color: VideoPlatformTheme.accent,
                    ),
                  ),
                ),
            ],
          ),
          content: SizedBox(
            width: isMobile ? screenSize.width : 660,
            height: (screenSize.height * 0.62).clamp(280.0, 440.0),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // 1. Fixed-size Mount Switcher Tabs (No ChoiceChip resize jitter on focus)
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      for (final m in mounts)
                        Padding(
                          padding: const EdgeInsets.only(right: 8),
                          child: StatefulBuilder(
                            builder: (mCtx, setMState) {
                              final isSelected = activeMount?.id == m.id;
                              return TvInkWell(
                                borderRadius: BorderRadius.circular(16),
                                onFocusChange: (_) {
                                  if (mCtx.mounted) setMState(() {});
                                },
                                onTap: () => _selectMount(m),
                                child: Builder(
                                  builder: (ctx) {
                                    final isFocused =
                                        Focus.of(ctx).hasPrimaryFocus;
                                    return Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 12,
                                        vertical: 6,
                                      ),
                                      decoration: BoxDecoration(
                                        color:
                                            isSelected
                                                ? (isFocused
                                                    ? VideoPlatformTheme
                                                        .accentHover
                                                    : VideoPlatformTheme.accent)
                                                : (isFocused
                                                    ? VideoPlatformTheme.accent
                                                        .withValues(alpha: 0.32)
                                                    : VideoPlatformTheme
                                                        .bgCard),
                                        borderRadius: BorderRadius.circular(16),
                                        border: Border.all(
                                          color:
                                              isFocused
                                                  ? const Color(0xFFFFE066)
                                                  : (isSelected
                                                      ? VideoPlatformTheme
                                                          .accent
                                                      : VideoPlatformTheme
                                                          .borderSubtle),
                                          width: 1.5,
                                        ),
                                      ),
                                      child: Text(
                                        m.name,
                                        style: TextStyle(
                                          fontSize: isMobile ? 11.5 : 12.5,
                                          fontWeight: FontWeight.w700,
                                          color:
                                              (isSelected || isFocused)
                                                  ? Colors.white
                                                  : VideoPlatformTheme
                                                      .textPrimary,
                                        ),
                                      ),
                                    );
                                  },
                                ),
                              );
                            },
                          ),
                        ),
                    ],
                  ),
                ),
                const SizedBox(height: 8),
                // 2. Fixed-height Location Bar (Always keeps "上级" button slot so layout never jumps)
                if (activeMount != null)
                  SizedBox(
                    height: 34,
                    child: Row(
                      children: [
                        StatefulBuilder(
                          builder: (upCtx, setUpState) {
                            final canGoUp = _breadcrumbs.length >= 2;
                            return TvInkWell(
                              borderRadius: BorderRadius.circular(6),
                              onFocusChange: (_) {
                                if (upCtx.mounted) setUpState(() {});
                              },
                              onTap: canGoUp ? _stepBackFolderIfPossible : null,
                              child: Builder(
                                builder: (ctx) {
                                  final isFocused =
                                      Focus.of(ctx).hasPrimaryFocus;
                                  return Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 8,
                                      vertical: 5,
                                    ),
                                    decoration: BoxDecoration(
                                      color:
                                          isFocused
                                              ? VideoPlatformTheme.accent
                                              : VideoPlatformTheme.bgCard,
                                      borderRadius: BorderRadius.circular(6),
                                      border: Border.all(
                                        color:
                                            isFocused
                                                ? const Color(0xFFFFE066)
                                                : VideoPlatformTheme
                                                    .borderSubtle,
                                        width: 1.5,
                                      ),
                                    ),
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Icon(
                                          Icons.arrow_back_rounded,
                                          size: 13,
                                          color:
                                              isFocused
                                                  ? Colors.white
                                                  : (canGoUp
                                                      ? VideoPlatformTheme
                                                          .textPrimary
                                                      : VideoPlatformTheme
                                                          .textMuted),
                                        ),
                                        const SizedBox(width: 3),
                                        Text(
                                          '上级',
                                          style: TextStyle(
                                            fontSize: 11.5,
                                            fontWeight: FontWeight.w600,
                                            color:
                                                isFocused
                                                    ? Colors.white
                                                    : (canGoUp
                                                        ? VideoPlatformTheme
                                                            .textPrimary
                                                        : VideoPlatformTheme
                                                            .textMuted),
                                          ),
                                        ),
                                      ],
                                    ),
                                  );
                                },
                              ),
                            );
                          },
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            '位置：${_breadcrumbs.map((b) => b.title).join(" / ")}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11.5,
                              color: VideoPlatformTheme.textSecondary,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        StatefulBuilder(
                          builder: (curCtx, setCurState) {
                            return TvInkWell(
                              borderRadius: BorderRadius.circular(8),
                              onFocusChange: (_) {
                                if (curCtx.mounted) setCurState(() {});
                              },
                              onTap: () => _toggleItem(_currentDirItem()),
                              child: Builder(
                                builder: (ctx) {
                                  final isFocused =
                                      Focus.of(ctx).hasPrimaryFocus;
                                  return Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 10,
                                      vertical: 5,
                                    ),
                                    decoration: BoxDecoration(
                                      color:
                                          isFocused
                                              ? VideoPlatformTheme.accent
                                              : (currentDirChecked
                                                  ? VideoPlatformTheme.accent
                                                      .withValues(alpha: 0.22)
                                                  : VideoPlatformTheme.bgCard),
                                      borderRadius: BorderRadius.circular(8),
                                      border: Border.all(
                                        color:
                                            isFocused
                                                ? const Color(0xFFFFE066)
                                                : (currentDirChecked
                                                    ? VideoPlatformTheme.accent
                                                    : VideoPlatformTheme
                                                        .borderStrong),
                                        width: 1.5,
                                      ),
                                    ),
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Icon(
                                          currentDirChecked
                                              ? Icons.check_box_rounded
                                              : Icons.add_box_outlined,
                                          size: 15,
                                          color:
                                              isFocused
                                                  ? Colors.white
                                                  : (currentDirChecked
                                                      ? VideoPlatformTheme
                                                          .accent
                                                      : VideoPlatformTheme
                                                          .textPrimary),
                                        ),
                                        const SizedBox(width: 4),
                                        Text(
                                          currentDirChecked
                                              ? (isMobile ? '已选当前' : '已勾选当前目录')
                                              : (isMobile ? '选此目录' : '勾选当前目录'),
                                          style: TextStyle(
                                            fontSize: 11.5,
                                            fontWeight: FontWeight.w700,
                                            color:
                                                isFocused
                                                    ? Colors.white
                                                    : (currentDirChecked
                                                        ? VideoPlatformTheme
                                                            .accent
                                                        : VideoPlatformTheme
                                                            .textPrimary),
                                          ),
                                        ),
                                      ],
                                    ),
                                  );
                                },
                              ),
                            );
                          },
                        ),
                      ],
                    ),
                  ),
                if (activeMount != null &&
                    (activeMount.kind == StorageSourceKind.cloud115 ||
                        activeMount.kind == StorageSourceKind.alist)) ...[
                  const SizedBox(height: 6),
                  SizedBox(
                    height: 34,
                    child: Row(
                      children: [
                        Expanded(
                          child: TextField(
                            controller: _dirSearchCtrl,
                            style: const TextStyle(fontSize: 12),
                            onSubmitted: (_) => _runFastFolderSearch(),
                            decoration: InputDecoration(
                              hintText:
                                  activeMount.kind == StorageSourceKind.cloud115
                                      ? '⚡ 输入目录名，用 115 快速接口秒搜深层文件夹...'
                                      : '⚡ 输入目录名，通过 AList 索引快速定位文件夹...',
                              prefixIcon: Icon(
                                Icons.bolt_rounded,
                                size: 16,
                                color: VideoPlatformTheme.accent,
                              ),
                              suffixIcon:
                                  _searchedEntries != null
                                      ? IconButton(
                                        padding: EdgeInsets.zero,
                                        visualDensity: VisualDensity.compact,
                                        tooltip: '清除搜索返回目录列表',
                                        onPressed: () {
                                          _dirSearchCtrl.clear();
                                          setState(
                                            () => _searchedEntries = null,
                                          );
                                        },
                                        icon: const Icon(
                                          Icons.close_rounded,
                                          size: 15,
                                        ),
                                      )
                                      : null,
                              isDense: true,
                              contentPadding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 6,
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        FilledButton.tonalIcon(
                          style: FilledButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 6,
                            ),
                          ),
                          onPressed:
                              _isSearchingDir ? null : _runFastFolderSearch,
                          icon: const Icon(Icons.search_rounded, size: 15),
                          label: const Text(
                            '秒搜目录',
                            style: TextStyle(fontSize: 11.5),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
                const SizedBox(height: 8),
                // 3. Directory List with independently focusable "进入目录" and "勾选目录" actions
                Expanded(
                  child: Builder(
                    builder: (context) {
                      final activeEntries = _searchedEntries ?? _entries;
                      return Material(
                        color: VideoPlatformTheme.bgCard,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(8),
                          side: BorderSide(
                            color: VideoPlatformTheme.borderSubtle,
                          ),
                        ),
                        clipBehavior: Clip.antiAlias,
                        child:
                            (_isLoading || _isSearchingDir)
                                ? const Center(
                                  child: CircularProgressIndicator(),
                                )
                                : (_error != null
                                    ? Center(
                                      child: Padding(
                                        padding: const EdgeInsets.all(16),
                                        child: Column(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            Text(
                                              '加载目录失败：$_error',
                                              textAlign: TextAlign.center,
                                              style: TextStyle(
                                                fontSize: 12.5,
                                                color:
                                                    VideoPlatformTheme.danger,
                                              ),
                                            ),
                                            const SizedBox(height: 12),
                                            Row(
                                              mainAxisSize: MainAxisSize.min,
                                              children: [
                                                if (activeMount?.kind ==
                                                    StorageSourceKind
                                                        .cloud115) ...[
                                                  FilledButton.icon(
                                                    onPressed: () async {
                                                      final ok =
                                                          await show115QuickLoginDialog(
                                                            context: context,
                                                            api:
                                                                widget
                                                                    .controller
                                                                    .boundAppState
                                                                    ?.api,
                                                          );
                                                      if (ok && mounted) {
                                                        await _loadDir(
                                                          _currentPath.isEmpty
                                                              ? '0'
                                                              : _currentPath,
                                                          title: _currentTitle,
                                                          pushCrumb: false,
                                                        );
                                                      }
                                                    },
                                                    icon: const Icon(
                                                      Icons
                                                          .qr_code_scanner_rounded,
                                                      size: 16,
                                                    ),
                                                    label: const Text(
                                                      '立即扫码登录 115 网盘',
                                                    ),
                                                  ),
                                                  const SizedBox(width: 8),
                                                ],
                                                OutlinedButton.icon(
                                                  onPressed:
                                                      () => _loadDir(
                                                        _currentPath,
                                                        title: _currentTitle,
                                                        pushCrumb: false,
                                                      ),
                                                  icon: const Icon(
                                                    Icons.refresh_rounded,
                                                    size: 16,
                                                  ),
                                                  label: const Text('重试'),
                                                ),
                                              ],
                                            ),
                                          ],
                                        ),
                                      ),
                                    )
                                    : (activeEntries.isEmpty
                                        ? Center(
                                          child: Text(
                                            _searchedEntries != null
                                                ? '未找到匹配「${_dirSearchCtrl.text.trim()}」的子目录（可清除搜索词返回目录列表）'
                                                : '当前目录下暂无子文件夹（可直接点击右上角「勾选当前目录」或底部「确定选择」）',
                                            textAlign: TextAlign.center,
                                            style: TextStyle(
                                              fontSize: 12.5,
                                              color:
                                                  VideoPlatformTheme.textMuted,
                                            ),
                                          ),
                                        )
                                        : ListView.separated(
                                          padding: const EdgeInsets.all(6),
                                          itemCount: activeEntries.length,
                                          separatorBuilder:
                                              (_, __) => Divider(
                                                height: 1,
                                                color:
                                                    VideoPlatformTheme
                                                        .borderSubtle,
                                              ),
                                          itemBuilder: (context, idx) {
                                            final e = activeEntries[idx];
                                            final item = SavedMusicFolderItem(
                                              mountId: activeMount!.id,
                                              mountName: activeMount.name,
                                              sourceKind: activeMount.kind,
                                              path: e.path,
                                              title: e.name,
                                              isArchive:
                                                  e.isStreamableMusicArchive,
                                              size: e.size,
                                              pickcode115: e.pickcode115,
                                            );
                                            final checked = _isItemSelected(
                                              item,
                                            );
                                            return Padding(
                                              padding:
                                                  const EdgeInsets.symmetric(
                                                    vertical: 2,
                                                  ),
                                              child: Row(
                                                children: [
                                                  // Left Action: Enter Folder (or Toggle Archive)
                                                  Expanded(
                                                    child: StatefulBuilder(
                                                      builder: (
                                                        rowCtx,
                                                        setRowState,
                                                      ) {
                                                        return TvInkWell(
                                                          autofocus: idx == 0,
                                                          borderRadius:
                                                              BorderRadius.circular(
                                                                8,
                                                              ),
                                                          onFocusChange: (_) {
                                                            if (rowCtx
                                                                .mounted) {
                                                              setRowState(
                                                                () {},
                                                              );
                                                            }
                                                          },
                                                          onTap:
                                                              e.isDir
                                                                  ? () => _loadDir(
                                                                    e.path,
                                                                    title:
                                                                        e.name,
                                                                  )
                                                                  : () =>
                                                                      _toggleItem(
                                                                        item,
                                                                      ),
                                                          child: Builder(
                                                            builder: (ctx) {
                                                              final isFocused =
                                                                  Focus.of(
                                                                    ctx,
                                                                  ).hasPrimaryFocus;
                                                              return Container(
                                                                padding:
                                                                    const EdgeInsets.symmetric(
                                                                      horizontal:
                                                                          10,
                                                                      vertical:
                                                                          8,
                                                                    ),
                                                                decoration: BoxDecoration(
                                                                  color:
                                                                      isFocused
                                                                          ? VideoPlatformTheme.accent.withValues(
                                                                            alpha:
                                                                                0.24,
                                                                          )
                                                                          : (checked
                                                                              ? VideoPlatformTheme.accent.withValues(
                                                                                alpha:
                                                                                    0.12,
                                                                              )
                                                                              : Colors.transparent),
                                                                  borderRadius:
                                                                      BorderRadius.circular(
                                                                        8,
                                                                      ),
                                                                  border: Border.all(
                                                                    color:
                                                                        isFocused
                                                                            ? const Color(
                                                                              0xFFFFE066,
                                                                            )
                                                                            : (checked
                                                                                ? VideoPlatformTheme.accent.withValues(
                                                                                  alpha:
                                                                                      0.5,
                                                                                )
                                                                                : Colors.transparent),
                                                                    width: 1.5,
                                                                  ),
                                                                ),
                                                                child: Row(
                                                                  children: [
                                                                    Icon(
                                                                      e.isDir
                                                                          ? Icons
                                                                              .folder_rounded
                                                                          : Icons
                                                                              .folder_zip_rounded,
                                                                      color:
                                                                          VideoPlatformTheme
                                                                              .warning,
                                                                      size: 20,
                                                                    ),
                                                                    const SizedBox(
                                                                      width: 10,
                                                                    ),
                                                                    Expanded(
                                                                      child: Column(
                                                                        crossAxisAlignment:
                                                                            CrossAxisAlignment.start,
                                                                        mainAxisSize:
                                                                            MainAxisSize.min,
                                                                        children: [
                                                                          Text(
                                                                            e.name,
                                                                            maxLines:
                                                                                1,
                                                                            overflow:
                                                                                TextOverflow.ellipsis,
                                                                            style: TextStyle(
                                                                              fontSize:
                                                                                  13,
                                                                              fontWeight:
                                                                                  FontWeight.w600,
                                                                              color:
                                                                                  isFocused
                                                                                      ? Colors.white
                                                                                      : VideoPlatformTheme.textPrimary,
                                                                            ),
                                                                          ),
                                                                          if (e
                                                                              .isDir)
                                                                            Text(
                                                                              '点击进入子目录 · 右侧按钮可直接勾选此目录',
                                                                              maxLines:
                                                                                  1,
                                                                              overflow:
                                                                                  TextOverflow.ellipsis,
                                                                              style: TextStyle(
                                                                                fontSize:
                                                                                    10.5,
                                                                                color:
                                                                                    isFocused
                                                                                        ? Colors.white70
                                                                                        : VideoPlatformTheme.textMuted,
                                                                              ),
                                                                            ),
                                                                        ],
                                                                      ),
                                                                    ),
                                                                    if (e.isDir)
                                                                      Icon(
                                                                        Icons
                                                                            .chevron_right_rounded,
                                                                        size:
                                                                            18,
                                                                        color:
                                                                            isFocused
                                                                                ? Colors.white
                                                                                : VideoPlatformTheme.textMuted,
                                                                      ),
                                                                  ],
                                                                ),
                                                              );
                                                            },
                                                          ),
                                                        );
                                                      },
                                                    ),
                                                  ),
                                                  const SizedBox(width: 8),
                                                  // Right Action: Dedicated Focusable & Clickable Check/Uncheck Button
                                                  StatefulBuilder(
                                                    builder: (
                                                      chkCtx,
                                                      setChkState,
                                                    ) {
                                                      return TvInkWell(
                                                        borderRadius:
                                                            BorderRadius.circular(
                                                              8,
                                                            ),
                                                        onFocusChange: (_) {
                                                          if (chkCtx.mounted) {
                                                            setChkState(() {});
                                                          }
                                                        },
                                                        onTap:
                                                            () => _toggleItem(
                                                              item,
                                                            ),
                                                        child: Builder(
                                                          builder: (ctx) {
                                                            final isFocused =
                                                                Focus.of(
                                                                  ctx,
                                                                ).hasPrimaryFocus;
                                                            return Container(
                                                              padding:
                                                                  const EdgeInsets.symmetric(
                                                                    horizontal:
                                                                        10,
                                                                    vertical: 8,
                                                                  ),
                                                              decoration: BoxDecoration(
                                                                color:
                                                                    isFocused
                                                                        ? VideoPlatformTheme
                                                                            .accent
                                                                        : (checked
                                                                            ? VideoPlatformTheme.accent.withValues(
                                                                              alpha:
                                                                                  0.22,
                                                                            )
                                                                            : VideoPlatformTheme.bgElevated),
                                                                borderRadius:
                                                                    BorderRadius.circular(
                                                                      8,
                                                                    ),
                                                                border: Border.all(
                                                                  color:
                                                                      isFocused
                                                                          ? const Color(
                                                                            0xFFFFE066,
                                                                          )
                                                                          : (checked
                                                                              ? VideoPlatformTheme.accent
                                                                              : VideoPlatformTheme.borderStrong),
                                                                  width: 1.5,
                                                                ),
                                                              ),
                                                              child: Row(
                                                                mainAxisSize:
                                                                    MainAxisSize
                                                                        .min,
                                                                children: [
                                                                  Icon(
                                                                    checked
                                                                        ? Icons
                                                                            .check_box_rounded
                                                                        : Icons
                                                                            .check_box_outline_blank_rounded,
                                                                    size: 17,
                                                                    color:
                                                                        isFocused
                                                                            ? Colors.white
                                                                            : (checked
                                                                                ? VideoPlatformTheme.accent
                                                                                : VideoPlatformTheme.textSecondary),
                                                                  ),
                                                                  const SizedBox(
                                                                    width: 4,
                                                                  ),
                                                                  Text(
                                                                    checked
                                                                        ? '已勾选'
                                                                        : '勾选目录',
                                                                    style: TextStyle(
                                                                      fontSize:
                                                                          12,
                                                                      fontWeight:
                                                                          FontWeight
                                                                              .w700,
                                                                      color:
                                                                          isFocused
                                                                              ? Colors.white
                                                                              : (checked
                                                                                  ? VideoPlatformTheme.accent
                                                                                  : VideoPlatformTheme.textPrimary),
                                                                    ),
                                                                  ),
                                                                ],
                                                              ),
                                                            );
                                                          },
                                                        ),
                                                      );
                                                    },
                                                  ),
                                                ],
                                              ),
                                            );
                                          },
                                        ))),
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
          actions: [
            if (_selected.isNotEmpty)
              TextButton(
                onPressed: () => setState(() => _selected.clear()),
                child: const Text('清空已选'),
              ),
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () {
                if (_selected.isEmpty && _activeMount != null) {
                  _selected.add(_currentDirItem());
                }
                Navigator.of(context).pop(_selected);
              },
              child: Text(
                _selected.isEmpty ? '选择当前打开目录' : '确定选择 (${_selected.length})',
              ),
            ),
          ],
        ),
      ),
    );
  }
}
