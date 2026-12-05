import 'package:flutter/material.dart';

import '../../domain/formatters.dart';
import '../../domain/models.dart';
import '../../theme/qingya_theme.dart';
import 'common/dashboard_card.dart';

/// 现代紧凑会话卡：左侧 3px 状态色条 + 清晰三层信息（状态/代理/设备、标题/路径、时长/用量/子会话）。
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

  String get _displayPath {
    final full = session.cwd.trim();
    if (full.isNotEmpty) return full;
    final value = session.displayName.trim();
    if (value.isEmpty) return session.sessionId;
    return value.startsWith('/') ? value : '/$value';
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final stateColor = c.stateColor(session.state);
    final isUrgent = session.state == SessionState.confirm;
    final bg = isUrgent
        ? Color.lerp(c.card, c.confirmSoft, c.isDark ? 0.35 : 0.42)!
        : c.card;

    return Material(
      color: Colors.transparent,
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        hoverColor: c.surfaceHover.withValues(alpha: 0.45),
        onTap: onTap,
        child: Container(
          decoration: BoxDecoration(
            color: bg,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(
              color: selected
                  ? c.primary
                  : (isUrgent
                      ? stateColor.withValues(alpha: 0.38)
                      : c.border),
              width: selected ? 1.4 : 1,
            ),
          ),
          clipBehavior: Clip.antiAlias,
          child: IntrinsicHeight(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                // 左侧语义色条，一眼识别紧急度
                Container(width: 3.5, color: stateColor),
                Expanded(
                  child: Padding(
                    padding: EdgeInsets.fromLTRB(
                      12,
                      compact ? 9 : 11,
                      10,
                      compact ? 9 : 11,
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Row(
                              children: [
                                StateBadge(state: session.state, compact: true),
                                const SizedBox(width: 6),
                                AgentBadge(agent: session.agent, compact: true),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: Text(
                                    session.machineName ?? session.machineId,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      fontWeight: FontWeight.w500,
                                      color: c.textSecondary,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 6),
                                Text(
                                  formatRelativeTime(
                                    session.updatedAt,
                                    empty: '刚刚',
                                  ),
                                  style: TextStyle(
                                    fontSize: 11,
                                    color: c.textTertiary,
                                    fontFeatures: kTabularFigures,
                                  ),
                                ),
                              ],
                            ),
                            SizedBox(height: compact ? 6 : 7),
                            if (isUrgent &&
                                session.attentionReason.trim().isNotEmpty) ...[
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 7,
                                  vertical: 2,
                                ),
                                decoration: BoxDecoration(
                                  color: stateColor.withValues(alpha: 0.14),
                                  borderRadius: BorderRadius.circular(5),
                                ),
                                child: Text(
                                  session.attentionReason.trim(),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 11,
                                    fontWeight: FontWeight.w600,
                                    color: stateColor,
                                  ),
                                ),
                              ),
                              const SizedBox(height: 5),
                            ],
                            Text(
                              session.title,
                              maxLines: compact ? 1 : 2,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 13.5,
                                fontWeight: FontWeight.w700,
                                color: c.textPrimary,
                                height: 1.3,
                              ),
                            ),
                            const SizedBox(height: 3),
                            Text(
                              _displayPath,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 11.5,
                                color: c.textTertiary,
                                height: 1.25,
                              ),
                            ),
                            const SizedBox(height: 8),
                          ],
                        ),
                        Row(
                          children: [
                            _MetaTag(
                              icon: Icons.schedule_rounded,
                              label: formatDurationShort(session.startedAt),
                            ),
                            const SizedBox(width: 10),
                            _MetaTag(
                              icon: Icons.toll_rounded,
                              label: formatTokens(session.realUsage),
                            ),
                            if (subagentCount > 0) ...[
                              const SizedBox(width: 10),
                              _MetaTag(
                                icon: Icons.account_tree_outlined,
                                label: '$subagentCount 子会话',
                                accent: c.primary,
                              ),
                            ],
                            if (session.isInferred) ...[
                              const SizedBox(width: 10),
                              _MetaTag(
                                icon: Icons.visibility_outlined,
                                label: '文件推断',
                                accent: c.textTertiary,
                              ),
                            ],
                            const Spacer(),
                            if (onTap != null)
                              Icon(
                                Icons.chevron_right_rounded,
                                size: 16,
                                color: c.textTertiary,
                              ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
              ],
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
    final fg = accent ?? c.textSecondary;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 12.5, color: fg.withValues(alpha: 0.8)),
        const SizedBox(width: 3),
        Text(
          label,
          style: TextStyle(
            fontSize: 11,
            fontWeight: FontWeight.w600,
            color: fg,
            fontFeatures: kTabularFigures,
          ),
        ),
      ],
    );
  }
}

/// 兼容旧调用方的格式化导出。
String formatSessionDuration(DateTime? startedAt, {DateTime? now}) =>
    formatDurationShort(startedAt, now: now);

String formatSessionTokens(int? realUsage) => formatTokens(realUsage);
