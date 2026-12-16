import 'package:flutter/material.dart';

import '../../services/app_update_service.dart';
import '../theme.dart';

Future<void> showAppUpdateDialog(
  BuildContext context, {
  AppUpdateService? service,
}) {
  final updater = service ?? AppUpdateService.instance;
  return showDialog<void>(
    context: context,
    barrierDismissible: updater.status != AppUpdateStatus.installing,
    builder: (ctx) => AppUpdateDialog(service: updater),
  );
}

class AppUpdateDialog extends StatelessWidget {
  final AppUpdateService service;

  const AppUpdateDialog({
    super.key,
    required this.service,
  });

  static String _formatBytes(int bytes) {
    if (bytes <= 0) return '0 B';
    if (bytes >= 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    if (bytes >= 1024) {
      return '${(bytes / 1024).toStringAsFixed(0)} KB';
    }
    return '$bytes B';
  }

  static String _formatSpeed(int bytesPerSec) {
    if (bytesPerSec <= 0) return '';
    if (bytesPerSec >= 1024 * 1024) {
      return '${(bytesPerSec / (1024 * 1024)).toStringAsFixed(1)} MB/s';
    }
    return '${(bytesPerSec / 1024).toStringAsFixed(0)} KB/s';
  }

  static String _formatEta(int? seconds) {
    if (seconds == null || seconds <= 0) return '';
    if (seconds < 60) return '剩余 ${seconds}s';
    final mins = seconds ~/ 60;
    final secs = seconds % 60;
    return '剩余 ${mins}m ${secs.toString().padLeft(2, '0')}s';
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: service,
      builder: (context, _) {
        final release = service.latestRelease;
        final platform = service.resolveTargetPlatform();
        final screenSize = MediaQuery.sizeOf(context);
        final isCompactLandscape = screenSize.height < 480;
        final status = service.status;
        final isDownloading = status == AppUpdateStatus.downloading ||
            status == AppUpdateStatus.verifying;
        final isReady = status == AppUpdateStatus.readyToInstall;
        final isInstalling = status == AppUpdateStatus.installing;

        if (release == null) {
          return AlertDialog(
            backgroundColor: VideoPlatformTheme.bgCard,
            title: Text(
              '软件更新',
              style: TextStyle(color: VideoPlatformTheme.textPrimary),
            ),
            content: Text(
              service.statusMessage.isNotEmpty
                  ? service.statusMessage
                  : '当前暂无可用更新信息。',
              style: TextStyle(color: VideoPlatformTheme.textSecondary),
            ),
            actions: [
              TextButton(
                autofocus: true,
                onPressed: () => Navigator.of(context).pop(),
                child: const Text('关闭'),
              ),
            ],
          );
        }

        final asset = release.matchedAsset;
        final notes = release.releaseNotes.isNotEmpty
            ? release.releaseNotes
            : '包含性能优化、多平台兼容性增强与问题修复。';
        final speedStr = _formatSpeed(service.downloadSpeedBytesPerSec);
        final etaStr = _formatEta(service.estimatedRemainingSeconds);

        return Dialog(
          backgroundColor: VideoPlatformTheme.bgCard,
          insetPadding: EdgeInsets.symmetric(
            horizontal: isCompactLandscape ? 24 : 20,
            vertical: isCompactLandscape ? 12 : 24,
          ),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
            side: BorderSide(
              color: VideoPlatformTheme.accent.withValues(alpha: 0.45),
              width: 1.2,
            ),
          ),
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxWidth: 560,
              maxHeight: screenSize.height * (isCompactLandscape ? 0.92 : 0.84),
            ),
            child: Padding(
              padding: EdgeInsets.all(isCompactLandscape ? 14 : 20),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // Header
                  Row(
                    children: [
                      Container(
                        padding: const EdgeInsets.all(9),
                        decoration: BoxDecoration(
                          color:
                              VideoPlatformTheme.accent.withValues(alpha: 0.16),
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Icon(
                          Icons.system_update_alt_rounded,
                          color: VideoPlatformTheme.accent,
                          size: 22,
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Wrap(
                              spacing: 8,
                              runSpacing: 4,
                              crossAxisAlignment: WrapCrossAlignment.center,
                              children: [
                                Text(
                                  '发现新版本 ${release.displayVersion}',
                                  style: TextStyle(
                                    fontSize: isCompactLandscape ? 15.5 : 17,
                                    fontWeight: FontWeight.w800,
                                    color: VideoPlatformTheme.textPrimary,
                                  ),
                                ),
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 8,
                                    vertical: 2,
                                  ),
                                  decoration: BoxDecoration(
                                    color: VideoPlatformTheme.accent
                                        .withValues(alpha: 0.18),
                                    borderRadius: BorderRadius.circular(10),
                                    border: Border.all(
                                      color: VideoPlatformTheme.accent,
                                      width: 0.8,
                                    ),
                                  ),
                                  child: Text(
                                    platform.displayName,
                                    style: TextStyle(
                                      fontSize: 11,
                                      fontWeight: FontWeight.w700,
                                      color: VideoPlatformTheme.accent,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 3),
                            Text(
                              [
                                if (service.currentVersion.isNotEmpty)
                                  '当前 v${service.currentVersion} → ${release.displayVersion}',
                                if (asset != null && asset.sizeBytes > 0)
                                  asset.formattedSize,
                                if (release.formattedPublishedDate.isNotEmpty)
                                  release.formattedPublishedDate,
                              ].join(' · '),
                              style: TextStyle(
                                fontSize: 12,
                                color: VideoPlatformTheme.textSecondary,
                              ),
                            ),
                          ],
                        ),
                      ),
                      if (!isInstalling)
                        IconButton(
                          tooltip: '关闭',
                          onPressed: () => Navigator.of(context).pop(),
                          icon: Icon(
                            Icons.close_rounded,
                            size: 20,
                            color: VideoPlatformTheme.textSecondary,
                          ),
                        ),
                    ],
                  ),
                  SizedBox(height: isCompactLandscape ? 8 : 14),

                  // Scrollable Release Notes
                  Flexible(
                    child: Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: VideoPlatformTheme.bgElevated
                            .withValues(alpha: 0.68),
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(
                          color: VideoPlatformTheme.borderSubtle,
                        ),
                      ),
                      child: SingleChildScrollView(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              release.title.isNotEmpty
                                  ? release.title
                                  : '更新说明 (${release.displayVersion})',
                              style: TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.w700,
                                color: VideoPlatformTheme.textPrimary,
                              ),
                            ),
                            const SizedBox(height: 6),
                            Text(
                              notes,
                              style: TextStyle(
                                fontSize: 12.5,
                                height: 1.48,
                                color: VideoPlatformTheme.textSecondary,
                              ),
                            ),
                            if (asset != null) ...[
                              const SizedBox(height: 10),
                              Text(
                                '匹配安装包：${asset.name}',
                                style: TextStyle(
                                  fontSize: 11.5,
                                  color: VideoPlatformTheme.textMuted,
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),
                  ),
                  SizedBox(height: isCompactLandscape ? 8 : 12),

                  // Progress / Status Banner
                  if (isDownloading ||
                      isReady ||
                      isInstalling ||
                      status == AppUpdateStatus.permissionRequired ||
                      status == AppUpdateStatus.error) ...[
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 10,
                      ),
                      decoration: BoxDecoration(
                        color: status == AppUpdateStatus.error
                            ? Colors.redAccent.withValues(alpha: 0.12)
                            : VideoPlatformTheme.accent.withValues(alpha: 0.10),
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(
                          color: status == AppUpdateStatus.error
                              ? Colors.redAccent.withValues(alpha: 0.45)
                              : VideoPlatformTheme.accent
                                  .withValues(alpha: 0.35),
                        ),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Expanded(
                                child: Text(
                                  service.statusMessage,
                                  style: TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w600,
                                    color: status == AppUpdateStatus.error
                                        ? Colors.redAccent
                                        : VideoPlatformTheme.textPrimary,
                                  ),
                                ),
                              ),
                              if (isDownloading && speedStr.isNotEmpty)
                                Text(
                                  etaStr.isNotEmpty
                                      ? '$speedStr · $etaStr'
                                      : speedStr,
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    fontWeight: FontWeight.w700,
                                    color: VideoPlatformTheme.accent,
                                    fontFeatures: const [
                                      FontFeature.tabularFigures(),
                                    ],
                                  ),
                                ),
                              if (isReady && service.sha256Verified)
                                Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: const [
                                    Icon(
                                      Icons.verified_user_rounded,
                                      size: 14,
                                      color: Colors.greenAccent,
                                    ),
                                    SizedBox(width: 4),
                                    Text(
                                      'SHA-256 已校验',
                                      style: TextStyle(
                                        fontSize: 11,
                                        fontWeight: FontWeight.w700,
                                        color: Colors.greenAccent,
                                      ),
                                    ),
                                  ],
                                ),
                            ],
                          ),
                          if (isDownloading) ...[
                            const SizedBox(height: 8),
                            ClipRRect(
                              borderRadius: BorderRadius.circular(4),
                              child: LinearProgressIndicator(
                                value: service.totalBytes > 0
                                    ? service.downloadProgress
                                    : null,
                                minHeight: 6,
                                backgroundColor:
                                    Colors.white.withValues(alpha: 0.12),
                                valueColor: AlwaysStoppedAnimation<Color>(
                                  VideoPlatformTheme.accent,
                                ),
                              ),
                            ),
                            const SizedBox(height: 4),
                            Row(
                              children: [
                                Expanded(
                                  child: Text(
                                    service.totalBytes > 0
                                        ? '${_formatBytes(service.downloadedBytes)} / ${_formatBytes(service.totalBytes)} (${(service.downloadProgress * 100).toStringAsFixed(0)}%)'
                                        : '已下载 ${_formatBytes(service.downloadedBytes)}',
                                    style: TextStyle(
                                      fontSize: 11,
                                      color: VideoPlatformTheme.textMuted,
                                      fontFeatures: const [
                                        FontFeature.tabularFigures(),
                                      ],
                                    ),
                                  ),
                                ),
                                if (service.activeDownloadThreads > 1)
                                  Text(
                                    '${service.activeDownloadThreads} 线程并发加速',
                                    style: TextStyle(
                                      fontSize: 11,
                                      fontWeight: FontWeight.w600,
                                      color: VideoPlatformTheme.textSecondary,
                                    ),
                                  ),
                              ],
                            ),
                          ],
                        ],
                      ),
                    ),
                    SizedBox(height: isCompactLandscape ? 8 : 12),
                  ],

                  // Action Buttons (TV D-Pad focusable + touch/desktop friendly)
                  _buildActionButtons(
                    context,
                    platform: platform,
                    release: release,
                    isDownloading: isDownloading,
                    isReady: isReady,
                    isInstalling: isInstalling,
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildActionButtons(
    BuildContext context, {
    required AppUpdateTargetPlatform platform,
    required AppReleaseInfo release,
    required bool isDownloading,
    required bool isReady,
    required bool isInstalling,
  }) {
    if (platform == AppUpdateTargetPlatform.ios) {
      return Wrap(
        spacing: 8,
        runSpacing: 8,
        alignment: WrapAlignment.end,
        children: [
          ElevatedButton.icon(
            autofocus: true,
            onPressed: () => service.launchIosSideloaderScheme('trollstore'),
            icon: const Icon(Icons.bolt_rounded, size: 16),
            label: const Text('TrollStore 一键安装'),
          ),
          OutlinedButton.icon(
            onPressed: () => service.launchIosSideloaderScheme('sidestore'),
            icon: const Icon(Icons.install_mobile_rounded, size: 16),
            label: const Text('SideStore'),
          ),
          OutlinedButton.icon(
            onPressed: () => service.launchIosSideloaderScheme('altstore'),
            icon: const Icon(Icons.apps_rounded, size: 16),
            label: const Text('AltStore'),
          ),
          OutlinedButton.icon(
            onPressed: () => service.openReleaseInBrowser(directAsset: true),
            icon: const Icon(Icons.open_in_browser_rounded, size: 16),
            label: const Text('Safari 下载 IPA'),
          ),
          TextButton(
            onPressed: () async {
              await service.skipVersion(release.version);
              if (context.mounted) Navigator.of(context).pop();
            },
            child: const Text('跳过此版本'),
          ),
        ],
      );
    }

    final primaryLabel = switch (service.status) {
      AppUpdateStatus.permissionRequired => '开启安装权限',
      AppUpdateStatus.readyToInstall => platform.supportsSilentInPlaceRestart
          ? '立即替换并自动重启'
          : '立即调起安装',
      AppUpdateStatus.installing => '正在安装升级...',
      _ => platform.supportsSilentInPlaceRestart
          ? '立即下载并自动升级'
          : '立即下载并安装',
    };

    return Wrap(
      spacing: 8,
      runSpacing: 8,
      alignment: WrapAlignment.end,
      children: [
        if (!isDownloading && !isInstalling)
          TextButton(
            onPressed: () async {
              await service.skipVersion(release.version);
              if (context.mounted) Navigator.of(context).pop();
            },
            child: Text(
              '跳过此版本',
              style: TextStyle(color: VideoPlatformTheme.textMuted),
            ),
          ),
        if (!isDownloading && !isInstalling)
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('稍后提醒'),
          ),
        if (!isDownloading && !isReady && !isInstalling)
          OutlinedButton.icon(
            onPressed: () {
              service.downloadLatestUpdate();
              Navigator.of(context).pop();
            },
            icon: const Icon(Icons.downloading_rounded, size: 16),
            label: const Text('后台下载'),
          ),
        if (isDownloading) ...[
          OutlinedButton.icon(
            onPressed: () => Navigator.of(context).pop(),
            icon: const Icon(Icons.visibility_off_outlined, size: 16),
            label: const Text('转入后台'),
          ),
          TextButton.icon(
            onPressed: service.cancelDownload,
            icon: const Icon(Icons.cancel_outlined, size: 16),
            label: const Text('取消下载'),
          ),
        ],
        if (service.status == AppUpdateStatus.error)
          OutlinedButton.icon(
            onPressed: () => service.openReleaseInBrowser(),
            icon: const Icon(Icons.open_in_new_rounded, size: 16),
            label: const Text('浏览器手动下载'),
          ),
        if (!isDownloading)
          ElevatedButton.icon(
            autofocus: true,
            onPressed: isInstalling
                ? null
                : () async {
                    if (service.status ==
                        AppUpdateStatus.permissionRequired) {
                      await service.openAndroidUnknownSourcesSettings();
                    } else if (isReady) {
                      await service.installDownloadedUpdate();
                    } else {
                      await service.downloadAndInstall();
                    }
                  },
            style: ElevatedButton.styleFrom(
              backgroundColor: VideoPlatformTheme.accent,
              foregroundColor: Colors.white,
              padding: const EdgeInsets.symmetric(
                horizontal: 16,
                vertical: 10,
              ),
            ),
            icon: Icon(
              isReady
                  ? Icons.rocket_launch_rounded
                  : Icons.system_update_alt_rounded,
              size: 17,
            ),
            label: Text(
              primaryLabel,
              style: const TextStyle(fontWeight: FontWeight.w700),
            ),
          ),
      ],
    );
  }
}
