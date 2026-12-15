import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../../domain/sprout_growth.dart';
import '../../../theme/qingya_motion.dart';
import 'sprout_art.dart';

/// 轻芽灵动岛与总览纯矢量状态小芽徽标：
/// - 5 档基础每日成长形态，纯矢量绘制（零位图资源）
/// - 5 种实时情绪响应：离线灰阶、空闲静置、运行舒展发光、待确认轻晃变色、完成亮起
/// - 空闲与离线态不启动动画循环，保持零额外开销；遵循系统减弱动态效果设置。
class QingyaSproutBadge extends StatefulWidget {
  const QingyaSproutBadge({
    super.key,
    required this.growth,
    this.size = 24,
    this.dotColor,
    this.showBackdrop = true,
    this.animate = true,
  });

  final SproutGrowthState growth;
  final double size;

  /// 右下角连接状态小圆点颜色（传 null 时不绘制状态角点）。
  final Color? dotColor;

  /// 是否显示深邃黑曜石圆形底托（灵动岛顶栏/胶囊使用 true，独立展示可使用 false）。
  final bool showBackdrop;

  /// 允许测试或低功耗场景关闭循环动画。
  final bool animate;

  @override
  State<QingyaSproutBadge> createState() => _QingyaSproutBadgeState();
}

class _QingyaSproutBadgeState extends State<QingyaSproutBadge>
    with SingleTickerProviderStateMixin {
  late final QingyaThrottledLoop _ctrl;

  bool get _wantsMotion =>
      widget.animate && widget.growth.mood.shouldAnimate;

  Duration get _periodForMood => switch (widget.growth.mood) {
        SproutMood.confirm => const Duration(milliseconds: 1700),
        SproutMood.working => const Duration(milliseconds: 2600),
        _ => const Duration(milliseconds: 2200),
      };

  @override
  void initState() {
    super.initState();
    _ctrl = QingyaThrottledLoop(
      vsync: this,
      period: _periodForMood,
      minFrameInterval: QingyaMotion.islandLoopFrameInterval,
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncAnimation();
  }

  @override
  void didUpdateWidget(covariant QingyaSproutBadge oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.growth.mood != widget.growth.mood ||
        oldWidget.animate != widget.animate) {
      _ctrl.period = _periodForMood;
      _syncAnimation();
    }
  }

  void _syncAnimation() {
    final disableAnim = QingyaMotion.isReduced(context);
    if (_wantsMotion && !disableAnim) {
      _ctrl.start();
    } else {
      _ctrl.stop(resetValue: 0);
    }
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final mood = widget.growth.mood;
    final stage = widget.growth.stage;
    const bloomAccent = Color(0xFFFDE68A);

    final borderAccent = switch (mood) {
      SproutMood.confirm => const Color(0xFFEF5F6B),
      SproutMood.working => const Color(0xFF34D399),
      SproutMood.done =>
        stage == SproutStage.bloom ? bloomAccent : const Color(0xFF22BE8A),
      SproutMood.idle => stage == SproutStage.bloom
          ? bloomAccent.withValues(alpha: 0.60)
          : Colors.white.withValues(alpha: 0.16),
      SproutMood.offline => Colors.white.withValues(alpha: 0.12),
    };

    final glyph = AnimatedBuilder(
      animation: _ctrl,
      builder: (context, _) {
        final phase = _ctrl.value;
        double tilt = 0;
        double glow = 0.28;
        double scale = 1.0;

        if (mood == SproutMood.working) {
          final wave = math.sin(phase * 2 * math.pi);
          tilt = wave * 0.075;
          glow = 0.45 + 0.35 * (0.5 + 0.5 * math.cos(phase * 2 * math.pi));
          scale = 1.0 + 0.025 * (0.5 + 0.5 * wave);
        } else if (mood == SproutMood.confirm) {
          if (phase < 0.45) {
            final local = phase / 0.45;
            final env = math.sin(local * math.pi);
            tilt = math.sin(local * 4 * math.pi) * 0.16 * env;
            scale = 1.0 + 0.045 * env;
          }
          glow = 0.55 + 0.40 * (0.5 + 0.5 * math.sin(phase * 2 * math.pi));
        } else if (mood == SproutMood.done) {
          glow = 0.65;
        } else if (mood == SproutMood.offline) {
          glow = 0.0;
        }

        return Transform.scale(
          scale: scale,
          child: Transform.rotate(
            angle: tilt,
            alignment: const Alignment(0, 0.55),
            child: Padding(
              padding:
                  EdgeInsets.all(widget.showBackdrop ? widget.size * 0.08 : 0),
              child: QingyaPlantArt(
                stage: stage,
                mood: mood,
                size: widget.size,
                glowStrength: glow,
              ),
            ),
          ),
        );
      },
    );

    final body = widget.showBackdrop
        ? Container(
            width: widget.size,
            height: widget.size,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              gradient: const LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [Color(0xFF23252C), Color(0xFF121419)],
              ),
              border: Border.all(
                color: borderAccent.withValues(
                  alpha: mood == SproutMood.confirm ? 0.72 : 0.48,
                ),
                width: mood == SproutMood.confirm ? 1.1 : 0.9,
              ),
              boxShadow: (mood == SproutMood.confirm ||
                      mood == SproutMood.working ||
                      stage == SproutStage.bloom)
                  ? [
                      BoxShadow(
                        color: borderAccent.withValues(
                          alpha: mood == SproutMood.confirm ? 0.32 : 0.24,
                        ),
                        blurRadius: 7,
                        spreadRadius: 0.2,
                      ),
                    ]
                  : null,
            ),
            clipBehavior: Clip.antiAlias,
            child: glyph,
          )
        : SizedBox.square(dimension: widget.size, child: glyph);

    if (widget.dotColor == null) return body;

    final dotSize = (widget.size * 0.28).clamp(6.0, 9.0);
    return Stack(
      clipBehavior: Clip.none,
      children: [
        body,
        Positioned(
          right: -1,
          bottom: -1,
          child: Container(
            width: dotSize,
            height: dotSize,
            decoration: BoxDecoration(
              color: widget.dotColor,
              shape: BoxShape.circle,
              border: Border.all(color: const Color(0xF50B0C0F), width: 1.4),
            ),
          ),
        ),
      ],
    );
  }
}
