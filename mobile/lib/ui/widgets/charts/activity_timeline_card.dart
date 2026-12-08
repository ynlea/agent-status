import 'package:flutter/material.dart';

import '../../../domain/formatters.dart';
import '../../../domain/models.dart';
import '../../../theme/qingya_theme.dart';
import '../common/agent_icon.dart';
import '../common/dashboard_card.dart';

/// 状态流转时间线（接入 GET /api/v1/history）：
/// - 默认过滤无意义的空闲切换与纯重复状态跳动，聚焦确认原因、完成摘要与耗时；
/// - 在单会话详情模式（singleSession=true）下隐藏重复的会话名/设备/项目行。
class ActivityTimelineCard extends StatelessWidget {
  const ActivityTimelineCard({
    super.key,
    required this.entries,
    this.title = '状态记录',
    this.subtitle = '关键状态与完成摘要',
    this.maxItems = 8,
    this.onTapEntry,
    this.compact = false,
    this.embedded = false,
    this.fullText = false,
    this.filterNoise = true,
    this.singleSession = false,
    this.sessionTitle,
  });

  final List<HistoryEntry> entries;
  final String title;
  final String? subtitle;
  final int maxItems;
  final void Function(HistoryEntry entry)? onTapEntry;
  final bool compact;
  final bool embedded;
  final bool fullText;
  final bool filterNoise;
  final bool singleSession;
  final String? sessionTitle;

  /// 过滤低价值状态噪音：默认丢弃转为空闲及无实质信息的来回跳动，保留确认、完成与首条启动节点。
  static List<HistoryEntry> selectMeaningfulEntries(
    List<HistoryEntry> entries, {
    bool filterNoise = true,
  }) {
    if (!filterNoise || entries.isEmpty) return entries;
    final kept = <HistoryEntry>[];
    for (final e in entries) {
      if (e.toState == SessionState.idle) continue;
      final hasSubstance = e.toState == SessionState.confirm ||
          e.toState == SessionState.done ||
          e.detail.trim().isNotEmpty ||
          e.durationSec > 0 ||
          e.fromState == null;
      if (!hasSubstance) continue;
      if (kept.isNotEmpty) {
        final prev = kept.last;
        final sameEmptyTransition = prev.sessionId == e.sessionId &&
            prev.toState == e.toState &&
            prev.detail.trim().isEmpty &&
            e.detail.trim().isEmpty &&
            prev.durationSec == 0 &&
            e.durationSec == 0;
        if (sameEmptyTransition) continue;
      }
      kept.add(e);
    }
    if (kept.isNotEmpty) return kept;
    final nonIdle =
        entries.where((e) => e.toState != SessionState.idle).toList();
    return nonIdle.isNotEmpty ? nonIdle.take(2).toList() : entries.take(1).toList();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final filtered = selectMeaningfulEntries(
      entries,
      filterNoise: filterNoise,
    );
    final list = filtered.take(maxItems).toList();
    final content = list.isEmpty
        ? Padding(
            padding: const EdgeInsets.symmetric(vertical: 24),
            child: Center(
              child: Text(
                '暂无关键状态记录',
                style: TextStyle(fontSize: 12, color: c.textTertiary),
              ),
            ),
          )
        : Column(
            children: [
              for (var i = 0; i < list.length; i++)
                _TimelineRow(
                  entry: list[i],
                  isLast: i == list.length - 1,
                  fullText: fullText,
                  singleSession: singleSession,
                  sessionTitle: sessionTitle,
                  onTap: onTapEntry == null
                      ? null
                      : () => onTapEntry!(list[i]),
                ),
            ],
          );

    if (embedded) return content;

    return DashboardCard(
      title: title,
      subtitle: subtitle,
      padding: EdgeInsets.all(compact ? 14 : 16),
      child: content,
    );
  }
}

class _TimelineRow extends StatelessWidget {
  const _TimelineRow({
    required this.entry,
    required this.isLast,
    this.fullText = false,
    this.singleSession = false,
    this.sessionTitle,
    this.onTap,
  });

  final HistoryEntry entry;
  final bool isLast;
  final bool fullText;
  final bool singleSession;
  final String? sessionTitle;
  final VoidCallback? onTap;

  String _fallbackStateNote(SessionState to) => switch (to) {
        SessionState.confirm => '等待你的确认',
        SessionState.working => '开始处理任务',
        SessionState.done => '本轮执行完成',
        SessionState.idle => '会话转为空闲',
      };

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final toColor = c.stateColor(entry.toState);
    final detailText = entry.detail.trim();
    final rawTitle = entry.title.trim();
    final cleanSessionTitle = (sessionTitle ?? '').trim();

    final primaryText = singleSession
        ? (detailText.isNotEmpty
            ? detailText
            : (entry.message.trim().isNotEmpty &&
                    entry.message.trim() != cleanSessionTitle &&
                    entry.message.trim() != entry.displayName.trim()
                ? entry.message.trim()
                : _fallbackStateNote(entry.toState)))
        : rawTitle;
    final secondaryDetail = !singleSession &&
            detailText.isNotEmpty &&
            detailText != rawTitle
        ? detailText
        : '';
    final machineLabel = entry.machineName.isNotEmpty
        ? entry.machineName
        : entry.machineId;
    final projectLabel = entry.displayName.trim().isNotEmpty &&
            entry.displayName.trim() != rawTitle
        ? entry.displayName.trim()
        : '';
    final metaLine = [
      if (machineLabel.isNotEmpty) machineLabel,
      if (projectLabel.isNotEmpty) projectLabel,
    ].join(' · ');

    return InkWell(
      borderRadius: BorderRadius.circular(8),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 2),
        child: IntrinsicHeight(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // 竖向时间轴圆点与连线
              SizedBox(
                width: 18,
                child: Column(
                  children: [
                    const SizedBox(height: 5),
                    Container(
                      width: 7.5,
                      height: 7.5,
                      decoration: BoxDecoration(
                        color: toColor,
                        shape: BoxShape.circle,
                      ),
                    ),
                    if (!isLast)
                      Expanded(
                        child: Container(
                          width: 1.5,
                          margin: const EdgeInsets.only(top: 4),
                          color: c.divider,
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Padding(
                  padding: EdgeInsets.only(bottom: isLast ? 2 : 10),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          if (!singleSession && entry.fromState != null) ...[
                            Text(
                              entry.fromState!.labelZh,
                              style: TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w600,
                                color: c.stateColor(entry.fromState!),
                              ),
                            ),
                            Padding(
                              padding:
                                  const EdgeInsets.symmetric(horizontal: 4),
                              child: Icon(
                                Icons.arrow_forward_rounded,
                                size: 11,
                                color: c.textTertiary,
                              ),
                            ),
                          ],
                          Text(
                            entry.toState.labelZh,
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w700,
                              color: toColor,
                            ),
                          ),
                          if (entry.durationSec > 0) ...[
                            const SizedBox(width: 6),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 5.5,
                                vertical: 1,
                              ),
                              decoration: BoxDecoration(
                                color: c.surfaceSubtle,
                                borderRadius:
                                    BorderRadius.circular(QingyaRadius.pill),
                              ),
                              child: Text(
                                '耗时 ${formatDurationSeconds(entry.durationSec)}',
                                style: TextStyle(
                                  fontSize: 10,
                                  fontWeight: FontWeight.w500,
                                  color: c.textSecondary,
                                  fontFeatures: kTabularFigures,
                                ),
                              ),
                            ),
                          ],
                          if (!singleSession) ...[
                            const SizedBox(width: 6),
                            AgentIcon(agent: entry.agent, size: 13),
                            const SizedBox(width: 4),
                            Flexible(
                              child: Text(
                                agentDisplayName(entry.agent),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w600,
                                  color: c.agentColor(entry.agent),
                                ),
                              ),
                            ),
                          ] else
                            const Spacer(),
                          if (!singleSession) const SizedBox(width: 6),
                          Text(
                            formatRelativeTime(entry.at, empty: ''),
                            style: TextStyle(
                              fontSize: 10.5,
                              color: c.textTertiary,
                              fontFeatures: kTabularFigures,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 3),
                      Text(
                        primaryText,
                        maxLines: fullText ? null : 2,
                        overflow: fullText
                            ? TextOverflow.visible
                            : TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: singleSession && detailText.isEmpty
                              ? FontWeight.w500
                              : FontWeight.w600,
                          color: singleSession && detailText.isEmpty
                              ? c.textSecondary
                              : c.textPrimary,
                          height: 1.4,
                        ),
                      ),
                      if (secondaryDetail.isNotEmpty) ...[
                        const SizedBox(height: 2),
                        Text(
                          secondaryDetail,
                          maxLines: fullText ? null : 2,
                          overflow: fullText
                              ? TextOverflow.visible
                              : TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 11.5,
                            color: c.textSecondary,
                            height: 1.35,
                          ),
                        ),
                      ],
                      if (!singleSession && metaLine.isNotEmpty) ...[
                        const SizedBox(height: 2),
                        Text(
                          metaLine,
                          maxLines: fullText ? null : 1,
                          overflow: fullText
                              ? TextOverflow.visible
                              : TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 11,
                            color: c.textTertiary,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
