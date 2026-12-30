import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../data/prefs/settings_store.dart';
import '../../../data/update/app_update_controller.dart';
import '../../../domain/changelog_parser.dart';
import '../../../theme/qingya_theme.dart';

/// 全局后台更新悬浮条：发现新版本、下载进度、实时速率或就绪一键安装入口。
class AppUpdateFloatingBanner extends ConsumerWidget {
  const AppUpdateFloatingBanner({
    super.key,
    required this.onOpenSettings,
    this.onOpenChangelog,
  });

  final VoidCallback onOpenSettings;
  final void Function(String? highlightVersion)? onOpenChangelog;

  Future<void> _handleInstall(BuildContext context, WidgetRef ref) async {
    final err = await ref.read(appUpdateControllerProvider.notifier).installReady();
    if (err != null && context.mounted) {
      ScaffoldMessenger.maybeOf(context)
        ?..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(err)));
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final update = ref.watch(appUpdateControllerProvider);
    if (!update.shouldShowFloatingBanner) {
      return const SizedBox.shrink();
    }

    final c = context.qingya;
    final ctrl = ref.read(appUpdateControllerProvider.notifier);

    final isDownloading = update.isDownloading;
    final isReady = update.isReady;
    final isAvailable = update.phase == AppUpdatePhase.available && !isReady;
    final accent = isDownloading || isAvailable
        ? c.primary
        : (isReady ? c.done : c.confirm);
    final accentSoft = isDownloading || isAvailable
        ? c.primarySoft
        : (isReady ? c.doneSoft : c.confirmSoft);
    final icon = isDownloading
        ? Icons.downloading_rounded
        : (isReady
            ? Icons.system_update_alt_rounded
            : (isAvailable
                ? Icons.new_releases_rounded
                : Icons.error_outline_rounded));

    final summary = changelogFirstSummary(update.checkResult?.releaseNotes ?? '');
    final title = isDownloading
        ? (update.isProbing
            ? '正在优选下载源'
            : '后台下载 ${update.tag}')
        : (isReady
            ? '${update.tag} 已下载就绪'
            : (isAvailable
                ? '发现新版本 ${update.tag}'
                : '更新下载失败'));

    final subtitle = isDownloading
        ? update.downloadDetailLabel
        : (isReady
            ? (update.isInstalling ? (update.hint ?? '正在打开安装…') : '安装包已缓存，随时可安装')
            : (isAvailable
                ? (summary.isNotEmpty ? summary : '有新的可用版本，可随时查看日志并更新')
                : (update.errorMessage ?? '网络异常，请重试')));

    return Material(
      color: c.cardElevated.withValues(alpha: c.isDark ? 0.96 : 0.98),
      elevation: 0,
      borderRadius: BorderRadius.circular(QingyaRadius.md),
      child: InkWell(
        onTap: onOpenSettings,
        borderRadius: BorderRadius.circular(QingyaRadius.md),
        child: Container(
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(QingyaRadius.md),
            border: Border.all(color: c.hairline),
            boxShadow: [
              BoxShadow(
                color: c.shadowStrong.withValues(alpha: c.isDark ? 0.34 : 0.14),
                blurRadius: 18,
                offset: const Offset(0, 6),
              ),
            ],
          ),
          clipBehavior: Clip.antiAlias,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 10, 8, 10),
                child: Row(
                  children: [
                    Container(
                      width: 32,
                      height: 32,
                      decoration: BoxDecoration(
                        color: accentSoft,
                        borderRadius: BorderRadius.circular(QingyaRadius.sm),
                      ),
                      child: Icon(icon, size: 17, color: accent),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Row(
                            children: [
                              Expanded(
                                child: Text(
                                  title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 13,
                                    fontWeight: FontWeight.w600,
                                    color: c.textPrimary,
                                  ),
                                ),
                              ),
                              if (isDownloading && update.progressPercent != null)
                                Text(
                                  '${update.progressPercent}%',
                                  style: TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w600,
                                    color: c.primary,
                                    fontFeatures: kTabularFigures,
                                  ),
                                ),
                            ],
                          ),
                          const SizedBox(height: 2),
                          Text(
                            subtitle,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11.5,
                              color: c.textSecondary,
                              fontFeatures: kTabularFigures,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    if (isReady)
                      FilledButton(
                        onPressed: update.isInstalling
                            ? null
                            : () => unawaited(_handleInstall(context, ref)),
                        style: FilledButton.styleFrom(
                          padding: const EdgeInsets.symmetric(horizontal: 11),
                          minimumSize: const Size(0, 30),
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                        child: Text(
                          update.isInstalling ? '启动中…' : '安装',
                          style: const TextStyle(fontSize: 12),
                        ),
                      )
                    else if (isAvailable && update.checkResult != null) ...[
                      if (onOpenChangelog != null)
                        TextButton(
                          onPressed: () => onOpenChangelog!(update.tag),
                          style: TextButton.styleFrom(
                            padding: const EdgeInsets.symmetric(horizontal: 7),
                            minimumSize: const Size(0, 30),
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          ),
                          child: const Text('日志', style: TextStyle(fontSize: 12)),
                        ),
                      const SizedBox(width: 2),
                      if (update.checkResult!.hasDownloadSource)
                        FilledButton(
                          onPressed: () => unawaited(
                            ctrl.startDownload(
                              update.checkResult!,
                              backgroundOnly: true,
                            ),
                          ),
                          style: FilledButton.styleFrom(
                            padding: const EdgeInsets.symmetric(horizontal: 10),
                            minimumSize: const Size(0, 30),
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          ),
                          child: const Text('更新', style: TextStyle(fontSize: 12)),
                        ),
                    ] else if (!isDownloading && update.checkResult != null)
                      TextButton(
                        onPressed: () => unawaited(
                          ctrl.startDownload(
                            update.checkResult!,
                            backgroundOnly: true,
                          ),
                        ),
                        style: TextButton.styleFrom(
                          padding: const EdgeInsets.symmetric(horizontal: 8),
                          minimumSize: const Size(0, 30),
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                        child: const Text('重试', style: TextStyle(fontSize: 12)),
                      ),
                    IconButton(
                      onPressed: isAvailable
                          ? () => unawaited(
                                ctrl.ignoreCurrentVersion((tag) {
                                  final store =
                                      ref.read(settingsProvider.notifier);
                                  final cur = ref.read(settingsProvider);
                                  return store.save(
                                    cur.copyWith(ignoredUpdateTag: tag),
                                  );
                                }),
                              )
                          : ctrl.dismissBanner,
                      tooltip: isDownloading
                          ? '收起提示，继续后台下载'
                          : (isAvailable ? '忽略此版本提醒' : '关闭提示'),
                      icon: Icon(
                        Icons.close_rounded,
                        size: 16,
                        color: c.textTertiary,
                      ),
                      constraints: const BoxConstraints.tightFor(
                        width: 28,
                        height: 28,
                      ),
                      padding: EdgeInsets.zero,
                      visualDensity: VisualDensity.compact,
                    ),
                  ],
                ),
              ),
              if (isDownloading)
                LinearProgressIndicator(
                  value: update.progress,
                  minHeight: 2.5,
                  color: c.primary,
                  backgroundColor: c.surfaceSubtle,
                ),
            ],
          ),
        ),
      ),
    );
  }
}
