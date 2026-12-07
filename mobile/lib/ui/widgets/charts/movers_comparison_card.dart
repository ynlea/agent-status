import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../../domain/formatters.dart';
import '../../../domain/models.dart';
import '../../../theme/qingya_theme.dart';
import '../common/agent_icon.dart';
import '../common/dashboard_card.dart';
import '../common/model_icon.dart';

/// 周期异动对比卡（借鉴 oh-my-cpa Trends MoversPanel）：
/// 左右等高双栏对比本期 vs 上期「增长最多 / 回落最多」实体，以正负号和分栏表达方向，克制耐看。
class MoversComparisonCard extends StatelessWidget {
  const MoversComparisonCard({
    super.key,
    required this.current,
    required this.previous,
    required this.groupBy,
    this.groupControl,
    this.onTapKey,
  });

  final UsageBreakdown? current;
  final UsageBreakdown? previous;
  final String groupBy;
  final Widget? groupControl;
  final void Function(String key)? onTapKey;

  String _formatName(String raw) {
    final k = raw.trim();
    if (k.isEmpty) return '未命名';
    if (groupBy == 'agent') return agentDisplayName(k);
    if (groupBy == 'project') {
      final parts = k.split('\x1f');
      final p = (parts.length > 1 ? parts[1] : k).replaceAll('\\', '/');
      final segs = p.split('/').where((e) => e.isNotEmpty).toList();
      return segs.isEmpty ? p : segs.last;
    }
    if (groupBy == 'session') {
      final parts = k.split('\x1f');
      return parts.isNotEmpty ? parts.last : k;
    }
    return k;
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final currMap = <String, int>{
      for (final g in current?.groups ?? const <UsageBreakdownGroup>[])
        if (g.key.trim().isNotEmpty) g.key: g.metrics.realUsage,
    };
    final prevMap = <String, int>{
      for (final g in previous?.groups ?? const <UsageBreakdownGroup>[])
        if (g.key.trim().isNotEmpty) g.key: g.metrics.realUsage,
    };

    final allKeys = <String>{...currMap.keys, ...prevMap.keys};
    final risers = <({String key, int curr, int prev, int delta})>[];
    final fallers = <({String key, int curr, int prev, int delta})>[];

    for (final key in allKeys) {
      final cv = currMap[key] ?? 0;
      final pv = prevMap[key] ?? 0;
      final delta = cv - pv;
      if (delta > 0) {
        risers.add((key: key, curr: cv, prev: pv, delta: delta));
      } else if (delta < 0) {
        fallers.add((key: key, curr: cv, prev: pv, delta: delta));
      }
    }

    risers.sort((a, b) => b.delta.compareTo(a.delta));
    fallers.sort((a, b) => a.delta.compareTo(b.delta));

    final topRisers = risers.take(5).toList();
    final topFallers = fallers.take(5).toList();
    final maxAbsDelta = math.max(
      1,
      [
        ...topRisers.map((e) => e.delta.abs()),
        ...topFallers.map((e) => e.delta.abs()),
      ].fold<int>(0, math.max),
    );

    Widget buildColumn({
      required String heading,
      required List<({String key, int curr, int prev, int delta})> items,
      required Color toneColor,
      required String emptyText,
      required bool compact,
    }) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.only(left: 4, bottom: 8),
            child: Text(
              heading,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: c.textSecondary,
              ),
            ),
          ),
          if (items.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 20, horizontal: 4),
              child: Text(
                emptyText,
                style: TextStyle(fontSize: 12.5, color: c.textTertiary),
              ),
            )
          else
            for (var i = 0; i < items.length; i++) ...[
              if (i > 0) const SizedBox(height: 4),
              _MoverRow(
                name: _formatName(items[i].key),
                agentSlug: groupBy == 'agent' ? items[i].key : null,
                modelName: groupBy == 'model' ? items[i].key : null,
                currText: formatTokens(items[i].curr, empty: '0'),
                deltaText:
                    '${items[i].delta > 0 ? '+' : '-'}${formatTokens(items[i].delta.abs(), empty: '0')}',
                pctText: items[i].prev > 0
                    ? '${items[i].delta > 0 ? '+' : ''}${((items[i].delta / items[i].prev) * 100).round()}%'
                    : '新增',
                barRatio: (items[i].delta.abs() / maxAbsDelta).clamp(0.06, 1.0),
                toneColor: toneColor,
                compact: compact,
                monoName: groupBy == 'model',
                onTap: onTapKey == null ? null : () => onTapKey!(items[i].key),
              ),
            ],
        ],
      );
    }

    return DashboardCard(
      title: '周期异动',
      subtitle: previous == null ? '当前时间范围无上期基线' : '对比上一等长周期用量变化',
      trailing: groupControl,
      child: previous == null
          ? Padding(
              padding: const EdgeInsets.symmetric(vertical: 16),
              child: Center(
                child: Text(
                  '切换至今日、近 24 小时、近 7 天或近 30 天即可查看周期变化',
                  style: TextStyle(fontSize: 12.5, color: c.textTertiary),
                ),
              ),
            )
          : LayoutBuilder(
              builder: (context, constraints) {
                final sideBySide = constraints.maxWidth >= 680;
                if (!sideBySide) {
                  final compactRow = constraints.maxWidth < 440;
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      buildColumn(
                        heading: '增长最多',
                        items: topRisers,
                        toneColor: c.trendUp,
                        emptyText: '本期无明显增长项',
                        compact: compactRow,
                      ),
                      const SizedBox(height: 16),
                      Divider(height: 1, color: c.divider),
                      const SizedBox(height: 14),
                      buildColumn(
                        heading: '回落最多',
                        items: topFallers,
                        toneColor: c.trendDown,
                        emptyText: '本期无明显回落项',
                        compact: compactRow,
                      ),
                    ],
                  );
                }

                final colCompact = ((constraints.maxWidth - 41) / 2) < 400;
                return IntrinsicHeight(
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Expanded(
                        child: buildColumn(
                          heading: '增长最多',
                          items: topRisers,
                          toneColor: c.trendUp,
                          emptyText: '本期无明显增长项',
                          compact: colCompact,
                        ),
                      ),
                      Container(
                        width: 1,
                        margin: const EdgeInsets.symmetric(horizontal: 20),
                        color: c.divider,
                      ),
                      Expanded(
                        child: buildColumn(
                          heading: '回落最多',
                          items: topFallers,
                          toneColor: c.trendDown,
                          emptyText: '本期无明显回落项',
                          compact: colCompact,
                        ),
                      ),
                    ],
                  ),
                );
              },
            ),
    );
  }
}

class _MoverRow extends StatelessWidget {
  const _MoverRow({
    required this.name,
    this.agentSlug,
    this.modelName,
    required this.currText,
    required this.deltaText,
    required this.pctText,
    required this.barRatio,
    required this.toneColor,
    required this.compact,
    this.monoName = false,
    this.onTap,
  });

  final String name;
  final String? agentSlug;
  final String? modelName;
  final String currText;
  final String deltaText;
  final String pctText;
  final double barRatio;
  final Color toneColor;
  final bool compact;
  final bool monoName;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final nameStyle = monoName
        ? qingyaMonoStyle(
            size: 12,
            weight: FontWeight.w500,
            color: c.textPrimary,
            tabular: false,
            height: 1.3,
          )
        : TextStyle(
            fontSize: 12.5,
            fontWeight: FontWeight.w500,
            color: c.textPrimary,
            height: 1.3,
          );

    final progressBar = SizedBox(
      height: 2.5,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(2),
        child: Stack(
          children: [
            Positioned.fill(
              child: ColoredBox(
                color: c.surfaceSubtle.withValues(
                  alpha: c.isDark ? 0.85 : 1.0,
                ),
              ),
            ),
            FractionallySizedBox(
              widthFactor: barRatio,
              child: ColoredBox(color: toneColor),
            ),
          ],
        ),
      ),
    );

    return Material(
      color: Colors.transparent,
      borderRadius: BorderRadius.circular(QingyaRadius.sm),
      child: InkWell(
        borderRadius: BorderRadius.circular(QingyaRadius.sm),
        hoverColor: c.surfaceSubtle.withValues(alpha: 0.7),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 7),
          child: compact
              ? Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (agentSlug != null) ...[
                          Padding(
                            padding: const EdgeInsets.only(top: 1),
                            child: AgentIcon(agent: agentSlug!, size: 14),
                          ),
                          const SizedBox(width: 7),
                        ] else if (modelName != null) ...[
                          Padding(
                            padding: const EdgeInsets.only(top: 1),
                            child: ModelIcon(model: modelName!, size: 14),
                          ),
                          const SizedBox(width: 7),
                        ],
                        Expanded(
                          child: Text(
                            name,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: nameStyle,
                          ),
                        ),
                        const SizedBox(width: 10),
                        Text(
                          deltaText,
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                            color: toneColor,
                            fontFeatures: kTabularFigures,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 3),
                    Row(
                      children: [
                        Text(
                          '本期 $currText',
                          style: TextStyle(
                            fontSize: 11,
                            color: c.textTertiary,
                            fontFeatures: kTabularFigures,
                          ),
                        ),
                        const Spacer(),
                        Text(
                          pctText,
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w500,
                            color: c.textSecondary,
                            fontFeatures: kTabularFigures,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 5),
                    progressBar,
                  ],
                )
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        if (agentSlug != null) ...[
                          AgentIcon(agent: agentSlug!, size: 14),
                          const SizedBox(width: 7),
                        ] else if (modelName != null) ...[
                          ModelIcon(model: modelName!, size: 14),
                          const SizedBox(width: 7),
                        ],
                        Expanded(
                          child: Text(
                            name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: nameStyle,
                          ),
                        ),
                        const SizedBox(width: 10),
                        SizedBox(
                          width: 58,
                          child: Text(
                            currText,
                            textAlign: TextAlign.right,
                            style: TextStyle(
                              fontSize: 12,
                              color: c.textSecondary,
                              fontFeatures: kTabularFigures,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        SizedBox(
                          width: 64,
                          child: Text(
                            deltaText,
                            textAlign: TextAlign.right,
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: toneColor,
                              fontFeatures: kTabularFigures,
                            ),
                          ),
                        ),
                        SizedBox(
                          width: 46,
                          child: Text(
                            pctText,
                            textAlign: TextAlign.right,
                            style: TextStyle(
                              fontSize: 11,
                              color: c.textTertiary,
                              fontFeatures: kTabularFigures,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 5),
                    progressBar,
                  ],
                ),
        ),
      ),
    );
  }
}
