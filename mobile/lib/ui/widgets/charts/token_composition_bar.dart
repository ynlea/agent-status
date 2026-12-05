import 'package:flutter/material.dart';

import '../../../domain/formatters.dart';
import '../../../domain/models.dart';
import '../../../theme/qingya_theme.dart';
import '../common/dashboard_card.dart';

/// 令牌构成水平堆叠占比条（新增输入 / 输出 / 推理 / 缓存写入 / 缓存命中），支持悬停浮层与高亮联动。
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
  int _hovered = -1;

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

    return DashboardCard(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Text(
                '令牌构成分布',
                style: TextStyle(
                  fontSize: 13.5,
                  fontWeight: FontWeight.w700,
                  color: c.textPrimary,
                ),
              ),
              const Spacer(),
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: c.surfaceSubtle,
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Text(
                  '总计 ${formatTokens(m.realUsage, empty: '0')}',
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w700,
                    color: c.textPrimary,
                    fontFeatures: kTabularFigures,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 11),
          ClipRRect(
            borderRadius: BorderRadius.circular(7),
            child: SizedBox(
              height: 12,
              child: total <= 0
                  ? ColoredBox(color: c.surfaceSubtle)
                  : Row(
                      children: [
                        for (var i = 0; i < segments.length; i++)
                          if (segments[i].$2 > 0)
                            Expanded(
                              flex: ((segments[i].$2 / total) * 1000)
                                  .round()
                                  .clamp(14, 1000),
                              child: MouseRegion(
                                onEnter: (_) => setState(() => _hovered = i),
                                onExit: (_) => setState(() => _hovered = -1),
                                child: Tooltip(
                                  message:
                                      '${segments[i].$1} · ${formatTokens(segments[i].$2, empty: '0')} (${(segments[i].$2 / total * 100).toStringAsFixed(1)}%)',
                                  waitDuration:
                                      const Duration(milliseconds: 80),
                                  child: AnimatedOpacity(
                                    duration: const Duration(milliseconds: 140),
                                    opacity: _hovered == -1 || _hovered == i
                                        ? 1.0
                                        : 0.42,
                                    child: Container(
                                      margin: const EdgeInsets.only(right: 2),
                                      decoration: BoxDecoration(
                                        gradient: LinearGradient(
                                          begin: Alignment.topCenter,
                                          end: Alignment.bottomCenter,
                                          colors: [
                                            Color.lerp(
                                              segments[i].$3,
                                              Colors.white,
                                              0.14,
                                            )!,
                                            segments[i].$3,
                                          ],
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                      ],
                    ),
            ),
          ),
          const SizedBox(height: 11),
          Wrap(
            spacing: 10,
            runSpacing: 6,
            children: [
              for (var i = 0; i < segments.length; i++)
                MouseRegion(
                  onEnter: (_) => setState(() => _hovered = i),
                  onExit: (_) => setState(() => _hovered = -1),
                  child: AnimatedContainer(
                    duration: const Duration(milliseconds: 130),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      color: _hovered == i
                          ? segments[i].$3.withValues(alpha: c.isDark ? 0.18 : 0.11)
                          : c.surfaceSubtle.withValues(alpha: 0.65),
                      borderRadius: BorderRadius.circular(7),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Container(
                          width: 8,
                          height: 8,
                          decoration: BoxDecoration(
                            color: segments[i].$3,
                            borderRadius: BorderRadius.circular(2.5),
                          ),
                        ),
                        const SizedBox(width: 6),
                        Text(
                          segments[i].$1,
                          style: TextStyle(
                            fontSize: 11.5,
                            color: c.textSecondary,
                          ),
                        ),
                        const SizedBox(width: 5),
                        Text(
                          formatTokens(segments[i].$2, empty: '0'),
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w700,
                            color: c.textPrimary,
                            fontFeatures: kTabularFigures,
                          ),
                        ),
                        if (total > 0 && segments[i].$2 > 0) ...[
                          const SizedBox(width: 4),
                          Text(
                            '${(segments[i].$2 / total * 100).toStringAsFixed(1)}%',
                            style: TextStyle(
                              fontSize: 10.5,
                              color: c.textTertiary,
                              fontFeatures: kTabularFigures,
                            ),
                          ),
                        ],
                      ],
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

/// 各代理占比条（用于总览与设备详情页）。
class AgentShareBar extends StatelessWidget {
  const AgentShareBar({
    super.key,
    required this.counts,
    required this.valueFormatter,
    this.emptyText = '暂无代理分布',
  });

  /// agent -> 数值（会话数或 Token 数）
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
          style: TextStyle(fontSize: 12, color: c.textTertiary),
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ClipRRect(
          borderRadius: BorderRadius.circular(6),
          child: SizedBox(
            height: 9,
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
          spacing: 10,
          runSpacing: 6,
          children: [
            for (final item in items)
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                decoration: BoxDecoration(
                  color: c.surfaceSubtle.withValues(alpha: 0.7),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 7,
                      height: 7,
                      decoration: BoxDecoration(
                        color: c.agentColor(item.key),
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                    const SizedBox(width: 5),
                    Text(
                      agentDisplayName(item.key),
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        color: c.textSecondary,
                      ),
                    ),
                    const SizedBox(width: 4),
                    Text(
                      valueFormatter(item.value),
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w700,
                        color: c.textPrimary,
                        fontFeatures: kTabularFigures,
                      ),
                    ),
                    const SizedBox(width: 3),
                    Text(
                      '${(item.value / total * 100).toStringAsFixed(0)}%',
                      style: TextStyle(
                        fontSize: 10,
                        color: c.textTertiary,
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
