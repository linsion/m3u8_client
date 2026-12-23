import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../models/models.dart';
import '../../services/api_client.dart';
import '../../services/local_115_direct_service.dart';
import '../../services/peer_mesh_service.dart';
import '../../services/remote_storage_service.dart';
import '../../services/smb_client_service.dart';
import '../../services/tv_platform_service.dart';
import '../../state/app_state.dart';
import '../theme.dart';
import '../widgets/cloud_music_player.dart';
import '../widgets/mobile_edge_swipe_back.dart';
import '../widgets/video_115_accelerate_button.dart';
import '../widgets/video_download_speed_badge.dart';
import '../widgets/tv_ink_well.dart';

class MediaLibraryScreen extends StatefulWidget {
  final AppState appState;

  const MediaLibraryScreen({
    super.key,
    required this.appState,
  });

  @override
  State<MediaLibraryScreen> createState() => _MediaLibraryScreenState();
}

class _MediaLibraryScreenState extends State<MediaLibraryScreen> {
  static const String _prefBookmarksKey = 'm3u8_media_folder_bookmarks_v2';
  static const String _prefMountsKey = 'm3u8_storage_mounts_v1';
  static const String _prefGridViewKey = 'm3u8_media_grid_view_v1';

  // Built-in + Custom AList / OpenList / WebDAV Storage Mounts
  List<StorageMount> _mounts = const [];
  String _activeMountId = 'builtin_server';
  String _peerReceiveDirPath = '';

  // Active Directory State
  FileDirectoryListing? _listing;
  int _directoryRequest = 0;
  StorageUsage? _usage;
  final _shareUsage = <String, StorageUsage>{};
  bool _loadingUsage = false;
  late String _serverUrl;
  bool _isLoading = false;
  String? _loadError;
  List<({String cid, String name})> _cloud115Breadcrumbs = [
    (cid: '0', name: '115根目录'),
  ];

  // Filter, Sort, View Mode & Selection State
  String _searchFilter = '';
  String _sortMode = 'time_desc'; // 'time_desc', 'size_desc', 'name_asc', 'type_asc'
  String _categoryFilter = 'all'; // 'all', 'video', 'audio', 'image', 'doc'
  bool _isGridView = false;
  bool _multiSelectMode = false;
  final Set<String> _selectedPaths = {};
  FileClipboardItem? _clipboard;
  List<String> _bookmarkedRecords = []; // Format: "<mountId>::<title>::<path>"
  bool _isDraggingFilesOverManager = false;

  // Real-time Upload & Download Transfer Tasks Queue
  final List<FileTransferTask> _transferTasks = [];

  final TextEditingController _searchController = TextEditingController();
  late final CloudMusicController _musicController = CloudMusicController(
    appState: widget.appState,
  );

  StorageMount get _activeMount {
    for (final m in _mounts) {
      if (m.id == _activeMountId) return m;
    }
    return _mounts.isNotEmpty
        ? _mounts.first
        : const StorageMount(
            id: 'builtin_server',
            name: '流光服务端',
            kind: StorageSourceKind.server,
            rootPath: '/',
          );
  }

  List<StorageMount> _buildBuiltInMounts() {
    return [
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
      StorageMount(
        id: 'builtin_peer_receive',
        name: '设备互联接收',
        kind: StorageSourceKind.localCache,
        rootPath: _peerReceiveDirPath.isNotEmpty
            ? _peerReceiveDirPath
            : RemoteStorageService.defaultLocalDownloadsRoot(),
      ),
    ];
  }

  final GlobalKey _mountsBarZoneKey = GlobalKey(
    debugLabel: 'MediaLib_MountsBarZone',
  );
  final GlobalKey _toolbarZoneKey = GlobalKey(
    debugLabel: 'MediaLib_ToolbarZone',
  );
  final GlobalKey _filesBodyZoneKey = GlobalKey(
    debugLabel: 'MediaLib_FilesBodyZone',
  );

  @override
  void initState() {
    super.initState();
    _mounts = _buildBuiltInMounts();
    _serverUrl = widget.appState.api.config.normalizedBaseUrl;
    widget.appState.addListener(_onAppStateChanged);
    PeerMeshService.instance.addListener(_onPeerMeshDirChanged);
    NativeUtilsChannelHub.addListener(_handleNativeDropMethodCall);
    _initPrefsAndLoad();
  }

  @override
  void dispose() {
    widget.appState.removeListener(_onAppStateChanged);
    PeerMeshService.instance.removeListener(_onPeerMeshDirChanged);
    NativeUtilsChannelHub.removeListener(_handleNativeDropMethodCall);
    _searchController.dispose();
    widget.appState.unregisterTabBackHandler(3, _handleBackPress);
    super.dispose();
  }

  void _onPeerMeshDirChanged() {
    unawaited(_refreshPeerReceiveMountPath());
  }

  Future<void> _refreshPeerReceiveMountPath() async {
    try {
      final dir = await PeerMeshService.instance.getPeerDownloadsDirectory();
      if (!mounted || dir.path == _peerReceiveDirPath) return;
      final custom = _mounts.where((m) => !m.isBuiltIn).toList();
      setState(() {
        _peerReceiveDirPath = dir.path;
        _mounts = [..._buildBuiltInMounts(), ...custom];
      });
      if (_activeMountId == 'builtin_peer_receive') {
        await _loadDirectory(dir.path);
      }
    } catch (_) {}
  }

  void _onAppStateChanged() {
    if (!mounted) return;
    final url = widget.appState.api.config.normalizedBaseUrl;
    if (url != _serverUrl) {
      _serverUrl = url;
      if (_activeMount.kind == StorageSourceKind.server) {
        _listing = null;
        unawaited(_switchMount(_activeMountId));
      }
    }
    final jump = widget.appState.consumePendingMediaLibraryJumpTarget();
    if (jump != null) {
      unawaited(_applyJumpTarget(jump.mountId, jump.dirPath));
    }
    final openPath = widget.appState.consumePendingOpenLocalFilePath();
    if (openPath != null && openPath.isNotEmpty) {
      unawaited(_openArbitraryLocalFilePath(openPath));
    }
    if (widget.appState.consumePendingPickLocalFileRequest()) {
      unawaited(_pickAndOpenLocalFileDirectly());
    }
  }

  Future<void> _applyJumpTarget(String mountId, String dirPath) async {
    await RemoteStorageService.ensureLocalDownloadsRootInitialized();
    await _refreshPeerReceiveMountPath();
    if (!mounted) return;
    final targetMount =
        _mounts.where((m) => m.id == mountId).firstOrNull ??
        _mounts.where((m) => m.id == 'builtin_local').firstOrNull;
    if (targetMount == null) return;
    setState(() {
      _activeMountId = targetMount.id;
      _multiSelectMode = false;
      _selectedPaths.clear();
      _searchFilter = '';
      _searchController.clear();
      _loadError = null;
    });
    await _loadDirectory(
      dirPath.isNotEmpty ? dirPath : targetMount.rootPath,
    );
  }

  Future<void> _initPrefsAndLoad() async {
    await RemoteStorageService.ensureLocalDownloadsRootInitialized();
    try {
      final peerDir = await PeerMeshService.instance.getPeerDownloadsDirectory();
      _peerReceiveDirPath = peerDir.path;
    } catch (_) {}
    try {
      final prefs = await SharedPreferences.getInstance();
      final savedBookmarks = prefs.getStringList(_prefBookmarksKey);
      final savedGrid = prefs.getBool(_prefGridViewKey) ?? false;
      final savedMountsRaw = prefs.getString(_prefMountsKey);
      final customMounts = <StorageMount>[];
      if (savedMountsRaw != null && savedMountsRaw.isNotEmpty) {
        final decoded = jsonDecode(savedMountsRaw);
        if (decoded is List) {
          for (final item in decoded) {
            if (item is Map<String, dynamic>) {
              final m = StorageMount.fromJson(item);
              if (!m.isBuiltIn) customMounts.add(m);
            }
          }
        }
      }
      if (mounted) {
        setState(() {
          _mounts = [..._buildBuiltInMounts(), ...customMounts];
          if (savedBookmarks != null) _bookmarkedRecords = savedBookmarks;
          _isGridView = savedGrid;
        });
      }
    } catch (_) {}
    await Local115DirectService.instance.ensureInitialized();
    final jump = widget.appState.consumePendingMediaLibraryJumpTarget();
    if (jump != null) {
      await _applyJumpTarget(jump.mountId, jump.dirPath);
    } else {
      await _loadDirectory('');
    }
    final openPath = widget.appState.consumePendingOpenLocalFilePath();
    if (openPath != null && openPath.isNotEmpty) {
      unawaited(_openArbitraryLocalFilePath(openPath));
    }
    if (widget.appState.consumePendingPickLocalFileRequest()) {
      unawaited(_pickAndOpenLocalFileDirectly());
    }
  }

  /// Picks any local file across all platforms and opens/plays/previews it immediately
  /// (or launches the associated OS application for external document/archive formats).
  Future<void> _pickAndOpenLocalFileDirectly() async {
    String? chosenPath;
    final nativeList = await NativeUtilsChannelHub.pickSystemFiles(
      mediaOnly: false,
      allowMultiple: false,
    );
    if (nativeList != null) {
      if (nativeList.isEmpty) return;
      final first = nativeList.first;
      final p = (first['path'] ?? '').toString().trim();
      if (p.isNotEmpty) {
        chosenPath = p;
      } else if (first['bytes'] is Uint8List) {
        final bytes = first['bytes'] as Uint8List;
        final safeName = (first['name'] ?? 'local_file')
            .toString()
            .replaceAll(RegExp(r'[/\\:*?"<>|]'), '_');
        final tmpFile = File(
          '${Directory.systemTemp.path}${Platform.pathSeparator}$safeName',
        );
        await tmpFile.writeAsBytes(bytes, flush: true);
        chosenPath = tmpFile.path;
      }
    } else {
      if (!mounted) return;
      final selectedPaths = await showDialog<List<String>>(
        context: context,
        builder: (_) => const _LocalFileUploadPickerDialog(),
      );
      if (!mounted || selectedPaths == null || selectedPaths.isEmpty) return;
      chosenPath = selectedPaths.first;
    }

    if (chosenPath != null && chosenPath.isNotEmpty) {
      await _openArbitraryLocalFilePath(chosenPath);
    }
  }

  Future<void> _openArbitraryLocalFilePath(String rawPath) async {
    final cleanPath = rawPath.trim();
    if (cleanPath.isEmpty || !mounted) return;
    final file = File(cleanPath);
    if (!file.existsSync()) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('本地文件不存在：$cleanPath')),
      );
      return;
    }
    final stat = file.statSync();
    final name = cleanPath
            .split(RegExp(r'[/\\]'))
            .where((s) => s.isNotEmpty)
            .lastOrNull ??
        '本地文件';
    final dot = name.lastIndexOf('.');
    final ext = dot > 0 ? name.substring(dot).toLowerCase() : '';
    final dt = stat.modified;
    final modTime =
        '${dt.year}-${dt.month.toString().padLeft(2, '0')}-${dt.day.toString().padLeft(2, '0')} '
        '${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')}';

    final entry = FileEntry(
      name: name,
      path: cleanPath,
      size: stat.size,
      modTime: modTime,
      isDir: false,
      isMp4: ext == '.mp4',
      ext: ext,
      mountId: 'builtin_local',
      sourceKind: StorageSourceKind.localCache,
      rawDownloadUrl: Uri.file(cleanPath).toString(),
    );
    await _handleDirectEntryClick(entry);
  }

  Future<void> _openEntryWithSystemApp(
    FileEntry entry, {
    required bool showChooser,
  }) async {
    if (entry.isDir) {
      if (entry.sourceKind == StorageSourceKind.localCache) {
        final ok = await NativeUtilsChannelHub.revealOrOpenLocalPath(
          entry.path,
          isDirectory: true,
        );
        if (!ok && mounted) {
          await _loadDirectory(entry.path, folderTitleHint: entry.name);
        }
      }
      return;
    }

    if (entry.sourceKind == StorageSourceKind.localCache) {
      final ok = await NativeUtilsChannelHub.openLocalFile(
        entry.path,
        showAppChooser: showChooser,
      );
      if (!ok && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('未找到可打开「${entry.name}」的关联软件')),
        );
      }
      return;
    }

    try {
      final resolved = await _resolveEntryEndpoint(entry);
      if (entry.isVideo || entry.isAudio) {
        final ok = await NativeUtilsChannelHub.openExternalMediaUrl(
          resolved.url,
          title: entry.name,
          mimeType: entry.isAudio ? 'audio/*' : 'video/*',
          showAppChooser: showChooser,
        );
        if (!ok && mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('未能调起外部关联播放器打开「${entry.name}」')),
          );
        }
        return;
      }

      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('正在缓存「${entry.name}」以便调用关联软件打开...'),
            duration: const Duration(seconds: 2),
          ),
        );
      }
      final safeName = entry.name.replaceAll(RegExp(r'[/\\:*?"<>|]'), '_');
      final tempPath =
          '${Directory.systemTemp.path}${Platform.pathSeparator}$safeName';
      await RemoteStorageService.instance.downloadStreamWithProgress(
        uri: Uri.parse(resolved.url),
        headers: resolved.headers,
        destinationPath: tempPath,
        expectedSizeHint: entry.size,
        isCancelled: () => false,
        onProgress: (_, __, ___) {},
      );
      final ok = await NativeUtilsChannelHub.openLocalFile(
        tempPath,
        showAppChooser: showChooser,
      );
      if (!ok && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('已缓存文件，但未找到可打开「${entry.name}」的关联软件')),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('外部软件打开失败：$e')),
        );
      }
    }
  }

  Future<void> _persistCustomMounts() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final custom =
          _mounts.where((m) => !m.isBuiltIn).map((m) => m.toJson()).toList();
      await prefs.setString(_prefMountsKey, jsonEncode(custom));
      await _musicController.refreshAvailableMounts();
    } catch (_) {}
  }

  Future<dynamic> _handleNativeDropMethodCall(MethodCall call) async {
    // Global file drag-and-drop is handled app-wide by MainShell to jump to the Send File window.
    if (_isDraggingFilesOverManager && mounted) {
      setState(() => _isDraggingFilesOverManager = false);
    }
    return null;
  }

  bool _handleBackPress() {
    if (!mounted) return false;
    if (_multiSelectMode) {
      setState(() {
        _multiSelectMode = false;
        _selectedPaths.clear();
      });
      return true;
    }
    if (_searchFilter.isNotEmpty) {
      setState(() {
        _searchFilter = '';
        _searchController.clear();
      });
      return true;
    }
    if (_categoryFilter != 'all') {
      setState(() => _categoryFilter = 'all');
      return true;
    }
    if (_canNavigateUp) {
      _navigateUp();
      return true;
    }
    if (widget.appState.tvMode) {
      if (TvFocusZoneHelper.isFocusInside(_filesBodyZoneKey)) {
        if (TvFocusZoneHelper.scrollToTopIfScrolled(
          threshold: 100.0,
          zoneKeyToFocusTop: _filesBodyZoneKey,
        )) {
          return true;
        }
        if (TvFocusZoneHelper.stepFocusToZone(_toolbarZoneKey)) {
          return true;
        }
        if (TvFocusZoneHelper.stepFocusToZone(_mountsBarZoneKey)) {
          return true;
        }
      }
      if (TvFocusZoneHelper.isFocusInside(_toolbarZoneKey)) {
        if (TvFocusZoneHelper.stepFocusToZone(_mountsBarZoneKey)) {
          return true;
        }
      }
    }
    return false;
  }

  static String _normalizeLocalDirPath(String raw) {
    var clean = raw.trim();
    while (clean.length > 1 &&
        (clean.endsWith('/') || clean.endsWith('\\'))) {
      clean = clean.substring(0, clean.length - 1);
    }
    return clean;
  }

  bool get _canNavigateUp {
    final mount = _activeMount;
    final curPath = _listing?.path ?? '';
    if (mount.kind == StorageSourceKind.cloud115) {
      return curPath.isNotEmpty && curPath != '0';
    }
    if (mount.kind == StorageSourceKind.localCache) {
      if (curPath.isEmpty) return false;
      final curNorm = _normalizeLocalDirPath(curPath);
      final rootNorm = _normalizeLocalDirPath(mount.rootPath);
      if (rootNorm.isNotEmpty &&
          (curNorm == rootNorm || !curNorm.startsWith('$rootNorm/'))) {
        if (curNorm == rootNorm) return false;
      }
      final dir = Directory(curPath);
      return dir.parent.path != dir.path && curNorm != rootNorm;
    }
    final root = _listing?.root ?? '/';
    return curPath.isNotEmpty && curPath != root && curPath != '/';
  }

  void _navigateUp() {
    final mount = _activeMount;
    if (mount.kind == StorageSourceKind.cloud115) {
      if (_cloud115Breadcrumbs.length >= 2) {
        final prev = _cloud115Breadcrumbs[_cloud115Breadcrumbs.length - 2];
        _loadDirectory(prev.cid, folderTitleHint: prev.name);
      } else {
        _loadDirectory('0', folderTitleHint: '115根目录');
      }
      return;
    }
    if (mount.kind == StorageSourceKind.localCache) {
      final cur = _listing?.path ?? mount.rootPath;
      final parent = Directory(cur).parent.path;
      _loadDirectory(parent);
      return;
    }
    _loadDirectory(_listing?.parent ?? '');
  }

  Future<void> _switchMount(String mountId) async {
    final target = _mounts.where((m) => m.id == mountId).firstOrNull;
    if (target == null) return;
    setState(() {
      _activeMountId = target.id;
      _multiSelectMode = false;
      _selectedPaths.clear();
      _searchFilter = '';
      _searchController.clear();
      _loadError = null;
      if (target.kind == StorageSourceKind.cloud115) {
        _cloud115Breadcrumbs = [(cid: '0', name: '115根目录')];
      }
    });
    final initialPath = switch (target.kind) {
      StorageSourceKind.server => '',
      StorageSourceKind.cloud115 => '0',
      _ => target.rootPath,
    };
    await _loadDirectory(initialPath);
  }

  Future<void> _loadDirectory(String path, {String? folderTitleHint}) async {
    if (!mounted) return;
    final mount = _activeMount;
    final request = ++_directoryRequest;
    final mountHint = mount.kind == StorageSourceKind.alist
        ? _listing?.entries
              .where((e) => e.mountId == mount.id && e.path == path)
              .firstOrNull
              ?.mountUsage
        : null;
    setState(() {
      _usage = null;
      _shareUsage.clear();
      _loadingUsage = false;
      _isLoading = true;
      _loadError = null;
    });

    try {
      FileDirectoryListing result;
      switch (mount.kind) {
        case StorageSourceKind.server:
          result = await widget.appState.api.fetchFiles(path: path);
          break;
        case StorageSourceKind.alist:
          result =
              await RemoteStorageService.instance.listAlistDirectory(mount, path);
          break;
        case StorageSourceKind.webdav:
          result = await RemoteStorageService.instance
              .listWebdavDirectory(mount, path);
          break;
        case StorageSourceKind.smb:
          result = await SmbClientService.instance.listSmbDirectory(
            mount,
            path,
            onShareUsage: (sharePath, usage) {
              if (!mounted || request != _directoryRequest) return false;
              if (usage != null) {
                setState(() {
                  _shareUsage[sharePath] = usage;
                  if (_listing?.entries.length == 1) _usage = usage;
                });
              }
              return true;
            },
          );
          break;
        case StorageSourceKind.cloud115:
          final targetCid = (path.isEmpty || path == '/') ? '0' : path;
          result = await Local115DirectService.instance.list115Directory(
            cid: targetCid,
            mountId: mount.id,
            fallbackServerApi: widget.appState.api,
          );
          if (!mounted || request != _directoryRequest) return;
          if (targetCid == '0') {
            _cloud115Breadcrumbs = [(cid: '0', name: '115根目录')];
          } else {
            final idx =
                _cloud115Breadcrumbs.indexWhere((c) => c.cid == targetCid);
            if (idx >= 0) {
              _cloud115Breadcrumbs = _cloud115Breadcrumbs.sublist(0, idx + 1);
            } else {
              _cloud115Breadcrumbs.add((
                cid: targetCid,
                name: folderTitleHint ?? '目录 $targetCid',
              ));
            }
          }
          break;
        case StorageSourceKind.localCache:
          result = await _listLocalFileSystem(
            path.trim().isEmpty ? mount.rootPath : path,
          );
          break;
      }
      if (!mounted || request != _directoryRequest) return;
      setState(() {
        _listing = result;
        _isLoading = false;
        _usage = result.diskUsage ?? mountHint;
        _loadingUsage = _usage == null &&
            mount.kind != StorageSourceKind.server &&
            mount.kind != StorageSourceKind.smb;
      });
      if (_loadingUsage) {
        unawaited(_loadUsage(mount, result.path, request));
      }
    } catch (e) {
      if (!mounted || request != _directoryRequest) return;
      setState(() {
        _loadError = e.toString();
        _isLoading = false;
      });
    }
  }

  // Optional quota requests must not delay browsing or overwrite another mount.
  Future<void> _loadUsage(StorageMount mount, String path, int request) async {
    StorageUsage? usage;
    try {
      final lookup = switch (mount.kind) {
        StorageSourceKind.localCache => _localUsage(path),
        StorageSourceKind.cloud115 =>
          Local115DirectService.instance.fetch115Usage(),
        StorageSourceKind.alist =>
          RemoteStorageService.instance.fetchAlistUsage(mount, path),
        StorageSourceKind.webdav =>
          RemoteStorageService.instance.fetchWebdavUsage(mount, path),
        _ => null,
      };
      usage = await lookup?.timeout(const Duration(seconds: 8));
    } catch (_) {
      // Quota access can be disabled even for a readable folder.
    }
    if (!mounted || request != _directoryRequest || mount.id != _activeMountId) {
      return;
    }
    setState(() {
      _usage = usage;
      _loadingUsage = false;
    });
  }

  Future<StorageUsage?> _localUsage(String path) async {
    try {
      final data = await NativeUtilsChannelHub.channel.invokeMethod<Object?>(
        'getDiskUsage',
        {'path': path},
      );
      return StorageUsage.tryParse(data);
    } on MissingPluginException {
      if (!Platform.isLinux) return null;
      final df = await Process.run(
        'df',
        ['-Pk', '--', path],
        environment: {'LC_ALL': 'C'},
      );
      if (df.exitCode != 0) return null;
      final fields = RegExp(r'\s+(\d+)\s+(\d+)\s+(\d+)\s+\d+%\s+')
          .firstMatch(df.stdout as String);
      if (fields == null) return null;
      return StorageUsage.fromQuota(
        total: int.parse(fields[1]!) * 1024,
        used: int.parse(fields[2]!) * 1024,
        available: int.parse(fields[3]!) * 1024,
      );
    }
  }

  Future<FileDirectoryListing> _listLocalFileSystem(String rawDirPath) async {
    final targetPath = rawDirPath.trim().isEmpty
        ? RemoteStorageService.defaultLocalDownloadsRoot()
        : rawDirPath;
    final dir = Directory(targetPath);
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    final entities = await dir.list(followLinks: false).toList();
    final entries = <FileEntry>[];

    for (final entity in entities) {
      final name = entity.path
          .split(RegExp(r'[/\\]'))
          .where((s) => s.isNotEmpty)
          .lastOrNull ??
          '';
      if (name.isEmpty || name.startsWith('.')) continue;
      try {
        final stat = await entity.stat();
        final isDir = stat.type == FileSystemEntityType.directory;
        String ext = '';
        if (!isDir) {
          final dot = name.lastIndexOf('.');
          if (dot > 0) ext = name.substring(dot).toLowerCase();
        }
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
            mountId: _activeMount.id,
            sourceKind: StorageSourceKind.localCache,
            rawDownloadUrl: Uri.file(entity.path).toString(),
          ),
        );
      } catch (_) {}
    }

    return FileDirectoryListing(
      path: dir.path,
      parent: dir.parent.path == dir.path ? '' : dir.parent.path,
      root: _activeMount.rootPath.isNotEmpty
          ? _activeMount.rootPath
          : RemoteStorageService.defaultLocalDownloadsRoot(),
      entries: entries,
    );
  }

  // ===========================================================================
  // Direct Click & Media Resolution Across All 5 Storage Sources
  // ===========================================================================

  Future<({String url, String fallbackUrl, Map<String, String> headers, String subtitle})>
      _resolveEntryEndpoint(FileEntry entry, {bool forceRefresh = false}) async {
    final mount = _mounts.where((m) => m.id == entry.mountId).firstOrNull ??
        _activeMount;
    switch (entry.sourceKind) {
      case StorageSourceKind.server:
        return (
          url: widget.appState.api.buildFileStreamUrl(entry.path),
          fallbackUrl: '',
          headers: widget.appState.api.authHeaders,
          subtitle: '流光服务端 · ${entry.formattedSize}',
        );
      case StorageSourceKind.alist:
        final info = await RemoteStorageService.instance.resolveAlistStreamInfo(
          mount,
          entry.path,
          fallbackUrl: entry.rawDownloadUrl,
          forceRefresh: forceRefresh,
        );
        return (
          url: info.url,
          fallbackUrl: info.alistProxyUrl != info.url ? info.alistProxyUrl : '',
          headers: info.headers,
          subtitle: '${mount.name} · ${entry.formattedSize}',
        );
      case StorageSourceKind.webdav:
        final url = RemoteStorageService.instance
            .buildWebdavUri(mount, entry.path)
            .toString();
        final headers = RemoteStorageService.instance.webdavAuthHeaders(mount);
        return (
          url: url,
          fallbackUrl: '',
          headers: headers,
          subtitle: '${mount.name} · ${entry.formattedSize}',
        );
      case StorageSourceKind.smb:
        final url = await SmbClientService.instance.buildLocalStreamUrl(
          mount,
          entry.path,
          fileNameHint: entry.name,
        );
        return (
          url: url,
          fallbackUrl: '',
          headers: const <String, String>{},
          subtitle: '${mount.name} (SMB) · ${entry.formattedSize}',
        );
      case StorageSourceKind.cloud115:
        if (entry.pickcode115.isEmpty) {
          throw const ApiException('缺少 115 pickcode');
        }
        final directUrl = await Local115DirectService.instance
            .resolvePickcodeStreamUrl(
              entry.pickcode115,
              allowVideoFallback: false,
            );
        if (directUrl == null || directUrl.isEmpty) {
          throw const ApiException('无法解析 115 直链，请确认 115 登录状态');
        }
        final headers =
            Local115DirectService.instance.requestHeadersForUrl(directUrl);
        return (
          url: directUrl,
          fallbackUrl: '',
          headers: headers,
          subtitle: '115 网盘原画直连 · ${entry.formattedSize}',
        );
      case StorageSourceKind.localCache:
        return (
          url: entry.path,
          fallbackUrl: '',
          headers: const <String, String>{},
          subtitle: '本机离线目录 · ${entry.formattedSize}',
        );
    }
  }

  /// Standard File Manager direct click:
  /// - Folder -> enters folder immediately
  /// - Video / Audio -> plays immediately
  /// - Image -> opens image viewer immediately
  /// - Text / Subtitle / Config / M3U8 -> opens text viewer immediately
  /// - Other files -> opens File Action & Detail Sheet
  Future<void> _handleDirectEntryClick(
    FileEntry entry, {
    bool inMiniPlayer = false,
  }) async {
    if (_multiSelectMode) {
      setState(() {
        if (_selectedPaths.contains(entry.path)) {
          _selectedPaths.remove(entry.path);
        } else {
          _selectedPaths.add(entry.path);
        }
      });
      return;
    }

    if (entry.isDir) {
      await _loadDirectory(entry.path, folderTitleHint: entry.name);
      return;
    }

    if (entry.isStreamableMusicArchive) {
      if (!mounted) return;
      await showDialog<void>(
        context: context,
        builder: (_) => CloudArchiveMusicBrowserDialog(
          archiveEntry: entry,
          controller: _musicController,
          onOpenFullscreenHall: _showCloudMusicFullscreenModal,
        ),
      );
      return;
    }

    if (entry.isAudio) {
      final rawEntries = _listing?.entries ?? const <FileEntry>[];
      final sortedEntries = _getFilteredAndSortedEntries(rawEntries);
      await _musicController.playFromDirectory(
        targetTrack: entry,
        directoryEntries: sortedEntries.isNotEmpty ? sortedEntries : rawEntries,
        mounts: _mounts,
      );
      if (!mounted) return;
      if (inMiniPlayer) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('🎵 已在底部音乐栏播放：${entry.name}（可边听边浏览目录）'),
            duration: const Duration(seconds: 2),
          ),
        );
      } else {
        await _showCloudMusicFullscreenModal();
      }
      return;
    }

    if (entry.isPlayableVideo) {
      if (_musicController.isPlaying) {
        unawaited(_musicController.togglePlayPause());
      }
      try {
        final is115 = entry.sourceKind == StorageSourceKind.cloud115;
        Future<Resolved115Stream?> resolve115({bool? useCloudTranscode}) =>
            Local115DirectService.instance.resolve115VideoPlayback(
              pickcode: entry.pickcode115,
              fileName: entry.name,
              extension: entry.normalizedExt,
              fileSize: entry.size,
              useCloudTranscode: useCloudTranscode,
            );

        // On iOS / macOS / Windows / Linux full player mode, open the VidHub player dialog
        // INSTANTLY (in 0ms) so the user sees immediate visual feedback while stream resolution
        // and player initialization run in parallel!
        if (!inMiniPlayer && !Platform.isAndroid && !is115) {
          final fallbackInitialUrl = entry.rawDownloadUrl.startsWith('http')
              ? RemoteStorageService.sanitizeStreamUrl(entry.rawDownloadUrl)
              : '';
          await showDialog<void>(
            context: context,
            useSafeArea: false,
            barrierColor: Colors.black,
            builder: (_) => _MediaFilePlayerDialog(
              api: widget.appState.api,
              title: entry.name,
              streamUrl: fallbackInitialUrl,
              fallbackUrl: fallbackInitialUrl,
              headers: const <String, String>{},
              initialResolver: () => _resolveEntryEndpoint(entry),
              refreshEndpoint: (entry.sourceKind == StorageSourceKind.alist ||
                      entry.sourceKind == StorageSourceKind.smb)
                  ? () => _resolveEntryEndpoint(entry, forceRefresh: true)
                  : null,
              onEnterMiniPlayer: (posSec, url, headers, is115Playback) {
                widget.appState.startMiniPlayer(
                  MiniPlayerSession(
                    title: entry.name,
                    subtitle: entry.formattedSize,
                    streamUrl: url,
                    headers: headers,
                    is115Playback: is115Playback,
                    initialPositionSeconds: posSec,
                  ),
                );
              },
            ),
          );
          return;
        }

        final initial115 = is115 ? await resolve115() : null;
        if (is115 && initial115 == null) {
          throw const ApiException('115 原画和云转码均暂不可用');
        }
        final resolved = initial115 == null
            ? await _resolveEntryEndpoint(entry)
            : (
              url: initial115.proxyStreamUrl.isNotEmpty
                  ? initial115.proxyStreamUrl
                  : initial115.directCdnUrl,
              fallbackUrl: initial115.directCdnUrl != initial115.proxyStreamUrl
                  ? initial115.directCdnUrl
                  : '',
              headers: initial115.playbackHeaders,
              subtitle: '115 网盘 · ${entry.formattedSize}',
            );
        if (!mounted) return;
        // On Android / Android TV, always use the TVBox-grade AndroidX Media3 ExoPlayer
        // (`SurfaceView` hardware video + `FfmpegAudioRenderer` all-format audio + `OkHttpDataSource`) by default!
        Duration? initialSeekPos;
        int? initialAudioTrackOrderIdx;
        if (!inMiniPlayer && Platform.isAndroid) {
          final exoRes = await TvPlatformService.openNativeExoPlayer(
            streamUrl: resolved.url,
            fallbackUrl: resolved.fallbackUrl,
            title: entry.name,
            headers: resolved.headers,
          );
          final errStr = exoRes.error ?? '';
          if (!errStr.startsWith('FALLBACK_MPV_SOFT_AUDIO') || !mounted) {
            return;
          }
          if (exoRes.positionMs > 1000) {
            initialSeekPos = Duration(milliseconds: exoRes.positionMs);
          }
          if (errStr.startsWith('FALLBACK_MPV_SOFT_AUDIO:')) {
            initialAudioTrackOrderIdx = int.tryParse(
              errStr.substring('FALLBACK_MPV_SOFT_AUDIO:'.length),
            );
          }
        }
        if (inMiniPlayer) {
          widget.appState.startMiniPlayer(
            MiniPlayerSession(
              title: entry.name,
              subtitle: resolved.subtitle,
              streamUrl: resolved.url,
              headers: resolved.headers,
              is115Playback: initial115 != null,
            ),
          );
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text('已开启「${entry.name}」小窗悬浮播放'),
              duration: const Duration(seconds: 2),
            ),
          );
          return;
        }
        await showDialog<void>(
          context: context,
          useSafeArea: false,
          barrierColor: Colors.black,
          builder: (_) => _MediaFilePlayerDialog(
            api: widget.appState.api,
            title: entry.name,
            streamUrl: resolved.url,
            fallbackUrl: resolved.fallbackUrl,
            headers: resolved.headers,
            initialPosition: initialSeekPos,
            initialAudioTrackOrderIndex: initialAudioTrackOrderIdx,
            OpenedFromExoFallback: initialSeekPos != null || initialAudioTrackOrderIdx != null,
            refreshEndpoint: (entry.sourceKind == StorageSourceKind.alist ||
                    entry.sourceKind == StorageSourceKind.smb)
                ? () => _resolveEntryEndpoint(entry, forceRefresh: true)
                : null,
            fallback115: initial115 == null
                ? null
                : () => resolve115(useCloudTranscode: !initial115.isTranscoded),
            onEnterMiniPlayer: (posSec, url, headers, is115Playback) {
              widget.appState.startMiniPlayer(
                MiniPlayerSession(
                  title: entry.name,
                  subtitle: resolved.subtitle,
                  streamUrl: url,
                  headers: headers,
                  is115Playback: is115Playback,
                  initialPositionSeconds: posSec,
                ),
              );
            },
          ),
        );
      } catch (e) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('播放失败：$e')),
          );
        }
      }
      return;
    }

    if (entry.isImage) {
      try {
        final resolved = await _resolveEntryEndpoint(entry);
        if (!mounted) return;
        await showDialog<void>(
          context: context,
          builder: (_) => _MediaImagePreviewDialog(
            title: entry.name,
            imageUrl: resolved.url,
            headers: resolved.headers,
            isLocalFile: entry.sourceKind == StorageSourceKind.localCache,
          ),
        );
      } catch (e) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('图片预览失败：$e')),
          );
        }
      }
      return;
    }

    if (entry.isTextPreviewable) {
      await _showTextFilePreview(entry);
      return;
    }

    await _showFileActionSheet(entry);
  }

  Future<void> _showCloudMusicFullscreenModal() async {
    if (!mounted || !_musicController.hasActiveSession) return;
    await showDialog<void>(
      context: context,
      builder: (_) => CloudMusicFullscreenModal(
        controller: _musicController,
      ),
    );
  }

  Future<void> _showTextFilePreview(FileEntry entry) async {
    try {
      String content;
      if (entry.sourceKind == StorageSourceKind.localCache) {
        final f = File(entry.path);
        final bytes = await f.openRead(0, 256 * 1024).fold<List<int>>(
          <int>[],
          (acc, chunk) => acc..addAll(chunk),
        );
        content = utf8.decode(bytes, allowMalformed: true);
      } else {
        final resolved = await _resolveEntryEndpoint(entry);
        final uri = Uri.parse(resolved.url);
        final client = HttpClient()
          ..badCertificateCallback = (_, __, ___) => true;
        try {
          final req = await client.getUrl(uri);
          resolved.headers.forEach(req.headers.set);
          req.headers.set('Range', 'bytes=0-${256 * 1024 - 1}');
          final resp = await req.close();
          final bytes = await resp.fold<List<int>>(
            <int>[],
            (acc, chunk) {
              if (acc.length < 256 * 1024) acc.addAll(chunk);
              return acc;
            },
          );
          content = utf8.decode(bytes, allowMalformed: true);
        } finally {
          client.close(force: true);
        }
      }
      if (!mounted) return;
      await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          backgroundColor: VideoPlatformTheme.bgElevated,
          title: Row(
            children: [
              const Icon(Icons.description_outlined, size: 18),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  entry.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 14),
                ),
              ),
              TextButton.icon(
                onPressed: () {
                  Clipboard.setData(ClipboardData(text: content));
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(content: Text('已复制文件内容到剪贴板')),
                  );
                },
                icon: const Icon(Icons.copy_rounded, size: 14),
                label: const Text('复制'),
              ),
            ],
          ),
          content: SizedBox(
            width: 760,
            height: 480,
            child: Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: VideoPlatformTheme.bgCard,
                borderRadius: BorderRadius.circular(6),
                border: Border.all(color: VideoPlatformTheme.borderSubtle),
              ),
              child: SingleChildScrollView(
                child: SelectableText(
                  content.isEmpty ? '（空文件）' : content,
                  style: TextStyle(
                    fontFamily: Platform.isMacOS ? 'Menlo' : 'Consolas',
                    fontSize: 12.5,
                    height: 1.4,
                    color: VideoPlatformTheme.textPrimary,
                  ),
                ),
              ),
            ),
          ),
          actions: [
            TextButton.icon(
              onPressed: () {
                Navigator.of(ctx).pop();
                _openEntryWithSystemApp(entry, showChooser: false);
              },
              icon: const Icon(Icons.open_in_new_rounded, size: 16),
              label: const Text('默认软件打开'),
            ),
            TextButton.icon(
              onPressed: () {
                Navigator.of(ctx).pop();
                _openEntryWithSystemApp(entry, showChooser: true);
              },
              icon: const Icon(Icons.apps_rounded, size: 16),
              label: const Text('关联软件打开'),
            ),
            if (entry.sourceKind != StorageSourceKind.localCache)
              TextButton.icon(
                onPressed: () {
                  Navigator.of(ctx).pop();
                  _startDownloadFileWithProgress(entry);
                },
                icon: const Icon(Icons.download_rounded, size: 16),
                label: const Text('下载到本机'),
              ),
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('关闭'),
            ),
          ],
        ),
      );
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('读取文本预览失败：$e')),
        );
      }
    }
  }

  // ===========================================================================
  // Upload & Download Engine with Real-Time Progress Display
  // ===========================================================================

  int get _runningTransfersCount =>
      _transferTasks.where((t) => t.status == FileTransferStatus.running).length;

  FileTransferTask? get _primaryActiveTransfer {
    for (final t in _transferTasks) {
      if (t.status == FileTransferStatus.running) return t;
    }
    return _transferTasks.isNotEmpty ? _transferTasks.first : null;
  }

  /// Downloads any file from Server / AList / WebDAV / 115 to local `~/Downloads` with real-time progress bar & speed
  Future<void> _startDownloadFileWithProgress(
    FileEntry entry, {
    String? customTargetDir,
  }) async {
    if (entry.isDir) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('暂不支持直接整目录下载，请进入目录选择文件')),
      );
      return;
    }
    final sourceMount =
        _mounts.where((m) => m.id == entry.mountId).firstOrNull ?? _activeMount;
    final targetDir =
        customTargetDir ?? RemoteStorageService.defaultLocalDownloadsRoot();
    final safeName = entry.name.replaceAll(RegExp(r'[/\\:*?"<>|]'), '_');
    final outPath = RemoteStorageService.joinLocalPath(targetDir, safeName);

    bool cancelled = false;
    final task = FileTransferTask(
      id: 'dl_${DateTime.now().millisecondsSinceEpoch}_${entry.name.hashCode}',
      name: entry.name,
      direction: FileTransferDirection.download,
      sourceLabel: sourceMount.name,
      targetLabel: '本机 Downloads',
      totalBytes: entry.size > 0 ? entry.size : 0,
      detailMessage: '正在解析下载直链...',
      onCancel: () => cancelled = true,
    );

    setState(() {
      _transferTasks.insert(0, task);
    });

    try {
      String dlUrl;
      Map<String, String> headers;
      if (entry.sourceKind == StorageSourceKind.server) {
        dlUrl = widget.appState.api.buildFileDownloadUrl(entry.path);
        headers = widget.appState.api.authHeaders;
      } else {
        final resolved = await _resolveEntryEndpoint(entry);
        dlUrl = resolved.url;
        headers = resolved.headers;
      }

      await RemoteStorageService.instance.downloadStreamWithProgress(
        uri: Uri.parse(dlUrl),
        headers: headers,
        destinationPath: outPath,
        expectedSizeHint: entry.size,
        isCancelled: () => cancelled,
        onProgress: (received, total, speed) {
          if (!mounted) return;
          setState(() {
            task.transferredBytes = received;
            if (total > 0) task.totalBytes = total;
            task.speedBytesPerSec = speed;
            task.detailMessage = '正在高速下载至本机...';
          });
        },
      );

      if (!mounted) return;
      setState(() {
        task.status = FileTransferStatus.completed;
        if (task.totalBytes <= 0) task.totalBytes = task.transferredBytes;
        task.transferredBytes = task.totalBytes;
        task.detailMessage = '✓ 已保存至 $outPath';
        task.localSavedPath = outPath;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('✅ 下载完成：$outPath')),
      );
      if (_activeMount.kind == StorageSourceKind.localCache) {
        await _loadDirectory(_listing?.path ?? _activeMount.rootPath);
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        task.status =
            cancelled ? FileTransferStatus.cancelled : FileTransferStatus.failed;
        task.speedBytesPerSec = 0;
        task.detailMessage = cancelled ? '已取消下载' : '下载失败：$e';
      });
      if (!cancelled) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('⚠️ 下载失败：$e')),
        );
      }
    }
  }

  /// Picks local files via Native File Picker (or cross-platform fallback) and uploads them to the current directory with real-time progress
  Future<void> _pickAndUploadFilesToCurrentMount() async {
    final filesToUpload =
        <({String name, String? path, Uint8List? bytes, int size})>[];

    final nativeList = await NativeUtilsChannelHub.pickSystemFiles(
      mediaOnly: false,
      allowMultiple: true,
    );
    if (nativeList != null) {
      if (nativeList.isEmpty) return;
      for (final item in nativeList) {
        final name = (item['name'] ?? '文件').toString();
        final path = item['path']?.toString();
        final rawB = item['bytes'];
        final bytes = (rawB is Uint8List && rawB.isNotEmpty) ? rawB : null;
        final size = (item['size'] as num?)?.toInt() ?? (bytes?.length ?? 0);
        if ((path != null && path.isNotEmpty) ||
            (bytes != null && bytes.isNotEmpty)) {
          filesToUpload.add((
            name: name,
            path: path,
            bytes: bytes,
            size: size,
          ));
        }
      }
    } else {
      if (!mounted) return;
      final selectedPaths = await showDialog<List<String>>(
        context: context,
        builder: (_) => const _LocalFileUploadPickerDialog(),
      );
      if (!mounted || selectedPaths == null || selectedPaths.isEmpty) return;
      for (final p in selectedPaths) {
        final f = File(p);
        if (await f.exists()) {
          final len = await f.length();
          final name = p.split(RegExp(r'[/\\]')).last;
          filesToUpload.add((name: name, path: p, bytes: null, size: len));
        }
      }
    }

    for (final f in filesToUpload) {
      await _startUploadFileWithProgress(
        fileName: f.name,
        localFilePath: f.path,
        rawBytes: f.bytes,
        expectedSize: f.size,
      );
    }
  }

  Future<void> _startUploadFileWithProgress({
    required String fileName,
    String? localFilePath,
    Uint8List? rawBytes,
    int expectedSize = 0,
    StorageMount? overrideTargetMount,
    String? overrideTargetDir,
    String sourceLabel = '本机文件',
  }) async {
    final targetMount = overrideTargetMount ?? _activeMount;
    final targetDir =
        overrideTargetDir ?? (_listing?.path ?? targetMount.rootPath);
    int totalSize = expectedSize > 0 ? expectedSize : (rawBytes?.length ?? 0);
    if (totalSize <= 0 && localFilePath != null && localFilePath.isNotEmpty) {
      try {
        totalSize = await File(localFilePath).length();
      } catch (_) {}
    }

    bool cancelled = false;
    final task = FileTransferTask(
      id: 'up_${DateTime.now().millisecondsSinceEpoch}_${fileName.hashCode}',
      name: fileName,
      direction: FileTransferDirection.upload,
      sourceLabel: sourceLabel,
      targetLabel: '${targetMount.name} (${targetDir.isEmpty ? "/" : targetDir})',
      totalBytes: totalSize,
      detailMessage: '正在准备上传数据流...',
      onCancel: () => cancelled = true,
    );

    setState(() {
      _transferTasks.insert(0, task);
    });

    try {
      await RemoteStorageService.instance.uploadWithProgress(
        targetMount: targetMount,
        targetDir: targetDir,
        fileName: fileName,
        localFilePath: localFilePath,
        rawBytes: rawBytes,
        serverApi: widget.appState.api,
        isCancelled: () => cancelled,
        onProgress: (sent, total, speed) {
          if (!mounted) return;
          setState(() {
            task.transferredBytes = sent;
            if (total > 0) task.totalBytes = total;
            task.speedBytesPerSec = speed;
            task.detailMessage = '正在上传至 ${targetMount.name}...';
          });
        },
      );

      if (!mounted) return;
      setState(() {
        task.status = FileTransferStatus.completed;
        if (task.totalBytes <= 0) task.totalBytes = task.transferredBytes;
        task.transferredBytes = task.totalBytes;
        task.detailMessage = '✓ 已成功上传至 ${targetMount.name}';
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('✅ 上传成功：$fileName')),
      );
      if (_activeMount.id == targetMount.id) {
        await _loadDirectory(_listing?.path ?? targetMount.rootPath);
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        task.status =
            cancelled ? FileTransferStatus.cancelled : FileTransferStatus.failed;
        task.speedBytesPerSec = 0;
        task.detailMessage = cancelled ? '已取消上传' : '上传失败：$e';
      });
      if (!cancelled) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('⚠️ 上传失败：$e')),
        );
      }
    }
  }

  /// Uploads a server file to 115 Cloud Drive (`/api/files/upload-115`) while tracking real-time upload progress in `_transferTasks`
  Future<void> _startUploadServerFileTo115WithProgress(FileEntry entry) async {
    final totalBytes = entry.size > 0 ? entry.size : 100;
    bool cancelled = false;
    final task = FileTransferTask(
      id: 'up115_${DateTime.now().millisecondsSinceEpoch}',
      name: entry.name,
      direction: FileTransferDirection.upload,
      sourceLabel: '流光服务端',
      targetLabel: '115 网盘',
      totalBytes: totalBytes,
      detailMessage: '正在提交 115 网盘上传任务...',
      onCancel: () => cancelled = true,
    );

    setState(() {
      _transferTasks.insert(0, task);
    });

    final startMs = DateTime.now().millisecondsSinceEpoch;
    try {
      if (Local115DirectService.instance.hasLocalCookie) {
        try {
          await widget.appState.api.login115WithCookie(
            Local115DirectService.instance.savedCookie,
          );
          await Local115DirectService.instance.ensureAccelerationFolderCid(
            syncToServerApi: widget.appState.api,
          );
        } catch (_) {}
      }
      await widget.appState.api.uploadFileTo115(entry.path);

      bool finished = false;
      for (int tick = 0; tick < 180; tick++) {
        if (cancelled) throw const ApiException('用户已取消');
        await Future<void>.delayed(const Duration(seconds: 1));
        final tasks = await widget.appState.api.fetchDownloadTasks();
        final match = tasks.where((t) {
          return t.outputFile == entry.path ||
              t.name.contains(entry.name) ||
              entry.name.contains(t.name);
        }).firstOrNull;

        if (match != null) {
          if (match.status == 'Uploading') {
            final pct = match.progress.clamp(2.0, 99.0);
            final sent = (totalBytes * (pct / 100.0)).round();
            final elapsedSec =
                ((DateTime.now().millisecondsSinceEpoch - startMs) / 1000.0)
                    .clamp(0.5, 86400.0);
            if (mounted) {
              setState(() {
                task.transferredBytes = sent;
                task.speedBytesPerSec =
                    match.speed > 0 ? match.speed : (sent / elapsedSec);
                task.detailMessage =
                    '正在上传至 115 网盘 (${pct.toStringAsFixed(1)}%)';
              });
            }
            continue;
          } else if (match.status == 'Failed') {
            throw ApiException(
              match.error.isEmpty ? '115 上传失败' : match.error,
            );
          }
        }

        if (tick >= 2 && Local115DirectService.instance.hasLocalCookie) {
          final found = await Local115DirectService.instance
              .findAndResolveDirectPlayUrl(keywords: [entry.name]);
          if (found != null) {
            finished = true;
            break;
          }
        }

        final simRatio = ((tick + 1) * 0.16).clamp(0.05, 0.92);
        final simSent = (totalBytes * simRatio).round();
        final elapsedSec =
            ((DateTime.now().millisecondsSinceEpoch - startMs) / 1000.0)
                .clamp(0.5, 86400.0);
        if (mounted) {
          setState(() {
            task.transferredBytes = simSent;
            task.speedBytesPerSec = simSent / elapsedSec;
            task.detailMessage = '服务端正在同步至 115 网盘...';
          });
        }
        if (tick >= 5 && !tasks.any((t) => t.status == 'Uploading')) {
          finished = true;
          break;
        }
      }

      if (finished && mounted) {
        final elapsedSec =
            ((DateTime.now().millisecondsSinceEpoch - startMs) / 1000.0)
                .clamp(0.5, 86400.0);
        setState(() {
          task.transferredBytes = totalBytes;
          task.speedBytesPerSec = totalBytes / elapsedSec;
          task.status = FileTransferStatus.completed;
          task.detailMessage = '✓ 已成功上传至 115 网盘';
        });
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('✅ 已上传至 115 网盘：${entry.name}')),
        );
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        task.status =
            cancelled ? FileTransferStatus.cancelled : FileTransferStatus.failed;
        task.speedBytesPerSec = 0;
        task.detailMessage = '上传 115 失败：$e';
      });
    }
  }

  /// Cross-mount transfer: downloads from source mount to temp file, then uploads to `targetMount` with live progress
  Future<void> _startCrossMountUploadWithProgress({
    required FileEntry entry,
    required StorageMount targetMount,
    required String targetDir,
  }) async {
    if (entry.sourceKind == StorageSourceKind.localCache) {
      await _startUploadFileWithProgress(
        fileName: entry.name,
        localFilePath: entry.path,
        expectedSize: entry.size,
        overrideTargetMount: targetMount,
        overrideTargetDir: targetDir,
        sourceLabel: '本机离线目录',
      );
      return;
    }

    final srcMount =
        _mounts.where((m) => m.id == entry.mountId).firstOrNull ?? _activeMount;
    final tmpPath =
        '${Directory.systemTemp.path}${Platform.pathSeparator}xup_${DateTime.now().millisecondsSinceEpoch}_${entry.name.replaceAll(RegExp(r'[/\\:*?"<>|]'), '_')}';

    bool cancelled = false;
    final task = FileTransferTask(
      id: 'xup_${DateTime.now().millisecondsSinceEpoch}',
      name: entry.name,
      direction: FileTransferDirection.upload,
      sourceLabel: srcMount.name,
      targetLabel: '${targetMount.name} ($targetDir)',
      totalBytes: entry.size,
      detailMessage: '阶段 1/2 · 正在读取源文件数据...',
      onCancel: () => cancelled = true,
    );
    setState(() {
      _transferTasks.insert(0, task);
    });

    try {
      final resolved = await _resolveEntryEndpoint(entry);
      await RemoteStorageService.instance.downloadStreamWithProgress(
        uri: Uri.parse(resolved.url),
        headers: resolved.headers,
        destinationPath: tmpPath,
        expectedSizeHint: entry.size,
        isCancelled: () => cancelled,
        onProgress: (rec, tot, spd) {
          if (!mounted) return;
          setState(() {
            task.transferredBytes = rec ~/ 2;
            if (tot > 0) task.totalBytes = tot;
            task.speedBytesPerSec = spd;
            task.detailMessage = '阶段 1/2 · 正在拉取源文件...';
          });
        },
      );

      await RemoteStorageService.instance.uploadWithProgress(
        targetMount: targetMount,
        targetDir: targetDir,
        fileName: entry.name,
        localFilePath: tmpPath,
        serverApi: widget.appState.api,
        isCancelled: () => cancelled,
        onProgress: (sent, tot, spd) {
          if (!mounted) return;
          setState(() {
            task.transferredBytes = (tot ~/ 2) + (sent ~/ 2);
            if (tot > 0) task.totalBytes = tot;
            task.speedBytesPerSec = spd;
            task.detailMessage = '阶段 2/2 · 正在上传至 ${targetMount.name}...';
          });
        },
      );

      try {
        await File(tmpPath).delete();
      } catch (_) {}

      if (!mounted) return;
      setState(() {
        task.status = FileTransferStatus.completed;
        task.transferredBytes = task.totalBytes;
        task.detailMessage = '✓ 已成功跨源上传至 ${targetMount.name}';
      });
      if (_activeMount.id == targetMount.id) {
        await _loadDirectory(_listing?.path ?? targetMount.rootPath);
      }
    } catch (e) {
      try {
        await File(tmpPath).delete();
      } catch (_) {}
      if (!mounted) return;
      setState(() {
        task.status =
            cancelled ? FileTransferStatus.cancelled : FileTransferStatus.failed;
        task.speedBytesPerSec = 0;
        task.detailMessage = '跨源上传失败：$e';
      });
    }
  }

  // ===========================================================================
  // Unified File Management Operations (Mkdir / Rename / Delete / Copy / Move)
  // ===========================================================================

  Future<void> _createFolderInActiveMount(String name) async {
    final trimmed = name.trim();
    if (trimmed.isEmpty) return;
    final mount = _activeMount;
    final curDir = _listing?.path ?? mount.rootPath;
    try {
      switch (mount.kind) {
        case StorageSourceKind.server:
          await widget.appState.api.createDirectory(_listing?.path ?? '', trimmed);
          break;
        case StorageSourceKind.alist:
          await RemoteStorageService.instance
              .createAlistFolder(mount, curDir, trimmed);
          break;
        case StorageSourceKind.webdav:
          await RemoteStorageService.instance
              .createWebdavFolder(mount, curDir, trimmed);
          break;
        case StorageSourceKind.smb:
          await SmbClientService.instance
              .createSmbFolder(mount, curDir, trimmed);
          break;
        case StorageSourceKind.cloud115:
          await Local115DirectService.instance
              .create115Folder(parentCid: curDir, name: trimmed);
          break;
        case StorageSourceKind.localCache:
          final dirPath = RemoteStorageService.joinLocalPath(curDir, trimmed);
          await Directory(dirPath).create(recursive: true);
          break;
      }
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('✓ 已新建文件夹：$trimmed')),
        );
      }
      await _loadDirectory(_listing?.path ?? '');
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('新建文件夹失败：$e')),
        );
      }
    }
  }

  Future<void> _renameEntryInActiveMount(
    FileEntry entry,
    String newName,
  ) async {
    final trimmed = newName.trim();
    if (trimmed.isEmpty || trimmed == entry.name) return;
    final mount =
        _mounts.where((m) => m.id == entry.mountId).firstOrNull ?? _activeMount;
    final replaceSuffix =
        mount.kind == StorageSourceKind.cloud115 &&
        !entry.isDir &&
        Local115DirectService.changes115FileSuffix(entry.name, trimmed);
    if (replaceSuffix) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('更换 115 文件后缀'),
          content: Text(
            '${entry.name}\n→ $trimmed\n\n'
            '新文件校验通过后，原件会移入 115 回收站。'
            '新文件的 ID 会变化，原分享链接和歌单引用可能失效。',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('确认更换'),
            ),
          ],
        ),
      );
      if (confirmed != true || !mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('正在创建并校验新文件…')));
    }
    var savedName = trimmed;
    try {
      switch (mount.kind) {
        case StorageSourceKind.server:
          await widget.appState.api.renameFile(entry.path, trimmed);
          break;
        case StorageSourceKind.alist:
          await RemoteStorageService.instance
              .renameAlistEntry(mount, entry.path, trimmed);
          break;
        case StorageSourceKind.webdav:
          final parent = RemoteStorageService.parentPathOf(entry.path);
          final dst = RemoteStorageService.joinPath(
            parent.isEmpty ? '/' : parent,
            trimmed,
          );
          await RemoteStorageService.instance.moveOrCopyWebdavEntry(
            mount: mount,
            srcPath: entry.path,
            dstPath: dst,
            isMove: true,
          );
          break;
        case StorageSourceKind.smb:
          final parent = RemoteStorageService.parentPathOf(entry.path);
          final dst = RemoteStorageService.joinPath(
            parent.isEmpty ? '/' : parent,
            trimmed,
          );
          await SmbClientService.instance.moveOrCopySmbEntry(
            mount: mount,
            srcVirtualPath: entry.path,
            dstVirtualPath: dst,
            isMove: true,
          );
          break;
        case StorageSourceKind.cloud115:
          final provider = Local115DirectService.instance;
          if (replaceSuffix) {
            await provider.replace115FileSuffix(entry, trimmed);
          } else {
            savedName = await provider.rename115File(
              fid: entry.fid115,
              currentName: entry.name,
              newName: trimmed,
              isDir: entry.isDir,
            );
          }
          break;
        case StorageSourceKind.localCache:
          final parentDir = File(entry.path).parent.path;
          final dstPath = RemoteStorageService.joinLocalPath(parentDir, trimmed);
          if (entry.isDir) {
            await Directory(entry.path).rename(dstPath);
          } else {
            await File(entry.path).rename(dstPath);
          }
          break;
      }
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('✓ 已重命名为：$savedName')));
      }
      await _loadDirectory(_listing?.path ?? '');
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('重命名失败：$e')));
        if (replaceSuffix && _activeMount.id == mount.id) {
          await _loadDirectory(_listing?.path ?? '');
        }
      }
    }
  }

  Future<void> _deleteEntriesInActiveMount(List<FileEntry> entries) async {
    if (entries.isEmpty) return;
    final mount = _activeMount;
    final curDir = _listing?.path ?? mount.rootPath;
    try {
      switch (mount.kind) {
        case StorageSourceKind.server:
          for (final e in entries) {
            await widget.appState.api.deleteFile(e.path);
          }
          break;
        case StorageSourceKind.alist:
          await RemoteStorageService.instance.deleteAlistEntries(
            mount,
            curDir,
            entries.map((e) => e.name).toList(),
          );
          break;
        case StorageSourceKind.webdav:
          for (final e in entries) {
            await RemoteStorageService.instance
                .deleteWebdavEntry(mount, e.path, isDir: e.isDir);
          }
          break;
        case StorageSourceKind.smb:
          for (final e in entries) {
            await SmbClientService.instance
                .deleteSmbEntry(mount, e.path, isDir: e.isDir);
          }
          break;
        case StorageSourceKind.cloud115:
          await Local115DirectService.instance.delete115Files(
            fids: entries.map((entry) => entry.fid115),
            parentCid: curDir,
          );
          break;
        case StorageSourceKind.localCache:
          for (final e in entries) {
            if (e.isDir) {
              await Directory(e.path).delete(recursive: true);
            } else {
              await File(e.path).delete();
            }
          }
          break;
      }
      if (mounted) {
        setState(() {
          _multiSelectMode = false;
          _selectedPaths.clear();
        });
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('🗑️ 已删除 ${entries.length} 个项目')),
        );
      }
      await _loadDirectory(_listing?.path ?? '');
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('删除失败：$e')),
        );
      }
    }
  }

  void _setClipboard(List<FileEntry> entries, {required bool isMove}) {
    if (entries.isEmpty) return;
    final mount = _activeMount;
    setState(() {
      _clipboard = FileClipboardItem(
        mountId: mount.id,
        sourceDirectory: _listing?.path ?? mount.rootPath,
        entries: entries,
        isMove: isMove,
      );
      _multiSelectMode = false;
      _selectedPaths.clear();
    });
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          '📋 已${isMove ? "剪切" : "复制"} ${entries.length} 个项目，进入目标目录后点击「粘贴到此处」',
        ),
      ),
    );
  }

  Future<void> _pasteClipboardToCurrentDirectory() async {
    final clip = _clipboard;
    if (clip == null) return;
    final dstMount = _activeMount;
    final dstDir = _listing?.path ?? dstMount.rootPath;

    if (clip.mountId == dstMount.id) {
      try {
        switch (dstMount.kind) {
          case StorageSourceKind.alist:
            await RemoteStorageService.instance.copyOrMoveAlistEntries(
              mount: dstMount,
              srcDir: clip.sourceDirectory,
              dstDir: dstDir,
              names: clip.entries.map((e) => e.name).toList(),
              isMove: clip.isMove,
            );
            setState(() => _clipboard = null);
            await _loadDirectory(dstDir);
            return;
          case StorageSourceKind.webdav:
            for (final e in clip.entries) {
              final dstPath = RemoteStorageService.joinPath(dstDir, e.name);
              await RemoteStorageService.instance.moveOrCopyWebdavEntry(
                mount: dstMount,
                srcPath: e.path,
                dstPath: dstPath,
                isMove: clip.isMove,
              );
            }
            setState(() => _clipboard = null);
            await _loadDirectory(dstDir);
            return;
          case StorageSourceKind.smb:
            for (final e in clip.entries) {
              final dstPath = RemoteStorageService.joinPath(dstDir, e.name);
              await SmbClientService.instance.moveOrCopySmbEntry(
                mount: dstMount,
                srcVirtualPath: e.path,
                dstVirtualPath: dstPath,
                isMove: clip.isMove,
              );
            }
            setState(() => _clipboard = null);
            await _loadDirectory(dstDir);
            return;
          case StorageSourceKind.localCache:
            for (final e in clip.entries) {
              final dstPath = RemoteStorageService.joinLocalPath(dstDir, e.name);
              if (clip.isMove) {
                if (e.isDir) {
                  await Directory(e.path).rename(dstPath);
                } else {
                  await File(e.path).rename(dstPath);
                }
              } else if (!e.isDir) {
                await File(e.path).copy(dstPath);
              }
            }
            setState(() => _clipboard = null);
            await _loadDirectory(dstDir);
            return;
          case StorageSourceKind.cloud115:
            await Local115DirectService.instance.copyOrMove115Entries(
              fids: clip.entries.map((e) => e.fid115.isNotEmpty ? e.fid115 : e.path),
              targetCid: dstDir,
              isMove: clip.isMove,
            );
            setState(() => _clipboard = null);
            await _loadDirectory(dstDir);
            return;
          default:
            break;
        }
      } catch (e) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('粘贴失败：$e')),
          );
        }
        return;
      }
    }

    // Cross-mount paste via streaming download/upload with progress!
    final files = clip.entries.where((e) => !e.isDir).toList();
    if (files.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('跨存储源暂仅支持复制/上传文件')),
      );
      return;
    }
    setState(() => _clipboard = null);
    for (final entry in files) {
      if (dstMount.kind == StorageSourceKind.localCache) {
        unawaited(_startDownloadFileWithProgress(entry, customTargetDir: dstDir));
      } else {
        unawaited(
          _startCrossMountUploadWithProgress(
            entry: entry,
            targetMount: dstMount,
            targetDir: dstDir,
          ),
        );
      }
    }
  }

  // ===========================================================================
  // Bookmarks, Filtering & Sorting
  // ===========================================================================

  bool get _isCurrentDirBookmarked {
    final mount = _activeMount;
    final curPath = _listing?.path ?? mount.rootPath;
    return _bookmarkedRecords.any((rec) {
      final parts = rec.split('::');
      return parts.length >= 3 &&
          parts[0] == mount.id &&
          parts.sublist(2).join('::') == curPath;
    });
  }

  Future<void> _toggleCurrentDirBookmark() async {
    final mount = _activeMount;
    final curPath = _listing?.path ?? mount.rootPath;
    final title = switch (mount.kind) {
      StorageSourceKind.cloud115 =>
        _cloud115Breadcrumbs.lastOrNull?.name ?? '115目录',
      _ => curPath
              .split(RegExp(r'[/\\]'))
              .where((s) => s.isNotEmpty)
              .lastOrNull ??
          mount.name,
    };
    setState(() {
      final idx = _bookmarkedRecords.indexWhere((rec) {
        final parts = rec.split('::');
        return parts.length >= 3 &&
            parts[0] == mount.id &&
            parts.sublist(2).join('::') == curPath;
      });
      if (idx >= 0) {
        _bookmarkedRecords.removeAt(idx);
      } else {
        _bookmarkedRecords.insert(0, '${mount.id}::$title::$curPath');
      }
    });
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList(_prefBookmarksKey, _bookmarkedRecords);
    } catch (_) {}
  }

  List<FileEntry> _getFilteredAndSortedEntries(List<FileEntry> raw) {
    final kw = _searchFilter.trim().toLowerCase();
    final filtered = raw.where((e) {
      if (kw.isNotEmpty && !e.name.toLowerCase().contains(kw)) {
        return false;
      }
      if (e.isDir) return true;
      switch (_categoryFilter) {
        case 'video':
          return e.isVideo;
        case 'audio':
          return e.isAudio;
        case 'image':
          return e.isImage;
        case 'doc':
          return e.isTextPreviewable || e.isArchive;
        case 'all':
        default:
          return true;
      }
    }).toList();

    filtered.sort((a, b) {
      if (a.isDir != b.isDir) {
        return a.isDir ? -1 : 1;
      }
      switch (_sortMode) {
        case 'size_desc':
          return b.size.compareTo(a.size);
        case 'name_asc':
          return a.name.toLowerCase().compareTo(b.name.toLowerCase());
        case 'type_asc':
          final cmp = a.normalizedExt.compareTo(b.normalizedExt);
          return cmp != 0
              ? cmp
              : a.name.toLowerCase().compareTo(b.name.toLowerCase());
        case 'time_desc':
        default:
          return b.modTime.compareTo(a.modTime);
      }
    });
    return filtered;
  }

  // ===========================================================================
  // Dialogs: Mount AList/WebDAV, Transfer Center, Remote Download, Action Sheet
  // ===========================================================================

  Future<void> _showMountStorageDialog({StorageMount? existing}) async {
    var kind = existing?.kind ?? StorageSourceKind.alist;
    if (kind != StorageSourceKind.alist &&
        kind != StorageSourceKind.webdav &&
        kind != StorageSourceKind.smb) {
      kind = StorageSourceKind.alist;
    }
    final nameCtrl = TextEditingController(text: existing?.name ?? '');
    final urlCtrl = TextEditingController(
      text: existing?.baseUrl ??
          (kind == StorageSourceKind.smb
              ? 'smb://192.168.1.10'
              : 'http://192.168.1.10:5244'),
    );
    final userCtrl = TextEditingController(text: existing?.username ?? '');
    final passCtrl = TextEditingController(text: existing?.password ?? '');
    final tokenCtrl = TextEditingController(text: existing?.token ?? '');
    final rootCtrl = TextEditingController(text: existing?.rootPath ?? '/');

    await showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModalState) {
          return AlertDialog(
            backgroundColor: VideoPlatformTheme.bgElevated,
            title: Row(
              children: [
                Icon(
                  Icons.cloud_sync_rounded,
                  color: VideoPlatformTheme.accent,
                  size: 20,
                ),
                const SizedBox(width: 8),
                Text(
                  existing == null
                      ? '挂载远程存储 (AList / WebDAV / SMB)'
                      : '编辑挂载：${existing.name}',
                  style: const TextStyle(fontSize: 15.5),
                ),
              ],
            ),
            content: SizedBox(
              width: 560,
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        const Text('协议类型：', style: TextStyle(fontSize: 13)),
                        ChoiceChip(
                          label: const Text('AList / OpenList'),
                          selected: kind == StorageSourceKind.alist,
                          onSelected: (_) {
                            setModalState(() {
                              kind = StorageSourceKind.alist;
                              if (urlCtrl.text ==
                                      'http://192.168.1.10:5244/dav' ||
                                  urlCtrl.text == 'smb://192.168.1.10') {
                                urlCtrl.text = 'http://192.168.1.10:5244';
                              }
                            });
                          },
                        ),
                        ChoiceChip(
                          label: const Text('WebDAV 网盘'),
                          selected: kind == StorageSourceKind.webdav,
                          onSelected: (_) {
                            setModalState(() {
                              kind = StorageSourceKind.webdav;
                              if (urlCtrl.text == 'http://192.168.1.10:5244' ||
                                  urlCtrl.text == 'smb://192.168.1.10') {
                                urlCtrl.text = 'http://192.168.1.10:5244/dav';
                              }
                            });
                          },
                        ),
                        ChoiceChip(
                          label: const Text('SMB 局域网共享 (NAS/Win)'),
                          selected: kind == StorageSourceKind.smb,
                          onSelected: (_) {
                            setModalState(() {
                              kind = StorageSourceKind.smb;
                              if (urlCtrl.text == 'http://192.168.1.10:5244' ||
                                  urlCtrl.text ==
                                      'http://192.168.1.10:5244/dav') {
                                urlCtrl.text = 'smb://192.168.1.10';
                              }
                            });
                          },
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: nameCtrl,
                      decoration: const InputDecoration(
                        labelText:
                            '显示名称（例如：家庭 NAS SMB / 群晖 WebDAV / 家庭 AList）',
                      ),
                    ),
                    const SizedBox(height: 10),
                    TextField(
                      controller: urlCtrl,
                      decoration: InputDecoration(
                        labelText: switch (kind) {
                          StorageSourceKind.alist =>
                            'AList 地址（如 http://192.168.1.10:5244）',
                          StorageSourceKind.webdav =>
                            'WebDAV 完整地址（如 http://192.168.1.10:5244/dav）',
                          StorageSourceKind.smb =>
                            'SMB 服务器地址（如 smb://192.168.1.10 或 smb://192.168.1.10/Movies）',
                          _ => '服务器地址',
                        },
                      ),
                    ),
                    const SizedBox(height: 10),
                    Row(
                      children: [
                        Expanded(
                          child: TextField(
                            controller: userCtrl,
                            decoration: const InputDecoration(
                              labelText: '用户名（游客留空）',
                            ),
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: TextField(
                            controller: passCtrl,
                            obscureText: true,
                            decoration: const InputDecoration(
                              labelText: '密码（选填）',
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    Row(
                      children: [
                        Expanded(
                          child: TextField(
                            controller: rootCtrl,
                            decoration: InputDecoration(
                              labelText: kind == StorageSourceKind.smb
                                  ? '默认共享路径（填 / 自动列出全部共享，或填 /Movies）'
                                  : '默认初始目录（默认 /）',
                            ),
                          ),
                        ),
                        if (kind == StorageSourceKind.alist) ...[
                          const SizedBox(width: 10),
                          Expanded(
                            child: TextField(
                              controller: tokenCtrl,
                              decoration: const InputDecoration(
                                labelText: 'AList Token（选填）',
                              ),
                            ),
                          ),
                        ] else if (kind == StorageSourceKind.smb) ...[
                          const SizedBox(width: 10),
                          Expanded(
                            child: TextField(
                              controller: tokenCtrl,
                              decoration: const InputDecoration(
                                labelText: '域 / 工作组（选填，通常留空）',
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ],
                ),
              ),
            ),
            actions: [
              if (existing != null && !existing.isBuiltIn)
                TextButton(
                  style: TextButton.styleFrom(
                    foregroundColor: VideoPlatformTheme.danger,
                  ),
                  onPressed: () async {
                    Navigator.of(ctx).pop();
                    setState(() {
                      _mounts.removeWhere((m) => m.id == existing.id);
                    });
                    await _persistCustomMounts();
                    if (_activeMountId == existing.id) {
                      await _switchMount('builtin_server');
                    }
                  },
                  child: const Text('卸载此存储'),
                ),
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(),
                child: const Text('取消'),
              ),
              FilledButton.icon(
                onPressed: () async {
                  final rawUrl = urlCtrl.text.trim();
                  if (rawUrl.isEmpty) return;
                  final host = Uri.tryParse(
                        RemoteStorageService.cleanBaseUrl(rawUrl),
                      )?.host ??
                      '远程盘';
                  final cleanName = nameCtrl.text.trim().isEmpty
                      ? '${kind.title} ($host)'
                      : nameCtrl.text.trim();
                  final newMount = StorageMount(
                    id: existing?.id ??
                        'mount_${DateTime.now().millisecondsSinceEpoch}',
                    name: cleanName,
                    kind: kind,
                    baseUrl: rawUrl,
                    username: userCtrl.text.trim(),
                    password: passCtrl.text,
                    token: tokenCtrl.text.trim(),
                    rootPath: rootCtrl.text.trim().isEmpty
                        ? '/'
                        : RemoteStorageService.normalizePath(
                            rootCtrl.text.trim(),
                          ),
                  );
                  Navigator.of(ctx).pop();
                  setState(() {
                    final idx =
                        _mounts.indexWhere((m) => m.id == newMount.id);
                    if (idx >= 0) {
                      _mounts[idx] = newMount;
                    } else {
                      _mounts.add(newMount);
                    }
                  });
                  await _persistCustomMounts();
                  await _switchMount(newMount.id);
                },
                icon: const Icon(Icons.check_rounded, size: 16),
                label: const Text('保存并立即打开'),
              ),
            ],
          );
        },
      ),
    );
  }

  Future<void> _showTransferCenterDialog() async {
    await showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModalState) {
          return AlertDialog(
            backgroundColor: VideoPlatformTheme.bgElevated,
            title: Row(
              children: [
                Icon(
                  Icons.swap_vert_circle_rounded,
                  color: VideoPlatformTheme.accent,
                  size: 20,
                ),
                const SizedBox(width: 8),
                Text(
                  '文件上传与下载进度中心 (${_transferTasks.length})',
                  style: const TextStyle(fontSize: 15.5),
                ),
                const Spacer(),
                if (_transferTasks.isNotEmpty)
                  TextButton(
                    onPressed: () {
                      setState(() {
                        _transferTasks.removeWhere(
                          (t) => t.status != FileTransferStatus.running,
                        );
                      });
                      setModalState(() {});
                    },
                    child: const Text('清理已完成'),
                  ),
              ],
            ),
            content: SizedBox(
              width: 680,
              height: 420,
              child: _transferTasks.isEmpty
                  ? Center(
                      child: Text(
                        '当前暂无上传或下载任务',
                        style: TextStyle(color: VideoPlatformTheme.textMuted),
                      ),
                    )
                  : ListView.separated(
                      itemCount: _transferTasks.length,
                      separatorBuilder: (_, __) => const SizedBox(height: 8),
                      itemBuilder: (_, idx) {
                        final t = _transferTasks[idx];
                        final isUpload =
                            t.direction == FileTransferDirection.upload;
                        return Container(
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: VideoPlatformTheme.bgCard,
                            borderRadius: BorderRadius.circular(8),
                            border: Border.all(
                              color: VideoPlatformTheme.borderSubtle,
                            ),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  Icon(
                                    isUpload
                                        ? Icons.arrow_circle_up_rounded
                                        : Icons.arrow_circle_down_rounded,
                                    color: t.status == FileTransferStatus.failed
                                        ? VideoPlatformTheme.danger
                                        : (t.status ==
                                                FileTransferStatus.completed
                                            ? const Color(0xFF22C55E)
                                            : VideoPlatformTheme.accent),
                                    size: 20,
                                  ),
                                  const SizedBox(width: 8),
                                  Expanded(
                                    child: Text(
                                      '[${t.direction.label}] ${t.name}',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        fontSize: 13.5,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                  ),
                                  Text(
                                    '${t.percentText} · ${t.formattedSpeed}',
                                    style: TextStyle(
                                      fontSize: 12.5,
                                      fontWeight: FontWeight.w700,
                                      color: VideoPlatformTheme.accent,
                                    ),
                                  ),
                                  if (t.status ==
                                      FileTransferStatus.running) ...[
                                    const SizedBox(width: 8),
                                    TextButton(
                                      onPressed: () {
                                        t.onCancel?.call();
                                        setModalState(() {});
                                      },
                                      child: const Text('取消'),
                                    ),
                                  ],
                                ],
                              ),
                              const SizedBox(height: 6),
                              ClipRRect(
                                borderRadius: BorderRadius.circular(4),
                                child: LinearProgressIndicator(
                                  value: t.progress,
                                  minHeight: 6,
                                  color: t.status == FileTransferStatus.failed
                                      ? VideoPlatformTheme.danger
                                      : (t.status ==
                                              FileTransferStatus.completed
                                          ? const Color(0xFF22C55E)
                                          : VideoPlatformTheme.accent),
                                  backgroundColor:
                                      VideoPlatformTheme.borderSubtle,
                                ),
                              ),
                              const SizedBox(height: 6),
                              Row(
                                children: [
                                  Expanded(
                                    child: Text(
                                      '${t.sourceLabel} → ${t.targetLabel} · ${t.detailMessage}',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 11.5,
                                        color: VideoPlatformTheme.textMuted,
                                      ),
                                    ),
                                  ),
                                  Text(
                                    t.formattedBytesProgress,
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      color: VideoPlatformTheme.textSecondary,
                                    ),
                                  ),
                                ],
                              ),
                            ],
                          ),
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
          );
        },
      ),
    );
  }

  Future<void> _showRemoteUrlDownloadDialog() async {
    final urlCtrl = TextEditingController();
    final nameCtrl = TextEditingController();
    bool isSubmitting115 = false;
    String? dialogError;
    await showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          backgroundColor: VideoPlatformTheme.bgElevated,
          title: const Text(
            '远程链接离线下载 (支持 HTTP / M3U8 / 磁力链)',
            style: TextStyle(fontSize: 15.5),
          ),
          content: SizedBox(
            width: 480,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                TextField(
                  controller: urlCtrl,
                  autofocus: true,
                  decoration: const InputDecoration(
                    labelText: '下载链接 (https://... 或 .m3u8 或 magnet:?xt=...)',
                  ),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: nameCtrl,
                  decoration: const InputDecoration(
                    labelText: '保存文件名（选填，留空自动识别）',
                  ),
                ),
                if (dialogError != null) ...[
                  const SizedBox(height: 10),
                  Text(
                    dialogError!,
                    style: TextStyle(
                      color: VideoPlatformTheme.danger,
                      fontSize: 12,
                    ),
                  ),
                ],
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed:
                  isSubmitting115 ? null : () => Navigator.of(ctx).pop(),
              child: const Text('取消'),
            ),
            OutlinedButton.icon(
              onPressed: isSubmitting115
                  ? null
                  : () async {
                      final rawUrl = urlCtrl.text.trim();
                      if (rawUrl.isEmpty) {
                        setDialogState(() => dialogError = '请输入下载链接');
                        return;
                      }
                      final customName = nameCtrl.text.trim();
                      final resolvedName = customName.isNotEmpty
                          ? customName
                          : (Uri.tryParse(rawUrl)?.pathSegments.lastOrNull ??
                              '离线下载_${DateTime.now().millisecondsSinceEpoch ~/ 1000}');
                      setDialogState(() {
                        isSubmitting115 = true;
                        dialogError = null;
                      });
                      final res = await trigger115CloudDownload(
                        context: context,
                        api: widget.appState.api,
                        downloadUrl: rawUrl,
                        fileName: resolvedName,
                      );
                      if (res.ok) {
                        await widget.appState.refreshDownloadTasks(
                          silent: true,
                        );
                        if (ctx.mounted) Navigator.of(ctx).pop();
                      } else {
                        if (ctx.mounted) {
                          setDialogState(() {
                            isSubmitting115 = false;
                            dialogError = res.message;
                          });
                        }
                      }
                    },
              icon: isSubmitting115
                  ? const SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.cloud_download_rounded, size: 16),
              label: Text(isSubmitting115 ? '115提交中...' : '115云下载'),
            ),
            FilledButton.icon(
              onPressed: isSubmitting115
                  ? null
                  : () async {
                      final rawUrl = urlCtrl.text.trim();
                      if (rawUrl.isEmpty) {
                        setDialogState(() => dialogError = '请输入下载链接');
                        return;
                      }
              final customName = nameCtrl.text.trim();
              Navigator.of(ctx).pop();
              final resolvedName = customName.isNotEmpty
                  ? customName
                  : (Uri.tryParse(rawUrl)?.pathSegments.lastOrNull ??
                      '离线下载_${DateTime.now().millisecondsSinceEpoch ~/ 1000}');
              if (_activeMount.kind == StorageSourceKind.localCache &&
                  rawUrl.startsWith('http') &&
                  !rawUrl.toLowerCase().contains('.m3u8')) {
                await _startDownloadFileWithProgress(
                  FileEntry(
                    name: resolvedName,
                    path: rawUrl,
                    size: 0,
                    modTime: '',
                    isDir: false,
                    isMp4: resolvedName.toLowerCase().endsWith('.mp4'),
                    ext: '',
                    mountId: 'builtin_local',
                    sourceKind: StorageSourceKind.alist,
                    rawDownloadUrl: rawUrl,
                  ),
                  customTargetDir: _listing?.path,
                );
                return;
              }
              try {
                await widget.appState.api.createDownloadTask(
                  url: rawUrl,
                  name: resolvedName,
                );
                if (mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(content: Text('⬇️ 已提交服务端离线下载任务：$resolvedName')),
                  );
                }
              } catch (e) {
                if (mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(content: Text('提交离线下载失败：$e')),
                  );
                }
              }
            },
            icon: const Icon(Icons.download_rounded, size: 16),
            label: const Text('开始下载'),
          ),
        ],
        ),
      ),
    );
  }

  Future<void> _showMkdirDialog() async {
    final ctrl = TextEditingController();
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: VideoPlatformTheme.bgElevated,
        title: Text(
          '在「${_activeMount.name}」新建文件夹',
          style: const TextStyle(fontSize: 15.5),
        ),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          decoration: const InputDecoration(hintText: '请输入文件夹名称'),
          onSubmitted: (v) {
            Navigator.of(ctx).pop();
            _createFolderInActiveMount(v);
          },
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () {
              Navigator.of(ctx).pop();
              _createFolderInActiveMount(ctrl.text);
            },
            child: const Text('创建'),
          ),
        ],
      ),
    );
  }

  Future<void> _showRenameDialog(FileEntry entry) async {
    var input = entry.name;
    final newName = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: VideoPlatformTheme.bgElevated,
        title: const Text('重命名', style: TextStyle(fontSize: 15.5)),
        content: TextFormField(
          initialValue: entry.name,
          autofocus: true,
          decoration: const InputDecoration(hintText: '请输入新名称'),
          onChanged: (value) => input = value,
          onFieldSubmitted: (value) => Navigator.of(ctx).pop(value),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(input),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    if (mounted && newName != null) {
      await _renameEntryInActiveMount(entry, newName);
    }
  }

  Future<void> _showFileActionSheet(FileEntry entry) async {
    final otherUploadTargets = _mounts
        .where(
          (m) =>
              m.id != entry.mountId &&
              (m.kind == StorageSourceKind.alist ||
                  m.kind == StorageSourceKind.webdav ||
                  m.kind == StorageSourceKind.server),
        )
        .toList();

    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: VideoPlatformTheme.bgElevated,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (ctx) {
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(
                      _iconForEntry(entry),
                      color: _colorForEntry(entry),
                      size: 26,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            entry.name,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 14.5,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            '${entry.formattedSize} · ${entry.modTime} · ${entry.path}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11.5,
                              color: VideoPlatformTheme.textMuted,
                            ),
                          ),
                        ],
                      ),
                    ),
                    IconButton(
                      onPressed: () => Navigator.of(ctx).pop(),
                      icon: const Icon(Icons.close_rounded, size: 20),
                    ),
                  ],
                ),
                const Divider(height: 18),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    if (entry.isDir) ...[
                      FilledButton.icon(
                        onPressed: () {
                          Navigator.of(ctx).pop();
                          _loadDirectory(entry.path, folderTitleHint: entry.name);
                        },
                        icon: const Icon(Icons.folder_open_rounded, size: 16),
                        label: const Text('打开文件夹'),
                      ),
                      FilledButton.icon(
                        style: FilledButton.styleFrom(
                          backgroundColor: VideoPlatformTheme.accent,
                          foregroundColor: Colors.white,
                        ),
                        onPressed: () async {
                          Navigator.of(ctx).pop();
                          final mount = _mounts
                                  .where((m) => m.id == entry.mountId)
                                  .firstOrNull ??
                              _activeMount;
                          final count = await _musicController
                              .scanAndPlayFoldersOrArchives(
                            sources: [
                              SavedMusicFolderItem(
                                mountId: mount.id,
                                mountName: mount.name,
                                sourceKind: mount.kind,
                                path: entry.path,
                                title: entry.name,
                                isArchive: false,
                              ),
                            ],
                            shuffle: true,
                            includeSubfolders: true,
                          );
                          if (!mounted) return;
                          if (count > 0) {
                            await _showCloudMusicFullscreenModal();
                          } else {
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(
                                content: Text('「${entry.name}」下未找到音乐文件'),
                              ),
                            );
                          }
                        },
                        icon: const Icon(Icons.shuffle_rounded, size: 16),
                        label: const Text('随机播放此文件夹音乐 (含子目录/压缩包)'),
                      ),
                      FilledButton.tonalIcon(
                        onPressed: () async {
                          Navigator.of(ctx).pop();
                          final mount = _mounts
                                  .where((m) => m.id == entry.mountId)
                                  .firstOrNull ??
                              _activeMount;
                          final count = await _musicController
                              .scanAndPlayFoldersOrArchives(
                            sources: [
                              SavedMusicFolderItem(
                                mountId: mount.id,
                                mountName: mount.name,
                                sourceKind: mount.kind,
                                path: entry.path,
                                title: entry.name,
                                isArchive: false,
                              ),
                            ],
                            shuffle: false,
                            includeSubfolders: true,
                          );
                          if (!mounted) return;
                          if (count > 0) {
                            await _showCloudMusicFullscreenModal();
                          }
                        },
                        icon: const Icon(Icons.album_rounded, size: 16),
                        label: const Text('顺序播放此文件夹音乐'),
                      ),
                      OutlinedButton.icon(
                        onPressed: () async {
                          Navigator.of(ctx).pop();
                          final mount = _mounts
                                  .where((m) => m.id == entry.mountId)
                                  .firstOrNull ??
                              _activeMount;
                          await _musicController.addOrToggleSavedMusicFolder(
                            SavedMusicFolderItem(
                              mountId: mount.id,
                              mountName: mount.name,
                              sourceKind: mount.kind,
                              path: entry.path,
                              title: entry.name,
                              isArchive: false,
                            ),
                          );
                          if (!mounted) return;
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(
                              content: Text('⭐ 已更新常用音乐目录：${entry.name}'),
                            ),
                          );
                        },
                        icon: const Icon(Icons.star_rounded, size: 16),
                        label: const Text('存为音乐播放器常用目录'),
                      ),
                    ],
                    if (!entry.isDir && entry.isStreamableMusicArchive) ...[
                      FilledButton.icon(
                        style: FilledButton.styleFrom(
                          backgroundColor: VideoPlatformTheme.accent,
                          foregroundColor: Colors.white,
                        ),
                        onPressed: () {
                          Navigator.of(ctx).pop();
                          _handleDirectEntryClick(entry);
                        },
                        icon: const Icon(Icons.folder_zip_rounded, size: 16),
                        label: const Text('浏览/播放压缩包内音乐'),
                      ),
                      FilledButton.tonalIcon(
                        onPressed: () async {
                          Navigator.of(ctx).pop();
                          final count = await _musicController.playArchiveMusic(
                            archiveEntry: entry,
                            shuffle: true,
                            mounts: _mounts,
                          );
                          if (!mounted) return;
                          if (count > 0) {
                            await _showCloudMusicFullscreenModal();
                          }
                        },
                        icon: const Icon(Icons.shuffle_rounded, size: 16),
                        label: const Text('随机播放压缩包内音乐'),
                      ),
                    ],
                    if (!entry.isDir && entry.isAudio) ...[
                      FilledButton.icon(
                        style: FilledButton.styleFrom(
                          backgroundColor: VideoPlatformTheme.accent,
                          foregroundColor: Colors.white,
                        ),
                        onPressed: () {
                          Navigator.of(ctx).pop();
                          _handleDirectEntryClick(entry);
                        },
                        icon: const Icon(Icons.album_rounded, size: 16),
                        label: const Text('黑胶音乐厅播放'),
                      ),
                      FilledButton.tonalIcon(
                        onPressed: () {
                          Navigator.of(ctx).pop();
                          _handleDirectEntryClick(entry, inMiniPlayer: true);
                        },
                        icon: const Icon(Icons.music_note_rounded, size: 16),
                        label: const Text('底部常驻后台播放'),
                      ),
                      OutlinedButton.icon(
                        onPressed: () {
                          Navigator.of(ctx).pop();
                          _musicController.addToQueue(
                            entry,
                            playNext: true,
                            directoryEntries: _listing?.entries,
                            mounts: _mounts,
                          );
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(
                              content: Text('⏭️ 已设为下一首播放：${entry.name}'),
                            ),
                          );
                        },
                        icon: const Icon(Icons.playlist_play_rounded, size: 16),
                        label: const Text('下一首播放'),
                      ),
                      OutlinedButton.icon(
                        onPressed: () {
                          Navigator.of(ctx).pop();
                          _musicController.addToQueue(
                            entry,
                            playNext: false,
                            directoryEntries: _listing?.entries,
                            mounts: _mounts,
                          );
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(
                              content: Text('➕ 已加入音乐播放队列：${entry.name}'),
                            ),
                          );
                        },
                        icon: const Icon(Icons.playlist_add_rounded, size: 16),
                        label: const Text('加入播放队列'),
                      ),
                    ],
                    if (!entry.isDir && entry.isVideo) ...[
                      FilledButton.icon(
                        onPressed: () {
                          Navigator.of(ctx).pop();
                          _handleDirectEntryClick(entry);
                        },
                        icon: const Icon(Icons.play_arrow_rounded, size: 16),
                        label: const Text('立即播放'),
                      ),
                      OutlinedButton.icon(
                        onPressed: () {
                          Navigator.of(ctx).pop();
                          _handleDirectEntryClick(entry, inMiniPlayer: true);
                        },
                        icon: const Icon(
                          Icons.picture_in_picture_alt_rounded,
                          size: 16,
                        ),
                        label: const Text('小窗悬浮播放'),
                      ),
                    ],
                    if (!entry.isDir &&
                        (entry.isImage || entry.isTextPreviewable))
                      FilledButton.icon(
                        onPressed: () {
                          Navigator.of(ctx).pop();
                          _handleDirectEntryClick(entry);
                        },
                        icon: const Icon(Icons.visibility_outlined, size: 16),
                        label: const Text('预览内容'),
                      ),
                    if (!entry.isDir) ...[
                      FilledButton.tonalIcon(
                        onPressed: () {
                          Navigator.of(ctx).pop();
                          _openEntryWithSystemApp(entry, showChooser: false);
                        },
                        icon: const Icon(Icons.open_in_new_rounded, size: 16),
                        label: const Text('用默认软件打开'),
                      ),
                      OutlinedButton.icon(
                        onPressed: () {
                          Navigator.of(ctx).pop();
                          _openEntryWithSystemApp(entry, showChooser: true);
                        },
                        icon: const Icon(Icons.apps_rounded, size: 16),
                        label: const Text('选择关联软件打开'),
                      ),
                    ],
                    if (entry.sourceKind == StorageSourceKind.localCache)
                      OutlinedButton.icon(
                        onPressed: () async {
                          Navigator.of(ctx).pop();
                          await NativeUtilsChannelHub.revealOrOpenLocalPath(
                            entry.path,
                            isDirectory: entry.isDir,
                          );
                        },
                        icon: const Icon(Icons.folder_open_rounded, size: 16),
                        label: Text(
                          Platform.isMacOS
                              ? '在访达中显示'
                              : (entry.isDir ? '在系统文件夹打开' : '打开所在位置'),
                        ),
                      ),
                    if (!entry.isDir &&
                        entry.sourceKind != StorageSourceKind.localCache)
                      FilledButton.tonalIcon(
                        onPressed: () {
                          Navigator.of(ctx).pop();
                          _startDownloadFileWithProgress(entry);
                        },
                        icon: const Icon(Icons.download_rounded, size: 16),
                        label: const Text('下载到本机 (显示实时进度)'),
                      ),
                    if (!entry.isDir &&
                        entry.sourceKind == StorageSourceKind.server) ...[
                      OutlinedButton.icon(
                        onPressed: () {
                          Navigator.of(ctx).pop();
                          _startUploadServerFileTo115WithProgress(entry);
                        },
                        icon: const Icon(Icons.cloud_upload_outlined, size: 16),
                        label: const Text('上传到 115 网盘 (显示进度)'),
                      ),
                      if (!entry.isMp4 && entry.isVideo)
                        OutlinedButton.icon(
                          onPressed: () async {
                            Navigator.of(ctx).pop();
                            try {
                              await widget.appState.api
                                  .convertFileToMp4(entry.path);
                              if (mounted) {
                                ScaffoldMessenger.of(context).showSnackBar(
                                  const SnackBar(
                                    content: Text('已提交后台无损转封装 MP4 任务'),
                                  ),
                                );
                              }
                            } catch (e) {
                              if (mounted) {
                                ScaffoldMessenger.of(context).showSnackBar(
                                  SnackBar(content: Text('转码失败：$e')),
                                );
                              }
                            }
                          },
                          icon: const Icon(
                            Icons.video_file_outlined,
                            size: 16,
                          ),
                          label: const Text('无损转封装 MP4'),
                        ),
                    ],
                    for (final targetMount in otherUploadTargets)
                      if (!entry.isDir)
                        OutlinedButton.icon(
                          onPressed: () {
                            Navigator.of(ctx).pop();
                            _startCrossMountUploadWithProgress(
                              entry: entry,
                              targetMount: targetMount,
                              targetDir: targetMount.rootPath,
                            );
                          },
                          icon: const Icon(Icons.upload_file_rounded, size: 16),
                          label: Text('上传至「${targetMount.name}」'),
                        ),
                    OutlinedButton.icon(
                      onPressed: () {
                        Navigator.of(ctx).pop();
                        _showRenameDialog(entry);
                      },
                      icon: const Icon(
                        Icons.drive_file_rename_outline,
                        size: 16,
                      ),
                      label: const Text('重命名'),
                    ),
                    OutlinedButton.icon(
                      onPressed: () {
                        Navigator.of(ctx).pop();
                        _setClipboard([entry], isMove: false);
                      },
                      icon: const Icon(Icons.copy_rounded, size: 16),
                      label: const Text('复制'),
                    ),
                    OutlinedButton.icon(
                      onPressed: () {
                        Navigator.of(ctx).pop();
                        _setClipboard([entry], isMove: true);
                      },
                      icon: const Icon(
                        Icons.drive_file_move_outlined,
                        size: 16,
                      ),
                      label: const Text('剪切 / 移动'),
                    ),
                    OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(
                        foregroundColor: VideoPlatformTheme.danger,
                      ),
                      onPressed: () {
                        Navigator.of(ctx).pop();
                        _deleteEntriesInActiveMount([entry]);
                      },
                      icon: const Icon(Icons.delete_outline_rounded, size: 16),
                      label: const Text('删除'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  IconData _iconForEntry(FileEntry entry) {
    if (entry.isDir) return Icons.folder_rounded;
    if (entry.isVideo) return Icons.movie_creation_rounded;
    if (entry.isAudio) return Icons.audiotrack_rounded;
    if (entry.isImage) return Icons.image_rounded;
    if (entry.isTextPreviewable) return Icons.description_rounded;
    if (entry.isArchive) return Icons.archive_rounded;
    return Icons.insert_drive_file_rounded;
  }

  Color _colorForEntry(FileEntry entry) {
    if (entry.isDir) return const Color(0xFFFFC107);
    if (entry.isVideo) return VideoPlatformTheme.accent;
    if (entry.isAudio) return const Color(0xFF10B981);
    if (entry.isImage) return const Color(0xFFA855F7);
    if (entry.isTextPreviewable) return const Color(0xFF38BDF8);
    return VideoPlatformTheme.textSecondary;
  }

  IconData _iconForMountKind(StorageSourceKind kind) {
    return switch (kind) {
      StorageSourceKind.server => Icons.dns_rounded,
      StorageSourceKind.alist => Icons.cloud_circle_rounded,
      StorageSourceKind.webdav => Icons.language_rounded,
      StorageSourceKind.smb => Icons.lan_rounded,
      StorageSourceKind.cloud115 => Icons.cloud_done_rounded,
      StorageSourceKind.localCache => Icons.folder_special_rounded,
    };
  }

  // ===========================================================================
  // UI Builders
  // ===========================================================================

  Widget _buildStorageUsage() {
    final mount = _activeMount;
    final label = switch (mount.kind) {
      StorageSourceKind.server => '服务器磁盘',
      StorageSourceKind.cloud115 => '115 网盘',
      StorageSourceKind.smb => 'SMB 共享',
      StorageSourceKind.webdav => 'WebDAV',
      StorageSourceKind.alist => 'AList / OpenList',
      StorageSourceKind.localCache =>
        mount.id == 'builtin_peer_receive' ? '接收目录磁盘' : '本机磁盘',
    };
    final usage = _usage;
    if (usage == null) {
      final hint = _loadingUsage
          ? '正在读取容量…'
          : switch (mount.kind) {
              StorageSourceKind.smb when _shareUsage.isNotEmpty =>
                '各共享目录的容量见下方列表',
              StorageSourceKind.smb when _listing?.path == '/' => '进入共享文件夹查看容量',
              StorageSourceKind.alist
                  when _listing?.entries.any((e) => e.mountUsage != null) ==
                      true =>
                '各挂载目录的容量见下方列表',
              StorageSourceKind.alist when _listing?.path == '/' =>
                '请选择具体挂载目录，部分存储不提供容量',
              _ => '暂时无法获取容量',
            };
      return Container(
        width: double.infinity,
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
        color: VideoPlatformTheme.bgElevated,
        child: Text(
          '$label · $hint',
          style: TextStyle(
            color: VideoPlatformTheme.textSecondary,
            fontSize: 12,
          ),
        ),
      );
    }
    final fraction = usage.usedBytes / usage.totalBytes;
    final percent = '${(fraction * 100).toStringAsFixed(1)}%';
    final color = fraction >= 0.95
        ? VideoPlatformTheme.danger
        : fraction >= 0.85
        ? VideoPlatformTheme.warning
        : VideoPlatformTheme.accent;
    final details = Wrap(
      spacing: 14,
      runSpacing: 2,
      children: [
        Text(
          '已用 ${StorageUsage.formatBytes(usage.usedBytes)}',
          style: TextStyle(
            color: VideoPlatformTheme.textPrimary,
            fontWeight: FontWeight.w600,
          ),
        ),
        Text('总容量 ${StorageUsage.formatBytes(usage.totalBytes)}'),
        Text('可用 ${StorageUsage.formatBytes(usage.availableBytes)}'),
      ],
    );
    return Container(
      key: ValueKey(
        mount.kind == StorageSourceKind.server
            ? 'server_disk_usage'
            : 'disk_usage_${mount.id}',
      ),
      color: VideoPlatformTheme.bgElevated,
      padding: const EdgeInsets.fromLTRB(16, 9, 16, 4),
      child: DefaultTextStyle(
        style: TextStyle(fontSize: 12, color: VideoPlatformTheme.textSecondary),
        child: LayoutBuilder(
          builder: (context, constraints) {
            final compact =
                constraints.maxWidth <
                740 * MediaQuery.textScalerOf(context).scale(12) / 12;
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    Icon(
                      Icons.storage_rounded,
                      size: 16,
                      color: VideoPlatformTheme.textSecondary,
                    ),
                    const SizedBox(width: 6),
                    ConstrainedBox(
                      constraints: BoxConstraints(
                        maxWidth: constraints.maxWidth * .5,
                      ),
                      child: Text(
                        label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(color: VideoPlatformTheme.textPrimary),
                      ),
                    ),
                    const SizedBox(width: 14),
                    if (!compact) ...[details, const SizedBox(width: 16)],
                    Expanded(
                      child: LinearProgressIndicator(
                        value: fraction,
                        minHeight: 5,
                        borderRadius: BorderRadius.circular(4),
                        color: color,
                        backgroundColor: VideoPlatformTheme.borderSubtle,
                        semanticsLabel: '$label使用率',
                        semanticsValue: percent,
                      ),
                    ),
                    const SizedBox(width: 10),
                    Text(
                      percent,
                      style: TextStyle(
                        color: VideoPlatformTheme.textPrimary,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
                if (compact) ...[const SizedBox(height: 4), details],
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _buildStorageMountsBar() {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
      decoration: BoxDecoration(
        color: VideoPlatformTheme.bgElevated,
        border: Border(
          bottom: BorderSide(color: VideoPlatformTheme.borderSubtle),
        ),
      ),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          children: [
            for (final mount in _mounts) ...[
              Padding(
                padding: const EdgeInsets.only(right: 8),
                child: StatefulBuilder(
                  builder: (mountCtx, setMountState) {
                    final isSelected = mount.id == _activeMountId;
                    return TvInkWell(
                      borderRadius: BorderRadius.circular(18),
                      onFocusChange: (_) {
                        if (mountCtx.mounted) setMountState(() {});
                      },
                      onTap: () => _switchMount(mount.id),
                      onLongPress: mount.isBuiltIn
                          ? null
                          : () => _showMountStorageDialog(existing: mount),
                      child: Builder(
                        builder: (ctx) {
                          final isFocused = Focus.of(ctx).hasPrimaryFocus;
                          return AnimatedContainer(
                            duration: const Duration(milliseconds: 140),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 6,
                            ),
                            decoration: BoxDecoration(
                              color: isSelected
                                  ? (isFocused
                                      ? VideoPlatformTheme.accentHover
                                      : VideoPlatformTheme.accent)
                                  : (isFocused
                                      ? VideoPlatformTheme.accent
                                          .withValues(alpha: 0.34)
                                      : VideoPlatformTheme.bgCard),
                              borderRadius: BorderRadius.circular(18),
                              border: Border.all(
                                color: isFocused
                                    ? const Color(0xFFFFE066)
                                    : (isSelected
                                        ? VideoPlatformTheme.accent
                                        : VideoPlatformTheme.borderSubtle),
                                width: isFocused ? 2.4 : 1.0,
                              ),
                              boxShadow: isFocused
                                  ? [
                                      BoxShadow(
                                        color: VideoPlatformTheme.accent
                                            .withValues(alpha: 0.55),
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
                                  _iconForMountKind(mount.kind),
                                  size: 15,
                                  color: (isSelected || isFocused)
                                      ? Colors.white
                                      : VideoPlatformTheme.accent,
                                ),
                                const SizedBox(width: 6),
                                Text(
                                  mount.name,
                                  style: TextStyle(
                                    fontSize: 12.5,
                                    fontWeight: (isSelected || isFocused)
                                        ? FontWeight.w700
                                        : FontWeight.w500,
                                    color: (isSelected || isFocused)
                                        ? Colors.white
                                        : VideoPlatformTheme.textPrimary,
                                  ),
                                ),
                                const SizedBox(width: 6),
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 5,
                                    vertical: 1,
                                  ),
                                  decoration: BoxDecoration(
                                    color: (isSelected || isFocused)
                                        ? Colors.black26
                                        : VideoPlatformTheme.bgElevated,
                                    borderRadius: BorderRadius.circular(8),
                                  ),
                                  child: Text(
                                    mount.kind.badge,
                                    style: TextStyle(
                                      fontSize: 10,
                                      fontWeight: FontWeight.w600,
                                      color: (isSelected || isFocused)
                                          ? Colors.white
                                          : VideoPlatformTheme.textMuted,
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
            OutlinedButton.icon(
              style: OutlinedButton.styleFrom(
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
              ),
              onPressed: () => _showMountStorageDialog(),
              icon: const Icon(Icons.add_circle_outline_rounded, size: 15),
              label: const Text('挂载 AList / WebDAV / SMB', style: TextStyle(fontSize: 12)),
            ),
            if (!_activeMount.isBuiltIn) ...[
              const SizedBox(width: 6),
              IconButton(
                visualDensity: VisualDensity.compact,
                tooltip: '编辑当前挂载存储',
                onPressed: () =>
                    _showMountStorageDialog(existing: _activeMount),
                icon: const Icon(Icons.settings_outlined, size: 17),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildLiveTransferProgressBanner() {
    final top = _primaryActiveTransfer;
    if (top == null) return const SizedBox.shrink();
    final runningCount = _runningTransfersCount;
    final isUpload = top.direction == FileTransferDirection.upload;

    return TvInkWell(
      onTap: _showTransferCenterDialog,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
        decoration: BoxDecoration(
          color: VideoPlatformTheme.accent.withValues(alpha: 0.12),
          border: Border(
            bottom: BorderSide(
              color: VideoPlatformTheme.accent.withValues(alpha: 0.35),
            ),
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(
                  isUpload
                      ? Icons.arrow_circle_up_rounded
                      : Icons.arrow_circle_down_rounded,
                  size: 18,
                  color: top.status == FileTransferStatus.failed
                      ? VideoPlatformTheme.danger
                      : (top.status == FileTransferStatus.completed
                          ? const Color(0xFF22C55E)
                          : VideoPlatformTheme.accent),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '${top.direction.label}${top.status.label}：${top.name}  (${top.detailMessage})',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                if (runningCount > 1)
                  Container(
                    margin: const EdgeInsets.only(right: 6),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 1.5,
                    ),
                    decoration: BoxDecoration(
                      color: VideoPlatformTheme.accent,
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Text(
                      '$runningCount 个并发',
                      style: const TextStyle(
                        fontSize: 10.5,
                        color: Colors.white,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                Flexible(
                  child: Text(
                    '${top.percentText} · ${top.formattedSpeed}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w700,
                      color: VideoPlatformTheme.accent,
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                Text(
                  '队列 (${_transferTasks.length}) ›',
                  style: TextStyle(
                    fontSize: 11.5,
                    color: VideoPlatformTheme.textSecondary,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 5),
            ClipRRect(
              borderRadius: BorderRadius.circular(3),
              child: LinearProgressIndicator(
                value: top.progress,
                minHeight: 4.5,
                color: top.status == FileTransferStatus.failed
                    ? VideoPlatformTheme.danger
                    : (top.status == FileTransferStatus.completed
                        ? const Color(0xFF22C55E)
                        : VideoPlatformTheme.accent),
                backgroundColor: VideoPlatformTheme.borderSubtle,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildClickablePathBreadcrumbs() {
    final mount = _activeMount;
    final currentPath = _listing?.path ?? mount.rootPath;

    if (mount.kind == StorageSourceKind.cloud115) {
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(
          color: VideoPlatformTheme.bgCard,
          borderRadius: BorderRadius.circular(5),
          border: Border.all(color: VideoPlatformTheme.borderSubtle),
        ),
        child: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(
            children: [
              for (int i = 0; i < _cloud115Breadcrumbs.length; i++) ...[
                if (i > 0)
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 4),
                    child: Icon(
                      Icons.chevron_right_rounded,
                      size: 14,
                      color: VideoPlatformTheme.textMuted,
                    ),
                  ),
                StatefulBuilder(
                  builder: (crumbCtx, setCrumbState) {
                    return TvInkWell(
                      borderRadius: BorderRadius.circular(5),
                      onFocusChange: (_) {
                        if (crumbCtx.mounted) setCrumbState(() {});
                      },
                      onTap: () => _loadDirectory(
                        _cloud115Breadcrumbs[i].cid,
                        folderTitleHint: _cloud115Breadcrumbs[i].name,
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
                              color: isFocused
                                  ? VideoPlatformTheme.accent
                                      .withValues(alpha: 0.34)
                                  : Colors.transparent,
                              borderRadius: BorderRadius.circular(5),
                              border: isFocused
                                  ? Border.all(
                                      color: const Color(0xFFFFE066),
                                      width: 1.8,
                                    )
                                  : null,
                            ),
                            child: Text(
                              _cloud115Breadcrumbs[i].name,
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: (i == _cloud115Breadcrumbs.length - 1 ||
                                        isFocused)
                                    ? FontWeight.w700
                                    : FontWeight.w400,
                                color: isFocused
                                    ? Colors.white
                                    : (i == _cloud115Breadcrumbs.length - 1
                                        ? VideoPlatformTheme.textPrimary
                                        : VideoPlatformTheme.accent),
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
      );
    }

    final parts = currentPath
        .split(RegExp(r'[/\\]'))
        .where((s) => s.trim().isNotEmpty)
        .toList();

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: VideoPlatformTheme.bgCard,
        borderRadius: BorderRadius.circular(5),
        border: Border.all(color: VideoPlatformTheme.borderSubtle),
      ),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          children: [
            StatefulBuilder(
              builder: (rootCrumbCtx, setRootCrumbState) {
                return TvInkWell(
                  borderRadius: BorderRadius.circular(5),
                  onFocusChange: (_) {
                    if (rootCrumbCtx.mounted) setRootCrumbState(() {});
                  },
                  onTap: () => _loadDirectory(
                    mount.kind == StorageSourceKind.server ? '' : mount.rootPath,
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
                          color: isFocused
                              ? VideoPlatformTheme.accent.withValues(alpha: 0.34)
                              : Colors.transparent,
                          borderRadius: BorderRadius.circular(5),
                          border: isFocused
                              ? Border.all(
                                  color: const Color(0xFFFFE066),
                                  width: 1.8,
                                )
                              : null,
                        ),
                        child: Text(
                          '/ ${mount.name}',
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: (parts.isEmpty || isFocused)
                                ? FontWeight.w700
                                : FontWeight.w400,
                            color: isFocused
                                ? Colors.white
                                : (parts.isEmpty
                                    ? VideoPlatformTheme.textPrimary
                                    : VideoPlatformTheme.accent),
                          ),
                        ),
                      );
                    },
                  ),
                );
              },
            ),
            for (var i = 0; i < parts.length; i++) ...[
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4),
                child: Icon(
                  Icons.chevron_right_rounded,
                  size: 14,
                  color: VideoPlatformTheme.textMuted,
                ),
              ),
              StatefulBuilder(
                builder: (partCtx, setPartState) {
                  return TvInkWell(
                    borderRadius: BorderRadius.circular(5),
                    onFocusChange: (_) {
                      if (partCtx.mounted) setPartState(() {});
                    },
                    onTap: () {
                      final prefix = currentPath.startsWith('/') ? '/' : '';
                      final sep = mount.kind == StorageSourceKind.localCache
                          ? Platform.pathSeparator
                          : '/';
                      final targetPath =
                          '$prefix${parts.sublist(0, i + 1).join(sep)}';
                      _loadDirectory(targetPath);
                    },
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
                                : Colors.transparent,
                            borderRadius: BorderRadius.circular(5),
                            border: isFocused
                                ? Border.all(
                                    color: const Color(0xFFFFE066),
                                    width: 1.8,
                                  )
                                : null,
                          ),
                          child: Text(
                            parts[i],
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: (i == parts.length - 1 || isFocused)
                                  ? FontWeight.w700
                                  : FontWeight.w400,
                              color: isFocused
                                  ? Colors.white
                                  : (i == parts.length - 1
                                      ? VideoPlatformTheme.textPrimary
                                      : VideoPlatformTheme.accent),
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
    );
  }

  @override
  Widget build(BuildContext context) {
    final state = widget.appState;
    state.registerTabBackHandler(3, _handleBackPress);
    state.activeChildBackHandler = _handleBackPress;
    final entries =
        _getFilteredAndSortedEntries(_listing?.entries ?? const <FileEntry>[]);
    final isBookmarked = _isCurrentDirBookmarked;
    final showUsage = !_isLoading &&
        _loadError == null &&
        _listing != null &&
        (_activeMount.kind != StorageSourceKind.server || _usage != null);

    return Stack(
      children: [
        Column(
          children: [
            // 1. Multi-Storage Source Mounts Bar
            TvFocusZone(
              zoneKey: _mountsBarZoneKey,
              child: _buildStorageMountsBar(),
            ),

            if (showUsage) _buildStorageUsage(),

            // 2. Real-Time Upload & Download Progress Banner
            if (_transferTasks.isNotEmpty) _buildLiveTransferProgressBanner(),

            // 3. Breadcrumb Path & File Upload/Download Action Toolbar
            TvFocusZone(
              zoneKey: _toolbarZoneKey,
              child: LayoutBuilder(
                builder: (context, constraints) {
                final isCompactToolbar = constraints.maxWidth < 720;
                return Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  decoration: BoxDecoration(
                    color: VideoPlatformTheme.bgElevated,
                    border: Border(
                      bottom:
                          BorderSide(color: VideoPlatformTheme.borderSubtle),
                    ),
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Row(
                        children: [
                          IconButton(
                            visualDensity: VisualDensity.compact,
                            tooltip: '返回上级目录',
                            onPressed: _canNavigateUp ? _navigateUp : null,
                            icon: const Icon(
                              Icons.arrow_upward_rounded,
                              size: 18,
                            ),
                          ),
                          IconButton(
                            visualDensity: VisualDensity.compact,
                            tooltip: '根目录',
                            onPressed: () => _loadDirectory(
                              _activeMount.kind == StorageSourceKind.server
                                  ? ''
                                  : (_activeMount.kind ==
                                          StorageSourceKind.cloud115
                                      ? '0'
                                      : _activeMount.rootPath),
                            ),
                            icon: const Icon(Icons.home_outlined, size: 18),
                          ),
                          const SizedBox(width: 4),
                          Expanded(child: _buildClickablePathBreadcrumbs()),
                          IconButton(
                            visualDensity: VisualDensity.compact,
                            tooltip: isBookmarked ? '取消收藏此目录' : '收藏此目录到常用夹',
                            onPressed: _toggleCurrentDirBookmark,
                            icon: Icon(
                              isBookmarked
                                  ? Icons.star_rounded
                                  : Icons.star_border_rounded,
                              size: 19,
                              color: isBookmarked
                                  ? VideoPlatformTheme.warning
                                  : VideoPlatformTheme.textSecondary,
                            ),
                          ),
                          if (!isCompactToolbar) ...[
                            const SizedBox(width: 4),
                            FilledButton.icon(
                              style: FilledButton.styleFrom(
                                visualDensity: VisualDensity.compact,
                              ),
                              onPressed: _pickAndOpenLocalFileDirectly,
                              icon: const Icon(
                                Icons.file_open_outlined,
                                size: 15,
                              ),
                              label: const Text(
                                '打开本地文件',
                                style: TextStyle(fontSize: 12),
                              ),
                            ),
                            const SizedBox(width: 6),
                            FilledButton.tonalIcon(
                              style: FilledButton.styleFrom(
                                visualDensity: VisualDensity.compact,
                              ),
                              onPressed: _pickAndUploadFilesToCurrentMount,
                              icon: const Icon(
                                Icons.upload_file_rounded,
                                size: 15,
                              ),
                              label: const Text(
                                '上传文件',
                                style: TextStyle(fontSize: 12),
                              ),
                            ),
                            const SizedBox(width: 6),
                            OutlinedButton.icon(
                              style: OutlinedButton.styleFrom(
                                visualDensity: VisualDensity.compact,
                              ),
                              onPressed: _showRemoteUrlDownloadDialog,
                              icon: const Icon(
                                Icons.cloud_download_outlined,
                                size: 15,
                              ),
                              label: const Text(
                                '离线下载',
                                style: TextStyle(fontSize: 12),
                              ),
                            ),
                            const SizedBox(width: 6),
                            OutlinedButton.icon(
                              style: OutlinedButton.styleFrom(
                                visualDensity: VisualDensity.compact,
                              ),
                              onPressed: _showMkdirDialog,
                              icon: const Icon(
                                Icons.create_new_folder_outlined,
                                size: 15,
                              ),
                              label: const Text(
                                '新建文件夹',
                                style: TextStyle(fontSize: 12),
                              ),
                            ),
                          ],
                          const SizedBox(width: 4),
                          IconButton(
                            visualDensity: VisualDensity.compact,
                            tooltip: '传输进度中心',
                            onPressed: _showTransferCenterDialog,
                            icon: Badge(
                              isLabelVisible: _transferTasks.isNotEmpty,
                              label: Text('${_transferTasks.length}'),
                              child: const Icon(
                                Icons.swap_vert_circle_outlined,
                                size: 19,
                              ),
                            ),
                          ),
                          IconButton(
                            visualDensity: VisualDensity.compact,
                            tooltip: '刷新目录',
                            onPressed: () =>
                                _loadDirectory(_listing?.path ?? ''),
                            icon: const Icon(Icons.refresh, size: 18),
                          ),
                        ],
                      ),
                      const SizedBox(height: 6),
                      // Filter, Search, Clipboard Paste, Multi-select, Sort & Grid/List Toggle Row
                      SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        child: Row(
                          children: [
                            if (isCompactToolbar) ...[
                              FilledButton.icon(
                                style: FilledButton.styleFrom(
                                  visualDensity: VisualDensity.compact,
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 10,
                                    vertical: 4,
                                  ),
                                ),
                                onPressed: _pickAndOpenLocalFileDirectly,
                                icon: const Icon(
                                  Icons.file_open_outlined,
                                  size: 14,
                                ),
                                label: const Text(
                                  '打开本地文件',
                                  style: TextStyle(fontSize: 11.5),
                                ),
                              ),
                              const SizedBox(width: 6),
                              FilledButton.tonalIcon(
                                style: FilledButton.styleFrom(
                                  visualDensity: VisualDensity.compact,
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 10,
                                    vertical: 4,
                                  ),
                                ),
                                onPressed: _pickAndUploadFilesToCurrentMount,
                                icon: const Icon(
                                  Icons.upload_file_rounded,
                                  size: 14,
                                ),
                                label: const Text(
                                  '上传文件',
                                  style: TextStyle(fontSize: 11.5),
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
                                onPressed: _showRemoteUrlDownloadDialog,
                                icon: const Icon(
                                  Icons.cloud_download_outlined,
                                  size: 14,
                                ),
                                label: const Text(
                                  '离线下载',
                                  style: TextStyle(fontSize: 11.5),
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
                                onPressed: _showMkdirDialog,
                                icon: const Icon(
                                  Icons.create_new_folder_outlined,
                                  size: 14,
                                ),
                                label: const Text(
                                  '新建文件夹',
                                  style: TextStyle(fontSize: 11.5),
                                ),
                              ),
                              const SizedBox(width: 8),
                            ],
                            SizedBox(
                              width: isCompactToolbar ? 170 : 210,
                              height: 32,
                              child: TextField(
                            controller: _searchController,
                            onChanged: (v) => setState(() => _searchFilter = v),
                            style: const TextStyle(fontSize: 12.5),
                            decoration: InputDecoration(
                              hintText: '搜索当前目录文件...',
                              prefixIcon: const Icon(Icons.search, size: 15),
                              suffixIcon: _searchFilter.isNotEmpty
                                  ? IconButton(
                                      padding: EdgeInsets.zero,
                                      icon: const Icon(Icons.clear, size: 14),
                                      onPressed: () {
                                        _searchController.clear();
                                        setState(() => _searchFilter = '');
                                      },
                                    )
                                  : null,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        for (final cat in const [
                          ('all', '全部'),
                          ('video', '视频'),
                          ('audio', '音频'),
                          ('image', '图片'),
                          ('doc', '字幕/文档'),
                        ]) ...[
                          Padding(
                            padding: const EdgeInsets.only(right: 6),
                            child: StatefulBuilder(
                              builder: (catCtx, setCatState) {
                                final isSelected = _categoryFilter == cat.$1;
                                return TvInkWell(
                                  borderRadius: BorderRadius.circular(14),
                                  onFocusChange: (_) {
                                    if (catCtx.mounted) setCatState(() {});
                                  },
                                  onTap: () =>
                                      setState(() => _categoryFilter = cat.$1),
                                  child: Builder(
                                    builder: (ctx) {
                                      final isFocused =
                                          Focus.of(ctx).hasPrimaryFocus;
                                      return AnimatedContainer(
                                        duration:
                                            const Duration(milliseconds: 140),
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 10,
                                          vertical: 5,
                                        ),
                                        decoration: BoxDecoration(
                                          color: isSelected
                                              ? (isFocused
                                                  ? VideoPlatformTheme
                                                      .accentHover
                                                  : VideoPlatformTheme.accent)
                                              : (isFocused
                                                  ? VideoPlatformTheme.accent
                                                      .withValues(alpha: 0.34)
                                                  : VideoPlatformTheme.bgCard),
                                          borderRadius:
                                              BorderRadius.circular(14),
                                          border: Border.all(
                                            color: isFocused
                                                ? const Color(0xFFFFE066)
                                                : (isSelected
                                                    ? VideoPlatformTheme.accent
                                                    : VideoPlatformTheme
                                                        .borderSubtle),
                                            width: isFocused ? 2.2 : 1.0,
                                          ),
                                        ),
                                        child: Text(
                                          cat.$2,
                                          style: TextStyle(
                                            fontSize: 11.5,
                                            fontWeight:
                                                (isSelected || isFocused)
                                                    ? FontWeight.w700
                                                    : FontWeight.w500,
                                            color: (isSelected || isFocused)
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
                        if (entries.any((e) => !e.isDir && e.isAudio)) ...[
                          const SizedBox(width: 4),
                          FilledButton.icon(
                            onPressed: () {
                              final firstAudio = entries
                                  .where((e) => !e.isDir && e.isAudio)
                                  .firstOrNull;
                              if (firstAudio != null) {
                                _handleDirectEntryClick(firstAudio);
                              }
                            },
                            icon: const Icon(Icons.album_rounded, size: 15),
                            label: Text(
                              '播放全部音乐 (${entries.where((e) => !e.isDir && e.isAudio).length})',
                              style: const TextStyle(
                                fontSize: 11.5,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                          const SizedBox(width: 6),
                          OutlinedButton.icon(
                            onPressed: () async {
                              final firstAudio = entries
                                  .where((e) => !e.isDir && e.isAudio)
                                  .firstOrNull;
                              if (firstAudio != null) {
                                await _musicController.playFromDirectory(
                                  targetTrack: firstAudio,
                                  directoryEntries: entries,
                                  mounts: _mounts,
                                  shuffle: true,
                                );
                                if (!mounted) return;
                                await _showCloudMusicFullscreenModal();
                              }
                            },
                            icon: const Icon(Icons.shuffle_rounded, size: 15),
                            label: const Text(
                              '随机播放当前音乐',
                              style: TextStyle(
                                fontSize: 11.5,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                        ],
                        const SizedBox(width: 6),
                        OutlinedButton.icon(
                          onPressed: () async {
                            await showDialog<void>(
                              context: context,
                              builder: (_) => CloudMusicFolderPickerDialog(
                                controller: _musicController,
                                initialMount: _activeMount,
                                initialPath:
                                    _listing?.path ?? _activeMount.rootPath,
                              ),
                            );
                          },
                          icon: const Icon(
                            Icons.create_new_folder_rounded,
                            size: 15,
                          ),
                          label: const Text(
                            '自选文件夹/压缩包随机播放',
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
                            foregroundColor: VideoPlatformTheme.accent,
                          ),
                          onPressed: () => widget.appState.selectTab(9),
                          icon: const Icon(Icons.album_rounded, size: 15),
                          label: const Text(
                            '独立音乐厅',
                            style: TextStyle(fontSize: 11.5),
                          ),
                        ),
                        if (_clipboard != null) ...[
                          const SizedBox(width: 6),
                          FilledButton.icon(
                            style: FilledButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                            ),
                            onPressed: _pasteClipboardToCurrentDirectory,
                            icon: const Icon(Icons.content_paste_rounded, size: 14),
                            label: Text(
                              '粘贴 ${_clipboard!.entries.length} 项到此处',
                              style: const TextStyle(fontSize: 12),
                            ),
                          ),
                          IconButton(
                            visualDensity: VisualDensity.compact,
                            tooltip: '清空剪贴板',
                            onPressed: () => setState(() => _clipboard = null),
                            icon: const Icon(Icons.close, size: 15),
                          ),
                        ],
                        if (_multiSelectMode && _selectedPaths.isNotEmpty) ...[
                          const SizedBox(width: 6),
                          FilledButton.tonalIcon(
                            style: FilledButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                            ),
                            onPressed: () {
                              final sel = entries
                                  .where((e) =>
                                      _selectedPaths.contains(e.path) &&
                                      !e.isDir)
                                  .toList();
                              setState(() {
                                _multiSelectMode = false;
                                _selectedPaths.clear();
                              });
                              for (final e in sel) {
                                _startDownloadFileWithProgress(e);
                              }
                            },
                            icon: const Icon(Icons.download_rounded, size: 14),
                            label: Text(
                              '批量下载 (${_selectedPaths.length})',
                              style: const TextStyle(fontSize: 11.5),
                            ),
                          ),
                          const SizedBox(width: 4),
                          OutlinedButton(
                            style: OutlinedButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                            ),
                            onPressed: () {
                              final sel = entries
                                  .where((e) => _selectedPaths.contains(e.path))
                                  .toList();
                              _setClipboard(sel, isMove: false);
                            },
                            child: const Text('复制', style: TextStyle(fontSize: 11.5)),
                          ),
                          const SizedBox(width: 4),
                          OutlinedButton(
                            style: OutlinedButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                            ),
                            onPressed: () {
                              final sel = entries
                                  .where((e) => _selectedPaths.contains(e.path))
                                  .toList();
                              _setClipboard(sel, isMove: true);
                            },
                            child: const Text('移动', style: TextStyle(fontSize: 11.5)),
                          ),
                          const SizedBox(width: 4),
                          OutlinedButton(
                            style: OutlinedButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                              foregroundColor: VideoPlatformTheme.danger,
                            ),
                            onPressed: () {
                              final sel = entries
                                  .where((e) => _selectedPaths.contains(e.path))
                                  .toList();
                              _deleteEntriesInActiveMount(sel);
                            },
                            child: Text(
                              '删除 (${_selectedPaths.length})',
                              style: const TextStyle(fontSize: 11.5),
                            ),
                          ),
                        ],
                        const SizedBox(width: 6),
                        OutlinedButton.icon(
                          style: OutlinedButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                          ),
                          onPressed: () {
                            setState(() {
                              _multiSelectMode = !_multiSelectMode;
                              if (!_multiSelectMode) _selectedPaths.clear();
                            });
                          },
                          icon: Icon(
                            _multiSelectMode
                                ? Icons.check_box_rounded
                                : Icons.check_box_outline_blank_rounded,
                            size: 15,
                          ),
                          label: Text(
                            _multiSelectMode ? '退出多选' : '多选',
                            style: const TextStyle(fontSize: 11.5),
                          ),
                        ),
                        const SizedBox(width: 6),
                        StatefulBuilder(
                          builder: (sortCtx, setSortState) {
                            return Focus(
                              canRequestFocus: false,
                              onFocusChange: (_) {
                                if (sortCtx.mounted) setSortState(() {});
                              },
                              child: Builder(
                                builder: (ctx) {
                                  final isFocused = Focus.of(ctx).hasFocus;
                                  return PopupMenuButton<String>(
                                    tooltip: '排序方式',
                                    initialValue: _sortMode,
                                    onSelected: (m) =>
                                        setState(() => _sortMode = m),
                                    itemBuilder: (_) => const [
                                      PopupMenuItem(
                                        value: 'time_desc',
                                        child: Text('按修改时间 (最新优先)'),
                                      ),
                                      PopupMenuItem(
                                        value: 'size_desc',
                                        child: Text('按文件大小 (由大到小)'),
                                      ),
                                      PopupMenuItem(
                                        value: 'name_asc',
                                        child: Text('按文件名称 (A - Z)'),
                                      ),
                                      PopupMenuItem(
                                        value: 'type_asc',
                                        child: Text('按文件类型'),
                                      ),
                                    ],
                                    child: Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 9,
                                        vertical: 5,
                                      ),
                                      decoration: BoxDecoration(
                                        color: isFocused
                                            ? VideoPlatformTheme.accent
                                                .withValues(alpha: 0.34)
                                            : Colors.transparent,
                                        borderRadius: BorderRadius.circular(5),
                                        border: Border.all(
                                          color: isFocused
                                              ? const Color(0xFFFFE066)
                                              : VideoPlatformTheme.borderStrong,
                                          width: isFocused ? 2.0 : 1.0,
                                        ),
                                      ),
                                      child: Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          Icon(
                                            Icons.sort_rounded,
                                            size: 15,
                                            color: isFocused
                                                ? Colors.white
                                                : VideoPlatformTheme.textPrimary,
                                          ),
                                          const SizedBox(width: 4),
                                          Text(
                                            switch (_sortMode) {
                                              'size_desc' => '大小',
                                              'name_asc' => '名称',
                                              'type_asc' => '类型',
                                              _ => '时间',
                                            },
                                            style: TextStyle(
                                              fontSize: 11.5,
                                              fontWeight: isFocused
                                                  ? FontWeight.w700
                                                  : FontWeight.w500,
                                              color: isFocused
                                                  ? Colors.white
                                                  : VideoPlatformTheme
                                                      .textPrimary,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  );
                                },
                              ),
                            );
                          },
                        ),
                        const SizedBox(width: 6),
                        IconButton(
                          visualDensity: VisualDensity.compact,
                          tooltip: _isGridView ? '切换为列表视图' : '切换为网格视图',
                          onPressed: () async {
                            setState(() => _isGridView = !_isGridView);
                            try {
                              final prefs =
                                  await SharedPreferences.getInstance();
                              await prefs.setBool(_prefGridViewKey, _isGridView);
                            } catch (_) {}
                          },
                          icon: Icon(
                            _isGridView
                                ? Icons.view_list_rounded
                                : Icons.grid_view_rounded,
                            size: 18,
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
        ),

            // 4. Folder Bookmarks Strip
            if (_bookmarkedRecords.isNotEmpty)
              Container(
                height: 34,
                padding: const EdgeInsets.symmetric(horizontal: 14),
                decoration: BoxDecoration(
                  color: VideoPlatformTheme.bgCard,
                  border: Border(
                    bottom: BorderSide(color: VideoPlatformTheme.borderSubtle),
                  ),
                ),
                child: Row(
                  children: [
                    Icon(
                      Icons.bookmarks_outlined,
                      size: 14,
                      color: VideoPlatformTheme.warning,
                    ),
                    const SizedBox(width: 6),
                    Text(
                      '常用目录:',
                      style: TextStyle(
                        fontSize: 11.5,
                        color: VideoPlatformTheme.textMuted,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: ListView.separated(
                        scrollDirection: Axis.horizontal,
                        itemCount: _bookmarkedRecords.length,
                        separatorBuilder: (_, __) => const SizedBox(width: 6),
                        itemBuilder: (_, idx) {
                          final rec = _bookmarkedRecords[idx];
                          final parts = rec.split('::');
                          final mId =
                              parts.length >= 3 ? parts[0] : 'builtin_server';
                          final title = parts.length >= 3
                              ? parts[1]
                              : rec.split('/').last;
                          final path = parts.length >= 3
                              ? parts.sublist(2).join('::')
                              : rec;
                          final active =
                              mId == _activeMountId && path == (_listing?.path ?? '');
                          return Center(
                            child: StatefulBuilder(
                              builder: (bmCtx, setBmState) {
                                return TvInkWell(
                                  borderRadius: BorderRadius.circular(5),
                                  onFocusChange: (_) {
                                    if (bmCtx.mounted) setBmState(() {});
                                  },
                                  onTap: () async {
                                    if (_activeMountId != mId) {
                                      await _switchMount(mId);
                                    }
                                    await _loadDirectory(
                                      path,
                                      folderTitleHint: title,
                                    );
                                  },
                                  onLongPress: () async {
                                    setState(
                                      () => _bookmarkedRecords.removeAt(idx),
                                    );
                                    final prefs =
                                        await SharedPreferences.getInstance();
                                    await prefs.setStringList(
                                      _prefBookmarksKey,
                                      _bookmarkedRecords,
                                    );
                                  },
                                  child: Builder(
                                    builder: (ctx) {
                                      final isFocused =
                                          Focus.of(ctx).hasPrimaryFocus;
                                      return Container(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 8,
                                          vertical: 2.5,
                                        ),
                                        decoration: BoxDecoration(
                                          color: isFocused
                                              ? VideoPlatformTheme.accent
                                                  .withValues(alpha: 0.34)
                                              : (active
                                                  ? VideoPlatformTheme.accent
                                                      .withValues(alpha: 0.16)
                                                  : VideoPlatformTheme
                                                      .bgElevated),
                                          borderRadius:
                                              BorderRadius.circular(5),
                                          border: Border.all(
                                            color: isFocused
                                                ? const Color(0xFFFFE066)
                                                : (active
                                                    ? VideoPlatformTheme.accent
                                                    : VideoPlatformTheme
                                                        .borderSubtle),
                                            width: isFocused ? 2.0 : 1.0,
                                          ),
                                        ),
                                        child: Row(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            Icon(
                                              Icons.folder_special_outlined,
                                              size: 13,
                                              color: isFocused
                                                  ? Colors.white
                                                  : (active
                                                      ? VideoPlatformTheme
                                                          .accent
                                                      : VideoPlatformTheme
                                                          .warning),
                                            ),
                                            const SizedBox(width: 4),
                                            Text(
                                              title,
                                              style: TextStyle(
                                                fontSize: 11.5,
                                                fontWeight: (active || isFocused)
                                                    ? FontWeight.w700
                                                    : FontWeight.w500,
                                                color: isFocused
                                                    ? Colors.white
                                                    : (active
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
                          );
                        },
                      ),
                    ),
                  ],
                ),
              ),

            // 5. Main File & Folder Browser Body (Direct Click to Open/Play, No cluttered row buttons!)
            Expanded(
              child: TvFocusZone(
                zoneKey: _filesBodyZoneKey,
                child: _buildMainFileBrowserBody(entries),
              ),
            ),

            // 6. Persistent Cloud Hi-Fi Music Dock Bar (supports 115 / AList / WebDAV / Server / Local audio)
            CloudMusicBottomDockBar(
              controller: _musicController,
              onExpandFullscreen: _showCloudMusicFullscreenModal,
            ),
          ],
        ),

        // Desktop Drag-and-Drop Upload Overlay
        if (_isDraggingFilesOverManager)
          Positioned.fill(
            child: IgnorePointer(
              child: Container(
                color: Colors.black54,
                alignment: Alignment.center,
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 32,
                    vertical: 24,
                  ),
                  decoration: BoxDecoration(
                    color: VideoPlatformTheme.bgElevated,
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(
                      color: VideoPlatformTheme.accent,
                      width: 2,
                    ),
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.cloud_upload_rounded,
                        size: 48,
                        color: VideoPlatformTheme.accent,
                      ),
                      const SizedBox(height: 12),
                      Text(
                        '松开鼠标即可上传文件到「${_activeMount.name}」当前目录',
                        style: const TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }

  Widget _buildMainFileBrowserBody(List<FileEntry> entries) {
    final mount = _activeMount;

    if (_isLoading) {
      return Center(
        child: CircularProgressIndicator(
          strokeWidth: 2,
          color: VideoPlatformTheme.accent,
        ),
      );
    }

    if (mount.kind == StorageSourceKind.cloud115 &&
        !Local115DirectService.instance.hasLocalCookie) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.cloud_off_rounded,
              size: 48,
              color: VideoPlatformTheme.accent,
            ),
            const SizedBox(height: 12),
            const Text(
              '尚未登录 115 网盘账号',
              style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 6),
            Text(
              '扫码或粘贴 Cookie 登录后即可直接浏览您的 115 网盘文件夹并原画直连播放',
              style: TextStyle(
                fontSize: 12.5,
                color: VideoPlatformTheme.textSecondary,
              ),
            ),
            const SizedBox(height: 14),
            FilledButton.icon(
              onPressed: () async {
                final ok = await show115QuickLoginDialog(
                  context: context,
                  api: widget.appState.api,
                );
                if (ok && mounted) {
                  await _loadDirectory('0');
                }
              },
              icon: const Icon(Icons.qr_code_scanner_rounded, size: 18),
              label: const Text('立即扫码登录 115 网盘'),
            ),
          ],
        ),
      );
    }

    if (_loadError != null) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              '读取目录失败：$_loadError',
              style: TextStyle(color: VideoPlatformTheme.textSecondary),
            ),
            const SizedBox(height: 10),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                FilledButton(
                  onPressed: () => _loadDirectory(_listing?.path ?? ''),
                  child: const Text('重试'),
                ),
                if (!mount.isBuiltIn) ...[
                  const SizedBox(width: 8),
                  OutlinedButton(
                    onPressed: () => _showMountStorageDialog(existing: mount),
                    child: const Text('修改挂载配置'),
                  ),
                ],
              ],
            ),
          ],
        ),
      );
    }

    if (entries.isEmpty && !_canNavigateUp) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.folder_open_rounded,
              size: 44,
              color: VideoPlatformTheme.textMuted,
            ),
            const SizedBox(height: 8),
            Text(
              '当前目录为空',
              style: TextStyle(
                color: VideoPlatformTheme.textMuted,
                fontSize: 13.5,
              ),
            ),
            const SizedBox(height: 12),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                FilledButton.tonalIcon(
                  onPressed: _pickAndUploadFilesToCurrentMount,
                  icon: const Icon(Icons.upload_file_rounded, size: 16),
                  label: const Text('上传文件到此目录'),
                ),
                const SizedBox(width: 8),
                OutlinedButton.icon(
                  onPressed: _showMkdirDialog,
                  icon: const Icon(Icons.create_new_folder_outlined, size: 16),
                  label: const Text('新建文件夹'),
                ),
              ],
            ),
          ],
        ),
      );
    }

    final totalCount = entries.length + (_canNavigateUp ? 1 : 0);

    if (_isGridView) {
      return GridView.builder(
        padding: const EdgeInsets.all(16),
        gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
          maxCrossAxisExtent: 190,
          mainAxisSpacing: 12,
          crossAxisSpacing: 12,
          childAspectRatio: 1.08,
        ),
        itemCount: totalCount,
        itemBuilder: (_, rawIdx) {
          if (_canNavigateUp && rawIdx == 0) {
            return StatefulBuilder(
              builder: (upCtx, setUpState) {
                return TvInkWell(
                  borderRadius: BorderRadius.circular(12),
                  onFocusChange: (_) {
                    if (upCtx.mounted) setUpState(() {});
                  },
                  onTap: _navigateUp,
                  child: Builder(
                    builder: (ctx) {
                      final isFocused = Focus.of(ctx).hasPrimaryFocus;
                      return Container(
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: isFocused
                              ? VideoPlatformTheme.accent
                                  .withValues(alpha: 0.28)
                              : VideoPlatformTheme.bgCard,
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(
                            color: isFocused
                                ? const Color(0xFFFFE066)
                                : VideoPlatformTheme.borderSubtle,
                            width: isFocused ? 2.4 : 1.0,
                          ),
                        ),
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Icon(
                              Icons.drive_folder_upload_rounded,
                              size: 36,
                              color: isFocused
                                  ? Colors.white
                                  : VideoPlatformTheme.warning,
                            ),
                            const SizedBox(height: 8),
                            Text(
                              '.. 返回上级目录',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.w700,
                                color: isFocused
                                    ? Colors.white
                                    : VideoPlatformTheme.textPrimary,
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

          final entry = entries[_canNavigateUp ? rawIdx - 1 : rawIdx];
          final checked = _selectedPaths.contains(entry.path);
          return StatefulBuilder(
            builder: (gridCtx, setGridState) {
              return TvInkWell(
                borderRadius: BorderRadius.circular(12),
                onFocusChange: (_) {
                  if (gridCtx.mounted) setGridState(() {});
                },
                onTap: () => _handleDirectEntryClick(entry),
                onLongPress: () => _showFileActionSheet(entry),
                onSecondaryTap: () => _showFileActionSheet(entry),
                child: Builder(
                  builder: (ctx) {
                    final isFocused = Focus.of(ctx).hasPrimaryFocus;
                    return Container(
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: isFocused
                            ? VideoPlatformTheme.accent.withValues(alpha: 0.28)
                            : (checked
                                ? VideoPlatformTheme.accent
                                    .withValues(alpha: 0.16)
                                : VideoPlatformTheme.bgCard),
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(
                          color: isFocused
                              ? const Color(0xFFFFE066)
                              : (checked
                                  ? VideoPlatformTheme.accent
                                  : VideoPlatformTheme.borderSubtle),
                          width: isFocused ? 2.4 : 1.0,
                        ),
                      ),
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Stack(
                            alignment: Alignment.topRight,
                            children: [
                              Center(
                                child: Icon(
                                  _iconForEntry(entry),
                                  size: 38,
                                  color: _colorForEntry(entry),
                                ),
                              ),
                              if (_multiSelectMode)
                                Icon(
                                  checked
                                      ? Icons.check_circle_rounded
                                      : Icons.radio_button_unchecked_rounded,
                                  size: 18,
                                  color: checked
                                      ? VideoPlatformTheme.accent
                                      : VideoPlatformTheme.textMuted,
                                ),
                            ],
                          ),
                          const SizedBox(height: 8),
                          Text(
                            entry.name,
                            maxLines: 2,
                            textAlign: TextAlign.center,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: isFocused
                                  ? FontWeight.w700
                                  : FontWeight.w600,
                              color: isFocused
                                  ? Colors.white
                                  : VideoPlatformTheme.textPrimary,
                            ),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            entry.isDir
                                ? (entry.mountUsage ?? _shareUsage[entry.path])?.summary ?? '文件夹'
                                : '${entry.typeTagText} · ${entry.formattedSize}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 10.5,
                              color: isFocused
                                  ? Colors.white70
                                  : VideoPlatformTheme.textMuted,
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

    // Standard List View Mode — Clicking anywhere on a row directly enters the folder or plays/previews the file!
    return ListView.separated(
      padding: const EdgeInsets.all(14),
      itemCount: totalCount,
      separatorBuilder: (_, __) => const Divider(height: 1),
      itemBuilder: (_, rawIdx) {
        if (_canNavigateUp && rawIdx == 0) {
          return StatefulBuilder(
            builder: (upTileCtx, setUpTileState) {
              return Focus(
                canRequestFocus: false,
                onFocusChange: (_) {
                  if (upTileCtx.mounted) setUpTileState(() {});
                },
                child: Builder(
                  builder: (ctx) {
                    final isFocused = Focus.of(ctx).hasFocus;
                    return Container(
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(8),
                        border: isFocused
                            ? Border.all(
                                color: const Color(0xFFFFE066),
                                width: 2.2,
                              )
                            : null,
                      ),
                      child: ListTile(
                        dense: true,
                        focusColor: VideoPlatformTheme.accent
                            .withValues(alpha: 0.28),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(8),
                        ),
                        leading: Icon(
                          Icons.drive_folder_upload_rounded,
                          color: VideoPlatformTheme.warning,
                          size: 23,
                        ),
                        title: const Text(
                          '.. (返回上级目录)',
                          style: TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        subtitle: Text(
                          '点击直接返回上一层文件夹',
                          style: TextStyle(
                            fontSize: 11,
                            color: VideoPlatformTheme.textMuted,
                          ),
                        ),
                        trailing: Icon(
                          Icons.chevron_right_rounded,
                          size: 18,
                          color: VideoPlatformTheme.textMuted,
                        ),
                        onTap: _navigateUp,
                      ),
                    );
                  },
                ),
              );
            },
          );
        }

        final entry = entries[_canNavigateUp ? rawIdx - 1 : rawIdx];
        final checked = _selectedPaths.contains(entry.path);

        return GestureDetector(
          onSecondaryTap: () => _showFileActionSheet(entry),
          child: StatefulBuilder(
            builder: (tileCtx, setTileState) {
              return Focus(
                canRequestFocus: false,
                onFocusChange: (_) {
                  if (tileCtx.mounted) setTileState(() {});
                },
                child: Builder(
                  builder: (ctx) {
                    final isFocused = Focus.of(ctx).hasFocus;
                    return Container(
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(8),
                        border: isFocused
                            ? Border.all(
                                color: const Color(0xFFFFE066),
                                width: 2.2,
                              )
                            : null,
                      ),
                      child: ListTile(
                        dense: true,
                        selected: checked,
                        focusColor: VideoPlatformTheme.accent
                            .withValues(alpha: 0.28),
                        selectedTileColor: VideoPlatformTheme.accent
                            .withValues(alpha: 0.14),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(8),
                        ),
                        leading: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (_multiSelectMode) ...[
                              Icon(
                                checked
                                    ? Icons.check_circle_rounded
                                    : Icons.radio_button_unchecked_rounded,
                                size: 18,
                                color: checked
                                    ? VideoPlatformTheme.accent
                                    : VideoPlatformTheme.textMuted,
                              ),
                              const SizedBox(width: 8),
                            ],
                            Icon(
                              _iconForEntry(entry),
                              color: _colorForEntry(entry),
                              size: 23,
                            ),
                          ],
                        ),
                        title: Text(
                          entry.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 13.5,
                            fontWeight: isFocused
                                ? FontWeight.w700
                                : FontWeight.w600,
                            color: isFocused
                                ? Colors.white
                                : VideoPlatformTheme.textPrimary,
                          ),
                        ),
                        subtitle: Row(
                          children: [
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 5,
                                vertical: 0.5,
                              ),
                              decoration: BoxDecoration(
                                color: _colorForEntry(entry)
                                    .withValues(alpha: 0.14),
                                borderRadius: BorderRadius.circular(4),
                              ),
                              child: Text(
                                entry.typeTagText,
                                style: TextStyle(
                                  fontSize: 9.5,
                                  fontWeight: FontWeight.w700,
                                  color: _colorForEntry(entry),
                                ),
                              ),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                (entry.mountUsage ?? _shareUsage[entry.path])?.summary ??
                                    (entry.modTime.isEmpty
                                        ? (entry.isDir ? '点击进入文件夹' : entry.formattedSize)
                                        : entry.modTime),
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
                          ],
                        ),
                        trailing: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              entry.formattedSize,
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w500,
                                color: isFocused
                                    ? Colors.white
                                    : VideoPlatformTheme.textSecondary,
                              ),
                            ),
                            const SizedBox(width: 4),
                            IconButton(
                              visualDensity: VisualDensity.compact,
                              tooltip:
                                  '文件操作菜单 (下载 / 上传 / 重命名 / 复制 / 删除)',
                              onPressed: () => _showFileActionSheet(entry),
                              icon: Icon(
                                Icons.more_horiz_rounded,
                                size: 18,
                                color: VideoPlatformTheme.textMuted,
                              ),
                            ),
                          ],
                        ),
                        onTap: () => _handleDirectEntryClick(entry),
                        onLongPress: () => _showFileActionSheet(entry),
                      ),
                    );
                  },
                ),
              );
            },
          ),
        );
      },
    );
  }
}

/// Cross-platform Local File Picker Fallback Dialog for File Manager Upload
class _LocalFileUploadPickerDialog extends StatefulWidget {
  const _LocalFileUploadPickerDialog();

  @override
  State<_LocalFileUploadPickerDialog> createState() =>
      _LocalFileUploadPickerDialogState();
}

class _LocalFileUploadPickerDialogState
    extends State<_LocalFileUploadPickerDialog> {
  late final TextEditingController _dirCtrl;
  List<FileSystemEntity> _entries = [];
  final Set<String> _selectedPaths = {};

  @override
  void initState() {
    super.initState();
    final initial = RemoteStorageService.defaultLocalDownloadsRoot();
    _dirCtrl = TextEditingController(text: initial);
    _listDir(initial);
    unawaited(_initMobileRoot());
  }

  Future<void> _initMobileRoot() async {
    final resolved =
        await RemoteStorageService.ensureLocalDownloadsRootInitialized();
    if (!mounted) return;
    if (resolved != _dirCtrl.text) {
      _listDir(resolved);
    }
  }

  @override
  void dispose() {
    _dirCtrl.dispose();
    super.dispose();
  }

  void _listDir(String path) {
    try {
      final dir = Directory(path);
      if (!dir.existsSync()) return;
      final list = dir.listSync()
        ..sort((a, b) {
          final aDir = a is Directory ? 0 : 1;
          final bDir = b is Directory ? 0 : 1;
          if (aDir != bDir) return aDir.compareTo(bDir);
          return a.path.toLowerCase().compareTo(b.path.toLowerCase());
        });
      setState(() {
        _dirCtrl.text = dir.path;
        _entries = list.where((e) {
          final name = e.path.split(Platform.pathSeparator).last;
          return !name.startsWith('.');
        }).toList();
      });
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: VideoPlatformTheme.bgElevated,
      title: const Text('选择本机要上传的文件', style: TextStyle(fontSize: 15.5)),
      content: SizedBox(
        width: 560,
        height: 440,
        child: Column(
          children: [
            Row(
              children: [
                IconButton(
                  onPressed: () =>
                      _listDir(Directory(_dirCtrl.text).parent.path),
                  icon: const Icon(Icons.arrow_upward_rounded, size: 18),
                ),
                Expanded(
                  child: TextField(
                    controller: _dirCtrl,
                    onSubmitted: _listDir,
                    decoration: const InputDecoration(
                      labelText: '当前本机目录路径',
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Expanded(
              child: ListView.builder(
                itemCount: _entries.length,
                itemBuilder: (_, idx) {
                  final e = _entries[idx];
                  final isDir = e is Directory;
                  final name = e.path.split(Platform.pathSeparator).last;
                  final checked = _selectedPaths.contains(e.path);
                  return ListTile(
                    dense: true,
                    leading: Icon(
                      isDir
                          ? Icons.folder_rounded
                          : Icons.insert_drive_file_outlined,
                      color: isDir
                          ? VideoPlatformTheme.warning
                          : VideoPlatformTheme.accent,
                    ),
                    title: Text(
                      name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 13),
                    ),
                    trailing: isDir
                        ? null
                        : Checkbox(
                            value: checked,
                            onChanged: (_) {
                              setState(() {
                                if (checked) {
                                  _selectedPaths.remove(e.path);
                                } else {
                                  _selectedPaths.add(e.path);
                                }
                              });
                            },
                          ),
                    onTap: () {
                      if (isDir) {
                        _listDir(e.path);
                      } else {
                        setState(() {
                          if (checked) {
                            _selectedPaths.remove(e.path);
                          } else {
                            _selectedPaths.add(e.path);
                          }
                        });
                      }
                    },
                  );
                },
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(_selectedPaths.toList()),
          child: Text('开始上传 (${_selectedPaths.length})'),
        ),
      ],
    );
  }
}

class _MediaFilePlayerDialog extends StatefulWidget {
  final ApiClient api;
  final String title;
  final String streamUrl;
  final String fallbackUrl;
  final Map<String, String> headers;
  final Duration? initialPosition;
  final int? initialAudioTrackOrderIndex;
  final bool OpenedFromExoFallback;
  final Future<
      ({
        String url,
        String fallbackUrl,
        Map<String, String> headers,
        String subtitle,
      })> Function()? initialResolver;
  final Future<
      ({
        String url,
        String fallbackUrl,
        Map<String, String> headers,
        String subtitle,
      })> Function()? refreshEndpoint;
  final Future<Resolved115Stream?> Function()? fallback115;
  final void Function(
    int position,
    String url,
    Map<String, String> headers,
    bool is115Playback,
  )? onEnterMiniPlayer;

  const _MediaFilePlayerDialog({
    required this.api,
    required this.title,
    required this.streamUrl,
    this.fallbackUrl = '',
    required this.headers,
    this.initialPosition,
    this.initialAudioTrackOrderIndex,
    this.OpenedFromExoFallback = false,
    this.initialResolver,
    this.refreshEndpoint,
    this.fallback115,
    this.onEnterMiniPlayer,
  });

  @override
  State<_MediaFilePlayerDialog> createState() => _MediaFilePlayerDialogState();
}

class _MediaFilePlayerDialogState extends State<_MediaFilePlayerDialog> {
  late final Player _player;
  late final VideoController _controller;
  StreamSubscription<String>? _playbackErrors;
  StreamSubscription<Duration>? _posSub;
  StreamSubscription<Duration>? _durSub;
  StreamSubscription<bool>? _playingSub;
  StreamSubscription<bool>? _bufferingSub;
  StreamSubscription<Tracks>? _tracksSub;
  StreamSubscription<Track>? _trackSub;
  Timer? _osdHideTimer;
  late String _activeUrl;
  late String _activeFallbackUrl;
  late Map<String, String> _activeHeaders;
  List<AudioTrack> _audioTracks = const [];
  AudioTrack? _activeAudioTrack;
  List<SubtitleTrack> _subtitleTracks = const [];
  SubtitleTrack? _activeSubtitleTrack;
  bool _didApplyInitialAudioTrack = false;
  bool _isResolvingInitial = false;
  bool _tryingFallback = false;
  bool _triedDeepProbe = false;
  bool _triedProxyFallback = false;
  bool _triedRefreshEndpoint = false;
  bool _triedFallback = false;
  bool _reportedPlaybackError = false;
  DateTime? _ignoreErrorsUntil;
  double _rate = 1.0;
  String _fitMode = 'fit'; // 'fit' (适应), 'cover' (铺满), 'fill' (拉伸)
  String _audioChannelMode = 'stereo'; // 'stereo', 'left', 'right', 'native', 'boost'
  String? _externalSubtitleName;
  bool? _landscapeOverride;
  bool _didChangeOrientation = false;
  bool _using115Direct = false;
  bool _controlsVisible = true;
  bool _isScreenLocked = false;
  bool _isPlaying = true;
  bool _isBuffering = false;
  bool _showRemainingTime = true;
  bool _isLongPressFastForward = false;
  bool _isHorizontalSeeking = false;
  bool _isVerticalAdjusting = false;
  bool _isVerticalBrightness = false;
  double _volumePercent = GlobalVideoVolumeController.instance.effectiveVolume;
  double _brightnessPercent = 100.0;
  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  Duration _seekStartPos = Duration.zero;
  Duration _seekPreviewPos = Duration.zero;
  double? _scrubOverrideMs;

  @override
  void initState() {
    super.initState();
    if (Platform.isAndroid || Platform.isIOS) {
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
      // Enter VidHub landscape cinema mode automatically on mobile phones
      _landscapeOverride = true;
      _didChangeOrientation = true;
      SystemChrome.setPreferredOrientations(const [
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
    }
    unawaited(CloudMusicController.stopAllBackgroundAudioForVideo());
    _activeUrl = widget.streamUrl;
    _activeFallbackUrl = widget.fallbackUrl;
    _activeHeaders = widget.headers;
    _isResolvingInitial = widget.initialResolver != null;
    _using115Direct = widget.fallback115 != null;
    _player = Player(
      configuration: PlayerConfiguration(
        bufferSize: (Platform.isAndroid || Platform.isIOS)
            ? 96 * 1024 * 1024
            : 160 * 1024 * 1024,
      ),
    );
    _controller = VideoController(
      _player,
      configuration: VideoControllerConfiguration(
        hwdec: Platform.isAndroid ? 'mediacodec-copy' : null,
        enableHardwareAcceleration: true,
      ),
    );
    GlobalVideoVolumeController.instance.attachVideoPlayer(_player);
    GlobalVideoVolumeController.instance.addListener(
      _onGlobalVideoVolumeChanged,
    );
    _volumePercent = GlobalVideoVolumeController.instance.effectiveVolume;
    _playbackErrors = _player.stream.error.listen((message) {
      final clean = message.trim();
      if (clean.isEmpty || _isResolvingInitial) return;
      final ignoreUntil = _ignoreErrorsUntil;
      if (ignoreUntil != null && DateTime.now().isBefore(ignoreUntil)) {
        return;
      }
      final hasStarted = _position > Duration.zero ||
          _duration > Duration.zero ||
          _player.state.position > Duration.zero ||
          _player.state.duration > Duration.zero ||
          (_player.state.width ?? 0) > 0 ||
          (_player.state.height ?? 0) > 0 ||
          _audioTracks.any((t) => t.id != 'auto' && t.id != 'no') ||
          _subtitleTracks.isNotEmpty;
      if (hasStarted) return;
      final lower = clean.toLowerCase();
      final isNonFatal = lower.contains('error while decoding') ||
          lower.contains('decoding frame') ||
          lower.contains('co located pocs') ||
          lower.contains('reference picture missing') ||
          lower.contains('non-existing pps') ||
          lower.contains('non-existing sps') ||
          lower.contains('concealing') ||
          lower.contains('packet corrupt') ||
          lower.contains('no frame!') ||
          lower.contains('discarding') ||
          lower.contains('overread') ||
          lower.contains('loading aborted') ||
          lower.contains('operation was aborted') ||
          lower.contains('audio device underrun') ||
          lower.contains('cannot set property') ||
          lower.contains('property not found') ||
          lower.contains('unknown option') ||
          lower.contains('option not found') ||
          lower.contains('hwdec') ||
          lower.contains('d3d11') ||
          lower.contains('dxva2') ||
          lower.contains('nvdec') ||
          lower.contains('hardware decoding') ||
          lower.contains('stream ends prematurely') ||
          lower.contains('invalid data found when processing input');
      if (isNonFatal) return;
      unawaited(_handlePlaybackError());
    });
    _posSub = _player.stream.position.listen((pos) {
      if (!mounted) return;
      if ((pos - _position).inMilliseconds.abs() >= 200 || pos == Duration.zero) {
        setState(() => _position = pos);
      }
    });
    _durSub = _player.stream.duration.listen((dur) {
      if (!mounted) return;
      if (dur != _duration) {
        setState(() => _duration = dur);
      }
    });
    _playingSub = _player.stream.playing.listen((playing) {
      if (!mounted) return;
      setState(() => _isPlaying = playing);
      if (playing) {
        _scheduleOsdAutoHide();
      } else {
        _osdHideTimer?.cancel();
        if (!_controlsVisible) {
          setState(() => _controlsVisible = true);
        }
      }
    });
    _bufferingSub = _player.stream.buffering.listen((buf) {
      if (!mounted) return;
      if (buf != _isBuffering) {
        setState(() => _isBuffering = buf);
      }
    });
    _tracksSub = _player.stream.tracks.listen((tracks) {
      if (!mounted) return;
      final realAudio = tracks.audio
          .where((t) => t.id != 'auto' && t.id != 'no')
          .toList();
      final realSub = tracks.subtitle
          .where((t) => t.id != 'auto' && t.id != 'no')
          .toList();
      setState(() {
        _audioTracks = realAudio.isNotEmpty ? realAudio : tracks.audio;
        _activeAudioTrack = _player.state.track.audio;
        _subtitleTracks = realSub;
        _activeSubtitleTrack = _player.state.track.subtitle;
      });
      if (!_didApplyInitialAudioTrack && realAudio.isNotEmpty) {
        if (widget.initialAudioTrackOrderIndex != null) {
          final idx = widget.initialAudioTrackOrderIndex!;
          if (idx >= 0 && idx < realAudio.length) {
            _didApplyInitialAudioTrack = true;
            unawaited(_player.setAudioTrack(realAudio[idx]));
          }
        } else {
          final curId = _player.state.track.audio.id;
          if (curId == 'no' || curId.isEmpty) {
            _didApplyInitialAudioTrack = true;
            unawaited(_player.setAudioTrack(realAudio.first));
          }
        }
      }
    });
    _trackSub = _player.stream.track.listen((trk) {
      if (!mounted) return;
      setState(() {
        _activeAudioTrack = trk.audio;
        _activeSubtitleTrack = trk.subtitle;
      });
    });
    unawaited(_openInitialStream());
    _scheduleOsdAutoHide();
  }

  void _scheduleOsdAutoHide() {
    _osdHideTimer?.cancel();
    _osdHideTimer = Timer(const Duration(seconds: 4), () {
      if (!mounted ||
          !_isPlaying ||
          _isHorizontalSeeking ||
          _isVerticalAdjusting ||
          _scrubOverrideMs != null) {
        return;
      }
      setState(() => _controlsVisible = false);
    });
  }

  void _wakeControls() {
    if (!_controlsVisible) {
      setState(() => _controlsVisible = true);
    }
    _scheduleOsdAutoHide();
  }

  static String _formatClock(Duration d) {
    final totalSec = d.inSeconds.clamp(0, 359999);
    final h = totalSec ~/ 3600;
    final m = (totalSec % 3600) ~/ 60;
    final s = totalSec % 60;
    if (h > 0) {
      return '${h.toString().padLeft(2, '0')}:${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
    }
    return '${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
  }

  Future<void> _openInitialStream() async {
    final resolver = widget.initialResolver;
    if (resolver != null) {
      try {
        // Run libmpv setup and AList URL resolution in parallel for instant startup!
        final results = await Future.wait<dynamic>([
          _configureMediaPlayer(),
          resolver(),
        ]);
        if (!mounted) return;
        final resolved = results[1] as ({
          String url,
          String fallbackUrl,
          Map<String, String> headers,
          String subtitle,
        });
        setState(() {
          _activeUrl = resolved.url;
          _activeFallbackUrl = resolved.fallbackUrl;
          _activeHeaders = resolved.headers;
          _isResolvingInitial = false;
        });
      } catch (_) {
        if (!mounted) return;
        setState(() => _isResolvingInitial = false);
        if (_activeUrl.isEmpty) {
          await _handlePlaybackError();
          return;
        }
      }
    } else {
      await _configureMediaPlayer();
    }
    if (!mounted) return;
    try {
      await _openActiveStream(position: widget.initialPosition);
    } catch (_) {
      await _handlePlaybackError();
    }
  }

  Future<String?> _sniffLocalFileContainerMime(String filePathOrUrl) async {
    if (filePathOrUrl.isEmpty ||
        filePathOrUrl.startsWith('http://') ||
        filePathOrUrl.startsWith('https://') ||
        filePathOrUrl.startsWith('smb://')) {
      return null;
    }
    try {
      String localPath = filePathOrUrl;
      if (localPath.startsWith('file://')) {
        localPath = Uri.parse(localPath).toFilePath();
      }
      final file = File(localPath);
      if (!await file.exists()) return null;
      final head = <int>[];
      await for (final chunk in file.openRead(0, 32)) {
        head.addAll(chunk);
        if (head.length >= 16) break;
      }
      return SmbClientService.sniffContainerMimeType(Uint8List.fromList(head));
    } catch (_) {
      return null;
    }
  }

  Future<void> _openActiveStream({Duration? position}) async {
    unawaited(CloudMusicController.stopAllBackgroundAudioForVideo());
    final targetUrl = RemoteStorageService.sanitizeStreamUrl(_activeUrl);
    final extraHeaders = <String, String>{};
    _activeHeaders.forEach((k, v) {
      final lk = k.trim().toLowerCase();
      if (v.trim().isEmpty) return;
      if (lk == 'user-agent' ||
          lk == 'referer' ||
          lk == 'referrer' ||
          lk == 'host' ||
          lk == 'connection' ||
          lk == 'range' ||
          lk == 'content-length') {
        return;
      }
      extraHeaders[k] = v;
    });
    final sniffedLocalMime = await _sniffLocalFileContainerMime(targetUrl);
    final urlPathLower =
        (Uri.tryParse(targetUrl)?.path ?? targetUrl).toLowerCase();
    final isRealMedia =
        sniffedLocalMime == 'application/vnd.rn-realmedia' ||
        urlPathLower.endsWith('.rmvb') ||
        urlPathLower.endsWith('.rm');
    final isDisguisedMatroska =
        sniffedLocalMime == 'video/x-matroska' &&
        !urlPathLower.endsWith('.mkv');
    try {
      final dynamic platform = _player.platform;
      final ua = _activeHeaders['User-Agent'] ??
          _activeHeaders['user-agent'] ??
          RemoteStorageService.defaultBrowserUserAgent;
      try {
        await platform.setProperty('user-agent', ua);
      } catch (_) {}
      final referer = _activeHeaders['Referer'] ??
          _activeHeaders['referer'] ??
          _activeHeaders['Referrer'] ??
          '';
      try {
        await platform.setProperty('referrer', referer);
      } catch (_) {}
      try {
        if (isRealMedia) {
          await platform.setProperty('demuxer-lavf-format', 'rm');
          await platform.setProperty('hwdec', 'no');
        } else if (isDisguisedMatroska) {
          await platform.setProperty('hwdec', 'no');
          await platform.setProperty('demuxer-lavf-format', '');
        } else {
          await platform.setProperty('demuxer-lavf-format', '');
        }
      } catch (_) {}
    } catch (_) {}
    await GlobalVideoVolumeController.instance.applyToPlayer(_player);
    await _player.open(
      Media(
        targetUrl,
        httpHeaders: extraHeaders.isEmpty ? null : extraHeaders,
        start: position,
      ),
      play: true,
    );
    if (mounted) {
      unawaited(GlobalVideoVolumeController.instance.applyToPlayer(_player));
    }
    if (mounted && _rate != 1.0) await _player.setRate(_rate);
  }

  Future<void> _handlePlaybackError() async {
    if (!mounted || _tryingFallback) return;
    _tryingFallback = true;
    try {
      final position = _player.state.position;

      // 0) If a rare MKV file has >1.5MB of attached fonts in its header and failed initial probe,
      //    expand probesize to 10MB and retry the current URL before switching routes!
      if (!_triedDeepProbe && _activeUrl.isNotEmpty) {
        _triedDeepProbe = true;
        _ignoreErrorsUntil =
            DateTime.now().add(const Duration(milliseconds: 1100));
        try {
          final dynamic platform = _player.platform;
          await platform.setProperty('demuxer-lavf-probesize', '10485760');
          await platform.setProperty('demuxer-lavf-analyzeduration', '5.0');
          await _openActiveStream(position: position);
          return;
        } catch (_) {}
      }

      // 1) If an AList direct proxy fallback URL (`/d/<path>?sign=...`) is available and we haven't tried it yet,
      //    switch to it so AList generates a fresh 302 redirect (critical for iOS / macOS / 115 raw_url 403).
      if (!_triedProxyFallback &&
          _activeFallbackUrl.isNotEmpty &&
          _activeUrl != _activeFallbackUrl) {
        _triedProxyFallback = true;
        _ignoreErrorsUntil =
            DateTime.now().add(const Duration(milliseconds: 900));
        setState(() {
          _activeUrl =
              RemoteStorageService.sanitizeStreamUrl(_activeFallbackUrl);
        });
        try {
          await _openActiveStream(position: position);
          return;
        } catch (_) {}
      }

      // 2) If AList's cached `/api/fs/get` link was stale or expired, force AList to refresh
      //    its file link (`refresh: true`) and retry with the fresh URL + headers!
      final refreshFn = widget.refreshEndpoint;
      if (!_triedRefreshEndpoint && refreshFn != null) {
        _triedRefreshEndpoint = true;
        try {
          final refreshed = await refreshFn();
          if (!mounted) return;
          final nextUrl =
              RemoteStorageService.sanitizeStreamUrl(refreshed.url);
          if (nextUrl.isNotEmpty) {
            _ignoreErrorsUntil =
                DateTime.now().add(const Duration(milliseconds: 900));
            setState(() {
              _activeUrl = nextUrl;
              if (refreshed.fallbackUrl.isNotEmpty) {
                _activeFallbackUrl = refreshed.fallbackUrl;
              }
              _activeHeaders = refreshed.headers;
            });
            await _openActiveStream(position: position);
            return;
          }
        } catch (_) {}
      }

      // 3) 115 direct -> 115 cloud transcode fallback
      final fallback = widget.fallback115;
      if (fallback != null && !_triedFallback) {
        _triedFallback = true;
        try {
          final alternate = await fallback();
          if (!mounted) return;
          if (alternate != null && alternate.proxyStreamUrl != _activeUrl) {
            _ignoreErrorsUntil =
                DateTime.now().add(const Duration(milliseconds: 900));
            setState(() {
              _activeUrl = alternate.proxyStreamUrl;
              _activeHeaders = alternate.playbackHeaders;
            });
            await _openActiveStream(position: position);
            return;
          }
        } catch (_) {}
      }
    } finally {
      _tryingFallback = false;
    }

    if (!mounted || _reportedPlaybackError) return;
    // Wait while libmpv is actively probing/buffering (up to 3.2 seconds)
    // so large SMB / MKV / RMVB files are never falsely declared failed during header/cue seek.
    for (int waitTick = 0; waitTick < 8; waitTick++) {
      await Future<void>.delayed(const Duration(milliseconds: 400));
      if (!mounted || _reportedPlaybackError) return;
      final started = (_position > Duration.zero ||
          _duration > Duration.zero ||
          _player.state.position > Duration.zero ||
          _player.state.duration > Duration.zero ||
          (_player.state.width ?? 0) > 0 ||
          (_player.state.height ?? 0) > 0 ||
          _audioTracks.any((t) => t.id != 'auto' && t.id != 'no') ||
          _subtitleTracks.isNotEmpty);
      if (started) return;
      if (!_isBuffering && !_player.state.buffering && waitTick >= 2) {
        break;
      }
    }
    if (!mounted || _reportedPlaybackError) return;
    final hasStartedNow = _isPlaying &&
        (_position > Duration.zero ||
            _duration > Duration.zero ||
            _player.state.position > Duration.zero ||
            _player.state.duration > Duration.zero ||
            (_player.state.width ?? 0) > 0 ||
            (_player.state.height ?? 0) > 0 ||
            _audioTracks.any((t) => t.id != 'auto' && t.id != 'no') ||
            _subtitleTracks.isNotEmpty);
    if (hasStartedNow ||
        _player.state.duration > Duration.zero ||
        (_player.state.width ?? 0) > 0) {
      return;
    }
    _reportedPlaybackError = true;
    if (Platform.isAndroid && !widget.OpenedFromExoFallback) {
      await _openInEmbeddedExoPlayer();
      return;
    }
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(
        content: Text(
          widget.fallback115 == null
              ? '视频播放失败，请确认文件格式和网络连接'
              : '115 原画和云转码均无法播放，请检查文件状态',
        ),
      ),
    );
  }

  Future<void> _configureMediaPlayer() async {
    try {
      final dynamic platform = _player.platform;
      final isMobileOrTv = Platform.isAndroid || Platform.isIOS;
      final props = <String, String>{
        'hwdec': Platform.isAndroid ? 'mediacodec-copy' : 'auto-safe',
        'hwdec-codecs': 'h264,hevc,vp8,vp9,av1',
        'vd-lavc-software-fallback': 'yes',
        'vd-lavc-dr': 'yes',
        'vd-lavc-fast': 'no',
        'vd-lavc-skiploopfilter': 'nonref',
        'vd-lavc-threads': '0',
        'ad-lavc-threads': '0',
        'aid': 'auto',
        'sid': 'auto',
        'mute': 'no',
        'volume': GlobalVideoVolumeController.instance.effectiveVolume
            .round()
            .toString(),
        'ad-lavc-downmix': 'yes',
        'audio-channels': 'stereo',
        'audio-normalize-downmix': 'yes',
        'audio-spdif': '',
        'hr-seek': 'no',
        'hr-seek-framedrop': 'yes',
        'framedrop': 'vo',
        'demuxer-thread': 'yes',
        // Fast-start & disguised RMVB/MKV tuning: 256KB stream block size + 5MB probesize
        'stream-buffer-size': '262144',
        'demuxer-lavf-probesize': '5242880',
        'demuxer-lavf-analyzeduration': '3.0',
        'demuxer-mkv-probe-start-time': 'no',
        'cache': 'yes',
        'cache-on-disk': 'no',
        'cache-secs': isMobileOrTv ? '90' : '180',
        'cache-pause': 'yes',
        'cache-pause-initial': 'no',
        'cache-pause-wait': '0.2',
        'demuxer-max-bytes': isMobileOrTv ? '100663296' : '201326592',
        'demuxer-max-back-bytes': isMobileOrTv ? '25165824' : '33554432',
        'demuxer-readahead-secs': isMobileOrTv ? '60' : '90',
        'network-timeout': '15',
        'tls-verify': 'no',
        'stream-lavf-o':
            'reconnect=1,reconnect_streamed=1,reconnect_on_network_error=1,reconnect_on_http_error=5xx,reconnect_delay_max=3',
      };
      for (final entry in props.entries) {
        try {
          await platform.setProperty(entry.key, entry.value);
        } catch (_) {}
      }
    } catch (_) {}
  }

  void _toggleOrientation() {
    if (!(Platform.isAndroid || Platform.isIOS)) return;
    final mq = MediaQuery.maybeSizeOf(context);
    final isLandscape =
        _landscapeOverride ?? (mq != null && mq.width > mq.height);
    final nextLandscape = !isLandscape;
    setState(() {
      _landscapeOverride = nextLandscape;
      _didChangeOrientation = true;
      _controlsVisible = true;
    });
    _scheduleOsdAutoHide();
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    if (nextLandscape) {
      SystemChrome.setPreferredOrientations(const [
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
    } else {
      SystemChrome.setPreferredOrientations(const [
        DeviceOrientation.portraitUp,
      ]);
    }
  }

  void _cycleFitMode() {
    setState(() {
      _fitMode = switch (_fitMode) {
        'fit' => 'cover',
        'cover' => 'fill',
        _ => 'fit',
      };
    });
    _wakeControls();
  }

  BoxFit _resolveBoxFit() {
    return switch (_fitMode) {
      'cover' => BoxFit.cover,
      'fill' => BoxFit.fill,
      _ => BoxFit.contain,
    };
  }

  String _fitModeLabel() {
    return switch (_fitMode) {
      'cover' => '铺满',
      'fill' => '拉伸',
      _ => '适应',
    };
  }

  void _seekRelativeSeconds(int deltaSeconds) {
    final pos = _player.state.position;
    final dur = _duration.inMilliseconds > 0 ? _duration : _player.state.duration;
    final target = pos + Duration(seconds: deltaSeconds);
    final clamped = target < Duration.zero
        ? Duration.zero
        : (dur > Duration.zero && target > dur ? dur : target);
    setState(() => _position = clamped);
    _player.seek(clamped);
    _wakeControls();
  }

  void _onGlobalVideoVolumeChanged() {
    if (!mounted) return;
    final nextVol = GlobalVideoVolumeController.instance.effectiveVolume;
    if ((_volumePercent - nextVol).abs() > 0.1) {
      setState(() => _volumePercent = nextVol);
    }
  }

  @override
  void dispose() {
    GlobalVideoVolumeController.instance.removeListener(
      _onGlobalVideoVolumeChanged,
    );
    GlobalVideoVolumeController.instance.detachVideoPlayer(_player);
    _osdHideTimer?.cancel();
    _playbackErrors?.cancel();
    _posSub?.cancel();
    _durSub?.cancel();
    _playingSub?.cancel();
    _bufferingSub?.cancel();
    _tracksSub?.cancel();
    _trackSub?.cancel();
    if (Platform.isAndroid || Platform.isIOS) {
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
      if (_didChangeOrientation) {
        SystemChrome.setPreferredOrientations(const []);
      }
    }
    _player.dispose();
    super.dispose();
  }

  Future<void> _openInEmbeddedExoPlayer() async {
    if (!Platform.isAndroid || !mounted) return;
    final curMs = _player.state.position.inMilliseconds;
    await _player.pause();
    final res = await TvPlatformService.openNativeExoPlayer(
      streamUrl: _activeUrl,
      fallbackUrl: _activeFallbackUrl,
      title: widget.title,
      headers: _activeHeaders,
      startPositionMs: curMs,
    );
    if (!mounted) return;
    if (res.positionMs > 1000) {
      await _player.seek(Duration(milliseconds: res.positionMs));
    }
    final errStr = res.error ?? '';
    if (errStr.startsWith('FALLBACK_MPV_SOFT_AUDIO')) {
      if (errStr.startsWith('FALLBACK_MPV_SOFT_AUDIO:')) {
        final idx = int.tryParse(
          errStr.substring('FALLBACK_MPV_SOFT_AUDIO:'.length),
        );
        final realTracks = _player.state.tracks.audio
            .where((t) => t.id != 'auto' && t.id != 'no')
            .toList();
        if (idx != null && idx >= 0 && idx < realTracks.length) {
          await _player.setAudioTrack(realTracks[idx]);
        }
      }
      await _player.play();
    }
  }

  String _formatAudioTrackTitle(AudioTrack t, int index) {
    final parts = <String>[];
    final lang = (t.language ?? '').trim().toLowerCase();
    final rawTitle = (t.title ?? '').trim();
    if (rawTitle.contains('国语') || rawTitle.contains('国配') || lang.startsWith('cmn')) {
      parts.add('国语');
    } else if (rawTitle.contains('粤语') || lang.startsWith('yue')) {
      parts.add('粤语');
    } else if (lang.startsWith('zh') || lang.startsWith('chi') || lang.startsWith('zho')) {
      parts.add('中文');
    } else if (lang.startsWith('en')) {
      parts.add('英语');
    } else if (lang.startsWith('ja') || lang.startsWith('jpn')) {
      parts.add('日语');
    } else if (lang.startsWith('ko') || lang.startsWith('kor')) {
      parts.add('韩语');
    } else if (lang.isNotEmpty && lang != 'und') {
      parts.add(lang.toUpperCase());
    } else {
      parts.add('音轨 ${index + 1}');
    }
    if (rawTitle.isNotEmpty && !parts.any((p) => rawTitle == p)) {
      parts.add(rawTitle);
    }
    final codec = (t.codec ?? '').trim();
    if (codec.isNotEmpty) {
      parts.add(codec.toUpperCase());
    }
    if ((t.channelscount ?? 0) > 0) {
      final ch = t.channelscount!;
      parts.add(ch == 8 ? '7.1' : (ch == 6 ? '5.1' : (ch == 2 ? '2.0' : '${ch}ch')));
    }
    return parts.join(' · ');
  }

  String _formatSubtitleTrackTitle(SubtitleTrack t, int index) {
    final parts = <String>[];
    final lang = (t.language ?? '').trim().toLowerCase();
    final rawTitle = (t.title ?? '').trim();
    if (rawTitle.contains('简') || lang.contains('chs') || lang.contains('hans')) {
      parts.add('简体中文');
    } else if (rawTitle.contains('繁') || lang.contains('cht') || lang.contains('hant')) {
      parts.add('繁体中文');
    } else if (lang.startsWith('zh') || lang.startsWith('chi') || lang.startsWith('zho')) {
      parts.add('中文字幕');
    } else if (lang.startsWith('en')) {
      parts.add('英文字幕');
    } else if (lang.isNotEmpty && lang != 'und') {
      parts.add(lang.toUpperCase());
    } else {
      parts.add('字幕 ${index + 1}');
    }
    if (rawTitle.isNotEmpty && !parts.any((p) => rawTitle == p)) {
      parts.add(rawTitle);
    }
    final codec = (t.codec ?? '').trim();
    if (codec.isNotEmpty) {
      parts.add(codec.toUpperCase());
    }
    return parts.join(' · ');
  }

  Future<void> _applyAudioChannelMode(String mode) async {
    setState(() => _audioChannelMode = mode);
    try {
      final dynamic platform = _player.platform;
      switch (mode) {
        case 'left':
          await platform.setProperty('audio-channels', 'stereo');
          await platform.setProperty(
            'af',
            'lavfi=[pan=stereo|c0=c0|c1=c0]',
          );
          break;
        case 'right':
          await platform.setProperty('audio-channels', 'stereo');
          await platform.setProperty(
            'af',
            'lavfi=[pan=stereo|c0=c1|c1=c1]',
          );
          break;
        case 'boost':
          await platform.setProperty('audio-channels', 'stereo');
          await platform.setProperty(
            'af',
            'lavfi=[volume=1.8]',
          );
          break;
        case 'native':
          await platform.setProperty('af', '');
          await platform.setProperty('audio-channels', 'auto-safe');
          break;
        case 'stereo':
        default:
          await platform.setProperty('af', '');
          await platform.setProperty('ad-lavc-downmix', 'yes');
          await platform.setProperty('audio-channels', 'stereo');
          break;
      }
    } catch (_) {}
  }

  Future<void> _pickExternalSubtitleFile(BuildContext sheetCtx) async {
    try {
      final res = await NativeUtilsChannelHub.pickSystemFiles(
        mediaOnly: false,
        allowMultiple: false,
      );
      if (res != null && res.isNotEmpty) {
        final path = (res.first['path'] ?? '').toString().trim();
        if (path.isNotEmpty) {
          final name = path.split(RegExp(r'[/\\]')).last;
          final sub = SubtitleTrack.uri(
            Uri.file(path).toString(),
            title: name,
          );
          await _player.setSubtitleTrack(sub);
          if (mounted) {
            setState(() {
              _externalSubtitleName = name;
              _activeSubtitleTrack = sub;
            });
          }
          if (sheetCtx.mounted) {
            Navigator.of(sheetCtx).pop();
          }
        }
      }
    } catch (_) {}
  }

  /// VidHub-style translucent bottom sheet for Audio Track & Channel Selection
  Future<void> _showAudioTrackSelectorDialog() async {
    final realTracks = _player.state.tracks.audio
        .where((t) => t.id != 'auto' && t.id != 'no')
        .toList();
    final tracks = realTracks.isNotEmpty ? realTracks : _audioTracks;
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xF2101622),
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
      ),
      builder: (ctx) {
        return StatefulBuilder(
          builder: (ctx, setSheetState) {
            final current = _player.state.track.audio;
            return SafeArea(
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: 640,
                  maxHeight: MediaQuery.sizeOf(ctx).height * 0.76,
                ),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(20, 12, 20, 16),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Center(
                        child: Container(
                          width: 38,
                          height: 4,
                          decoration: BoxDecoration(
                            color: Colors.white24,
                            borderRadius: BorderRadius.circular(2),
                          ),
                        ),
                      ),
                      const SizedBox(height: 14),
                      Row(
                        children: [
                          const Icon(
                            Icons.surround_sound_rounded,
                            color: Color(0xFF38BDF8),
                            size: 22,
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Text(
                              '声音 · 声道与音轨选择 (${tracks.length})',
                              style: const TextStyle(
                                fontSize: 16,
                                fontWeight: FontWeight.w700,
                                color: Colors.white,
                              ),
                            ),
                          ),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 3,
                            ),
                            decoration: BoxDecoration(
                              color: const Color(0xFF0284C7)
                                  .withValues(alpha: 0.25),
                              borderRadius: BorderRadius.circular(8),
                            ),
                            child: const Text(
                              'TrueHD / DTS / 杜比混音',
                              style: TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w600,
                                color: Color(0xFF7DD3FC),
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      const Text(
                        '声道输出模式',
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w700,
                          color: Colors.white70,
                        ),
                      ),
                      const SizedBox(height: 8),
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          for (final item in const [
                            ('stereo', '立体声混音 (推荐)'),
                            ('left', '左声道单音'),
                            ('right', '右声道单音'),
                            ('boost', '人声/音量增强'),
                            ('native', '原生多声道'),
                          ])
                            TvInkWell(
                              borderRadius: BorderRadius.circular(10),
                              onTap: () async {
                                await _applyAudioChannelMode(item.$1);
                                setSheetState(() {});
                              },
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 12,
                                  vertical: 7,
                                ),
                                decoration: BoxDecoration(
                                  color: _audioChannelMode == item.$1
                                      ? const Color(0xFF0284C7)
                                      : Colors.white.withValues(alpha: 0.08),
                                  borderRadius: BorderRadius.circular(10),
                                  border: Border.all(
                                    color: _audioChannelMode == item.$1
                                        ? const Color(0xFF7DD3FC)
                                        : Colors.white12,
                                  ),
                                ),
                                child: Text(
                                  item.$2,
                                  style: TextStyle(
                                    fontSize: 12.5,
                                    fontWeight: _audioChannelMode == item.$1
                                        ? FontWeight.w700
                                        : FontWeight.w500,
                                    color: Colors.white,
                                  ),
                                ),
                              ),
                            ),
                        ],
                      ),
                      const SizedBox(height: 14),
                      const Text(
                        '音频轨道列表',
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w700,
                          color: Colors.white70,
                        ),
                      ),
                      const SizedBox(height: 8),
                      if (tracks.isEmpty)
                        const Padding(
                          padding: EdgeInsets.symmetric(vertical: 22),
                          child: Center(
                            child: Text(
                              '当前视频流使用默认音轨，或正在解析多音轨列表...',
                              style: TextStyle(
                                color: Colors.white70,
                                fontSize: 13.5,
                              ),
                            ),
                          ),
                        )
                      else
                        Flexible(
                          child: ListView.separated(
                            shrinkWrap: true,
                            itemCount: tracks.length,
                            separatorBuilder: (_, __) =>
                                const SizedBox(height: 8),
                            itemBuilder: (_, idx) {
                              final t = tracks[idx];
                              final isSelected = current.id == t.id;
                              final label = _formatAudioTrackTitle(t, idx);
                              return TvInkWell(
                                autofocus: isSelected || idx == 0,
                                borderRadius: BorderRadius.circular(14),
                                onTap: () async {
                                  await _player.setAudioTrack(t);
                                  if (mounted) {
                                    setState(() => _activeAudioTrack = t);
                                  }
                                  if (ctx.mounted) {
                                    Navigator.of(ctx).pop();
                                  }
                                },
                                child: Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 16,
                                    vertical: 13,
                                  ),
                                  decoration: BoxDecoration(
                                    color: isSelected
                                        ? const Color(0xFF0284C7)
                                            .withValues(alpha: 0.28)
                                        : Colors.white.withValues(alpha: 0.06),
                                    borderRadius: BorderRadius.circular(14),
                                    border: Border.all(
                                      color: isSelected
                                          ? const Color(0xFF38BDF8)
                                          : Colors.white12,
                                      width: isSelected ? 1.5 : 1.0,
                                    ),
                                  ),
                                  child: Row(
                                    children: [
                                      Icon(
                                        isSelected
                                            ? Icons.check_circle_rounded
                                            : Icons.audiotrack_rounded,
                                        size: 20,
                                        color: isSelected
                                            ? const Color(0xFF38BDF8)
                                            : Colors.white54,
                                      ),
                                      const SizedBox(width: 12),
                                      Expanded(
                                        child: Text(
                                          label,
                                          style: TextStyle(
                                            fontSize: 14,
                                            fontWeight: isSelected
                                                ? FontWeight.w700
                                                : FontWeight.w500,
                                            color: Colors.white,
                                          ),
                                        ),
                                      ),
                                      if (isSelected)
                                        const Text(
                                          '当前使用',
                                          style: TextStyle(
                                            fontSize: 11.5,
                                            fontWeight: FontWeight.w700,
                                            color: Color(0xFF38BDF8),
                                          ),
                                        ),
                                    ],
                                  ),
                                ),
                              );
                            },
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            );
          },
        );
      },
    );
    _wakeControls();
  }

  /// VidHub-style translucent bottom sheet for Subtitle Track Selection
  Future<void> _showSubtitleSelectorSheet() async {
    final realSubs = _player.state.tracks.subtitle
        .where((t) => t.id != 'auto' && t.id != 'no')
        .toList();
    final subs = realSubs.isNotEmpty ? realSubs : _subtitleTracks;
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xF2101622),
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
      ),
      builder: (ctx) {
        final current = _player.state.track.subtitle;
        final isOff = current.id == 'no';
        return SafeArea(
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxWidth: 620,
              maxHeight: MediaQuery.sizeOf(ctx).height * 0.68,
            ),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(20, 12, 20, 16),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Center(
                    child: Container(
                      width: 38,
                      height: 4,
                      decoration: BoxDecoration(
                        color: Colors.white24,
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                  ),
                  const SizedBox(height: 14),
                  Row(
                    children: [
                      const Icon(
                        Icons.subtitles_rounded,
                        color: Color(0xFF38BDF8),
                        size: 22,
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          '字幕选择 (${subs.length} 条内嵌字幕)',
                          style: const TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w700,
                            color: Colors.white,
                          ),
                        ),
                      ),
                      TextButton.icon(
                        onPressed: () => _pickExternalSubtitleFile(ctx),
                        icon: const Icon(
                          Icons.folder_open_rounded,
                          size: 16,
                          color: Color(0xFF38BDF8),
                        ),
                        label: Text(
                          _externalSubtitleName != null
                              ? '外挂: $_externalSubtitleName'
                              : '加载外挂字幕 (.srt/.ass)',
                          style: const TextStyle(
                            fontSize: 12.5,
                            color: Color(0xFF7DD3FC),
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 14),
                  Flexible(
                    child: ListView(
                      shrinkWrap: true,
                      children: [
                        TvInkWell(
                          borderRadius: BorderRadius.circular(14),
                          onTap: () async {
                            await _player.setSubtitleTrack(SubtitleTrack.no());
                            if (mounted) {
                              setState(
                                () => _activeSubtitleTrack = SubtitleTrack.no(),
                              );
                            }
                            if (ctx.mounted) Navigator.of(ctx).pop();
                          },
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 16,
                              vertical: 13,
                            ),
                            decoration: BoxDecoration(
                              color: isOff
                                  ? const Color(0xFF0284C7).withValues(alpha: 0.28)
                                  : Colors.white.withValues(alpha: 0.06),
                              borderRadius: BorderRadius.circular(14),
                              border: Border.all(
                                color: isOff
                                    ? const Color(0xFF38BDF8)
                                    : Colors.white12,
                              ),
                            ),
                            child: Row(
                              children: [
                                Icon(
                                  isOff
                                      ? Icons.check_circle_rounded
                                      : Icons.subtitles_off_outlined,
                                  size: 20,
                                  color: isOff
                                      ? const Color(0xFF38BDF8)
                                      : Colors.white54,
                                ),
                                const SizedBox(width: 12),
                                const Expanded(
                                  child: Text(
                                    '关闭字幕',
                                    style: TextStyle(
                                      fontSize: 14,
                                      fontWeight: FontWeight.w600,
                                      color: Colors.white,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                        if (subs.isEmpty)
                          const Padding(
                            padding: EdgeInsets.symmetric(vertical: 20),
                            child: Center(
                              child: Text(
                                '当前视频未检测到内嵌字幕轨',
                                style: TextStyle(
                                  color: Colors.white54,
                                  fontSize: 13,
                                ),
                              ),
                            ),
                          )
                        else
                          for (var idx = 0; idx < subs.length; idx++) ...[
                            const SizedBox(height: 8),
                            Builder(
                              builder: (_) {
                                final t = subs[idx];
                                final isSelected = !isOff && current.id == t.id;
                                final label = _formatSubtitleTrackTitle(t, idx);
                                return TvInkWell(
                                  borderRadius: BorderRadius.circular(14),
                                  onTap: () async {
                                    await _player.setSubtitleTrack(t);
                                    if (mounted) {
                                      setState(() => _activeSubtitleTrack = t);
                                    }
                                    if (ctx.mounted) Navigator.of(ctx).pop();
                                  },
                                  child: Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 16,
                                      vertical: 13,
                                    ),
                                    decoration: BoxDecoration(
                                      color: isSelected
                                          ? const Color(0xFF0284C7)
                                              .withValues(alpha: 0.28)
                                          : Colors.white.withValues(alpha: 0.06),
                                      borderRadius: BorderRadius.circular(14),
                                      border: Border.all(
                                        color: isSelected
                                            ? const Color(0xFF38BDF8)
                                            : Colors.white12,
                                        width: isSelected ? 1.5 : 1.0,
                                      ),
                                    ),
                                    child: Row(
                                      children: [
                                        Icon(
                                          isSelected
                                              ? Icons.check_circle_rounded
                                              : Icons.closed_caption_outlined,
                                          size: 20,
                                          color: isSelected
                                              ? const Color(0xFF38BDF8)
                                              : Colors.white54,
                                        ),
                                        const SizedBox(width: 12),
                                        Expanded(
                                          child: Text(
                                            label,
                                            style: TextStyle(
                                              fontSize: 14,
                                              fontWeight: isSelected
                                                  ? FontWeight.w700
                                                  : FontWeight.w500,
                                              color: Colors.white,
                                            ),
                                          ),
                                        ),
                                        if (isSelected)
                                          const Text(
                                            '当前字幕',
                                            style: TextStyle(
                                              fontSize: 11.5,
                                              fontWeight: FontWeight.w700,
                                              color: Color(0xFF38BDF8),
                                            ),
                                          ),
                                      ],
                                    ),
                                  ),
                                );
                              },
                            ),
                          ],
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
    _wakeControls();
  }

  /// VidHub-style translucent bottom sheet for Playback Speed Selection
  Future<void> _showSpeedSelectorSheet() async {
    const speeds = <double>[0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 3.0];
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xF2101622),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
      ),
      builder: (ctx) {
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 12, 20, 20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Center(
                  child: Container(
                    width: 38,
                    height: 4,
                    decoration: BoxDecoration(
                      color: Colors.white24,
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),
                const SizedBox(height: 14),
                const Row(
                  children: [
                    Icon(
                      Icons.speed_rounded,
                      color: Color(0xFF38BDF8),
                      size: 22,
                    ),
                    SizedBox(width: 10),
                    Text(
                      '倍速播放 (长按画面可临时 3.0x 快进)',
                      style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                        color: Colors.white,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 16),
                Wrap(
                  spacing: 10,
                  runSpacing: 10,
                  children: speeds.map((spd) {
                    final selected = (_rate - spd).abs() < 0.01;
                    return TvInkWell(
                      borderRadius: BorderRadius.circular(14),
                      onTap: () {
                        setState(() => _rate = spd);
                        _player.setRate(spd);
                        Navigator.of(ctx).pop();
                      },
                      child: Container(
                        width: 92,
                        padding: const EdgeInsets.symmetric(vertical: 12),
                        alignment: Alignment.center,
                        decoration: BoxDecoration(
                          color: selected
                              ? const Color(0xFF0284C7)
                              : Colors.white.withValues(alpha: 0.08),
                          borderRadius: BorderRadius.circular(14),
                          border: Border.all(
                            color: selected
                                ? const Color(0xFF7DD3FC)
                                : Colors.white12,
                            width: selected ? 1.5 : 1.0,
                          ),
                        ),
                        child: Text(
                          spd == 1.0 ? '1.0x 正常' : '${spd}x',
                          style: TextStyle(
                            fontSize: 13.5,
                            fontWeight:
                                selected ? FontWeight.w700 : FontWeight.w500,
                            color: Colors.white,
                          ),
                        ),
                      ),
                    );
                  }).toList(),
                ),
              ],
            ),
          ),
        );
      },
    );
    _wakeControls();
  }

  Widget _buildVidHubActionChip({
    required IconData icon,
    required String label,
    required VoidCallback onTap,
    bool highlighted = false,
  }) {
    return TvInkWell(
      borderRadius: BorderRadius.circular(18),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        decoration: BoxDecoration(
          color: highlighted
              ? const Color(0xFF0284C7).withValues(alpha: 0.34)
              : Colors.white.withValues(alpha: 0.11),
          borderRadius: BorderRadius.circular(18),
          border: Border.all(
            color: highlighted
                ? const Color(0xFF38BDF8)
                : Colors.white.withValues(alpha: 0.16),
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              icon,
              size: 16,
              color: highlighted ? const Color(0xFF7DD3FC) : Colors.white,
            ),
            const SizedBox(width: 5),
            Text(
              label,
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: highlighted ? FontWeight.w700 : FontWeight.w600,
                color: Colors.white,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _build115Button() {
    if (widget.fallback115 == null) return const SizedBox.shrink();
    return Video115AccelerateButton(
      api: widget.api,
      downloadUrlBuilder: () => _activeUrl,
      videoNameBuilder: () => widget.title,
      headersBuilder: () => _activeHeaders,
      player: _player,
      selected115Url: _using115Direct ? _activeUrl : null,
      compact: true,
      overlayStyle: true,
      onResolved: (resolved) async {
        if (!mounted) return;
        final curSec = _player.state.position.inSeconds;
        setState(() {
          _using115Direct = true;
          _activeUrl = resolved.proxyStreamUrl;
          _activeHeaders = resolved.playbackHeaders;
        });
        await _openActiveStream(
          position: curSec > 2 ? Duration(seconds: curSec) : null,
        );
      },
    );
  }

  String _resolutionBadgeText() {
    final w = _player.state.width ?? 0;
    final h = _player.state.height ?? 0;
    final maxDim = w > h ? w : h;
    if (maxDim >= 3600) return '4K UHD';
    if (maxDim >= 2400) return '2K QHD';
    if (maxDim >= 1800) return '1080P';
    if (maxDim >= 1200) return '720P';
    return '';
  }

  Widget _buildInteractiveVideoStage({required bool isMobileDialog}) {
    return LayoutBuilder(
      builder: (context, stageConstraints) {
        final stageW = stageConstraints.maxWidth.clamp(220.0, 1920.0);
        final stageH = stageConstraints.maxHeight.clamp(180.0, 1200.0);
        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () {
            setState(() => _controlsVisible = !_controlsVisible);
            if (_controlsVisible) {
              _scheduleOsdAutoHide();
            }
          },
          onDoubleTap: () {
            if (_isScreenLocked) {
              _wakeControls();
              return;
            }
            _player.playOrPause();
            _wakeControls();
          },
          onLongPressStart: (_) {
            if (_isScreenLocked) return;
            setState(() => _isLongPressFastForward = true);
            _player.setRate(3.0);
          },
          onLongPressEnd: (_) {
            if (!_isLongPressFastForward) return;
            setState(() => _isLongPressFastForward = false);
            _player.setRate(_rate);
          },
          onLongPressCancel: () {
            if (!_isLongPressFastForward) return;
            setState(() => _isLongPressFastForward = false);
            _player.setRate(_rate);
          },
          onVerticalDragStart: (details) {
            if (_isScreenLocked) return;
            if (details.localPosition.dx <= 36.0 ||
                details.localPosition.dx >= stageW - 36.0) {
              return;
            }
            setState(() {
              _isVerticalAdjusting = true;
              // VidHub gesture standard: Left half = Brightness, Right half = Volume
              _isVerticalBrightness = details.localPosition.dx < stageW * 0.5;
            });
          },
          onVerticalDragUpdate: (details) {
            if (!_isVerticalAdjusting || _isScreenLocked) return;
            final delta = (-details.delta.dy / stageH) * 130.0;
            if (_isVerticalBrightness) {
              setState(() {
                _brightnessPercent =
                    (_brightnessPercent + delta).clamp(10.0, 100.0);
              });
            } else {
              final baseVol = GlobalVideoVolumeController.instance.effectiveVolume;
              final nextVol = (baseVol + delta).clamp(0.0, 100.0);
              setState(() => _volumePercent = nextVol);
              GlobalVideoVolumeController.instance.setVolume(nextVol);
            }
          },
          onVerticalDragEnd: (_) {
            if (!_isVerticalAdjusting) return;
            setState(() => _isVerticalAdjusting = false);
          },
          onHorizontalDragStart: (details) {
            if (_isScreenLocked) return;
            if (details.globalPosition.dx <= 36.0) return;
            setState(() {
              _isHorizontalSeeking = true;
              _seekStartPos = _player.state.position;
              _seekPreviewPos = _seekStartPos;
            });
          },
          onHorizontalDragUpdate: (details) {
            if (!_isHorizontalSeeking || _isScreenLocked) return;
            final maxSec = _duration.inSeconds > 0 ? _duration.inSeconds : 300;
            final spanSec = maxSec.clamp(60, 240);
            final deltaMs =
                ((details.delta.dx / stageW) * spanSec * 1000).round();
            final nextMs = (_seekPreviewPos.inMilliseconds + deltaMs)
                .clamp(0, maxSec * 1000);
            setState(() {
              _seekPreviewPos = Duration(milliseconds: nextMs);
            });
          },
          onHorizontalDragEnd: (_) {
            if (!_isHorizontalSeeking) return;
            final target = _seekPreviewPos;
            setState(() {
              _isHorizontalSeeking = false;
              _position = target;
            });
            _player.seek(target);
            _wakeControls();
          },
          child: Stack(
            fit: StackFit.expand,
            children: [
              Video(
                controller: _controller,
                width: stageConstraints.maxWidth,
                height: stageConstraints.maxHeight,
                fit: _resolveBoxFit(),
                fill: Colors.black,
                pauseUponEnteringBackgroundMode: false,
                resumeUponEnteringForegroundMode: true,
                controls: NoVideoControls,
              ),
              // Software brightness dimming layer when user swipes down on left side
              if (_brightnessPercent < 99.0)
                IgnorePointer(
                  child: Container(
                    color: Colors.black.withValues(
                      alpha: ((100.0 - _brightnessPercent) / 115.0)
                          .clamp(0.0, 0.78),
                    ),
                  ),
                ),
              // Long-press 3.0x fast-forward HUD pill
              if (_isLongPressFastForward)
                Positioned(
                  top: isMobileDialog ? 68 : 18,
                  left: 0,
                  right: 0,
                  child: Center(
                    child: IgnorePointer(
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 16,
                          vertical: 7,
                        ),
                        decoration: BoxDecoration(
                          color: const Color(0xE60B111E),
                          borderRadius: BorderRadius.circular(22),
                          border: Border.all(
                            color: const Color(0xFF38BDF8),
                          ),
                        ),
                        child: const Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.fast_forward_rounded,
                              size: 17,
                              color: Color(0xFF38BDF8),
                            ),
                            SizedBox(width: 6),
                            Text(
                              '3.0x 倍速快进中',
                              style: TextStyle(
                                color: Colors.white,
                                fontSize: 13,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              // Left Brightness / Right Volume vertical swipe HUD capsule (VidHub style)
              if (_isVerticalAdjusting)
                Center(
                  child: IgnorePointer(
                    child: Container(
                      width: 175,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 18,
                        vertical: 14,
                      ),
                      decoration: BoxDecoration(
                        color: const Color(0xE60B111E),
                        borderRadius: BorderRadius.circular(18),
                        border: Border.all(color: Colors.white24),
                      ),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Row(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              Icon(
                                _isVerticalBrightness
                                    ? Icons.wb_sunny_rounded
                                    : (_volumePercent <= 0
                                        ? Icons.volume_off_rounded
                                        : Icons.volume_up_rounded),
                                color: const Color(0xFF38BDF8),
                                size: 20,
                              ),
                              const SizedBox(width: 8),
                              Text(
                                _isVerticalBrightness
                                    ? '亮度 ${_brightnessPercent.round()}%'
                                    : '音量 ${_volumePercent.round()}%',
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 14,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 10),
                          ClipRRect(
                            borderRadius: BorderRadius.circular(4),
                            child: LinearProgressIndicator(
                              value: (_isVerticalBrightness
                                      ? _brightnessPercent
                                      : _volumePercent) /
                                  100.0,
                              minHeight: 5,
                              backgroundColor: Colors.white24,
                              valueColor: const AlwaysStoppedAnimation<Color>(
                                Color(0xFF38BDF8),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                )
              // Horizontal swipe seek HUD capsule (VidHub style)
              else if (_isHorizontalSeeking)
                Center(
                  child: IgnorePointer(
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 22,
                        vertical: 14,
                      ),
                      decoration: BoxDecoration(
                        color: const Color(0xE60B111E),
                        borderRadius: BorderRadius.circular(18),
                        border: Border.all(color: Colors.white24),
                      ),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            '${_seekPreviewPos >= _seekStartPos ? "⏩" : "⏪"}  ${_formatClock(_seekPreviewPos)} / ${_formatClock(_duration)}',
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 17,
                              fontWeight: FontWeight.w800,
                              fontFeatures: [FontFeature.tabularFigures()],
                            ),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            '${(_seekPreviewPos.inSeconds - _seekStartPos.inSeconds) >= 0 ? "+" : ""}${_seekPreviewPos.inSeconds - _seekStartPos.inSeconds} 秒',
                            style: const TextStyle(
                              color: Color(0xFF38BDF8),
                              fontSize: 12.5,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                )
              // VidHub Center Loading / Buffering Capsule
              else if (_isResolvingInitial || _isBuffering)
                Center(
                  child: IgnorePointer(
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 22,
                        vertical: 16,
                      ),
                      decoration: BoxDecoration(
                        color: const Color(0xD90B111E),
                        borderRadius: BorderRadius.circular(18),
                        border: Border.all(color: Colors.white12),
                      ),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const SizedBox(
                            width: 30,
                            height: 30,
                            child: CircularProgressIndicator(
                              strokeWidth: 2.8,
                              color: Color(0xFF38BDF8),
                            ),
                          ),
                          const SizedBox(height: 10),
                          Text(
                            _isResolvingInitial
                                ? '正在连接高速视频源...'
                                : '正在缓冲视频流...',
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final mqSize = MediaQuery.sizeOf(context);
    final viewPadding = MediaQuery.viewPaddingOf(context);
    final isLandscape =
        _landscapeOverride ?? (mqSize.width > mqSize.height);
    final effectiveDurMs = _duration.inMilliseconds > 0
        ? _duration.inMilliseconds.toDouble()
        : (_player.state.duration.inMilliseconds > 0
            ? _player.state.duration.inMilliseconds.toDouble()
            : 1.0);
    final effectivePosMs = (_scrubOverrideMs ??
            _position.inMilliseconds.toDouble())
        .clamp(0.0, effectiveDurMs);
    final remainingDur = Duration(
      milliseconds: (effectiveDurMs - effectivePosMs).round().clamp(0, 359999000),
    );

    final showHud = _controlsVisible && !_isScreenLocked;
    final topInset = viewPadding.top > 6 ? viewPadding.top : 12.0;
    final bottomInset = viewPadding.bottom > 6 ? viewPadding.bottom : 12.0;
    final leftInset = viewPadding.left > 12 ? viewPadding.left : 16.0;
    final rightInset = viewPadding.right > 12 ? viewPadding.right : 16.0;

    final realAudio = _player.state.tracks.audio
        .where((t) => t.id != 'auto' && t.id != 'no')
        .toList();
    final tracks = realAudio.isNotEmpty ? realAudio : _audioTracks;
    final activeAudio = _activeAudioTrack ?? _player.state.track.audio;
    final activeAudioIdx = tracks.indexWhere((t) => t.id == activeAudio.id);
    final audioChipLabel = activeAudioIdx >= 0
        ? '音轨 ${activeAudioIdx + 1}/${tracks.length}'
        : (tracks.isNotEmpty ? '音轨 (${tracks.length})' : '音轨');

    final realSubs = _player.state.tracks.subtitle
        .where((t) => t.id != 'auto' && t.id != 'no')
        .toList();
    final subs = realSubs.isNotEmpty ? realSubs : _subtitleTracks;
    final activeSub = _activeSubtitleTrack ?? _player.state.track.subtitle;
    final hasActiveSub = activeSub.id != 'no' &&
        activeSub.id != 'auto' &&
        subs.any((s) => s.id == activeSub.id);
    final subChipLabel = hasActiveSub
        ? '字幕 开启'
        : (subs.isNotEmpty ? '字幕 (${subs.length})' : '字幕');

    final resBadge = _resolutionBadgeText();

    // Unified VidHub / Infuse Fullscreen Cinema Player Architecture
    return MobileEdgeSwipeBack(
      onBack: () => Navigator.of(context).pop(),
      child: MouseRegion(
        onHover: (_) => _wakeControls(),
        child: Scaffold(
          backgroundColor: Colors.black,
          resizeToAvoidBottomInset: false,
          body: MediaQuery.removePadding(
          context: context,
          removeTop: true,
          removeBottom: true,
          removeLeft: true,
          removeRight: true,
          child: Stack(
            fit: StackFit.expand,
            children: [
              // Layer 1: 100% Edge-to-Edge Fullscreen Video Stage
              Positioned.fill(
                child: _buildInteractiveVideoStage(isMobileDialog: true),
              ),

              // Layer 2: VidHub Clean Single-Row Top Bar
              Positioned(
                top: 0,
                left: 0,
                right: 0,
                child: IgnorePointer(
                  ignoring: !showHud,
                  child: AnimatedOpacity(
                    opacity: showHud ? 1.0 : 0.0,
                    duration: const Duration(milliseconds: 180),
                    child: Container(
                      padding: EdgeInsets.fromLTRB(
                        leftInset,
                        topInset,
                        rightInset,
                        18,
                      ),
                      decoration: const BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          colors: [
                            Color(0xD904070D),
                            Color(0x8004070D),
                            Colors.transparent,
                          ],
                        ),
                      ),
                      child: Row(
                        children: [
                          // VidHub circular frosted back button
                          TvInkWell(
                            borderRadius: BorderRadius.circular(20),
                            onTap: () => Navigator.of(context).pop(),
                            child: Container(
                              width: 36,
                              height: 36,
                              decoration: BoxDecoration(
                                color: Colors.white.withValues(alpha: 0.12),
                                shape: BoxShape.circle,
                              ),
                              alignment: Alignment.center,
                              child: const Icon(
                                Icons.arrow_back_ios_new_rounded,
                                size: 17,
                                color: Colors.white,
                              ),
                            ),
                          ),
                          const SizedBox(width: 12),
                          // Video Title
                          Expanded(
                            child: Row(
                              children: [
                                Flexible(
                                  child: Text(
                                    widget.title,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      fontSize: 15,
                                      fontWeight: FontWeight.w700,
                                      color: Colors.white,
                                      letterSpacing: 0.2,
                                    ),
                                  ),
                                ),
                                if (resBadge.isNotEmpty) ...[
                                  const SizedBox(width: 8),
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 6,
                                      vertical: 2,
                                    ),
                                    decoration: BoxDecoration(
                                      color: const Color(0xFF38BDF8)
                                          .withValues(alpha: 0.22),
                                      borderRadius: BorderRadius.circular(5),
                                      border: Border.all(
                                        color: const Color(0xFF38BDF8)
                                            .withValues(alpha: 0.6),
                                      ),
                                    ),
                                    child: Text(
                                      resBadge,
                                      style: const TextStyle(
                                        fontSize: 10,
                                        fontWeight: FontWeight.w800,
                                        color: Color(0xFF7DD3FC),
                                      ),
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ),
                          const SizedBox(width: 8),
                          VideoDownloadSpeedBadge(
                            player: _player,
                            compact: true,
                          ),
                          if (widget.onEnterMiniPlayer != null) ...[
                            const SizedBox(width: 8),
                            TvInkWell(
                              borderRadius: BorderRadius.circular(20),
                              onTap: () {
                                final posSec =
                                    _player.state.position.inSeconds;
                                Navigator.of(context).pop();
                                widget.onEnterMiniPlayer!(
                                  posSec,
                                  _activeUrl,
                                  _activeHeaders,
                                  _using115Direct,
                                );
                              },
                              child: Container(
                                width: 34,
                                height: 34,
                                decoration: BoxDecoration(
                                  color: Colors.white.withValues(alpha: 0.12),
                                  shape: BoxShape.circle,
                                ),
                                alignment: Alignment.center,
                                child: const Icon(
                                  Icons.picture_in_picture_alt_rounded,
                                  size: 17,
                                  color: Colors.white,
                                ),
                              ),
                            ),
                          ],
                          if (Platform.isAndroid || Platform.isIOS) ...[
                            const SizedBox(width: 8),
                            TvInkWell(
                              borderRadius: BorderRadius.circular(20),
                              onTap: _toggleOrientation,
                              child: Container(
                                width: 34,
                                height: 34,
                                decoration: BoxDecoration(
                                  color: Colors.white.withValues(alpha: 0.12),
                                  shape: BoxShape.circle,
                                ),
                                alignment: Alignment.center,
                                child: const Icon(
                                  Icons.screen_rotation_rounded,
                                  size: 17,
                                  color: Colors.white,
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                ),
              ),

              // Layer 3: Mid-Left Floating Screen Lock Button
              Positioned(
                left: leftInset,
                top: 0,
                bottom: 0,
                child: Center(
                  child: IgnorePointer(
                    ignoring: !_controlsVisible,
                    child: AnimatedOpacity(
                      opacity: _controlsVisible ? 1.0 : 0.0,
                      duration: const Duration(milliseconds: 180),
                      child: TvInkWell(
                        borderRadius: BorderRadius.circular(22),
                        onTap: () {
                          setState(() {
                            _isScreenLocked = !_isScreenLocked;
                            _controlsVisible = true;
                          });
                          _scheduleOsdAutoHide();
                        },
                        child: Container(
                          width: 42,
                          height: 42,
                          decoration: BoxDecoration(
                            color: _isScreenLocked
                                ? const Color(0xFF0284C7)
                                : const Color(0xA60B111E),
                            shape: BoxShape.circle,
                            border: Border.all(
                              color: _isScreenLocked
                                  ? Colors.white
                                  : Colors.white24,
                            ),
                          ),
                          child: Icon(
                            _isScreenLocked
                                ? Icons.lock_rounded
                                : Icons.lock_open_rounded,
                            size: 19,
                            color: Colors.white,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),

              // Layer 4: VidHub Two-Tier Bottom Control Bar
              // Row 1: Full-width Progress Timeline Bar
              // Row 2: Clean VidHub Feature Action Strip (Play/Pause, Audio, Subtitles, Speed, Aspect Ratio, Orientation)
              Positioned(
                bottom: 0,
                left: 0,
                right: 0,
                child: IgnorePointer(
                  ignoring: !showHud,
                  child: AnimatedOpacity(
                    opacity: showHud ? 1.0 : 0.0,
                    duration: const Duration(milliseconds: 180),
                    child: Container(
                      padding: EdgeInsets.fromLTRB(
                        leftInset,
                        20,
                        rightInset,
                        bottomInset,
                      ),
                      decoration: const BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.bottomCenter,
                          end: Alignment.topCenter,
                          colors: [
                            Color(0xE604070D),
                            Color(0x9904070D),
                            Colors.transparent,
                          ],
                        ),
                      ),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          // Tier 1: Full-Width Timeline Scrubber Row
                          Row(
                            children: [
                              Text(
                                _formatClock(
                                  Duration(
                                    milliseconds: effectivePosMs.round(),
                                  ),
                                ),
                                style: const TextStyle(
                                  fontSize: 12.5,
                                  fontWeight: FontWeight.w700,
                                  color: Colors.white,
                                  fontFeatures: [FontFeature.tabularFigures()],
                                ),
                              ),
                              const SizedBox(width: 6),
                              Expanded(
                                child: SliderTheme(
                                  data: SliderTheme.of(context).copyWith(
                                    trackHeight: 4.0,
                                    thumbShape: const RoundSliderThumbShape(
                                      enabledThumbRadius: 7.5,
                                    ),
                                    overlayShape: const RoundSliderOverlayShape(
                                      overlayRadius: 14,
                                    ),
                                    activeTrackColor: const Color(0xFF38BDF8),
                                    inactiveTrackColor:
                                        Colors.white.withValues(alpha: 0.24),
                                    thumbColor: Colors.white,
                                  ),
                                  child: Slider(
                                    value: effectivePosMs,
                                    min: 0.0,
                                    max: effectiveDurMs,
                                    onChanged: (v) {
                                      setState(() => _scrubOverrideMs = v);
                                      _osdHideTimer?.cancel();
                                    },
                                    onChangeEnd: (v) {
                                      final target =
                                          Duration(milliseconds: v.round());
                                      setState(() {
                                        _scrubOverrideMs = null;
                                        _position = target;
                                      });
                                      _player.seek(target);
                                      _scheduleOsdAutoHide();
                                    },
                                  ),
                                ),
                              ),
                              const SizedBox(width: 6),
                              GestureDetector(
                                onTap: () {
                                  setState(
                                    () => _showRemainingTime =
                                        !_showRemainingTime,
                                  );
                                  _wakeControls();
                                },
                                child: Text(
                                  _showRemainingTime &&
                                          _duration.inSeconds > 0
                                      ? '-${_formatClock(remainingDur)}'
                                      : _formatClock(_duration),
                                  style: const TextStyle(
                                    fontSize: 12.5,
                                    fontWeight: FontWeight.w600,
                                    color: Colors.white70,
                                    fontFeatures: [
                                      FontFeature.tabularFigures(),
                                    ],
                                  ),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 4),
                          // Tier 2: VidHub Feature Controls Strip
                          Row(
                            children: [
                              // Left transport group
                              TvInkWell(
                                borderRadius: BorderRadius.circular(20),
                                onTap: () {
                                  _player.playOrPause();
                                  _wakeControls();
                                },
                                child: Padding(
                                  padding: const EdgeInsets.all(6),
                                  child: Icon(
                                    _isPlaying
                                        ? Icons.pause_rounded
                                        : Icons.play_arrow_rounded,
                                    size: 26,
                                    color: Colors.white,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 4),
                              TvInkWell(
                                borderRadius: BorderRadius.circular(20),
                                onTap: () => _seekRelativeSeconds(-10),
                                child: const Padding(
                                  padding: EdgeInsets.all(6),
                                  child: Icon(
                                    Icons.replay_10_rounded,
                                    size: 22,
                                    color: Colors.white70,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 2),
                              TvInkWell(
                                borderRadius: BorderRadius.circular(20),
                                onTap: () => _seekRelativeSeconds(10),
                                child: const Padding(
                                  padding: EdgeInsets.all(6),
                                  child: Icon(
                                    Icons.forward_10_rounded,
                                    size: 22,
                                    color: Colors.white70,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 6),
                              PlayerVolumeControl(
                                player: _player,
                                compact: true,
                                overlayStyle: true,
                                sliderWidth: 68,
                                onVolumeChanged: (val) {
                                  if (mounted) {
                                    setState(() => _volumePercent = val);
                                  }
                                  _wakeControls();
                                },
                              ),
                              const SizedBox(width: 8),
                              // Right VidHub feature pills (scrollable if narrow portrait)
                              Expanded(
                                child: Align(
                                  alignment: Alignment.centerRight,
                                  child: SingleChildScrollView(
                                    scrollDirection: Axis.horizontal,
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        if (widget.fallback115 != null) ...[
                                          _build115Button(),
                                          const SizedBox(width: 8),
                                        ],
                                        _buildVidHubActionChip(
                                          icon: Icons.surround_sound_rounded,
                                          label: audioChipLabel,
                                          highlighted: tracks.length > 1,
                                          onTap: _showAudioTrackSelectorDialog,
                                        ),
                                        const SizedBox(width: 8),
                                        _buildVidHubActionChip(
                                          icon: Icons.subtitles_outlined,
                                          label: subChipLabel,
                                          highlighted: hasActiveSub,
                                          onTap: _showSubtitleSelectorSheet,
                                        ),
                                        const SizedBox(width: 8),
                                        _buildVidHubActionChip(
                                          icon: Icons.speed_rounded,
                                          label: _rate == 1.0
                                              ? '倍速'
                                              : '${_rate}x',
                                          highlighted: _rate != 1.0,
                                          onTap: _showSpeedSelectorSheet,
                                        ),
                                        const SizedBox(width: 8),
                                        _buildVidHubActionChip(
                                          icon: Icons.aspect_ratio_rounded,
                                          label: _fitModeLabel(),
                                          highlighted: _fitMode != 'fit',
                                          onTap: _cycleFitMode,
                                        ),
                                        if (Platform.isAndroid) ...[
                                          const SizedBox(width: 8),
                                          _buildVidHubActionChip(
                                            icon: Icons.bolt_rounded,
                                            label: 'Exo硬解',
                                            highlighted: true,
                                            onTap: _openInEmbeddedExoPlayer,
                                          ),
                                        ],
                                        if (Platform.isAndroid ||
                                            Platform.isIOS) ...[
                                          const SizedBox(width: 8),
                                          _buildVidHubActionChip(
                                            icon: isLandscape
                                                ? Icons.stay_current_portrait_rounded
                                                : Icons.stay_current_landscape_rounded,
                                            label: isLandscape ? '竖屏' : '横屏',
                                            onTap: _toggleOrientation,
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
}

class _MediaImagePreviewDialog extends StatelessWidget {
  final String title;
  final String imageUrl;
  final Map<String, String> headers;
  final bool isLocalFile;

  const _MediaImagePreviewDialog({
    required this.title,
    required this.imageUrl,
    required this.headers,
    this.isLocalFile = false,
  });

  @override
  Widget build(BuildContext context) {
    final mqSize = MediaQuery.sizeOf(context);
    final isMobileDialog = mqSize.shortestSide < 600 || mqSize.width < 760;
    return MobileEdgeSwipeBack(
      onBack: () => Navigator.of(context).pop(),
      child: Dialog(
        insetPadding:
            isMobileDialog ? EdgeInsets.zero : const EdgeInsets.all(20),
        backgroundColor: VideoPlatformTheme.bgElevated,
        child: SafeArea(
          top: isMobileDialog,
          bottom: isMobileDialog,
          left: isMobileDialog,
          right: isMobileDialog,
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxWidth: isMobileDialog ? double.infinity : 1080,
              maxHeight: isMobileDialog ? double.infinity : 780,
            ),
            child: Column(
              children: [
                Container(
                  height: 44,
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  child: Row(
                    children: [
                      if (isMobileDialog)
                        IconButton(
                          visualDensity: VisualDensity.compact,
                          icon: const Icon(
                            Icons.arrow_back_ios_new_rounded,
                            size: 17,
                          ),
                          onPressed: () => Navigator.of(context).pop(),
                        ),
                      Expanded(
                        child: Text(
                          title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      if (isLocalFile)
                        TextButton.icon(
                          onPressed: () {
                            NativeUtilsChannelHub.openLocalFile(
                              imageUrl,
                              showAppChooser: true,
                            );
                          },
                          icon: const Icon(Icons.apps_rounded, size: 15),
                          label: const Text(
                            '关联软件打开',
                            style: TextStyle(fontSize: 12),
                          ),
                        ),
                      IconButton(
                        icon: const Icon(Icons.close, size: 18),
                        onPressed: () => Navigator.of(context).pop(),
                      ),
                    ],
                  ),
                ),
                Expanded(
                  child: Container(
                    color: Colors.black,
                    width: double.infinity,
                    child: InteractiveViewer(
                      minScale: 0.5,
                      maxScale: 5.0,
                      child: isLocalFile
                          ? Image.file(
                              File(imageUrl),
                              fit: BoxFit.contain,
                            )
                          : Image.network(
                              imageUrl,
                              headers: headers,
                              fit: BoxFit.contain,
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
}
