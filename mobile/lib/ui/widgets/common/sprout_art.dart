import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../../domain/sprout_growth.dart';
import '../../../theme/qingya_motion.dart';
import '../../../theme/qingya_theme.dart';
import '../../shell/responsive_layout.dart';

/// 轻芽手绘水彩道具与界面小标枚举（涵盖基础 4 道具 + 全景游戏空间 11 互动道具）。
enum SproutPropKind {
  greenhouse('prop_greenhouse.png'),
  almanac('prop_almanac.png'),
  harvestSeal('prop_harvest_seal.png'),
  mysterySeed('prop_mystery_seed.png'),
  wateringCan('prop_watering_can.png'),
  windChime('prop_wind_chime.png'),
  potRack('prop_pot_rack.png'),
  calendarBoard('prop_calendar_board.png'),
  sunDial('prop_sun_dial.png'),
  photoCard('prop_photo_card.png'),
  brassLantern('prop_brass_lantern.png'),
  seedJar('prop_seed_jar.png'),
  woodenSign('prop_wooden_sign.png'),
  questScroll('prop_quest_scroll.png'),
  wishTicket('prop_wish_ticket.png');

  const SproutPropKind(this.fileName);
  final String fileName;
  String get assetPath => '$_kSproutAssetPrefix$fileName';
}

/// 轻芽温室四时段全景背景枚举（视角像素级对齐，支持平滑天光渐变切换）。
enum SproutSceneBackdrop {
  morning('scene_bg_morning.png'),
  day('scene_bg_day.png'),
  dusk('scene_bg_dusk.png'),
  night('scene_bg_night.png');

  const SproutSceneBackdrop(this.fileName);
  final String fileName;
  String get assetPath => '$_kSproutAssetPrefix$fileName';
}

/// 轻芽温室前景与陈设结构图层枚举（雕花主花台 / 左右多层侧花架 / 顶部展示架 / 顶部垂挂藤蔓）。
enum SproutSceneFurniture {
  pottingTable('scene_potting_table.png'),
  displayShelf('scene_display_shelf.png'),
  sideShelfLeft('scene_side_shelf_left.png'),
  sideShelfRight('scene_side_shelf_right.png'),
  hangingVines('scene_hanging_vines.png');

  const SproutSceneFurniture(this.fileName);
  final String fileName;
  String get assetPath => '$_kSproutAssetPrefix$fileName';
}

/// 轻芽温室角落软装与活物摆件枚举（地毯 / 橘猫睡篮、空篮、6 帧流畅步态与坐姿 / 花具篮 / 生态瓶 / 青瓷花茶）。
enum SproutSceneDecor {
  wovenRug('deco_woven_rug.png'),
  sleepingCat('deco_sleeping_cat.png'),
  catBasketEmpty('deco_cat_basket_empty.png'),
  catWalk1('deco_cat_walk_1.png'),
  catWalk2('deco_cat_walk_2.png'),
  catWalk3('deco_cat_walk_3.png'),
  catWalk4('deco_cat_walk_4.png'),
  catWalk5('deco_cat_walk_5.png'),
  catWalk6('deco_cat_walk_6.png'),
  catSit('deco_cat_sit.png'),
  toolBasket('deco_tool_basket.png'),
  hangingTerrarium('deco_hanging_terrarium.png'),
  teaSet('deco_tea_set.png');

  const SproutSceneDecor(this.fileName);
  final String fileName;
  String get assetPath => '$_kSproutAssetPrefix$fileName';
}

/// 轻芽祈愿花亭主题卡池大海报枚举（16:9 手绘水彩主题主视觉）。
enum SproutGachaBanner {
  all('banner_pool_all.png'),
  classic('banner_pool_classic.png'),
  cnTraditional('banner_pool_cn.png');

  const SproutGachaBanner(this.fileName);
  final String fileName;
  String get assetPath => '$_kSproutAssetPrefix$fileName';

  static SproutGachaBanner forPool(SproutDrawPool pool) => switch (pool) {
        SproutDrawPool.all => SproutGachaBanner.all,
        SproutDrawPool.classic => SproutGachaBanner.classic,
        SproutDrawPool.cnTraditional => SproutGachaBanner.cnTraditional,
      };
}

/// 轻芽温室游戏化手账与仪式界面皮肤枚举。
enum SproutGameUiSkin {
  journalSpread('ui_journal_spread.png'),
  parchmentPanel('ui_parchment_panel.png'),
  whisperBubble('ui_whisper_bubble.png'),
  hudRibbon('ui_hud_ribbon.png'),
  ceremonyAltar('ui_ceremony_altar.png');

  const SproutGameUiSkin(this.fileName);
  final String fileName;
  String get assetPath => '$_kSproutAssetPrefix$fileName';
}

/// 轻芽温室小生灵枚举（水彩手绘活物访客：粉蝶 / 流萤 / 瓢虫 / 绒蜂）。
enum SproutCritterKind {
  butterfly('critter_butterfly.png', '晨光粉蝶'),
  firefly('critter_firefly.png', '温室流萤'),
  ladybug('critter_ladybug.png', '暖陶瓢虫'),
  bee('critter_bee.png', '采蜜绒蜂');

  const SproutCritterKind(this.fileName, this.labelZh);
  final String fileName;
  final String labelZh;
}

const String _kSproutAssetPrefix = 'assets/sprout/';

/// 每款花盆的三层真栽种标定参数（与 512px 素材及前盆沿遮挡层严格对应）。
class PotPlantingSpec {
  const PotPlantingSpec({
    required this.potRatio,
    required this.plantRatio,
    required this.soilX,
    required this.soilY,
    required this.plunge,
    required this.shadowWidthRatio,
  });

  final double potRatio;
  final double plantRatio;
  final double soilX;
  final double soilY;
  final double plunge;
  final double shadowWidthRatio;

  static PotPlantingSpec of(SproutPot pot) => switch (pot) {
        SproutPot.terracotta => const PotPlantingSpec(
            potRatio: 0.50,
            plantRatio: 0.68,
            soilX: 0.50,
            soilY: 0.278,
            plunge: 0.050,
            shadowWidthRatio: 0.28,
          ),
        SproutPot.wicker => const PotPlantingSpec(
            potRatio: 0.52,
            plantRatio: 0.68,
            soilX: 0.50,
            soilY: 0.312,
            plunge: 0.054,
            shadowWidthRatio: 0.30,
          ),
        SproutPot.obsidian => const PotPlantingSpec(
            potRatio: 0.52,
            plantRatio: 0.68,
            soilX: 0.50,
            soilY: 0.255,
            plunge: 0.050,
            shadowWidthRatio: 0.28,
          ),
        SproutPot.porcelain => const PotPlantingSpec(
            potRatio: 0.52,
            plantRatio: 0.68,
            soilX: 0.50,
            soilY: 0.265,
            plunge: 0.048,
            shadowWidthRatio: 0.26,
          ),
        SproutPot.celadon => const PotPlantingSpec(
            potRatio: 0.52,
            plantRatio: 0.68,
            soilX: 0.50,
            soilY: 0.252,
            plunge: 0.046,
            shadowWidthRatio: 0.26,
          ),
        SproutPot.glass => const PotPlantingSpec(
            potRatio: 0.54,
            plantRatio: 0.72,
            soilX: 0.50,
            soilY: 0.538,
            plunge: 0.056,
            shadowWidthRatio: 0.24,
          ),
        SproutPot.astral => const PotPlantingSpec(
            potRatio: 0.52,
            plantRatio: 0.68,
            soilX: 0.50,
            soilY: 0.254,
            plunge: 0.050,
            shadowWidthRatio: 0.24,
          ),
        SproutPot.mossStone => const PotPlantingSpec(
            potRatio: 0.56,
            plantRatio: 0.68,
            soilX: 0.52,
            soilY: 0.484,
            plunge: 0.044,
            shadowWidthRatio: 0.26,
          ),
        SproutPot.cnZisha => const PotPlantingSpec(
            potRatio: 0.52,
            plantRatio: 0.68,
            soilX: 0.50,
            soilY: 0.252,
            plunge: 0.052,
            shadowWidthRatio: 0.28,
          ),
        SproutPot.cnGeyao => const PotPlantingSpec(
            potRatio: 0.52,
            plantRatio: 0.68,
            soilX: 0.50,
            soilY: 0.275,
            plunge: 0.050,
            shadowWidthRatio: 0.28,
          ),
        SproutPot.cnJunyao => const PotPlantingSpec(
            potRatio: 0.52,
            plantRatio: 0.68,
            soilX: 0.50,
            soilY: 0.272,
            plunge: 0.050,
            shadowWidthRatio: 0.28,
          ),
        SproutPot.cnTihong => const PotPlantingSpec(
            potRatio: 0.52,
            plantRatio: 0.68,
            soilX: 0.50,
            soilY: 0.236,
            plunge: 0.048,
            shadowWidthRatio: 0.26,
          ),
        SproutPot.cnCloisonne => const PotPlantingSpec(
            potRatio: 0.52,
            plantRatio: 0.68,
            soilX: 0.50,
            soilY: 0.260,
            plunge: 0.050,
            shadowWidthRatio: 0.28,
          ),
      };
}

/// 温室小生灵水彩图标组件。
class QingyaCritterArt extends StatelessWidget {
  const QingyaCritterArt({
    super.key,
    required this.critter,
    this.size = 24,
  });

  final SproutCritterKind critter;
  final double size;

  @override
  Widget build(BuildContext context) {
    return Image.asset(
      '$_kSproutAssetPrefix${critter.fileName}',
      width: size,
      height: size,
      fit: BoxFit.contain,
      filterQuality: FilterQuality.medium,
      errorBuilder: (_, __, ___) => Icon(
        Icons.flutter_dash_rounded,
        size: size * 0.7,
        color: const Color(0xFFF6D277),
      ),
    );
  }
}

/// 轻芽手绘水彩界面小标组件（玻璃温室 / 品种图鉴 / 采撷印章 / 未知种子袋）。
class QingyaPropArt extends StatelessWidget {
  const QingyaPropArt({
    super.key,
    required this.prop,
    this.size = 24,
  });

  final SproutPropKind prop;
  final double size;

  @override
  Widget build(BuildContext context) {
    return Image.asset(
      '$_kSproutAssetPrefix${prop.fileName}',
      width: size,
      height: size,
      fit: BoxFit.contain,
      filterQuality: FilterQuality.medium,
      errorBuilder: (_, __, ___) => Icon(
        switch (prop) {
          SproutPropKind.greenhouse => Icons.yard_rounded,
          SproutPropKind.almanac => Icons.menu_book_rounded,
          SproutPropKind.harvestSeal => Icons.verified_rounded,
          SproutPropKind.mysterySeed => Icons.eco_outlined,
          SproutPropKind.wateringCan => Icons.water_drop_outlined,
          SproutPropKind.windChime => Icons.air_rounded,
          SproutPropKind.potRack => Icons.palette_outlined,
          SproutPropKind.calendarBoard => Icons.calendar_month_rounded,
          SproutPropKind.sunDial => Icons.wb_sunny_outlined,
          SproutPropKind.photoCard => Icons.ios_share_rounded,
          SproutPropKind.brassLantern => Icons.light_mode_outlined,
          SproutPropKind.seedJar => Icons.auto_awesome_rounded,
          SproutPropKind.woodenSign => Icons.signpost_outlined,
          SproutPropKind.questScroll => Icons.assignment_outlined,
          SproutPropKind.wishTicket => Icons.confirmation_number_outlined,
        },
        size: size * 0.82,
      ),
    );
  }
}

/// 轻芽温室游戏化场景装饰图层渲染组件。
class QingyaDecorArt extends StatelessWidget {
  const QingyaDecorArt({
    super.key,
    required this.decor,
    this.width,
    this.height,
    this.fit = BoxFit.contain,
  });

  final SproutSceneDecor decor;
  final double? width;
  final double? height;
  final BoxFit fit;

  @override
  Widget build(BuildContext context) {
    return Image.asset(
      decor.assetPath,
      width: width,
      height: height,
      fit: fit,
      gaplessPlayback: true,
      filterQuality: FilterQuality.medium,
      errorBuilder: (_, __, ___) => const SizedBox.shrink(),
    );
  }
}

/// 轻芽植物本体渲染组件（优先直接渲染手绘水彩透明 PNG，支持品种剪影态与异常水彩回退）。
class QingyaPlantArt extends StatelessWidget {
  const QingyaPlantArt({
    super.key,
    required this.stage,
    this.variety,
    this.mood = SproutMood.idle,
    this.size = 48,
    this.glowStrength = 0.28,
    this.locked = false,
    this.silhouette = false,
    this.silhouetteColor,
  });

  final SproutStage stage;
  final SproutVariety? variety;
  final SproutMood mood;
  final double size;
  final double glowStrength;
  final bool locked;
  final bool silhouette;
  final Color? silhouetteColor;

  String get assetFileName =>
      stage == SproutStage.bloom && variety != null
          ? variety!.assetFileName
          : stage.assetFileName;

  @override
  Widget build(BuildContext context) {
    if (silhouette) {
      final c = context.qingya;
      final tint = silhouetteColor ??
          (c.isDark
              ? const Color(0xFF94A3B8).withValues(alpha: 0.34)
              : const Color(0xFF475569).withValues(alpha: 0.26));
      return ColorFiltered(
        colorFilter: ColorFilter.mode(tint, BlendMode.srcIn),
        child: Image.asset(
          '$_kSproutAssetPrefix$assetFileName',
          width: size,
          height: size,
          fit: BoxFit.contain,
          filterQuality: FilterQuality.medium,
          errorBuilder: (_, __, ___) => _fallbackPainter(),
        ),
      );
    }

    if (locked) {
      return Opacity(
        opacity: 0.72,
        child: QingyaPropArt(prop: SproutPropKind.mysterySeed, size: size),
      );
    }

    Widget child = Image.asset(
      '$_kSproutAssetPrefix$assetFileName',
      width: size,
      height: size,
      fit: BoxFit.contain,
      filterQuality: FilterQuality.medium,
      errorBuilder: (_, __, ___) => _fallbackPainter(),
    );

    if (mood == SproutMood.offline) {
      return ColorFiltered(
        colorFilter: const ColorFilter.matrix(<double>[
          0.28, 0.52, 0.14, 0, 0,
          0.28, 0.52, 0.14, 0, 0,
          0.28, 0.52, 0.14, 0, 0,
          0, 0, 0, 0.78, 0,
        ]),
        child: child,
      );
    }

    if (mood == SproutMood.confirm) {
      return ColorFiltered(
        colorFilter: const ColorFilter.mode(
          Color(0x34EF5F6B),
          BlendMode.srcATop,
        ),
        child: child,
      );
    }

    return child;
  }

  Widget _fallbackPainter() {
    return CustomPaint(
      size: Size.square(size),
      painter: _WatercolorBotanicalPainter(
        stage: stage,
        variety: stage == SproutStage.bloom
            ? (variety ?? SproutVariety.sunny)
            : null,
        mood: mood,
        glowStrength: glowStrength,
      ),
    );
  }
}

/// 轻芽花盆底座渲染组件（4 款解锁外观；直接渲染手绘水彩 PNG，异常时回退水彩精绘）。
class QingyaPotArt extends StatelessWidget {
  const QingyaPotArt({
    super.key,
    required this.pot,
    this.size = 44,
    this.locked = false,
  });

  final SproutPot pot;
  final double size;
  final bool locked;

  @override
  Widget build(BuildContext context) {
    final child = Image.asset(
      '$_kSproutAssetPrefix${pot.assetFileName}',
      width: size,
      height: size,
      fit: BoxFit.contain,
      filterQuality: FilterQuality.medium,
      errorBuilder: (_, __, ___) => CustomPaint(
        size: Size.square(size),
        painter: _WatercolorPotPainter(pot: pot),
      ),
    );

    if (locked) {
      return Opacity(
        opacity: 0.42,
        child: ColorFiltered(
          colorFilter: const ColorFilter.matrix(<double>[
            0.3, 0.5, 0.15, 0, 0,
            0.3, 0.5, 0.15, 0, 0,
            0.3, 0.5, 0.15, 0, 0,
            0, 0, 0, 1, 0,
          ]),
          child: child,
        ),
      );
    }
    return child;
  }
}

/// 轻芽里程碑徽章渲染组件（8 枚；直接渲染手绘水彩 PNG，异常时回退水彩精绘）。
class QingyaMilestoneBadgeArt extends StatelessWidget {
  const QingyaMilestoneBadgeArt({
    super.key,
    required this.badge,
    this.size = 44,
    this.unlocked = true,
  });

  final SproutBadgeKind badge;
  final double size;
  final bool unlocked;

  @override
  Widget build(BuildContext context) {
    final child = Image.asset(
      '$_kSproutAssetPrefix${badge.assetFileName}',
      width: size,
      height: size,
      fit: BoxFit.contain,
      filterQuality: FilterQuality.medium,
      errorBuilder: (_, __, ___) => CustomPaint(
        size: Size.square(size),
        painter: _WatercolorBadgePainter(
          badge: badge,
          unlocked: unlocked,
        ),
      ),
    );

    if (!unlocked) {
      return Opacity(
        opacity: 0.36,
        child: ColorFiltered(
          colorFilter: const ColorFilter.matrix(<double>[
            0.3, 0.5, 0.15, 0, 0,
            0.3, 0.5, 0.15, 0, 0,
            0.3, 0.5, 0.15, 0, 0,
            0, 0, 0, 1, 0,
          ]),
          child: child,
        ),
      );
    }
    return child;
  }
}

/// 三层真栽种盆栽组合组件：
/// 1. 后盆壁与湿润盆土层（`pot_<slug>.png`）
/// 2. 盆土接触柔影（紧贴花茎入土点）
/// 3. 无土丘净株植物（以盆土入土点为旋转轴，自带柔和微风摇曳与呼吸律动）
/// 4. 前盆沿 / 透光玻璃遮挡层（`pot_<slug>_front.png`，自然包覆花茎底部）
class QingyaPottedSprout extends StatefulWidget {
  const QingyaPottedSprout({
    super.key,
    required this.stage,
    this.variety,
    required this.pot,
    this.mood = SproutMood.idle,
    this.size = 104,
    this.glowStrength = 0.42,
    this.animate = true,
    this.swayPhaseOffset = 0.0,
    this.extraTilt = 0.0,
    this.extraScale = 1.0,
    this.animatePotSwap = false,
    this.breezeTick = 0,
  });

  final SproutStage stage;
  final SproutVariety? variety;
  final SproutPot pot;
  final SproutMood mood;
  final double size;
  final double glowStrength;
  final bool animate;
  final double swayPhaseOffset;
  final double extraTilt;
  final double extraScale;
  final bool animatePotSwap;
  final int breezeTick;

  @override
  State<QingyaPottedSprout> createState() => _QingyaPottedSproutState();
}

class _QingyaPottedSproutState extends State<QingyaPottedSprout>
    with TickerProviderStateMixin {
  late final AnimationController _swayCtrl;
  late final AnimationController _potSwapCtrl;
  late final AnimationController _breezeCtrl;

  Duration get _period => switch (widget.mood) {
        SproutMood.confirm => const Duration(milliseconds: 2200),
        SproutMood.working => const Duration(milliseconds: 3600),
        SproutMood.done => const Duration(milliseconds: 4400),
        _ => const Duration(milliseconds: 5200),
      };

  bool get _shouldAnimate =>
      widget.animate && widget.mood != SproutMood.offline;

  @override
  void initState() {
    super.initState();
    _swayCtrl = AnimationController(vsync: this, duration: _period);
    _potSwapCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 380),
      value: 1.0,
    );
    _breezeCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 920),
      value: 1.0,
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncTicker();
  }

  @override
  void didUpdateWidget(covariant QingyaPottedSprout oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.mood != widget.mood || oldWidget.animate != widget.animate) {
      _swayCtrl.duration = _period;
      _syncTicker();
    }
    if (widget.animatePotSwap &&
        oldWidget.pot != widget.pot &&
        !QingyaMotion.isReducedNow(context)) {
      unawaited(_potSwapCtrl.forward(from: 0.0));
    }
    if (oldWidget.breezeTick != widget.breezeTick &&
        widget.breezeTick > 0 &&
        !QingyaMotion.isReducedNow(context)) {
      unawaited(_breezeCtrl.forward(from: 0.0));
    }
  }

  void _syncTicker() {
    final reduced = QingyaMotion.isReduced(context);
    final visible = ShellBranchScope.isVisibleOf(context);
    final tickerEnabled = TickerMode.valuesOf(context).enabled;
    if (_shouldAnimate && !reduced && visible && tickerEnabled) {
      if (!_swayCtrl.isAnimating) {
        _swayCtrl.repeat();
      }
    } else {
      if (_swayCtrl.isAnimating) {
        _swayCtrl.stop();
      }
      _swayCtrl.value = 0;
    }
  }

  @override
  void dispose() {
    _swayCtrl.dispose();
    _potSwapCtrl.dispose();
    _breezeCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final size = widget.size;
    final spec = PotPlantingSpec.of(widget.pot);
    final isSeed = widget.stage == SproutStage.seed;

    final potSize = size * spec.potRatio;
    final plantSize = size * spec.plantRatio * (isSeed ? 0.68 : 1.0);
    final potLeft = (size - potSize) / 2;
    final potTop = size * 0.94 - potSize * 0.93;

    final soilAbsX = potLeft + potSize * spec.soilX;
    final soilAbsY = potTop + potSize * spec.soilY;

    // 所有净株植物已在 512px 管线中将茎底精确校准到 (0.50, 0.928)，入土深度由 plunge 控制。
    final plunge = isSeed ? (spec.plunge + 0.045) : spec.plunge;
    final plantLeft = soilAbsX - plantSize * 0.50;
    final plantTop = soilAbsY - plantSize * (0.928 - plunge);

    final shadowW = potSize * spec.shadowWidthRatio * (isSeed ? 0.85 : 1.0);
    final shadowH = (potSize * 0.072).clamp(2.5, 9.0);

    final plantCore = QingyaPlantArt(
      stage: widget.stage,
      variety: widget.variety,
      mood: widget.mood,
      size: plantSize,
      glowStrength: widget.glowStrength,
    );

    final potBack = QingyaPotArt(pot: widget.pot, size: potSize);
    final potFront = Image.asset(
      '$_kSproutAssetPrefix${widget.pot.frontAssetFileName}',
      width: potSize,
      height: potSize,
      fit: BoxFit.contain,
      filterQuality: FilterQuality.medium,
      errorBuilder: (_, __, ___) => const SizedBox.shrink(),
    );

    final animatedPlant = AnimatedBuilder(
      animation: Listenable.merge([_swayCtrl, _potSwapCtrl, _breezeCtrl]),
      child: plantCore,
      builder: (context, child) {
        final phase = _swayCtrl.value * 2 * math.pi + widget.swayPhaseOffset;
        double swayAngle = 0;
        double breatheY = 0;
        double breatheScale = 1.0;

        if (_swayCtrl.isAnimating) {
          final wave = math.sin(phase);
          final secondary = math.sin(phase * 2 + 0.6);
          if (widget.mood == SproutMood.confirm) {
            swayAngle = wave * 0.068 + secondary * 0.018;
            breatheScale = 1.0 + 0.018 * (0.5 + 0.5 * wave);
          } else if (widget.mood == SproutMood.working) {
            swayAngle = wave * 0.042 + secondary * 0.008;
            breatheY = -size * 0.006 * (0.5 + 0.5 * math.cos(phase));
            breatheScale = 1.0 + 0.014 * (0.5 + 0.5 * wave);
          } else if (widget.mood == SproutMood.done) {
            swayAngle = wave * 0.032 + secondary * 0.006;
            breatheY = -size * 0.005 * (0.5 + 0.5 * math.cos(phase));
            breatheScale = 1.0 + 0.010 * (0.5 + 0.5 * wave);
          } else {
            swayAngle = wave * 0.024 + secondary * 0.004;
            breatheY = -size * 0.004 * (0.5 + 0.5 * math.cos(phase));
          }
          if (isSeed) {
            swayAngle *= 0.45;
          }
        }

        // 换盆瞬间：花株轻盈微抬并微振，与新花盆弹入衔接自然
        final swapT = _potSwapCtrl.value;
        if (swapT > 0.0 && swapT < 1.0) {
          final env = math.sin(swapT * math.pi);
          breatheY -= size * 0.085 * env;
          swayAngle += math.sin(swapT * 3 * math.pi) * 0.055 * env;
        }

        // 温室穿堂微风：顺次阻尼轻摇
        final breezeT = _breezeCtrl.value;
        if (breezeT > 0.0 && breezeT < 1.0) {
          final decay = math.exp(-breezeT * 2.6) * math.sin(breezeT * math.pi);
          swayAngle += math.sin(breezeT * 3.5 * math.pi) * 0.125 * decay;
          breatheScale += 0.025 * decay;
        }

        return Transform.translate(
          offset: Offset(0, breatheY),
          child: Transform.scale(
            scale: breatheScale * widget.extraScale,
            alignment: const Alignment(0, 0.85),
            child: Transform.rotate(
              angle: swayAngle + widget.extraTilt,
              alignment: const Alignment(0, 0.86),
              child: child,
            ),
          ),
        );
      },
    );

    Widget wrapPotScale(Widget child) {
      return AnimatedBuilder(
        animation: _potSwapCtrl,
        child: child,
        builder: (context, c) {
          final t = _potSwapCtrl.value;
          if (t <= 0.0 || t >= 1.0) return c!;
          final eased = Curves.easeOutBack.transform(t.clamp(0.0, 1.0));
          final scale = (0.84 + 0.16 * eased).clamp(0.8, 1.08);
          return Transform.scale(
            scale: scale,
            alignment: Alignment.bottomCenter,
            child: c,
          );
        },
      );
    }

    return SizedBox(
      width: size,
      height: size,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          // 第 1 层：后盆壁与湿润盆土
          Positioned(
            left: potLeft,
            top: potTop,
            width: potSize,
            height: potSize,
            child: wrapPotScale(potBack),
          ),
          // 第 2 层：花茎入土接触柔影
          Positioned(
            left: soilAbsX - shadowW / 2,
            top: soilAbsY - shadowH * 0.35,
            width: shadowW,
            height: shadowH,
            child: IgnorePointer(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(shadowH),
                  gradient: RadialGradient(
                    colors: [
                      const Color(0xFF1A100A).withValues(alpha: 0.42),
                      const Color(0xFF1A100A).withValues(alpha: 0.0),
                    ],
                  ),
                ),
              ),
            ),
          ),
          // 第 3 层：无土丘净株植物（以盆土为轴自然微风摇曳）
          Positioned(
            left: plantLeft,
            top: plantTop,
            width: plantSize,
            height: plantSize,
            child: animatedPlant,
          ),
          // 第 4 层：前盆沿 / 透光玻璃遮挡层（自然包覆花茎入土处）
          Positioned(
            left: potLeft,
            top: potTop,
            width: potSize,
            height: potSize,
            child: IgnorePointer(child: wrapPotScale(potFront)),
          ),
        ],
      ),
    );
  }
}

/// 手绘水彩配色植物精绘器（覆盖 5 档基础成长 + 8 种差异化满级品种）。
class _WatercolorBotanicalPainter extends CustomPainter {
  const _WatercolorBotanicalPainter({
    required this.stage,
    required this.variety,
    required this.mood,
    required this.glowStrength,
  });

  final SproutStage stage;
  final SproutVariety? variety;
  final SproutMood mood;
  final double glowStrength;

  static const _ink = Color(0xFF4A352A);
  static const _cream = Color(0xFFFAF5EA);

  Path _leafPath(Offset base, Offset tip, double bend) {
    final mid = Offset((base.dx + tip.dx) / 2, (base.dy + tip.dy) / 2);
    final dx = tip.dx - base.dx;
    final dy = tip.dy - base.dy;
    final c1 = Offset(mid.dx - dy * bend, mid.dy + dx * bend);
    final c2 = Offset(mid.dx + dy * bend, mid.dy - dx * bend);
    return Path()
      ..moveTo(base.dx, base.dy)
      ..quadraticBezierTo(c1.dx, c1.dy, tip.dx, tip.dy)
      ..quadraticBezierTo(c2.dx, c2.dy, base.dx, base.dy)
      ..close();
  }

  void _drawWatercolorLeaf(
    Canvas canvas,
    Offset base,
    Offset tip,
    double bend,
    Color bottomColor,
    Color topColor,
    double strokeW, {
    bool drawVein = true,
  }) {
    final path = _leafPath(base, tip, bend);
    final bounds = Rect.fromPoints(base, tip).inflate(strokeW * 2);
    final fill = Paint()
      ..shader = LinearGradient(
        begin: Alignment.bottomLeft,
        end: Alignment.topRight,
        colors: [bottomColor, topColor],
      ).createShader(bounds);
    canvas.drawPath(path, fill);

    // 纸白柔和亮面
    final hi = Paint()
      ..color = _cream.withValues(alpha: 0.28)
      ..style = PaintingStyle.fill;
    final hiTip = Offset(
      base.dx + (tip.dx - base.dx) * 0.72,
      base.dy + (tip.dy - base.dy) * 0.72,
    );
    canvas.drawPath(_leafPath(base, hiTip, bend * 0.42), hi);

    // 暖深棕水彩勾边
    canvas.drawPath(
      path,
      Paint()
        ..color = _ink.withValues(alpha: 0.72)
        ..style = PaintingStyle.stroke
        ..strokeWidth = strokeW
        ..strokeJoin = StrokeJoin.round,
    );

    if (drawVein) {
      canvas.drawLine(
        base,
        Offset(
          base.dx + (tip.dx - base.dx) * 0.68,
          base.dy + (tip.dy - base.dy) * 0.68,
        ),
        Paint()
          ..color = _cream.withValues(alpha: 0.55)
          ..strokeWidth = (strokeW * 0.65).clamp(0.6, 1.8)
          ..strokeCap = StrokeCap.round,
      );
    }
  }

  void _drawStarBlossom(
    Canvas canvas,
    Offset center,
    double radius,
    Color petalColor,
    Color coreColor,
    double strokeW, {
    int petals = 4,
    double rotation = 0,
  }) {
    final path = Path();
    for (var i = 0; i < petals; i++) {
      final a = rotation + (i * 2 * math.pi / petals) - math.pi / 2;
      final tip = Offset(
        center.dx + math.cos(a) * radius,
        center.dy + math.sin(a) * radius,
      );
      final nextA = rotation + ((i + 0.5) * 2 * math.pi / petals) - math.pi / 2;
      final inner = Offset(
        center.dx + math.cos(nextA) * radius * 0.34,
        center.dy + math.sin(nextA) * radius * 0.34,
      );
      if (i == 0) {
        path.moveTo(tip.dx, tip.dy);
      } else {
        path.lineTo(tip.dx, tip.dy);
      }
      path.quadraticBezierTo(inner.dx, inner.dy, inner.dx, inner.dy);
    }
    path.close();

    canvas.drawPath(path, Paint()..color = petalColor);
    canvas.drawPath(
      path,
      Paint()
        ..color = _ink.withValues(alpha: 0.58)
        ..style = PaintingStyle.stroke
        ..strokeWidth = strokeW * 0.85
        ..strokeJoin = StrokeJoin.round,
    );
    canvas.drawCircle(center, radius * 0.28, Paint()..color = coreColor);
  }

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    final strokeW = (w * 0.032).clamp(0.85, 2.2);

    final offline = mood == SproutMood.offline;
    final confirm = mood == SproutMood.confirm;

    Color leafBottom = offline
        ? const Color(0xFF6B7280)
        : confirm
            ? const Color(0xFFD94A5A)
            : const Color(0xFF3E7B64);
    Color leafTop = offline
        ? const Color(0xFF9CA3AF)
        : confirm
            ? const Color(0xFFF698A2)
            : const Color(0xFF83B997);
    Color leftLeafBottom = offline
        ? const Color(0xFF8B929E)
        : confirm
            ? const Color(0xFFF3B5BC)
            : const Color(0xFFB7C9B4);
    Color leftLeafTop = offline ? const Color(0xFFD1D5DB) : _cream;
    Color glowColor = confirm
        ? const Color(0xFFEF5F6B)
        : const Color(0xFF4BB68B);

    // 针对 8 种满级品种切换水彩色板
    if (!offline && !confirm && stage == SproutStage.bloom) {
      switch (variety ?? SproutVariety.sunny) {
        case SproutVariety.sunny:
          glowColor = const Color(0xFFF6D277);
          break;
        case SproutVariety.dew:
          leafBottom = const Color(0xFF4E8C6E);
          leafTop = const Color(0xFFA7D3A6);
          glowColor = const Color(0xFFFFC98B);
          break;
        case SproutVariety.moonlight:
          leafBottom = const Color(0xFF2D4C6E);
          leafTop = const Color(0xFF7CA6D1);
          leftLeafBottom = const Color(0xFF6D8EB5);
          glowColor = const Color(0xFF93C5FD);
          break;
        case SproutVariety.sakura:
          leafBottom = const Color(0xFF5A7F68);
          leafTop = const Color(0xFFA8C7A8);
          glowColor = const Color(0xFFFBCFE8);
          break;
        case SproutVariety.twin:
          leafBottom = const Color(0xFF3A7B6D);
          leafTop = const Color(0xFF86C5B2);
          glowColor = const Color(0xFFF9A8D4);
          break;
        case SproutVariety.cloud:
          leafBottom = const Color(0xFF4C7F89);
          leafTop = const Color(0xFF9CD0D6);
          glowColor = const Color(0xFFBAE6FD);
          break;
        case SproutVariety.frost:
          leafBottom = const Color(0xFF3E7FA0);
          leafTop = const Color(0xFFB6E3F4);
          leftLeafBottom = const Color(0xFFCDEEFB);
          glowColor = const Color(0xFF7DD3FC);
          break;
        case SproutVariety.amber:
          leafBottom = const Color(0xFF6B7B4A);
          leafTop = const Color(0xFFC2B778);
          glowColor = const Color(0xFFF59E0B);
          break;
        case SproutVariety.lotus:
          leafBottom = const Color(0xFF467F76);
          leafTop = const Color(0xFF98C9BF);
          glowColor = const Color(0xFFFCE7F3);
          break;
        case SproutVariety.wisteria:
          leafBottom = const Color(0xFF567A63);
          leafTop = const Color(0xFFA4BF9F);
          glowColor = const Color(0xFFD8B4FE);
          break;
        case SproutVariety.golden:
          leafBottom = const Color(0xFF457A5E);
          leafTop = const Color(0xFFD6BE6C);
          leftLeafBottom = const Color(0xFFEBD694);
          glowColor = const Color(0xFFFBBF24);
          break;
        case SproutVariety.aurora:
          leafBottom = const Color(0xFF2F6478);
          leafTop = const Color(0xFF88D4E6);
          leftLeafBottom = const Color(0xFFC4B5FD);
          glowColor = const Color(0xFFA78BFA);
          break;
        case SproutVariety.cnYingchun:
        case SproutVariety.cnOsmanthus:
        case SproutVariety.cnChrysanthemum:
        case SproutVariety.cnWintersweet:
          leafBottom = const Color(0xFF566E4C);
          leafTop = const Color(0xFFA5B87B);
          glowColor = const Color(0xFFF5B841);
          break;
        case SproutVariety.cnPeach:
        case SproutVariety.cnBegonia:
        case SproutVariety.cnHibiscus:
        case SproutVariety.cnRedLotus:
          leafBottom = const Color(0xFF497662);
          leafTop = const Color(0xFF93BA9D);
          glowColor = const Color(0xFFF48FB1);
          break;
        case SproutVariety.cnGardenia:
        case SproutVariety.cnApricot:
        case SproutVariety.cnNarcissus:
        case SproutVariety.cnMagnolia:
        case SproutVariety.cnQionghua:
          leafBottom = const Color(0xFF3E6F62);
          leafTop = const Color(0xFF8BB8A8);
          glowColor = const Color(0xFFFAF0D7);
          break;
        case SproutVariety.cnChinarose:
        case SproutVariety.cnAzalea:
        case SproutVariety.cnPomegranate:
        case SproutVariety.cnCamellia:
        case SproutVariety.cnPlum:
        case SproutVariety.cnPeony:
          leafBottom = const Color(0xFF3D6655);
          leafTop = const Color(0xFF82AA92);
          glowColor = const Color(0xFFE05A6D);
          break;
        case SproutVariety.cnOrchid:
          leafBottom = const Color(0xFF356B5E);
          leafTop = const Color(0xFF88BDA9);
          glowColor = const Color(0xFFA7DFC6);
          break;
      }
    }

    if (glowStrength > 0.01 && !offline) {
      final glowPaint = Paint()
        ..shader = RadialGradient(
          center: const Alignment(0, -0.08),
          radius: 0.62,
          colors: [
            glowColor.withValues(alpha: (0.30 * glowStrength).clamp(0.0, 0.45)),
            Colors.transparent,
          ],
        ).createShader(Rect.fromLTWH(0, 0, w, h));
      canvas.drawRect(Rect.fromLTWH(0, 0, w, h), glowPaint);
    }

    // 底部暖土丘弧线
    final soilPath = Path()
      ..moveTo(w * 0.27, h * 0.82)
      ..quadraticBezierTo(w * 0.50, h * 0.72, w * 0.73, h * 0.82)
      ..quadraticBezierTo(w * 0.50, h * 0.86, w * 0.27, h * 0.82)
      ..close();
    canvas.drawPath(
      soilPath,
      Paint()
        ..color = offline
            ? const Color(0xFF6B7280).withValues(alpha: 0.55)
            : const Color(0xFF9C7B63).withValues(alpha: 0.82),
    );
    canvas.drawPath(
      soilPath,
      Paint()
        ..color = _ink.withValues(alpha: 0.55)
        ..style = PaintingStyle.stroke
        ..strokeWidth = strokeW * 0.8,
    );

    final stemPaint = Paint()
      ..color = offline ? const Color(0xFF9CA3AF) : const Color(0xFF5D6B52)
      ..style = PaintingStyle.stroke
      ..strokeWidth = (w * 0.056).clamp(1.3, 3.4)
      ..strokeCap = StrokeCap.round;

    switch (stage) {
      case SproutStage.seed:
        _drawWatercolorLeaf(
          canvas,
          Offset(w * 0.45, h * 0.79),
          Offset(w * 0.56, h * 0.44),
          0.46,
          offline ? const Color(0xFF7B808C) : const Color(0xFFA07352),
          offline ? const Color(0xFFD1D5DB) : const Color(0xFFF3DEC6),
          strokeW,
          drawVein: false,
        );
        canvas.drawCircle(
          Offset(w * 0.57, h * 0.41),
          (w * 0.055).clamp(1.4, 3.5),
          Paint()..color = leafTop,
        );
        break;

      case SproutStage.germinate:
        final stem = Path()
          ..moveTo(w * 0.48, h * 0.79)
          ..quadraticBezierTo(w * 0.46, h * 0.62, w * 0.51, h * 0.52);
        canvas.drawPath(stem, stemPaint);
        _drawWatercolorLeaf(
          canvas,
          Offset(w * 0.51, h * 0.54),
          Offset(w * 0.75, h * 0.30),
          0.34,
          leafBottom,
          leafTop,
          strokeW,
        );
        canvas.drawCircle(
          Offset(w * 0.41, h * 0.56),
          (w * 0.052).clamp(1.2, 3.2),
          Paint()..color = _cream,
        );
        break;

      case SproutStage.sprout:
        canvas.drawLine(
          Offset(w * 0.49, h * 0.56),
          Offset(w * 0.49, h * 0.79),
          stemPaint,
        );
        _drawWatercolorLeaf(
          canvas,
          Offset(w * 0.48, h * 0.60),
          Offset(w * 0.21, h * 0.36),
          0.33,
          leftLeafBottom,
          leftLeafTop,
          strokeW,
        );
        _drawWatercolorLeaf(
          canvas,
          Offset(w * 0.51, h * 0.56),
          Offset(w * 0.79, h * 0.26),
          0.34,
          leafBottom,
          leafTop,
          strokeW,
        );
        break;

      case SproutStage.flourish:
        canvas.drawLine(
          Offset(w * 0.50, h * 0.44),
          Offset(w * 0.50, h * 0.79),
          stemPaint,
        );
        _drawWatercolorLeaf(
          canvas,
          Offset(w * 0.49, h * 0.64),
          Offset(w * 0.20, h * 0.44),
          0.32,
          leftLeafBottom,
          leftLeafTop,
          strokeW,
        );
        _drawWatercolorLeaf(
          canvas,
          Offset(w * 0.51, h * 0.60),
          Offset(w * 0.81, h * 0.39),
          0.32,
          leafBottom,
          leafTop,
          strokeW,
        );
        _drawWatercolorLeaf(
          canvas,
          Offset(w * 0.50, h * 0.47),
          Offset(w * 0.64, h * 0.18),
          0.32,
          leafBottom,
          leafTop,
          strokeW,
        );
        // 晶莹水珠
        canvas.drawCircle(
          Offset(w * 0.67, h * 0.34),
          (w * 0.038).clamp(1.1, 2.5),
          Paint()..color = _cream.withValues(alpha: 0.92),
        );
        break;

      case SproutStage.bloom:
        _paintBloomVariety(
          canvas,
          w,
          h,
          strokeW,
          stemPaint,
          leafBottom,
          leafTop,
          leftLeafBottom,
          leftLeafTop,
          offline,
          confirm,
        );
        break;
    }
  }

  void _paintBloomVariety(
    Canvas canvas,
    double w,
    double h,
    double strokeW,
    Paint stemPaint,
    Color leafBottom,
    Color leafTop,
    Color leftLeafBottom,
    Color leftLeafTop,
    bool offline,
    bool confirm,
  ) {
    final v = variety ?? SproutVariety.sunny;

    if (v == SproutVariety.twin) {
      // 双茎并蒂花
      final leftStem = Path()
        ..moveTo(w * 0.50, h * 0.79)
        ..quadraticBezierTo(w * 0.42, h * 0.60, w * 0.36, h * 0.38);
      final rightStem = Path()
        ..moveTo(w * 0.50, h * 0.79)
        ..quadraticBezierTo(w * 0.58, h * 0.60, w * 0.64, h * 0.35);
      canvas.drawPath(leftStem, stemPaint);
      canvas.drawPath(rightStem, stemPaint);
      _drawWatercolorLeaf(
        canvas,
        Offset(w * 0.45, h * 0.66),
        Offset(w * 0.19, h * 0.52),
        0.32,
        leftLeafBottom,
        leftLeafTop,
        strokeW,
      );
      _drawWatercolorLeaf(
        canvas,
        Offset(w * 0.55, h * 0.65),
        Offset(w * 0.82, h * 0.50),
        0.32,
        leafBottom,
        leafTop,
        strokeW,
      );
      _drawStarBlossom(
        canvas,
        Offset(w * 0.35, h * 0.33),
        w * 0.14,
        offline ? const Color(0xFFD1D5DB) : const Color(0xFFFBCFE8),
        _cream,
        strokeW,
        petals: 5,
      );
      _drawStarBlossom(
        canvas,
        Offset(w * 0.65, h * 0.30),
        w * 0.14,
        offline ? const Color(0xFFD1D5DB) : const Color(0xFFFDE68A),
        _cream,
        strokeW,
        petals: 5,
      );
      return;
    }

    // 通用三叶主茎骨架
    canvas.drawLine(
      Offset(w * 0.50, h * 0.40),
      Offset(w * 0.50, h * 0.79),
      stemPaint,
    );
    _drawWatercolorLeaf(
      canvas,
      Offset(w * 0.49, h * 0.65),
      Offset(w * 0.19, h * 0.46),
      0.32,
      leftLeafBottom,
      leftLeafTop,
      strokeW,
    );
    _drawWatercolorLeaf(
      canvas,
      Offset(w * 0.51, h * 0.62),
      Offset(w * 0.81, h * 0.43),
      0.32,
      leafBottom,
      leafTop,
      strokeW,
    );
    _drawWatercolorLeaf(
      canvas,
      Offset(w * 0.49, h * 0.50),
      Offset(w * 0.28, h * 0.28),
      0.30,
      leafBottom,
      leafTop,
      strokeW,
    );

    if (v == SproutVariety.cloud) {
      // 轻云环绕浮叶
      final cloudPaint = Paint()
        ..color = _cream.withValues(alpha: offline ? 0.4 : 0.88);
      canvas.drawCircle(Offset(w * 0.28, h * 0.72), w * 0.085, cloudPaint);
      canvas.drawCircle(Offset(w * 0.36, h * 0.70), w * 0.072, cloudPaint);
      canvas.drawCircle(Offset(w * 0.72, h * 0.71), w * 0.08, cloudPaint);
      _drawStarBlossom(
        canvas,
        Offset(w * 0.54, h * 0.27),
        w * 0.15,
        offline ? const Color(0xFFD1D5DB) : const Color(0xFFBAE6FD),
        _cream,
        strokeW,
        petals: 5,
      );
      return;
    }

    if (v == SproutVariety.moonlight) {
      // 银蓝新月花苞 + 星点
      final moonCenter = Offset(w * 0.55, h * 0.27);
      final r = w * 0.145;
      final moon = Path.combine(
        PathOperation.difference,
        Path()..addOval(Rect.fromCircle(center: moonCenter, radius: r)),
        Path()
          ..addOval(
            Rect.fromCircle(
              center: Offset(moonCenter.dx + r * 0.45, moonCenter.dy - r * 0.22),
              radius: r * 0.86,
            ),
          ),
      );
      canvas.drawPath(
        moon,
        Paint()
          ..color = offline
              ? const Color(0xFFD1D5DB)
              : const Color(0xFFDBEAFE),
      );
      canvas.drawPath(
        moon,
        Paint()
          ..color = _ink.withValues(alpha: 0.52)
          ..style = PaintingStyle.stroke
          ..strokeWidth = strokeW * 0.75,
      );
      canvas.drawCircle(
        Offset(w * 0.72, h * 0.22),
        (w * 0.035).clamp(1.1, 2.5),
        Paint()..color = const Color(0xFFFDE68A),
      );
      return;
    }

    if (v == SproutVariety.dew) {
      // 朝霞花苞 + 三颗晨露珠
      _drawStarBlossom(
        canvas,
        Offset(w * 0.54, h * 0.27),
        w * 0.15,
        offline ? const Color(0xFFD1D5DB) : const Color(0xFFFED7AA),
        _cream,
        strokeW,
        petals: 5,
      );
      final dropPaint = Paint()..color = const Color(0xFFE0F2FE);
      canvas.drawCircle(Offset(w * 0.24, h * 0.42), w * 0.042, dropPaint);
      canvas.drawCircle(Offset(w * 0.77, h * 0.39), w * 0.046, dropPaint);
      canvas.drawCircle(Offset(w * 0.69, h * 0.22), w * 0.032, dropPaint);
      return;
    }

    if (v == SproutVariety.frost) {
      // 冰晶六芒霜花
      _drawStarBlossom(
        canvas,
        Offset(w * 0.54, h * 0.27),
        w * 0.17,
        offline ? const Color(0xFFD1D5DB) : const Color(0xFFBAE6FD),
        Colors.white,
        strokeW,
        petals: 6,
      );
      return;
    }

    if (v == SproutVariety.amber) {
      // 暖琥珀星核花苞
      final c = Offset(w * 0.54, h * 0.27);
      _drawStarBlossom(
        canvas,
        c,
        w * 0.16,
        offline ? const Color(0xFFD1D5DB) : const Color(0xFFFCD34D),
        const Color(0xFFD97706),
        strokeW,
        petals: 5,
      );
      canvas.drawCircle(
        Offset(c.dx - w * 0.02, c.dy - w * 0.02),
        w * 0.03,
        Paint()..color = _cream,
      );
      return;
    }

    if (v == SproutVariety.golden) {
      // 传说重瓣鎏金星冠花
      final c = Offset(w * 0.53, h * 0.26);
      _drawStarBlossom(
        canvas,
        c,
        w * 0.19,
        offline ? const Color(0xFFD1D5DB) : const Color(0xFFF59E0B),
        const Color(0xFFFEF3C7),
        strokeW,
        petals: 8,
        rotation: math.pi / 8,
      );
      _drawStarBlossom(
        canvas,
        c,
        w * 0.135,
        offline ? const Color(0xFFE5E7EB) : const Color(0xFFFDE68A),
        Colors.white,
        strokeW * 0.8,
        petals: 4,
      );
      return;
    }

    // 默认晴日青芽：暖金四角星花
    _drawStarBlossom(
      canvas,
      Offset(w * 0.54, h * 0.27),
      w * 0.155,
      offline
          ? const Color(0xFFD1D5DB)
          : confirm
              ? const Color(0xFFFDA4AF)
              : const Color(0xFFFDE68A),
      Colors.white,
      strokeW,
      petals: 4,
    );
  }

  @override
  bool shouldRepaint(covariant _WatercolorBotanicalPainter oldDelegate) {
    return oldDelegate.stage != stage ||
        oldDelegate.variety != variety ||
        oldDelegate.mood != mood ||
        (oldDelegate.glowStrength - glowStrength).abs() > 0.01;
  }
}

/// 4 款花盆底座的手绘水彩精绘器。
class _WatercolorPotPainter extends CustomPainter {
  const _WatercolorPotPainter({required this.pot});

  final SproutPot pot;
  static const _ink = Color(0xFF4A352A);

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    final sw = (w * 0.032).clamp(0.9, 2.0);

    if (pot == SproutPot.astral) {
      // 星穹浮台：轻盈悬浮暖金星环 + 靛蓝托台
      final ringRect = Rect.fromCenter(
        center: Offset(w * 0.5, h * 0.64),
        width: w * 0.78,
        height: h * 0.26,
      );
      canvas.drawOval(
        ringRect,
        Paint()
          ..color = const Color(0xFFF59E0B)
          ..style = PaintingStyle.stroke
          ..strokeWidth = sw * 1.4,
      );
      final dish = Path()
        ..moveTo(w * 0.24, h * 0.52)
        ..quadraticBezierTo(w * 0.50, h * 0.44, w * 0.76, h * 0.52)
        ..quadraticBezierTo(w * 0.68, h * 0.76, w * 0.50, h * 0.78)
        ..quadraticBezierTo(w * 0.32, h * 0.76, w * 0.24, h * 0.52)
        ..close();
      canvas.drawPath(
        dish,
        Paint()
          ..shader = const LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [Color(0xFF434C70), Color(0xFF1E243B)],
          ).createShader(Rect.fromLTWH(0, h * 0.4, w, h * 0.4)),
      );
      canvas.drawPath(
        dish,
        Paint()
          ..color = const Color(0xFFFDE68A).withValues(alpha: 0.85)
          ..style = PaintingStyle.stroke
          ..strokeWidth = sw,
      );
      canvas.drawCircle(
        Offset(w * 0.50, h * 0.65),
        w * 0.045,
        Paint()..color = const Color(0xFFFDE68A),
      );
      return;
    }

    final (Color topC, Color botC, Color rimC) = switch (pot) {
      SproutPot.terracotta => (
          const Color(0xFFD89A78),
          const Color(0xFFB36C4C),
          const Color(0xFFE7B294),
        ),
      SproutPot.wicker => (
          const Color(0xFFDFBA85),
          const Color(0xFFA67948),
          const Color(0xFFEDD0A6),
        ),
      SproutPot.obsidian => (
          const Color(0xFF3A4150),
          const Color(0xFF1A1E27),
          const Color(0xFF4F596B),
        ),
      SproutPot.porcelain => (
          const Color(0xFFFAF8F3),
          const Color(0xFFDFDBD2),
          const Color(0xFFE5CE92),
        ),
      SproutPot.celadon => (
          const Color(0xFFA7CFC3),
          const Color(0xFF6B9E92),
          const Color(0xFFCDE6DD),
        ),
      SproutPot.glass => (
          const Color(0xFFD5EEF3),
          const Color(0xFF8ABAC4),
          const Color(0xFFD7B56D),
        ),
      SproutPot.astral => (
          const Color(0xFF434C70),
          const Color(0xFF1E243B),
          const Color(0xFFFDE68A),
        ),
      SproutPot.mossStone => (
          const Color(0xFF9B9E9B),
          const Color(0xFF5E615E),
          const Color(0xFF8A9A78),
        ),
      SproutPot.cnZisha => (
          const Color(0xFF946152),
          const Color(0xFF633B32),
          const Color(0xFFA87464),
        ),
      SproutPot.cnGeyao => (
          const Color(0xFFE6DEC9),
          const Color(0xFFBDB49B),
          const Color(0xFFF0E9D8),
        ),
      SproutPot.cnJunyao => (
          const Color(0xFFA85C7E),
          const Color(0xFF5F6E96),
          const Color(0xFFC5829D),
        ),
      SproutPot.cnTihong => (
          const Color(0xFFC64137),
          const Color(0xFF85221D),
          const Color(0xFFD6B06A),
        ),
      SproutPot.cnCloisonne => (
          const Color(0xFF2E5C9A),
          const Color(0xFF1A3A68),
          const Color(0xFFE3C06B),
        ),
    };

    // 盆身
    final body = Path()
      ..moveTo(w * 0.24, h * 0.44)
      ..lineTo(w * 0.76, h * 0.44)
      ..lineTo(w * 0.67, h * 0.84)
      ..quadraticBezierTo(w * 0.50, h * 0.90, w * 0.33, h * 0.84)
      ..close();
    canvas.drawPath(
      body,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [topC, botC],
        ).createShader(Rect.fromLTWH(w * 0.2, h * 0.4, w * 0.6, h * 0.5)),
    );
    canvas.drawPath(
      body,
      Paint()
        ..color = _ink.withValues(alpha: 0.68)
        ..style = PaintingStyle.stroke
        ..strokeWidth = sw,
    );

    // 盆口卷沿
    final rim = RRect.fromRectAndRadius(
      Rect.fromLTWH(w * 0.19, h * 0.35, w * 0.62, h * 0.13),
      Radius.circular(w * 0.06),
    );
    canvas.drawRRect(rim, Paint()..color = rimC);
    canvas.drawRRect(
      rim,
      Paint()
        ..color = _ink.withValues(alpha: 0.72)
        ..style = PaintingStyle.stroke
        ..strokeWidth = sw,
    );

    // 黑曜石钵加一点翠绿金线点缀；青瓷加高光弧
    if (pot == SproutPot.obsidian) {
      canvas.drawLine(
        Offset(w * 0.30, h * 0.56),
        Offset(w * 0.70, h * 0.56),
        Paint()
          ..color = const Color(0xFF4AE4A2).withValues(alpha: 0.75)
          ..strokeWidth = sw,
      );
    } else if (pot == SproutPot.celadon) {
      canvas.drawArc(
        Rect.fromLTWH(w * 0.30, h * 0.52, w * 0.22, h * 0.24),
        math.pi * 0.8,
        math.pi * 0.65,
        false,
        Paint()
          ..color = Colors.white.withValues(alpha: 0.55)
          ..style = PaintingStyle.stroke
          ..strokeWidth = sw,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _WatercolorPotPainter oldDelegate) =>
      oldDelegate.pot != pot;
}

/// 8 枚里程碑勋章的水彩徽章精绘器。
class _WatercolorBadgePainter extends CustomPainter {
  const _WatercolorBadgePainter({
    required this.badge,
    required this.unlocked,
  });

  final SproutBadgeKind badge;
  final bool unlocked;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    final center = Offset(w / 2, h / 2);
    final r = w * 0.40;
    final sw = (w * 0.032).clamp(0.9, 2.0);

    final (Color bg1, Color bg2, Color accent) = !unlocked
        ? (const Color(0xFF6B7280), const Color(0xFF4B5563), const Color(0xFFD1D5DB))
        : switch (badge) {
            SproutBadgeKind.firstBloom => (
                const Color(0xFF7EC8A2),
                const Color(0xFF3E896B),
                const Color(0xFFFDE68A),
              ),
            SproutBadgeKind.streak7 => (
                const Color(0xFFF7B977),
                const Color(0xFFD97745),
                const Color(0xFFFEF3C7),
              ),
            SproutBadgeKind.garden30 => (
                const Color(0xFFF4A8B8),
                const Color(0xFFC96A83),
                const Color(0xFFFFF7ED),
              ),
            SproutBadgeKind.forest100 => (
                const Color(0xFF569A7B),
                const Color(0xFF285E4B),
                const Color(0xFFD9F99D),
              ),
            SproutBadgeKind.cacheMaster => (
                const Color(0xFF8FD3F4),
                const Color(0xFF3E83B0),
                Colors.white,
              ),
            SproutBadgeKind.multiDevice => (
                const Color(0xFFA7B7F4),
                const Color(0xFF5468B5),
                const Color(0xFFE0E7FF),
              ),
            SproutBadgeKind.multiAgent => (
                const Color(0xFFC9A6EC),
                const Color(0xFF7C52AC),
                const Color(0xFFF5F3FF),
              ),
            SproutBadgeKind.recordBreaker => (
                const Color(0xFFFCD34D),
                const Color(0xFFD97706),
                Colors.white,
              ),
            SproutBadgeKind.cnGentlemen => (
                const Color(0xFF8FB5A8),
                const Color(0xFF476F66),
                const Color(0xFFE2695A),
              ),
            SproutBadgeKind.cnYutang => (
                const Color(0xFFF3ECDD),
                const Color(0xFFCBBFA5),
                const Color(0xFFD4564E),
              ),
            SproutBadgeKind.cnTopTen => (
                const Color(0xFFD96459),
                const Color(0xFF962E2A),
                const Color(0xFFFDE68A),
              ),
            SproutBadgeKind.cnTwelveGods => (
                const Color(0xFFF3C6A5),
                const Color(0xFFC47A63),
                const Color(0xFFFFFBEB),
              ),
            SproutBadgeKind.cnFullAlmanac => (
                const Color(0xFF3462A4),
                const Color(0xFF1E3A66),
                const Color(0xFFFCD34D),
              ),
          };

    // 徽章外盾圆底
    canvas.drawCircle(
      center,
      r,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [bg1, bg2],
        ).createShader(Rect.fromCircle(center: center, radius: r)),
    );
    canvas.drawCircle(
      center,
      r * 0.84,
      Paint()
        ..color = Colors.white.withValues(alpha: 0.35)
        ..style = PaintingStyle.stroke
        ..strokeWidth = sw * 0.75,
    );
    canvas.drawCircle(
      center,
      r,
      Paint()
        ..color = const Color(0xFF4A352A).withValues(alpha: unlocked ? 0.65 : 0.35)
        ..style = PaintingStyle.stroke
        ..strokeWidth = sw,
    );

    // 中心徽记符号
    final glyph = Paint()
      ..color = accent
      ..style = PaintingStyle.fill;
    final star = Path();
    const pts = 5;
    for (var i = 0; i < pts * 2; i++) {
      final rad = i.isEven ? r * 0.44 : r * 0.21;
      final ang = -math.pi / 2 + i * math.pi / pts;
      final p = Offset(center.dx + math.cos(ang) * rad, center.dy + math.sin(ang) * rad);
      if (i == 0) {
        star.moveTo(p.dx, p.dy);
      } else {
        star.lineTo(p.dx, p.dy);
      }
    }
    star.close();
    canvas.drawPath(star, glyph);
  }

  @override
  bool shouldRepaint(covariant _WatercolorBadgePainter oldDelegate) =>
      oldDelegate.badge != badge || oldDelegate.unlocked != unlocked;
}
