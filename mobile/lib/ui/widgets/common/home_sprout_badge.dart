import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../../domain/formatters.dart';
import '../../../domain/sprout_growth.dart';
import '../../../theme/qingya_theme.dart';
import 'glass_surface.dart';
import 'qingya_sprout.dart';
import 'sprout_art.dart';

/// 总览顶栏标题旁的纯矢量状态小芽徽章（手机端与桌面宽屏通用）：
/// - 高度严格控制在单行顶栏内（28px），不挤占数据区
/// - 仅在首次出现、成长进阶或实时状态切换时触发一次柔和微动，静置零额外 GPU 消耗
class HomeSproutHeaderBadge extends StatefulWidget {
  const HomeSproutHeaderBadge({
    super.key,
    required this.growth,
    required this.onTap,
  });

  final SproutGrowthState growth;
  final VoidCallback onTap;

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
    final stageChanged = oldWidget.growth.stage != widget.growth.stage;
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
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 弹出今日状态小芽详情弹层：展示 5 档活跃阶段、当前实时情绪与今日产出指标。
Future<void> showSproutGrowthSheet(
  BuildContext context, {
  required SproutGrowthState growth,
  required int doneCount,
  required int confirmCount,
  VoidCallback? onOpenSessions,
  Widget Function(
    Widget Function(
      SproutGrowthState liveGrowth,
      int liveDoneCount,
      int liveConfirmCount,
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
      ) {
        return _SproutGrowthSheetBody(
          growth: g,
          doneCount: done,
          confirmCount: confirm,
          onOpenSessions: onOpenSessions,
        );
      }

      if (liveConsumer != null) {
        return liveConsumer(render);
      }
      return render(growth, doneCount, confirmCount);
    },
  );
}

class _SproutGrowthSheetBody extends StatelessWidget {
  const _SproutGrowthSheetBody({
    required this.growth,
    required this.doneCount,
    required this.confirmCount,
    this.onOpenSessions,
  });

  final SproutGrowthState growth;
  final int doneCount;
  final int confirmCount;
  final VoidCallback? onOpenSessions;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final mood = growth.mood;
    final stage = growth.stage;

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

    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Container(
                width: 68,
                height: 68,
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
                child: QingyaPlantArt(
                  stage: stage,
                  mood: mood,
                  size: 52,
                  glowStrength: mood == SproutMood.offline ? 0 : 0.55,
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
                    Text(
                      stage.descriptionZh,
                      style: TextStyle(
                        fontSize: 12,
                        height: 1.4,
                        color: c.textSecondary,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),

          // 今日活跃进度条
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
                          ? '今日活跃分 ${growth.score}'
                          : '今日活跃分 ${growth.score} / ${stage.nextThreshold}',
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
              ],
            ),
          ),
          const SizedBox(height: 12),

          // 5 档状态形态总览
          Row(
            children: [
              for (final s in SproutStage.values)
                Expanded(
                  child: _StageStepCell(
                    stage: s,
                    currentStage: stage,
                    mood: mood,
                  ),
                ),
            ],
          ),
          const SizedBox(height: 12),

          // 今日统计（Token、有效调用、完成会话）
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
                    value: '$doneCount 轮',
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
                  '次日零点自然重置',
                  style: TextStyle(
                    fontSize: 11.5,
                    color: c.textTertiary,
                    fontFeatures: kTabularFigures,
                  ),
                ),
              ),
              if (confirmCount > 0 && onOpenSessions != null)
                TextButton(
                  onPressed: () {
                    Navigator.of(context).pop();
                    onOpenSessions!();
                  },
                  style: TextButton.styleFrom(
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    minimumSize: const Size(0, 32),
                  ),
                  child: Text(
                    '待确认 ($confirmCount)',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: c.confirm,
                    ),
                  ),
                ),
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
  });

  final SproutStage stage;
  final SproutStage currentStage;
  final SproutMood mood;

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
