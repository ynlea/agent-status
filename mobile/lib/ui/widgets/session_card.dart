import 'package:flutter/material.dart';

import '../../domain/formatters.dart';
import '../../domain/models.dart';
import '../../theme/qingya_theme.dart';
import 'common/dashboard_card.dart';
import 'common/glass_surface.dart';

/// 通透简洁会话卡：去掉厚重左侧竖色条与双层套框，优先展示人类可读状态、短项目名、友好设备名与核心数据。
class SessionCard extends StatelessWidget {
  const SessionCard({
    super.key,
    required this.session,
    this.onTap,
    this.selected = false,
    this.subagentCount = 0,
    this.compact = false,
  });

  final Session session;
  final VoidCallback? onTap;
  final bool selected;
  final int subagentCount;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final stateColor = c.stateColor(session.state);
    final isUrgent = session.state == SessionState.confirm;
    final projectName = shortProjectName(session);
    final machineLabel = (session.machineName ?? '').trim().isNotEmpty
        ? session.machineName!.trim()
        : session.machineId;
    final metaSubtitle = [
      if (projectName.isNotEmpty && projectName != session.title.trim())
        projectName,
      if (machineLabel.isNotEmpty) machineLabel,
    ].join(' · ');

    final bg = isUrgent
        ? Color.lerp(c.card, c.confirm, c.isDark ? 0.08 : 0.035)!
        : c.card;

    return QingyaTapScale(
      onTap: onTap,
      child: Container(
        decoration: BoxDecoration(
          color: bg,
          borderRadius: BorderRadius.circular(QingyaRadius.md),
          border: Border.all(
            color: selected
                ? c.primary
                : (isUrgent
                    ? stateColor.withValues(alpha: c.isDark ? 0.42 : 0.30)
                    : c.hairline),
            width: selected ? 1.5 : 1.0,
          ),
          boxShadow: c.cardShadow,
        ),
        clipBehavior: Clip.antiAlias,
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            hoverColor: c.surfaceSubtle.withValues(alpha: 0.45),
            onTap: onTap,
            child: Padding(
              padding: EdgeInsets.all(compact ? 14 : 16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      // 顶行：状态胶囊 + 渠道色点名称 + 相对时间
                      Row(
                        children: [
                          StateBadge(state: session.state, compact: true),
                          const SizedBox(width: 10),
                          Expanded(
                            child: AgentBadge(
                              agent: session.agent,
                              compact: true,
                            ),
                          ),
                          const SizedBox(width: 8),
                          Text(
                            formatRelativeTime(session.updatedAt, empty: '刚刚'),
                            style: TextStyle(
                              fontSize: 11.5,
                              color: c.textTertiary,
                              fontFeatures: kTabularFigures,
                            ),
                          ),
                        ],
                      ),
                      if (isUrgent &&
                          session.attentionReason.trim().isNotEmpty) ...[
                        const SizedBox(height: 8),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 9,
                            vertical: 4,
                          ),
                          decoration: BoxDecoration(
                            color: c.confirmSoft,
                            borderRadius: BorderRadius.circular(QingyaRadius.xs),
                          ),
                          child: Text(
                            session.attentionReason.trim(),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w600,
                              color: c.confirm,
                            ),
                          ),
                        ),
                      ],
                      SizedBox(height: compact ? 8 : 10),
                      // 会话主标题（带醒目确认原因时限制为 1 行，确保固定高度卡片不溢出）
                      Text(
                        session.title,
                        maxLines: (compact ||
                                (isUrgent &&
                                    session.attentionReason.trim().isNotEmpty))
                            ? 1
                            : 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 14.5,
                          fontWeight: FontWeight.w600,
                          color: c.textPrimary,
                          height: 1.35,
                        ),
                      ),
                      if (metaSubtitle.isNotEmpty) ...[
                        const SizedBox(height: 4),
                        Text(
                          metaSubtitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12,
                            color: c.textSecondary,
                            height: 1.3,
                          ),
                        ),
                      ],
                    ],
                  ),
                  SizedBox(height: compact ? 10 : 12),
                  // 底部轻量化指标行（使用 Wrap 彻底避免窄屏溢出）
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      Expanded(
                        child: Wrap(
                          spacing: 12,
                          runSpacing: 4,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            _MetaTag(
                              icon: Icons.schedule_rounded,
                              label: formatDurationShort(session.startedAt),
                            ),
                            if ((session.realUsage ?? 0) > 0)
                              _MetaTag(
                                icon: Icons.toll_rounded,
                                label: formatTokens(session.realUsage),
                              ),
                            if (subagentCount > 0)
                              _MetaTag(
                                icon: Icons.account_tree_outlined,
                                label: '$subagentCount 子会话',
                                accent: c.primary,
                              ),
                          ],
                        ),
                      ),
                      if (onTap != null)
                        Icon(
                          Icons.chevron_right_rounded,
                          size: 17,
                          color: c.textTertiary,
                        ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _MetaTag extends StatelessWidget {
  const _MetaTag({
    required this.icon,
    required this.label,
    this.accent,
  });

  final IconData icon;
  final String label;
  final Color? accent;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final fg = accent ?? c.textTertiary;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 13, color: fg.withValues(alpha: 0.85)),
        const SizedBox(width: 4),
        Text(
          label,
          style: TextStyle(
            fontSize: 11.5,
            fontWeight: FontWeight.w500,
            color: fg,
            fontFeatures: kTabularFigures,
          ),
        ),
      ],
    );
  }
}

String formatSessionDuration(DateTime? startedAt, {DateTime? now}) =>
    formatDurationShort(startedAt, now: now);

String formatSessionTokens(int? realUsage) => formatTokens(realUsage);
