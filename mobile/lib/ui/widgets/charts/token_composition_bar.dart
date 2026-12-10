import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../../domain/formatters.dart';
import '../../../domain/models.dart';
import '../../../theme/qingya_motion.dart';
import '../../../theme/qingya_theme.dart';
import '../../shell/responsive_layout.dart';
import '../common/agent_icon.dart';
import '../common/dashboard_card.dart';

/// 五段词元解剖条卡（轻芽胶囊脉络带 + 顶栏缓存节省徽标）：
/// - 顶部独立圆润胶囊分段（段间留白呼吸缝），悬停或点选任意段时平滑增高抬起、其余淡化聚焦
/// - 当存在缓存命中节省时，于卡片顶栏呈现柔和胶囊徽标，保持版面紧凑均衡
class TokenAnatomyStripCard extends StatefulWidget {
  const TokenAnatomyStripCard({
    super.key,
    required this.metrics,
    this.title = '词元构成',
  });

  final UsageMetrics metrics;
  final String title;

  @override
  State<TokenAnatomyStripCard> createState() => _TokenAnatomyStripCardState();
}

class _TokenAnatomyStripCardState extends State<TokenAnatomyStripCard> {
  int _active = -1;

  void _toggle(int idx) {
    setState(() => _active = _active == idx ? -1 : idx);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final m = widget.metrics;
    final segments = <(String, int, Color)>[
      ('缓存命中', m.cacheHitTokens, c.done),
      ('新增输入', m.inputTokens, c.primary),
      ('缓存写入', m.cacheWriteTokens, c.agentPi),
      ('输出生成', m.outputTokens, c.working),
      if (m.reasoningTokens > 0) ('深度推理', m.reasoningTokens, c.agentClaude),
    ];
    final total = math.max(
      1,
      segments.fold<int>(0, (acc, e) => acc + e.$2),
    );
    final hasAny = segments.any((e) => e.$2 > 0);
    final hitRate = m.cacheHitRate;
    final savedUsd = m.cacheSavedUsd;
    final visibleIndices = [
      for (var i = 0; i < segments.length; i++)
        if (segments[i].$2 > 0) i,
    ];
    final flexValues = <int, int>{
      for (final i in visibleIndices)
        i: ((segments[i].$2 / total) * 1000).round().clamp(24, 1000),
    };

    final showHeaderSaved =
        isWideLayout(context) && savedUsd != null && savedUsd > 0;

    return DashboardCard(
      title: widget.title,
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (hitRate != null) ...[
            Text(
              '命中 ',
              style: TextStyle(fontSize: 12, color: c.textTertiary),
            ),
            Text(
              formatPercent(hitRate),
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
                color: c.cacheRateColor(hitRate),
                fontFeatures: kTabularFigures,
              ),
            ),
            if (showHeaderSaved) ...[
              const SizedBox(width: 7),
              Tooltip(
                message: m.estimatedCostUsd != null && m.estimatedCostUsd! > 0
                    ? '缓存命中估算节省 ${formatCacheSavedUsd(savedUsd)}（无缓存约 ${formatUsd(m.estimatedCostUsd! + savedUsd)}）'
                    : '缓存命中估算节省费用',
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 7,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: c.done.withValues(alpha: c.isDark ? 0.16 : 0.10),
                    borderRadius: BorderRadius.circular(QingyaRadius.pill),
                  ),
                  child: Text(
                    '省 ${formatCacheSavedUsd(savedUsd)}',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: c.done,
                      fontFeatures: kTabularFigures,
                    ),
                  ),
                ),
              ),
            ],
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8),
              child: Text(
                '·',
                style: TextStyle(color: c.textTertiary),
              ),
            ),
          ],
          Text(
            formatTokens(m.realUsage, empty: '0'),
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w600,
              color: c.textPrimary,
              fontFeatures: kTabularFigures,
            ),
          ),
        ],
      ),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final wideBar = constraints.maxWidth >= 560;
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // 顶部独立胶囊脉络带（段间 3px 呼吸缝，悬停平滑增高）
              SizedBox(
                height: 14,
                child: !hasAny
                    ? Center(
                        child: Container(
                          height: 10,
                          decoration: BoxDecoration(
                            color: c.surfaceSubtle,
                            borderRadius:
                                BorderRadius.circular(QingyaRadius.pill),
                          ),
                        ),
                      )
                    : Row(
                        crossAxisAlignment: CrossAxisAlignment.center,
                        children: [
                          for (var k = 0; k < visibleIndices.length; k++) ...[
                            if (k > 0) const SizedBox(width: 3),
                            Builder(
                              builder: (_) {
                                final i = visibleIndices[k];
                                final isAct = _active == i;
                                final isDim = _active != -1 && !isAct;
                                return Expanded(
                                  flex: flexValues[i]!,
                                  child: MouseRegion(
                                    cursor: SystemMouseCursors.click,
                                    onEnter: (_) => setState(() => _active = i),
                                    onExit: (_) => setState(() => _active = -1),
                                    child: GestureDetector(
                                      behavior: HitTestBehavior.opaque,
                                      onTap: () => _toggle(i),
                                      child: Center(
                                        child: AnimatedOpacity(
                                          duration: QingyaMotion.duration(
                                            context,
                                            QingyaMotion.fast,
                                          ),
                                          opacity: isDim ? 0.30 : 1.0,
                                          child: AnimatedContainer(
                                            duration: QingyaMotion.duration(
                                              context,
                                              QingyaMotion.fast,
                                            ),
                                            curve: QingyaMotion.enterCurve,
                                            height: isAct ? 14 : 10,
                                            decoration: BoxDecoration(
                                              color: segments[i].$3,
                                              borderRadius:
                                                  BorderRadius.circular(
                                                QingyaRadius.pill,
                                              ),
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                );
                              },
                            ),
                          ],
                        ],
                      ),
              ),
              SizedBox(height: wideBar ? 14 : 10),
              if (wideBar)
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    for (var i = 0; i < segments.length; i++) ...[
                      if (i > 0) const SizedBox(width: 10),
                      Expanded(
                        child: _AnatomyColumn(
                          label: segments[i].$1,
                          value: formatTokens(segments[i].$2, empty: '0'),
                          share: segments[i].$2 > 0
                              ? '${(segments[i].$2 / total * 100).toStringAsFixed(1)}%'
                              : '0%',
                          color: segments[i].$3,
                          dimmed: _active != -1 && _active != i,
                          active: _active == i,
                          onHover: (inside) =>
                              setState(() => _active = inside ? i : -1),
                          onTap: () => _toggle(i),
                        ),
                      ),
                    ],
                  ],
                )
              else
                Column(
                  children: [
                    for (var i = 0; i < segments.length; i++) ...[
                      if (i > 0) Divider(height: 1, color: c.divider),
                      _AnatomyCompactRow(
                        label: segments[i].$1,
                        value: formatTokens(segments[i].$2, empty: '0'),
                        share: segments[i].$2 > 0
                            ? '${(segments[i].$2 / total * 100).toStringAsFixed(1)}%'
                            : '0%',
                        color: segments[i].$3,
                        dimmed: _active != -1 && _active != i,
                        active: _active == i,
                        onTap: () => _toggle(i),
                      ),
                    ],
                  ],
                ),
            ],
          );
        },
      ),
    );
  }
}

class _AnatomyColumn extends StatelessWidget {
  const _AnatomyColumn({
    required this.label,
    required this.value,
    required this.share,
    required this.color,
    required this.dimmed,
    required this.active,
    required this.onHover,
    required this.onTap,
  });

  final String label;
  final String value;
  final String share;
  final Color color;
  final bool dimmed;
  final bool active;
  final ValueChanged<bool> onHover;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => onHover(true),
      onExit: (_) => onHover(false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: AnimatedOpacity(
          duration: const Duration(milliseconds: 140),
          opacity: dimmed ? 0.36 : 1.0,
          child: AnimatedContainer(
            duration: QingyaMotion.duration(context, QingyaMotion.fast),
            padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 7),
            decoration: BoxDecoration(
              color: active ? c.surfaceSubtle : Colors.transparent,
              borderRadius: BorderRadius.circular(QingyaRadius.sm),
              border: Border.all(
                color: active ? c.hairline : Colors.transparent,
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Container(
                      width: 7,
                      height: 7,
                      decoration: BoxDecoration(
                        color: color,
                        shape: BoxShape.circle,
                      ),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight:
                              active ? FontWeight.w600 : FontWeight.w500,
                          color: active ? c.textPrimary : c.textSecondary,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 5),
                Wrap(
                  spacing: 6,
                  runSpacing: 2,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      value,
                      style: TextStyle(
                        fontSize: 15.5,
                        fontWeight: FontWeight.w700,
                        color: c.textPrimary,
                        letterSpacing: -0.25,
                        fontFeatures: kTabularFigures,
                      ),
                    ),
                    Text(
                      share,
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
          ),
        ),
      ),
    );
  }
}

class _AnatomyCompactRow extends StatelessWidget {
  const _AnatomyCompactRow({
    required this.label,
    required this.value,
    required this.share,
    required this.color,
    required this.dimmed,
    required this.active,
    required this.onTap,
  });

  final String label;
  final String value;
  final String share;
  final Color color;
  final bool dimmed;
  final bool active;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return InkWell(
      borderRadius: BorderRadius.circular(QingyaRadius.xs),
      onTap: onTap,
      child: AnimatedOpacity(
        duration: const Duration(milliseconds: 140),
        opacity: dimmed ? 0.38 : 1.0,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 2),
          child: Row(
            children: [
              Container(
                width: 8,
                height: 8,
                decoration: BoxDecoration(
                  color: color,
                  borderRadius: BorderRadius.circular(2.5),
                ),
              ),
              const SizedBox(width: 9),
              Expanded(
                child: Text(
                  label,
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: active ? FontWeight.w600 : FontWeight.w500,
                    color: active ? c.textPrimary : c.textSecondary,
                  ),
                ),
              ),
              Text(
                value,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: c.textPrimary,
                  fontFeatures: kTabularFigures,
                ),
              ),
              SizedBox(
                width: 48,
                child: Text(
                  share,
                  textAlign: TextAlign.right,
                  style: TextStyle(
                    fontSize: 12,
                    color: c.textTertiary,
                    fontFeatures: kTabularFigures,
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

/// 词元构成水平占比条：去掉陈旧高光渐变，改为纯净扁平分段，支持桌面悬停与移动端点击高亮联动。
class TokenCompositionCard extends StatefulWidget {
  const TokenCompositionCard({
    super.key,
    required this.metrics,
  });

  final UsageMetrics metrics;

  @override
  State<TokenCompositionCard> createState() => _TokenCompositionCardState();
}

class _TokenCompositionCardState extends State<TokenCompositionCard> {
  int _active = -1;

  void _toggleSelect(int index) {
    setState(() => _active = _active == index ? -1 : index);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final m = widget.metrics;
    final segments = <(String, int, Color)>[
      ('缓存命中', m.cacheHitTokens, c.done),
      ('新增输入', m.inputTokens, c.primary),
      ('缓存写入', m.cacheWriteTokens, c.agentPi),
      ('输出', m.outputTokens, c.working),
      if (m.reasoningTokens > 0) ('推理', m.reasoningTokens, c.agentOpencode),
    ];
    final total = segments.fold<int>(0, (sum, e) => sum + e.$2);
    final hitRate = m.effectiveCacheHitRate;

    return DashboardCard(
      title: '词元构成',
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (hitRate != null) ...[
            Text(
              '命中率 ',
              style: TextStyle(fontSize: 12, color: c.textTertiary),
            ),
            Text(
              formatPercent(hitRate),
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
                color: c.cacheRateColor(hitRate),
                fontFeatures: kTabularFigures,
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 7),
              child: Text(
                '·',
                style: TextStyle(color: c.textTertiary),
              ),
            ),
          ],
          Text(
            formatTokens(m.realUsage, empty: '0'),
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w600,
              color: c.textSecondary,
              fontFeatures: kTabularFigures,
            ),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(QingyaRadius.xs),
            child: SizedBox(
              height: 10,
              child: total <= 0
                  ? ColoredBox(color: c.surfaceSubtle)
                  : Row(
                      children: [
                        for (var i = 0; i < segments.length; i++)
                          if (segments[i].$2 > 0)
                            Expanded(
                              flex: ((segments[i].$2 / total) * 1000)
                                  .round()
                                  .clamp(16, 1000),
                              child: MouseRegion(
                                onEnter: (_) => setState(() => _active = i),
                                onExit: (_) => setState(() => _active = -1),
                                child: GestureDetector(
                                  behavior: HitTestBehavior.opaque,
                                  onTap: () => _toggleSelect(i),
                                  child: AnimatedOpacity(
                                    duration: const Duration(milliseconds: 140),
                                    opacity: _active == -1 || _active == i
                                        ? 1.0
                                        : 0.28,
                                    child: Container(
                                      margin: const EdgeInsets.only(right: 2),
                                      color: segments[i].$3,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                      ],
                    ),
            ),
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (var i = 0; i < segments.length; i++)
                MouseRegion(
                  onEnter: (_) => setState(() => _active = i),
                  onExit: (_) => setState(() => _active = -1),
                  child: GestureDetector(
                    onTap: () => _toggleSelect(i),
                    child: AnimatedContainer(
                      duration: QingyaMotion.duration(
                        context,
                        QingyaMotion.fast,
                      ),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 5.5,
                      ),
                      decoration: BoxDecoration(
                        color: _active == i
                            ? segments[i]
                                .$3
                                .withValues(alpha: c.isDark ? 0.22 : 0.14)
                            : c.surfaceSubtle.withValues(alpha: 0.72),
                        borderRadius: BorderRadius.circular(QingyaRadius.pill),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Container(
                            width: 7,
                            height: 7,
                            decoration: BoxDecoration(
                              color: segments[i].$3,
                              shape: BoxShape.circle,
                            ),
                          ),
                          const SizedBox(width: 6),
                          Text(
                            segments[i].$1,
                            style: TextStyle(
                              fontSize: 12,
                              color: c.textSecondary,
                            ),
                          ),
                          const SizedBox(width: 5),
                          Text(
                            formatTokens(segments[i].$2, empty: '0'),
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: c.textPrimary,
                              fontFeatures: kTabularFigures,
                            ),
                          ),
                          if (total > 0 && segments[i].$2 > 0) ...[
                            const SizedBox(width: 4),
                            Text(
                              '${(segments[i].$2 / total * 100).toStringAsFixed(0)}%',
                              style: TextStyle(
                                fontSize: 11,
                                color: c.textTertiary,
                                fontFeatures: kTabularFigures,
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

/// 各代理占比条（用于设备详情页）。
class AgentShareBar extends StatelessWidget {
  const AgentShareBar({
    super.key,
    required this.counts,
    required this.valueFormatter,
    this.emptyText = '暂无分布',
  });

  final Map<String, int> counts;
  final String Function(int) valueFormatter;
  final String emptyText;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final items = counts.entries.where((e) => e.value > 0).toList()
      ..sort((a, b) => b.value.compareTo(a.value));
    final total = items.fold<int>(0, (sum, e) => sum + e.value);

    if (items.isEmpty || total <= 0) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Text(
          emptyText,
          style: TextStyle(fontSize: 12.5, color: c.textTertiary),
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ClipRRect(
          borderRadius: BorderRadius.circular(QingyaRadius.xs),
          child: SizedBox(
            height: 8,
            child: Row(
              children: [
                for (final item in items)
                  Expanded(
                    flex: ((item.value / total) * 1000).round().clamp(20, 1000),
                    child: Tooltip(
                      message:
                          '${agentDisplayName(item.key)} · ${valueFormatter(item.value)} (${(item.value / total * 100).toStringAsFixed(0)}%)',
                      child: Container(
                        margin: const EdgeInsets.only(right: 1.5),
                        color: c.agentColor(item.key),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 10),
        Wrap(
          spacing: 8,
          runSpacing: 6,
          children: [
            for (final item in items)
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
                decoration: BoxDecoration(
                  color: c.surfaceSubtle.withValues(alpha: 0.72),
                  borderRadius: BorderRadius.circular(QingyaRadius.pill),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    AgentIcon(agent: item.key, size: 14),
                    const SizedBox(width: 6),
                    Text(
                      agentDisplayName(item.key),
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w500,
                        color: c.textSecondary,
                      ),
                    ),
                    const SizedBox(width: 5),
                    Text(
                      valueFormatter(item.value),
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: c.textPrimary,
                        fontFeatures: kTabularFigures,
                      ),
                    ),
                  ],
                ),
              ),
          ],
        ),
      ],
    );
  }
}
