import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../data/repo/live_refresh_coordinator.dart';
import '../../../theme/qingya_theme.dart';
import 'glass_surface.dart';

/// 主流监控面板风格的「定时自动刷新 + 手动刷新」组合控件：
/// - 默认关闭定时自动刷新，点击菜单可开启 30 秒 / 1 分钟 / 5 分钟定时轮询
/// - 离开页面后由对应仓储自动重置为关闭，避免后台空转
/// - 期间收到服务端新数据时仅在刷新按钮上亮起轻微提示点，不打断当前阅读与滚动
class QingyaAutoRefreshControl extends ConsumerWidget {
  const QingyaAutoRefreshControl({
    super.key,
    required this.intervalProvider,
    required this.onSelectInterval,
    required this.onRefresh,
    this.pendingProvider,
    this.pendingCountProvider,
    this.loading = false,
    this.showRefreshButton = true,
    this.showAutoRefreshMenu = true,
  });

  final StateProvider<PageAutoRefreshInterval> intervalProvider;
  final ValueChanged<PageAutoRefreshInterval> onSelectInterval;
  final VoidCallback onRefresh;
  final StateProvider<bool>? pendingProvider;
  final StateProvider<int>? pendingCountProvider;
  final bool loading;
  final bool showRefreshButton;
  final bool showAutoRefreshMenu;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.qingya;
    final interval = ref.watch(intervalProvider);
    final hasPendingBool =
        pendingProvider != null && ref.watch(pendingProvider!);
    final pendingCount =
        pendingCountProvider != null ? ref.watch(pendingCountProvider!) : 0;
    final hasPending = hasPendingBool || pendingCount > 0;
    final refreshTooltip = hasPending
        ? (pendingCount > 0 ? '$pendingCount 条新数据，点击刷新' : '有新数据，点击刷新')
        : '刷新';

    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (showAutoRefreshMenu)
          PopupMenuButton<PageAutoRefreshInterval>(
            tooltip: interval.isEnabled
                ? '自动刷新：${interval.labelZh}（离开页面自动关闭）'
                : '定时自动刷新：已关闭（离开页面自动关闭）',
            initialValue: interval,
            onSelected: (next) {
              qingyaHapticSelection();
              onSelectInterval(next);
            },
            itemBuilder: (ctx) => [
              for (final opt in PageAutoRefreshInterval.values)
                PopupMenuItem<PageAutoRefreshInterval>(
                  value: opt,
                  height: 36,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      SizedBox(
                        width: 18,
                        child: interval == opt
                            ? Icon(
                                Icons.check_rounded,
                                size: 16,
                                color: c.primary,
                              )
                            : null,
                      ),
                      const SizedBox(width: 6),
                      Text(
                        opt.labelZh,
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: interval == opt
                              ? FontWeight.w600
                              : FontWeight.w400,
                          color:
                              interval == opt ? c.primary : c.textPrimary,
                        ),
                      ),
                    ],
                  ),
                ),
            ],
            child: interval.isEnabled
                ? Container(
                    height: 32,
                    padding: const EdgeInsets.symmetric(horizontal: 9),
                    decoration: BoxDecoration(
                      color: c.primarySoft,
                      borderRadius: BorderRadius.circular(QingyaRadius.pill),
                      border: Border.all(
                        color: c.primary.withValues(alpha: 0.28),
                      ),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Container(
                          width: 6,
                          height: 6,
                          decoration: BoxDecoration(
                            color: c.primary,
                            shape: BoxShape.circle,
                          ),
                        ),
                        const SizedBox(width: 5),
                        Text(
                          interval.shortLabel,
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w600,
                            color: c.primary,
                            fontFeatures: kTabularFigures,
                          ),
                        ),
                      ],
                    ),
                  )
                : SizedBox(
                    width: 32,
                    height: 32,
                    child: Center(
                      child: Icon(
                        Icons.timer_outlined,
                        size: 18,
                        color: c.textSecondary,
                      ),
                    ),
                  ),
          ),
        if (showAutoRefreshMenu && showRefreshButton) const SizedBox(width: 4),
        if (showRefreshButton)
          QingyaHeaderIconButton(
            icon: Icons.refresh_rounded,
            tooltip: refreshTooltip,
            loading: loading,
            badgeDot: hasPending && !loading,
            badgeColor: c.primary,
            onTap: onRefresh,
          ),
      ],
    );
  }
}
