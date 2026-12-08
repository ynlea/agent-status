import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../../data/repo/sprout_repository.dart';
import '../../../domain/formatters.dart';
import '../../../domain/sprout_garden.dart';
import '../../../domain/sprout_growth.dart';
import '../../../theme/qingya_theme.dart';
import 'glass_surface.dart';
import 'qingya_sprout.dart';
import 'sprout_art.dart';

/// 总览顶栏标题旁的每日嫩芽徽章（手机端与桌面宽屏通用）：
/// - 高度严格控制在单行顶栏内（28px），不挤占数据区
/// - 仅在首次出现、成长进阶或实时状态切换时触发一次柔和微动，静置零额外 GPU 消耗
class HomeSproutHeaderBadge extends StatefulWidget {
  const HomeSproutHeaderBadge({
    super.key,
    required this.growth,
    required this.onTap,
    this.streakDays = 0,
  });

  final SproutGrowthState growth;
  final VoidCallback onTap;
  final int streakDays;

  @override
  State<HomeSproutHeaderBadge> createState() => _HomeSproutHeaderBadgeState();
}

class _HomeSproutHeaderBadgeState extends State<HomeSproutHeaderBadge>
    with SingleTickerProviderStateMixin {
  late final AnimationController _pulseCtrl;
  bool _initialized = false;

  @override
  void initState() {
    super.initState();
    _pulseCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1100),
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_initialized) {
      _initialized = true;
      if (widget.growth.mood.shouldAnimate ||
          widget.growth.stage == SproutStage.bloom) {
        _triggerMicroMotion();
      }
    }
  }

  @override
  void didUpdateWidget(covariant HomeSproutHeaderBadge oldWidget) {
    super.didUpdateWidget(oldWidget);
    final stageChanged = oldWidget.growth.stage != widget.growth.stage ||
        oldWidget.growth.variety != widget.growth.variety;
    final moodChanged = oldWidget.growth.mood != widget.growth.mood;
    if (stageChanged ||
        (moodChanged && widget.growth.mood != SproutMood.offline)) {
      _triggerMicroMotion();
    }
  }

  void _triggerMicroMotion() {
    if (!mounted) return;
    if (MediaQuery.disableAnimationsOf(context)) return;
    unawaited(_pulseCtrl.forward(from: 0));
  }

  @override
  void dispose() {
    _pulseCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final growth = widget.growth;
    final mood = growth.mood;

    final accent = switch (mood) {
      SproutMood.confirm => c.confirm,
      SproutMood.working => c.done,
      SproutMood.done => c.done,
      SproutMood.idle =>
        growth.stage == SproutStage.bloom ? c.working : c.textSecondary,
      SproutMood.offline => c.textTertiary,
    };

    final dotColor = switch (mood) {
      SproutMood.confirm => c.confirm,
      SproutMood.working => c.done,
      SproutMood.done => c.done,
      SproutMood.idle => null,
      SproutMood.offline => c.offline,
    };

    final fill = mood == SproutMood.confirm
        ? c.confirmSoft.withValues(alpha: c.isDark ? 0.82 : 0.92)
        : c.surfaceSubtle.withValues(alpha: c.isDark ? 0.78 : 0.88);
    final rim = mood == SproutMood.confirm
        ? c.confirm.withValues(alpha: 0.36)
        : (growth.stage == SproutStage.bloom
            ? c.working.withValues(alpha: 0.34)
            : c.hairline);

    final badgeText = 'Lv.${growth.stage.level}';

    return Tooltip(
      message: '${growth.stage.shortTag} · ${growth.hintText}',
      child: QingyaTapScale(
        pressedScale: 0.93,
        onTap: () {
          qingyaHapticSelection();
          _triggerMicroMotion();
          widget.onTap();
        },
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            borderRadius: BorderRadius.circular(QingyaRadius.pill),
            onTap: () {
              qingyaHapticSelection();
              _triggerMicroMotion();
              widget.onTap();
            },
            child: Container(
              height: 28,
              padding: const EdgeInsets.fromLTRB(3, 2, 8, 2),
              decoration: BoxDecoration(
                color: fill,
                borderRadius: BorderRadius.circular(QingyaRadius.pill),
                border: Border.all(color: rim, width: 0.85),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  AnimatedBuilder(
                    animation: _pulseCtrl,
                    builder: (context, child) {
                      final t = _pulseCtrl.value;
                      double angle = 0;
                      double scale = 1.0;
                      if (t > 0 && t < 1) {
                        final env = math.sin(t * math.pi);
                        angle = mood == SproutMood.confirm
                            ? math.sin(t * 4 * math.pi) * 0.16 * env
                            : math.sin(t * 2 * math.pi) * 0.08 * env;
                        scale = 1.0 + 0.06 * env;
                      }
                      return Transform.scale(
                        scale: scale,
                        child: Transform.rotate(
                          angle: angle,
                          alignment: const Alignment(0, 0.5),
                          child: child,
                        ),
                      );
                    },
                    child: QingyaSproutBadge(
                      growth: growth,
                      size: 22,
                      dotColor: dotColor,
                      animate: false,
                    ),
                  ),
                  const SizedBox(width: 5),
                  Text(
                    badgeText,
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: accent,
                      height: 1.0,
                      fontFeatures: kTabularFigures,
                    ),
                  ),
                  if (widget.streakDays >= 2 &&
                      MediaQuery.sizeOf(context).width >= 400) ...[
                    const SizedBox(width: 4),
                    Text(
                      '· ${widget.streakDays}天',
                      style: TextStyle(
                        fontSize: 10,
                        fontWeight: FontWeight.w500,
                        color: c.textTertiary,
                        height: 1.0,
                        fontFeatures: kTabularFigures,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 应用内顶部轻播报胶囊：展示破土、绽放、新品种或新徽章里程碑，点击直达温室。
class SproutCelebrationBanner extends StatelessWidget {
  const SproutCelebrationBanner({
    super.key,
    required this.event,
    required this.onDismiss,
    required this.onOpenGarden,
  });

  final SproutCelebrationEvent event;
  final VoidCallback onDismiss;
  final VoidCallback onOpenGarden;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Material(
      color: Colors.transparent,
      child: Container(
        margin: const EdgeInsets.fromLTRB(16, 10, 16, 0),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: c.cardElevated,
          borderRadius: BorderRadius.circular(QingyaRadius.md),
          border: Border.all(color: c.done.withValues(alpha: 0.42)),
          boxShadow: [
            BoxShadow(
              color: c.shadowStrong,
              blurRadius: 16,
              offset: const Offset(0, 6),
            ),
          ],
        ),
        child: Row(
          children: [
            if (event.badge != null)
              QingyaMilestoneBadgeArt(badge: event.badge!, size: 36)
            else
              QingyaPlantArt(
                stage: event.stage ?? SproutStage.bloom,
                variety: event.variety,
                mood: SproutMood.done,
                size: 36,
              ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    event.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                      color: c.textPrimary,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    event.subtitle,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11.5,
                      color: c.textSecondary,
                      height: 1.3,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            TextButton(
              onPressed: () {
                onDismiss();
                onOpenGarden();
              },
              style: TextButton.styleFrom(
                padding: const EdgeInsets.symmetric(horizontal: 10),
                minimumSize: const Size(0, 32),
              ),
              child: Text(
                '去温室',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: c.done,
                ),
              ),
            ),
            IconButton(
              onPressed: onDismiss,
              icon: Icon(Icons.close_rounded, size: 16, color: c.textTertiary),
              visualDensity: VisualDensity.compact,
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints(minWidth: 26, minHeight: 26),
            ),
          ],
        ),
      ),
    );
  }
}

/// 弹出今日嫩芽成长详情弹层：展示盆栽互动、品种预告、5 档演化、今日产出及轻芽温室入口。
Future<void> showSproutGrowthSheet(
  BuildContext context, {
  required SproutGrowthState growth,
  required int doneCount,
  required int confirmCount,
  SproutGardenSnapshot? garden,
  VoidCallback? onOpenSessions,
  VoidCallback? onOpenGarden,
  Widget Function(
    Widget Function(
      SproutGrowthState liveGrowth,
      int liveDoneCount,
      int liveConfirmCount,
      SproutGardenSnapshot? liveGarden,
    ) buildBody,
  )? liveConsumer,
}) {
  return showQingyaAdaptiveSheet<void>(
    context: context,
    desktopMaxWidth: 460,
    builder: (ctx) {
      Widget render(
        SproutGrowthState g,
        int done,
        int confirm,
        SproutGardenSnapshot? gd,
      ) {
        return _SproutGrowthSheetBody(
          growth: g,
          doneCount: done,
          confirmCount: confirm,
          garden: gd,
          onOpenSessions: onOpenSessions,
          onOpenGarden: onOpenGarden,
        );
      }

      if (liveConsumer != null) {
        return liveConsumer(render);
      }
      return render(growth, doneCount, confirmCount, garden);
    },
  );
}

class _SproutGrowthSheetBody extends StatefulWidget {
  const _SproutGrowthSheetBody({
    required this.growth,
    required this.doneCount,
    required this.confirmCount,
    this.garden,
    this.onOpenSessions,
    this.onOpenGarden,
  });

  final SproutGrowthState growth;
  final int doneCount;
  final int confirmCount;
  final SproutGardenSnapshot? garden;
  final VoidCallback? onOpenSessions;
  final VoidCallback? onOpenGarden;

  @override
  State<_SproutGrowthSheetBody> createState() => _SproutGrowthSheetBodyState();
}

class _SproutGrowthSheetBodyState extends State<_SproutGrowthSheetBody> {
  int _tapCount = 0;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final growth = widget.growth;
    final mood = growth.mood;
    final stage = growth.stage;
    final garden = widget.garden;
    final todaySpec = garden?.todaySpecimen;

    final moodColor = switch (mood) {
      SproutMood.confirm => c.confirm,
      SproutMood.working => c.done,
      SproutMood.done => c.done,
      SproutMood.idle => c.textSecondary,
      SproutMood.offline => c.textTertiary,
    };
    final moodSoft = switch (mood) {
      SproutMood.confirm => c.confirmSoft,
      SproutMood.working => c.doneSoft,
      SproutMood.done => c.doneSoft,
      SproutMood.idle => c.surfaceSubtle,
      SproutMood.offline => c.surfaceSubtle,
    };

    final nextStage = growth.isMaxStage
        ? null
        : SproutStage.values[stage.index + 1];
    final pct = (growth.stageProgress * 100).round().clamp(0, 100);
    final progressColor = growth.isMaxStage
        ? c.working
        : (mood == SproutMood.confirm ? c.confirm : c.done);

    final whisper = _tapCount > 0
        ? sproutWhisperText(
            growth,
            tapIndex: _tapCount - 1,
            cacheHitRate: todaySpec?.cacheHitRate,
            streak: garden?.summary.currentStreak ?? 0,
          )
        : (growth.isMaxStage && growth.variety != null
            ? growth.variety!.poemZh
            : stage.descriptionZh);

    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // 顶部主视觉：可轻触互动的大号盆栽 + 等级/品种与实时情绪
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              QingyaTapScale(
                pressedScale: 0.91,
                onTap: () {
                  qingyaHapticSelection();
                  setState(() => _tapCount++);
                },
                child: Tooltip(
                  message: '轻触嫩芽听听心声',
                  child: Container(
                    width: 76,
                    height: 76,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(QingyaRadius.md),
                      gradient: RadialGradient(
                        center: const Alignment(0, -0.1),
                        radius: 0.9,
                        colors: [
                          (growth.isMaxStage ? c.workingSoft : c.doneSoft)
                              .withValues(alpha: c.isDark ? 0.42 : 0.75),
                          c.surfaceSubtle.withValues(
                            alpha: c.isDark ? 0.45 : 0.65,
                          ),
                        ],
                      ),
                      border: Border.all(
                        color: (growth.isMaxStage ? c.working : c.done)
                            .withValues(alpha: 0.25),
                      ),
                    ),
                    child: QingyaPottedSprout(
                      stage: stage,
                      variety: growth.variety,
                      pot: growth.equippedPot,
                      mood: mood,
                      size: 64,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Wrap(
                      spacing: 6,
                      runSpacing: 5,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(
                          stage.shortTag,
                          style: TextStyle(
                            fontSize: 16.5,
                            fontWeight: FontWeight.w700,
                            color: c.textPrimary,
                            letterSpacing: -0.2,
                          ),
                        ),
                        if (growth.isMaxStage && growth.variety != null)
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 7,
                              vertical: 2.5,
                            ),
                            decoration: BoxDecoration(
                              color: c.workingSoft,
                              borderRadius:
                                  BorderRadius.circular(QingyaRadius.pill),
                            ),
                            child: Text(
                              growth.variety!.labelZh,
                              style: TextStyle(
                                fontSize: 10.5,
                                fontWeight: FontWeight.w600,
                                color: c.working,
                              ),
                            ),
                          ),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 2.5,
                          ),
                          decoration: BoxDecoration(
                            color: moodSoft,
                            borderRadius:
                                BorderRadius.circular(QingyaRadius.pill),
                          ),
                          child: Text(
                            mood.labelZh,
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w600,
                              color: moodColor,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    AnimatedSwitcher(
                      duration: const Duration(milliseconds: 220),
                      child: Text(
                        whisper,
                        key: ValueKey(whisper),
                        style: TextStyle(
                          fontSize: 12,
                          height: 1.4,
                          color: c.textSecondary,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),

          // 今日升级进度条 + 当日品种分化预告与实时特征胶囊
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: c.surfaceSubtle.withValues(alpha: c.isDark ? 0.68 : 0.78),
              borderRadius: BorderRadius.circular(QingyaRadius.md),
              border: Border.all(color: c.hairline),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Wrap(
                  alignment: WrapAlignment.spaceBetween,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: 8,
                  runSpacing: 4,
                  children: [
                    Text(
                      growth.isMaxStage
                          ? '今日成长分 ${growth.score}'
                          : '今日成长分 ${growth.score} / ${stage.nextThreshold}',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: c.textPrimary,
                        fontFeatures: kTabularFigures,
                      ),
                    ),
                    Text(
                      nextStage == null
                          ? '已达今日满级'
                          : '距「${nextStage.labelZh}」$pct%',
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w500,
                        color: nextStage == null ? c.working : c.textSecondary,
                        fontFeatures: kTabularFigures,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                ClipRRect(
                  borderRadius: BorderRadius.circular(QingyaRadius.pill),
                  child: LinearProgressIndicator(
                    value: growth.stageProgress,
                    minHeight: 6,
                    color: progressColor,
                    backgroundColor: c.card,
                  ),
                ),
                if (garden != null &&
                    garden.todayForecast.hintZh.trim().isNotEmpty) ...[
                  const SizedBox(height: 8),
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Padding(
                        padding: const EdgeInsets.only(top: 1.5),
                        child: Icon(
                          Icons.auto_awesome_rounded,
                          size: 13.5,
                          color: c.working,
                        ),
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          garden.todayForecast.hintZh,
                          style: TextStyle(
                            fontSize: 11.5,
                            color: c.textSecondary,
                            height: 1.35,
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(height: 12),

          // 5 档成长形态总览
          Row(
            children: [
              for (final s in SproutStage.values)
                Expanded(
                  child: _StageStepCell(
                    stage: s,
                    currentStage: stage,
                    variety: s == SproutStage.bloom ? growth.variety : null,
                    mood: mood,
                  ),
                ),
            ],
          ),
          const SizedBox(height: 12),

          // 今日养分统计（Token、有效调用、完成会话）
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
            decoration: BoxDecoration(
              color: c.card,
              borderRadius: BorderRadius.circular(QingyaRadius.md),
              border: Border.all(color: c.hairline),
            ),
            child: Row(
              children: [
                Expanded(
                  child: _MetricMiniColumn(
                    label: '今日用量',
                    value: formatTokens(growth.todayTokens, empty: '0'),
                  ),
                ),
                Container(width: 1, height: 24, color: c.divider),
                Expanded(
                  child: _MetricMiniColumn(
                    label: '有效调用',
                    value: '${growth.todayEvents} 次',
                  ),
                ),
                Container(width: 1, height: 24, color: c.divider),
                Expanded(
                  child: _MetricMiniColumn(
                    label: '完成会话',
                    value: '${widget.doneCount} 轮',
                  ),
                ),
              ],
            ),
          ),

          const SizedBox(height: 12),

          Row(
            children: [
              Expanded(
                child: Text(
                  garden != null
                      ? '累计 ${garden.summary.totalBlooms} 朵 · 次日零点自然重置'
                      : '次日零点自然重置',
                  style: TextStyle(
                    fontSize: 11.5,
                    color: c.textTertiary,
                    fontFeatures: kTabularFigures,
                  ),
                ),
              ),
              if (widget.confirmCount > 0 && widget.onOpenSessions != null)
                TextButton(
                  onPressed: () {
                    Navigator.of(context).pop();
                    widget.onOpenSessions!();
                  },
                  style: TextButton.styleFrom(
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    minimumSize: const Size(0, 32),
                  ),
                  child: Text(
                    '待确认 (${widget.confirmCount})',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: c.confirm,
                    ),
                  ),
                ),
              if (widget.onOpenGarden != null) ...[
                const SizedBox(width: 4),
                FilledButton.tonalIcon(
                  onPressed: () {
                    Navigator.of(context).pop();
                    widget.onOpenGarden!();
                  },
                  icon: const Icon(Icons.yard_outlined, size: 16),
                  label: const Text('轻芽温室'),
                  style: FilledButton.styleFrom(
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    minimumSize: const Size(0, 34),
                    textStyle: const TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ],
          ),
        ],
      ),
    );
  }
}

class _StageStepCell extends StatelessWidget {
  const _StageStepCell({
    required this.stage,
    required this.currentStage,
    required this.mood,
    this.variety,
  });

  final SproutStage stage;
  final SproutStage currentStage;
  final SproutMood mood;
  final SproutVariety? variety;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final isCurrent = stage == currentStage;
    final reached = stage.index <= currentStage.index;
    final sample = SproutGrowthState(
      stage: stage,
      mood: reached ? (isCurrent ? mood : SproutMood.done) : SproutMood.offline,
      score: stage.minScore,
      stageProgress: reached ? 1.0 : 0.0,
      todayTokens: 0,
      todayEvents: 0,
      variety: stage == SproutStage.bloom ? variety : null,
    );

    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 2),
      padding: const EdgeInsets.symmetric(vertical: 7, horizontal: 2),
      decoration: BoxDecoration(
        color: isCurrent
            ? c.doneSoft.withValues(alpha: c.isDark ? 0.55 : 0.85)
            : Colors.transparent,
        borderRadius: BorderRadius.circular(QingyaRadius.sm),
        border: isCurrent
            ? Border.all(color: c.done.withValues(alpha: 0.4))
            : null,
      ),
      child: Opacity(
        opacity: reached ? 1.0 : 0.42,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            QingyaSproutBadge(
              growth: sample,
              size: 26,
              animate: false,
            ),
            const SizedBox(height: 5),
            Text(
              stage.labelZh,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 10,
                fontWeight: isCurrent ? FontWeight.w700 : FontWeight.w500,
                color: isCurrent ? c.textPrimary : c.textSecondary,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _MetricMiniColumn extends StatelessWidget {
  const _MetricMiniColumn({
    required this.label,
    required this.value,
  });

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          value,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: 13.5,
            fontWeight: FontWeight.w700,
            color: c.textPrimary,
            fontFeatures: kTabularFigures,
          ),
        ),
        const SizedBox(height: 2),
        Text(
          label,
          style: TextStyle(
            fontSize: 11,
            color: c.textTertiary,
          ),
        ),
      ],
    );
  }
}
