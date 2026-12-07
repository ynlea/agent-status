import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../../domain/formatters.dart';
import '../../../domain/models.dart';
import '../../../theme/qingya_theme.dart';
import '../common/dashboard_card.dart';

/// 单会话上下文窗口语义构成卡：
/// - 顶部展示当前占用 / 窗口上限与占用百分比，以及数据口径徽章（原生实报 / 原生+估算 / 估算校准）
/// - 中部展示按占比绘制的多段彩色堆叠条（未用空间以浅底色留白），悬停或点击高亮对应分类
/// - 下方双列网格展示非零语义分类，按词元从大到小排序，自动隐藏 0 值项
class ContextWindowBreakdownCard extends StatefulWidget {
  const ContextWindowBreakdownCard({
    super.key,
    required this.breakdown,
  });

  final SessionContextBreakdown breakdown;

  @override
  State<ContextWindowBreakdownCard> createState() =>
      _ContextWindowBreakdownCardState();
}

class _ContextSegment {
  const _ContextSegment({
    required this.keyName,
    required this.label,
    required this.tokens,
    required this.color,
  });

  final String keyName;
  final String label;
  final int tokens;
  final Color color;
}

class _ContextWindowBreakdownCardState
    extends State<ContextWindowBreakdownCard> {
  int _active = -1;

  void _toggle(int idx) {
    setState(() => _active = _active == idx ? -1 : idx);
  }

  List<_ContextSegment> _buildSegments(QingyaPalette c) {
    final b = widget.breakdown;
    final dark = c.isDark;
    final raw = <_ContextSegment>[
      if (b.toolResults > 0)
        _ContextSegment(
          keyName: 'tool_results',
          label: '工具结果',
          tokens: b.toolResults,
          color: dark ? const Color(0xFF34D399) : const Color(0xFF10B981),
        ),
      if (b.assistantReplies > 0)
        _ContextSegment(
          keyName: 'assistant_replies',
          label: '模型回复',
          tokens: b.assistantReplies,
          color: dark ? const Color(0xFF7FA1C3) : const Color(0xFF5B82B8),
        ),
      if (b.subagentNotices > 0)
        _ContextSegment(
          keyName: 'subagent_notices',
          label: '子代理通知',
          tokens: b.subagentNotices,
          color: dark ? const Color(0xFFC084FC) : const Color(0xFF9333EA),
        ),
      if (b.systemTools > 0)
        _ContextSegment(
          keyName: 'system_tools',
          label: '系统工具',
          tokens: b.systemTools,
          color: dark ? const Color(0xFFFB923C) : const Color(0xFFEA580C),
        ),
      if (b.userRules > 0)
        _ContextSegment(
          keyName: 'user_rules',
          label: '用户规则',
          tokens: b.userRules,
          color: dark ? const Color(0xFFF87171) : const Color(0xFFE11D48),
        ),
      if (b.systemPrompt > 0)
        _ContextSegment(
          keyName: 'system_prompt',
          label: '系统提示词',
          tokens: b.systemPrompt,
          color: dark ? const Color(0xFF94A3B8) : const Color(0xFF64748B),
        ),
      if (b.compactionSummary > 0)
        _ContextSegment(
          keyName: 'compaction_summary',
          label: '压缩摘要',
          tokens: b.compactionSummary,
          color: dark ? const Color(0xFFFBBF24) : const Color(0xFFD97706),
        ),
      if (b.skills > 0)
        _ContextSegment(
          keyName: 'skills',
          label: 'Skill',
          tokens: b.skills,
          color: dark ? const Color(0xFF4ADE80) : const Color(0xFF16A34A),
        ),
      if (b.mcpTools > 0)
        _ContextSegment(
          keyName: 'mcp_tools',
          label: 'MCP 工具',
          tokens: b.mcpTools,
          color: dark ? const Color(0xFFF472B6) : const Color(0xFFDB2777),
        ),
      if (b.userMessages > 0)
        _ContextSegment(
          keyName: 'user_messages',
          label: '用户消息',
          tokens: b.userMessages,
          color: dark ? const Color(0xFF818CF8) : const Color(0xFF4F46E5),
        ),
      if (b.systemOverhead > 0)
        _ContextSegment(
          keyName: 'system_overhead',
          label: '系统固定开销',
          tokens: b.systemOverhead,
          color: dark ? const Color(0xFF64748B) : const Color(0xFF475569),
        ),
    ];
    raw.sort((a, b) => b.tokens.compareTo(a.tokens));
    return raw;
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final b = widget.breakdown;
    final segments = _buildSegments(c);
    if (segments.isEmpty) {
      return const SizedBox.shrink();
    }

    final used = b.contextUsed > 0 ? b.contextUsed : b.totalBuckets;
    final limit = b.displayLimit;
    final ratio = b.usedRatio;
    final ratioColor = ratio == null
        ? c.textPrimary
        : ratio >= 0.85
            ? c.confirm
            : ratio >= 0.70
                ? c.working
                : c.textPrimary;

    final barTotal = math.max(
      1,
      limit > used ? limit : math.max(used, b.totalBuckets),
    );
    final freeTokens = limit > used ? limit - used : 0;

    return DashboardCard(
      title: '上下文窗口',
      trailing: Wrap(
        spacing: 8,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
            decoration: BoxDecoration(
              color: b.source == 'exact'
                  ? c.doneSoft
                  : c.surfaceSubtle,
              borderRadius: BorderRadius.circular(QingyaRadius.xs),
            ),
            child: Text(
              b.sourceLabel,
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w500,
                color: b.source == 'exact' ? c.done : c.textTertiary,
              ),
            ),
          ),
          Text(
            limit > 0
                ? '${formatTokens(used, empty: '0')} / ${formatTokens(limit, empty: '0')} (${formatPercent(ratio)})'
                : formatTokens(used, empty: '0'),
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w600,
              color: ratioColor,
              fontFeatures: kTabularFigures,
            ),
          ),
        ],
      ),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final twoCol = constraints.maxWidth >= 300;
          final totalShareBase = math.max(1, b.totalBuckets);
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // 顶部多段堆叠进度条（剩余窗口容量以浅底色呈现）
              ClipRRect(
                borderRadius: BorderRadius.circular(QingyaRadius.pill),
                child: Container(
                  height: 10,
                  color: c.surfaceSubtle,
                  child: Row(
                    children: [
                      for (var i = 0; i < segments.length; i++)
                        Expanded(
                          flex: ((segments[i].tokens / barTotal) * 1000)
                              .round()
                              .clamp(8, 1000),
                          child: MouseRegion(
                            cursor: SystemMouseCursors.click,
                            onEnter: (_) => setState(() => _active = i),
                            onExit: (_) => setState(() => _active = -1),
                            child: GestureDetector(
                              behavior: HitTestBehavior.opaque,
                              onTap: () => _toggle(i),
                              child: Tooltip(
                                message:
                                    '${segments[i].label}: ${formatTokens(segments[i].tokens, empty: '0')} (${(segments[i].tokens / totalShareBase * 100).toStringAsFixed(1)}%)',
                                child: AnimatedOpacity(
                                  duration: const Duration(milliseconds: 140),
                                  opacity: _active == -1 || _active == i
                                      ? 1.0
                                      : 0.32,
                                  child: Container(
                                    margin: const EdgeInsets.only(right: 1.5),
                                    decoration: BoxDecoration(
                                      color: segments[i].color,
                                      borderRadius: BorderRadius.circular(
                                        QingyaRadius.xs,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      if (freeTokens > 0)
                        Expanded(
                          flex: ((freeTokens / barTotal) * 1000)
                              .round()
                              .clamp(1, 1000),
                          child: const SizedBox.expand(),
                        ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 14),
              if (twoCol)
                _buildTwoColumnGrid(segments, totalShareBase)
              else
                Column(
                  children: [
                    for (var i = 0; i < segments.length; i++) ...[
                      if (i > 0) const SizedBox(height: 8),
                      _ContextBucketRow(
                        segment: segments[i],
                        sharePct: segments[i].tokens / totalShareBase * 100,
                        dimmed: _active != -1 && _active != i,
                        active: _active == i,
                        onHover: (inside) =>
                            setState(() => _active = inside ? i : -1),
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

  Widget _buildTwoColumnGrid(
    List<_ContextSegment> segments,
    int totalShareBase,
  ) {
    final rows = (segments.length + 1) ~/ 2;
    return Column(
      children: [
        for (var r = 0; r < rows; r++) ...[
          if (r > 0) const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: _ContextBucketRow(
                  segment: segments[r * 2],
                  sharePct: segments[r * 2].tokens / totalShareBase * 100,
                  dimmed: _active != -1 && _active != r * 2,
                  active: _active == r * 2,
                  onHover: (inside) =>
                      setState(() => _active = inside ? r * 2 : -1),
                  onTap: () => _toggle(r * 2),
                ),
              ),
              const SizedBox(width: 20),
              Expanded(
                child: r * 2 + 1 < segments.length
                    ? _ContextBucketRow(
                        segment: segments[r * 2 + 1],
                        sharePct:
                            segments[r * 2 + 1].tokens / totalShareBase * 100,
                        dimmed: _active != -1 && _active != r * 2 + 1,
                        active: _active == r * 2 + 1,
                        onHover: (inside) => setState(
                          () => _active = inside ? r * 2 + 1 : -1,
                        ),
                        onTap: () => _toggle(r * 2 + 1),
                      )
                    : const SizedBox.shrink(),
              ),
            ],
          ),
        ],
      ],
    );
  }
}

class _ContextBucketRow extends StatelessWidget {
  const _ContextBucketRow({
    required this.segment,
    required this.sharePct,
    required this.dimmed,
    required this.active,
    required this.onHover,
    required this.onTap,
  });

  final _ContextSegment segment;
  final double sharePct;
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
          child: Row(
            children: [
              Container(
                width: 8,
                height: 8,
                decoration: BoxDecoration(
                  color: segment.color,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  segment.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: active ? FontWeight.w600 : FontWeight.w500,
                    color: active ? c.textPrimary : c.textSecondary,
                  ),
                ),
              ),
              const SizedBox(width: 6),
              if (active)
                Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: Text(
                    '${sharePct.toStringAsFixed(1)}%',
                    style: TextStyle(
                      fontSize: 11.5,
                      color: c.textTertiary,
                      fontFeatures: kTabularFigures,
                    ),
                  ),
                ),
              Text(
                formatTokens(segment.tokens, empty: '0'),
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  color: c.textPrimary,
                  fontFeatures: kTabularFigures,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
