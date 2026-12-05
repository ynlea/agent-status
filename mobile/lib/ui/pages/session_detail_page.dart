import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_markdown/flutter_markdown.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../data/repo/history_repository.dart';
import '../../data/repo/status_repository.dart';
import '../../data/repo/usage_events_repository.dart';
import '../../domain/formatters.dart';
import '../../domain/models.dart';
import '../../theme/qingya_theme.dart';
import '../shell/responsive_layout.dart';
import '../widgets/charts/activity_timeline_card.dart';
import '../widgets/charts/token_composition_bar.dart';
import '../widgets/charts/usage_trend_chart.dart';
import '../widgets/common/dashboard_card.dart';
import '../widgets/status_dot.dart';

/// 会话详情（手机全屏 / 桌面右侧抽屉嵌入）：
/// 顶部元信息 + 4 格会话指标 + 单会话用量趋势曲线 + Agent 输出正文 + 子会话树 + 状态流转记录。
class SessionDetailPage extends ConsumerWidget {
  const SessionDetailPage({
    super.key,
    required this.machineId,
    required this.agent,
    required this.sessionId,
    this.embedded = false,
  });

  final String machineId;
  final String agent;
  final String sessionId;
  final bool embedded;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.qingya;
    final snapshot = ref.watch(statusRepositoryProvider);

    Session? session;
    for (final s in snapshot.sessions) {
      if (s.machineId == machineId &&
          s.agent == agent &&
          s.sessionId == sessionId) {
        session = s;
        break;
      }
    }
    Machine? machine;
    for (final m in snapshot.machines) {
      if (m.machineId == machineId) {
        machine = m;
        break;
      }
    }

    final children = snapshot.sessions
        .where(
          (s) =>
              s.machineId == machineId &&
              s.agent == agent &&
              s.parentSessionId == sessionId,
        )
        .toList()
      ..sort((a, b) {
        final r = a.state.sortRank.compareTo(b.state.sortRank);
        if (r != 0) return r;
        return (b.updatedAt ?? DateTime(0))
            .compareTo(a.updatedAt ?? DateTime(0));
      });

    final usageKey = SessionUsageKey(
      machineId: machineId,
      agent: agent,
      sessionId: sessionId,
    );
    final sessionUsageAsync = ref.watch(sessionUsageProvider(usageKey));
    final sessionHistoryAsync = ref.watch(sessionHistoryProvider(usageKey));
    final usageData = sessionUsageAsync.valueOrNull;
    final historyEntries = sessionHistoryAsync.valueOrNull ?? const [];
    final meta = usageData?.meta;

    final title = (session != null && session.title.trim().isNotEmpty)
        ? session.title
        : ((meta != null && meta.title.trim().isNotEmpty)
            ? meta.title
            : sessionId);
    final path = (session != null && session.projectPath.trim().isNotEmpty)
        ? session.projectPath
        : (meta?.cwd.trim() ?? '');
    final body = session?.lastAssistantMessage.trim() ?? '';
    final machineLabel = (machine?.machineName.isNotEmpty == true)
        ? machine!.machineName
        : (session?.machineName?.isNotEmpty == true
            ? session!.machineName!
            : ((meta != null && meta.machineName.trim().isNotEmpty)
                ? meta.machineName
                : machineId));
    final online = machine?.online ?? false;
    final state = session?.state ?? SessionState.idle;
    final stateColor = session != null ? c.stateColor(state) : c.agentColor(agent);
    final isHistoricalOnly = session == null;

    final totalTokens = (usageData?.summary.realUsage ?? 0) > 0
        ? usageData!.summary.realUsage
        : (session?.realUsage ?? 0);
    final totalCost = usageData?.summary.estimatedCostUsd;
    final priced = usageData?.summary.priced ?? false;
    final eventCount = usageData?.summary.eventCount ?? 0;
    final durationLabel = session?.startedAt != null
        ? formatDurationShort(session!.startedAt)
        : formatDurationSeconds(meta?.durationSec ?? 0);
    final turnCount = meta?.turnCount ?? 0;
    final subagents = usageData?.subagents ?? const <SessionSubagentUsage>[];
    final models = usageData?.models ?? const <UsageBreakdownGroup>[];

    void openSiblingSession(String targetSid, {String? label}) {
      final resolvedAgent =
          (session?.agent ?? (meta?.agent.isNotEmpty == true ? meta!.agent : agent));
      final targetTitle =
          (label != null && label.trim().isNotEmpty) ? label.trim() : targetSid;
      if (embedded && isWideLayout(context)) {
        final stack = QingyaDrawerStack.maybeOf(context);
        if (stack != null) {
          stack.push(
            title: targetTitle,
            child: SessionDetailPage(
              machineId: machineId,
              agent: resolvedAgent,
              sessionId: targetSid,
              embedded: true,
            ),
          );
          return;
        }
        unawaited(
          showQingyaDetailDrawer(
            context,
            title: targetTitle,
            child: SessionDetailPage(
              machineId: machineId,
              agent: resolvedAgent,
              sessionId: targetSid,
              embedded: true,
            ),
          ),
        );
      } else {
        context.push(
          '/sessions/${Uri.encodeComponent(machineId)}/${Uri.encodeComponent(resolvedAgent)}/${Uri.encodeComponent(targetSid)}',
        );
      }
    }

    return Scaffold(
      backgroundColor: c.scaffold,
      body: SafeArea(
        child: Column(
          children: [
            // 顶部导航栏
            Container(
              padding: const EdgeInsets.fromLTRB(8, 8, 8, 8),
              decoration: BoxDecoration(
                color: c.card,
                border: Border(bottom: BorderSide(color: c.border)),
              ),
              child: Row(
                children: [
                  if (!embedded)
                    IconButton(
                      onPressed: () {
                        if (context.canPop()) {
                          context.pop();
                        } else {
                          context.go('/home');
                        }
                      },
                      visualDensity: VisualDensity.compact,
                      icon: Icon(
                        Icons.arrow_back_ios_new_rounded,
                        size: 17,
                        color: c.textPrimary,
                      ),
                    )
                  else
                    const SizedBox(width: 8),
                  Text(
                    '会话详情',
                    style: TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w700,
                      color: c.textPrimary,
                    ),
                  ),
                  const Spacer(),
                  if (!isHistoricalOnly) ...[
                    StateBadge(state: state, compact: true),
                    if (session?.isInferred == true) ...[
                      const SizedBox(width: 6),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 2.5,
                        ),
                        decoration: BoxDecoration(
                          color: c.surfaceSubtle,
                          borderRadius: BorderRadius.circular(6),
                          border: Border.all(color: c.border),
                        ),
                        child: Text(
                          '文件推断',
                          style: TextStyle(
                            fontSize: 10.5,
                            fontWeight: FontWeight.w600,
                            color: c.textSecondary,
                          ),
                        ),
                      ),
                    ],
                  ] else
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 7,
                        vertical: 3,
                      ),
                      decoration: BoxDecoration(
                        color: c.surfaceSubtle,
                        borderRadius: BorderRadius.circular(6),
                        border: Border.all(color: c.border),
                      ),
                      child: Text(
                        '纯统计 · 无对话正文',
                        style: TextStyle(
                          fontSize: 10.5,
                          fontWeight: FontWeight.w600,
                          color: c.textSecondary,
                        ),
                      ),
                    ),
                  const SizedBox(width: 6),
                  AgentBadge(agent: session?.agent ?? agent, compact: true),
                  if (eventCount > 0) ...[
                    const SizedBox(width: 4),
                    Tooltip(
                      message: '查看此会话的每次调用记录',
                      child: IconButton(
                        onPressed: () {
                          final targetAgent = session?.agent ??
                              (meta?.agent.isNotEmpty == true
                                  ? meta!.agent
                                  : agent);
                          if (embedded) {
                            final stack = QingyaDrawerStack.maybeOf(context);
                            if (stack != null) {
                              stack.closeAll();
                            } else {
                              Navigator.of(context).pop();
                            }
                          }
                          navigateToRequestRecords(
                            context,
                            ref,
                            range: UsageEventsRange.all,
                            machineId: machineId,
                            agent: targetAgent,
                            sessionId: sessionId,
                            sessionLabel: title,
                          );
                        },
                        visualDensity: VisualDensity.compact,
                        icon: Icon(
                          Icons.receipt_long_outlined,
                          size: 17,
                          color: c.textSecondary,
                        ),
                      ),
                    ),
                  ],
                  if (embedded) ...[
                    const SizedBox(width: 6),
                    IconButton(
                      tooltip: '关闭',
                      onPressed: () {
                        final stack = QingyaDrawerStack.maybeOf(context);
                        if (stack != null) {
                          stack.closeAll();
                        } else {
                          Navigator.of(context).pop();
                        }
                      },
                      visualDensity: VisualDensity.compact,
                      icon: Icon(
                        Icons.close_rounded,
                        size: 18,
                        color: c.textSecondary,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            Expanded(
              child: ListView(
                physics: const BouncingScrollPhysics(),
                padding: const EdgeInsets.fromLTRB(16, 14, 16, 32),
                children: [
                  // 标题与路径元信息卡
                  Container(
                    decoration: BoxDecoration(
                      color: c.card,
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(color: c.border),
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Container(height: 3, color: stateColor),
                        Padding(
                          padding: const EdgeInsets.all(15),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                title,
                                style: TextStyle(
                                  fontSize: 16.5,
                                  fontWeight: FontWeight.w700,
                                  color: c.textPrimary,
                                  height: 1.35,
                                ),
                              ),
                              if (state == SessionState.confirm &&
                                  (session?.attentionReason ?? '')
                                      .trim()
                                      .isNotEmpty) ...[
                                const SizedBox(height: 8),
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 10,
                                    vertical: 6,
                                  ),
                                  decoration: BoxDecoration(
                                    color: c.confirmSoft,
                                    borderRadius: BorderRadius.circular(8),
                                    border: Border.all(
                                      color: c.confirm.withValues(alpha: 0.35),
                                    ),
                                  ),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(
                                        Icons.notification_important_rounded,
                                        size: 14,
                                        color: c.confirm,
                                      ),
                                      const SizedBox(width: 6),
                                      Text(
                                        '待确认原因：${session!.attentionReason.trim()}',
                                        style: TextStyle(
                                          fontSize: 12,
                                          fontWeight: FontWeight.w600,
                                          color: c.confirm,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                              const SizedBox(height: 10),
                              _MetaLine(
                                icon: Icons.computer_rounded,
                                child: Row(
                                  children: [
                                    OnlineDot(online: online, size: 7),
                                    const SizedBox(width: 6),
                                    Expanded(
                                      child: Text(
                                        [
                                          machineLabel,
                                          online ? '在线' : '离线',
                                          formatRelativeTime(
                                            session?.updatedAt ?? meta?.lastAt,
                                            empty: '',
                                          ),
                                          if (turnCount > 0) '$turnCount 轮',
                                          if (subagents.isNotEmpty)
                                            '+${subagents.length} 子代理',
                                          if ((session?.source ?? '').isNotEmpty)
                                            session!.source,
                                        ]
                                            .where((e) => e.trim().isNotEmpty)
                                            .join(' · '),
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 12,
                                          color: c.textSecondary,
                                          fontFeatures: kTabularFigures,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              if (path.isNotEmpty) ...[
                                const SizedBox(height: 6),
                                _MetaLine(
                                  icon: Icons.folder_outlined,
                                  child: Text(
                                    path,
                                    style: TextStyle(
                                      fontSize: 12,
                                      color: c.textPrimary,
                                      height: 1.35,
                                    ),
                                  ),
                                ),
                              ],
                              if (meta != null &&
                                  meta.firstAt != null &&
                                  meta.lastAt != null) ...[
                                const SizedBox(height: 6),
                                _MetaLine(
                                  icon: Icons.schedule_rounded,
                                  child: Text(
                                    '${_formatSessionStamp(meta.firstAt!)} — ${_formatSessionStamp(meta.lastAt!)}',
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      color: c.textSecondary,
                                      fontFeatures: kTabularFigures,
                                    ),
                                  ),
                                ),
                              ],
                              if (meta != null &&
                                  meta.parentSessionId.isNotEmpty) ...[
                                const SizedBox(height: 8),
                                InkWell(
                                  borderRadius: BorderRadius.circular(8),
                                  onTap: () => openSiblingSession(
                                    meta.parentSessionId,
                                    label: '所属主会话',
                                  ),
                                  child: Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 9,
                                      vertical: 5,
                                    ),
                                    decoration: BoxDecoration(
                                      color: c.primarySoft,
                                      borderRadius: BorderRadius.circular(8),
                                    ),
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Icon(
                                          Icons.subdirectory_arrow_left_rounded,
                                          size: 13,
                                          color: c.primary,
                                        ),
                                        const SizedBox(width: 5),
                                        Text(
                                          '当前为子代理 · 查看所属主会话',
                                          style: TextStyle(
                                            fontSize: 11.5,
                                            fontWeight: FontWeight.w600,
                                            color: c.primary,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 12),
                  // 会话 4 格指标条（等高拉伸对齐）
                  IntrinsicHeight(
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Expanded(
                          child: _MiniMetric(
                            label: '持续时长',
                            value: durationLabel,
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: _MiniMetric(
                            label: '本会话消耗',
                            value: formatTokens(totalTokens),
                            accent: c.primary,
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: _MiniMetric(
                            label: '估算费用',
                            value: totalCost == null
                                ? '—'
                                : formatUsd(totalCost, priced: priced),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: _MiniMetric(
                            label: turnCount > 0 ? '轮次 / 调用' : '事件数',
                            value: turnCount > 0
                                ? '$turnCount / $eventCount'
                                : (eventCount > 0 ? '$eventCount' : '—'),
                          ),
                        ),
                      ],
                    ),
                  ),
                  // 令牌构成与缓存命中率
                  if (usageData != null && usageData.summary.eventCount > 0) ...[
                    const SizedBox(height: 12),
                    TokenCompositionCard(metrics: usageData.summary),
                  ],
                  // 单会话用量趋势曲线（有数据时展示）
                  if (usageData != null && usageData.series.isNotEmpty) ...[
                    const SizedBox(height: 12),
                    DashboardCard(
                      title: '会话消耗曲线',
                      subtitle: usageData.models.isNotEmpty
                          ? '按 ${usageData.bucketMinutes} 分钟分桶 · 命中率 ${formatPercent(usageData.summary.cacheHitRate)}'
                          : '按 ${usageData.bucketMinutes} 分钟分桶',
                      padding: const EdgeInsets.all(14),
                      child: MiniTrendChart(
                        labels: [
                          for (final pt in usageData.series) pt.bucket,
                        ],
                        values: [
                          for (final pt in usageData.series)
                            pt.metrics.realUsage.toDouble(),
                        ],
                        valueFormatter: (v) =>
                            formatTokens(v.round(), empty: '0'),
                        color: c.agentColor(agent),
                        height: 112,
                      ),
                    ),
                  ],
                  // 模型消耗拆解
                  if (models.isNotEmpty) ...[
                    const SizedBox(height: 12),
                    DashboardCard(
                      title: '模型拆解（${models.length}）',
                      subtitle: '本会话各模型用量、缓存命中与费用',
                      padding: const EdgeInsets.all(14),
                      child: Column(
                        children: [
                          for (var i = 0; i < models.length; i++) ...[
                            if (i > 0) Divider(height: 14, color: c.divider),
                            _ModelBreakdownTile(
                              group: models[i],
                              totalUsage: totalTokens,
                              color: c.chartSeries[i % c.chartSeries.length],
                            ),
                          ],
                        ],
                      ),
                    ),
                  ],
                  // 子代理消耗拆解（支持点进单个子代理）
                  if (subagents.isNotEmpty) ...[
                    const SizedBox(height: 12),
                    DashboardCard(
                      title: '子代理消耗拆解（${subagents.length}）',
                      subtitle: '已归并至本主会话 · 点击查看单个子代理详情',
                      padding: const EdgeInsets.all(14),
                      child: Column(
                        children: [
                          for (var i = 0; i < subagents.length; i++) ...[
                            if (i > 0) const SizedBox(height: 8),
                            _SubagentUsageTile(
                              sub: subagents[i],
                              totalUsage: totalTokens,
                              accent: c.agentColor(agent),
                              onTap: () => openSiblingSession(
                                subagents[i].sessionId,
                                label: subagents[i].title.isNotEmpty
                                    ? subagents[i].title
                                    : subagents[i].sessionId,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ],
                  // 仅在实时会话或确实存在正文时展示“代理最后输出”（纯统计历史会话不显示空占位）
                  if (!isHistoricalOnly || body.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  // Agent 最后输出正文
                  DashboardCard(
                    title: '代理最后输出',
                    trailing: body.isEmpty
                        ? null
                        : IconButton(
                            tooltip: '复制正文',
                            visualDensity: VisualDensity.compact,
                            onPressed: () {
                              Clipboard.setData(ClipboardData(text: body));
                              ScaffoldMessenger.of(context).showSnackBar(
                                const SnackBar(content: Text('已复制输出内容')),
                              );
                            },
                            icon: Icon(
                              Icons.copy_rounded,
                              size: 15,
                              color: c.textSecondary,
                            ),
                          ),
                    child: body.isEmpty
                        ? Padding(
                            padding: const EdgeInsets.symmetric(vertical: 22),
                            child: Center(
                              child: Text(
                                '暂无代理输出内容',
                                style: TextStyle(
                                  fontSize: 12.5,
                                  color: c.textTertiary,
                                ),
                              ),
                            ),
                          )
                        : MarkdownBody(
                            data: body,
                            selectable: true,
                            softLineBreak: true,
                            styleSheet: MarkdownStyleSheet(
                              p: TextStyle(
                                fontSize: 13.5,
                                height: 1.55,
                                color: c.textPrimary,
                              ),
                              h1: TextStyle(
                                fontSize: 18,
                                fontWeight: FontWeight.w700,
                                color: c.textPrimary,
                              ),
                              h2: TextStyle(
                                fontSize: 16,
                                fontWeight: FontWeight.w700,
                                color: c.textPrimary,
                              ),
                              h3: TextStyle(
                                fontSize: 14.5,
                                fontWeight: FontWeight.w700,
                                color: c.textPrimary,
                              ),
                              strong: TextStyle(
                                fontWeight: FontWeight.w700,
                                color: c.textPrimary,
                              ),
                              code: TextStyle(
                                fontSize: 12.5,
                                fontFamily: 'monospace',
                                color: c.primaryDark,
                                backgroundColor: c.primarySoft,
                              ),
                              codeblockDecoration: BoxDecoration(
                                color: c.surfaceSubtle,
                                borderRadius: BorderRadius.circular(10),
                                border: Border.all(color: c.border),
                              ),
                              codeblockPadding: const EdgeInsets.all(12),
                              blockquote: TextStyle(
                                fontSize: 13,
                                height: 1.5,
                                color: c.textSecondary,
                              ),
                              blockquoteDecoration: BoxDecoration(
                                border: Border(
                                  left: BorderSide(
                                    color: c.primary,
                                    width: 3,
                                  ),
                                ),
                              ),
                              blockquotePadding:
                                  const EdgeInsets.fromLTRB(12, 4, 0, 4),
                              listBullet: TextStyle(
                                fontSize: 13.5,
                                color: c.textPrimary,
                              ),
                              a: TextStyle(
                                color: c.primary,
                                decoration: TextDecoration.underline,
                              ),
                              horizontalRuleDecoration: BoxDecoration(
                                border: Border(
                                  top: BorderSide(color: c.divider, width: 1),
                                ),
                              ),
                            ),
                          ),
                  ),
                  ],
                  // 主子会话层级树
                  if (children.isNotEmpty) ...[
                    const SizedBox(height: 12),
                    DashboardCard(
                      title: '子会话层级（${children.length}）',
                      subtitle: '当前主会话派生的子任务',
                      child: Column(
                        children: [
                          for (var i = 0; i < children.length; i++)
                            _SubagentTreeRow(
                              child: children[i],
                              isLast: i == children.length - 1,
                            ),
                        ],
                      ),
                    ),
                  ],
                  // 本会话状态流转时间线
                  if (historyEntries.isNotEmpty) ...[
                    const SizedBox(height: 12),
                    ActivityTimelineCard(
                      title: '状态流转记录',
                      subtitle: '最近 ${historyEntries.length} 次状态变化',
                      entries: historyEntries,
                      maxItems: 10,
                      compact: true,
                    ),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

String _formatSessionStamp(DateTime t) {
  final l = t.toLocal();
  final mm = l.month.toString().padLeft(2, '0');
  final dd = l.day.toString().padLeft(2, '0');
  final hh = l.hour.toString().padLeft(2, '0');
  final mi = l.minute.toString().padLeft(2, '0');
  return '$mm-$dd $hh:$mi';
}

class _ModelBreakdownTile extends StatelessWidget {
  const _ModelBreakdownTile({
    required this.group,
    required this.totalUsage,
    required this.color,
  });

  final UsageBreakdownGroup group;
  final int totalUsage;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final m = group.metrics;
    final share = totalUsage > 0 ? m.realUsage / totalUsage : 0.0;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Container(
              width: 8,
              height: 8,
              decoration: BoxDecoration(color: color, shape: BoxShape.circle),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                group.key,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w700,
                  color: c.textPrimary,
                ),
              ),
            ),
            const SizedBox(width: 8),
            Text(
              '${formatTokens(m.realUsage, empty: '0')} · ${formatUsd(m.estimatedCostUsd, priced: m.priced)}',
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w700,
                color: c.textPrimary,
                fontFeatures: kTabularFigures,
              ),
            ),
          ],
        ),
        const SizedBox(height: 4),
        Row(
          children: [
            const SizedBox(width: 16),
            Expanded(
              child: Text(
                '入 ${formatTokens(m.inputTokens, empty: '0')} · 出 ${formatTokens(m.outputTotal, empty: '0')} · 命中 ${formatPercent(m.cacheHitRate)} · ${m.eventCount} 次',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11,
                  color: c.textTertiary,
                  fontFeatures: kTabularFigures,
                ),
              ),
            ),
            Text(
              '${(share * 100).toStringAsFixed(1)}%',
              style: TextStyle(
                fontSize: 11,
                color: c.textSecondary,
                fontFeatures: kTabularFigures,
              ),
            ),
          ],
        ),
      ],
    );
  }
}

class _SubagentUsageTile extends StatelessWidget {
  const _SubagentUsageTile({
    required this.sub,
    required this.totalUsage,
    required this.accent,
    required this.onTap,
  });

  final SessionSubagentUsage sub;
  final int totalUsage;
  final Color accent;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final m = sub.metrics;
    final share = totalUsage > 0 ? m.realUsage / totalUsage : 0.0;
    final label = sub.title.trim().isNotEmpty ? sub.title.trim() : sub.sessionId;
    return Material(
      color: c.surfaceSubtle.withValues(alpha: c.isDark ? 0.55 : 0.45),
      borderRadius: BorderRadius.circular(10),
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 9, 10, 9),
          child: Row(
            children: [
              Container(
                width: 3,
                height: 32,
                decoration: BoxDecoration(
                  color: accent,
                  borderRadius: BorderRadius.circular(999),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w700,
                        color: c.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      [
                        if (sub.models.isNotEmpty) sub.models.first,
                        if (sub.durationSec > 0)
                          formatDurationSeconds(sub.durationSec),
                        if (sub.turnCount > 0) '${sub.turnCount} 轮',
                        '占比 ${(share * 100).toStringAsFixed(1)}%',
                      ].join(' · '),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11,
                        color: c.textTertiary,
                        fontFeatures: kTabularFigures,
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
                    formatTokens(m.realUsage, empty: '0'),
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w800,
                      color: c.textPrimary,
                      fontFeatures: kTabularFigures,
                    ),
                  ),
                  Text(
                    formatUsd(m.estimatedCostUsd, priced: m.priced),
                    style: TextStyle(
                      fontSize: 11,
                      color: c.textSecondary,
                      fontFeatures: kTabularFigures,
                    ),
                  ),
                ],
              ),
              const SizedBox(width: 4),
              Icon(Icons.chevron_right_rounded, size: 16, color: c.textTertiary),
            ],
          ),
        ),
      ),
    );
  }
}

class _MetaLine extends StatelessWidget {
  const _MetaLine({required this.icon, required this.child});

  final IconData icon;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 1),
          child: Icon(icon, size: 14, color: context.qingya.textTertiary),
        ),
        const SizedBox(width: 7),
        Expanded(child: child),
      ],
    );
  }
}

class _MiniMetric extends StatelessWidget {
  const _MiniMetric({
    required this.label,
    required this.value,
    this.accent,
  });

  final String label;
  final String value;
  final Color? accent;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
      decoration: BoxDecoration(
        color: c.card,
        borderRadius: BorderRadius.circular(11),
        border: Border.all(color: c.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 10.5, color: c.textTertiary),
          ),
          const SizedBox(height: 4),
          Text(
            value,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 14,
              fontWeight: FontWeight.w800,
              color: accent ?? c.textPrimary,
              fontFeatures: kTabularFigures,
            ),
          ),
        ],
      ),
    );
  }
}

class _SubagentTreeRow extends StatelessWidget {
  const _SubagentTreeRow({
    required this.child,
    required this.isLast,
  });

  final Session child;
  final bool isLast;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return IntrinsicHeight(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(
            width: 20,
            child: Column(
              children: [
                Container(width: 1.5, height: 12, color: c.border),
                StatusDot(state: child.state, size: 8),
                if (!isLast)
                  Expanded(
                    child: Container(width: 1.5, color: c.border),
                  ),
              ],
            ),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Container(
              margin: EdgeInsets.only(bottom: isLast ? 0 : 8),
              padding: const EdgeInsets.fromLTRB(12, 9, 12, 9),
              decoration: BoxDecoration(
                color: c.surfaceSubtle.withValues(alpha: 0.6),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: c.border),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          child.displayName.isNotEmpty
                              ? child.displayName
                              : child.sessionId,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w700,
                            color: c.textPrimary,
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                      Text(
                        formatTokens(child.realUsage),
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          color: c.textSecondary,
                          fontFeatures: kTabularFigures,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 3),
                  Text(
                    [
                      child.state.labelZh,
                      if (child.message.trim().isNotEmpty) child.message.trim(),
                    ].join(' · '),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11.5,
                      color: c.textSecondary,
                      height: 1.35,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
