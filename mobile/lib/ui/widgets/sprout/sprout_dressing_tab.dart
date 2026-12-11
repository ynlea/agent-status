import 'package:flutter/material.dart';

import '../../../domain/sprout_garden.dart';
import '../../../domain/sprout_growth.dart';
import '../../../theme/qingya_motion.dart';
import '../../../theme/qingya_theme.dart';
import '../common/dashboard_card.dart';
import '../common/sprout_art.dart';
import '../common/sprout_living_stage.dart';
import 'sprout_theme_tokens.dart';

/// 花器与徽章实时试穿间：
/// - 桌面端左实景花窗 + 右侧花器/徽章面板，换盆或换角标立即在实景窗里看到弹簧动效，无需上下翻滚
/// - 移动端顶部紧凑实景预览 + 下方切换列表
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
  SproutVariety? _previewVarietyOverride;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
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

    Widget buildLivePreviewCard({required bool compact}) {
      return DashboardCard(
        padding: EdgeInsets.all(compact ? 16 : 20),
        child: compact
            ? Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  QingyaGreenhouseWindowStage(
                    stage: effectiveStage,
                    variety: effectiveVariety,
                    pot: garden.profile.equippedPot,
                    mood: SproutMood.done,
                    featuredBadge: garden.profile.featuredBadge,
                    width: 118,
                    height: 138,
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
                            fontSize: 13.5,
                            fontWeight: FontWeight.w600,
                            color: c.textPrimary,
                          ),
                        ),
                        const SizedBox(height: 5),
                        Text(
                          '当前花器：${garden.profile.equippedPot.labelZh}',
                          style: TextStyle(fontSize: 12, color: c.textSecondary),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          '展示角标：${garden.profile.featuredBadge?.labelZh ?? '未佩戴'}',
                          style: TextStyle(fontSize: 12, color: c.textTertiary),
                        ),
                        const SizedBox(height: 10),
                        SproutSkyPhaseCycleButton(
                          overridePhase: widget.skyPhaseOverride,
                          onChanged: widget.onSkyPhaseChanged,
                        ),
                      ],
                    ),
                  ),
                ],
              )
            : Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    children: [
                      Icon(Icons.auto_fix_high_outlined,
                          size: 16, color: c.textSecondary),
                      const SizedBox(width: 6),
                      Text(
                        '温室试穿预览',
                        style: TextStyle(
                          fontSize: 14.5,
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
                  const SizedBox(height: 18),
                  Center(
                    child: QingyaGreenhouseWindowStage(
                      stage: effectiveStage,
                      variety: effectiveVariety,
                      pot: garden.profile.equippedPot,
                      mood: SproutMood.done,
                      featuredBadge: garden.profile.featuredBadge,
                      width: 224,
                      height: 262,
                      skyPhaseOverride: widget.skyPhaseOverride,
                      showCornerMistButton: false,
                      animatePotSwap: true,
                    ),
                  ),
                  const SizedBox(height: 16),
                  Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: c.surfaceSubtle.withValues(
                        alpha: c.isDark ? 0.56 : 0.76,
                      ),
                      borderRadius: BorderRadius.circular(QingyaRadius.md),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Text(
                              garden.profile.equippedPot.labelZh,
                              style: TextStyle(
                                fontSize: 13.5,
                                fontWeight: FontWeight.w600,
                                color: c.textPrimary,
                              ),
                            ),
                            const Spacer(),
                            if (garden.profile.featuredBadge != null)
                              SproutTagPill(
                                text: garden.profile.featuredBadge!.labelZh,
                                color: c.working,
                                softColor: c.workingSoft,
                              ),
                          ],
                        ),
                        const SizedBox(height: 4),
                        Text(
                          garden.profile.equippedPot.descriptionZh,
                          style: TextStyle(
                            fontSize: 12,
                            height: 1.45,
                            color: c.textSecondary,
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (unlockedVarieties.length > 1) ...[
                    const SizedBox(height: 14),
                    Text(
                      '切换试穿花卉',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: c.textSecondary,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        for (final v in unlockedVarieties.take(6))
                          FilterPill(
                            label: v.labelZh,
                            selected: effectiveVariety == v,
                            onTap: () =>
                                setState(() => _previewVarietyOverride = v),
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
                    ? '累计绽放解锁花器，展示架支持每盆单独更换'
                    : '达成徽章后可作为景窗右上角专属角标',
                style: TextStyle(fontSize: 12, color: c.textTertiary),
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
              width: constraints.maxWidth >= 1320 ? 360 : 316,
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
    final textScale =
        MediaQuery.textScalerOf(context).scale(1.0).clamp(1.0, 1.4);
    final cardH = (212 * (1.0 + (textScale - 1.0) * 0.45)).roundToDouble();

    return GridView.builder(
      shrinkWrap: true,
      physics: const NeverScrollableScrollPhysics(),
      itemCount: garden.pots.length,
      gridDelegate: SliverGridDelegateWithMaxCrossAxisExtent(
        maxCrossAxisExtent: 255,
        mainAxisExtent: cardH,
        crossAxisSpacing: 12,
        mainAxisSpacing: 12,
      ),
      itemBuilder: (context, idx) {
        final item = garden.pots[idx];
        final p = item.pot;
        final progress = item.requiredBlooms <= 0
            ? 1.0
            : (garden.summary.totalBlooms / item.requiredBlooms).clamp(0.0, 1.0);
        return QingyaEntrance(
          index: idx,
          child: DashboardCard(
            padding: const EdgeInsets.all(14),
            borderColor: item.equipped
                ? c.done.withValues(alpha: c.isDark ? 0.44 : 0.34)
                : null,
            expandChild: true,
            onTap: item.unlocked && !item.equipped
                ? () => widget.onEquipPot(p)
                : null,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    if (item.equipped)
                      SproutTagPill(
                        text: '使用中',
                        icon: Icons.check_rounded,
                        color: c.done,
                        softColor: c.doneSoft,
                      )
                    else if (!item.unlocked)
                      SproutTagPill(
                        text: '${item.requiredBlooms} 朵解锁',
                        icon: Icons.lock_outline_rounded,
                        color: c.textTertiary,
                        softColor: c.surfaceSubtle,
                      )
                    else
                      const SizedBox(height: 20),
                  ],
                ),
                const SizedBox(height: 4),
                Center(
                  child: Container(
                    width: 68,
                    height: 68,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: (item.equipped ? c.done : c.surfaceSubtle)
                          .withValues(
                            alpha: item.equipped
                                ? (c.isDark ? 0.14 : 0.08)
                                : (c.isDark ? 0.45 : 0.72),
                          ),
                    ),
                    alignment: Alignment.center,
                    child: QingyaPotArt(
                      pot: p,
                      size: 58,
                      locked: !item.unlocked,
                    ),
                  ),
                ),
                const SizedBox(height: 6),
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
                const SizedBox(height: 3),
                Expanded(
                  child: Text(
                    p.descriptionZh,
                    textAlign: TextAlign.center,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11.5,
                      height: 1.38,
                      color: c.textSecondary,
                    ),
                  ),
                ),
                const SizedBox(height: 6),
                if (item.equipped)
                  FilledButton(
                    onPressed: null,
                    style: FilledButton.styleFrom(
                      minimumSize: const Size(0, 32),
                      textStyle: const TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    child: const Text('使用中'),
                  )
                else if (item.unlocked)
                  FilledButton.tonal(
                    onPressed: () => widget.onEquipPot(p),
                    style: FilledButton.styleFrom(
                      minimumSize: const Size(0, 32),
                      textStyle: const TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    child: const Text('换上此花盆'),
                  )
                else
                  Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      QingyaProgressBar(
                        value: progress,
                        color: c.done,
                        height: 4,
                      ),
                      const SizedBox(height: 4),
                      Text(
                        '${garden.summary.totalBlooms} / ${item.requiredBlooms} 朵',
                        style: qingyaMonoStyle(
                          size: 11,
                          color: c.textTertiary,
                        ),
                      ),
                    ],
                  ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildBadgesGrid(BuildContext context) {
    final c = context.qingya;
    final garden = widget.garden;
    final textScale =
        MediaQuery.textScalerOf(context).scale(1.0).clamp(1.0, 1.4);
    final cardH = (206 * (1.0 + (textScale - 1.0) * 0.45)).roundToDouble();

    return GridView.builder(
      shrinkWrap: true,
      physics: const NeverScrollableScrollPhysics(),
      itemCount: garden.badges.length,
      gridDelegate: SliverGridDelegateWithMaxCrossAxisExtent(
        maxCrossAxisExtent: 255,
        mainAxisExtent: cardH,
        crossAxisSpacing: 12,
        mainAxisSpacing: 12,
      ),
      itemBuilder: (context, idx) {
        final item = garden.badges[idx];
        final b = item.badge;
        return QingyaEntrance(
          index: idx,
          child: DashboardCard(
            padding: const EdgeInsets.all(14),
            borderColor: item.featured
                ? c.working.withValues(alpha: c.isDark ? 0.42 : 0.34)
                : null,
            expandChild: true,
            onTap: item.unlocked
                ? () => widget.onFeatureBadge(item.featured ? null : b)
                : null,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Center(
                  child: Container(
                    width: 62,
                    height: 62,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: (item.featured
                              ? c.working
                              : (item.unlocked ? c.done : c.surfaceSubtle))
                          .withValues(
                            alpha: item.unlocked
                                ? (c.isDark ? 0.14 : 0.08)
                                : (c.isDark ? 0.45 : 0.72),
                          ),
                    ),
                    alignment: Alignment.center,
                    child: QingyaMilestoneBadgeArt(
                      badge: b,
                      size: 50,
                      unlocked: item.unlocked,
                    ),
                  ),
                ),
                const SizedBox(height: 8),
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
                      height: 1.38,
                      color: c.textSecondary,
                    ),
                  ),
                ),
                const SizedBox(height: 6),
                if (item.unlocked)
                  FilledButton.tonal(
                    onPressed: () =>
                        widget.onFeatureBadge(item.featured ? null : b),
                    style: FilledButton.styleFrom(
                      minimumSize: const Size(0, 32),
                      textStyle: const TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    child: Text(item.featured ? '展示中（点击取消）' : '设为景窗角标'),
                  )
                else ...[
                  QingyaProgressBar(
                    value: item.ratio,
                    height: 4,
                    color: c.done,
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '${item.progress} / ${item.target}',
                    textAlign: TextAlign.center,
                    style: qingyaMonoStyle(size: 11, color: c.textTertiary),
                  ),
                ],
              ],
            ),
          ),
        );
      },
    );
  }
}
