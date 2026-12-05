import 'package:flutter/material.dart';

import '../../../domain/formatters.dart';
import '../../../domain/models.dart';
import '../../../theme/qingya_theme.dart';

/// 带占比进度条与展开细项的排行列表（模型 / 设备 / 渠道 / 项目通用）。
class RankedBreakdownList extends StatefulWidget {
  const RankedBreakdownList({
    super.key,
    required this.groups,
    required this.groupBy,
    this.maxVisible,
    this.onOpenSession,
    this.onDrillDown,
  });

  final List<UsageBreakdownGroup> groups;
  final String groupBy;
  final int? maxVisible;
  final ValueChanged<UsageBreakdownGroup>? onOpenSession;
  final ValueChanged<UsageBreakdownGroup>? onDrillDown;

  @override
  State<RankedBreakdownList> createState() => _RankedBreakdownListState();
}

class _RankedBreakdownListState extends State<RankedBreakdownList> {
  final Set<String> _expanded = {};
  static const _projectSep = '\x1f';

  (String, String?) _parseLabel(UsageBreakdownGroup g) {
    final key = g.key.isEmpty ? 'unknown' : g.key;
    if (widget.groupBy == 'agent') {
      return (agentDisplayName(key), null);
    }
    if (widget.groupBy == 'session') {
      final meta = g.sessionMeta;
      final parts = key.split(_projectSep);
      final title = (meta != null && meta.title.trim().isNotEmpty)
          ? meta.title.trim()
          : (parts.length >= 4 && parts[3].trim().isNotEmpty
              ? parts[3].trim()
              : (meta != null && meta.sessionId.isNotEmpty
                  ? meta.sessionId
                  : key));
      if (meta != null) {
        final subParts = <String>[
          agentDisplayName(meta.agent),
          if (meta.machineName.trim().isNotEmpty) meta.machineName.trim(),
          if (meta.durationSec > 0) formatDurationSeconds(meta.durationSec),
          if (meta.turnCount > 0) '${meta.turnCount} 轮',
          if (meta.subagentCount > 0) '+${meta.subagentCount} 子代理',
        ];
        return (title, subParts.isEmpty ? null : subParts.join(' · '));
      }
      if (parts.length >= 3) {
        return (title, '${agentDisplayName(parts[1])} · ${parts[0]}');
      }
      return (title, null);
    }
    if (widget.groupBy == 'project' || key.contains(_projectSep)) {
      final parts = key.split(_projectSep);
      final host = parts.isNotEmpty && parts.first.isNotEmpty
          ? parts.first
          : 'unknown';
      final path =
          parts.length > 1 && parts[1].isNotEmpty ? parts[1] : '未知项目';
      final norm = path.replaceAll('\\', '/');
      final segs = norm.split('/').where((e) => e.isNotEmpty).toList();
      final shortPath = segs.isEmpty ? path : segs.last;
      return ('$shortPath · $host', path == '未知项目' ? null : path);
    }
    return (key, null);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    if (widget.groups.isEmpty) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 20),
        child: Center(
          child: Text(
            '暂无分组明细',
            style: TextStyle(fontSize: 12, color: c.textTertiary),
          ),
        ),
      );
    }

    final list = widget.maxVisible != null
        ? widget.groups.take(widget.maxVisible!).toList()
        : widget.groups;
    final total =
        widget.groups.fold<int>(0, (sum, g) => sum + g.metrics.realUsage);
    final peak = list.fold<int>(
      1,
      (maxV, g) => g.metrics.realUsage > maxV ? g.metrics.realUsage : maxV,
    );
    final palette = c.chartSeries;

    return Column(
      children: [
        for (var i = 0; i < list.length; i++) ...[
          if (i > 0) const SizedBox(height: 8),
          Builder(
            builder: (_) {
              final item = list[i];
              final label = _parseLabel(item);
              final Color rowColor;
              if (widget.groupBy == 'agent') {
                rowColor = c.agentColor(item.key);
              } else if (widget.groupBy == 'session' &&
                  item.sessionMeta != null &&
                  item.sessionMeta!.agent.isNotEmpty) {
                rowColor = c.agentColor(item.sessionMeta!.agent);
              } else {
                rowColor = palette[i % palette.length];
              }
              return _RankedRow(
                rank: i + 1,
                color: rowColor,
                title: label.$1,
                subtitle: label.$2,
                metrics: item.metrics,
                sessionMeta: item.sessionMeta,
                share: total > 0 ? item.metrics.realUsage / total : 0,
                barRatio: item.metrics.realUsage / peak,
                expanded: _expanded.contains(item.key),
                onOpenDetail: (widget.groupBy == 'session' &&
                        widget.onOpenSession != null &&
                        item.sessionMeta != null)
                    ? () => widget.onOpenSession!(item)
                    : null,
                onDrillDown: (widget.groupBy != 'session' &&
                        widget.onDrillDown != null)
                    ? () => widget.onDrillDown!(item)
                    : null,
                onToggle: () {
                  setState(() {
                    if (!_expanded.add(item.key)) {
                      _expanded.remove(item.key);
                    }
                  });
                },
              );
            },
          ),
        ],
      ],
    );
  }
}

class _RankedRow extends StatelessWidget {
  const _RankedRow({
    required this.rank,
    required this.color,
    required this.title,
    required this.subtitle,
    required this.metrics,
    this.sessionMeta,
    required this.share,
    required this.barRatio,
    required this.expanded,
    required this.onToggle,
    this.onOpenDetail,
    this.onDrillDown,
  });

  final int rank;
  final Color color;
  final String title;
  final String? subtitle;
  final UsageMetrics metrics;
  final UsageSessionMeta? sessionMeta;
  final double share;
  final double barRatio;
  final bool expanded;
  final VoidCallback onToggle;
  final VoidCallback? onOpenDetail;
  final VoidCallback? onDrillDown;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Material(
      color: c.surfaceSubtle.withValues(alpha: c.isDark ? 0.65 : 0.55),
      borderRadius: BorderRadius.circular(8),
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: onToggle,
        child: Container(
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: c.border.withValues(alpha: 0.7)),
          ),
          padding: const EdgeInsets.fromLTRB(12, 9, 10, 9),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Container(
                    width: 20,
                    height: 20,
                    decoration: BoxDecoration(
                      color: color.withValues(alpha: 0.16),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    alignment: Alignment.center,
                    child: Text(
                      '$rank',
                      style: TextStyle(
                        fontSize: 10.5,
                        fontWeight: FontWeight.w800,
                        color: color,
                        fontFeatures: kTabularFigures,
                      ),
                    ),
                  ),
                  const SizedBox(width: 9),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w700,
                            color: c.textPrimary,
                          ),
                        ),
                        if (subtitle != null)
                          Text(
                            subtitle!,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 10.5,
                              color: c.textTertiary,
                            ),
                          ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      Text(
                        formatTokens(metrics.realUsage, empty: '0'),
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w800,
                          color: c.textPrimary,
                          fontFeatures: kTabularFigures,
                        ),
                      ),
                      Text(
                        '${(share * 100).toStringAsFixed(1)}% · ${formatUsd(metrics.estimatedCostUsd, priced: metrics.priced)}',
                        style: TextStyle(
                          fontSize: 10.5,
                          color: c.textSecondary,
                          fontFeatures: kTabularFigures,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(width: 4),
                  Icon(
                    expanded
                        ? Icons.expand_less_rounded
                        : Icons.expand_more_rounded,
                    size: 16,
                    color: c.textTertiary,
                  ),
                ],
              ),
              const SizedBox(height: 8),
              ClipRRect(
                borderRadius: BorderRadius.circular(999),
                child: LinearProgressIndicator(
                  value: barRatio.clamp(0.02, 1.0),
                  minHeight: 5,
                  backgroundColor: c.border.withValues(alpha: 0.65),
                  valueColor: AlwaysStoppedAnimation<Color>(color),
                ),
              ),
              if (expanded) ...[
                const SizedBox(height: 10),
                Wrap(
                  spacing: 14,
                  runSpacing: 6,
                  children: [
                    _Kv('新增输入', formatTokens(metrics.inputTokens, empty: '0')),
                    _Kv('输出', formatTokens(metrics.outputTokens, empty: '0')),
                    if (metrics.reasoningTokens > 0)
                      _Kv('推理', formatTokens(metrics.reasoningTokens, empty: '0')),
                    _Kv('缓存命中', formatTokens(metrics.cacheHitTokens, empty: '0')),
                    _Kv('缓存写入', formatTokens(metrics.cacheWriteTokens, empty: '0')),
                    _Kv('命中率', formatPercent(metrics.cacheHitRate)),
                    _Kv('事件数', '${metrics.eventCount}'),
                    if (sessionMeta != null && sessionMeta!.durationSec > 0)
                      _Kv('耗时', formatDurationSeconds(sessionMeta!.durationSec)),
                    if (sessionMeta != null && sessionMeta!.turnCount > 0)
                      _Kv('轮次', '${sessionMeta!.turnCount}'),
                    if (sessionMeta != null && sessionMeta!.subagentCount > 0)
                      _Kv('子代理', '${sessionMeta!.subagentCount}'),
                  ],
                ),
                if (onOpenDetail != null || onDrillDown != null) ...[
                  const SizedBox(height: 8),
                  Align(
                    alignment: Alignment.centerRight,
                    child: TextButton.icon(
                      onPressed: onOpenDetail ?? onDrillDown,
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 4,
                        ),
                      ),
                      icon: Icon(
                        onOpenDetail != null
                            ? Icons.open_in_new_rounded
                            : Icons.filter_alt_outlined,
                        size: 13,
                      ),
                      label: Text(
                        onOpenDetail != null ? '查看会话详情' : '查看关联历史会话',
                        style: const TextStyle(fontSize: 11.5),
                      ),
                    ),
                  ),
                ],
                if (sessionMeta != null && sessionMeta!.cwd.trim().isNotEmpty) ...[
                  const SizedBox(height: 6),
                  Row(
                    children: [
                      Icon(
                        Icons.folder_outlined,
                        size: 12,
                        color: c.textTertiary,
                      ),
                      const SizedBox(width: 4),
                      Expanded(
                        child: Text(
                          sessionMeta!.cwd.trim(),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 10.5,
                            color: c.textTertiary,
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _Kv extends StatelessWidget {
  const _Kv(this.k, this.v);

  final String k;
  final String v;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          '$k ',
          style: TextStyle(fontSize: 11, color: c.textTertiary),
        ),
        Text(
          v,
          style: TextStyle(
            fontSize: 11,
            fontWeight: FontWeight.w700,
            color: c.textPrimary,
            fontFeatures: kTabularFigures,
          ),
        ),
      ],
    );
  }
}
