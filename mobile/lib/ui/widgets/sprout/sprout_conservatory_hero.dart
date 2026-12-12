import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../../domain/sprout_garden.dart';
import '../../../domain/sprout_growth.dart';
import '../../../theme/qingya_motion.dart';
import '../../../theme/qingya_theme.dart';
import '../common/dashboard_card.dart';
import '../common/sprout_art.dart';
import '../common/sprout_living_stage.dart';
import 'sprout_theme_tokens.dart';

/// 轻芽温室主舞台。
///
/// 版面只保留三层信息，避免同一件事反复出现：
/// 1. 今日花朵：名称、稀有度、状态与一句低语；
/// 2. 成长花茎：一条贯穿三档阈值的花茎，节点本身就是三次抽花的状态；
/// 3. 附注：典藏保底与今日花缘，用安静的文字行呈现。
/// 颜色约定：琥珀色只表示「现在可以抽」或传说相关，绿色只表示成长进度，其余一律中性。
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
    required this.onDrawPoolChanged,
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
  final ValueChanged<SproutDrawPool> onDrawPoolChanged;
  final VoidCallback onDrawToday;
  final VoidCallback? onHarvestToday;
  final VoidCallback? onOpenTodayNote;
  final ValueChanged<SproutVariety> onTapTraitVariety;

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
    final isPityToday = lottery.todayIsPity || (todaySpec?.isPity == true);

    final heroTitle = (drawnToday && drawnVariety != null)
        ? drawnVariety.labelZh
        : (canDrawNow ? '今日花朵待抽取' : live.displayTitle);

    final moodAccent = live.mood == SproutMood.confirm
        ? c.confirm
        : (canDrawNow ? c.working : c.done);

    final activePool = garden.profile.drawPool;
    final unlockedLegendaries = {
      for (final a in garden.almanac)
        if (a.unlocked && a.variety.isLegendary) a.variety,
    };
    final poolLegendaries = sproutLegendariesForPool(activePool);
    final missingLegendaries = [
      for (final leg in poolLegendaries)
        if (!unlockedLegendaries.contains(leg)) leg,
    ];
    final nextPityLabel = missingLegendaries.isNotEmpty
        ? '「${missingLegendaries.first.labelZh}」'
        : '当前池传说典藏';

    final thresholds = lottery.drawThresholds.length == kSproutMaxDailyDraws
        ? lottery.drawThresholds
        : kSproutDrawThresholds;
    final drawsBySlot = {
      for (final d in lottery.todayDraws) d.slot: d,
    };

    // 花茎右上角只说一件事：现在能不能抽，或者还差多少分。
    final String trackStatus;
    if (canDrawNow) {
      trackStatus =
          drawsRemaining > 1 ? '可抽 $drawsRemaining 朵' : '第 $nextSlot 朵可以抽了';
    } else if (drawsUnlocked >= maxDraws) {
      trackStatus = '今日 $maxDraws 抽已完成';
    } else {
      final nextUnlockScore = sproutNextDrawThreshold(effectiveScore);
      final remain =
          (nextUnlockScore - effectiveScore).clamp(1, nextUnlockScore);
      trackStatus = '再得 $remain 分解锁第 ${drawsUnlocked + 1} 抽';
    }

    final pityTarget =
        lottery.pityTarget > 0 ? lottery.pityTarget : kSproutLotteryPityTarget;
    final pityCount = lottery.pityCount.clamp(0, pityTarget);
    final remToPity = (pityTarget - pityCount).clamp(1, pityTarget);
    final pityHot = remToPity <= 1;
    final pityHint = canDrawNow && pityHot
        ? '本次必出传说$nextPityLabel'
        : (pityHot ? '下次必出传说$nextPityLabel' : '再抽 $remToPity 次必出传说');

    final activeSkyPhase =
        skyPhaseOverride ?? GreenhouseSkyPhase.fromHour(DateTime.now().hour);

    Widget buildConservatoryColumn(double winW, double winH) {
      final canCare =
          !(canDrawNow && !drawnToday) && live.mood != SproutMood.offline;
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
      final metaStyle = TextStyle(fontSize: 12.5, color: c.textTertiary);
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: 10,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(
                heroTitle,
                style: TextStyle(
                  fontSize: compact ? 20 : 24,
                  fontWeight: FontWeight.w700,
                  color: c.textPrimary,
                  letterSpacing: -0.4,
                  height: 1.2,
                ),
              ),
              if (drawnToday && drawnVariety != null)
                SproutRarityBadge(rarity: drawnVariety.rarity),
              if (drawnToday && isHarvestedToday)
                SproutHarvestSealBadge(
                  animation: sealAnimation,
                  compact: compact,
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
          const SizedBox(height: 8),
          Wrap(
            spacing: 14,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  QingyaBreathingDot(
                    color: moodAccent,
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
              Text(garden.profile.equippedPot.labelZh, style: metaStyle),
              Text(activeSkyPhase.labelZh, style: metaStyle),
              if (todaySpec != null && todaySpec.topProject.isNotEmpty)
                Text(todaySpec.topProject, style: metaStyle),
            ],
          ),
          const SizedBox(height: 12),
          MouseRegion(
            cursor: SystemMouseCursors.click,
            child: GestureDetector(
              onTap: onTapPlant,
              behavior: HitTestBehavior.opaque,
              child: AnimatedSwitcher(
                duration: QingyaMotion.duration(context, QingyaMotion.standard),
                child: Align(
                  key: ValueKey(whisper),
                  alignment: Alignment.centerLeft,
                  child: Text(
                    whisper,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13,
                      height: 1.55,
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

    Widget buildGrowthStem() {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Text(
                '今日成长',
                style: TextStyle(fontSize: 12.5, color: c.textSecondary),
              ),
              const SizedBox(width: 8),
              Text(
                '$effectiveScore',
                style: TextStyle(
                  fontSize: 22,
                  fontWeight: FontWeight.w700,
                  color: c.textPrimary,
                  height: 1.0,
                  letterSpacing: -0.4,
                  fontFeatures: kTabularFigures,
                ),
              ),
              const SizedBox(width: 3),
              Text(
                '分',
                style: TextStyle(fontSize: 12.5, color: c.textSecondary),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  trackStatus,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.end,
                  style: TextStyle(
                    fontSize: 12.5,
                    color: canDrawNow ? c.working : c.textTertiary,
                    fontWeight: canDrawNow ? FontWeight.w600 : FontWeight.w400,
                    fontFeatures: kTabularFigures,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (var slot = 1; slot <= maxDraws; slot++)
                Expanded(
                  child: _StemDrawStep(
                    slot: slot,
                    threshold: thresholds[slot - 1],
                    fill: _segmentFill(effectiveScore, thresholds, slot),
                    draw: drawsBySlot[slot],
                    unlocked: slot <= drawsUnlocked,
                    onTapReady:
                        canDrawNow && !drawingToday ? onDrawToday : null,
                  ),
                ),
            ],
          ),
        ],
      );
    }

    Widget buildActionRow() {
      final drawBtnLabel = drawingToday
          ? '抽取中…'
          : (drawsUsed == 0 ? '抽取今日花朵' : '再抽第 $nextSlot 朵');
      const btnText = TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600);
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
                padding: const EdgeInsets.symmetric(horizontal: 16),
                textStyle: btnText,
              ),
            ),
          if (todaySpec != null &&
              drawnToday &&
              !isHarvestedToday &&
              onHarvestToday != null)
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
                textStyle: btnText,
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
                textStyle: btnText,
              ),
            ),
        ],
      );
    }

    // 附注行：左侧固定宽度的小标题，右侧内容，保证两行左缘对齐。
    Widget buildNoteRow({
      required String label,
      required Widget child,
      String? tooltip,
    }) {
      final labelText = Text(
        label,
        style: TextStyle(fontSize: 12, color: c.textTertiary),
      );
      return Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 3),
            child: SizedBox(
              width: 64,
              child: tooltip == null
                  ? labelText
                  : Tooltip(message: tooltip, child: labelText),
            ),
          ),
          Expanded(child: child),
        ],
      );
    }

    Widget buildNotes() {
      final traits = garden.todayForecast.traits.take(3).toList();
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          buildNoteRow(
            label: '抽花主题',
            tooltip: '可随时切换抽花池，典藏保底共用进度并优先补齐当前池未解锁传说',
            child: Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final pool in SproutDrawPool.values)
                  FilterPill(
                    label: pool.labelZh,
                    selected: activePool == pool,
                    onTap: drawingToday ? () {} : () => onDrawPoolChanged(pool),
                  ),
              ],
            ),
          ),
          const SizedBox(height: 10),
          buildNoteRow(
            label: '典藏保底',
            child: SizedBox(
              height: 22,
              child: Row(
                children: [
                  Text(
                    '$pityCount / $pityTarget',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: c.textSecondary,
                      fontFeatures: kTabularFigures,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Flexible(
                    flex: 2,
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 220),
                      child: _PityPips(count: pityCount, target: pityTarget),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Flexible(
                    flex: 3,
                    child: Text(
                      pityHint,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        color: pityHot ? c.working : c.textTertiary,
                        fontWeight: pityHot ? FontWeight.w600 : FontWeight.w400,
                        fontFeatures: kTabularFigures,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
          if (traits.isNotEmpty) ...[
            const SizedBox(height: 10),
            buildNoteRow(
              label: '今日花缘',
              tooltip: '编码习惯达标后，会轻微抬升对应品种的抽花权重',
              child: Wrap(
                spacing: 14,
                runSpacing: 4,
                children: [
                  for (final tr in traits)
                    _TraitAffinityLink(
                      trait: tr,
                      onTap: () => onTapTraitVariety(tr.variety),
                    ),
                ],
              ),
            ),
          ],
        ],
      );
    }

    Widget buildDetailColumn({required bool compact}) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          buildHeaderBlock(compact: compact),
          SizedBox(height: compact ? 18 : 22),
          buildGrowthStem(),
          const SizedBox(height: 18),
          buildActionRow(),
          const SizedBox(height: 18),
          const QingyaDashedDivider(),
          const SizedBox(height: 14),
          buildNotes(),
        ],
      );
    }

    return DashboardCard(
      padding: EdgeInsets.zero,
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
                  Center(child: buildConservatoryColumn(184, 214)),
                  const SizedBox(height: 18),
                  buildDetailColumn(compact: true),
                ],
              ),
            );
          }

          final winW = spacious ? 248.0 : 212.0;
          final winH = spacious ? 288.0 : 246.0;
          return Padding(
            padding: EdgeInsets.all(spacious ? 24 : 18),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                SizedBox(
                  width: winW + 16,
                  child: Center(child: buildConservatoryColumn(winW, winH)),
                ),
                SizedBox(width: spacious ? 32 : 22),
                Expanded(child: buildDetailColumn(compact: false)),
              ],
            ),
          );
        },
      ),
    );
  }
}

/// 第 [slot] 段花茎的填充比例：从上一档阈值长到本档阈值。
double _segmentFill(int score, List<int> thresholds, int slot) {
  final start = slot <= 1 ? 0 : thresholds[slot - 2];
  final end = thresholds[slot - 1];
  if (end <= start) return score >= end ? 1.0 : 0.0;
  return ((score - start) / (end - start)).clamp(0.0, 1.0);
}

/// 成长花茎上的一段：左侧茎段 + 右端节点，节点下方是这一抽的说明。
/// 节点三种状态：已抽（显示花朵）、可抽（琥珀色呼吸）、未解锁（锁）。
class _StemDrawStep extends StatelessWidget {
  const _StemDrawStep({
    required this.slot,
    required this.threshold,
    required this.fill,
    required this.draw,
    required this.unlocked,
    this.onTapReady,
  });

  final int slot;
  final int threshold;
  final double fill;
  final SproutDayDraw? draw;
  final bool unlocked;
  final VoidCallback? onTapReady;

  static const double _nodeSize = 30;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final drawn = draw;
    final isReady = drawn == null && unlocked;
    final mult = sproutDrawBonusMultiplier(slot);

    final title = drawn != null
        ? drawn.variety.labelZh
        : (isReady ? '可以抽了' : '$threshold 分');
    final sub = drawn != null
        ? '第 $slot 抽 ${drawn.variety.rarity.labelZh}'
        : (mult > 1.0 ? '稀有 ${mult.toStringAsFixed(1)}×' : '标准花池');

    final Widget node;
    if (drawn != null) {
      final rarityColor =
          SproutThemeTokens.rarityColor(c, drawn.variety.rarity);
      node = Container(
        width: _nodeSize,
        height: _nodeSize,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: c.cardElevated,
          shape: BoxShape.circle,
          border: Border.all(
            color: rarityColor.withValues(alpha: 0.6),
            width: 1.2,
          ),
        ),
        child: QingyaPlantArt(
          stage: SproutStage.bloom,
          variety: drawn.variety,
          mood: SproutMood.done,
          size: 22,
          glowStrength: 0.2,
        ),
      );
    } else if (isReady) {
      node = Container(
        width: _nodeSize,
        height: _nodeSize,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: c.workingSoft,
          shape: BoxShape.circle,
          border: Border.all(color: c.working, width: 1.4),
        ),
        child: Stack(
          alignment: Alignment.center,
          children: [
            QingyaBreathingDot(color: c.working, size: 12, breathing: true),
            const QingyaPropArt(prop: SproutPropKind.mysterySeed, size: 20),
          ],
        ),
      );
    } else {
      node = Container(
        width: _nodeSize,
        height: _nodeSize,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: c.card,
          shape: BoxShape.circle,
          border: Border.all(color: c.hairline, width: 1),
        ),
        child:
            Icon(Icons.lock_outline_rounded, size: 13, color: c.textTertiary),
      );
    }

    final body = Column(
      crossAxisAlignment: CrossAxisAlignment.end,
      mainAxisSize: MainAxisSize.min,
      children: [
        SizedBox(
          height: _nodeSize,
          child: Row(
            children: [
              Expanded(
                child: Padding(
                  padding: EdgeInsets.only(left: slot == 1 ? 0 : 4, right: 4),
                  child: QingyaProgressBar(
                    value: fill,
                    color: c.done,
                    trackColor: c.hairline,
                    height: 3,
                  ),
                ),
              ),
              node,
            ],
          ),
        ),
        const SizedBox(height: 8),
        Text(
          title,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          textAlign: TextAlign.end,
          style: TextStyle(
            fontSize: 12.5,
            fontWeight:
                drawn != null || isReady ? FontWeight.w600 : FontWeight.w500,
            color: drawn != null
                ? c.textPrimary
                : (isReady ? c.working : c.textSecondary),
            fontFeatures: kTabularFigures,
          ),
        ),
        const SizedBox(height: 2),
        Text(
          sub,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          textAlign: TextAlign.end,
          style: TextStyle(
            fontSize: 11,
            color: c.textTertiary,
            fontFeatures: kTabularFigures,
          ),
        ),
      ],
    );

    if (!isReady || onTapReady == null) return body;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: Tooltip(
        message: '抽取第 $slot 朵',
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTapReady,
          child: body,
        ),
      ),
    );
  }
}

/// 典藏保底刻度：每抽一次点亮一格，最后一格描边表示保底位。
class _PityPips extends StatelessWidget {
  const _PityPips({required this.count, required this.target});

  final int count;
  final int target;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return SizedBox(
      height: 4,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (var step = 0; step < target; step++) ...[
            if (step > 0) const SizedBox(width: 2),
            Expanded(
              child: AnimatedContainer(
                duration: QingyaMotion.duration(context, QingyaMotion.standard),
                decoration: BoxDecoration(
                  color: step < count
                      ? c.working.withValues(alpha: 0.78)
                      : c.hairline,
                  borderRadius: BorderRadius.circular(QingyaRadius.pill),
                  border: step == target - 1 && step >= count
                      ? Border.all(
                          color: c.working.withValues(alpha: 0.5),
                          width: 0.8,
                        )
                      : null,
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// 今日花缘：品种名 + 对应的编码习惯，达标时带一个绿色上箭头。
class _TraitAffinityLink extends StatelessWidget {
  const _TraitAffinityLink({
    required this.trait,
    required this.onTap,
  });

  final SproutTraitProgress trait;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Material(
      color: Colors.transparent,
      borderRadius: BorderRadius.circular(QingyaRadius.xs),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(QingyaRadius.xs),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 3),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                trait.variety.labelZh,
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  color: trait.qualified ? c.textPrimary : c.textSecondary,
                ),
              ),
              const SizedBox(width: 5),
              Text(
                trait.labelZh,
                style: TextStyle(fontSize: 12, color: c.textTertiary),
              ),
              const SizedBox(width: 3),
              if (trait.qualified)
                Icon(Icons.arrow_upward_rounded, size: 13, color: c.done)
              else
                Text(
                  trait.currentText,
                  style: TextStyle(
                    fontSize: 11,
                    color: c.textTertiary,
                    fontFeatures: kTabularFigures,
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
