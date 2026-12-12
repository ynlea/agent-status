import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../../domain/sprout_growth.dart';
import '../../../theme/qingya_motion.dart';
import '../../../theme/qingya_theme.dart';
import '../../shell/responsive_layout.dart';
import 'glass_surface.dart';
import 'sprout_art.dart';

/// 温室天光时段（随本地时间自然流转：晨雾 / 晴昼 / 暮霞 / 夜色）。
enum GreenhouseSkyPhase {
  morning,
  day,
  dusk,
  night;

  static GreenhouseSkyPhase fromHour(int hour) {
    if (hour >= 5 && hour < 10) return GreenhouseSkyPhase.morning;
    if (hour >= 10 && hour < 17) return GreenhouseSkyPhase.day;
    if (hour >= 17 && hour < 20) return GreenhouseSkyPhase.dusk;
    return GreenhouseSkyPhase.night;
  }

  String get labelZh => switch (this) {
        GreenhouseSkyPhase.morning => '晨光微露',
        GreenhouseSkyPhase.day => '晴昼暖窗',
        GreenhouseSkyPhase.dusk => '暮霞斜照',
        GreenhouseSkyPhase.night => '静夜清辉',
      };
}

/// 轻芽温室拱形景窗活物舞台：
/// - 拱形玻璃景窗 + 细窗棱 + 随早午晚柔和流转的天光与呼吸光束
/// - 三层真栽种盆栽（花茎以盆土为轴微风摇曳、前盆沿自然遮挡）
/// - 品种专属微粒子（光斑 / 落樱 / 霜晶 / 流萤 / 紫藤瓣）与偶发水彩小生灵访客
/// - 轻触盆栽触发摇叶散瓣；点击右下角细雾水滴触发温和喷雾滋润反馈
/// - 切出页面或开启系统减弱动态效果时自动停止循环动画，零多余能耗
class QingyaGreenhouseWindowStage extends StatefulWidget {
  const QingyaGreenhouseWindowStage({
    super.key,
    required this.stage,
    this.variety,
    required this.pot,
    this.mood = SproutMood.idle,
    this.featuredBadge,
    this.canDrawNow = false,
    this.width = 156,
    this.height = 178,
    this.animate = true,
    this.onTapPlant,
    this.onMistPlant,
    this.onTapCritter,
    this.hourOverride,
    this.skyPhaseOverride,
    this.mistTriggerTick = 0,
    this.breezeTriggerTick = 0,
    this.showCornerMistButton = true,
    this.animatePotSwap = true,
  });

  final SproutStage stage;
  final SproutVariety? variety;
  final SproutPot pot;
  final SproutMood mood;
  final SproutBadgeKind? featuredBadge;
  final bool canDrawNow;
  final double width;
  final double height;
  final bool animate;
  final VoidCallback? onTapPlant;
  final VoidCallback? onMistPlant;
  final VoidCallback? onTapCritter;
  final int? hourOverride;
  final GreenhouseSkyPhase? skyPhaseOverride;
  final int mistTriggerTick;
  final int breezeTriggerTick;
  final bool showCornerMistButton;
  final bool animatePotSwap;

  @override
  State<QingyaGreenhouseWindowStage> createState() =>
      _QingyaGreenhouseWindowStageState();
}

class _QingyaGreenhouseWindowStageState
    extends State<QingyaGreenhouseWindowStage> with TickerProviderStateMixin {
  late final AnimationController _ambientCtrl;
  late final AnimationController _tapCtrl;
  late final AnimationController _mistCtrl;
  late final AnimationController _critterCtrl;
  late final AnimationController _breezeCtrl;

  @override
  void initState() {
    super.initState();
    _ambientCtrl = AnimationController(
      vsync: this,
      duration: const Duration(seconds: 12),
    );
    _tapCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 850),
    );
    _mistCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1150),
    );
    _critterCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 960),
    );
    _breezeCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1120),
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncAmbient();
  }

  @override
  void didUpdateWidget(covariant QingyaGreenhouseWindowStage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.animate != widget.animate || oldWidget.mood != widget.mood) {
      _syncAmbient();
    }
    if (oldWidget.mistTriggerTick != widget.mistTriggerTick &&
        widget.mistTriggerTick > 0 &&
        widget.animate &&
        !QingyaMotion.isReducedNow(context)) {
      unawaited(_mistCtrl.forward(from: 0));
    }
    if (oldWidget.breezeTriggerTick != widget.breezeTriggerTick &&
        widget.breezeTriggerTick > 0 &&
        widget.animate &&
        !QingyaMotion.isReducedNow(context)) {
      unawaited(_breezeCtrl.forward(from: 0));
    }
  }

  void _syncAmbient() {
    final reduced = QingyaMotion.isReduced(context);
    final visible = ShellBranchScope.isVisibleOf(context);
    final tickerEnabled = TickerMode.valuesOf(context).enabled;
    final wantsRun = widget.animate &&
        !reduced &&
        visible &&
        tickerEnabled &&
        widget.mood != SproutMood.offline;
    if (wantsRun) {
      if (!_ambientCtrl.isAnimating) {
        _ambientCtrl.repeat();
      }
    } else {
      if (_ambientCtrl.isAnimating) {
        _ambientCtrl.stop();
      }
      _ambientCtrl.value = 0;
    }
  }

  @override
  void dispose() {
    _ambientCtrl.dispose();
    _tapCtrl.dispose();
    _mistCtrl.dispose();
    _critterCtrl.dispose();
    _breezeCtrl.dispose();
    super.dispose();
  }

  void _handlePlantTap() {
    qingyaHapticSelection();
    if (!QingyaMotion.isReducedNow(context) && widget.animate) {
      unawaited(_tapCtrl.forward(from: 0));
    }
    widget.onTapPlant?.call();
  }

  void _handleMistTap() {
    qingyaHapticLight();
    if (!QingyaMotion.isReducedNow(context) && widget.animate) {
      unawaited(_mistCtrl.forward(from: 0));
    }
    widget.onMistPlant?.call();
  }

  void _handleCritterTap() {
    qingyaHapticSelection();
    if (!QingyaMotion.isReducedNow(context) && widget.animate) {
      unawaited(_critterCtrl.forward(from: 0));
    }
    widget.onTapCritter?.call();
  }

  SproutCritterKind _resolveCritter(GreenhouseSkyPhase phase) {
    if (phase == GreenhouseSkyPhase.night ||
        widget.variety == SproutVariety.moonlight ||
        widget.variety == SproutVariety.aurora ||
        widget.variety == SproutVariety.cnWintersweet ||
        widget.variety == SproutVariety.cnQionghua) {
      return SproutCritterKind.firefly;
    }
    if (widget.stage == SproutStage.seed ||
        widget.stage == SproutStage.germinate ||
        widget.pot == SproutPot.mossStone) {
      return SproutCritterKind.ladybug;
    }
    return switch (widget.variety) {
      SproutVariety.sakura ||
      SproutVariety.wisteria ||
      SproutVariety.twin ||
      SproutVariety.lotus ||
      SproutVariety.cnPeach ||
      SproutVariety.cnApricot ||
      SproutVariety.cnBegonia ||
      SproutVariety.cnRedLotus ||
      SproutVariety.cnHibiscus ||
      SproutVariety.cnPeony ||
      SproutVariety.cnPlum ||
      SproutVariety.cnMagnolia =>
        SproutCritterKind.butterfly,
      SproutVariety.sunny ||
      SproutVariety.golden ||
      SproutVariety.amber ||
      SproutVariety.dew ||
      SproutVariety.cnYingchun ||
      SproutVariety.cnOsmanthus ||
      SproutVariety.cnChrysanthemum ||
      SproutVariety.cnPomegranate ||
      SproutVariety.cnChinarose ||
      SproutVariety.cnAzalea =>
        SproutCritterKind.bee,
      SproutVariety.frost || SproutVariety.cloud => SproutCritterKind.butterfly,
      _ => SproutCritterKind.butterfly,
    };
  }

  Color _particleColor(GreenhouseSkyPhase phase, bool isDark) {
    if (widget.stage == SproutStage.bloom && widget.variety != null) {
      return switch (widget.variety!) {
        SproutVariety.sakura ||
        SproutVariety.twin ||
        SproutVariety.lotus ||
        SproutVariety.cnPeach ||
        SproutVariety.cnBegonia ||
        SproutVariety.cnHibiscus ||
        SproutVariety.cnRedLotus =>
          const Color(0xFFF6B8C8),
        SproutVariety.cnChinarose ||
        SproutVariety.cnAzalea ||
        SproutVariety.cnPomegranate ||
        SproutVariety.cnCamellia ||
        SproutVariety.cnPlum ||
        SproutVariety.cnPeony =>
          const Color(0xFFF08A95),
        SproutVariety.cnGardenia ||
        SproutVariety.cnApricot ||
        SproutVariety.cnNarcissus ||
        SproutVariety.cnMagnolia ||
        SproutVariety.cnQionghua =>
          const Color(0xFFFAF3E0),
        SproutVariety.cnOrchid => const Color(0xFFA7DFC6),
        SproutVariety.cnYingchun ||
        SproutVariety.cnOsmanthus ||
        SproutVariety.cnChrysanthemum ||
        SproutVariety.cnWintersweet =>
          const Color(0xFFF7CE68),
        SproutVariety.wisteria => const Color(0xFFD8B4FE),
        SproutVariety.frost || SproutVariety.cloud => const Color(0xFFBAE6FD),
        SproutVariety.moonlight => const Color(0xFFBFDBFE),
        SproutVariety.aurora => const Color(0xFFA5F3FC),
        SproutVariety.amber || SproutVariety.golden => const Color(0xFFFDE68A),
        SproutVariety.dew => const Color(0xFFFED7AA),
        SproutVariety.sunny => const Color(0xFFFCE79A),
      };
    }
    if (phase == GreenhouseSkyPhase.night || isDark) {
      return const Color(0xFFA7F3D0);
    }
    return const Color(0xFFF7D58A);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final isDark = c.isDark;
    final hour = widget.hourOverride ?? DateTime.now().hour;
    final skyPhase = widget.skyPhaseOverride ?? GreenhouseSkyPhase.fromHour(hour);
    final critter = _resolveCritter(skyPhase);
    final w = widget.width;
    final h = widget.height;
    final sillH = (h * 0.135).clamp(18.0, 28.0);
    final plantBoxSize = math.min(w * 0.90, (h - sillH * 0.55) * 0.92);

    final (List<Color> skyColors, Color beamColor, Color borderColor) =
        _paletteForSky(skyPhase, isDark);

    final sillTop = isDark
        ? Color.lerp(c.cardElevated, const Color(0xFF4B3D30), 0.42)!
        : Color.lerp(c.card, const Color(0xFFE0CFB5), 0.55)!;
    final sillBot = isDark
        ? Color.lerp(c.card, const Color(0xFF282019), 0.62)!
        : Color.lerp(c.surfaceSubtle, const Color(0xFFC5AF90), 0.58)!;
    final sillHighlight = isDark
        ? const Color(0x26FFF2DB)
        : const Color(0xCCFFFDF8);

    final archRadius = BorderRadius.vertical(
      top: Radius.circular(w * 0.48),
      bottom: const Radius.circular(14),
    );

    return SizedBox(
      width: w,
      height: h,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          // 拱形玻璃景窗主体（支持天光时段平滑渐变）
          Positioned.fill(
            child: ClipRRect(
              borderRadius: archRadius,
              child: AnimatedContainer(
                duration: QingyaMotion.duration(
                  context,
                  const Duration(milliseconds: 520),
                ),
                curve: QingyaMotion.standardCurve,
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: skyColors,
                  ),
                ),
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    // 呼吸天光斜束 + 玻璃细窗棱
                    AnimatedBuilder(
                      animation: _ambientCtrl,
                      builder: (context, _) {
                        final breath = 0.72 +
                            0.28 *
                                math.sin(_ambientCtrl.value * 2 * math.pi);
                        return CustomPaint(
                          painter: _ConservatoryGlassPainter(
                            beamColor: beamColor.withValues(
                              alpha: beamColor.a * breath,
                            ),
                            mullionColor: isDark
                                ? Colors.white.withValues(alpha: 0.085)
                                : const Color(0xFF6B8071)
                                    .withValues(alpha: 0.16),
                            sillHeight: sillH,
                            isNight: skyPhase == GreenhouseSkyPhase.night,
                          ),
                        );
                      },
                    ),

                    // 温润木质窗台底座
                    Positioned(
                      left: 0,
                      right: 0,
                      bottom: 0,
                      height: sillH,
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            begin: Alignment.topCenter,
                            end: Alignment.bottomCenter,
                            colors: [sillTop, sillBot],
                          ),
                          border: Border(
                            top: BorderSide(color: sillHighlight, width: 1),
                          ),
                        ),
                      ),
                    ),

                    // 花盆底座落影（落在木质窗台表面）
                    Positioned(
                      bottom: sillH * 0.40,
                      left: (w - plantBoxSize * 0.44) / 2,
                      width: plantBoxSize * 0.44,
                      height: 8,
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(99),
                          gradient: RadialGradient(
                            colors: [
                              Colors.black.withValues(
                                alpha: isDark ? 0.50 : 0.22,
                              ),
                              Colors.transparent,
                            ],
                          ),
                        ),
                      ),
                    ),

                    // 核心三层真栽种盆栽（点击摇叶散瓣 + 换盆弹性过渡 + 微风联动）
                    Positioned(
                      bottom: sillH * 0.36,
                      left: (w - plantBoxSize) / 2,
                      width: plantBoxSize,
                      height: plantBoxSize,
                      child: Semantics(
                        button: widget.onTapPlant != null,
                        label: widget.canDrawNow
                            ? '待抽取今日花朵'
                            : (widget.variety?.labelZh ?? widget.stage.labelZh),
                        child: MouseRegion(
                          cursor: widget.onTapPlant != null
                              ? SystemMouseCursors.click
                              : MouseCursor.defer,
                          child: GestureDetector(
                            behavior: HitTestBehavior.translucent,
                            onTap: _handlePlantTap,
                            child: AnimatedBuilder(
                              animation: Listenable.merge([
                                _tapCtrl,
                                _mistCtrl,
                                _breezeCtrl,
                              ]),
                              builder: (context, _) {
                                double extraTilt = 0;
                                double extraScale = 1.0;
                                final tapT = _tapCtrl.value;
                                if (tapT > 0 && tapT < 1) {
                                  final env = math.sin(tapT * math.pi);
                                  extraTilt +=
                                      math.sin(tapT * 4 * math.pi) * 0.075 * env;
                                  extraScale += 0.045 * env;
                                }
                                final mistT = _mistCtrl.value;
                                if (mistT > 0 && mistT < 1) {
                                  final env = math.sin(mistT * math.pi);
                                  extraScale += 0.055 * env;
                                  extraTilt +=
                                      math.sin(mistT * 2 * math.pi) * 0.03 * env;
                                }
                                final breezeT = _breezeCtrl.value;
                                if (breezeT > 0 && breezeT < 1) {
                                  final decay = math.exp(-breezeT * 2.2) *
                                      math.sin(breezeT * math.pi);
                                  extraTilt += math.sin(breezeT * 3.5 * math.pi) *
                                      0.13 *
                                      decay;
                                }
                                if (widget.canDrawNow) {
                                  return Center(
                                    child: Transform.scale(
                                      scale: extraScale,
                                      child: Transform.rotate(
                                        angle: extraTilt,
                                        child: QingyaPropArt(
                                          prop: SproutPropKind.mysterySeed,
                                          size: plantBoxSize * 0.72,
                                        ),
                                      ),
                                    ),
                                  );
                                }
                                return QingyaPottedSprout(
                                  stage: widget.stage,
                                  variety: widget.variety,
                                  pot: widget.pot,
                                  mood: widget.mood,
                                  size: plantBoxSize,
                                  glowStrength: 0.48,
                                  animate: widget.animate,
                                  extraTilt: extraTilt,
                                  extraScale: extraScale,
                                  animatePotSwap: widget.animatePotSwap,
                                );
                              },
                            ),
                          ),
                        ),
                      ),
                    ),

                    // 品种氛围粒子 + 轻触散瓣 + 细密喷雾水珠 + 微风波纹 + 惊飞星尘层
                    IgnorePointer(
                      child: AnimatedBuilder(
                        animation: Listenable.merge([
                          _ambientCtrl,
                          _tapCtrl,
                          _mistCtrl,
                          _breezeCtrl,
                          _critterCtrl,
                        ]),
                        builder: (context, _) => CustomPaint(
                          painter: _GreenhouseAtmospherePainter(
                            ambientT: _ambientCtrl.value,
                            tapT: _tapCtrl.value,
                            mistT: _mistCtrl.value,
                            breezeT: _breezeCtrl.value,
                            critterT: _critterCtrl.value,
                            particleColor: _particleColor(skyPhase, isDark),
                            isPetalVariety: widget.variety ==
                                    SproutVariety.sakura ||
                                widget.variety == SproutVariety.wisteria ||
                                widget.variety == SproutVariety.twin ||
                                widget.variety == SproutVariety.lotus ||
                                widget.variety == SproutVariety.cnPeach ||
                                widget.variety == SproutVariety.cnApricot ||
                                widget.variety == SproutVariety.cnBegonia ||
                                widget.variety == SproutVariety.cnRedLotus ||
                                widget.variety == SproutVariety.cnCamellia ||
                                widget.variety == SproutVariety.cnMagnolia ||
                                widget.variety == SproutVariety.cnHibiscus ||
                                widget.variety == SproutVariety.cnPlum ||
                                widget.variety == SproutVariety.cnPeony ||
                                widget.variety == SproutVariety.cnQionghua,
                            isFrost: widget.variety == SproutVariety.frost ||
                                widget.variety == SproutVariety.cnWintersweet,
                            active: widget.mood != SproutMood.offline,
                          ),
                        ),
                      ),
                    ),

                    // 温室水彩小生灵访客（轻盈盘旋，可点击惊飞绕弧返回）
                    if (!widget.canDrawNow &&
                        widget.mood != SproutMood.offline)
                      AnimatedBuilder(
                        animation: Listenable.merge([_ambientCtrl, _critterCtrl]),
                        builder: (context, _) {
                          final t = _ambientCtrl.value * 2 * math.pi;
                          final ct = _critterCtrl.value;
                          final isLadybug =
                              critter == SproutCritterKind.ladybug;
                          final baseLeft =
                              isLadybug ? w * 0.17 : w * 0.14;
                          final baseTop =
                              isLadybug ? h * 0.56 : h * 0.19;
                          var dx = isLadybug
                              ? math.sin(t) * 3.0
                              : math.sin(t) * (w * 0.085);
                          var dy = isLadybug
                              ? math.cos(t * 2) * 1.4
                              : math.sin(t * 2) * (h * 0.045);
                          var wingPulse = isLadybug
                              ? 1.0 + 0.03 * math.sin(t * 2)
                              : 1.0 + 0.07 * math.sin(t * 14);
                          var tilt = isLadybug
                              ? math.sin(t) * 0.06
                              : math.cos(t) * 0.14;

                          if (ct > 0.01 && ct < 0.99) {
                            final arc = math.sin(ct * math.pi);
                            dx += w * (isLadybug ? 0.14 : 0.44) * arc;
                            dy -= h * (isLadybug ? 0.10 : 0.14) * math.sin(ct * 2 * math.pi).abs();
                            wingPulse = 1.0 + 0.16 * math.sin(ct * 26 * math.pi);
                            tilt += math.cos(ct * 2 * math.pi) * 0.34;
                          }

                          final critterSize = (w * 0.155).clamp(20.0, 32.0);
                          return Positioned(
                            left: (baseLeft + dx).clamp(4.0, w - critterSize - 4),
                            top: (baseTop + dy).clamp(6.0, h - sillH - critterSize),
                            child: Semantics(
                              button: true,
                              label: '轻触${critter.labelZh}',
                              child: Tooltip(
                                message: '${critter.labelZh} · 轻点互动',
                                child: MouseRegion(
                                  cursor: SystemMouseCursors.click,
                                  child: GestureDetector(
                                    behavior: HitTestBehavior.opaque,
                                    onTap: _handleCritterTap,
                                    child: Padding(
                                      padding: const EdgeInsets.all(4),
                                      child: Transform.rotate(
                                        angle: tilt,
                                        child: Transform.scale(
                                          scaleX: isLadybug ? 1.0 : wingPulse,
                                          scaleY: wingPulse,
                                          child: Opacity(
                                            opacity: 0.92,
                                            child: QingyaCritterArt(
                                              critter: critter,
                                              size: critterSize,
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          );
                        },
                      ),
                  ],
                ),
              ),
            ),
          ),

          // 景窗细边框描线
          Positioned.fill(
            child: IgnorePointer(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  borderRadius: archRadius,
                  border: Border.all(color: borderColor, width: 1),
                ),
              ),
            ),
          ),

          // 右上角展示徽章
          if (widget.featuredBadge != null)
            Positioned(
              top: 8,
              right: 8,
              child: Tooltip(
                message: widget.featuredBadge!.labelZh,
                child: AnimatedSwitcher(
                  duration: QingyaMotion.duration(context, QingyaMotion.standard),
                  transitionBuilder: (child, anim) => ScaleTransition(
                    scale: CurvedAnimation(
                      parent: anim,
                      curve: Curves.easeOutBack,
                    ),
                    child: FadeTransition(opacity: anim, child: child),
                  ),
                  child: KeyedSubtree(
                    key: ValueKey(widget.featuredBadge),
                    child: QingyaMilestoneBadgeArt(
                      badge: widget.featuredBadge!,
                      size: (w * 0.14).clamp(24.0, 32.0),
                    ),
                  ),
                ),
              ),
            ),

          // 右下角细雾照料微互动按钮（独立嵌入时保留，主舞台改由窗台照料栏控制）
          if (widget.showCornerMistButton &&
              !widget.canDrawNow &&
              widget.onMistPlant != null &&
              widget.mood != SproutMood.offline)
            Positioned(
              right: 6,
              bottom: 5,
              child: Tooltip(
                message: '轻喷水雾照料',
                child: QingyaTapScale(
                  pressedScale: 0.88,
                  onTap: _handleMistTap,
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: _handleMistTap,
                    child: Container(
                      width: 26,
                      height: 26,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: (isDark
                                ? const Color(0xFF172220)
                                : const Color(0xFFFDFBF7))
                            .withValues(alpha: 0.84),
                        border: Border.all(
                          color: (isDark ? c.done : const Color(0xFF5D8F74))
                              .withValues(alpha: 0.35),
                          width: 0.85,
                        ),
                      ),
                      child: Icon(
                        Icons.water_drop_outlined,
                        size: 13.5,
                        color: isDark
                            ? const Color(0xFF8BE2BC)
                            : const Color(0xFF3E7F61),
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  (List<Color>, Color, Color) _paletteForSky(
    GreenhouseSkyPhase phase,
    bool isDark,
  ) {
    if (isDark) {
      return switch (phase) {
        GreenhouseSkyPhase.morning => (
            const [Color(0xFF21312E), Color(0xFF172222), Color(0xFF15191A)],
            const Color(0x22FFECC2),
            const Color(0x369ADBC0),
          ),
        GreenhouseSkyPhase.day => (
            const [Color(0xFF1B2E2B), Color(0xFF132020), Color(0xFF111819)],
            const Color(0x20E2F8E8),
            const Color(0x348ED4B8),
          ),
        GreenhouseSkyPhase.dusk => (
            const [Color(0xFF2E2429), Color(0xFF1E1A22), Color(0xFF14161A)],
            const Color(0x22FBC89E),
            const Color(0x36E8B590),
          ),
        GreenhouseSkyPhase.night => (
            const [Color(0xFF172431), Color(0xFF111B24), Color(0xFF0E1419)],
            const Color(0x1EA6D8FF),
            const Color(0x348FBCE0),
          ),
      };
    }
    return switch (phase) {
      GreenhouseSkyPhase.morning => (
          const [Color(0xFFE9F4EE), Color(0xFFF9F4E8), Color(0xFFEEE6D7)],
          const Color(0x78FFF9DC),
          const Color(0x386E8F7B),
        ),
      GreenhouseSkyPhase.day => (
          const [Color(0xFFE6F2EC), Color(0xFFF6F4EC), Color(0xFFEAE2D3)],
          const Color(0x70FFFDF0),
          const Color(0x36678574),
        ),
      GreenhouseSkyPhase.dusk => (
          const [Color(0xFFF7E9DF), Color(0xFFFAF1E7), Color(0xFFECE0D2)],
          const Color(0x72FFDAB6),
          const Color(0x38A37A64),
        ),
      GreenhouseSkyPhase.night => (
          const [Color(0xFFE1EAF2), Color(0xFFEDF1F5), Color(0xFFE4E0D8)],
          const Color(0x66DCEEFF),
          const Color(0x386A8198),
        ),
    };
  }
}

/// 温室玻璃窗棱与倾斜呼吸天光束绘制器。
class _ConservatoryGlassPainter extends CustomPainter {
  const _ConservatoryGlassPainter({
    required this.beamColor,
    required this.mullionColor,
    required this.sillHeight,
    required this.isNight,
  });

  final Color beamColor;
  final Color mullionColor;
  final double sillHeight;
  final bool isNight;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    final glassBottom = h - sillHeight;

    // 柔和斜射天光束
    final beamPath = Path()
      ..moveTo(w * (isNight ? 0.45 : 0.08), 0)
      ..lineTo(w * (isNight ? 0.88 : 0.56), 0)
      ..lineTo(w * (isNight ? 0.62 : 0.92), glassBottom)
      ..lineTo(w * (isNight ? 0.16 : 0.34), glassBottom)
      ..close();
    canvas.drawPath(
      beamPath,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [beamColor, beamColor.withValues(alpha: 0)],
        ).createShader(Rect.fromLTWH(0, 0, w, glassBottom)),
    );

    // 极细玻璃窗棱（纵轴 + 横档 + 拱形内环）
    final linePaint = Paint()
      ..color = mullionColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 0.85;
    canvas.drawLine(Offset(w * 0.5, 0), Offset(w * 0.5, glassBottom), linePaint);
    canvas.drawLine(
      Offset(0, h * 0.44),
      Offset(w, h * 0.44),
      linePaint,
    );
    canvas.drawArc(
      Rect.fromLTWH(w * 0.10, h * 0.06, w * 0.80, w * 0.80),
      math.pi,
      math.pi,
      false,
      linePaint,
    );
  }

  @override
  bool shouldRepaint(covariant _ConservatoryGlassPainter old) =>
      old.beamColor != beamColor ||
      old.mullionColor != mullionColor ||
      old.isNight != isNight;
}

/// 品种专属微粒子、轻触散瓣、细雾水滴、穿堂微风与小生灵惊飞星尘绘制器。
class _GreenhouseAtmospherePainter extends CustomPainter {
  const _GreenhouseAtmospherePainter({
    required this.ambientT,
    required this.tapT,
    required this.mistT,
    required this.breezeT,
    required this.critterT,
    required this.particleColor,
    required this.isPetalVariety,
    required this.isFrost,
    required this.active,
  });

  final double ambientT;
  final double tapT;
  final double mistT;
  final double breezeT;
  final double critterT;
  final Color particleColor;
  final bool isPetalVariety;
  final bool isFrost;
  final bool active;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;

    if (active) {
      // 4 枚柔和循环微粒子（光斑 / 飘瓣 / 霜星）
      const seeds = [
        (0.24, 0.34, 0.00, 1.0),
        (0.76, 0.28, 0.27, 0.85),
        (0.68, 0.52, 0.58, 0.95),
        (0.32, 0.60, 0.81, 0.75),
      ];
      for (final (bx, by, off, scale) in seeds) {
        final p = (ambientT + off) % 1.0;
        final alpha = math.sin(p * math.pi).clamp(0.0, 1.0);
        if (alpha < 0.03) continue;

        final dx = isPetalVariety
            ? (bx * w) + math.sin(p * 2 * math.pi) * 10 + p * 12
            : (bx * w) + math.sin(p * 2 * math.pi) * 7;
        final dy = isPetalVariety
            ? (by * h) + p * h * 0.26
            : (by * h) - p * h * 0.16;

        if (isPetalVariety) {
          canvas.save();
          canvas.translate(dx, dy);
          canvas.rotate(p * 2.4 + off * 4);
          canvas.drawOval(
            Rect.fromCenter(
              center: Offset.zero,
              width: 5.5 * scale,
              height: 3.4 * scale,
            ),
            Paint()..color = particleColor.withValues(alpha: alpha * 0.78),
          );
          canvas.restore();
        } else if (isFrost) {
          final r = 2.8 * scale;
          final paint = Paint()
            ..color = particleColor.withValues(alpha: alpha * 0.82)
            ..strokeWidth = 1.0
            ..strokeCap = StrokeCap.round;
          canvas.drawLine(Offset(dx - r, dy), Offset(dx + r, dy), paint);
          canvas.drawLine(Offset(dx, dy - r), Offset(dx, dy + r), paint);
        } else {
          final r = 2.2 * scale;
          canvas.drawCircle(
            Offset(dx, dy),
            r * 1.9,
            Paint()..color = particleColor.withValues(alpha: alpha * 0.22),
          );
          canvas.drawCircle(
            Offset(dx, dy),
            r,
            Paint()..color = particleColor.withValues(alpha: alpha * 0.85),
          );
        }
      }
    }

    // 轻触盆栽瞬时散落的 6 粒花瓣/光尘
    if (tapT > 0.01 && tapT < 0.99) {
      final fade = (1.0 - tapT).clamp(0.0, 1.0);
      final ease = Curves.easeOutCubic.transform(tapT);
      for (var i = 0; i < 6; i++) {
        final angle = -math.pi * 0.85 + (i / 5) * math.pi * 0.70;
        final dist = (14 + (i % 3) * 8) * ease;
        final px = w * 0.50 + math.cos(angle) * dist;
        final py = h * 0.42 + math.sin(angle) * dist + tapT * tapT * 18;
        canvas.save();
        canvas.translate(px, py);
        canvas.rotate(tapT * 3.0 + i);
        canvas.drawOval(
          Rect.fromCenter(center: Offset.zero, width: 5.2, height: 3.2),
          Paint()..color = particleColor.withValues(alpha: fade * 0.9),
        );
        canvas.restore();
      }
    }

    // 喷雾照料晶莹细雾水珠 + 柔和叶面水光晕
    if (mistT > 0.01 && mistT < 0.99) {
      final fade = math.sin(mistT * math.pi).clamp(0.0, 1.0);
      canvas.drawCircle(
        Offset(w * 0.50, h * 0.48),
        w * 0.36,
        Paint()
          ..shader = RadialGradient(
            colors: [
              const Color(0xFFBDEBFF).withValues(alpha: fade * 0.22),
              Colors.transparent,
            ],
          ).createShader(Rect.fromCircle(center: Offset(w * 0.50, h * 0.48), radius: w * 0.36)),
      );
      final dropPaint = Paint()
        ..color = const Color(0xFFBDEBFF).withValues(alpha: fade * 0.88);
      final corePaint = Paint()
        ..color = Colors.white.withValues(alpha: fade * 0.92);
      for (var i = 0; i < 13; i++) {
        final frac = i / 12.0;
        final sx = w * (0.20 + frac * 0.60);
        final sy = h * (0.12 + (i % 3) * 0.05) +
            mistT * h * (0.36 + (i % 2) * 0.08);
        final r = (i.isEven ? 2.5 : 1.7);
        canvas.drawCircle(Offset(sx, sy), r, dropPaint);
        canvas.drawCircle(Offset(sx - 0.5, sy - 0.5), r * 0.42, corePaint);
      }
    }

    // 穿堂微风丝带与横掠花瓣
    if (breezeT > 0.01 && breezeT < 0.99) {
      final fade = math.sin(breezeT * math.pi).clamp(0.0, 1.0);
      final ribbonPaint = Paint()
        ..color = Colors.white.withValues(alpha: fade * 0.36)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.3
        ..strokeCap = StrokeCap.round;
      for (var row = 0; row < 2; row++) {
        final yBase = h * (0.28 + row * 0.24);
        final startX = -w * 0.25 + breezeT * w * 1.15;
        final path = Path()
          ..moveTo(startX, yBase)
          ..quadraticBezierTo(
            startX + w * 0.22,
            yBase - 9 + row * 6,
            startX + w * 0.46,
            yBase + 3,
          );
        canvas.drawPath(path, ribbonPaint);
      }
      for (var i = 0; i < 5; i++) {
        final px = w * 0.12 + breezeT * w * (0.72 + (i % 2) * 0.14);
        final py = h * (0.24 + i * 0.10) + math.sin(breezeT * 3 * math.pi + i) * 7;
        canvas.save();
        canvas.translate(px, py);
        canvas.rotate(breezeT * 4.5 + i);
        canvas.drawOval(
          Rect.fromCenter(center: Offset.zero, width: 5.0, height: 2.8),
          Paint()..color = particleColor.withValues(alpha: fade * 0.85),
        );
        canvas.restore();
      }
    }

    // 小生灵惊飞微光轨迹
    if (critterT > 0.02 && critterT < 0.98) {
      final fade = math.sin(critterT * math.pi).clamp(0.0, 1.0);
      for (var i = 0; i < 4; i++) {
        final lag = (critterT - i * 0.06).clamp(0.0, 1.0);
        final px = w * (0.22 + 0.42 * math.sin(lag * math.pi));
        final py = h * (0.24 - 0.10 * math.sin(lag * 2 * math.pi).abs()) + i * 2;
        canvas.drawCircle(
          Offset(px, py),
          (2.2 - i * 0.35).clamp(0.9, 2.5),
          Paint()..color = particleColor.withValues(alpha: fade * (0.72 - i * 0.14)),
        );
      }
    }
  }

  @override
  bool shouldRepaint(covariant _GreenhouseAtmospherePainter old) =>
      old.ambientT != ambientT ||
      old.tapT != tapT ||
      old.mistT != mistT ||
      old.breezeT != breezeT ||
      old.critterT != critterT ||
      old.particleColor != particleColor ||
      old.active != active;
}
