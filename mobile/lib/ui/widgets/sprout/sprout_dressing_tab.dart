import 'package:flutter/material.dart';

import '../../../domain/sprout_garden.dart';
import '../../../domain/sprout_growth.dart';
import '../../../theme/qingya_motion.dart';
import '../../../theme/qingya_theme.dart';
import '../common/dashboard_card.dart';
import '../common/glass_surface.dart';
import '../common/sprout_art.dart';
import '../common/sprout_living_stage.dart';
import 'sprout_theme_tokens.dart';

/// 花器与徽章实时试穿间（温室器物间）：
/// - 桌面端左侧温室花窗试穿台 + 右侧 4×2 均衡器物/徽章陈列格
/// - 点击已解锁款立即换上，点击未解锁款支持实时试穿预览
/// - 延续温室主舞台配色约定：绿色表示当前使用与成长进度，琥珀色表示试穿/展示徽章，其余保持安静中性
class SproutDressingTab extends StatefulWidget {
  const SproutDressingTab({
    super.key,
    required this.garden,
    required this.live,
    required this.skyPhaseOverride,
    required this.onSkyPhaseChanged,
    required this.onEquipPot,
    required this.onFeatureBadge,
  });

  final SproutGardenSnapshot garden;
  final SproutGrowthState live;
  final GreenhouseSkyPhase? skyPhaseOverride;
  final ValueChanged<GreenhouseSkyPhase?> onSkyPhaseChanged;
  final Future<void> Function(SproutPot pot) onEquipPot;
  final Future<void> Function(SproutBadgeKind? badge) onFeatureBadge;

  @override
  State<SproutDressingTab> createState() => _SproutDressingTabState();
}

class _SproutDressingTabState extends State<SproutDressingTab> {
  int _subTab = 0; // 0: 花器装扮, 1: 里程碑徽章
  bool _subTabReverse = false;
  SproutTheme? _themeFilter;
  SproutVariety? _previewVarietyOverride;
  SproutPot? _previewLockedPot;
  SproutBadgeKind? _previewLockedBadge;

  @override
  void didUpdateWidget(covariant SproutDressingTab oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.garden != widget.garden) {
      if (_previewLockedPot != null &&
          widget.garden.pots
              .any((p) => p.pot == _previewLockedPot && p.unlocked)) {
        _previewLockedPot = null;
      }
      if (_previewLockedBadge != null &&
          widget.garden.badges
              .any((b) => b.badge == _previewLockedBadge && b.unlocked)) {
        _previewLockedBadge = null;
      }
    }
  }

  void _clearLockedPreviews() {
    if (_previewLockedPot == null && _previewLockedBadge == null) return;
    qingyaHapticSelection();
    setState(() {
      _previewLockedPot = null;
      _previewLockedBadge = null;
    });
  }

  Future<void> _handleSelectPot(SproutPotStatus item) async {
    final p = item.pot;
    if (item.unlocked) {
      if (_previewLockedPot != null) {
        setState(() => _previewLockedPot = null);
      }
      if (!item.equipped) {
        await widget.onEquipPot(p);
      }
      return;
    }
    qingyaHapticSelection();
    setState(() {
      _previewLockedPot = _previewLockedPot == p ? null : p;
    });
  }

  Future<void> _handleSelectBadge(SproutBadgeStatus item) async {
    final b = item.badge;
    if (item.unlocked) {
      if (_previewLockedBadge != null) {
        setState(() => _previewLockedBadge = null);
      }
      await widget.onFeatureBadge(item.featured ? null : b);
      return;
    }
    qingyaHapticSelection();
    setState(() {
      _previewLockedBadge = _previewLockedBadge == b ? null : b;
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final tokens = SproutThemeTokens.of(c);
    final garden = widget.garden;
    final unlockedPots = garden.pots.where((p) => p.unlocked).length;
    final unlockedBadges = garden.unlockedBadgeCount;
    final unlockedVarieties = [
      for (final a in garden.almanac)
        if (a.unlocked) a.variety,
    ];
    final effectiveVariety = _previewVarietyOverride ??
        widget.live.variety ??
        (unlockedVarieties.isNotEmpty ? unlockedVarieties.first : null);
    final effectiveStage =
        effectiveVariety != null ? SproutStage.bloom : widget.live.stage;

    final shownPot = _previewLockedPot ?? garden.profile.equippedPot;
    final isPreviewingLockedPot = _previewLockedPot != null;
    final shownBadge = _previewLockedBadge ?? garden.profile.featuredBadge;
    final isPreviewingLockedBadge = _previewLockedBadge != null;
    final hasLockedPreview = isPreviewingLockedPot || isPreviewingLockedBadge;

    Widget buildNoteRow({required String label, required Widget child}) {
      return Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          SizedBox(
            width: 60,
            child: Text(
              label,
              style: TextStyle(fontSize: 12, color: c.textTertiary),
            ),
          ),
          Expanded(child: child),
        ],
      );
    }

    Widget buildLivePreviewCard({required bool compact}) {
      if (compact) {
        return DashboardCard(
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  QingyaGreenhouseWindowStage(
                    stage: effectiveStage,
                    variety: effectiveVariety,
                    pot: shownPot,
                    mood: SproutMood.done,
                    featuredBadge: shownBadge,
                    width: 110,
                    height: 128,
                    skyPhaseOverride: widget.skyPhaseOverride,
                    showCornerMistButton: false,
                    animatePotSwap: true,
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          '实时试穿预览',
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                            color: c.textPrimary,
                          ),
                        ),
                        const SizedBox(height: 5),
                        Text(
                          '花器：${shownPot.labelZh}${isPreviewingLockedPot ? '（试穿）' : ''}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w500,
                            color: isPreviewingLockedPot
                                ? c.working
                                : c.textSecondary,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          '角标：${shownBadge?.labelZh ?? '未佩戴'}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 12, color: c.textTertiary),
                        ),
                        const SizedBox(height: 10),
                        Wrap(
                          spacing: 6,
                          runSpacing: 6,
                          children: [
                            SproutSkyPhaseCycleButton(
                              overridePhase: widget.skyPhaseOverride,
                              onChanged: widget.onSkyPhaseChanged,
                            ),
                            if (hasLockedPreview)
                              SproutCareChipButton(
                                icon: Icons.undo_rounded,
                                label: '恢复',
                                highlighted: true,
                                accent: c.working,
                                onTap: _clearLockedPreviews,
                              ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              if (unlockedVarieties.length > 1) ...[
                const SizedBox(height: 12),
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      for (var i = 0; i < unlockedVarieties.length; i++) ...[
                        if (i > 0) const SizedBox(width: 6),
                        _VarietySwatchChip(
                          variety: unlockedVarieties[i],
                          selected: effectiveVariety == unlockedVarieties[i],
                          onTap: () => setState(
                            () => _previewVarietyOverride = unlockedVarieties[i],
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ],
            ],
          ),
        );
      }

      final cnUnlockedCount = garden.almanac
          .where(
            (a) => a.unlocked && a.variety.theme == SproutTheme.cnTraditional,
          )
          .length;
      final shownPotProgress = shownPot.isThemeVarietyUnlock
          ? cnUnlockedCount
          : garden.summary.totalBlooms;
      final shownPotRemain =
          (shownPot.requiredBlooms - shownPotProgress).clamp(1, 999);
      final potStatusText = isPreviewingLockedPot
          ? (shownPot.isThemeVarietyUnlock
              ? '还差 $shownPotRemain 种传统花解锁'
              : '还差 $shownPotRemain 朵解锁')
          : '当前陈列';
      final potStatusColor = isPreviewingLockedPot ? c.working : c.done;

      return DashboardCard(
        padding: const EdgeInsets.all(18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                Icon(
                  Icons.auto_fix_high_outlined,
                  size: 15,
                  color: c.textSecondary,
                ),
                const SizedBox(width: 6),
                Text(
                  '温室试穿预览',
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    color: c.textPrimary,
                  ),
                ),
                const Spacer(),
                SproutSkyPhaseCycleButton(
                  overridePhase: widget.skyPhaseOverride,
                  onChanged: widget.onSkyPhaseChanged,
                ),
              ],
            ),
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.fromLTRB(12, 12, 12, 10),
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [tokens.alcoveBg, c.card.withValues(alpha: 0.0)],
                ),
                borderRadius: BorderRadius.circular(QingyaRadius.md),
              ),
              child: Center(
                child: QingyaGreenhouseWindowStage(
                  stage: effectiveStage,
                  variety: effectiveVariety,
                  pot: shownPot,
                  mood: SproutMood.done,
                  featuredBadge: shownBadge,
                  width: 210,
                  height: 244,
                  skyPhaseOverride: widget.skyPhaseOverride,
                  showCornerMistButton: false,
                  animatePotSwap: true,
                ),
              ),
            ),
            const SizedBox(height: 12),
            Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Expanded(
                  child: Text(
                    shownPot.labelZh,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w700,
                      color: c.textPrimary,
                      letterSpacing: -0.2,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Container(
                  width: 6,
                  height: 6,
                  decoration: BoxDecoration(
                    color: potStatusColor,
                    shape: BoxShape.circle,
                  ),
                ),
                const SizedBox(width: 5),
                Text(
                  potStatusText,
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                    color: potStatusColor,
                    fontFeatures: kTabularFigures,
                  ),
                ),
                if (hasLockedPreview) ...[
                  const SizedBox(width: 8),
                  MouseRegion(
                    cursor: SystemMouseCursors.click,
                    child: GestureDetector(
                      onTap: _clearLockedPreviews,
                      behavior: HitTestBehavior.opaque,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 7,
                          vertical: 2.5,
                        ),
                        decoration: BoxDecoration(
                          color: c.surfaceSubtle,
                          borderRadius: BorderRadius.circular(QingyaRadius.xs),
                          border: Border.all(color: c.hairline, width: 0.8),
                        ),
                        child: Text(
                          '恢复当前',
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            color: c.textPrimary,
                            height: 1.1,
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ],
            ),
            const SizedBox(height: 5),
            Text(
              shownPot.descriptionZh,
              style: TextStyle(
                fontSize: 12,
                height: 1.5,
                color: c.textSecondary,
              ),
            ),
            const SizedBox(height: 14),
            const QingyaDashedDivider(),
            const SizedBox(height: 12),
            buildNoteRow(
              label: '景窗角标',
              child: shownBadge != null
                  ? Row(
                      children: [
                        QingyaMilestoneBadgeArt(
                          badge: shownBadge,
                          size: 18,
                          unlocked: true,
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            shownBadge.labelZh,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600,
                              color: isPreviewingLockedBadge
                                  ? c.working
                                  : c.textPrimary,
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        MouseRegion(
                          cursor: SystemMouseCursors.click,
                          child: GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onTap: isPreviewingLockedBadge
                                ? () => setState(() => _previewLockedBadge = null)
                                : () => widget.onFeatureBadge(null),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 4,
                                vertical: 2,
                              ),
                              child: Text(
                                isPreviewingLockedBadge ? '取消试穿' : '卸下',
                                style: TextStyle(
                                  fontSize: 11.5,
                                  color: c.textTertiary,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ],
                    )
                  : Row(
                      children: [
                        Text(
                          '未佩戴',
                          style: TextStyle(fontSize: 12, color: c.textTertiary),
                        ),
                        if (unlockedBadges > 0 && _subTab == 0) ...[
                          const Spacer(),
                          MouseRegion(
                            cursor: SystemMouseCursors.click,
                            child: GestureDetector(
                              behavior: HitTestBehavior.opaque,
                              onTap: () => setState(() {
                                _subTabReverse = false;
                                _subTab = 1;
                              }),
                              child: Text(
                                '去挑选',
                                style: TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w500,
                                  color: c.textSecondary,
                                ),
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
            ),
            if (unlockedVarieties.length > 1) ...[
              const SizedBox(height: 12),
              Row(
                children: [
                  Text(
                    '试穿花卉',
                    style: TextStyle(fontSize: 12, color: c.textTertiary),
                  ),
                  const Spacer(),
                  Text(
                    '${unlockedVarieties.length} 品种',
                    style: TextStyle(
                      fontSize: 11.5,
                      color: c.textTertiary,
                      fontFeatures: kTabularFigures,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (final v in unlockedVarieties)
                    _VarietySwatchChip(
                      variety: v,
                      selected: effectiveVariety == v,
                      onTap: () => setState(() => _previewVarietyOverride = v),
                    ),
                ],
              ),
            ],
          ],
        ),
      );
    }

    Widget buildRightSelector({required bool compact}) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 10,
            runSpacing: 8,
            children: [
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: SegmentedToggle<int>(
                  compact: compact,
                  value: _subTab,
                  options: [
                    (0, '花器装扮 ($unlockedPots/${SproutPot.values.length})'),
                    (
                      1,
                      '里程碑徽章 ($unlockedBadges/${SproutBadgeKind.values.length})'
                    ),
                  ],
                  onChanged: (idx) => setState(() {
                    _subTabReverse = idx < _subTab;
                    _subTab = idx;
                  }),
                ),
              ),
              Text(
                _subTab == 0
                    ? '点选已解锁花器即刻换上，未解锁款可先试穿'
                    : '徽章可设为景窗右上角角标，未达成款也可预览',
                style: TextStyle(fontSize: 12, color: c.textTertiary),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              FilterPill(
                label: '全部主题',
                count: _subTab == 0
                    ? garden.pots.length
                    : garden.badges.length,
                selected: _themeFilter == null,
                onTap: () => setState(() => _themeFilter = null),
              ),
              for (final th in SproutTheme.values)
                FilterPill(
                  label: th.labelZh,
                  count: _subTab == 0
                      ? garden.pots.where((p) => p.pot.theme == th).length
                      : garden.badges
                          .where((b) => b.badge.theme == th)
                          .length,
                  selected: _themeFilter == th,
                  onTap: () => setState(
                    () => _themeFilter = _themeFilter == th ? null : th,
                  ),
                ),
            ],
          ),
          const SizedBox(height: 14),
          QingyaSharedAxisSwitcher(
            reverse: _subTabReverse,
            child: KeyedSubtree(
              key: ValueKey('dressing-sub-$_subTab'),
              child: _subTab == 0
                  ? _buildPotsGrid(context)
                  : _buildBadgesGrid(context),
            ),
          ),
        ],
      );
    }

    return LayoutBuilder(
      builder: (context, constraints) {
        final split = constraints.maxWidth >= 860;
        if (!split) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              buildLivePreviewCard(compact: true),
              const SizedBox(height: 14),
              buildRightSelector(compact: true),
            ],
          );
        }
        return Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              width: constraints.maxWidth >= 1320 ? 372 : 324,
              child: buildLivePreviewCard(compact: false),
            ),
            const SizedBox(width: 18),
            Expanded(child: buildRightSelector(compact: false)),
          ],
        );
      },
    );
  }

  Widget _buildPotsGrid(BuildContext context) {
    final c = context.qingya;
    final garden = widget.garden;
    final cnUnlockedCount = garden.almanac
        .where(
          (a) => a.unlocked && a.variety.theme == SproutTheme.cnTraditional,
        )
        .length;
    final visiblePots = [
      for (final item in garden.pots)
        if (_themeFilter == null || item.pot.theme == _themeFilter) item,
    ];
    final textScale =
        MediaQuery.textScalerOf(context).scale(1.0).clamp(1.0, 1.4);
    final cardH = (262 * (1.0 + (textScale - 1.0) * 0.55)).roundToDouble();

    return LayoutBuilder(
      builder: (context, constraints) {
        final cols = constraints.maxWidth >= 740 ? 4 : 2;
        return GridView.builder(
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          itemCount: visiblePots.length,
          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: cols,
            mainAxisExtent: cardH,
            crossAxisSpacing: 12,
            mainAxisSpacing: 12,
          ),
          itemBuilder: (context, idx) {
            final item = visiblePots[idx];
            final p = item.pot;
            final isPreviewing = _previewLockedPot == p;
            final isActiveDisplay =
                item.equipped && _previewLockedPot == null;
            final target = item.effectiveTarget;
            final currentCount = item.isThemeVarietyUnlock
                ? (item.progress > 0 ? item.progress : cnUnlockedCount)
                : garden.summary.totalBlooms;
            final progress =
                target <= 0 ? 1.0 : (currentCount / target).clamp(0.0, 1.0);
            final lockTopText = item.isThemeVarietyUnlock
                ? '收录 $target 种传统花'
                : '$target 朵解锁';
            final progressBottomText = item.isThemeVarietyUnlock
                ? '$currentCount / $target 种'
                : '$currentCount / $target 朵';
            final borderColor = isPreviewing
                ? c.working.withValues(alpha: c.isDark ? 0.52 : 0.42)
                : (isActiveDisplay
                    ? c.done.withValues(alpha: c.isDark ? 0.46 : 0.36)
                    : (item.equipped
                        ? c.done.withValues(alpha: c.isDark ? 0.24 : 0.18)
                        : null));
            final pedestalAccent = isPreviewing
                ? c.working.withValues(alpha: c.isDark ? 0.18 : 0.12)
                : (item.equipped
                    ? c.done.withValues(alpha: c.isDark ? 0.16 : 0.10)
                    : c.surfaceSubtle.withValues(
                        alpha: c.isDark ? 0.72 : 0.88,
                      ));

            return QingyaEntrance(
              index: idx,
              child: DashboardCard(
                padding: const EdgeInsets.fromLTRB(14, 12, 14, 13),
                borderColor: borderColor,
                expandChild: true,
                onTap: () => _handleSelectPot(item),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    ConstrainedBox(
                      constraints: const BoxConstraints(minHeight: 18),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.end,
                        children: [
                          if (isPreviewing) ...[
                            Container(
                              width: 5.5,
                              height: 5.5,
                              decoration: BoxDecoration(
                                color: c.working,
                                shape: BoxShape.circle,
                              ),
                            ),
                            const SizedBox(width: 5),
                            Flexible(
                              child: Text(
                                '试穿中',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w600,
                                  color: c.working,
                                ),
                              ),
                            ),
                          ] else if (!item.unlocked) ...[
                            Icon(
                              Icons.lock_outline_rounded,
                              size: 11,
                              color: c.textTertiary,
                            ),
                            const SizedBox(width: 4),
                            Flexible(
                              child: Text(
                                lockTopText,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 11,
                                  color: c.textTertiary,
                                  fontFeatures: kTabularFigures,
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                    const SizedBox(height: 6),
                    Center(
                      child: AnimatedContainer(
                        duration:
                            QingyaMotion.duration(context, QingyaMotion.fast),
                        width: 88,
                        height: 88,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          gradient: RadialGradient(
                            colors: [
                              pedestalAccent,
                              pedestalAccent.withValues(alpha: 0.0),
                            ],
                            stops: const [0.35, 1.0],
                          ),
                        ),
                        alignment: Alignment.center,
                        child: QingyaPotArt(
                          pot: p,
                          size: 72,
                          locked: !item.unlocked,
                        ),
                      ),
                    ),
                    const SizedBox(height: 10),
                    Text(
                      p.labelZh,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
                        color: item.unlocked ? c.textPrimary : c.textSecondary,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Expanded(
                      child: Text(
                        p.descriptionZh,
                        textAlign: TextAlign.center,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11.5,
                          height: 1.42,
                          color: item.unlocked
                              ? c.textSecondary
                              : c.textTertiary,
                        ),
                      ),
                    ),
                    const SizedBox(height: 10),
                    if (item.equipped)
                      _AtelierStatusBar(
                        label: '使用中',
                        icon: Icons.check_rounded,
                        fg: c.done,
                        bg: c.doneSoft,
                        border: c.done.withValues(
                          alpha: c.isDark ? 0.30 : 0.22,
                        ),
                      )
                    else if (item.unlocked)
                      _AtelierStatusBar(
                        label: '换上此花盆',
                        fg: c.textPrimary,
                        bg: c.surfaceSubtle.withValues(
                          alpha: c.isDark ? 0.80 : 0.90,
                        ),
                        border: c.hairline,
                      )
                    else
                      SizedBox(
                        height: 32,
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            QingyaProgressBar(
                              value: progress,
                              color: isPreviewing ? c.working : c.done,
                              trackColor: c.hairline,
                              height: 3.5,
                            ),
                            const SizedBox(height: 6),
                            Row(
                              children: [
                                Expanded(
                                  child: Text(
                                    progressBottomText,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: qingyaMonoStyle(
                                      size: 10.5,
                                      color: c.textTertiary,
                                    ),
                                  ),
                                ),
                                Text(
                                  isPreviewing ? '取消试穿' : '试穿',
                                  style: TextStyle(
                                    fontSize: 10.5,
                                    fontWeight: FontWeight.w500,
                                    color: isPreviewing
                                        ? c.working
                                        : c.textTertiary,
                                  ),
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
          },
        );
      },
    );
  }

  Widget _buildBadgesGrid(BuildContext context) {
    final c = context.qingya;
    final garden = widget.garden;
    final visibleBadges = [
      for (final item in garden.badges)
        if (_themeFilter == null || item.badge.theme == _themeFilter) item,
    ];
    final textScale =
        MediaQuery.textScalerOf(context).scale(1.0).clamp(1.0, 1.4);
    final cardH = (262 * (1.0 + (textScale - 1.0) * 0.55)).roundToDouble();

    return LayoutBuilder(
      builder: (context, constraints) {
        final cols = constraints.maxWidth >= 740 ? 4 : 2;
        return GridView.builder(
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          itemCount: visibleBadges.length,
          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: cols,
            mainAxisExtent: cardH,
            crossAxisSpacing: 12,
            mainAxisSpacing: 12,
          ),
          itemBuilder: (context, idx) {
            final item = visibleBadges[idx];
            final b = item.badge;
            final isPreviewing = _previewLockedBadge == b;
            final isActiveDisplay =
                item.featured && _previewLockedBadge == null;
            final borderColor = isPreviewing || isActiveDisplay
                ? c.working.withValues(alpha: c.isDark ? 0.48 : 0.36)
                : (item.featured
                    ? c.working.withValues(alpha: c.isDark ? 0.24 : 0.18)
                    : null);
            final medallionAccent = isPreviewing || item.featured
                ? c.working.withValues(alpha: c.isDark ? 0.18 : 0.12)
                : (item.unlocked
                    ? c.done.withValues(alpha: c.isDark ? 0.14 : 0.08)
                    : c.surfaceSubtle.withValues(
                        alpha: c.isDark ? 0.72 : 0.88,
                      ));

            return QingyaEntrance(
              index: idx,
              child: DashboardCard(
                padding: const EdgeInsets.fromLTRB(14, 12, 14, 13),
                borderColor: borderColor,
                expandChild: true,
                onTap: () => _handleSelectBadge(item),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    ConstrainedBox(
                      constraints: const BoxConstraints(minHeight: 18),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.end,
                        children: [
                          if (isPreviewing) ...[
                            Container(
                              width: 5.5,
                              height: 5.5,
                              decoration: BoxDecoration(
                                color: c.working,
                                shape: BoxShape.circle,
                              ),
                            ),
                            const SizedBox(width: 5),
                            Flexible(
                              child: Text(
                                '试穿中',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w600,
                                  color: c.working,
                                ),
                              ),
                            ),
                          ] else if (item.unlocked &&
                              item.unlockedDay.isNotEmpty)
                            Flexible(
                              child: Text(
                                item.unlockedDay.replaceAll('-', '.'),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: qingyaMonoStyle(
                                  size: 10.5,
                                  color: c.textTertiary,
                                ),
                              ),
                            )
                          else if (!item.unlocked) ...[
                            Icon(
                              Icons.lock_outline_rounded,
                              size: 11,
                              color: c.textTertiary,
                            ),
                            const SizedBox(width: 4),
                            Flexible(
                              child: Text(
                                '未达成',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 11,
                                  color: c.textTertiary,
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                    const SizedBox(height: 6),
                    Center(
                      child: AnimatedContainer(
                        duration:
                            QingyaMotion.duration(context, QingyaMotion.fast),
                        width: 84,
                        height: 84,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          gradient: RadialGradient(
                            colors: [
                              medallionAccent,
                              medallionAccent.withValues(alpha: 0.0),
                            ],
                            stops: const [0.35, 1.0],
                          ),
                        ),
                        alignment: Alignment.center,
                        child: QingyaMilestoneBadgeArt(
                          badge: b,
                          size: 62,
                          unlocked: item.unlocked,
                        ),
                      ),
                    ),
                    const SizedBox(height: 10),
                    Text(
                      b.labelZh,
                      textAlign: TextAlign.center,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
                        color: item.unlocked ? c.textPrimary : c.textSecondary,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Expanded(
                      child: Text(
                        b.conditionZh,
                        textAlign: TextAlign.center,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11.5,
                          height: 1.42,
                          color: item.unlocked
                              ? c.textSecondary
                              : c.textTertiary,
                        ),
                      ),
                    ),
                    const SizedBox(height: 10),
                    if (item.featured)
                      _AtelierStatusBar(
                        label: '展示中 · 卸下',
                        icon: Icons.workspace_premium_outlined,
                        fg: c.working,
                        bg: c.workingSoft,
                        border: c.working.withValues(
                          alpha: c.isDark ? 0.32 : 0.24,
                        ),
                      )
                    else if (item.unlocked)
                      _AtelierStatusBar(
                        label: '设为景窗角标',
                        fg: c.textPrimary,
                        bg: c.surfaceSubtle.withValues(
                          alpha: c.isDark ? 0.80 : 0.90,
                        ),
                        border: c.hairline,
                      )
                    else
                      SizedBox(
                        height: 32,
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            QingyaProgressBar(
                              value: item.ratio,
                              height: 3.5,
                              color: isPreviewing ? c.working : c.done,
                              trackColor: c.hairline,
                            ),
                            const SizedBox(height: 6),
                            Row(
                              children: [
                                Expanded(
                                  child: Text(
                                    '${item.progress} / ${item.target}',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: qingyaMonoStyle(
                                      size: 10.5,
                                      color: c.textTertiary,
                                    ),
                                  ),
                                ),
                                Text(
                                  isPreviewing ? '取消试穿' : '试穿',
                                  style: TextStyle(
                                    fontSize: 10.5,
                                    fontWeight: FontWeight.w500,
                                    color: isPreviewing
                                        ? c.working
                                        : c.textTertiary,
                                  ),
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
          },
        );
      },
    );
  }
}

/// 器物/徽章卡片底部克制状态与操作条（固定 32px，替代刺眼的纯白大按钮）。
class _AtelierStatusBar extends StatelessWidget {
  const _AtelierStatusBar({
    required this.label,
    required this.fg,
    required this.bg,
    required this.border,
    this.icon,
  });

  final String label;
  final Color fg;
  final Color bg;
  final Color border;
  final IconData? icon;

  @override
  Widget build(BuildContext context) {
    return Container(
      height: 32,
      padding: const EdgeInsets.symmetric(horizontal: 10),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(QingyaRadius.sm),
        border: Border.all(color: border, width: 0.85),
      ),
      alignment: Alignment.center,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            Icon(icon, size: 13.5, color: fg),
            const SizedBox(width: 5),
          ],
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: fg,
                height: 1.1,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 带品种微缩图的试穿花卉选项芯片。
class _VarietySwatchChip extends StatelessWidget {
  const _VarietySwatchChip({
    required this.variety,
    required this.selected,
    required this.onTap,
  });

  final SproutVariety variety;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final bg = selected
        ? c.cardElevated
        : c.surfaceSubtle.withValues(alpha: c.isDark ? 0.48 : 0.72);
    final border = selected
        ? c.done.withValues(alpha: c.isDark ? 0.50 : 0.42)
        : c.hairline;

    return QingyaTapScale(
      onTap: () {
        qingyaHapticSelection();
        onTap();
      },
      pressedScale: 0.96,
      child: Material(
        color: Colors.transparent,
        borderRadius: BorderRadius.circular(QingyaRadius.sm),
        child: InkWell(
          onTap: () {
            qingyaHapticSelection();
            onTap();
          },
          borderRadius: BorderRadius.circular(QingyaRadius.sm),
          hoverColor: c.surfaceHover.withValues(alpha: 0.6),
          child: AnimatedContainer(
            duration: QingyaMotion.duration(context, QingyaMotion.fast),
            padding: const EdgeInsets.fromLTRB(6, 4.5, 9, 4.5),
            decoration: BoxDecoration(
              color: bg,
              borderRadius: BorderRadius.circular(QingyaRadius.sm),
              border: Border.all(color: border, width: selected ? 1.0 : 0.8),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                QingyaPlantArt(
                  stage: SproutStage.bloom,
                  variety: variety,
                  mood: SproutMood.done,
                  size: 16,
                  glowStrength: 0.12,
                ),
                const SizedBox(width: 5),
                Text(
                  variety.labelZh,
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                    color: selected ? c.textPrimary : c.textSecondary,
                    height: 1.15,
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
