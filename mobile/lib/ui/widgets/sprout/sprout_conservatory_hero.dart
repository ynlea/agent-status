import 'dart:math' as math;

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

/// 轻芽温室主舞台：左沉浸活物拱形景窗与窗台照料三件套，右今日花朵、三抽成长仪式轨、保底与花缘感应。
class SproutConservatoryHero extends StatelessWidget {
  const SproutConservatoryHero({
    super.key,
    required this.garden,
    required this.live,
    required this.whisper,
    required this.isHarvestedToday,
    required this.drawingToday,
    required this.sealAnimation,
    required this.skyPhaseOverride,
    required this.mistTriggerTick,
    required this.breezeTriggerTick,
    required this.onTapPlant,
    required this.onMistPlant,
    required this.onTriggerBreeze,
    required this.onTapCritter,
    required this.onSkyPhaseChanged,
    required this.onDrawToday,
    required this.onHarvestToday,
    required this.onOpenTodayNote,
    required this.onTapTraitVariety,
  });

  final SproutGardenSnapshot garden;
  final SproutGrowthState live;
  final String whisper;
  final bool isHarvestedToday;
  final bool drawingToday;
  final Animation<double> sealAnimation;
  final GreenhouseSkyPhase? skyPhaseOverride;
  final int mistTriggerTick;
  final int breezeTriggerTick;
  final VoidCallback onTapPlant;
  final VoidCallback onMistPlant;
  final VoidCallback onTriggerBreeze;
  final VoidCallback onTapCritter;
  final ValueChanged<GreenhouseSkyPhase?> onSkyPhaseChanged;
  final VoidCallback onDrawToday;
  final VoidCallback? onHarvestToday;
  final VoidCallback? onOpenTodayNote;
  final ValueChanged<SproutVariety> onTapTraitVariety;

  double _tierBarProgress(int score, List<int> thresholds) {
    final t1 = thresholds.isNotEmpty ? thresholds[0] : 150;
    final t2 = thresholds.length > 1 ? thresholds[1] : 500;
    final t3 = thresholds.length > 2 ? thresholds[2] : 1200;
    if (score <= 0) return 0.0;
    if (score <= t1) return (score / t1) / 3.0;
    if (score <= t2) return (1.0 / 3.0) + ((score - t1) / (t2 - t1)) / 3.0;
    if (score <= t3) return (2.0 / 3.0) + ((score - t2) / (t3 - t2)) / 3.0;
    return 1.0;
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final lottery = garden.lottery;
    final todaySpec = garden.todaySpecimen;
    final effectiveScore = math.max(live.score, todaySpec?.score ?? 0);
    final drawnVariety = lottery.todayVariety ?? todaySpec?.variety;
    final drawnToday = lottery.drawnToday ||
        (todaySpec?.isBloom == true && drawnVariety != null);
    final maxDraws = lottery.maxDrawsPerDay > 0
        ? lottery.maxDrawsPerDay
        : kSproutMaxDailyDraws;
    final drawsUsed = lottery.todayDrawsUsed > 0
        ? lottery.todayDrawsUsed
        : (drawnToday ? 1 : 0);
    final drawsUnlocked = math
        .max(
          lottery.todayDrawsUnlocked,
          sproutUnlockedDrawsFromScore(effectiveScore),
        )
        .clamp(drawsUsed, maxDraws);
    final drawsRemaining = math.max(0, drawsUnlocked - drawsUsed);
    final canDrawNow = drawsRemaining > 0;
    final nextSlot = (drawsUsed + 1).clamp(1, maxDraws);
    final nextBonus = sproutDrawBonusMultiplier(nextSlot);
    final isPityToday = lottery.todayIsPity || (todaySpec?.isPity == true);

    final heroTitle = (drawnToday && drawnVariety != null)
        ? drawnVariety.labelZh
        : (canDrawNow ? '今日花朵待抽取' : live.displayTitle);

    final accent = live.mood == SproutMood.confirm
        ? c.confirm
        : ((canDrawNow || drawnToday) ? c.working : c.done);

    final unlockedLegendaries = {
      for (final a in garden.almanac)
        if (a.unlocked && a.variety.isLegendary) a.variety,
    };
    final missingLegendaries = [
      for (final leg in kSproutLegendaryPool)
        if (!unlockedLegendaries.contains(leg)) leg,
    ];
    final nextPityLabel = missingLegendaries.isNotEmpty
        ? '「${missingLegendaries.first.labelZh}」'
        : '传说典藏品种';

    final thresholds = lottery.drawThresholds.length == kSproutMaxDailyDraws
        ? lottery.drawThresholds
        : kSproutDrawThresholds;
    final drawsBySlot = {
      for (final d in lottery.todayDraws) d.slot: d,
    };
    final nextUnlockScore = sproutNextDrawThreshold(effectiveScore);
    final tierProgress = _tierBarProgress(effectiveScore, thresholds);
    final String tierRightText;
    if (drawsUnlocked >= maxDraws) {
      tierRightText = drawsRemaining > 0
          ? '3 抽已全部解锁 · 剩 $drawsRemaining 次'
          : '今日 3 抽已全部完成';
    } else {
      final nextTierIdx = drawsUnlocked + 1;
      final remain = (nextUnlockScore - effectiveScore).clamp(1, nextUnlockScore);
      final nextTierBonus = sproutDrawBonusMultiplier(nextTierIdx);
      tierRightText = nextTierBonus > 1.0
          ? '再添 $remain 分解锁第 $nextTierIdx 抽（${nextTierBonus.toStringAsFixed(1)}×）'
          : '还差 $remain 分解锁第 1 抽';
    }

    final pityTarget =
        lottery.pityTarget > 0 ? lottery.pityTarget : kSproutLotteryPityTarget;
    final pityCount = lottery.pityCount.clamp(0, pityTarget);
    final remToPity = (pityTarget - pityCount).clamp(1, pityTarget);
    final pityHint = canDrawNow && remToPity <= 1
        ? '本次必出传说$nextPityLabel'
        : (remToPity <= 1
            ? '下次必出传说$nextPityLabel'
            : '再抽 $remToPity 次必出传说典藏');

    final activeSkyPhase =
        skyPhaseOverride ?? GreenhouseSkyPhase.fromHour(DateTime.now().hour);

    Widget buildConservatoryColumn(double winW, double winH) {
      final canCare = !(canDrawNow && !drawnToday) &&
          live.mood != SproutMood.offline;
      return Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          QingyaGreenhouseWindowStage(
            stage: live.stage,
            variety: live.variety,
            pot: garden.profile.equippedPot,
            mood: live.mood,
            featuredBadge: garden.profile.featuredBadge,
            canDrawNow: canDrawNow && !drawnToday,
            width: winW,
            height: winH,
            skyPhaseOverride: skyPhaseOverride,
            mistTriggerTick: mistTriggerTick,
            breezeTriggerTick: breezeTriggerTick,
            showCornerMistButton: false,
            onTapPlant: canDrawNow ? onDrawToday : onTapPlant,
            onMistPlant: canCare ? onMistPlant : null,
            onTapCritter: onTapCritter,
          ),
          const SizedBox(height: 12),
          Wrap(
            alignment: WrapAlignment.center,
            spacing: 6,
            runSpacing: 6,
            children: [
              SproutCareChipButton(
                icon: Icons.water_drop_outlined,
                label: '喷雾',
                accent: c.done,
                onTap: canCare ? onMistPlant : null,
              ),
              SproutCareChipButton(
                icon: Icons.air_rounded,
                label: '微风',
                accent: c.primary,
                onTap: live.mood != SproutMood.offline ? onTriggerBreeze : null,
              ),
              SproutSkyPhaseCycleButton(
                overridePhase: skyPhaseOverride,
                onChanged: onSkyPhaseChanged,
              ),
            ],
          ),
        ],
      );
    }

    Widget buildHeaderBlock({required bool compact}) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(
                heroTitle,
                style: TextStyle(
                  fontSize: compact ? 18 : 21,
                  fontWeight: FontWeight.w700,
                  color: c.textPrimary,
                  letterSpacing: -0.35,
                  height: 1.2,
                ),
              ),
              if (drawnToday && drawnVariety != null)
                SproutRarityBadge(rarity: drawnVariety.rarity)
              else if (canDrawNow)
                SproutTagPill(
                  text: drawsRemaining > 1 ? '可抽 $drawsRemaining 朵' : '待抽取',
                  icon: Icons.auto_awesome_rounded,
                  color: c.working,
                  softColor: c.workingSoft,
                ),
              if (drawnToday && isHarvestedToday)
                SproutHarvestSealBadge(
                  animation: sealAnimation,
                  compact: compact,
                )
              else if (drawsUsed > 0)
                SproutTagPill(
                  text: '今日 $drawsUsed/$maxDraws 抽',
                  color: c.done,
                  softColor: c.doneSoft,
                ),
              if (drawnToday && isPityToday)
                SproutTagPill(
                  text: '典藏保底',
                  icon: Icons.workspace_premium_outlined,
                  color: c.working,
                  softColor: c.workingSoft,
                ),
            ],
          ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 10,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  QingyaBreathingDot(
                    color: accent,
                    size: 6.5,
                    breathing: live.mood.shouldAnimate || canDrawNow,
                  ),
                  const SizedBox(width: 6),
                  Text(
                    live.mood.labelZh,
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w500,
                      color: c.textSecondary,
                    ),
                  ),
                ],
              ),
              Text(
                garden.profile.equippedPot.labelZh,
                style: TextStyle(fontSize: 12, color: c.textSecondary),
              ),
              Text(
                activeSkyPhase.labelZh,
                style: TextStyle(fontSize: 12, color: c.textTertiary),
              ),
              if (effectiveScore > 0)
                Text(
                  '今日 $effectiveScore 分',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: c.textSecondary,
                    fontFeatures: kTabularFigures,
                  ),
                ),
              if (todaySpec != null && todaySpec.topProject.isNotEmpty)
                Text(
                  todaySpec.topProject,
                  style: TextStyle(fontSize: 12, color: c.textTertiary),
                ),
            ],
          ),
          const SizedBox(height: 10),
          MouseRegion(
            cursor: SystemMouseCursors.click,
            child: GestureDetector(
              onTap: onTapPlant,
              behavior: HitTestBehavior.opaque,
              child: AnimatedSwitcher(
                duration: QingyaMotion.duration(context, QingyaMotion.standard),
                child: Container(
                  key: ValueKey(whisper),
                  padding: const EdgeInsets.only(left: 10, top: 2, bottom: 2),
                  decoration: BoxDecoration(
                    border: Border(
                      left: BorderSide(
                        color: accent.withValues(alpha: c.isDark ? 0.56 : 0.46),
                        width: 2,
                      ),
                    ),
                  ),
                  alignment: Alignment.centerLeft,
                  child: Text(
                    whisper,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12.5,
                      height: 1.48,
                      color: c.textSecondary,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      );
    }

    Widget buildActionRow() {
      final drawBtnLabel = drawingToday
          ? '抽取中…'
          : (drawsUsed == 0
              ? '抽取今日花朵'
              : (nextBonus > 1.0
                  ? '再抽第 $nextSlot 朵 · ${nextBonus.toStringAsFixed(1)}×'
                  : '再抽第 $nextSlot 朵'));
      return Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          if (canDrawNow)
            FilledButton.icon(
              onPressed: drawingToday ? null : onDrawToday,
              icon: const Icon(Icons.auto_awesome_rounded, size: 15),
              label: Text(drawBtnLabel),
              style: FilledButton.styleFrom(
                minimumSize: const Size(0, 36),
                padding: const EdgeInsets.symmetric(horizontal: 15),
                textStyle: const TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          if (todaySpec != null && drawnToday && !isHarvestedToday && onHarvestToday != null)
            FilledButton.tonalIcon(
              onPressed: onHarvestToday,
              icon: const QingyaPropArt(
                prop: SproutPropKind.harvestSeal,
                size: 16,
              ),
              label: const Text('火漆收录'),
              style: FilledButton.styleFrom(
                minimumSize: const Size(0, 36),
                padding: const EdgeInsets.symmetric(horizontal: 12),
                textStyle: const TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          if (onOpenTodayNote != null)
            OutlinedButton.icon(
              onPressed: onOpenTodayNote,
              icon: const Icon(Icons.edit_note_rounded, size: 16),
              label: Text(
                (todaySpec?.note ?? '').isEmpty ? '写手记' : '查看手记',
              ),
              style: OutlinedButton.styleFrom(
                minimumSize: const Size(0, 36),
                padding: const EdgeInsets.symmetric(horizontal: 12),
                side: BorderSide(color: c.hairline),
                textStyle: const TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
        ],
      );
    }

    Widget buildGrowthAndPity() {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 8,
            runSpacing: 4,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    '今日成长 $effectiveScore 分',
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                      color: c.textPrimary,
                      fontFeatures: kTabularFigures,
                    ),
                  ),
                  const SizedBox(width: 6),
                  SproutTagPill(
                    text: '今日 $drawsUsed/$maxDraws 抽',
                    color: drawsUsed > 0 ? c.done : c.textSecondary,
                    softColor: drawsUsed > 0 ? c.doneSoft : c.surfaceSubtle,
                  ),
                ],
              ),
              Text(
                tierRightText,
                style: TextStyle(
                  fontSize: 12,
                  color: canDrawNow ? c.working : c.textSecondary,
                  fontWeight: canDrawNow ? FontWeight.w600 : FontWeight.w400,
                  fontFeatures: kTabularFigures,
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          QingyaProgressBar(
            value: tierProgress,
            color: canDrawNow ? c.working : c.done,
            height: 6,
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              for (var slot = 1; slot <= maxDraws; slot++) ...[
                if (slot > 1) const SizedBox(width: 8),
                Expanded(
                  child: _DailyDrawMilestoneNode(
                    slot: slot,
                    threshold: thresholds[slot - 1],
                    draw: drawsBySlot[slot],
                    unlocked: slot <= drawsUnlocked,
                    onTapReady: canDrawNow && !drawingToday ? onDrawToday : null,
                  ),
                ),
              ],
            ],
          ),
          const SizedBox(height: 14),
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 8,
            runSpacing: 4,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.workspace_premium_outlined,
                    size: 14,
                    color: c.working,
                  ),
                  const SizedBox(width: 5),
                  Text(
                    '典藏保底 $pityCount / $pityTarget',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: c.textPrimary,
                      fontFeatures: kTabularFigures,
                    ),
                  ),
                ],
              ),
              Text(
                pityHint,
                style: TextStyle(
                  fontSize: 12,
                  color: remToPity <= 1 ? c.working : c.textSecondary,
                  fontWeight: remToPity <= 1 ? FontWeight.w600 : FontWeight.w400,
                  fontFeatures: kTabularFigures,
                ),
              ),
            ],
          ),
          const SizedBox(height: 7),
          SizedBox(
            height: 6,
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (var step = 0; step < pityTarget; step++) ...[
                  if (step > 0) const SizedBox(width: 3),
                  Expanded(
                    child: AnimatedContainer(
                      duration: QingyaMotion.duration(
                        context,
                        QingyaMotion.standard,
                      ),
                      decoration: BoxDecoration(
                        color: step < pityCount
                            ? Color.lerp(
                                c.working.withValues(alpha: 0.72),
                                c.working,
                                (step + 1) / pityTarget,
                              )
                            : (step == pityTarget - 1
                                ? c.workingSoft
                                : c.surfaceSubtle),
                        borderRadius: BorderRadius.circular(QingyaRadius.pill),
                        border: step == pityTarget - 1 && step >= pityCount
                            ? Border.all(
                                color: c.working.withValues(alpha: 0.45),
                                width: 0.8,
                              )
                            : null,
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ],
      );
    }

    final traits = garden.todayForecast.traits.take(3).toList();
    Widget buildAffinityRow() {
      if (traits.isEmpty) return const SizedBox.shrink();
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const SizedBox(height: 14),
          const QingyaDashedDivider(),
          const SizedBox(height: 11),
          Row(
            children: [
              Icon(Icons.spa_outlined, size: 14, color: c.textSecondary),
              const SizedBox(width: 5),
              Text(
                '今日花缘感应',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: c.textSecondary,
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  '达标特征将轻微抬升对应品种的抽花权重',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 11.5, color: c.textTertiary),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final tr in traits)
                _TraitAffinityChip(
                  trait: tr,
                  onTap: () => onTapTraitVariety(tr.variety),
                ),
            ],
          ),
        ],
      );
    }

    return DashboardCard(
      padding: EdgeInsets.zero,
      borderColor: canDrawNow
          ? c.working.withValues(alpha: c.isDark ? 0.36 : 0.28)
          : null,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final availW = constraints.maxWidth;
          final wideStage = availW >= 720;
          final spacious = availW >= 1080;

          if (!wideStage) {
            return Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Center(child: buildConservatoryColumn(172, 200)),
                  const SizedBox(height: 16),
                  buildHeaderBlock(compact: true),
                  const SizedBox(height: 12),
                  buildActionRow(),
                  const SizedBox(height: 14),
                  const QingyaDashedDivider(),
                  const SizedBox(height: 14),
                  buildGrowthAndPity(),
                  buildAffinityRow(),
                ],
              ),
            );
          }

          final winW = spacious ? 236.0 : 204.0;
          final winH = spacious ? 274.0 : 238.0;
          return Padding(
            padding: EdgeInsets.all(spacious ? 22 : 18),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                SizedBox(
                  width: winW + 16,
                  child: Center(child: buildConservatoryColumn(winW, winH)),
                ),
                SizedBox(width: spacious ? 24 : 18),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      buildHeaderBlock(compact: false),
                      const SizedBox(height: 14),
                      buildActionRow(),
                      const SizedBox(height: 16),
                      const QingyaDashedDivider(),
                      const SizedBox(height: 14),
                      buildGrowthAndPity(),
                      buildAffinityRow(),
                    ],
                  ),
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}

/// 每日三档抽花仪式节点（休眠种 -> 发光待抽花苞 -> 已绽放品种标）。
class _DailyDrawMilestoneNode extends StatelessWidget {
  const _DailyDrawMilestoneNode({
    required this.slot,
    required this.threshold,
    required this.draw,
    required this.unlocked,
    this.onTapReady,
  });

  final int slot;
  final int threshold;
  final SproutDayDraw? draw;
  final bool unlocked;
  final VoidCallback? onTapReady;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final mult = sproutDrawBonusMultiplier(slot);
    final isReady = draw == null && unlocked;
    final title = draw != null
        ? draw!.variety.labelZh
        : (isReady ? '第 $slot 朵可抽' : '$threshold 分');
    final sub = draw != null
        ? '第 $slot 抽 · ${draw!.variety.rarity.labelZh}'
        : (mult > 1.0 ? '稀有 ${mult.toStringAsFixed(1)}×' : '首抽标准池');

    final borderColor = draw != null
        ? c.done.withValues(alpha: c.isDark ? 0.34 : 0.24)
        : (isReady
            ? c.working.withValues(alpha: c.isDark ? 0.54 : 0.44)
            : c.hairline);
    final bgColor = draw != null
        ? c.doneSoft.withValues(alpha: c.isDark ? 0.36 : 0.56)
        : (isReady
            ? c.workingSoft.withValues(alpha: c.isDark ? 0.42 : 0.62)
            : c.surfaceSubtle.withValues(alpha: c.isDark ? 0.55 : 0.72));

    final card = AnimatedContainer(
      duration: QingyaMotion.duration(context, QingyaMotion.standard),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: bgColor,
        borderRadius: BorderRadius.circular(QingyaRadius.sm),
        border: Border.all(color: borderColor, width: isReady ? 1.1 : 0.8),
      ),
      child: Row(
        children: [
          if (draw != null)
            QingyaPlantArt(
              stage: SproutStage.bloom,
              variety: draw!.variety,
              mood: SproutMood.done,
              size: 24,
              glowStrength: 0.25,
            )
          else if (isReady)
            Stack(
              alignment: Alignment.center,
              children: [
                QingyaBreathingDot(color: c.working, size: 12, breathing: true),
                const QingyaPropArt(
                  prop: SproutPropKind.mysterySeed,
                  size: 22,
                ),
              ],
            )
          else
            Icon(
              Icons.lock_outline_rounded,
              size: 16,
              color: c.textTertiary,
            ),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: draw != null || isReady
                        ? FontWeight.w600
                        : FontWeight.w500,
                    color: draw != null
                        ? c.textPrimary
                        : (isReady ? c.working : c.textSecondary),
                    fontFeatures: kTabularFigures,
                  ),
                ),
                const SizedBox(height: 1),
                Text(
                  sub,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11,
                    color: isReady ? c.working : c.textTertiary,
                    fontFeatures: kTabularFigures,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );

    if (!isReady || onTapReady == null) return card;
    return QingyaTapScale(
      onTap: onTapReady,
      pressedScale: 0.96,
      child: Material(
        color: Colors.transparent,
        borderRadius: BorderRadius.circular(QingyaRadius.sm),
        child: InkWell(
          onTap: onTapReady,
          borderRadius: BorderRadius.circular(QingyaRadius.sm),
          child: card,
        ),
      ),
    );
  }
}

/// 今日花缘微气候感应芯片（展示编码习惯对品种抽花权重的实时加成）。
class _TraitAffinityChip extends StatelessWidget {
  const _TraitAffinityChip({
    required this.trait,
    required this.onTap,
  });

  final SproutTraitProgress trait;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final accent = trait.qualified ? c.done : c.primary;
    return QingyaTapScale(
      onTap: onTap,
      pressedScale: 0.96,
      child: Material(
        color: Colors.transparent,
        borderRadius: BorderRadius.circular(QingyaRadius.sm),
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(QingyaRadius.sm),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            decoration: BoxDecoration(
              color: trait.qualified
                  ? c.doneSoft.withValues(alpha: c.isDark ? 0.42 : 0.65)
                  : c.surfaceSubtle.withValues(alpha: c.isDark ? 0.65 : 0.84),
              borderRadius: BorderRadius.circular(QingyaRadius.sm),
              border: Border.all(
                color: trait.qualified
                    ? c.done.withValues(alpha: 0.34)
                    : c.hairline,
                width: 0.85,
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                QingyaBreathingDot(
                  color: accent,
                  size: 6,
                  breathing: trait.qualified,
                ),
                const SizedBox(width: 6),
                Text(
                  '${trait.labelZh} · ${trait.variety.labelZh}',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: trait.qualified ? c.textPrimary : c.textSecondary,
                  ),
                ),
                const SizedBox(width: 6),
                Text(
                  trait.qualified ? 'UP' : trait.currentText,
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    color: trait.qualified ? c.done : c.textTertiary,
                    fontFeatures: kTabularFigures,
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
