import 'package:flutter/material.dart';

import '../../../domain/formatters.dart';
import '../../../domain/models.dart';
import '../../../theme/qingya_theme.dart';
import 'agent_icon.dart';
import 'dashboard_card.dart';

/// 首页「最近活跃会话」单行视图模型（合并实时会话与历史会话去重展示）。
class RecentSessionRowData {
  const RecentSessionRowData({
    required this.machineId,
    required this.machineName,
    required this.agent,
    required this.sessionId,
    required this.title,
    required this.projectName,
    this.liveState,
    this.liveSnippet = '',
    this.isConfirmSnippet = false,
    this.realUsage = 0,
    this.estimatedCostUsd = 0,
    this.priced = false,
    this.turnCount = 0,
    this.durationSec = 0,
    this.activeAt,
  });

  final String machineId;
  final String machineName;
  final String agent;
  final String sessionId;
  final String title;
  final String projectName;
  final SessionState? liveState;
  final String liveSnippet;
  final bool isConfirmSnippet;
  final int realUsage;
  final double estimatedCostUsd;
  final bool priced;
  final int turnCount;
  final int durationSec;
  final DateTime? activeAt;

  bool get isLive => liveState != null && liveState != SessionState.idle;
}

/// 合并实时主会话与历史会话，按「活跃优先级 → 最近更新时间」产出首页高信息密度列表。
List<RecentSessionRowData> buildRecentSessionsList({
  required List<Session> liveSessions,
  required List<SessionHistoryItem> historyItems,
  int limit = 6,
}) {
  final histByKey = <String, SessionHistoryItem>{};
  for (final h in historyItems) {
    if (h.parentSessionId.trim().isNotEmpty) continue;
    histByKey['${h.machineId}|${h.agent.toLowerCase()}|${h.sessionId}'] = h;
  }

  final out = <RecentSessionRowData>[];
  final seen = <String>{};

  final roots = liveSessions.where((s) => s.isRoot).toList()
    ..sort((a, b) {
      final r = a.state.sortRank.compareTo(b.state.sortRank);
      if (r != 0) return r;
      final ta = a.updatedAt?.millisecondsSinceEpoch ?? 0;
      final tb = b.updatedAt?.millisecondsSinceEpoch ?? 0;
      return tb.compareTo(ta);
    });

  for (final s in roots) {
    if (out.length >= limit) break;
    final key = '${s.machineId}|${s.agent.toLowerCase()}|${s.sessionId}';
    if (!seen.add(key)) continue;
    final hist = histByKey[key];
    final project = _shortProjectName(
      s.cwd.isNotEmpty ? s.cwd : (hist?.cwd ?? ''),
      fallbackDisplay: s.displayName,
    );
    final title = _resolveLiveTitle(s, hist, project);
    final snippet = _resolveLiveSnippet(s, title);
    final liveUsage = s.realUsage ?? 0;
    final usage = liveUsage > 0 ? liveUsage : (hist?.metrics.realUsage ?? 0);
    final machine = (s.machineName ?? '').trim().isNotEmpty
        ? s.machineName!.trim()
        : ((hist?.machineName ?? '').trim().isNotEmpty
            ? hist!.machineName.trim()
            : s.machineId);

    out.add(
      RecentSessionRowData(
        machineId: s.machineId,
        machineName: machine,
        agent: s.agent,
        sessionId: s.sessionId,
        title: title,
        projectName: project,
        liveState: s.state,
        liveSnippet: snippet,
        isConfirmSnippet: s.state == SessionState.confirm &&
            s.attentionReason.trim().isNotEmpty,
        realUsage: usage,
        estimatedCostUsd: hist?.metrics.estimatedCostUsd ?? 0,
        priced: hist?.metrics.priced ?? false,
        turnCount: hist?.turnCount ?? 0,
        durationSec: hist?.durationSec ?? 0,
        activeAt: s.updatedAt ?? hist?.lastAt,
      ),
    );
  }

  for (final h in historyItems) {
    if (out.length >= limit) break;
    if (h.parentSessionId.trim().isNotEmpty) continue;
    final key = '${h.machineId}|${h.agent.toLowerCase()}|${h.sessionId}';
    if (!seen.add(key)) continue;
    final project = _shortProjectName(h.cwd);
    final title =
        h.title.trim().isNotEmpty ? h.title.trim() : h.sessionId;
    final machine =
        h.machineName.trim().isNotEmpty ? h.machineName.trim() : h.machineId;
    out.add(
      RecentSessionRowData(
        machineId: h.machineId,
        machineName: machine,
        agent: h.agent,
        sessionId: h.sessionId,
        title: title,
        projectName: project,
        realUsage: h.metrics.realUsage,
        estimatedCostUsd: h.metrics.estimatedCostUsd ?? 0,
        priced: h.metrics.priced,
        turnCount: h.turnCount,
        durationSec: h.durationSec,
        activeAt: h.lastAt,
      ),
    );
  }

  return out;
}

String _resolveLiveTitle(
  Session s,
  SessionHistoryItem? hist,
  String project,
) {
  final msg = s.message.trim();
  if (msg.isNotEmpty && msg.toLowerCase() != project.toLowerCase()) {
    return msg;
  }
  final histTitle = hist?.title.trim() ?? '';
  if (histTitle.isNotEmpty &&
      histTitle.toLowerCase() != project.toLowerCase()) {
    return histTitle;
  }
  if (msg.isNotEmpty) return msg;
  if (s.displayName.trim().isNotEmpty) return s.displayName.trim();
  if (histTitle.isNotEmpty) return histTitle;
  return s.sessionId;
}

String _resolveLiveSnippet(Session s, String title) {
  if (s.state == SessionState.confirm && s.attentionReason.trim().isNotEmpty) {
    return s.attentionReason.trim();
  }
  if (s.state == SessionState.done &&
      s.lastAssistantMessage.trim().isNotEmpty) {
    final cleaned = _compactFirstLine(s.lastAssistantMessage);
    if (cleaned.isNotEmpty &&
        cleaned.toLowerCase() != title.trim().toLowerCase()) {
      return cleaned;
    }
  }
  return '';
}

String _compactFirstLine(String raw) {
  final lines = raw.replaceAll('\r\n', '\n').replaceAll('\r', '\n').split('\n');
  var inFence = false;
  for (final line in lines) {
    var t = line.trim();
    if (t.startsWith('```')) {
      inFence = !inFence;
      continue;
    }
    if (inFence || t.isEmpty) continue;
    t = t
        .replaceFirst(RegExp(r'^[#>*+\-•\s]+'), '')
        .replaceAll('**', '')
        .replaceAll('__', '')
        .replaceAll('`', '')
        .trim();
    if (t.isNotEmpty && t != '---') {
      return t.replaceAll(RegExp(r'\s+'), ' ');
    }
  }
  return '';
}

String _shortProjectName(String cwd, {String fallbackDisplay = ''}) {
  final src = cwd.trim();
  if (src.isNotEmpty) {
    final parts = src
        .replaceAll('\\', '/')
        .split('/')
        .where((e) => e.trim().isNotEmpty)
        .toList();
    if (parts.isNotEmpty) return parts.last;
  }
  final fb = fallbackDisplay.trim();
  if (fb.isNotEmpty && !fb.contains(' ') && fb.length <= 32) {
    return fb;
  }
  return '';
}

/// 首页「最近活跃会话」卡片：替代低信息量的纯状态流水，一条看清会话名、状态与消耗。
class RecentSessionsCard extends StatelessWidget {
  const RecentSessionsCard({
    super.key,
    required this.liveSessions,
    required this.historyItems,
    required this.onTapSession,
    required this.onViewAll,
    this.maxItems = 6,
    this.expandChild = false,
  });

  final List<Session> liveSessions;
  final List<SessionHistoryItem> historyItems;
  final void Function(RecentSessionRowData item) onTapSession;
  final VoidCallback onViewAll;
  final int maxItems;
  final bool expandChild;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final items = buildRecentSessionsList(
      liveSessions: liveSessions,
      historyItems: historyItems,
      limit: maxItems,
    );

    final body = items.isEmpty
        ? Padding(
            padding: const EdgeInsets.symmetric(vertical: 24),
            child: Center(
              child: Text(
                '暂无最近会话记录',
                style: TextStyle(fontSize: 12, color: c.textTertiary),
              ),
            ),
          )
        : Column(
            children: [
              for (var i = 0; i < items.length; i++) ...[
                if (i > 0) const QingyaDashedDivider(horizontalIndent: 2),
                _RecentSessionRow(
                  item: items[i],
                  onTap: () => onTapSession(items[i]),
                ),
              ],
            ],
          );

    return DashboardCard(
      title: '最近活跃会话',
      expandChild: expandChild,
      trailing: TextButton(
        onPressed: onViewAll,
        style: TextButton.styleFrom(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          minimumSize: Size.zero,
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        ),
        child: const Text('全部会话 ›'),
      ),
      child: expandChild
          ? SingleChildScrollView(
              physics: const BouncingScrollPhysics(),
              child: body,
            )
          : body,
    );
  }
}

class _RecentSessionRow extends StatelessWidget {
  const _RecentSessionRow({
    required this.item,
    required this.onTap,
  });

  final RecentSessionRowData item;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final showProject = item.projectName.isNotEmpty &&
        item.projectName.toLowerCase() != item.title.trim().toLowerCase();
    final metaParts = <String>[
      if (showProject) item.projectName,
      if (item.machineName.isNotEmpty) item.machineName,
      if (item.turnCount > 0) '${item.turnCount} 轮',
    ];
    final usageText = item.realUsage > 0
        ? formatTokens(item.realUsage, empty: '')
        : '';
    final costText = item.estimatedCostUsd > 0
        ? formatUsd(item.estimatedCostUsd, priced: item.priced)
        : '';
    final primaryMetric = costText.isNotEmpty ? costText : usageText;
    final secondaryTime = formatRelativeTime(item.activeAt, empty: '');

    return Material(
      color: Colors.transparent,
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        hoverColor: c.surfaceSubtle.withValues(alpha: 0.65),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 4),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.only(top: 1),
                child: Container(
                  width: 26,
                  height: 26,
                  decoration: BoxDecoration(
                    color: c.surfaceSubtle,
                    borderRadius: BorderRadius.circular(7),
                    border: Border.all(
                      color: item.isConfirmSnippet
                          ? c.confirm.withValues(alpha: 0.32)
                          : c.hairline,
                      width: 0.7,
                    ),
                  ),
                  alignment: Alignment.center,
                  child: AgentIcon(agent: item.agent, size: 15),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            item.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                              color: c.textPrimary,
                              height: 1.3,
                            ),
                          ),
                        ),
                        if (item.liveState != null &&
                            item.liveState != SessionState.idle) ...[
                          const SizedBox(width: 6),
                          StateBadge(
                            state: item.liveState!,
                            compact: true,
                          ),
                        ],
                      ],
                    ),
                    if (item.liveSnippet.isNotEmpty) ...[
                      const SizedBox(height: 3),
                      Text(
                        item.liveSnippet,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: item.isConfirmSnippet
                              ? FontWeight.w600
                              : FontWeight.w400,
                          color: item.isConfirmSnippet
                              ? c.confirm
                              : c.textSecondary,
                        ),
                      ),
                    ],
                    if (metaParts.isNotEmpty) ...[
                      const SizedBox(height: 3),
                      Text(
                        metaParts.join(' · '),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11,
                          color: c.textTertiary,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: 10),
              Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  if (primaryMetric.isNotEmpty)
                    Text(
                      primaryMetric,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: c.textPrimary,
                        fontFeatures: kTabularFigures,
                      ),
                    )
                  else if (usageText.isNotEmpty)
                    Text(
                      usageText,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: c.textPrimary,
                        fontFeatures: kTabularFigures,
                      ),
                    ),
                  if (secondaryTime.isNotEmpty) ...[
                    SizedBox(height: primaryMetric.isNotEmpty ? 3 : 2),
                    Text(
                      secondaryTime,
                      style: TextStyle(
                        fontSize: 10.5,
                        color: c.textTertiary,
                        fontFeatures: kTabularFigures,
                      ),
                    ),
                  ],
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
