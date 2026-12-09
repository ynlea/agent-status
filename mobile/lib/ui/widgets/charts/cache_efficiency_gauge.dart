import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../../domain/formatters.dart';
import '../../../domain/models.dart';
import '../../../theme/qingya_motion.dart';
import '../../../theme/qingya_theme.dart';
import '../common/dashboard_card.dart';

/// 缓存效率与词元构成面板：支持桌面悬停与移动端点击联动高亮。
class CacheEfficiencyGaugeCard extends StatefulWidget {
  const CacheEfficiencyGaugeCard({
    super.key,
    required this.metrics,
    this.expandHeight = false,
  });

  final UsageMetrics metrics;
  final bool expandHeight;

  @override
  State<CacheEfficiencyGaugeCard> createState() =>
      _CacheEfficiencyGaugeCardState();
}

class _CacheEfficiencyGaugeCardState extends State<CacheEfficiencyGaugeCard> {
  int _active = -1;

  void _toggleSelect(int index) {
    setState(() => _active = _active == index ? -1 : index);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final m = widget.metrics;
    final rate = (m.cacheHitRate ?? 0.0).clamp(0.0, 1.0);
    final pct = rate * 100.0;
    final hasRate = m.cacheHitRate != null;

    final Color statusColor;
    final String statusLabel;
    if (!hasRate) {
      statusColor = c.idle;
      statusLabel = '暂无数据';
    } else if (rate >= 0.8) {
      statusColor = c.cacheRateColor(rate);
      statusLabel = '效率优秀';
    } else if (rate >= 0.5) {
      statusColor = c.cacheRateColor(rate);
      statusLabel = '效率良好';
    } else {
      // 去红化：低缓存命中属于效率提示而非系统报错，使用暖黄而非故障红
      statusColor = c.cacheRateColor(rate);
      statusLabel = '有优化空间';
    }

    final segments = <(String, int, Color)>[
      ('缓存命中', m.cacheHitTokens, c.done),
      ('新增输入', m.inputTokens, c.primary),
      ('缓存写入', m.cacheWriteTokens, c.agentPi),
      ('输出生成', m.outputTokens, c.working),
      if (m.reasoningTokens > 0) ('深度推理', m.reasoningTokens, c.agentOpencode),
    ];
    final total = math.max(
      1,
      segments.fold<int>(0, (acc, e) => acc + e.$2),
    );
    final hasAnyTokens = segments.any((e) => e.$2 > 0);

    final body = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: widget.expandHeight ? MainAxisSize.max : MainAxisSize.min,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            Text(
              hasRate ? '${pct.toStringAsFixed(1)}%' : '—',
              style: TextStyle(
                fontSize: 32,
                fontWeight: FontWeight.w700,
                color: c.textPrimary,
                letterSpacing: -1.0,
                height: 1.0,
                fontFeatures: kTabularFigures,
              ),
            ),
            const SizedBox(width: 10),
            Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: statusColor.withValues(alpha: c.isDark ? 0.18 : 0.12),
                  borderRadius: BorderRadius.circular(QingyaRadius.pill),
                ),
                child: Text(
                  statusLabel,
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    color: statusColor,
                  ),
                ),
              ),
            ),
            const Spacer(),
            Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: Text(
                formatTokens(m.realUsage, empty: '0'),
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w500,
                  color: c.textTertiary,
                  fontFeatures: kTabularFigures,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 14),
        ClipRRect(
          borderRadius: BorderRadius.circular(QingyaRadius.xs),
          child: SizedBox(
            height: 10,
            child: !hasAnyTokens
                ? ColoredBox(color: c.surfaceSubtle)
                : Row(
                    children: [
                      for (var i = 0; i < segments.length; i++)
                        if (segments[i].$2 > 0)
                          Expanded(
                            flex: ((segments[i].$2 / total) * 1000)
                                .round()
                                .clamp(18, 1000),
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
                                      : 0.25,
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
        const SizedBox(height: 14),
        if (widget.expandHeight)
          Expanded(
            child: SingleChildScrollView(
              physics: const BouncingScrollPhysics(),
              child: _buildBreakdownRows(c, segments, total),
            ),
          )
        else
          _buildBreakdownRows(c, segments, total),
      ],
    );

    return DashboardCard(
      title: '缓存效率',
      expandChild: widget.expandHeight,
      child: body,
    );
  }

  Widget _buildBreakdownRows(
    QingyaPalette c,
    List<(String, int, Color)> segments,
    int total,
  ) {
    return Column(
      children: [
        for (var i = 0; i < segments.length; i++) ...[
          if (i > 0) Divider(height: 1, color: c.divider),
          MouseRegion(
            onEnter: (_) => setState(() => _active = i),
            onExit: (_) => setState(() => _active = -1),
            child: InkWell(
              borderRadius: BorderRadius.circular(QingyaRadius.xs),
              onTap: () => _toggleSelect(i),
              child: AnimatedContainer(
                duration: QingyaMotion.duration(context, QingyaMotion.fast),
                padding: const EdgeInsets.symmetric(
                  horizontal: 6,
                  vertical: 10,
                ),
                decoration: BoxDecoration(
                  color: _active == i
                      ? c.surfaceSubtle.withValues(alpha: 0.85)
                      : Colors.transparent,
                  borderRadius: BorderRadius.circular(QingyaRadius.xs),
                ),
                child: Row(
                  children: [
                    Container(
                      width: 8,
                      height: 8,
                      decoration: BoxDecoration(
                        color: segments[i].$3,
                        shape: BoxShape.circle,
                      ),
                    ),
                    const SizedBox(width: 9),
                    Expanded(
                      child: Text(
                        segments[i].$1,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: _active == i
                              ? FontWeight.w600
                              : FontWeight.w500,
                          color: _active == i ? c.textPrimary : c.textSecondary,
                        ),
                      ),
                    ),
                    Text(
                      formatTokens(segments[i].$2, empty: '0'),
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: c.textPrimary,
                        fontFeatures: kTabularFigures,
                      ),
                    ),
                    SizedBox(
                      width: 48,
                      child: Text(
                        segments[i].$2 > 0
                            ? '${(segments[i].$2 / total * 100).toStringAsFixed(1)}%'
                            : '0.0%',
                        textAlign: TextAlign.right,
                        style: TextStyle(
                          fontSize: 11.5,
                          color: c.textTertiary,
                          fontFeatures: kTabularFigures,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ],
    );
  }
}
