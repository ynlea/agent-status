import 'package:flutter/material.dart';

import '../../../domain/formatters.dart';
import '../../../domain/models.dart';
import '../../../theme/qingya_theme.dart';
import '../../shell/responsive_layout.dart';
import '../common/agent_icon.dart';
import '../common/model_icon.dart';

/// 方案 A（Vercel Analytics 风格）全宽水平占比条形排行表：
/// 去掉卡片套卡片与重复环图，每行用 1px 细底线分隔 + 轻量背景进度底槽 + 右对齐等宽数据列。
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
      return (agentDisplayName(key), key);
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
      return (shortPath, path == '未知项目' ? host : '$host · $path');
    }
    return (key, null);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final wide = isWideLayout(context);
    if (widget.groups.isEmpty) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 28),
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
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (wide)
          Container(
            padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
            decoration: BoxDecoration(
              border: Border(bottom: BorderSide(color: c.border)),
            ),
            child: Row(
              children: [
                SizedBox(
                  width: 28,
                  child: Text(
                    '#',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w500,
                      color: c.textTertiary,
                    ),
                  ),
                ),
                Expanded(
                  child: Text(
                    switch (widget.groupBy) {
                      'model' => '模型',
                      'agent' => '代理渠道',
                      'machine' => '设备',
                      'project' => '项目目录',
                      'session' => '会话',
                      _ => '名称',
                    },
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w500,
                      color: c.textTertiary,
                    ),
                  ),
                ),
                SizedBox(
                  width: 92,
                  child: Text(
                    '真实用量',
                    textAlign: TextAlign.right,
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w500,
                      color: c.textTertiary,
                    ),
                  ),
                ),
                SizedBox(
                  width: 62,
                  child: Text(
                    '占比',
                    textAlign: TextAlign.right,
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w500,
                      color: c.textTertiary,
                    ),
                  ),
                ),
                SizedBox(
                  width: 82,
                  child: Text(
                    '估算费用',
                    textAlign: TextAlign.right,
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w500,
                      color: c.textTertiary,
                    ),
                  ),
                ),
                SizedBox(
                  width: 68,
                  child: Text(
                    '命中率',
                    textAlign: TextAlign.right,
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w500,
                      color: c.textTertiary,
                    ),
                  ),
                ),
                const SizedBox(width: 44),
              ],
            ),
          ),
        for (var i = 0; i < list.length; i++) ...[
          if (i > 0) Divider(height: 1, color: c.divider),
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
              final String? rowAgent = widget.groupBy == 'agent'
                  ? item.key
                  : (widget.groupBy == 'session' &&
                          item.sessionMeta != null &&
                          item.sessionMeta!.agent.isNotEmpty)
                      ? item.sessionMeta!.agent
                      : null;
              final String? rowModel =
                  widget.groupBy == 'model' ? item.key : null;
              return _VercelRankedRow(
                rank: i + 1,
                wide: wide,
                color: rowColor,
                agentSlug: rowAgent,
                modelName: rowModel,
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

class _VercelRankedRow extends StatefulWidget {
  const _VercelRankedRow({
    required this.rank,
    required this.wide,
    required this.color,
    this.agentSlug,
    this.modelName,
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
  final bool wide;
  final Color color;
  final String? agentSlug;
  final String? modelName;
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
  State<_VercelRankedRow> createState() => _VercelRankedRowState();
}

class _VercelRankedRowState extends State<_VercelRankedRow> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final ratio = widget.barRatio.clamp(0.015, 1.0);
    final action = widget.onOpenDetail ?? widget.onDrillDown;

    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          InkWell(
            onTap: widget.onToggle,
            hoverColor: Colors.transparent,
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 110),
              color: _hovered
                  ? c.surfaceSubtle.withValues(alpha: 0.72)
                  : Colors.transparent,
              padding: EdgeInsets.symmetric(
                horizontal: widget.wide ? 8 : 4,
                vertical: widget.wide ? 9 : 10,
              ),
              child: widget.wide
                  ? _buildDesktopRow(c, ratio, action)
                  : _buildMobileRow(c, ratio, action),
            ),
          ),
          if (widget.expanded)
            Container(
              color: c.surfaceSubtle.withValues(alpha: 0.45),
              padding: EdgeInsets.fromLTRB(
                widget.wide ? 36 : 12,
                8,
                widget.wide ? 12 : 10,
                10,
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Wrap(
                    spacing: 16,
                    runSpacing: 6,
                    children: [
                      _Kv(
                        '新增输入',
                        formatTokens(widget.metrics.inputTokens, empty: '0'),
                      ),
                      _Kv(
                        '输出',
                        formatTokens(widget.metrics.outputTokens, empty: '0'),
                      ),
                      if (widget.metrics.reasoningTokens > 0)
                        _Kv(
                          '推理',
                          formatTokens(
                            widget.metrics.reasoningTokens,
                            empty: '0',
                          ),
                        ),
                      _Kv(
                        '缓存命中',
                        formatTokens(widget.metrics.cacheHitTokens, empty: '0'),
                      ),
                      _Kv(
                        '缓存写入',
                        formatTokens(
                          widget.metrics.cacheWriteTokens,
                          empty: '0',
                        ),
                      ),
                      _Kv('事件数', '${widget.metrics.eventCount}'),
                      if (widget.sessionMeta != null &&
                          widget.sessionMeta!.durationSec > 0)
                        _Kv(
                          '耗时',
                          formatDurationSeconds(
                            widget.sessionMeta!.durationSec,
                          ),
                        ),
                      if (widget.sessionMeta != null &&
                          widget.sessionMeta!.turnCount > 0)
                        _Kv('轮次', '${widget.sessionMeta!.turnCount}'),
                      if (widget.sessionMeta != null &&
                          widget.sessionMeta!.subagentCount > 0)
                        _Kv('子代理', '${widget.sessionMeta!.subagentCount}'),
                    ],
                  ),
                  if (widget.sessionMeta != null &&
                      widget.sessionMeta!.cwd.trim().isNotEmpty) ...[
                    const SizedBox(height: 6),
                    Text(
                      widget.sessionMeta!.cwd.trim(),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11,
                        fontFamily: 'monospace',
                        color: c.textTertiary,
                      ),
                    ),
                  ],
                  if (action != null) ...[
                    const SizedBox(height: 6),
                    Align(
                      alignment: Alignment.centerRight,
                      child: TextButton.icon(
                        onPressed: action,
                        style: TextButton.styleFrom(
                          foregroundColor: c.textPrimary,
                          visualDensity: VisualDensity.compact,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 4,
                          ),
                        ),
                        icon: Icon(
                          widget.onOpenDetail != null
                              ? Icons.open_in_new_rounded
                              : Icons.arrow_outward_rounded,
                          size: 13,
                        ),
                        label: Text(
                          widget.onOpenDetail != null
                              ? '打开会话详情'
                              : '查看关联历史会话',
                          style: const TextStyle(fontSize: 11.5),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildDesktopRow(
    QingyaPalette c,
    double ratio,
    VoidCallback? action,
  ) {
    return Row(
      children: [
        SizedBox(
          width: 28,
          child: Text(
            '${widget.rank}',
            style: TextStyle(
              fontSize: 11.5,
              fontWeight: FontWeight.w500,
              color: c.textTertiary,
              fontFeatures: kTabularFigures,
            ),
          ),
        ),
        // 名称 + 内嵌背景占比底槽（Vercel Analytics 风格）
        Expanded(
          child: LayoutBuilder(
            builder: (context, constraints) {
              final barW = (constraints.maxWidth * ratio).clamp(6.0, constraints.maxWidth);
              return Stack(
                alignment: Alignment.centerLeft,
                children: [
                  Container(
                    width: barW,
                    height: 34,
                    decoration: BoxDecoration(
                      color: widget.color.withValues(
                        alpha: c.isDark ? 0.16 : 0.10,
                      ),
                      borderRadius: BorderRadius.circular(QingyaRadius.sm),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    child: Row(
                      children: [
                        if (widget.agentSlug != null) ...[
                          AgentIcon(agent: widget.agentSlug!, size: 15),
                          const SizedBox(width: 7),
                        ] else if (widget.modelName != null) ...[
                          ModelIcon(
                            model: widget.modelName!,
                            size: 15,
                            fallbackColor: widget.color,
                          ),
                          const SizedBox(width: 7),
                        ],
                        Flexible(
                          child: Text(
                            widget.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                              color: c.textPrimary,
                            ),
                          ),
                        ),
                        if (widget.subtitle != null &&
                            widget.subtitle!.isNotEmpty) ...[
                          const SizedBox(width: 8),
                          Flexible(
                            child: Text(
                              widget.subtitle!,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 11,
                                color: c.textTertiary,
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
              );
            },
          ),
        ),
        const SizedBox(width: 12),
        SizedBox(
          width: 92,
          child: Text(
            formatTokens(widget.metrics.realUsage, empty: '0'),
            textAlign: TextAlign.right,
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w600,
              color: c.textPrimary,
              fontFeatures: kTabularFigures,
            ),
          ),
        ),
        SizedBox(
          width: 62,
          child: Text(
            '${(widget.share * 100).toStringAsFixed(1)}%',
            textAlign: TextAlign.right,
            style: TextStyle(
              fontSize: 12,
              color: c.textSecondary,
              fontFeatures: kTabularFigures,
            ),
          ),
        ),
        SizedBox(
          width: 82,
          child: Text(
            formatUsd(
              widget.metrics.estimatedCostUsd,
              priced: widget.metrics.priced,
            ),
            textAlign: TextAlign.right,
            style: TextStyle(
              fontSize: 12.5,
              color: c.textSecondary,
              fontFeatures: kTabularFigures,
            ),
          ),
        ),
        SizedBox(
          width: 68,
          child: Text(
            formatPercent(widget.metrics.cacheHitRate),
            textAlign: TextAlign.right,
            style: TextStyle(
              fontSize: 12,
              color: c.textTertiary,
              fontFeatures: kTabularFigures,
            ),
          ),
        ),
        SizedBox(
          width: 44,
          child: Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              if (action != null)
                Tooltip(
                  message:
                      widget.onOpenDetail != null ? '查看会话详情' : '筛选关联历史会话',
                  child: InkWell(
                    borderRadius: BorderRadius.circular(5),
                    onTap: action,
                    child: Padding(
                      padding: const EdgeInsets.all(4),
                      child: Icon(
                        Icons.arrow_outward_rounded,
                        size: 14,
                        color: _hovered ? c.textPrimary : c.textTertiary,
                      ),
                    ),
                  ),
                ),
              Icon(
                widget.expanded
                    ? Icons.expand_less_rounded
                    : Icons.expand_more_rounded,
                size: 15,
                color: c.textTertiary,
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildMobileRow(
    QingyaPalette c,
    double ratio,
    VoidCallback? action,
  ) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            if (widget.agentSlug != null)
              AgentIcon(agent: widget.agentSlug!, size: 15)
            else if (widget.modelName != null)
              ModelIcon(
                model: widget.modelName!,
                size: 15,
                fallbackColor: widget.color,
              )
            else
              Container(
                width: 7,
                height: 7,
                decoration: BoxDecoration(
                  color: widget.color,
                  shape: BoxShape.circle,
                ),
              ),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    widget.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: c.textPrimary,
                    ),
                  ),
                  if (widget.subtitle != null && widget.subtitle!.isNotEmpty)
                    Text(
                      widget.subtitle!,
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
                  formatTokens(widget.metrics.realUsage, empty: '0'),
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                    color: c.textPrimary,
                    fontFeatures: kTabularFigures,
                  ),
                ),
                Text(
                  '${(widget.share * 100).toStringAsFixed(1)}% · ${formatUsd(widget.metrics.estimatedCostUsd, priced: widget.metrics.priced)}',
                  style: TextStyle(
                    fontSize: 10.5,
                    color: c.textSecondary,
                    fontFeatures: kTabularFigures,
                  ),
                ),
              ],
            ),
          ],
        ),
        const SizedBox(height: 6),
        ClipRRect(
          borderRadius: BorderRadius.circular(2),
          child: LinearProgressIndicator(
            value: ratio,
            minHeight: 3,
            backgroundColor: c.surfaceSubtle,
            valueColor: AlwaysStoppedAnimation<Color>(widget.color),
          ),
        ),
      ],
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
            fontWeight: FontWeight.w600,
            color: c.textPrimary,
            fontFeatures: kTabularFigures,
          ),
        ),
      ],
    );
  }
}
