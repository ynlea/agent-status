import 'package:animations/animations.dart';
import 'package:flutter/material.dart';

import '../../../theme/qingya_motion.dart';
import '../../../theme/qingya_theme.dart';
import '../common/smooth_scroll.dart';

/// 桌面端主从双栏（Master-Detail）触发阈值：按内容区可用宽度判定，窄屏自动回退卡片流与详情抽屉。
const double kQingyaMasterDetailMinWidth = 860.0;

/// 轻芽桌面端通用主从双栏工作区容器：
/// - 左侧为低对比度收拢列表轨（独立滚动 + 可选底部新增入口），彻底消除多列卡片与“开关墙”
/// - 右侧为常驻详情工作区（独立滚动 + 切换柔和过渡），点击左侧即刻切换
class WorkspaceMasterDetailShell extends StatelessWidget {
  const WorkspaceMasterDetailShell({
    super.key,
    required this.railTitle,
    this.railLegend,
    required this.itemCount,
    required this.itemBuilder,
    this.railFooter,
    required this.detail,
    this.detailKey,
    this.railWidth,
  });

  final String railTitle;
  final Widget? railLegend;
  final int itemCount;
  final IndexedWidgetBuilder itemBuilder;
  final Widget? railFooter;
  final Widget detail;
  final Key? detailKey;
  final double? railWidth;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final railBg = c.isDark
        ? c.scaffold.withValues(alpha: 0.78)
        : c.surfaceSubtle.withValues(alpha: 0.54);

    return LayoutBuilder(
      builder: (context, constraints) {
        final effectiveRailWidth = railWidth ??
            (constraints.maxWidth >= 1440
                ? 304.0
                : (constraints.maxWidth >= 1120 ? 280.0 : 256.0));

        return Container(
          decoration: BoxDecoration(
            color: c.card,
            borderRadius: BorderRadius.circular(QingyaRadius.md),
            border: Border.all(color: c.hairline, width: 1),
            boxShadow: c.cardShadow,
          ),
          clipBehavior: Clip.antiAlias,
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // 左侧精简导航轨
              SizedBox(
                width: effectiveRailWidth,
                child: ColoredBox(
                  color: railBg,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Padding(
                        padding: const EdgeInsets.fromLTRB(14, 12, 12, 8),
                        child: Row(
                          children: [
                            Expanded(
                              child: Text(
                                railTitle,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w600,
                                  color: c.textTertiary,
                                  fontFeatures: kTabularFigures,
                                ),
                              ),
                            ),
                            if (railLegend != null) ...[
                              const SizedBox(width: 8),
                              railLegend!,
                            ],
                          ],
                        ),
                      ),
                      Divider(
                        height: 1,
                        thickness: 1,
                        color: c.divider.withValues(alpha: 0.8),
                      ),
                      Expanded(
                        child: QingyaScrollHost(
                          builder: (context, ctrl) => ListView.separated(
                            controller: ctrl,
                            physics: qingyaScrollPhysics(),
                            padding: const EdgeInsets.fromLTRB(8, 8, 8, 12),
                            itemCount: itemCount,
                            separatorBuilder: (_, __) =>
                                const SizedBox(height: 4),
                            itemBuilder: itemBuilder,
                          ),
                        ),
                      ),
                      if (railFooter != null) ...[
                        Divider(
                          height: 1,
                          thickness: 1,
                          color: c.divider.withValues(alpha: 0.85),
                        ),
                        Padding(
                          padding: const EdgeInsets.fromLTRB(10, 8, 10, 10),
                          child: railFooter!,
                        ),
                      ],
                    ],
                  ),
                ),
              ),
              Container(width: 1, color: c.hairline),
              // 右侧常驻详情工作区
              Expanded(
                child: ColoredBox(
                  color: c.card,
                  child: QingyaSharedAxisSwitcher(
                    transitionType: SharedAxisTransitionType.vertical,
                    duration: QingyaMotion.fast,
                    fillAvailableSpace: true,
                    child: KeyedSubtree(
                      key: detailKey,
                      child: detail,
                    ),
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

/// 主从双栏左侧列表项：无大开关噪声，采用选中浮卡 + 2.5px 左侧色条表达焦点状态。
class WorkspaceMasterRailTile extends StatefulWidget {
  const WorkspaceMasterRailTile({
    super.key,
    required this.leading,
    required this.title,
    this.titleTrailing,
    required this.subtitle,
    this.subtitleColor,
    this.trailing,
    required this.selected,
    this.accentColor,
    required this.onTap,
  });

  final Widget leading;
  final String title;
  final Widget? titleTrailing;
  final String subtitle;
  final Color? subtitleColor;
  final Widget? trailing;
  final bool selected;
  final Color? accentColor;
  final VoidCallback onTap;

  @override
  State<WorkspaceMasterRailTile> createState() =>
      _WorkspaceMasterRailTileState();
}

class _WorkspaceMasterRailTileState extends State<WorkspaceMasterRailTile> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final accent = widget.accentColor ?? c.done;
    final bgColor = widget.selected
        ? c.card
        : (_hovered
            ? c.surfaceHover.withValues(alpha: c.isDark ? 0.55 : 0.72)
            : Colors.transparent);
    final borderColor = widget.selected
        ? c.hairline
        : Colors.transparent;

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        child: AnimatedContainer(
          duration: QingyaMotion.duration(context, QingyaMotion.fast),
          curve: Curves.easeOut,
          decoration: BoxDecoration(
            color: bgColor,
            borderRadius: BorderRadius.circular(QingyaRadius.sm + 1),
            border: Border.all(color: borderColor, width: 1),
            boxShadow: widget.selected ? c.cardShadow : null,
          ),
          child: Stack(
            children: [
              if (widget.selected)
                Positioned(
                  left: 0,
                  top: 10,
                  bottom: 10,
                  child: Container(
                    width: 2.5,
                    decoration: BoxDecoration(
                      color: accent,
                      borderRadius: const BorderRadius.horizontal(
                        right: Radius.circular(2),
                      ),
                    ),
                  ),
                ),
              Padding(
                padding: const EdgeInsets.fromLTRB(10, 9, 10, 9),
                child: Row(
                  children: [
                    widget.leading,
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Row(
                            children: [
                              Flexible(
                                child: Text(
                                  widget.title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 13,
                                    fontWeight: widget.selected
                                        ? FontWeight.w600
                                        : FontWeight.w500,
                                    color: c.textPrimary,
                                    letterSpacing: -0.1,
                                  ),
                                ),
                              ),
                              if (widget.titleTrailing != null) ...[
                                const SizedBox(width: 5),
                                widget.titleTrailing!,
                              ],
                            ],
                          ),
                          const SizedBox(height: 2.5),
                          Text(
                            widget.subtitle,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11.5,
                              color: widget.subtitleColor ?? c.textTertiary,
                              fontFeatures: kTabularFigures,
                            ),
                          ),
                        ],
                      ),
                    ),
                    if (widget.trailing != null) ...[
                      const SizedBox(width: 8),
                      widget.trailing!,
                    ],
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 左侧列表轨底部轻量新增按钮（替代卡片网格末尾的虚线占位卡）。
class WorkspaceRailFooterButton extends StatelessWidget {
  const WorkspaceRailFooterButton({
    super.key,
    required this.label,
    required this.onTap,
    this.icon = Icons.add_rounded,
  });

  final String label;
  final VoidCallback onTap;
  final IconData icon;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(QingyaRadius.sm),
        hoverColor: c.surfaceHover.withValues(alpha: c.isDark ? 0.65 : 0.8),
        child: Container(
          height: 34,
          padding: const EdgeInsets.symmetric(horizontal: 10),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(QingyaRadius.sm),
            border: Border.all(
              color: c.hairline.withValues(alpha: 0.9),
              width: 1,
            ),
            color: c.card.withValues(alpha: c.isDark ? 0.5 : 0.72),
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(icon, size: 15, color: c.textSecondary),
              const SizedBox(width: 6),
              Text(
                label,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w500,
                  color: c.textSecondary,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 左侧列表项右侧微型状态圆点（替代实体开关）：支持呼吸在线、实心就绪、柔和关闭三种视觉强度。
class WorkspaceRailStatusDot extends StatelessWidget {
  const WorkspaceRailStatusDot({
    super.key,
    required this.color,
    this.filled = true,
    this.breathing = false,
    this.size = 6.5,
    this.tooltip,
  });

  final Color color;
  final bool filled;
  final bool breathing;
  final double size;
  final String? tooltip;

  @override
  Widget build(BuildContext context) {
    final Widget dot;
    if (breathing) {
      dot = QingyaBreathingDot(color: color, size: size);
    } else if (filled) {
      dot = Container(
        width: size,
        height: size,
        decoration: BoxDecoration(
          color: color,
          shape: BoxShape.circle,
        ),
      );
    } else {
      dot = Container(
        width: size,
        height: size,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          border: Border.all(color: color, width: 1.25),
        ),
      );
    }

    if (tooltip == null || tooltip!.isEmpty) return dot;
    return Tooltip(
      message: tooltip!,
      waitDuration: const Duration(milliseconds: 350),
      child: Padding(
        padding: const EdgeInsets.all(2),
        child: dot,
      ),
    );
  }
}

/// 详情工作区自适应网格列表：
/// - 宽屏（可用宽度 >= [twoColumnMinWidth]）自动排布为等高双列卡片，充分利用大屏横向空间且缩短标题到开关的扫视距离
/// - 窄屏或移动端抽屉自动收敛为单列分组卡片，保持紧凑易读
class WorkspaceResponsiveTileGrid extends StatelessWidget {
  const WorkspaceResponsiveTileGrid({
    super.key,
    required this.itemCount,
    required this.itemBuilder,
    this.twoColumnMinWidth = 760.0,
    this.spacing = 10.0,
    this.singleColumnPadding = EdgeInsets.zero,
  });

  final int itemCount;
  final IndexedWidgetBuilder itemBuilder;
  final double twoColumnMinWidth;
  final double spacing;
  final EdgeInsetsGeometry singleColumnPadding;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final cardBg = c.surfaceSubtle.withValues(alpha: c.isDark ? 0.42 : 0.62);
    final cardBorder = Border.all(
      color: c.hairline.withValues(alpha: 0.72),
      width: 0.8,
    );

    return LayoutBuilder(
      builder: (context, constraints) {
        final useTwoCols =
            constraints.maxWidth >= twoColumnMinWidth && itemCount >= 2;

        if (!useTwoCols) {
          return Container(
            padding: singleColumnPadding,
            decoration: BoxDecoration(
              color: cardBg,
              borderRadius: BorderRadius.circular(QingyaRadius.md),
              border: cardBorder,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (var i = 0; i < itemCount; i++) ...[
                  if (i > 0) Divider(height: 1, color: c.divider),
                  itemBuilder(context, i),
                ],
              ],
            ),
          );
        }

        final rowCount = (itemCount + 1) ~/ 2;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (var r = 0; r < rowCount; r++) ...[
              if (r > 0) SizedBox(height: spacing),
              IntrinsicHeight(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (var col = 0; col < 2; col++) ...[
                      if (col > 0) SizedBox(width: spacing),
                      Expanded(
                        child: () {
                          final idx = r * 2 + col;
                          if (idx >= itemCount) return const SizedBox.shrink();
                          return Container(
                            padding: singleColumnPadding,
                            decoration: BoxDecoration(
                              color: cardBg,
                              borderRadius:
                                  BorderRadius.circular(QingyaRadius.md),
                              border: cardBorder,
                            ),
                            alignment: Alignment.centerLeft,
                            child: itemBuilder(context, idx),
                          );
                        }(),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ],
        );
      },
    );
  }
}
