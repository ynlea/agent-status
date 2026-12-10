import 'package:flutter/material.dart';

import '../../domain/formatters.dart';
import '../../domain/models.dart';
import '../../theme/qingya_motion.dart';
import '../../theme/qingya_theme.dart';
import 'common/dashboard_card.dart';
import 'common/glass_surface.dart';

/// 轻芽紧致层次感实时会话卡：
/// - 按实际内容自然收紧高度（告别固定空洞），同行由外层 IntrinsicHeight 自动齐底
/// - 顶部 2px 极细语义色线 + 轻柔胶囊状态标取代厚重侧边条，工作/待确认配克制脉动微点
/// - 底部轻芽虚线发丝分隔线托住时长、用量与子会话指标，手机与桌面双端清爽可读
class SessionCard extends StatefulWidget {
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
  State<SessionCard> createState() => _SessionCardState();
}

class _SessionCardState extends State<SessionCard> {
  final ValueNotifier<bool> _hovered = ValueNotifier<bool>(false);

  @override
  void dispose() {
    _hovered.dispose();
    super.dispose();
  }

  void _setHovered(bool next) {
    if (_hovered.value == next) return;
    if (next) {
      // 滚轮滚动经过卡片时不触发悬停高亮重绘，保持滑动顺滑。
      final scrollable = Scrollable.maybeOf(context);
      if (scrollable != null &&
          scrollable.position.isScrollingNotifier.value) {
        return;
      }
    }
    _hovered.value = next;
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final session = widget.session;
    final stateColor = c.stateColor(session.state);
    final isUrgent = session.state == SessionState.confirm;
    final isWorking = session.state == SessionState.working;
    final isLive = isUrgent || isWorking;

    final projectName = shortProjectName(session);
    final machineLabel = (session.machineName ?? '').trim().isNotEmpty
        ? session.machineName!.trim()
        : session.machineId;
    final metaSubtitle = [
      if (projectName.isNotEmpty && projectName != session.title.trim())
        projectName,
      if (machineLabel.isNotEmpty) machineLabel,
    ].join(' · ');

    final hasUrgentReason =
        isUrgent && session.attentionReason.trim().isNotEmpty;

    final baseBg = isUrgent
        ? Color.lerp(c.card, c.confirm, c.isDark ? 0.075 : 0.03)!
        : c.card;
    final idleBorderColor = widget.selected
        ? c.primary
        : (isUrgent
            ? stateColor.withValues(alpha: c.isDark ? 0.36 : 0.28)
            : c.hairline);
    final hoverBorderColor = widget.selected
        ? c.primary
        : (isLive
            ? stateColor.withValues(alpha: c.isDark ? 0.44 : 0.34)
            : c.cardHoverBorder);
    final Color? topAccentColor = widget.selected
        ? c.primary
        : switch (session.state) {
            SessionState.confirm => c.confirm,
            SessionState.working => c.working.withValues(alpha: 0.92),
            SessionState.done => c.done.withValues(alpha: 0.48),
            SessionState.idle => null,
          };

    final padH = widget.compact ? 12.0 : 14.0;
    final padV = widget.compact ? 10.0 : 11.5;

    final cardContent = Material(
      color: Colors.transparent,
      child: InkWell(
        hoverColor: c.surfaceSubtle.withValues(alpha: 0.36),
        onTap: widget.onTap,
        child: Stack(
          children: [
            if (topAccentColor != null)
              Positioned(
                left: 0,
                right: 0,
                top: 0,
                child: SizedBox(
                  height: isUrgent || widget.selected ? 2.2 : 1.8,
                  child: ColoredBox(color: topAccentColor),
                ),
              ),
            Padding(
              padding: EdgeInsets.fromLTRB(
                padH,
                padV + (topAccentColor != null ? 1.5 : 0.0),
                padH,
                padV - 1,
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      // 第一层：轻胶囊状态指示 + 渠道标 + 相对时间
                      Row(
                        children: [
                          _SessionStateDotLabel(
                            state: session.state,
                            color: stateColor,
                            animate: isLive,
                            pill: isLive,
                          ),
                          Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 7,
                            ),
                            child: Text(
                              '·',
                              style: TextStyle(
                                fontSize: 12,
                                color: c.textTertiary,
                                height: 1.0,
                              ),
                            ),
                          ),
                          Expanded(
                            child: AgentBadge(
                              agent: session.agent,
                              compact: true,
                            ),
                          ),
                          const SizedBox(width: 8),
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
                      if (hasUrgentReason) ...[
                        const SizedBox(height: 6),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 3,
                          ),
                          decoration: BoxDecoration(
                            color: c.confirmSoft,
                            borderRadius:
                                BorderRadius.circular(QingyaRadius.xs),
                          ),
                          child: Text(
                            session.attentionReason.trim(),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w600,
                              color: c.confirm,
                            ),
                          ),
                        ),
                      ],
                      SizedBox(height: widget.compact ? 6 : 7.5),
                      // 第二层：标题做视觉重心 + 项目/设备紧贴其下
                      Text(
                        session.title,
                        maxLines: (widget.compact || hasUrgentReason) ? 1 : 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: widget.compact ? 14 : 14.5,
                          fontWeight: FontWeight.w600,
                          color: c.textPrimary,
                          height: 1.32,
                          letterSpacing: -0.1,
                        ),
                      ),
                      if (metaSubtitle.isNotEmpty) ...[
                        const SizedBox(height: 3),
                        Text(
                          metaSubtitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 11.5,
                            color: c.textSecondary,
                            height: 1.3,
                          ),
                        ),
                      ],
                    ],
                  ),
                  SizedBox(height: widget.compact ? 8 : 10),
                  // 第三层：轻芽虚线发丝分隔线托住轻量化指标行与进入箭头
                  Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const QingyaDashedDivider(),
                      const SizedBox(height: 7.5),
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
                                  label: formatDurationShort(
                                    session.startedAt,
                                  ),
                                ),
                                if ((session.realUsage ?? 0) > 0)
                                  _MetaTag(
                                    icon: Icons.toll_rounded,
                                    label: formatTokens(session.realUsage),
                                    emphasis: true,
                                  ),
                                if (widget.subagentCount > 0)
                                  _MetaTag(
                                    icon: Icons.account_tree_outlined,
                                    label: '${widget.subagentCount} 子会话',
                                    accent: c.primary,
                                  ),
                              ],
                            ),
                          ),
                          if (widget.onTap != null)
                            ValueListenableBuilder<bool>(
                              valueListenable: _hovered,
                              builder: (context, hovered, __) => AnimatedSlide(
                                offset: hovered
                                    ? const Offset(0.14, 0)
                                    : Offset.zero,
                                duration: QingyaMotion.duration(
                                  context,
                                  QingyaMotion.micro,
                                ),
                                curve: QingyaMotion.enterCurve,
                                child: Icon(
                                  Icons.chevron_right_rounded,
                                  size: 16,
                                  color: hovered
                                      ? c.textSecondary
                                      : c.textTertiary,
                                ),
                              ),
                            ),
                        ],
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );

    return MouseRegion(
      onEnter: (_) => _setHovered(true),
      onExit: (_) => _setHovered(false),
      child: QingyaTapScale(
        onTap: widget.onTap,
        child: ValueListenableBuilder<bool>(
          valueListenable: _hovered,
          child: cardContent,
          builder: (context, hovered, child) => AnimatedContainer(
            duration: QingyaMotion.duration(context, QingyaMotion.micro),
            curve: QingyaMotion.enterCurve,
            decoration: BoxDecoration(
              color: baseBg,
              borderRadius: BorderRadius.circular(QingyaRadius.md),
              border: Border.all(
                color: hovered ? hoverBorderColor : idleBorderColor,
                width: widget.selected ? 1.4 : 1.0,
              ),
              boxShadow: hovered ? c.cardHoverShadow : c.cardShadow,
            ),
            clipBehavior: Clip.antiAlias,
            child: (c.isDark && topAccentColor == null)
                ? Stack(
                    children: [
                      child!,
                      Positioned(
                        left: 0,
                        right: 0,
                        top: 0,
                        child: IgnorePointer(
                          child: AnimatedContainer(
                            duration: QingyaMotion.duration(
                              context,
                              QingyaMotion.micro,
                            ),
                            height: 1,
                            color: hovered
                                ? c.topHighlightHover
                                : c.topHighlight,
                          ),
                        ),
                      ),
                    ],
                  )
                : child,
          ),
        ),
      ),
    );
  }
}

class _SessionStateDotLabel extends StatelessWidget {
  const _SessionStateDotLabel({
    required this.state,
    required this.color,
    required this.animate,
    this.pill = false,
  });

  final SessionState state;
  final Color color;
  final bool animate;
  final bool pill;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final content = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        QingyaBreathingDot(
          color: color,
          size: 6,
          breathing: animate,
        ),
        const SizedBox(width: 5),
        Text(
          state.labelZh,
          style: TextStyle(
            fontSize: 11,
            fontWeight: FontWeight.w600,
            color: color,
            height: 1.1,
          ),
        ),
      ],
    );
    if (!pill) return content;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2.5),
      decoration: BoxDecoration(
        color: color.withValues(alpha: c.isDark ? 0.16 : 0.10),
        borderRadius: BorderRadius.circular(QingyaRadius.pill),
      ),
      child: content,
    );
  }
}

class _MetaTag extends StatelessWidget {
  const _MetaTag({
    required this.icon,
    required this.label,
    this.accent,
    this.emphasis = false,
  });

  final IconData icon;
  final String label;
  final Color? accent;
  final bool emphasis;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final fg = accent ?? (emphasis ? c.textSecondary : c.textTertiary);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 12.5, color: fg.withValues(alpha: 0.85)),
        const SizedBox(width: 4),
        Text(
          label,
          style: TextStyle(
            fontSize: 11.5,
            fontWeight: emphasis ? FontWeight.w600 : FontWeight.w500,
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
