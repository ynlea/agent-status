import 'package:flutter/material.dart';
import 'package:syncfusion_flutter_charts/sparkcharts.dart';

import '../../../domain/agent_meta.dart';
import '../../../domain/formatters.dart';
import '../../../domain/models.dart';
import '../../../theme/qingya_theme.dart';
import '../../shell/responsive_layout.dart';
import 'brand_mark.dart';

/// 极简观测台数据面板（Vercel 风格）：8px 利落圆角 + 1px 细描边 + 零投影。
class DashboardCard extends StatelessWidget {
  const DashboardCard({
    super.key,
    required this.child,
    this.title,
    this.subtitle,
    this.trailing,
    this.padding = const EdgeInsets.all(16),
    this.backgroundColor,
    this.borderColor,
    this.expandChild = false,
    this.headerDivider = false,
  });

  final Widget child;
  final String? title;
  final String? subtitle;
  final Widget? trailing;
  final EdgeInsetsGeometry padding;
  final Color? backgroundColor;
  final Color? borderColor;
  final bool expandChild;
  final bool headerDivider;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Container(
      padding: padding,
      decoration: BoxDecoration(
        color: backgroundColor ?? c.card,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: borderColor ?? c.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: expandChild ? MainAxisSize.max : MainAxisSize.min,
        children: [
          if (title != null || trailing != null) ...[
            Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                if (title != null)
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          title!,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w600,
                            color: c.textPrimary,
                            letterSpacing: -0.2,
                          ),
                        ),
                        if (subtitle != null && subtitle!.isNotEmpty) ...[
                          const SizedBox(height: 2),
                          Text(
                            subtitle!,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11.5,
                              color: c.textTertiary,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                if (trailing != null) ...[
                  const SizedBox(width: 10),
                  trailing!,
                ],
              ],
            ),
            if (headerDivider) ...[
              const SizedBox(height: 12),
              Divider(height: 1, color: c.divider),
              const SizedBox(height: 12),
            ] else
              const SizedBox(height: 12),
          ],
          if (expandChild) Expanded(child: child) else child,
        ],
      ),
    );
  }
}

/// 方案 A 核心组件：Vercel / Stripe 一体化细线大数字指标带（无冗余图标盒，用 1px 细线分隔）。
class MetricStripItem {
  const MetricStripItem({
    required this.label,
    required this.value,
    this.subtext,
    this.badge,
    this.badgeColor,
    this.badgeBg,
    this.accent,
    this.progress,
    this.onTap,
  });

  final String label;
  final String value;
  final String? subtext;
  final String? badge;
  final Color? badgeColor;
  final Color? badgeBg;
  final Color? accent;
  final double? progress;
  final VoidCallback? onTap;
}

class MetricStrip extends StatelessWidget {
  const MetricStrip({
    super.key,
    required this.items,
  });

  final List<MetricStripItem> items;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final wide = isWideLayout(context);

    Widget buildCell(MetricStripItem item) {
      final inner = Padding(
        padding: EdgeInsets.fromLTRB(
          wide ? 18 : 14,
          wide ? 15 : 12,
          wide ? 18 : 14,
          wide ? 14 : 11,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                if (item.accent != null) ...[
                  Container(
                    width: 6,
                    height: 6,
                    decoration: BoxDecoration(
                      color: item.accent,
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: 6),
                ],
                Expanded(
                  child: Text(
                    item.label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w500,
                      color: c.textSecondary,
                    ),
                  ),
                ),
                if (item.badge != null && item.badge!.isNotEmpty) ...[
                  const SizedBox(width: 6),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 1.5,
                    ),
                    decoration: BoxDecoration(
                      color: item.badgeBg ?? c.surfaceSubtle,
                      borderRadius: BorderRadius.circular(5),
                    ),
                    child: Text(
                      item.badge!,
                      style: TextStyle(
                        fontSize: 10.5,
                        fontWeight: FontWeight.w600,
                        fontFeatures: kTabularFigures,
                        color: item.badgeColor ?? c.textSecondary,
                      ),
                    ),
                  ),
                ],
              ],
            ),
            const SizedBox(height: 8),
            Text(
              item.value,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: wide ? 28 : 22,
                fontWeight: FontWeight.w700,
                color: c.textPrimary,
                height: 1.08,
                letterSpacing: -0.9,
                fontFeatures: kTabularFigures,
              ),
            ),
            const SizedBox(height: 7),
            if (item.progress != null) ...[
              ClipRRect(
                borderRadius: BorderRadius.circular(2),
                child: LinearProgressIndicator(
                  value: item.progress!.clamp(0.0, 1.0),
                  minHeight: 2.5,
                  backgroundColor: c.surfaceSubtle,
                  valueColor: AlwaysStoppedAnimation<Color>(
                    item.accent ?? c.textPrimary,
                  ),
                ),
              ),
              const SizedBox(height: 5),
            ],
            Text(
              (item.subtext != null && item.subtext!.isNotEmpty)
                  ? item.subtext!
                  : ' ',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11.5,
                color: c.textTertiary,
                fontFeatures: kTabularFigures,
              ),
            ),
          ],
        ),
      );

      if (item.onTap == null) return inner;
      return Material(
        color: Colors.transparent,
        child: InkWell(
          hoverColor: c.surfaceSubtle.withValues(alpha: 0.7),
          onTap: item.onTap,
          child: inner,
        ),
      );
    }

    if (wide || items.length <= 2) {
      return Container(
        decoration: BoxDecoration(
          color: c.card,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: c.border),
        ),
        clipBehavior: Clip.antiAlias,
        child: IntrinsicHeight(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (var i = 0; i < items.length; i++) ...[
                if (i > 0) Container(width: 1, color: c.divider),
                Expanded(child: buildCell(items[i])),
              ],
            ],
          ),
        ),
      );
    }

    // 移动端：干净的 2×2 细线拼格
    final rows = <Widget>[];
    for (var i = 0; i < items.length; i += 2) {
      if (i > 0) rows.add(Divider(height: 1, color: c.divider));
      final first = items[i];
      final second = i + 1 < items.length ? items[i + 1] : null;
      rows.add(
        IntrinsicHeight(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(child: buildCell(first)),
              if (second != null) ...[
                Container(width: 1, color: c.divider),
                Expanded(child: buildCell(second)),
              ],
            ],
          ),
        ),
      );
    }
    return Container(
      decoration: BoxDecoration(
        color: c.card,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: c.border),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(children: rows),
    );
  }
}

/// 核心指标卡片（用于总览与用量汇总）：统一等高节奏 + 内置 Syncfusion 迷你趋势线。
class KpiMetricCard extends StatelessWidget {
  const KpiMetricCard({
    super.key,
    required this.label,
    required this.value,
    required this.icon,
    this.accent,
    this.subtext,
    this.badge,
    this.badgeColor,
    this.badgeBg,
    this.progress,
    this.sparkline,
    this.sparklineAsBar = false,
    this.onTap,
  });

  final String label;
  final String value;
  final IconData icon;
  final Color? accent;
  final String? subtext;
  final String? badge;
  final Color? badgeColor;
  final Color? badgeBg;
  final double? progress;
  final List<double>? sparkline;
  final bool sparklineAsBar;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final wide = isWideLayout(context);
    final tint = accent ?? c.primary;
    final hasSpark = sparkline != null &&
        sparkline!.length >= 2 &&
        sparkline!.any((v) => v > 0);

    final content = Container(
      padding: EdgeInsets.fromLTRB(14, wide ? 12 : 10, 14, wide ? 11 : 9),
      decoration: BoxDecoration(
        color: c.card,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: c.border),
        boxShadow: c.isDark
            ? null
            : [
                BoxShadow(
                  color: c.shadow,
                  blurRadius: 8,
                  offset: const Offset(0, 2),
                ),
              ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Row(
            children: [
              Container(
                width: 26,
                height: 26,
                decoration: BoxDecoration(
                  color: tint.withValues(alpha: c.isDark ? 0.16 : 0.10),
                  borderRadius: BorderRadius.circular(7),
                ),
                alignment: Alignment.center,
                child: Icon(icon, size: 14, color: tint),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: c.textSecondary,
                  ),
                ),
              ),
              if (badge != null && badge!.isNotEmpty)
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                  decoration: BoxDecoration(
                    color: badgeBg ?? c.surfaceSubtle,
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Text(
                    badge!,
                    style: TextStyle(
                      fontSize: 10.5,
                      fontWeight: FontWeight.w700,
                      fontFeatures: kTabularFigures,
                      color: badgeColor ?? c.textSecondary,
                    ),
                  ),
                ),
            ],
          ),
          Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Expanded(
                child: Text(
                  value,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: wide ? 22 : 19,
                    fontWeight: FontWeight.w800,
                    color: c.textPrimary,
                    height: 1.08,
                    letterSpacing: -0.3,
                    fontFeatures: kTabularFigures,
                  ),
                ),
              ),
              if (hasSpark) ...[
                SizedBox(width: wide ? 8 : 6),
                SizedBox(
                  width: wide ? 68 : 46,
                  height: wide ? 26 : 22,
                  child: IgnorePointer(
                    child: sparklineAsBar
                        ? SfSparkBarChart(
                            data: sparkline!,
                            axisLineWidth: 0,
                            color: tint.withValues(alpha: c.isDark ? 0.58 : 0.45),
                            highPointColor: tint,
                          )
                        : SfSparkAreaChart(
                            data: sparkline!,
                            axisLineWidth: 0,
                            borderWidth: 1.8,
                            borderColor: tint,
                            color: tint.withValues(alpha: c.isDark ? 0.22 : 0.14),
                            marker: SparkChartMarker(
                              displayMode: SparkChartMarkerDisplayMode.last,
                              size: 4.5,
                              color: tint,
                              borderColor: c.card,
                              borderWidth: 1.2,
                            ),
                          ),
                  ),
                ),
              ],
            ],
          ),
          // 统一底部信息栏（无论是否带进度条都占一致视觉节奏）
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              if (progress != null) ...[
                ClipRRect(
                  borderRadius: BorderRadius.circular(999),
                  child: LinearProgressIndicator(
                    value: progress!.clamp(0.0, 1.0),
                    minHeight: 3.5,
                    backgroundColor: c.surfaceSubtle,
                    valueColor: AlwaysStoppedAnimation<Color>(tint),
                  ),
                ),
                const SizedBox(height: 5),
              ],
              Text(
                (subtext != null && subtext!.isNotEmpty) ? subtext! : ' ',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11.5,
                  color: c.textTertiary,
                  fontFeatures: kTabularFigures,
                ),
              ),
            ],
          ),
        ],
      ),
    );

    if (onTap == null) return content;
    return Material(
      color: Colors.transparent,
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        hoverColor: c.surfaceHover.withValues(alpha: 0.45),
        onTap: onTap,
        child: content,
      ),
    );
  }
}

/// 统一页面顶栏：桌面端不再重复大品牌头，手机端紧凑展示连接与操作。
class PageTopBar extends StatelessWidget {
  const PageTopBar({
    super.key,
    required this.title,
    this.subtitle,
    this.connected,
    this.loading = false,
    this.onRefresh,
    this.trailing,
  });

  final String title;
  final String? subtitle;
  final bool? connected;
  final bool loading;
  final VoidCallback? onRefresh;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final compact = !isWideLayout(context);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        if (compact) ...[
          const QingyaBrandMark(size: 24),
          const SizedBox(width: 8),
        ],
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: compact ? 18 : 20,
                  fontWeight: FontWeight.w800,
                  color: c.textPrimary,
                  height: 1.15,
                ),
              ),
              if (subtitle != null && subtitle!.isNotEmpty) ...[
                const SizedBox(height: 2),
                Text(
                  subtitle!,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    color: c.textTertiary,
                  ),
                ),
              ],
            ],
          ),
        ),
        if (trailing != null) ...[
          trailing!,
          const SizedBox(width: 8),
        ],
        if (connected != null)
          _StatusConnectionBadge(connected: connected!),
        if (onRefresh != null) ...[
          const SizedBox(width: 6),
          SizedBox(
            width: 32,
            height: 32,
            child: Material(
              color: c.card,
              borderRadius: BorderRadius.circular(8),
              child: InkWell(
                borderRadius: BorderRadius.circular(8),
                onTap: loading ? null : onRefresh,
                child: Container(
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: c.border),
                  ),
                  alignment: Alignment.center,
                  child: loading
                      ? SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: c.primary,
                          ),
                        )
                      : Icon(
                          Icons.refresh_rounded,
                          size: 16,
                          color: c.textSecondary,
                        ),
                ),
              ),
            ),
          ),
        ],
      ],
    );
  }
}

class _StatusConnectionBadge extends StatelessWidget {
  const _StatusConnectionBadge({required this.connected});

  final bool connected;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final dot = connected ? c.online : c.offline;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: c.card,
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: c.border),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 7,
            height: 7,
            decoration: BoxDecoration(color: dot, shape: BoxShape.circle),
          ),
          const SizedBox(width: 6),
          Text(
            connected ? '已连接' : '未连接',
            style: TextStyle(
              fontSize: 11.5,
              fontWeight: FontWeight.w600,
              color: c.textSecondary,
            ),
          ),
        ],
      ),
    );
  }
}

/// 状态语义徽章（需确认/工作中/已完成/空闲）。
class StateBadge extends StatelessWidget {
  const StateBadge({
    super.key,
    required this.state,
    this.compact = false,
  });

  final SessionState state;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final fg = c.stateColor(state);
    final bg = c.stateSoft(state);
    return Container(
      padding: EdgeInsets.symmetric(
        horizontal: compact ? 6 : 8,
        vertical: compact ? 2 : 3,
      ),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(6),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 6,
            height: 6,
            decoration: BoxDecoration(color: fg, shape: BoxShape.circle),
          ),
          const SizedBox(width: 5),
          Text(
            state.labelZh,
            style: TextStyle(
              fontSize: compact ? 10 : 11,
              fontWeight: FontWeight.w700,
              color: fg,
              height: 1.1,
            ),
          ),
        ],
      ),
    );
  }
}

/// 代理渠道徽章（覆盖全部 26 渠道：统一 2 字符等宽微标 + 家族语义色）。
class AgentBadge extends StatelessWidget {
  const AgentBadge({
    super.key,
    required this.agent,
    this.compact = false,
  });

  final String agent;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final fg = c.agentColor(agent);
    final bg = c.agentSoft(agent);
    final label = agentDisplayName(agent);
    final code = agentShortCode(agent);
    return Container(
      padding: EdgeInsets.fromLTRB(
        compact ? 4 : 5,
        compact ? 2 : 3,
        compact ? 6 : 8,
        compact ? 2 : 3,
      ),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(6),
        border: Border.all(
          color: fg.withValues(alpha: c.isDark ? 0.28 : 0.20),
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 3.5, vertical: 1),
            decoration: BoxDecoration(
              color: fg.withValues(alpha: c.isDark ? 0.24 : 0.16),
              borderRadius: BorderRadius.circular(3.5),
            ),
            child: Text(
              code,
              style: TextStyle(
                fontSize: compact ? 8.5 : 9,
                fontFamily: 'monospace',
                fontWeight: FontWeight.w800,
                color: fg,
                height: 1.05,
                letterSpacing: -0.2,
              ),
            ),
          ),
          const SizedBox(width: 5),
          Text(
            label,
            style: TextStyle(
              fontSize: compact ? 10.5 : 11,
              fontWeight: FontWeight.w600,
              color: c.textPrimary,
              height: 1.1,
            ),
          ),
        ],
      ),
    );
  }
}

/// 通用圆角分段切换条（Vercel / Linear 风格：凹陷灰底 + 高对比纯白/纯黑激活块）。
class SegmentedToggle<T> extends StatelessWidget {
  const SegmentedToggle({
    super.key,
    required this.value,
    required this.options,
    required this.onChanged,
    this.compact = false,
  });

  final T value;
  final List<(T, String)> options;
  final ValueChanged<T> onChanged;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Container(
      padding: const EdgeInsets.all(2),
      decoration: BoxDecoration(
        color: c.surfaceSubtle,
        borderRadius: BorderRadius.circular(7),
        border: Border.all(color: c.border),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final (key, label) in options)
            InkWell(
              borderRadius: BorderRadius.circular(5),
              onTap: () {
                if (key != value) onChanged(key);
              },
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 120),
                padding: EdgeInsets.symmetric(
                  horizontal: compact ? 8 : 10,
                  vertical: compact ? 3.5 : 4.5,
                ),
                decoration: BoxDecoration(
                  color: key == value ? c.card : Colors.transparent,
                  borderRadius: BorderRadius.circular(5),
                  border: key == value
                      ? Border.all(color: c.border.withValues(alpha: 0.9))
                      : Border.all(color: Colors.transparent),
                ),
                child: Text(
                  label,
                  style: TextStyle(
                    fontSize: compact ? 11 : 12,
                    fontWeight:
                        key == value ? FontWeight.w600 : FontWeight.w500,
                    color: key == value ? c.textPrimary : c.textSecondary,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// 极简黑白高对比筛选胶囊（Vercel 风格）。
class FilterPill extends StatelessWidget {
  const FilterPill({
    super.key,
    required this.label,
    required this.selected,
    required this.onTap,
    this.count,
    this.dotColor,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;
  final int? count;
  final Color? dotColor;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Material(
      color: selected ? c.textPrimary : c.card,
      borderRadius: BorderRadius.circular(6),
      child: InkWell(
        borderRadius: BorderRadius.circular(6),
        hoverColor: selected ? null : c.surfaceSubtle,
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(6),
            border: Border.all(
              color: selected ? c.textPrimary : c.border,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (dotColor != null) ...[
                Container(
                  width: 6,
                  height: 6,
                  decoration: BoxDecoration(
                    color: dotColor,
                    shape: BoxShape.circle,
                  ),
                ),
                const SizedBox(width: 6),
              ],
              Text(
                label,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                  color: selected ? c.card : c.textSecondary,
                ),
              ),
              if (count != null) ...[
                const SizedBox(width: 5),
                Text(
                  '$count',
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    fontFeatures: kTabularFigures,
                    color: selected
                        ? c.card.withValues(alpha: 0.78)
                        : c.textTertiary,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
