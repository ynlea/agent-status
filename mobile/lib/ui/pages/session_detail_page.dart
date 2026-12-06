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
import '../widgets/common/glass_surface.dart';
import '../widgets/status_dot.dart';

/// 会话详情（手机全屏 / 桌面毛玻璃抽屉）：
/// - 精简顶栏与 2×2 / 4 列自适应指标网格
/// - 底层目录、会话编号等技术字段收进底部可折叠区，保持日常阅读清爽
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

  String _shortDir(String raw) {
    final norm = raw.trim().replaceAll('\\', '/');
    if (norm.isEmpty) return '';
    final parts = norm.split('/').where((e) => e.isNotEmpty).toList();
    if (parts.isEmpty) return norm;
    return parts.last;
  }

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
    final fullPath = (session != null && session.projectPath.trim().isNotEmpty)
        ? session.projectPath
        : (meta?.cwd.trim() ?? '');
    final projectName = _shortDir(fullPath);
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
    final isHistoricalOnly = session == null;

    final totalTokens = (usageData?.summary.realUsage ?? 0) > 0
        ? usageData!.summary.realUsage
        : (session?.realUsage ?? 0);
    final totalCost = usageData?.summary.estimatedCostUsd;
    final priced = usageData?.summary.priced ?? false;
    final eventCount = usageData?.summary.eventCount ?? 0;
    final cacheHitRate = usageData?.summary.effectiveCacheHitRate;
    final cacheHitTokens = usageData?.summary.cacheHitTokens ?? 0;
    final durationLabel = session?.startedAt != null
        ? formatDurationShort(session!.startedAt)
        : formatDurationSeconds(meta?.durationSec ?? 0);
    final turnCount = meta?.turnCount ?? 0;
    final subagents = usageData?.subagents ?? const <SessionSubagentUsage>[];
    final models = usageData?.models ?? const <UsageBreakdownGroup>[];

    void copyText(String label, String value) {
      unawaited(Clipboard.setData(ClipboardData(text: value)));
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('已复制$label')),
      );
    }

    void openSiblingSession(String targetSid, {String? label}) {
      final resolvedAgent = session?.agent ??
          (meta?.agent.isNotEmpty == true ? meta!.agent : agent);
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

    final headerActions = <Widget>[
      if (eventCount > 0)
        QingyaHeaderIconButton(
          icon: Icons.receipt_long_outlined,
          tooltip: '查看调用记录',
          onTap: () {
            final targetAgent = session?.agent ??
                (meta?.agent.isNotEmpty == true ? meta!.agent : agent);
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
        ),
      if (embedded)
        QingyaHeaderIconButton(
          icon: Icons.close_rounded,
          tooltip: '关闭',
          onTap: () {
            final stack = QingyaDrawerStack.maybeOf(context);
            if (stack != null) {
              stack.closeAll();
            } else {
              Navigator.of(context).pop();
            }
          },
        ),
    ];

    return Scaffold(
      backgroundColor: c.scaffold,
      body: Column(
        children: [
          QingyaGlassHeader(
            title: '会话详情',
            leading: !embedded
                ? QingyaHeaderIconButton(
                    icon: Icons.arrow_back_ios_new_rounded,
                    tooltip: '返回',
                    onTap: () {
                      if (context.canPop()) {
                        context.pop();
                      } else {
                        context.go('/sessions');
                      }
                    },
                  )
                : null,
            titleTrailing:
                !isHistoricalOnly ? StateBadge(state: state, compact: true) : null,
            actions: headerActions,
          ),
          Expanded(
            child: ListView(
              physics: const BouncingScrollPhysics(),
              padding: EdgeInsets.fromLTRB(
                embedded ? 22 : 16,
                18,
                embedded ? 22 : 16,
                36,
              ),
              children: [
                // 标题与人类可读概要卡
                DashboardCard(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          AgentBadge(
                            agent: session?.agent ?? agent,
                            pill: true,
                          ),
                          const SizedBox(width: 10),
                          OnlineDot(online: online, size: 7),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Text(
                              machineLabel,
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
                            formatRelativeTime(
                              session?.updatedAt ?? meta?.lastAt,
                              empty: '',
                            ),
                            style: TextStyle(
                              fontSize: 11.5,
                              color: c.textTertiary,
                              fontFeatures: kTabularFigures,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      Text(
                        title,
                        style: TextStyle(
                          fontSize: 17,
                          fontWeight: FontWeight.w600,
                          color: c.textPrimary,
                          height: 1.38,
                        ),
                      ),
                      if (state == SessionState.confirm &&
                          (session?.attentionReason ?? '')
                              .trim()
                              .isNotEmpty) ...[
                        const SizedBox(height: 10),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 7,
                          ),
                          decoration: BoxDecoration(
                            color: c.confirmSoft,
                            borderRadius:
                                BorderRadius.circular(QingyaRadius.sm),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                Icons.notification_important_rounded,
                                size: 15,
                                color: c.confirm,
                              ),
                              const SizedBox(width: 6),
                              Flexible(
                                child: Text(
                                  session!.attentionReason.trim(),
                                  style: TextStyle(
                                    fontSize: 12.5,
                                    fontWeight: FontWeight.w600,
                                    color: c.confirm,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                      const SizedBox(height: 10),
                      Wrap(
                        spacing: 12,
                        runSpacing: 6,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          if (projectName.isNotEmpty)
                            _HeroMetaChip(
                              icon: Icons.folder_outlined,
                              label: projectName,
                            ),
                          if (meta != null &&
                              meta.firstAt != null &&
                              meta.lastAt != null)
                            _HeroMetaChip(
                              icon: Icons.schedule_rounded,
                              label:
                                  '${_formatSessionStamp(meta.firstAt!)} — ${_formatSessionStamp(meta.lastAt!)}',
                            ),
                          if (durationLabel != '—')
                            _HeroMetaChip(
                              icon: Icons.timer_outlined,
                              label: '持续 $durationLabel',
                            ),
                          if (turnCount > 0)
                            _HeroMetaChip(
                              icon: Icons.chat_bubble_outline_rounded,
                              label: '$turnCount 轮',
                            ),
                        ],
                      ),
                      if (meta != null && meta.parentSessionId.isNotEmpty) ...[
                        const SizedBox(height: 12),
                        InkWell(
                          borderRadius:
                              BorderRadius.circular(QingyaRadius.pill),
                          onTap: () => openSiblingSession(
                            meta.parentSessionId,
                            label: '所属主会话',
                          ),
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 11,
                              vertical: 6,
                            ),
                            decoration: BoxDecoration(
                              color: c.primarySoft,
                              borderRadius:
                                  BorderRadius.circular(QingyaRadius.pill),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  Icons.subdirectory_arrow_left_rounded,
                                  size: 14,
                                  color: c.primary,
                                ),
                                const SizedBox(width: 5),
                                Text(
                                  '查看所属主会话',
                                  style: TextStyle(
                                    fontSize: 12,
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
                const SizedBox(height: 14),
                // 响应式 4 指标带（手机端自动 2×2 不截断，宽抽屉 4 列横排）
                MetricStrip(
                  items: [
                    MetricStripItem(
                      label: '总用量',
                      value: formatTokens(totalTokens),
                      accent: c.primary,
                      subtext: usageData != null && eventCount > 0
                          ? '入 ${formatTokens(usageData.summary.inputTokens, empty: '0')} · 出 ${formatTokens(usageData.summary.outputTotal, empty: '0')}'
                          : null,
                    ),
                    MetricStripItem(
                      label: '缓存命中率',
                      value: formatPercent(cacheHitRate),
                      accent: cacheHitRate != null
                          ? c.cacheRateColor(cacheHitRate)
                          : null,
                      progress: cacheHitRate,
                      subtext: usageData != null && eventCount > 0
                          ? '命中 ${formatTokens(cacheHitTokens, empty: '0')}'
                          : null,
                    ),
                    MetricStripItem(
                      label: '估算费用',
                      value: totalCost == null
                          ? '—'
                          : formatUsd(totalCost, priced: priced),
                      subtext: usageData != null && eventCount > 0
                          ? (priced ? '按定价表估算' : '含未定价模型')
                          : null,
                    ),
                    MetricStripItem(
                      label: turnCount > 0 ? '轮次 / 调用' : '调用次数',
                      value: turnCount > 0
                          ? '$turnCount / $eventCount'
                          : (eventCount > 0 ? '$eventCount' : '—'),
                      subtext:
                          durationLabel != '—' ? '持续 $durationLabel' : null,
                      onTap: eventCount > 0
                          ? () {
                              final targetAgent = session?.agent ??
                                  (meta?.agent.isNotEmpty == true
                                      ? meta!.agent
                                      : agent);
                              if (embedded) {
                                final stack =
                                    QingyaDrawerStack.maybeOf(context);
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
                            }
                          : null,
                    ),
                  ],
                ),
                if (usageData != null && usageData.summary.eventCount > 0) ...[
                  const SizedBox(height: 14),
                  TokenCompositionCard(metrics: usageData.summary),
                ],
                if (usageData != null && usageData.series.isNotEmpty) ...[
                  const SizedBox(height: 14),
                  DashboardCard(
                    title: '消耗趋势',
                    trailing: cacheHitRate != null
                        ? Text(
                            '命中率 ${formatPercent(cacheHitRate)}',
                            style: TextStyle(
                              fontSize: 12,
                              color: c.cacheRateColor(cacheHitRate),
                              fontWeight: FontWeight.w600,
                              fontFeatures: kTabularFigures,
                            ),
                          )
                        : null,
                    child: MiniTrendChart(
                      labels: [for (final pt in usageData.series) pt.bucket],
                      values: [
                        for (final pt in usageData.series)
                          pt.metrics.realUsage.toDouble(),
                      ],
                      valueFormatter: (v) =>
                          formatTokens(v.round(), empty: '0'),
                      color: c.agentColor(agent),
                      height: 120,
                    ),
                  ),
                ],
                if (models.isNotEmpty) ...[
                  const SizedBox(height: 14),
                  DashboardCard(
                    title: '模型分布',
                    trailing: Text(
                      '${models.length} 个',
                      style: TextStyle(
                        fontSize: 12,
                        color: c.textTertiary,
                        fontFeatures: kTabularFigures,
                      ),
                    ),
                    child: Column(
                      children: [
                        for (var i = 0; i < models.length; i++) ...[
                          if (i > 0) Divider(height: 18, color: c.divider),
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
                if (subagents.isNotEmpty) ...[
                  const SizedBox(height: 14),
                  DashboardCard(
                    title: '子会话',
                    trailing: Text(
                      '${subagents.length} 个',
                      style: TextStyle(
                        fontSize: 12,
                        color: c.textTertiary,
                        fontFeatures: kTabularFigures,
                      ),
                    ),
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
                if (!isHistoricalOnly || body.isNotEmpty) ...[
                  const SizedBox(height: 14),
                  DashboardCard(
                    title: '最新输出',
                    trailing: body.isEmpty
                        ? null
                        : IconButton(
                            tooltip: '复制',
                            visualDensity: VisualDensity.compact,
                            onPressed: () => copyText('输出内容', body),
                            icon: Icon(
                              Icons.copy_rounded,
                              size: 16,
                              color: c.textSecondary,
                            ),
                          ),
                    child: body.isEmpty
                        ? Padding(
                            padding: const EdgeInsets.symmetric(vertical: 20),
                            child: Center(
                              child: Text(
                                '暂无输出内容',
                                style: TextStyle(
                                  fontSize: 13,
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
                                fontSize: 14,
                                height: 1.6,
                                color: c.textPrimary,
                              ),
                              h1: TextStyle(
                                fontSize: 18,
                                fontWeight: FontWeight.w600,
                                color: c.textPrimary,
                              ),
                              h2: TextStyle(
                                fontSize: 16,
                                fontWeight: FontWeight.w600,
                                color: c.textPrimary,
                              ),
                              h3: TextStyle(
                                fontSize: 14.5,
                                fontWeight: FontWeight.w600,
                                color: c.textPrimary,
                              ),
                              strong: TextStyle(
                                fontWeight: FontWeight.w600,
                                color: c.textPrimary,
                              ),
                              code: qingyaMonoStyle(
                                size: 12.5,
                                color: c.primaryDark,
                                tabular: false,
                              ).copyWith(backgroundColor: c.primarySoft),
                              codeblockDecoration: BoxDecoration(
                                color: c.surfaceSubtle,
                                borderRadius:
                                    BorderRadius.circular(QingyaRadius.sm),
                              ),
                              codeblockPadding: const EdgeInsets.all(14),
                              blockquote: TextStyle(
                                fontSize: 13.5,
                                height: 1.55,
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
                                fontSize: 14,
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
                if (children.isNotEmpty) ...[
                  const SizedBox(height: 14),
                  DashboardCard(
                    title: '实时子任务',
                    trailing: Text(
                      '${children.length} 个',
                      style: TextStyle(fontSize: 12, color: c.textTertiary),
                    ),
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
                if (historyEntries.isNotEmpty) ...[
                  const SizedBox(height: 14),
                  ActivityTimelineCard(
                    title: '状态记录',
                    subtitle: null,
                    entries: historyEntries,
                    maxItems: 12,
                    compact: false,
                    fullText: true,
                  ),
                ],
                const SizedBox(height: 14),
                // 底层技术字段统一收进折叠区，默认不干扰浏览
                QingyaCollapsibleSection(
                  title: '更多技术信息',
                  child: Column(
                    children: [
                      if (fullPath.isNotEmpty)
                        _TechInfoRow(
                          label: '工作目录',
                          value: fullPath,
                          onCopy: () => copyText('工作目录', fullPath),
                        ),
                      _TechInfoRow(
                        label: '会话编号',
                        value: sessionId,
                        onCopy: () => copyText('会话编号', sessionId),
                      ),
                      if (meta != null && meta.parentSessionId.isNotEmpty)
                        _TechInfoRow(
                          label: '父会话编号',
                          value: meta.parentSessionId,
                          onCopy: () =>
                              copyText('父会话编号', meta.parentSessionId),
                        ),
                      _TechInfoRow(
                        label: '设备编号',
                        value: machineId,
                        onCopy: () => copyText('设备编号', machineId),
                      ),
                      if ((session?.source ?? '').isNotEmpty)
                        _TechInfoRow(
                          label: '采集来源',
                          value: session!.isInferred
                              ? '${session.source}（推断）'
                              : session.source,
                          isLast: true,
                        ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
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

class _HeroMetaChip extends StatelessWidget {
  const _HeroMetaChip({required this.icon, required this.label});

  final IconData icon;
  final String label;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 13.5, color: c.textTertiary),
        const SizedBox(width: 5),
        Text(
          label,
          style: TextStyle(
            fontSize: 12,
            color: c.textSecondary,
            fontFeatures: kTabularFigures,
          ),
        ),
      ],
    );
  }
}

class _TechInfoRow extends StatelessWidget {
  const _TechInfoRow({
    required this.label,
    required this.value,
    this.onCopy,
    this.isLast = false,
  });

  final String label;
  final String value;
  final VoidCallback? onCopy;
  final bool isLast;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Container(
      padding: const EdgeInsets.symmetric(vertical: 8),
      decoration: isLast
          ? null
          : BoxDecoration(border: Border(bottom: BorderSide(color: c.divider))),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 82,
            child: Text(
              label,
              style: TextStyle(fontSize: 12, color: c.textTertiary),
            ),
          ),
          Expanded(
            child: SelectableText(
              value,
              textAlign: TextAlign.end,
              style: qingyaMonoStyle(
                size: 11.5,
                color: c.textSecondary,
                tabular: false,
              ),
            ),
          ),
          if (onCopy != null) ...[
            const SizedBox(width: 6),
            InkWell(
              borderRadius: BorderRadius.circular(QingyaRadius.xs),
              onTap: onCopy,
              child: Padding(
                padding: const EdgeInsets.all(4),
                child: Icon(
                  Icons.copy_rounded,
                  size: 13.5,
                  color: c.textTertiary,
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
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
                softWrap: true,
                style: qingyaMonoStyle(
                  size: 12.5,
                  weight: FontWeight.w500,
                  color: c.textPrimary,
                  tabular: false,
                ),
              ),
            ),
            const SizedBox(width: 10),
            Text(
              '${formatTokens(m.realUsage, empty: '0')} · ${formatUsd(m.estimatedCostUsd, priced: m.priced)}',
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
                color: c.textPrimary,
                fontFeatures: kTabularFigures,
              ),
            ),
          ],
        ),
        const SizedBox(height: 4),
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const SizedBox(width: 16),
            Expanded(
              child: Text(
                '入 ${formatTokens(m.inputTokens, empty: '0')} · 出 ${formatTokens(m.outputTotal, empty: '0')} · 命中率 ${formatPercent(m.effectiveCacheHitRate)}',
                softWrap: true,
                style: TextStyle(
                  fontSize: 11.5,
                  color: c.textTertiary,
                  fontFeatures: kTabularFigures,
                ),
              ),
            ),
            Text(
              '${(share * 100).toStringAsFixed(1)}%',
              style: TextStyle(
                fontSize: 11.5,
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
      color: c.surfaceSubtle.withValues(alpha: c.isDark ? 0.6 : 0.7),
      borderRadius: BorderRadius.circular(QingyaRadius.sm),
      child: InkWell(
        borderRadius: BorderRadius.circular(QingyaRadius.sm),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 11, 10, 11),
          child: Row(
            children: [
              Container(
                width: 7,
                height: 7,
                decoration: BoxDecoration(
                  color: accent,
                  shape: BoxShape.circle,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      label,
                      softWrap: true,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: c.textPrimary,
                        height: 1.38,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      [
                        if (sub.models.isNotEmpty) sub.models.first,
                        if (sub.durationSec > 0)
                          formatDurationSeconds(sub.durationSec),
                        '${(share * 100).toStringAsFixed(1)}%',
                      ].join(' · '),
                      softWrap: true,
                      style: TextStyle(
                        fontSize: 11.5,
                        color: c.textTertiary,
                        fontFeatures: kTabularFigures,
                        height: 1.35,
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
                      fontWeight: FontWeight.w600,
                      color: c.textPrimary,
                      fontFeatures: kTabularFigures,
                    ),
                  ),
                  Text(
                    formatUsd(m.estimatedCostUsd, priced: m.priced),
                    style: TextStyle(
                      fontSize: 11.5,
                      color: c.textSecondary,
                      fontFeatures: kTabularFigures,
                    ),
                  ),
                ],
              ),
              const SizedBox(width: 4),
              Icon(
                Icons.chevron_right_rounded,
                size: 16,
                color: c.textTertiary,
              ),
            ],
          ),
        ),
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
                Container(width: 1.5, height: 14, color: c.divider),
                StatusDot(state: child.state, size: 8),
                if (!isLast)
                  Expanded(
                    child: Container(width: 1.5, color: c.divider),
                  ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Container(
              margin: EdgeInsets.only(bottom: isLast ? 0 : 8),
              padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
              decoration: BoxDecoration(
                color: c.surfaceSubtle.withValues(alpha: 0.65),
                borderRadius: BorderRadius.circular(QingyaRadius.sm),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(
                        child: Text(
                          child.displayName.isNotEmpty
                              ? child.displayName
                              : child.sessionId,
                          softWrap: true,
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            color: c.textPrimary,
                            height: 1.35,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Text(
                        formatTokens(child.realUsage),
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w500,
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
                    softWrap: true,
                    style: TextStyle(
                      fontSize: 12,
                      color: c.textSecondary,
                      height: 1.45,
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
