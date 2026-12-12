import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../../domain/sprout_growth.dart';
import 'sprout_art.dart';

/// 轻芽灵动岛与总览动态生长嫩芽徽标：
/// - 5 档基础每日成长形态 + 8 种满级分化稀有品种，自动优先手绘水彩透明位图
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
  late final AnimationController _ctrl;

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
    _ctrl = AnimationController(vsync: this, duration: _periodForMood);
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
      _ctrl.duration = _periodForMood;
      _syncAnimation();
    }
  }

  void _syncAnimation() {
    final disableAnim = MediaQuery.disableAnimationsOf(context);
    if (_wantsMotion && !disableAnim) {
      if (!_ctrl.isAnimating) {
        _ctrl.repeat();
      }
    } else {
      if (_ctrl.isAnimating) {
        _ctrl.stop();
      }
      _ctrl.value = 0;
    }
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  Color _backdropTopForPot(SproutPot pot) => switch (pot) {
        SproutPot.terracotta => const Color(0xFF23252C),
        SproutPot.wicker => const Color(0xFF28231D),
        SproutPot.obsidian => const Color(0xFF181B22),
        SproutPot.porcelain => const Color(0xFF25282E),
        SproutPot.celadon => const Color(0xFF1B2B2A),
        SproutPot.glass => const Color(0xFF1B2A30),
        SproutPot.astral => const Color(0xFF1F2238),
        SproutPot.mossStone => const Color(0xFF212622),
        SproutPot.cnZisha => const Color(0xFF29201E),
        SproutPot.cnGeyao => const Color(0xFF262520),
        SproutPot.cnJunyao => const Color(0xFF281F2D),
        SproutPot.cnTihong => const Color(0xFF2D1B1A),
        SproutPot.cnCloisonne => const Color(0xFF192438),
      };

  Color _backdropBottomForPot(SproutPot pot) => switch (pot) {
        SproutPot.terracotta => const Color(0xFF121419),
        SproutPot.wicker => const Color(0xFF16130F),
        SproutPot.obsidian => const Color(0xFF0A0B0F),
        SproutPot.porcelain => const Color(0xFF14161A),
        SproutPot.celadon => const Color(0xFF101919),
        SproutPot.glass => const Color(0xFF0F181C),
        SproutPot.astral => const Color(0xFF101220),
        SproutPot.mossStone => const Color(0xFF121513),
        SproutPot.cnZisha => const Color(0xFF161110),
        SproutPot.cnGeyao => const Color(0xFF151411),
        SproutPot.cnJunyao => const Color(0xFF15111A),
        SproutPot.cnTihong => const Color(0xFF180E0E),
        SproutPot.cnCloisonne => const Color(0xFF0D1420),
      };

  @override
  Widget build(BuildContext context) {
    final mood = widget.growth.mood;
    final stage = widget.growth.stage;
    final variety = widget.growth.variety;
    final pot = widget.growth.equippedPot;

    final Color bloomAccent = switch (variety) {
      SproutVariety.moonlight => const Color(0xFF93C5FD),
      SproutVariety.sakura => const Color(0xFFFBCFE8),
      SproutVariety.frost => const Color(0xFF7DD3FC),
      SproutVariety.twin => const Color(0xFFF9A8D4),
      SproutVariety.cloud => const Color(0xFFBAE6FD),
      SproutVariety.amber => const Color(0xFFF59E0B),
      SproutVariety.lotus => const Color(0xFFFCE7F3),
      SproutVariety.wisteria => const Color(0xFFD8B4FE),
      SproutVariety.golden => const Color(0xFFFBBF24),
      SproutVariety.aurora => const Color(0xFFC4B5FD),
      SproutVariety.dew => const Color(0xFFFED7AA),
      SproutVariety.cnYingchun ||
      SproutVariety.cnOsmanthus ||
      SproutVariety.cnChrysanthemum ||
      SproutVariety.cnWintersweet =>
        const Color(0xFFF5C451),
      SproutVariety.cnPeach ||
      SproutVariety.cnBegonia ||
      SproutVariety.cnHibiscus ||
      SproutVariety.cnRedLotus =>
        const Color(0xFFF5A3B7),
      SproutVariety.cnChinarose ||
      SproutVariety.cnAzalea ||
      SproutVariety.cnPomegranate ||
      SproutVariety.cnCamellia ||
      SproutVariety.cnPlum ||
      SproutVariety.cnPeony =>
        const Color(0xFFE86F7A),
      SproutVariety.cnGardenia ||
      SproutVariety.cnApricot ||
      SproutVariety.cnNarcissus ||
      SproutVariety.cnMagnolia ||
      SproutVariety.cnQionghua =>
        const Color(0xFFFAF1DC),
      SproutVariety.cnOrchid => const Color(0xFF9CD4BE),
      _ => const Color(0xFFFDE68A),
    };

    final borderAccent = switch (mood) {
      SproutMood.confirm => const Color(0xFFEF5F6B),
      SproutMood.working => const Color(0xFF34D399),
      SproutMood.done =>
        stage == SproutStage.bloom ? bloomAccent : const Color(0xFF22BE8A),
      SproutMood.idle => stage == SproutStage.bloom
          ? bloomAccent.withValues(alpha: 0.60)
          : pot == SproutPot.astral
              ? const Color(0xFFFDE68A).withValues(alpha: 0.34)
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
          // 前 45% 周期做两次轻快摇晃，后半段短停，提醒醒目又不杂乱。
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
              padding: EdgeInsets.all(widget.showBackdrop ? widget.size * 0.08 : 0),
              child: QingyaPlantArt(
                stage: stage,
                variety: variety,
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
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [
                  _backdropTopForPot(pot),
                  _backdropBottomForPot(pot),
                ],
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
