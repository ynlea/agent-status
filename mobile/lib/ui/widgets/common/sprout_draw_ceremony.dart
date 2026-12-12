import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../../domain/sprout_garden.dart';
import '../../../domain/sprout_growth.dart';
import '../../../theme/qingya_theme.dart';
import '../sprout/sprout_game_chrome.dart';
import 'glass_surface.dart';
import 'sprout_art.dart';

/// 轻芽温室三幕式植物绽放抽花仪式弹窗：
/// - 第一幕（凝露蓄光）：星轨花环缓旋、花露微粒向神秘种子汇聚、光晕渐显稀有色相
/// - 第二幕（破壳绽放）：柔和光环扩散、花瓣与星芒呈抛物线飞散、盆栽弹性绽放现身
/// - 第三幕（芳名揭晓）：错峰浮现稀有标签、品种诗意文案、当日 3 抽花槽与保底进度，支持直接连抽下一朵
/// - 开启系统减弱动效（disableAnimations）时跳过前奏直接呈现揭晓态，点击仪式区也可提前跳过
class SproutDrawCeremonyDialog extends StatefulWidget {
  const SproutDrawCeremonyDialog({
    super.key,
    required this.initialResult,
    required this.pot,
    this.onDrawNext,
    this.onDrawBatch,
  });

  final SproutDrawResult initialResult;
  final SproutPot pot;
  final Future<SproutDrawResult> Function()? onDrawNext;
  final Future<SproutDrawResult> Function(int count)? onDrawBatch;

  @override
  State<SproutDrawCeremonyDialog> createState() =>
      _SproutDrawCeremonyDialogState();
}

class _SproutDrawCeremonyDialogState extends State<SproutDrawCeremonyDialog>
    with TickerProviderStateMixin {
  late SproutDrawResult _result;
  late AnimationController _ceremonyCtrl;
  late AnimationController _ambientCtrl;
  bool _started = false;
  bool _bloomHapticFired = false;
  bool _drawingNext = false;
  int _ceremonyEpoch = 0;

  @override
  void initState() {
    super.initState();
    _result = widget.initialResult;
    _ceremonyCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1850),
    )..addListener(_onCeremonyTick);
    _ambientCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 6200),
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_started) {
      _started = true;
      _startCeremony();
    }
  }

  void _startCeremony() {
    final reduced = MediaQuery.disableAnimationsOf(context);
    _bloomHapticFired = false;
    if (reduced) {
      _ceremonyCtrl.value = 1.0;
      _ambientCtrl.stop();
      _ambientCtrl.value = 0.0;
      return;
    }
    _ambientCtrl.stop();
    _ambientCtrl.value = 0.0;
    unawaited(
      _ceremonyCtrl.forward(from: 0.0).then((_) {
        if (mounted && !MediaQuery.disableAnimationsOf(context)) {
          _ambientCtrl.repeat();
        }
      }),
    );
  }

  void _onCeremonyTick() {
    if (!_bloomHapticFired && _ceremonyCtrl.value >= 0.42) {
      _bloomHapticFired = true;
      qingyaHapticLight();
    }
  }

  void _skipToReveal() {
    if (_ceremonyCtrl.value >= 0.72) return;
    qingyaHapticSelection();
    _bloomHapticFired = true;
    _ceremonyCtrl.value = 1.0;
    if (mounted && !MediaQuery.disableAnimationsOf(context)) {
      if (!_ambientCtrl.isAnimating) {
        _ambientCtrl.repeat();
      }
    }
  }

  Future<void> _handleDrawNext([int count = 1]) async {
    if (_drawingNext) return;
    Future<SproutDrawResult> Function()? action;
    if (widget.onDrawBatch != null) {
      action = () => widget.onDrawBatch!(count);
    } else if (count == 1 && widget.onDrawNext != null) {
      action = widget.onDrawNext;
    }
    if (action == null) return;
    setState(() => _drawingNext = true);
    try {
      qingyaHapticLight();
      final nextRes = await action();
      if (!mounted) return;
      setState(() {
        _result = nextRes;
        _ceremonyEpoch++;
        _drawingNext = false;
      });
      _startCeremony();
    } catch (e) {
      if (!mounted) return;
      setState(() => _drawingNext = false);
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(
          content: Text('继续抽花失败：$e'),
          behavior: SnackBarBehavior.floating,
        ),
      );
    }
  }

  @override
  void dispose() {
    _ceremonyCtrl.removeListener(_onCeremonyTick);
    _ceremonyCtrl.dispose();
    _ambientCtrl.dispose();
    super.dispose();
  }

  _CeremonyPalette _paletteFor(SproutVariety v) {
    return switch (v) {
      SproutVariety.golden => const _CeremonyPalette(
          accent: Color(0xFFFBBF24),
          secondary: Color(0xFFFDE68A),
          petalColors: [
            Color(0xFFFBBF24),
            Color(0xFFFDE68A),
            Color(0xFFF59E0B),
            Color(0xFFFFFBEB),
          ],
          bgColors: [
            Color(0xFF2B2111),
            Color(0xFF18140F),
            Color(0xFF0E0C0A),
          ],
          petalCount: 30,
          hasStars: true,
        ),
      SproutVariety.aurora => const _CeremonyPalette(
          accent: Color(0xFFA78BFA),
          secondary: Color(0xFF67E8F9),
          petalColors: [
            Color(0xFFA78BFA),
            Color(0xFF67E8F9),
            Color(0xFFF472B6),
            Color(0xFFE0E7FF),
          ],
          bgColors: [
            Color(0xFF1C1C34),
            Color(0xFF121928),
            Color(0xFF0B0F18),
          ],
          petalCount: 30,
          hasStars: true,
        ),
      SproutVariety.frost || SproutVariety.cloud => const _CeremonyPalette(
          accent: Color(0xFF7DD3FC),
          secondary: Color(0xFFBAE6FD),
          petalColors: [
            Color(0xFF7DD3FC),
            Color(0xFFE0F2FE),
            Color(0xFF38BDF8),
          ],
          bgColors: [
            Color(0xFF122330),
            Color(0xFF0E1721),
            Color(0xFF0A0F16),
          ],
          petalCount: 22,
          hasStars: true,
        ),
      SproutVariety.wisteria => const _CeremonyPalette(
          accent: Color(0xFFC4B5FD),
          secondary: Color(0xFFE9D5FF),
          petalColors: [
            Color(0xFFC4B5FD),
            Color(0xFFE9D5FF),
            Color(0xFFA78BFA),
          ],
          bgColors: [
            Color(0xFF21182E),
            Color(0xFF14111E),
            Color(0xFF0D0B14),
          ],
          petalCount: 22,
          hasStars: true,
        ),
      SproutVariety.amber => const _CeremonyPalette(
          accent: Color(0xFFFCD34D),
          secondary: Color(0xFFFDBA74),
          petalColors: [
            Color(0xFFFCD34D),
            Color(0xFFFDBA74),
            Color(0xFFFEF3C7),
          ],
          bgColors: [
            Color(0xFF271E12),
            Color(0xFF16130E),
            Color(0xFF0D0C09),
          ],
          petalCount: 22,
          hasStars: true,
        ),
      SproutVariety.sakura ||
      SproutVariety.twin ||
      SproutVariety.lotus =>
        const _CeremonyPalette(
          accent: Color(0xFFF9A8D4),
          secondary: Color(0xFF6EE7B7),
          petalColors: [
            Color(0xFFF9A8D4),
            Color(0xFFFBCFE8),
            Color(0xFF6EE7B7),
          ],
          bgColors: [
            Color(0xFF261922),
            Color(0xFF14151B),
            Color(0xFF0C0E12),
          ],
          petalCount: 20,
          hasStars: false,
        ),
      SproutVariety.moonlight => const _CeremonyPalette(
          accent: Color(0xFF93C5FD),
          secondary: Color(0xFFC7D2FE),
          petalColors: [
            Color(0xFF93C5FD),
            Color(0xFFC7D2FE),
            Color(0xFFE0E7FF),
          ],
          bgColors: [
            Color(0xFF141D30),
            Color(0xFF0F1522),
            Color(0xFF0A0E17),
          ],
          petalCount: 18,
          hasStars: false,
        ),
      SproutVariety.dew => const _CeremonyPalette(
          accent: Color(0xFF5EEAD4),
          secondary: Color(0xFFA7F3D0),
          petalColors: [
            Color(0xFF5EEAD4),
            Color(0xFFA7F3D0),
            Color(0xFFFDE68A),
          ],
          bgColors: [
            Color(0xFF132624),
            Color(0xFF0E1819),
            Color(0xFF0A1012),
          ],
          petalCount: 18,
          hasStars: false,
        ),
      SproutVariety.sunny => const _CeremonyPalette(
          accent: Color(0xFF4AE4A2),
          secondary: Color(0xFFFDE68A),
          petalColors: [
            Color(0xFF4AE4A2),
            Color(0xFFA7F3D0),
            Color(0xFFFDE68A),
          ],
          bgColors: [
            Color(0xFF16251F),
            Color(0xFF0E1618),
            Color(0xFF0B1013),
          ],
          petalCount: 16,
          hasStars: false,
        ),
      SproutVariety.cnPeony => const _CeremonyPalette(
          accent: Color(0xFFE85D75),
          secondary: Color(0xFFFCD34D),
          petalColors: [
            Color(0xFFE85D75),
            Color(0xFFFCA5A5),
            Color(0xFFFCD34D),
            Color(0xFFFFF7ED),
          ],
          bgColors: [
            Color(0xFF331820),
            Color(0xFF1D1116),
            Color(0xFF110B0E),
          ],
          petalCount: 32,
          hasStars: true,
        ),
      SproutVariety.cnPlum => const _CeremonyPalette(
          accent: Color(0xFFE05263),
          secondary: Color(0xFFFDE68A),
          petalColors: [
            Color(0xFFE05263),
            Color(0xFFFDA4AF),
            Color(0xFFFDF8F0),
            Color(0xFFFCD34D),
          ],
          bgColors: [
            Color(0xFF2B181E),
            Color(0xFF181219),
            Color(0xFF0E0B10),
          ],
          petalCount: 30,
          hasStars: true,
        ),
      SproutVariety.cnQionghua => const _CeremonyPalette(
          accent: Color(0xFFFAF0D7),
          secondary: Color(0xFFF6D277),
          petalColors: [
            Color(0xFFFAF5EA),
            Color(0xFFF6D277),
            Color(0xFF9ED5C5),
            Color(0xFFFFFFFF),
          ],
          bgColors: [
            Color(0xFF1B2729),
            Color(0xFF121A1F),
            Color(0xFF0B1014),
          ],
          petalCount: 30,
          hasStars: true,
        ),
      SproutVariety.cnYingchun ||
      SproutVariety.cnOsmanthus ||
      SproutVariety.cnChrysanthemum ||
      SproutVariety.cnWintersweet =>
        const _CeremonyPalette(
          accent: Color(0xFFF5BD4F),
          secondary: Color(0xFFFDE68A),
          petalColors: [
            Color(0xFFF5BD4F),
            Color(0xFFFDE68A),
            Color(0xFFF97316),
          ],
          bgColors: [
            Color(0xFF292012),
            Color(0xFF17130D),
            Color(0xFF0E0C09),
          ],
          petalCount: 22,
          hasStars: true,
        ),
      SproutVariety.cnPeach ||
      SproutVariety.cnBegonia ||
      SproutVariety.cnHibiscus ||
      SproutVariety.cnRedLotus =>
        const _CeremonyPalette(
          accent: Color(0xFFF48FB1),
          secondary: Color(0xFFFCE7F3),
          petalColors: [
            Color(0xFFF48FB1),
            Color(0xFFFBCFE8),
            Color(0xFFFDE68A),
          ],
          bgColors: [
            Color(0xFF281822),
            Color(0xFF16121A),
            Color(0xFF0D0B11),
          ],
          petalCount: 22,
          hasStars: false,
        ),
      SproutVariety.cnChinarose ||
      SproutVariety.cnAzalea ||
      SproutVariety.cnPomegranate ||
      SproutVariety.cnCamellia =>
        const _CeremonyPalette(
          accent: Color(0xFFEA646A),
          secondary: Color(0xFFFDBA74),
          petalColors: [
            Color(0xFFEA646A),
            Color(0xFFFCA5A5),
            Color(0xFFFDBA74),
          ],
          bgColors: [
            Color(0xFF2B1719),
            Color(0xFF181113),
            Color(0xFF0F0B0D),
          ],
          petalCount: 22,
          hasStars: false,
        ),
      SproutVariety.cnGardenia ||
      SproutVariety.cnApricot ||
      SproutVariety.cnNarcissus ||
      SproutVariety.cnMagnolia =>
        const _CeremonyPalette(
          accent: Color(0xFFF5E6C8),
          secondary: Color(0xFFA7D3C2),
          petalColors: [
            Color(0xFFFAF5EA),
            Color(0xFFF5E6C8),
            Color(0xFFFDE68A),
          ],
          bgColors: [
            Color(0xFF1C2522),
            Color(0xFF121718),
            Color(0xFF0C1011),
          ],
          petalCount: 20,
          hasStars: false,
        ),
      SproutVariety.cnOrchid => const _CeremonyPalette(
          accent: Color(0xFF8FD3B6),
          secondary: Color(0xFFF2D7B6),
          petalColors: [
            Color(0xFF8FD3B6),
            Color(0xFFD6EFE3),
            Color(0xFFE58A9B),
          ],
          bgColors: [
            Color(0xFF162622),
            Color(0xFF0F1818),
            Color(0xFF0A1011),
          ],
          petalCount: 22,
          hasStars: true,
        ),
    };
  }

  String _gatheringCaption() {
    if (_result.isPity) {
      return '典藏星辉汇聚 · 传说即将现世…';
    }
    if (_result.bonusMultiplier > 1.0) {
      return '第 ${_result.drawSlot} 朵 · 稀有 ${_result.bonusMultiplier.toStringAsFixed(1)}× 共鸣中…';
    }
    return '第 ${_result.drawSlot} 朵 · 正在凝结今日花露…';
  }

  double _interval(double t, double start, double end, [Curve curve = Curves.easeOutCubic]) {
    if (t <= start) return 0.0;
    if (t >= end) return 1.0;
    return curve.transform((t - start) / (end - start));
  }

  @override
  Widget build(BuildContext context) {
    if (_result.isMultiDraw) {
      return _buildMultiDrawDialog(context);
    }
    final v = _result.variety;
    final palette = _paletteFor(v);
    final isLegendary = v.isLegendary;
    final lottery = _result.garden.lottery;
    final availableAfter = math.max(
      _result.drawsRemainingToday,
      _result.availableDrawsAfter,
    );
    final nextSlot = (_result.drawsUsedToday + 1).clamp(1, _result.maxDrawsPerDay);
    final nextBonus = sproutDrawBonusMultiplier(nextSlot);
    final canDrawAgain = availableAfter > 0 &&
        (widget.onDrawNext != null || widget.onDrawBatch != null);

    return Dialog(
      elevation: 0,
      backgroundColor: Colors.transparent,
      surfaceTintColor: Colors.transparent,
      shape: const RoundedRectangleBorder(side: BorderSide.none),
      insetPadding: const EdgeInsets.symmetric(horizontal: 18, vertical: 20),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 356),
        child: AnimatedBuilder(
          animation: Listenable.merge([_ceremonyCtrl, _ambientCtrl]),
          builder: (context, _) {
            final t = _ceremonyCtrl.value;
            final amb = _ambientCtrl.value;
            final cardIntro = _interval(t, 0.0, 0.14, Curves.easeOutCubic);
            final revealPhase = _interval(t, 0.42, 0.68, Curves.easeOutBack);
            final badgesOpacity = _interval(t, 0.56, 0.74);
            final textOpacity = _interval(t, 0.64, 0.84);
            final footerOpacity = _interval(t, 0.74, 0.94);

            // 蓄光阶段从柔和嫩绿渐变为真实稀有度色相，营造临近绽放的期待感。
            final auraColor = t < 0.42
                ? Color.lerp(
                    const Color(0xFF4AE4A2),
                    palette.accent,
                    _interval(t, 0.12, 0.42, Curves.easeInQuad),
                  )!
                : palette.accent;
            final breathGlow = t >= 0.98
                ? 0.24 + 0.09 * math.sin(amb * 2 * math.pi)
                : 0.20 + 0.26 * _interval(t, 0.34, 0.48) * (1.0 - _interval(t, 0.52, 0.85));

            return GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: t < 0.72 ? _skipToReveal : null,
              child: Transform.scale(
                scale: 0.92 + 0.08 * cardIntro,
                child: Opacity(
                  opacity: cardIntro.clamp(0.0, 1.0),
                  child: Container(
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(24),
                      gradient: LinearGradient(
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                        colors: palette.bgColors,
                      ),
                      border: Border.all(
                        color: auraColor.withValues(
                          alpha: isLegendary ? 0.52 : 0.36,
                        ),
                        width: isLegendary ? 1.3 : 1.0,
                      ),
                      boxShadow: [
                        BoxShadow(
                          color: Colors.black.withValues(alpha: 0.50),
                          blurRadius: 30,
                          offset: const Offset(0, 14),
                        ),
                        BoxShadow(
                          color: auraColor.withValues(
                            alpha: isLegendary ? 0.22 : 0.12,
                          ),
                          blurRadius: isLegendary ? 32 : 20,
                        ),
                      ],
                    ),
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(24),
                      child: Stack(
                        children: [
                          // 顶部柔和天光晕染 + 稀有/传说微光扫掠
                          Positioned.fill(
                            child: IgnorePointer(
                              child: CustomPaint(
                                painter: _CardAtmospherePainter(
                                  accent: auraColor,
                                  secondary: palette.secondary,
                                  ceremonyT: t,
                                  ambientT: amb,
                                  isLegendary: isLegendary,
                                  isRare: v.rarity == SproutRarity.rare,
                                ),
                              ),
                            ),
                          ),
                          SingleChildScrollView(
                            padding: const EdgeInsets.fromLTRB(22, 20, 22, 20),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                // 顶部标签组（揭晓后浮现；蓄光阶段占位保持布局平稳不跳动）
                                Opacity(
                                  opacity: badgesOpacity,
                                  child: Transform.translate(
                                    offset: Offset(0, 8 * (1.0 - badgesOpacity)),
                                    child: Wrap(
                                      spacing: 6,
                                      runSpacing: 5,
                                      alignment: WrapAlignment.center,
                                      children: [
                                        _CeremonyPill(
                                          text: v.rarity.labelZh,
                                          fg: palette.accent,
                                          bg: palette.accent.withValues(alpha: 0.18),
                                        ),
                                        _CeremonyPill(
                                          text:
                                              '第 ${_result.drawSlot} / ${_result.maxDrawsPerDay} 朵',
                                          fg: const Color(0xFFE5E7EB),
                                          bg: Colors.white.withValues(alpha: 0.10),
                                        ),
                                        if (_result.bonusMultiplier > 1.0)
                                          _CeremonyPill(
                                            text:
                                                '稀有 ${_result.bonusMultiplier.toStringAsFixed(1)}×',
                                            fg: const Color(0xFFFDE68A),
                                            bg: const Color(0x28FBBF24),
                                          ),
                                        if (_result.isPity)
                                          const _CeremonyPill(
                                            text: '典藏保底达成',
                                            fg: Color(0xFFFDE68A),
                                            bg: Color(0x30FBBF24),
                                          ),
                                        if (_result.isNewVariety)
                                          const _CeremonyPill(
                                            text: '新解锁品种',
                                            fg: Color(0xFFA7F3D0),
                                            bg: Color(0x2B34D399),
                                          ),
                                      ],
                                    ),
                                  ),
                                ),
                                const SizedBox(height: 10),

                                // 中央仪式舞台：星盘绒布垫 + 星轨蓄光 -> 破壳花瓣飞散 -> 盆栽优雅现身
                                SizedBox(
                                  width: 204,
                                  height: 184,
                                  child: Stack(
                                    alignment: Alignment.center,
                                    children: [
                                      // 手绘丝绒金线刺绣仪式星盘垫（蓄光期缓旋，绽放期庄重承托花姿）
                                      Opacity(
                                        opacity: (0.42 + 0.54 * _interval(t, 0.08, 0.52))
                                            .clamp(0.0, 0.96),
                                        child: Transform.rotate(
                                          angle: t < 0.98
                                              ? t * math.pi * 0.45
                                              : math.pi * 0.45 +
                                                  math.sin(amb * 2 * math.pi) * 0.04,
                                          child: Transform.scale(
                                            scale: 0.78 +
                                                0.22 *
                                                    _interval(
                                                      t,
                                                      0.05,
                                                      0.58,
                                                      Curves.easeOutCubic,
                                                    ),
                                            child: Image.asset(
                                              SproutGameUiSkin.ceremonyAltar.assetPath,
                                              width: 184,
                                              height: 184,
                                              fit: BoxFit.contain,
                                              filterQuality: FilterQuality.medium,
                                              errorBuilder: (_, __, ___) =>
                                                  const SizedBox.shrink(),
                                            ),
                                          ),
                                        ),
                                      ),
                                      // 径向呼吸光晕
                                      Container(
                                        width: 164,
                                        height: 164,
                                        decoration: BoxDecoration(
                                          shape: BoxShape.circle,
                                          gradient: RadialGradient(
                                            colors: [
                                              auraColor.withValues(
                                                alpha: breathGlow.clamp(0.0, 0.65),
                                              ),
                                              palette.secondary.withValues(
                                                alpha: (breathGlow * 0.35).clamp(0.0, 0.3),
                                              ),
                                              Colors.transparent,
                                            ],
                                          ),
                                        ),
                                      ),
                                      // 第一幕星轨环 + 汇聚微粒，第二幕光环扩散 + 花瓣星芒飞散，第三幕漂浮星尘
                                      Positioned.fill(
                                        child: CustomPaint(
                                          painter: _CeremonyStagePainter(
                                            t: t,
                                            ambientT: amb,
                                            seedKey: _ceremonyEpoch * 37 + v.index + _result.drawSlot * 11,
                                            auraColor: auraColor,
                                            secondary: palette.secondary,
                                            petalColors: palette.petalColors,
                                            petalCount: palette.petalCount,
                                            hasStars: palette.hasStars,
                                          ),
                                        ),
                                      ),
                                      // 第一幕：悬浮颤动的神秘花种
                                      if (t < 0.48) _buildGatheringSeed(t),
                                      // 第二/三幕：绽放现身的栽种盆栽
                                      if (t >= 0.40)
                                        Opacity(
                                          opacity: _interval(t, 0.41, 0.50),
                                          child: Transform.scale(
                                            scale: (0.42 + 0.58 * revealPhase)
                                                .clamp(0.35, 1.15),
                                            child: Transform.translate(
                                              offset: Offset(
                                                0,
                                                t >= 0.98
                                                    ? math.sin(amb * 2 * math.pi) * 2.4
                                                    : 0.0,
                                              ),
                                              child: QingyaPottedSprout(
                                                stage: SproutStage.bloom,
                                                variety: v,
                                                pot: widget.pot,
                                                mood: SproutMood.done,
                                                size: 138,
                                                glowStrength: isLegendary ? 0.80 : 0.62,
                                              ),
                                            ),
                                          ),
                                        ),
                                    ],
                                  ),
                                ),
                                const SizedBox(height: 6),

                                // 蓄光态文案 vs 揭晓态花名与诗句
                                if (t < 0.54)
                                  SizedBox(
                                    height: 74,
                                    child: Column(
                                      mainAxisAlignment: MainAxisAlignment.center,
                                      children: [
                                        Text(
                                          _gatheringCaption(),
                                          textAlign: TextAlign.center,
                                          style: TextStyle(
                                            fontSize: 13.5,
                                            fontWeight: FontWeight.w600,
                                            color: auraColor.withValues(alpha: 0.95),
                                            letterSpacing: 0.2,
                                          ),
                                        ),
                                        const SizedBox(height: 8),
                                        Text(
                                          '轻点跳过',
                                          style: TextStyle(
                                            fontSize: 11,
                                            color: Colors.white.withValues(alpha: 0.36),
                                          ),
                                        ),
                                      ],
                                    ),
                                  )
                                else
                                  Opacity(
                                    opacity: textOpacity,
                                    child: Transform.translate(
                                      offset: Offset(0, 10 * (1.0 - textOpacity)),
                                      child: Column(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          Text(
                                            v.labelZh,
                                            textAlign: TextAlign.center,
                                            style: const TextStyle(
                                              fontSize: 21,
                                              fontWeight: FontWeight.w700,
                                              color: Colors.white,
                                              letterSpacing: 0.2,
                                            ),
                                          ),
                                          const SizedBox(height: 6),
                                          Text(
                                            v.poemZh,
                                            textAlign: TextAlign.center,
                                            maxLines: 3,
                                            overflow: TextOverflow.ellipsis,
                                            style: const TextStyle(
                                              fontSize: 12,
                                              height: 1.5,
                                              color: Color(0xFFD1D5DB),
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                const SizedBox(height: 14),

                                // 当日 3 抽花槽总览 + 15 抽保底进度 + 操作按钮
                                Opacity(
                                  opacity: footerOpacity,
                                  child: Transform.translate(
                                    offset: Offset(0, 8 * (1.0 - footerOpacity)),
                                    child: Column(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        _TodaySlotsMiniStrip(
                                          todayDraws: lottery.todayDraws,
                                          unlockedCount: _result.drawsUnlockedToday,
                                          maxDraws: _result.maxDrawsPerDay,
                                          accent: palette.accent,
                                        ),
                                        const SizedBox(height: 10),
                                        Text(
                                          isLegendary
                                              ? '典藏保底已重置（0 / ${_result.pityTarget}）'
                                              : '典藏保底进度 ${_result.pityCount} / ${_result.pityTarget}',
                                          style: const TextStyle(
                                            fontSize: 11.5,
                                            color: Color(0xFF9CA3AF),
                                            fontFeatures: kTabularFigures,
                                          ),
                                        ),
                                        const SizedBox(height: 14),
                                        if (canDrawAgain)
                                          Row(
                                            children: [
                                              Expanded(
                                                child: SproutGameButton(
                                                  label: '收入温室',
                                                  tone: SproutGameButtonTone.wood,
                                                  expand: true,
                                                  onTap: _drawingNext
                                                      ? null
                                                      : () => Navigator.of(context).pop(),
                                                ),
                                              ),
                                              const SizedBox(width: 10),
                                              Expanded(
                                                flex: 2,
                                                child: SproutGameButton(
                                                  label: _drawingNext
                                                      ? '凝露中…'
                                                      : (_result.drawsRemainingToday > 0 &&
                                                              nextBonus > 1.0
                                                          ? '再抽第 $nextSlot 朵 · ${nextBonus.toStringAsFixed(1)}×'
                                                          : (_result.drawsRemainingToday > 0
                                                              ? '再抽第 $nextSlot 朵'
                                                              : '再抽 1 朵（余 $availableAfter 抽）')),
                                                  prop: SproutPropKind.wishTicket,
                                                  tone: SproutGameButtonTone.gold,
                                                  expand: true,
                                                  loading: _drawingNext,
                                                  onTap: _drawingNext
                                                      ? null
                                                      : () => _handleDrawNext(1),
                                                ),
                                              ),
                                            ],
                                          )
                                        else
                                          SproutGameButton(
                                            label: '收入温室',
                                            tone: SproutGameButtonTone.gold,
                                            expand: true,
                                            onTap: () => Navigator.of(context).pop(),
                                          ),
                                      ],
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
  }

  Widget _buildMultiDrawDialog(BuildContext context) {
    final items = _result.effectiveDraws;
    final heroVariety = _result.variety;
    final palette = _paletteFor(heroVariety);
    final hasLegendary = items.any((e) => e.variety.isLegendary);
    final newCount = items.where((e) => e.isNewVariety).length;
    final availableAfter = _result.availableDrawsAfter;
    final canDraw5Again = availableAfter >= items.length &&
        widget.onDrawBatch != null;
    final compact = MediaQuery.sizeOf(context).width < 680;

    return Dialog(
      elevation: 0,
      backgroundColor: Colors.transparent,
      surfaceTintColor: Colors.transparent,
      shape: const RoundedRectangleBorder(side: BorderSide.none),
      insetPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 18),
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: compact ? 420 : 760),
        child: AnimatedBuilder(
          animation: Listenable.merge([_ceremonyCtrl, _ambientCtrl]),
          builder: (context, _) {
            final t = _ceremonyCtrl.value;
            final amb = _ambientCtrl.value;
            final cardIntro = _interval(t, 0.0, 0.14, Curves.easeOutCubic);
            final revealed = t >= 0.40;
            final footerOpacity = _interval(t, 0.72, 0.94);

            return GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: t < 0.72 ? _skipToReveal : null,
              child: Transform.scale(
                scale: 0.94 + 0.06 * cardIntro,
                child: Opacity(
                  opacity: cardIntro.clamp(0.0, 1.0),
                  child: Container(
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(24),
                      gradient: LinearGradient(
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                        colors: palette.bgColors,
                      ),
                      border: Border.all(
                        color: palette.accent.withValues(
                          alpha: hasLegendary ? 0.65 : 0.42,
                        ),
                        width: 1.8,
                      ),
                      boxShadow: [
                        BoxShadow(
                          color: Colors.black.withValues(alpha: 0.58),
                          blurRadius: 34,
                          offset: const Offset(0, 16),
                        ),
                      ],
                    ),
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(22),
                      child: Stack(
                        children: [
                          Positioned.fill(
                            child: IgnorePointer(
                              child: CustomPaint(
                                painter: _CardAtmospherePainter(
                                  accent: palette.accent,
                                  secondary: palette.secondary,
                                  ceremonyT: t,
                                  ambientT: amb,
                                  isLegendary: hasLegendary,
                                  isRare: true,
                                ),
                              ),
                            ),
                          ),
                          SingleChildScrollView(
                            padding: EdgeInsets.fromLTRB(
                              compact ? 14 : 24,
                              20,
                              compact ? 14 : 24,
                              20,
                            ),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Wrap(
                                  spacing: 8,
                                  runSpacing: 6,
                                  alignment: WrapAlignment.center,
                                  children: [
                                    _CeremonyPill(
                                      text: '${items.length} 连祈愿收获',
                                      fg: const Color(0xFFFFF5DC),
                                      bg: palette.accent.withValues(alpha: 0.25),
                                    ),
                                    if (newCount > 0)
                                      _CeremonyPill(
                                        text: '新解锁 $newCount 种',
                                        fg: const Color(0xFFA7F3D0),
                                        bg: const Color(0x2E34D399),
                                      ),
                                    if (hasLegendary)
                                      const _CeremonyPill(
                                        text: '传说典藏降临',
                                        fg: Color(0xFFFDE68A),
                                        bg: Color(0x36FBBF24),
                                      ),
                                  ],
                                ),
                                const SizedBox(height: 14),
                                if (!revealed)
                                  SizedBox(
                                    height: 210,
                                    child: Stack(
                                      alignment: Alignment.center,
                                      children: [
                                        Opacity(
                                          opacity: 0.78,
                                          child: Transform.rotate(
                                            angle: t * math.pi * 0.9,
                                            child: Image.asset(
                                              SproutGameUiSkin
                                                  .ceremonyAltar.assetPath,
                                              width: 184,
                                              height: 184,
                                              fit: BoxFit.contain,
                                              errorBuilder: (_, __, ___) =>
                                                  const SizedBox.shrink(),
                                            ),
                                          ),
                                        ),
                                        _buildGatheringSeed(t),
                                        const Positioned(
                                          bottom: 6,
                                          child: Column(
                                            children: [
                                              Text(
                                                '五连祈愿 · 五株花露共鸣中…',
                                                style: TextStyle(
                                                  fontSize: 13.5,
                                                  fontWeight: FontWeight.w700,
                                                  color: Color(0xFFFDE68A),
                                                ),
                                              ),
                                              SizedBox(height: 4),
                                              Text(
                                                '轻点跳过',
                                                style: TextStyle(
                                                  fontSize: 11,
                                                  color: Color(0x77FFFFFF),
                                                ),
                                              ),
                                            ],
                                          ),
                                        ),
                                      ],
                                    ),
                                  )
                                else
                                  Wrap(
                                    spacing: compact ? 8 : 10,
                                    runSpacing: compact ? 8 : 10,
                                    alignment: WrapAlignment.center,
                                    children: [
                                      for (var i = 0; i < items.length; i++)
                                        _buildMultiDrawCard(
                                          item: items[i],
                                          index: i,
                                          t: t,
                                          compact: compact,
                                        ),
                                    ],
                                  ),
                                const SizedBox(height: 16),
                                Opacity(
                                  opacity: footerOpacity,
                                  child: Column(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Text(
                                        '典藏保底 ${_result.pityCount} / ${_result.pityTarget} · 剩余可用 $availableAfter 抽',
                                        style: const TextStyle(
                                          fontSize: 12,
                                          color: Color(0xFFD5C3A8),
                                          fontFeatures: kTabularFigures,
                                        ),
                                      ),
                                      const SizedBox(height: 14),
                                      Row(
                                        children: [
                                          Expanded(
                                            child: SproutGameButton(
                                              label: '全部收入温室',
                                              tone: canDraw5Again
                                                  ? SproutGameButtonTone.wood
                                                  : SproutGameButtonTone.gold,
                                              expand: true,
                                              onTap: _drawingNext
                                                  ? null
                                                  : () =>
                                                      Navigator.of(context).pop(),
                                            ),
                                          ),
                                          if (canDraw5Again) ...[
                                            const SizedBox(width: 12),
                                            Expanded(
                                              child: SproutGameButton(
                                                label: _drawingNext
                                                    ? '祈愿中…'
                                                    : '再抽五连 ×5',
                                                prop: SproutPropKind.seedJar,
                                                tone: SproutGameButtonTone.gold,
                                                expand: true,
                                                loading: _drawingNext,
                                                onTap: _drawingNext
                                                    ? null
                                                    : () => _handleDrawNext(5),
                                              ),
                                            ),
                                          ],
                                        ],
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
  }

  Widget _buildMultiDrawCard({
    required SproutDrawItem item,
    required int index,
    required double t,
    required bool compact,
  }) {
    final v = item.variety;
    final p = _paletteFor(v);
    final start = 0.40 + index * 0.06;
    final prog = _interval(t, start, math.min(0.96, start + 0.24), Curves.easeOutBack);
    final cardW = compact ? 114.0 : 132.0;

    return Opacity(
      opacity: prog.clamp(0.0, 1.0),
      child: Transform.translate(
        offset: Offset(0, 14 * (1.0 - prog)),
        child: Transform.scale(
          scale: (0.82 + 0.18 * prog).clamp(0.75, 1.06),
          child: Container(
            width: cardW,
            padding: const EdgeInsets.fromLTRB(8, 10, 8, 10),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(16),
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [
                  p.accent.withValues(alpha: v.isLegendary ? 0.28 : 0.15),
                  const Color(0xD91A130D),
                ],
              ),
              border: Border.all(
                color: p.accent.withValues(alpha: v.isLegendary ? 0.85 : 0.45),
                width: v.isLegendary ? 1.6 : 1.1,
              ),
              boxShadow: v.isLegendary
                  ? [
                      BoxShadow(
                        color: p.accent.withValues(alpha: 0.32),
                        blurRadius: 16,
                      ),
                    ]
                  : null,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 5.5,
                        vertical: 1.5,
                      ),
                      decoration: BoxDecoration(
                        color: p.accent.withValues(alpha: 0.22),
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Text(
                        v.rarity.labelZh,
                        style: TextStyle(
                          fontSize: 9.5,
                          fontWeight: FontWeight.w800,
                          color: p.accent,
                        ),
                      ),
                    ),
                    if (item.isPity)
                      const Text(
                        '保底',
                        style: TextStyle(
                          fontSize: 9.5,
                          fontWeight: FontWeight.w800,
                          color: Color(0xFFFDE68A),
                        ),
                      )
                    else if (item.isNewVariety)
                      const Text(
                        'NEW',
                        style: TextStyle(
                          fontSize: 9.5,
                          fontWeight: FontWeight.w800,
                          color: Color(0xFFA7F3D0),
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 6),
                QingyaPottedSprout(
                  stage: SproutStage.bloom,
                  variety: v,
                  pot: widget.pot,
                  mood: SproutMood.done,
                  size: compact ? 82 : 96,
                  animate: false,
                ),
                const SizedBox(height: 6),
                Text(
                  v.labelZh,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    color: Colors.white,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildGatheringSeed(double t) {
    final p = (t / 0.42).clamp(0.0, 1.0);
    final fadeOut = t <= 0.39 ? 1.0 : (1.0 - (t - 0.39) / 0.08).clamp(0.0, 1.0);
    // 越接近破壳，颤动频率略微加快、轻盈抬升
    final wobbleFreq = 6.0 + p * 10.0;
    final wobbleAmp = 0.05 + p * 0.09;
    final angle = math.sin(p * wobbleFreq * math.pi) * wobbleAmp;
    final scale = 0.86 + 0.24 * Curves.easeInOutCubic.transform(p);
    final lift = -math.sin(p * math.pi) * 6.0;
    return Opacity(
      opacity: fadeOut,
      child: Transform.translate(
        offset: Offset(0, lift),
        child: Transform.rotate(
          angle: angle,
          child: Transform.scale(
            scale: scale,
            child: const QingyaPropArt(
              prop: SproutPropKind.mysterySeed,
              size: 86,
            ),
          ),
        ),
      ),
    );
  }
}

class _CeremonyPalette {
  const _CeremonyPalette({
    required this.accent,
    required this.secondary,
    required this.petalColors,
    required this.bgColors,
    required this.petalCount,
    required this.hasStars,
  });

  final Color accent;
  final Color secondary;
  final List<Color> petalColors;
  final List<Color> bgColors;
  final int petalCount;
  final bool hasStars;
}

class _CeremonyPill extends StatelessWidget {
  const _CeremonyPill({
    required this.text,
    required this.fg,
    required this.bg,
  });

  final String text;
  final Color fg;
  final Color bg;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(99),
      ),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w600,
          color: fg,
          fontFeatures: kTabularFigures,
        ),
      ),
    );
  }
}

/// 当日 3 抽花槽缩略条：展示已收获品种与尚未抽取的待开槽位。
class _TodaySlotsMiniStrip extends StatelessWidget {
  const _TodaySlotsMiniStrip({
    required this.todayDraws,
    required this.unlockedCount,
    required this.maxDraws,
    required this.accent,
  });

  final List<SproutDayDraw> todayDraws;
  final int unlockedCount;
  final int maxDraws;
  final Color accent;

  @override
  Widget build(BuildContext context) {
    final bySlot = {for (final d in todayDraws) d.slot: d};
    return Row(
      children: [
        for (var slot = 1; slot <= maxDraws; slot++) ...[
          if (slot > 1) const SizedBox(width: 6),
          Expanded(
            child: _buildSlotChip(
              slot: slot,
              draw: bySlot[slot],
              unlocked: slot <= unlockedCount,
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildSlotChip({
    required int slot,
    required SproutDayDraw? draw,
    required bool unlocked,
  }) {
    final mult = sproutDrawBonusMultiplier(slot);
    final label = draw != null
        ? draw.variety.labelZh
        : (unlocked
            ? (mult > 1.0 ? '可抽 · ${mult.toStringAsFixed(1)}×' : '可抽取')
            : '${sproutThresholdForSlot(slot)}分');
    final borderColor = draw != null
        ? accent.withValues(alpha: 0.36)
        : (unlocked
            ? const Color(0x66FBBF24)
            : Colors.white.withValues(alpha: 0.10));
    final bgColor = draw != null
        ? Colors.white.withValues(alpha: 0.06)
        : (unlocked
            ? const Color(0x1AFBBF24)
            : Colors.white.withValues(alpha: 0.03));

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
      decoration: BoxDecoration(
        color: bgColor,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: borderColor, width: 0.8),
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          if (draw != null)
            QingyaPlantArt(
              stage: SproutStage.bloom,
              variety: draw.variety,
              mood: SproutMood.done,
              size: 16,
              glowStrength: 0.25,
            )
          else
            Icon(
              unlocked ? Icons.auto_awesome_rounded : Icons.lock_outline_rounded,
              size: 12,
              color: unlocked
                  ? const Color(0xFFFDE68A)
                  : Colors.white.withValues(alpha: 0.34),
            ),
          const SizedBox(width: 4),
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 10.5,
                fontWeight: draw != null || unlocked
                    ? FontWeight.w600
                    : FontWeight.w400,
                color: draw != null
                    ? Colors.white.withValues(alpha: 0.90)
                    : (unlocked
                        ? const Color(0xFFFDE68A)
                        : Colors.white.withValues(alpha: 0.42)),
                fontFeatures: kTabularFigures,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 卡片背景氛围光束与稀有/传说柔光扫掠画笔。
class _CardAtmospherePainter extends CustomPainter {
  const _CardAtmospherePainter({
    required this.accent,
    required this.secondary,
    required this.ceremonyT,
    required this.ambientT,
    required this.isLegendary,
    required this.isRare,
  });

  final Color accent;
  final Color secondary;
  final double ceremonyT;
  final double ambientT;
  final bool isLegendary;
  final bool isRare;

  @override
  void paint(Canvas canvas, Size size) {
    // 顶部柔和温室天光漫射
    final topGlow = Paint()
      ..shader = RadialGradient(
        center: const Alignment(0, -0.78),
        radius: 0.95,
        colors: [
          accent.withValues(alpha: isLegendary ? 0.19 : 0.11),
          Colors.transparent,
        ],
      ).createShader(Offset.zero & size);
    canvas.drawRect(Offset.zero & size, topGlow);

    // 绽放瞬间的柔和水彩高光扩散（不刺眼）
    if (ceremonyT >= 0.40 && ceremonyT <= 0.66) {
      final p = ((ceremonyT - 0.40) / 0.26).clamp(0.0, 1.0);
      final flash = math.sin(p * math.pi);
      final flashPaint = Paint()
        ..shader = RadialGradient(
          center: const Alignment(0, -0.22),
          radius: 0.30 + 0.72 * p,
          colors: [
            secondary.withValues(alpha: (isLegendary ? 0.36 : 0.24) * flash),
            accent.withValues(alpha: (isLegendary ? 0.18 : 0.11) * flash),
            Colors.transparent,
          ],
        ).createShader(Offset.zero & size);
      canvas.drawRect(Offset.zero & size, flashPaint);
    }

    // 稀有与传说卡片揭晓后的斜向丝绸微光扫掠
    if ((isLegendary || isRare) && ceremonyT >= 0.95 && ambientT > 0) {
      final sweep = (ambientT * 1.4) % 1.4 - 0.2;
      final cx = size.width * sweep;
      final sheenPaint = Paint()
        ..shader = LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            Colors.transparent,
            secondary.withValues(alpha: isLegendary ? 0.09 : 0.05),
            Colors.transparent,
          ],
          stops: const [0.35, 0.50, 0.65],
        ).createShader(Rect.fromLTWH(cx - size.width * 0.6, 0, size.width * 1.2, size.height));
      canvas.drawRect(Offset.zero & size, sheenPaint);
    }
  }

  @override
  bool shouldRepaint(covariant _CardAtmospherePainter old) =>
      old.ceremonyT != ceremonyT ||
      old.ambientT != ambientT ||
      old.accent != accent;
}

/// 三幕式中心舞台特效画笔：星轨花环、汇聚花露、光环波纹、飞散花瓣与星芒。
class _CeremonyStagePainter extends CustomPainter {
  const _CeremonyStagePainter({
    required this.t,
    required this.ambientT,
    required this.seedKey,
    required this.auraColor,
    required this.secondary,
    required this.petalColors,
    required this.petalCount,
    required this.hasStars,
  });

  final double t;
  final double ambientT;
  final int seedKey;
  final Color auraColor;
  final Color secondary;
  final List<Color> petalColors;
  final int petalCount;
  final bool hasStars;

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);

    // 第一幕（0.00..0.46）：星轨花环与汇聚花露粒子
    if (t < 0.48) {
      final p = (t / 0.42).clamp(0.0, 1.0);
      final fade = t <= 0.38 ? 1.0 : (1.0 - (t - 0.38) / 0.10).clamp(0.0, 1.0);
      final ringR = (66.0 - 12.0 * Curves.easeInCubic.transform(p));

      // 外圈细虚线星轨（顺时针缓旋）
      final outerPaint = Paint()
        ..color = auraColor.withValues(alpha: 0.42 * fade)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.2;
      const segCount = 16;
      final rotOuter = p * math.pi * 0.9;
      for (var i = 0; i < segCount; i++) {
        final a0 = rotOuter + (i * 2 * math.pi / segCount);
        canvas.drawArc(
          Rect.fromCircle(center: center, radius: ringR),
          a0,
          math.pi / segCount * 1.15,
          false,
          outerPaint,
        );
      }

      // 内圈细实弧（逆时针缓旋）
      final innerPaint = Paint()
        ..color = secondary.withValues(alpha: 0.34 * fade)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.0;
      final rotInner = -p * math.pi * 1.25;
      for (var i = 0; i < 3; i++) {
        final a0 = rotInner + i * (2 * math.pi / 3);
        canvas.drawArc(
          Rect.fromCircle(center: center, radius: ringR * 0.78),
          a0,
          math.pi * 0.38,
          false,
          innerPaint,
        );
      }

      // 3 颗沿星轨旋转的花露光点
      for (var i = 0; i < 3; i++) {
        final a = rotOuter * 1.6 + i * (2 * math.pi / 3);
        final pos = center + Offset(math.cos(a), math.sin(a)) * ringR;
        canvas.drawCircle(
          pos,
          3.2,
          Paint()..color = secondary.withValues(alpha: 0.85 * fade),
        );
        canvas.drawCircle(
          pos,
          7.0,
          Paint()..color = auraColor.withValues(alpha: 0.25 * fade),
        );
      }

      // 14 颗从外圈旋入种子的汇聚花露微粒
      for (var i = 0; i < 14; i++) {
        final phase = (p * 1.25 + i * 0.07) % 1.0;
        final angle = i * 2.39996 + phase * 1.1;
        final dist = (1.0 - Curves.easeInQuad.transform(phase)) * 80.0;
        final alpha = math.sin(phase * math.pi) * fade * 0.85;
        final pos = center + Offset(math.cos(angle), math.sin(angle)) * dist;
        canvas.drawCircle(
          pos,
          1.4 + (1.0 - phase) * 1.4,
          Paint()..color = petalColors[i % petalColors.length].withValues(alpha: alpha),
        );
      }
    }

    // 第二幕（0.42..0.92）：双层光环涟漪 + 花瓣与四角星芒优雅飞散
    if (t >= 0.41 && t <= 0.96) {
      final bp = ((t - 0.41) / 0.55).clamp(0.0, 1.0);
      final easeOut = Curves.easeOutQuart.transform(bp);

      // 双层扩散涟漪环
      for (var ringIdx = 0; ringIdx < 2; ringIdx++) {
        final rp = ((bp - ringIdx * 0.10) / 0.75).clamp(0.0, 1.0);
        if (rp > 0 && rp < 1) {
          final radius = 24.0 + Curves.easeOutCubic.transform(rp) * (ringIdx == 0 ? 74.0 : 58.0);
          final alpha = (1.0 - rp) * (ringIdx == 0 ? 0.65 : 0.42);
          canvas.drawCircle(
            center,
            radius,
            Paint()
              ..color = (ringIdx == 0 ? auraColor : secondary).withValues(alpha: alpha)
              ..style = PaintingStyle.stroke
              ..strokeWidth = (1.0 - rp) * 2.4 + 0.5,
          );
        }
      }

      // 飞散花瓣与四角星芒
      for (var i = 0; i < petalCount; i++) {
        final h = ((seedKey * 31 + i * 97) % 1000) / 1000.0;
        final baseAngle = (i * 2 * math.pi / petalCount) + (h - 0.5) * 0.35;
        final maxDist = 48.0 + ((i * 19 + seedKey) % 44);
        final dist = easeOut * maxDist;
        final gravity = bp * bp * 16.0;
        final pos = Offset(
          center.dx + math.cos(baseAngle) * dist,
          center.dy + math.sin(baseAngle) * dist + gravity,
        );
        final opacity = (1.0 - Curves.easeInCubic.transform(bp)).clamp(0.0, 1.0);
        final color = petalColors[i % petalColors.length].withValues(alpha: opacity * 0.92);

        if (hasStars && i % 3 == 0) {
          _drawFourPointStar(
            canvas,
            pos,
            3.2 + (i % 3) * 1.4,
            baseAngle + bp * 1.6,
            color,
          );
        } else {
          _drawPetal(
            canvas,
            pos,
            4.8 + (i % 3) * 1.6,
            2.4 + (i % 2) * 0.9,
            baseAngle + bp * (i.isEven ? 2.4 : -2.2),
            color,
          );
        }
      }
    }

    // 第三幕揭晓后的静谧漂浮光点
    if (t >= 0.90 && ambientT > 0) {
      final fadeIn = ((t - 0.90) / 0.10).clamp(0.0, 1.0);
      for (var i = 0; i < 6; i++) {
        final phase = (ambientT + i / 6.0) % 1.0;
        final x = center.dx + math.cos(i * 1.7 + phase * 2 * math.pi) * (54.0 + (i % 2) * 14.0);
        final y = center.dy + math.sin(i * 2.1 + phase * 2 * math.pi) * 44.0 - phase * 10.0;
        final twinkle = (0.35 + 0.65 * math.sin(phase * math.pi)) * fadeIn;
        final col = petalColors[i % petalColors.length].withValues(alpha: twinkle * 0.65);
        if (hasStars && i.isEven) {
          _drawFourPointStar(canvas, Offset(x, y), 3.4, phase * math.pi, col);
        } else {
          canvas.drawCircle(Offset(x, y), 1.8, Paint()..color = col);
        }
      }
    }
  }

  void _drawPetal(
    Canvas canvas,
    Offset pos,
    double rx,
    double ry,
    double rot,
    Color color,
  ) {
    canvas.save();
    canvas.translate(pos.dx, pos.dy);
    canvas.rotate(rot);
    final path = Path()
      ..moveTo(-rx, 0)
      ..quadraticBezierTo(0, -ry * 1.35, rx, 0)
      ..quadraticBezierTo(0, ry * 1.15, -rx, 0)
      ..close();
    canvas.drawPath(path, Paint()..color = color);
    canvas.restore();
  }

  void _drawFourPointStar(
    Canvas canvas,
    Offset pos,
    double radius,
    double rot,
    Color color,
  ) {
    canvas.save();
    canvas.translate(pos.dx, pos.dy);
    canvas.rotate(rot);
    final inner = radius * 0.28;
    final path = Path()
      ..moveTo(0, -radius)
      ..quadraticBezierTo(inner, -inner, radius, 0)
      ..quadraticBezierTo(inner, inner, 0, radius)
      ..quadraticBezierTo(-inner, inner, -radius, 0)
      ..quadraticBezierTo(-inner, -inner, 0, -radius)
      ..close();
    canvas.drawPath(path, Paint()..color = color);
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _CeremonyStagePainter old) =>
      old.t != t ||
      old.ambientT != ambientT ||
      old.seedKey != seedKey ||
      old.auraColor != auraColor;
}
