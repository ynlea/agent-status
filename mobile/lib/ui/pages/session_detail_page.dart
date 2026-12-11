import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:syncfusion_flutter_charts/charts.dart';

import '../../data/repo/history_repository.dart';
import '../../data/repo/status_repository.dart';
import '../../data/repo/usage_events_repository.dart';
import '../../domain/formatters.dart';
import '../../domain/models.dart';
import '../../theme/qingya_motion.dart';
import '../../theme/qingya_theme.dart';
import '../shell/responsive_layout.dart';
import '../widgets/charts/activity_timeline_card.dart';
import '../widgets/charts/context_window_breakdown_card.dart';
import '../widgets/charts/token_composition_bar.dart';
import '../widgets/charts/usage_trend_chart.dart';
import '../widgets/common/dashboard_card.dart';
import '../widgets/common/glass_surface.dart';
import '../widgets/common/qingya_markdown_view.dart';
import '../widgets/common/smooth_scroll.dart';
import '../widgets/mcp/mcp_linkage_cards.dart';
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
    // 仅订阅当前会话与关联设备/实时子任务指纹，避免其他会话或用量广播引发整页及图表重建。
    ref.watch(
      statusRepositoryProvider.select(
        (snap) => _sessionDetailLiveFingerprint(
          snap,
          machineId: machineId,
          agent: agent,
          sessionId: sessionId,
        ),
      ),
    );
    final snapshot = ref.read(statusRepositoryProvider);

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

    final liveMsg = session?.message.trim() ?? '';
    final metaTitle = meta?.title.trim() ?? '';
    final liveDisplay = session?.displayName.trim() ?? '';
    final title = liveMsg.isNotEmpty
        ? liveMsg
        : (metaTitle.isNotEmpty
            ? metaTitle
            : (liveDisplay.isNotEmpty ? liveDisplay : sessionId));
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
    final cacheSavedUsd = usageData?.summary.cacheSavedUsd;
    final summary = usageData?.summary;
    final durationLabel = session?.startedAt != null
        ? formatDurationShort(session!.startedAt)
        : formatDurationSeconds(meta?.durationSec ?? 0);
    final turnCount = meta?.turnCount ?? 0;
    final subagents = usageData?.subagents ?? const <SessionSubagentUsage>[];
    final models = usageData?.models ?? const <UsageBreakdownGroup>[];
    final contextTrace = usageData?.contextTrace ?? const <SessionContextPoint>[];
    final cacheAnomalyCount = usageData?.cacheAnomalyCount ?? 0;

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
            child: QingyaScrollHost(
              builder: (context, scrollCtrl) => ListView(
                controller: scrollCtrl,
                physics: qingyaScrollPhysics(),
                cacheExtent: kQingyaScrollCacheExtent,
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
                          if (turnCount > 0 &&
                              totalCost != null &&
                              totalCost > 0)
                            _HeroMetaChip(
                              icon: Icons.payments_outlined,
                              label:
                                  '均轮 ${formatUsd(totalCost / turnCount, priced: priced)}',
                            ),
                          if (turnCount > 0 && eventCount > 0)
                            _HeroMetaChip(
                              icon: Icons.repeat_rounded,
                              label:
                                  '${(eventCount / turnCount).toStringAsFixed(1)} 次/轮',
                            ),
                          if (summary?.reasoningRatio != null &&
                              summary!.reasoningRatio! > 0)
                            _HeroMetaChip(
                              icon: Icons.psychology_outlined,
                              label:
                                  '思考 ${(summary.reasoningRatio! * 100).toStringAsFixed(0)}%',
                            ),
                          if (cacheAnomalyCount > 0)
                            _HeroMetaChip(
                              icon: Icons.warning_amber_rounded,
                              label: '$cacheAnomalyCount 次缓存回落',
                              color: c.confirm,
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
                          ? (cacheSavedUsd != null && cacheSavedUsd > 0
                              ? '命中 ${formatTokens(cacheHitTokens, empty: '0')} · 省 ${formatCacheSavedUsd(cacheSavedUsd)}'
                              : '命中 ${formatTokens(cacheHitTokens, empty: '0')}')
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
                  const SizedBox(height: 8),
                  CompactPerfStrip(
                    items: [
                      CompactPerfItem(
                        label: '平均首字',
                        value: formatTtftMs(usageData.summary.avgTtftMs),
                        accent: c.ttftColor(usageData.summary.avgTtftMs),
                        valueColor: c.ttftColor(usageData.summary.avgTtftMs),
                        hint: usageData.summary.p50TtftMs != null
                            ? 'P50 ${formatTtftMs(usageData.summary.p50TtftMs)}'
                            : null,
                        tooltip: (usageData.summary.p50TtftMs != null ||
                                usageData.summary.p90TtftMs != null)
                            ? 'P50 ${formatTtftMs(usageData.summary.p50TtftMs)} · P90 ${formatTtftMs(usageData.summary.p90TtftMs)}'
                            : (usageData.summary.ttftCount > 0
                                ? '${usageData.summary.ttftCount} 次样本'
                                : null),
                      ),
                      CompactPerfItem(
                        label: '平均速度',
                        value: formatTps(usageData.summary.avgTps),
                        accent: c.tpsColor(usageData.summary.avgTps),
                        valueColor: c.tpsColor(usageData.summary.avgTps),
                        tooltip: usageData.summary.tpsCount > 0
                            ? '${usageData.summary.tpsCount} 次样本'
                            : null,
                      ),
                      CompactPerfItem(
                        label: '峰值速度',
                        value: formatTps(usageData.summary.peakTps),
                        accent: c.tpsColor(usageData.summary.peakTps),
                        valueColor: c.tpsColor(usageData.summary.peakTps),
                        tooltip: usageData.summary.peakTps != null &&
                                usageData.summary.peakTps! > 0
                            ? '持续流式峰值'
                            : null,
                      ),
                      CompactPerfItem(
                        label: '缓存节省',
                        value:
                            formatCacheSavedUsd(usageData.summary.cacheSavedUsd),
                        accent: c.agentOpencode,
                        hint: cacheHitTokens > 0
                            ? '命中 ${formatTokens(cacheHitTokens, empty: '0')}'
                            : null,
                        tooltip: cacheHitTokens > 0
                            ? '命中 ${formatTokens(cacheHitTokens, empty: '0')}'
                            : null,
                      ),
                    ],
                  ),
                  const SizedBox(height: 14),
                  RepaintBoundary(
                    child: TokenCompositionCard(metrics: usageData.summary),
                  ),
                  if (usageData.contextBreakdown != null &&
                      usageData.contextBreakdown!.hasAnyBucket) ...[
                    const SizedBox(height: 14),
                    RepaintBoundary(
                      child: ContextWindowBreakdownCard(
                        breakdown: usageData.contextBreakdown!,
                      ),
                    ),
                  ],
                ],
                if (usageData != null &&
                    (usageData.series.isNotEmpty ||
                        contextTrace.isNotEmpty)) ...[
                  const SizedBox(height: 14),
                  RepaintBoundary(
                    child: _SessionTrendCard(
                      agent: agent,
                      series: usageData.series,
                      contextTrace: contextTrace,
                      cacheAnomalyCount: cacheAnomalyCount,
                      cacheHitRate: cacheHitRate,
                      hasSubagents: subagents.isNotEmpty,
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
                SessionMcpCallsCard(
                  machineId: machineId,
                  sessionId: sessionId,
                ),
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
                        : QingyaMarkdownView(
                            data: body,
                            selectable: true,
                            softLineBreak: true,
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
                    filterNoise: true,
                    singleSession: true,
                    sessionTitle: title,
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
          ),
        ],
      ),
    );
  }
}

String _sessionDetailLiveFingerprint(
  StatusSnapshot snap, {
  required String machineId,
  required String agent,
  required String sessionId,
}) {
  final buf = StringBuffer();
  for (final m in snap.machines) {
    if (m.machineId == machineId) {
      buf.write('${m.machineName}|${m.online}');
      break;
    }
  }
  buf.write('#');
  for (final s in snap.sessions) {
    if (s.machineId != machineId || s.agent != agent) continue;
    if (s.sessionId == sessionId) {
      buf.write(
        'M:${s.state.name}|${s.message}|${s.displayName}|${s.attentionReason}|'
        '${s.realUsage}|${s.updatedAt?.millisecondsSinceEpoch}|'
        '${s.startedAt?.millisecondsSinceEpoch}|${s.cwd}|'
        '${s.lastAssistantMessage.hashCode}|${s.lastAssistantMessage.length};',
      );
    } else if (s.parentSessionId == sessionId) {
      buf.write(
        'C:${s.sessionId}|${s.state.name}|${s.message}|'
        '${s.updatedAt?.millisecondsSinceEpoch}|${s.realUsage};',
      );
    }
  }
  return buf.toString();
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
  const _HeroMetaChip({
    required this.icon,
    required this.label,
    this.color,
  });

  final IconData icon;
  final String label;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final fg = color ?? c.textSecondary;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 13.5, color: color ?? c.textTertiary),
        const SizedBox(width: 5),
        Text(
          label,
          style: TextStyle(
            fontSize: 12,
            fontWeight: color != null ? FontWeight.w600 : FontWeight.w400,
            color: fg,
            fontFeatures: kTabularFigures,
          ),
        ),
      ],
    );
  }
}

enum _SessionTrendTab { tokens, speed, context }

class _SessionTrendCard extends StatefulWidget {
  const _SessionTrendCard({
    required this.agent,
    required this.series,
    required this.contextTrace,
    required this.cacheAnomalyCount,
    required this.cacheHitRate,
    this.hasSubagents = false,
  });

  final String agent;
  final List<SessionUsagePoint> series;
  final List<SessionContextPoint> contextTrace;
  final int cacheAnomalyCount;
  final double? cacheHitRate;
  final bool hasSubagents;

  @override
  State<_SessionTrendCard> createState() => _SessionTrendCardState();
}

class _SessionTrendCardState extends State<_SessionTrendCard> {
  _SessionTrendTab _tab = _SessionTrendTab.tokens;
  bool _speedShowTtft = false;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final hasTps = widget.series
        .any((p) => p.metrics.avgTps != null && p.metrics.avgTps! > 0);
    final hasTtft = widget.series
        .any((p) => p.metrics.avgTtftMs != null && p.metrics.avgTtftMs! > 0);
    final showTtft = (_speedShowTtft && hasTtft) || (!hasTps && hasTtft);

    final options = <(_SessionTrendTab, String)>[
      if (widget.series.isNotEmpty) (_SessionTrendTab.tokens, '消耗'),
      if (widget.series.isNotEmpty) (_SessionTrendTab.speed, '速度'),
      if (widget.contextTrace.isNotEmpty) (_SessionTrendTab.context, '上下文'),
    ];
    final effectiveTab = options.any((o) => o.$1 == _tab)
        ? _tab
        : (options.isNotEmpty ? options.first.$1 : _SessionTrendTab.tokens);

    Widget body;
    switch (effectiveTab) {
      case _SessionTrendTab.tokens:
        body = MiniTrendChart(
          labels: [for (final pt in widget.series) pt.bucket],
          values: [
            for (final pt in widget.series) pt.metrics.realUsage.toDouble(),
          ],
          valueFormatter: (v) => formatTokens(v.round(), empty: '0'),
          color: c.agentColor(widget.agent),
          height: 128,
        );
      case _SessionTrendTab.speed:
        if (!hasTps && !hasTtft) {
          body = SizedBox(
            height: 128,
            child: Center(
              child: Text(
                '本会话暂无速度与首字数据（--）',
                style: TextStyle(fontSize: 12, color: c.textTertiary),
              ),
            ),
          );
        } else {
          body = Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (hasTps && hasTtft) ...[
                Align(
                  alignment: Alignment.centerRight,
                  child: Wrap(
                    spacing: 6,
                    children: [
                      FilterPill(
                        label: '生成速度',
                        selected: !showTtft,
                        onTap: () => setState(() => _speedShowTtft = false),
                      ),
                      FilterPill(
                        label: '首字延时',
                        selected: showTtft,
                        onTap: () => setState(() => _speedShowTtft = true),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 6),
              ],
              MiniTrendChart(
                labels: [for (final pt in widget.series) pt.bucket],
                values: [
                  for (final pt in widget.series)
                    showTtft
                        ? (pt.metrics.avgTtftMs ?? 0).toDouble()
                        : (pt.metrics.avgTps ?? 0.0),
                ],
                valueFormatter: (v) =>
                    showTtft ? formatTtftMs(v.round()) : formatTps(v),
                color: showTtft ? c.working : c.agentCodex,
                height: 124,
              ),
            ],
          );
        }
      case _SessionTrendTab.context:
        body = _SessionContextGrowthChart(
          points: widget.contextTrace,
        );
    }

    final title = switch (effectiveTab) {
      _SessionTrendTab.tokens => '消耗趋势',
      _SessionTrendTab.speed => showTtft ? '首字延时趋势' : '生成速度趋势',
      _SessionTrendTab.context => '上下文增长轨迹',
    };

    final String? contextSubtitle;
    if (effectiveTab == _SessionTrendTab.context) {
      if (widget.cacheAnomalyCount > 0 && widget.hasSubagents) {
        contextSubtitle =
            '仅主会话 · 检测到 ${widget.cacheAnomalyCount} 次缓存命中异常回落';
      } else if (widget.cacheAnomalyCount > 0) {
        contextSubtitle = '检测到 ${widget.cacheAnomalyCount} 次缓存命中异常回落';
      } else if (widget.hasSubagents) {
        contextSubtitle = '仅展示主会话轨迹，子会话请点击下方单独查看';
      } else {
        contextSubtitle = null;
      }
    } else {
      contextSubtitle = null;
    }

    return DashboardCard(
      title: title,
      subtitle: contextSubtitle,
      trailing: options.length > 1
          ? SegmentedToggle<_SessionTrendTab>(
              compact: true,
              value: effectiveTab,
              options: options,
              onChanged: (next) => setState(() => _tab = next),
            )
          : (widget.cacheHitRate != null
              ? Text(
                  '命中率 ${formatPercent(widget.cacheHitRate)}',
                  style: TextStyle(
                    fontSize: 12,
                    color: c.cacheRateColor(widget.cacheHitRate),
                    fontWeight: FontWeight.w600,
                    fontFeatures: kTabularFigures,
                  ),
                )
              : null),
      child: QingyaFadeThroughSwitcher(
        duration: QingyaMotion.fast,
        child: KeyedSubtree(
          key: ValueKey('session-trend-${effectiveTab.name}-$showTtft'),
          child: body,
        ),
      ),
    );
  }
}

class _SessionContextGrowthChart extends StatelessWidget {
  const _SessionContextGrowthChart({
    required this.points,
  });

  final List<SessionContextPoint> points;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    if (points.isEmpty) {
      return SizedBox(
        height: 128,
        child: Center(
          child: Text(
            '暂无上下文轨迹数据',
            style: TextStyle(fontSize: 12, color: c.textTertiary),
          ),
        ),
      );
    }

    final indexed = <({int seq, SessionContextPoint pt})>[
      for (var i = 0; i < points.length; i++) (seq: i + 1, pt: points[i]),
    ];
    final hasCacheRate = points.any((p) => p.cacheHitRate != null);
    final anomalies = indexed.where((e) => e.pt.cacheAnomaly).toList();
    final cacheAnomalies = hasCacheRate
        ? anomalies.where((e) => e.pt.cacheHitRate != null).toList()
        : const <({int seq, SessionContextPoint pt})>[];
    final fallbackAnomalies = hasCacheRate
        ? anomalies.where((e) => e.pt.cacheHitRate == null).toList()
        : anomalies;
    final cacheLineColor = c.done.withValues(alpha: c.isDark ? 0.88 : 0.92);

    // 统一合并同 X 坐标的多序列提示，避免上下文曲线、缓存命中曲线与异常标记触发重复浮窗。
    final trackball = TrackballBehavior(
      enable: true,
      activationMode: ActivationMode.singleTap,
      tooltipDisplayMode: TrackballDisplayMode.groupAllPoints,
      tooltipAlignment: ChartAlignment.center,
      lineType: TrackballLineType.vertical,
      lineDashArray: const [3, 3],
      lineWidth: 1.1,
      lineColor: c.primary.withValues(alpha: 0.5),
      markerSettings: const TrackballMarkerSettings(
        markerVisibility: TrackballVisibilityMode.visible,
        width: 7,
        height: 7,
        borderWidth: 1.5,
      ),
      builder: (BuildContext context, TrackballDetails details) {
        final groupIndices = details.groupingModeInfo?.currentPointIndices;
        final idx = (groupIndices != null && groupIndices.isNotEmpty)
            ? groupIndices.first
            : details.pointIndex;
        if (idx == null || idx < 0 || idx >= indexed.length) {
          return const SizedBox.shrink();
        }
        final entry = indexed[idx];
        final pt = entry.pt;
        return Container(
          constraints: const BoxConstraints(maxWidth: 224),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
          decoration: BoxDecoration(
            color: c.isDark ? const Color(0xF022222A) : const Color(0xF51C1917),
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: Colors.white.withValues(alpha: 0.12)),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '#${entry.seq} · ${formatClockTime(pt.at)}',
                style: const TextStyle(
                  fontSize: 10,
                  color: Color(0xB8F6F5F2),
                  fontFeatures: kTabularFigures,
                ),
              ),
              const SizedBox(height: 3),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 6,
                    height: 6,
                    decoration: BoxDecoration(
                      color: c.primary,
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: 5),
                  Text(
                    '上下文 ${formatTokens(pt.contextTokens, empty: '0')}',
                    style: const TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w700,
                      color: Color(0xFFF6F5F2),
                      fontFeatures: kTabularFigures,
                    ),
                  ),
                ],
              ),
              if (pt.cacheHitRate != null) ...[
                const SizedBox(height: 2),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 6,
                      height: 6,
                      decoration: BoxDecoration(
                        color: pt.cacheAnomaly ? c.confirm : cacheLineColor,
                        shape: BoxShape.circle,
                      ),
                    ),
                    const SizedBox(width: 5),
                    Text(
                      '缓存命中 ${formatPercent(pt.cacheHitRate)}',
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        color: pt.cacheAnomaly
                            ? c.confirm
                            : const Color(0xE6F6F5F2),
                        fontFeatures: kTabularFigures,
                      ),
                    ),
                  ],
                ),
              ],
              if (pt.cacheAnomaly && pt.anomalyReason.isNotEmpty) ...[
                const SizedBox(height: 3),
                Text(
                  '回落：${pt.anomalyReason}',
                  style: TextStyle(
                    fontSize: 10,
                    fontWeight: FontWeight.w600,
                    color: c.confirm,
                  ),
                ),
              ],
            ],
          ),
        );
      },
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.only(bottom: 4),
          child: Wrap(
            spacing: 12,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              _ContextLegendItem(color: c.primary, label: '上下文'),
              if (hasCacheRate)
                _ContextLegendItem(color: cacheLineColor, label: '缓存命中'),
              if (anomalies.isNotEmpty)
                _ContextLegendItem(
                  color: c.confirm,
                  label: '异常回落',
                  isDot: true,
                ),
            ],
          ),
        ),
        SizedBox(
          height: 148,
          child: SfCartesianChart(
            margin: const EdgeInsets.fromLTRB(0, 6, 4, 0),
            plotAreaBorderWidth: 0,
            trackballBehavior: trackball,
            primaryXAxis: CategoryAxis(
              majorGridLines: const MajorGridLines(width: 0),
              majorTickLines: const MajorTickLines(size: 0),
              axisLine: AxisLine(color: c.divider, width: 1),
              labelIntersectAction: AxisLabelIntersectAction.hide,
              labelStyle: TextStyle(
                fontSize: 9.5,
                color: c.textTertiary,
                fontFeatures: kTabularFigures,
              ),
            ),
            primaryYAxis: NumericAxis(
              minimum: 0,
              desiredIntervals: 3,
              plotOffset: 4,
              axisLine: const AxisLine(width: 0),
              majorTickLines: const MajorTickLines(size: 0),
              majorGridLines: MajorGridLines(
                color: c.divider,
                width: 1,
                dashArray: const [3, 3],
              ),
              axisLabelFormatter: (AxisLabelRenderDetails details) =>
                  ChartAxisLabel(
                formatAxisNumber(details.value.toDouble()),
                TextStyle(
                  fontSize: 9.5,
                  color: c.textTertiary,
                  fontFeatures: kTabularFigures,
                ),
              ),
            ),
            axes: <ChartAxis>[
              if (hasCacheRate)
                NumericAxis(
                  name: 'cacheHitAxis',
                  opposedPosition: true,
                  minimum: 0,
                  maximum: 100,
                  interval: 50,
                  plotOffset: 4,
                  axisLine: const AxisLine(width: 0),
                  majorTickLines: const MajorTickLines(size: 0),
                  majorGridLines: const MajorGridLines(width: 0),
                  axisLabelFormatter: (AxisLabelRenderDetails details) =>
                      ChartAxisLabel(
                    '${details.value.round()}%',
                    TextStyle(
                      fontSize: 9.5,
                      color: cacheLineColor.withValues(alpha: 0.78),
                      fontFeatures: kTabularFigures,
                    ),
                  ),
                ),
            ],
            series: <CartesianSeries<({int seq, SessionContextPoint pt}),
                String>>[
              SplineAreaSeries<({int seq, SessionContextPoint pt}), String>(
                name: '上下文',
                dataSource: indexed,
                xValueMapper: (p, _) => '#${p.seq}',
                yValueMapper: (p, _) => p.pt.contextTokens.toDouble(),
                splineType: SplineType.monotonic,
                borderColor: c.primary,
                borderWidth: 2,
                borderDrawMode: BorderDrawMode.top,
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [
                    c.primary.withValues(alpha: c.isDark ? 0.26 : 0.18),
                    c.primary.withValues(alpha: 0.0),
                  ],
                ),
                animationDuration: 360,
              ),
              if (hasCacheRate)
                LineSeries<({int seq, SessionContextPoint pt}), String>(
                  name: '缓存命中',
                  yAxisName: 'cacheHitAxis',
                  dataSource: indexed,
                  xValueMapper: (p, _) => '#${p.seq}',
                  yValueMapper: (p, _) => p.pt.cacheHitRate == null
                      ? null
                      : (p.pt.cacheHitRate! * 100.0).clamp(0.0, 100.0),
                  emptyPointSettings: const EmptyPointSettings(
                    mode: EmptyPointMode.gap,
                  ),
                  color: cacheLineColor,
                  width: 1.6,
                  animationDuration: 360,
                ),
              if (cacheAnomalies.isNotEmpty)
                ScatterSeries<({int seq, SessionContextPoint pt}), String>(
                  name: '缓存回落',
                  yAxisName: 'cacheHitAxis',
                  dataSource: cacheAnomalies,
                  xValueMapper: (p, _) => '#${p.seq}',
                  yValueMapper: (p, _) =>
                      (p.pt.cacheHitRate! * 100.0).clamp(0.0, 100.0),
                  color: c.confirm,
                  enableTrackball: false,
                  enableTooltip: false,
                  markerSettings: MarkerSettings(
                    isVisible: true,
                    width: 8.5,
                    height: 8.5,
                    borderWidth: 1.8,
                    borderColor: c.card,
                  ),
                  animationDuration: 360,
                ),
              if (fallbackAnomalies.isNotEmpty)
                ScatterSeries<({int seq, SessionContextPoint pt}), String>(
                  name: '缓存回落',
                  dataSource: fallbackAnomalies,
                  xValueMapper: (p, _) => '#${p.seq}',
                  yValueMapper: (p, _) => p.pt.contextTokens.toDouble(),
                  color: c.confirm,
                  enableTrackball: false,
                  enableTooltip: false,
                  markerSettings: MarkerSettings(
                    isVisible: true,
                    width: 8.5,
                    height: 8.5,
                    borderWidth: 1.8,
                    borderColor: c.card,
                  ),
                  animationDuration: 360,
                ),
            ],
          ),
        ),
      ],
    );
  }
}

class _ContextLegendItem extends StatelessWidget {
  const _ContextLegendItem({
    required this.color,
    required this.label,
    this.isDot = false,
  });

  final Color color;
  final String label;
  final bool isDot;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (isDot)
          Container(
            width: 6.5,
            height: 6.5,
            decoration: BoxDecoration(
              color: color,
              shape: BoxShape.circle,
            ),
          )
        else
          Container(
            width: 11,
            height: 2,
            decoration: BoxDecoration(
              color: color,
              borderRadius: BorderRadius.circular(1),
            ),
          ),
        const SizedBox(width: 5),
        Text(
          label,
          style: TextStyle(
            fontSize: 10.5,
            color: c.textTertiary,
            fontWeight: FontWeight.w500,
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
                [
                  '入 ${formatTokens(m.inputTokens, empty: '0')}',
                  '出 ${formatTokens(m.outputTotal, empty: '0')}',
                  '命中率 ${formatPercent(m.effectiveCacheHitRate)}',
                  if (m.avgTtftMs != null && m.avgTtftMs! > 0)
                    '首字 ${formatTtftMs(m.avgTtftMs)}',
                  if (m.avgTps != null && m.avgTps! > 0)
                    formatTps(m.avgTps),
                ].join(' · '),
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
                        if (m.avgTps != null && m.avgTps! > 0)
                          formatTps(m.avgTps),
                        if (m.avgTtftMs != null && m.avgTtftMs! > 0)
                          '首字 ${formatTtftMs(m.avgTtftMs)}',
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
    // 用 Stack 叠放左侧竖向连线替代 IntrinsicHeight，避免滚动时二次测量高度。
    return Stack(
      children: [
        Positioned(
          left: 9.25,
          top: 0,
          height: 14,
          width: 1.5,
          child: ColoredBox(color: c.divider),
        ),
        Positioned(
          left: 6,
          top: 14,
          child: StatusDot(state: child.state, size: 8),
        ),
        if (!isLast)
          Positioned(
            left: 9.25,
            top: 22,
            bottom: 0,
            width: 1.5,
            child: ColoredBox(color: c.divider),
          ),
        Padding(
          padding: EdgeInsets.fromLTRB(28, 0, 0, isLast ? 0 : 8),
          child: Container(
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
    );
  }
}
