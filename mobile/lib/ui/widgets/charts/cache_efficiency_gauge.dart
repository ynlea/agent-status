import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../../domain/formatters.dart';
import '../../../domain/models.dart';
import '../../../theme/qingya_theme.dart';
import '../common/dashboard_card.dart';

/// 方案 A（Vercel / Stripe 风格）缓存效率与令牌构成一体化面板：
/// 取代传统刻度仪表盘与独立令牌条卡片，用大号等宽命中率 + 8px 极简构成条 + 细线明细行直观呈现上下文成本效率。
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
  int _hovered = -1;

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
      statusColor = c.done;
      statusLabel = '效率优秀';
    } else if (rate >= 0.5) {
      statusColor = c.working;
      statusLabel = '效率良好';
    } else {
      statusColor = c.confirm;
      statusLabel = '命中偏低';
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
        // 顶部大数字命中率 + 简洁状态点
        Row(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            Text(
              hasRate ? '${pct.toStringAsFixed(1)}%' : '—',
              style: TextStyle(
                fontSize: 34,
                fontWeight: FontWeight.w700,
                color: c.textPrimary,
                letterSpacing: -1.1,
                height: 1.0,
                fontFeatures: kTabularFigures,
              ),
            ),
            const SizedBox(width: 10),
            Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 6,
                    height: 6,
                    decoration: BoxDecoration(
                      color: statusColor,
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: 5),
                  Text(
                    statusLabel,
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w600,
                      color: statusColor,
                    ),
                  ),
                ],
              ),
            ),
            const Spacer(),
            Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: Text(
                '总计 ${formatTokens(m.realUsage, empty: '0')}',
                style: TextStyle(
                  fontSize: 11.5,
                  color: c.textTertiary,
                  fontFeatures: kTabularFigures,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 14),
        // 8px 极简分段水平令牌构成条（支持悬停高亮）
        ClipRRect(
          borderRadius: BorderRadius.circular(4),
          child: SizedBox(
            height: 8,
            child: !hasAnyTokens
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
                              onEnter: (_) => setState(() => _hovered = i),
                              onExit: (_) => setState(() => _hovered = -1),
                              child: Tooltip(
                                message:
                                    '${segments[i].$1} · ${formatTokens(segments[i].$2, empty: '0')} (${(segments[i].$2 / total * 100).toStringAsFixed(1)}%)',
                                waitDuration: const Duration(milliseconds: 60),
                                child: AnimatedOpacity(
                                  duration: const Duration(milliseconds: 120),
                                  opacity: _hovered == -1 || _hovered == i
                                      ? 1.0
                                      : 0.28,
                                  child: Container(
                                    margin: const EdgeInsets.only(right: 1.5),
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
        const SizedBox(height: 16),
        // 细线对齐明细列表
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
      title: '缓存与令牌构成',
      subtitle: '上下文复用率与各部分消耗占比',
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
            onEnter: (_) => setState(() => _hovered = i),
            onExit: (_) => setState(() => _hovered = -1),
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 110),
              padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 9),
              decoration: BoxDecoration(
                color: _hovered == i
                    ? c.surfaceSubtle.withValues(alpha: 0.75)
                    : Colors.transparent,
                borderRadius: BorderRadius.circular(5),
              ),
              child: Row(
                children: [
                  Container(
                    width: 8,
                    height: 8,
                    decoration: BoxDecoration(
                      color: segments[i].$3,
                      borderRadius: BorderRadius.circular(2),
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
                        fontWeight: FontWeight.w500,
                        color: c.textSecondary,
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
        ],
      ],
    );
  }
}
