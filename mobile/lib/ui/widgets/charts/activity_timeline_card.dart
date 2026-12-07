import 'package:flutter/material.dart';

import '../../../domain/formatters.dart';
import '../../../domain/models.dart';
import '../../../theme/qingya_theme.dart';
import '../common/agent_icon.dart';
import '../common/dashboard_card.dart';

/// 实时状态流转时间线（接入 GET /api/v1/history）。
class ActivityTimelineCard extends StatelessWidget {
  const ActivityTimelineCard({
    super.key,
    required this.entries,
    this.title = '实时动态',
    this.subtitle = '跨设备状态流转记录',
    this.maxItems = 8,
    this.onTapEntry,
    this.compact = false,
    this.embedded = false,
    this.fullText = false,
  });

  final List<HistoryEntry> entries;
  final String title;
  final String? subtitle;
  final int maxItems;
  final void Function(HistoryEntry entry)? onTapEntry;
  final bool compact;
  final bool embedded;
  final bool fullText;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final list = entries.take(maxItems).toList();
    final content = list.isEmpty
        ? Padding(
            padding: const EdgeInsets.symmetric(vertical: 24),
            child: Center(
              child: Text(
                '暂无状态变更记录',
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
    this.onTap,
  });

  final HistoryEntry entry;
  final bool isLast;
  final bool fullText;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final toColor = c.stateColor(entry.toState);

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
                          if (entry.fromState != null) ...[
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
                          const SizedBox(width: 6),
                          AgentIcon(agent: entry.agent, size: 13),
                          const SizedBox(width: 4),
                          Text(
                            agentDisplayName(entry.agent),
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w600,
                              color: c.agentColor(entry.agent),
                            ),
                          ),
                          const Spacer(),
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
                        entry.title,
                        maxLines: fullText ? null : 2,
                        overflow: fullText
                            ? TextOverflow.visible
                            : TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                          color: c.textPrimary,
                          height: 1.4,
                        ),
                      ),
                      const SizedBox(height: 1),
                      Text(
                        [
                          if (entry.machineName.isNotEmpty)
                            entry.machineName
                          else
                            entry.machineId,
                          if (entry.displayName.isNotEmpty) entry.displayName,
                        ].join(' · '),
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
